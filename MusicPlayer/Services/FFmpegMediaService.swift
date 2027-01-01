import AVFoundation
import CoreMedia
import Foundation
import Libavcodec
import Libavformat
import Libavutil
import Libswscale
import UIKit

struct FFmpegMediaInfo {
    let durationSeconds: Double?
    let title: String?
    let artist: String?
    let album: String?
    let hasVideo: Bool
    let hasAudio: Bool
    let videoWidth: Int
    let videoHeight: Int
    let hasInflatedDurationHeader: Bool
}

enum FFmpegMediaService {
    private static let networkInitOnce: Void = {
        avformat_network_init()
    }()

    static func probeMetadata(for url: URL, headers: [String: String]? = nil) -> FFmpegMediaInfo? {
        _ = networkInitOnce
        var fmtCtx: UnsafeMutablePointer<AVFormatContext>?
        var avOpts: OpaquePointer?

        if !url.isFileURL {
            if let headers, !headers.isEmpty {
                if let ua = headers["User-Agent"] {
                    av_dict_set(&avOpts, "user_agent", ua, 0)
                }
                let headerBlock = headers
                    .filter { $0.key.caseInsensitiveCompare("User-Agent") != .orderedSame }
                    .map { "\($0.key): \($0.value)\r\n" }
                    .joined()
                if !headerBlock.isEmpty {
                    av_dict_set(&avOpts, "headers", headerBlock, 0)
                }
            }
            av_dict_set(&avOpts, "rw_timeout", "8000000", 0)
        }

        let target = url.isFileURL ? url.path : url.absoluteString
        let openResult = avformat_open_input(&fmtCtx, target, nil, &avOpts)
        av_dict_free(&avOpts)
        guard openResult == 0, let ctx = fmtCtx else {
            return nil
        }
        defer {
            var mutableCtx: UnsafeMutablePointer<AVFormatContext>? = ctx
            avformat_close_input(&mutableCtx)
        }

        guard avformat_find_stream_info(ctx, nil) >= 0 else {
            return nil
        }

        let rawDuration = ctx.pointee.duration
        var duration: Double? = (rawDuration != Int64.min && rawDuration > 0)
            ? Double(rawDuration) / Double(AV_TIME_BASE)
            : nil

        let tags = readDictionary(ctx.pointee.metadata)
        let title = tags["title"]?.trimmingCharacters(in: .whitespacesAndNewlines)
        let artist = (tags["artist"] ?? tags["album_artist"])?.trimmingCharacters(in: .whitespacesAndNewlines)
        let album = tags["album"]?.trimmingCharacters(in: .whitespacesAndNewlines)

        var hasVideo = false
        var hasAudio = false
        var width = 0
        var height = 0
        var audioAACPacketCount: Int64 = 0
        var audioAACASC: (coreSampleRate: Int, coreSamplesPerFrame: Int, isExplicitSBR: Bool)?
        var maxStreamDuration: Double = 0

        for i in 0 ..< Int(ctx.pointee.nb_streams) {
            guard let stream = ctx.pointee.streams[i],
                  let codecpar = stream.pointee.codecpar else { continue }
            let stDur = stream.pointee.duration
            let tb = stream.pointee.time_base
            if stDur != Int64.min && stDur > 0 && tb.den > 0 && tb.num > 0 {
                let sec = Double(stDur) * Double(tb.num) / Double(tb.den)
                if sec.isFinite && sec > maxStreamDuration {
                    maxStreamDuration = sec
                }
            }
            if codecpar.pointee.codec_type == AVMEDIA_TYPE_VIDEO {
                let disposition = stream.pointee.disposition
                if (disposition & AV_DISPOSITION_ATTACHED_PIC) == 0 {
                    hasVideo = true
                    width = max(width, Int(codecpar.pointee.width))
                    height = max(height, Int(codecpar.pointee.height))
                }
            } else if codecpar.pointee.codec_type == AVMEDIA_TYPE_AUDIO {
                hasAudio = true
                if codecpar.pointee.codec_id == AV_CODEC_ID_AAC,
                   audioAACASC == nil,
                   let extraPtr = codecpar.pointee.extradata,
                   codecpar.pointee.extradata_size >= 2 {
                    let bytes = Array(UnsafeBufferPointer(start: extraPtr, count: Int(codecpar.pointee.extradata_size)))
                    audioAACASC = Self.parseAACAudioSpecificConfig(bytes)
                    audioAACPacketCount = stream.pointee.nb_frames
                }
            }
        }

        if duration == nil && maxStreamDuration > 0 {
            duration = maxStreamDuration
        }

        var finalDuration = duration
        var hasInflatedDurationHeader = false
        if hasAudio && !hasVideo,
           let asc = audioAACASC,
           let trueDur = Self.detectInflatedAACDuration(
               claimedDuration: duration,
               packetCount: audioAACPacketCount,
               coreSampleRate: asc.coreSampleRate,
               coreSamplesPerFrame: asc.coreSamplesPerFrame
           ) {
            finalDuration = trueDur
            hasInflatedDurationHeader = true
        }

        return FFmpegMediaInfo(
            durationSeconds: finalDuration,
            title: title?.isEmpty == false ? title : nil,
            artist: artist?.isEmpty == false ? artist : nil,
            album: album?.isEmpty == false ? album : nil,
            hasVideo: hasVideo,
            hasAudio: hasAudio,
            videoWidth: width,
            videoHeight: height,
            hasInflatedDurationHeader: hasInflatedDurationHeader
        )
    }

    struct ValidatedMediaResult {
        let durationSeconds: Double
        let hasAudio: Bool
        let hasVideo: Bool
        let didRepairInflatedHeader: Bool
    }

    /// Walks top-level ISO-BMFF boxes (`ftyp`/`moov`/`mdat`) in <0.1ms to catch truncated faststart MP4/M4A files
    /// whose `moov` header claims full duration even though `mdat` was cut off mid-download.
    static func isMP4BoxStructureComplete(at url: URL) -> Bool {
        guard url.isFileURL,
              let fileSize = (try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? NSNumber)?.int64Value,
              fileSize >= 32,
              let fh = try? FileHandle(forReadingFrom: url) else {
            return false
        }
        defer { try? fh.close() }

        var offset: Int64 = 0
        var sawKnownBox = false
        var sawMoov = false
        var sawMdat = false
        var boxCount = 0

        while offset + 8 <= fileSize && boxCount < 8192 {
            boxCount += 1
            do {
                try fh.seek(toOffset: UInt64(offset))
                guard let header = try fh.read(upToCount: 8), header.count == 8 else { return false }
                let size32 = UInt64(header[0]) << 24 | UInt64(header[1]) << 16 | UInt64(header[2]) << 8 | UInt64(header[3])
                let typeBytes = Array(header[4..<8])
                // Top-level box FourCC must be printable ASCII (0x20...0x7E)
                guard typeBytes.allSatisfy({ $0 >= 0x20 && $0 <= 0x7E }) else { return false }
                let fourCC = String(bytes: typeBytes, encoding: .ascii) ?? ""

                var boxSize: Int64
                if size32 == 0 {
                    // Box extends to EOF
                    boxSize = fileSize - offset
                } else if size32 == 1 {
                    guard offset + 16 <= fileSize,
                          let ext = try fh.read(upToCount: 8), ext.count == 8 else { return false }
                    let size64 = ext.reduce(UInt64(0)) { ($0 << 8) | UInt64($1) }
                    guard size64 >= 16, size64 <= UInt64(Int64.max) else { return false }
                    boxSize = Int64(size64)
                } else {
                    guard size32 >= 8 else { return false }
                    boxSize = Int64(size32)
                }

                // Truncated box extends past actual EOF -> file was cut off mid-download!
                if boxSize > fileSize - offset {
                    return false
                }
                if ["ftyp", "moov", "mdat", "free", "skip", "wide", "moof", "sidx", "styp", "meta", "udta"].contains(fourCC) {
                    sawKnownBox = true
                }
                if fourCC == "moov" { sawMoov = true }
                if fourCC == "mdat" && boxSize > 16 { sawMdat = true }
                offset += boxSize
            } catch {
                return false
            }
        }
        return sawKnownBox && sawMoov && sawMdat
    }

    /// Unified pre-import integrity gate: validates container completeness, audio stream presence,
    /// tail decodability (catching truncated Xing-MP3/WebM/TS files), inflated 2x AAC headers,
    /// and cross-checks actual playable duration against `expectedDurationSeconds`.
    static func validateDownloadedMedia(
        at url: URL,
        expectedDurationSeconds: Double? = nil,
        requireAudio: Bool = true,
        autoRepairInflatedAAC: Bool = true
    ) -> ValidatedMediaResult? {
        guard url.isFileURL else { return nil }
        let ext = url.pathExtension.lowercased()
        if ["m3u8", "movpkg"].contains(ext) {
            return ValidatedMediaResult(
                durationSeconds: max(0, expectedDurationSeconds ?? 0),
                hasAudio: true,
                hasVideo: false,
                didRepairInflatedHeader: false
            )
        }

        let fileSize = (try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? NSNumber)?.int64Value ?? 0
        let minSize: Int64 = (expectedDurationSeconds ?? 30) < 5 ? 512 : 2048
        guard fileSize >= minSize else { return nil }

        if let fh = try? FileHandle(forReadingFrom: url),
           let head = try? fh.read(upToCount: 512) {
            try? fh.close()
            if WebMediaDownloader.isInvalidMediaPayloadHeader(head) {
                return nil
            }
        } else {
            return nil
        }

        let isMP4Family = ["m4a", "m4b", "mp4", "m4v", "mov"].contains(ext)
        if isMP4Family && !isMP4BoxStructureComplete(at: url) {
            return nil
        }

        var didRepair = false
        guard var info = probeMetadata(for: url) else { return nil }
        if autoRepairInflatedAAC, !info.hasInflatedDurationHeader, ["m4a", "m4b"].contains(ext),
           hasFragmentedMP4Layout(at: url) {
            // The audio itself is fine, so a failed rewrite keeps the original instead of rejecting the download.
            if repairInflatedM4ADurationInPlace(url: url) != nil, let fresh = probeMetadata(for: url) {
                info = fresh
                didRepair = true
            }
        } else if autoRepairInflatedAAC && info.hasInflatedDurationHeader && ["m4a", "m4b"].contains(ext) {
            if let repairedDur = repairInflatedM4ADurationInPlace(url: url),
               let fresh = probeMetadata(for: url),
               !fresh.hasInflatedDurationHeader {
                info = fresh
                didRepair = true
                _ = repairedDur
            } else {
                // Could not repair inflated 2x header cleanly -> reject so fallback takes over.
                return nil
            }
        }
        if requireAudio && !info.hasAudio {
            return nil
        }
        guard let actualDur = info.durationSeconds, actualDur.isFinite, actualDur >= 1.0 else {
            return nil
        }

        // Cross-check actual duration against trustworthy expected duration (> 45s) to block 30s previews,
        // truncated mid-stream downloads, and 2x-length / 1-hour-loop uploads.
        if let expected = expectedDurationSeconds, expected.isFinite, expected > 45.0 {
            if expected >= 60.0 && actualDur <= 35.0 {
                return nil
            }
            if expected < 420.0 && actualDur < expected * 0.70 {
                return nil
            }
            if expected >= 420.0 && actualDur < 60.0 {
                return nil
            }
            if actualDur > expected * 1.45 && (actualDur - expected) > 20.0 {
                return nil
            }
        }

        // Tail decodability check (<5ms): for files > 8s, seek near the end and prove packets actually exist
        // (catches Xing-VBR MP3, WebM/Opus, TS, and corrupt AES-128 truncations whose header claims full length).
        if actualDur > 8.0 {
            if !verifyTailPacketsReadable(at: url, claimedDuration: actualDur) {
                return nil
            }
        }

        return ValidatedMediaResult(
            durationSeconds: actualDur,
            hasAudio: info.hasAudio,
            hasVideo: info.hasVideo,
            didRepairInflatedHeader: didRepair
        )
    }

    /// Seeks near the end of a media file and verifies readable media packets exist in the final 25%.
    private static func verifyTailPacketsReadable(at url: URL, claimedDuration: Double) -> Bool {
        _ = networkInitOnce
        var fmtCtx: UnsafeMutablePointer<AVFormatContext>?
        guard avformat_open_input(&fmtCtx, url.path, nil, nil) == 0, let ctx = fmtCtx else { return false }
        defer {
            var mutableCtx: UnsafeMutablePointer<AVFormatContext>? = ctx
            avformat_close_input(&mutableCtx)
        }
        guard avformat_find_stream_info(ctx, nil) >= 0 else { return false }

        let targetSec = max(1.0, claimedDuration - min(4.0, claimedDuration * 0.12))
        let rawTargetTS = targetSec * Double(AV_TIME_BASE)
        let clampedTargetTS = rawTargetTS.isFinite ? max(0, min(rawTargetTS, Double(Int64.max / 2))) : 0
        let targetTS = Int64(clampedTargetTS)
        if av_seek_frame(ctx, -1, targetTS, AVSEEK_FLAG_BACKWARD) < 0 {
            // Some raw streams don't support byte seeking; allow if file already passed MP4 box / stream check.
            return true
        }
        var pkt = av_packet_alloc()
        defer { av_packet_free(&pkt) }
        guard let pkt else { return true }

        var maxTimestampSec: Double = -1
        var packetsRead = 0
        while packetsRead < 64 && av_read_frame(ctx, pkt) >= 0 {
            let idx = Int(pkt.pointee.stream_index)
            if idx >= 0 && idx < Int(ctx.pointee.nb_streams),
               let st = ctx.pointee.streams[idx] {
                let ts = pkt.pointee.pts != Int64.min ? pkt.pointee.pts : pkt.pointee.dts
                let tb = st.pointee.time_base
                if ts != Int64.min && tb.den > 0 && tb.num > 0 {
                    let sec = Double(ts) * Double(tb.num) / Double(tb.den)
                    if sec.isFinite && sec > maxTimestampSec {
                        maxTimestampSec = sec
                    }
                }
            }
            av_packet_unref(pkt)
            packetsRead += 1
            if maxTimestampSec >= claimedDuration * 0.72 {
                return true
            }
        }
        // Reject if EOF was hit with 0 readable packets at the tail or tail timestamps stop far short of claimed length.
        if packetsRead == 0 { return false }
        if maxTimestampSec >= 0 && maxTimestampSec < claimedDuration * 0.65 {
            return false
        }
        return true
    }

    /// Parses core sample rate and samples-per-frame from an ISO 14496-3 AAC `AudioSpecificConfig`.
    static func parseAACAudioSpecificConfig(
        _ extradata: [UInt8]
    ) -> (coreSampleRate: Int, coreSamplesPerFrame: Int, isExplicitSBR: Bool)? {
        guard extradata.count >= 2 else { return nil }
        let b0 = extradata[0]
        let b1 = extradata[1]
        let audioObjectType = Int((b0 >> 3) & 0x1F)
        // Reject reserved AOT 0 and escape AOT 31 (xHE-AAC/USAC shifts freqIdx by 6 bits).
        guard audioObjectType > 0 && audioObjectType != 31 else { return nil }
        let freqIdx = Int(((b0 & 0x07) << 1) | ((b1 >> 7) & 0x01))
        let table = [96000, 88200, 64000, 48000, 44100, 32000, 24000, 22050, 16000, 12000, 11025, 8000, 7350]
        let coreSampleRate: Int
        if freqIdx < table.count {
            coreSampleRate = table[freqIdx]
        } else if freqIdx == 15, extradata.count >= 5 {
            // 24-bit explicit frequency following the 9-bit header (bits 9..32).
            let r0 = Int(b1 & 0x7F) << 17
            let r1 = Int(extradata[2]) << 9
            let r2 = Int(extradata[3]) << 1
            let r3 = Int((extradata[4] >> 7) & 0x01)
            coreSampleRate = r0 | r1 | r2 | r3
        } else {
            return nil
        }
        guard coreSampleRate > 0 else { return nil }
        let frameLengthFlag = (audioObjectType == 2 && freqIdx != 15) ? ((b1 >> 2) & 0x01) == 1 : false
        let coreSamplesPerFrame = frameLengthFlag ? 960 : 1024
        var isExplicitSBR = (audioObjectType == 5 || audioObjectType == 29)
        // ISO 14496-3 backward-compatible explicit SBR extension: 11-bit syncExtensionType 0x2B7 + 5-bit extAOT==5 + 1-bit sbrPresentFlag==1.
        if !isExplicitSBR && audioObjectType == 2 && freqIdx != 15 && extradata.count >= 5 {
            let syncExt = (Int(extradata[2]) << 3) | Int((extradata[3] >> 5) & 0x07)
            let extAOT = Int(extradata[3] & 0x1F)
            let sbrPresent = ((extradata[4] >> 7) & 0x01) == 1
            if syncExt == 0x2B7 && extAOT == 5 && sbrPresent {
                isExplicitSBR = true
            }
        }
        return (coreSampleRate, coreSamplesPerFrame, isExplicitSBR)
    }

    /// Detects `.m4a` files whose MP4 container header claims ~2x the actual decodable AAC packet length
    /// (typically from HE-AAC SBR timescale/duration doubling, which produces a full track's worth of silence).
    /// Returns the true packet-computed duration in seconds when inflated, or `nil` when healthy.
    static func detectInflatedAACDuration(
        claimedDuration: Double?,
        packetCount: Int64,
        coreSampleRate: Int,
        coreSamplesPerFrame: Int = 1024
    ) -> Double? {
        guard let claimedDuration, claimedDuration.isFinite, claimedDuration > 5.0,
              packetCount > 10, coreSampleRate > 0, coreSamplesPerFrame > 0 else {
            return nil
        }
        let packetDuration = Double(packetCount) * Double(coreSamplesPerFrame) / Double(coreSampleRate)
        guard packetDuration.isFinite, packetDuration > 2.0 else { return nil }
        if claimedDuration > packetDuration * 1.35 && (claimedDuration - packetDuration) > 2.0 {
            return packetDuration
        }
        return nil
    }

    /// True for MP4 files stored as many small fragments (`moof` boxes), which is how YouTube serves its `.m4a` audio.
    /// Their header already states the full length, and Apple's frameworks add the fragments on top of it, so
    /// AVFoundation reports twice the real length. FFmpeg reads the same file correctly.
    static func hasFragmentedMP4Layout(at url: URL) -> Bool {
        guard url.isFileURL, let fh = try? FileHandle(forReadingFrom: url) else { return false }
        defer { try? fh.close() }
        var offset: UInt64 = 0
        // `moof` comes before the first `mdat`, so only the first few boxes matter.
        for _ in 0 ..< 32 {
            guard (try? fh.seek(toOffset: offset)) != nil,
                  let header = try? fh.read(upToCount: 16), header.count >= 8 else { return false }
            let type = String(bytes: header[4 ..< 8], encoding: .ascii) ?? ""
            if type == "moof" { return true }
            if type == "mdat" { return false }
            var size = header[0 ..< 4].reduce(UInt64(0)) { ($0 << 8) | UInt64($1) }
            if size == 1 {
                guard header.count == 16 else { return false }
                size = header[8 ..< 16].reduce(UInt64(0)) { ($0 << 8) | UInt64($1) }
            }
            guard size >= 8, size <= UInt64(Int64.max) - offset else { return false }
            offset += size
        }
        return false
    }

    /// Number and total size of the audio packets in a file whose only stream is audio; `nil` for anything else.
    private static func soleAudioStreamTally(at url: URL) -> (packets: Int, bytes: Int64)? {
        _ = networkInitOnce
        var fmtCtx: UnsafeMutablePointer<AVFormatContext>?
        guard avformat_open_input(&fmtCtx, url.path, nil, nil) == 0, let ctx = fmtCtx else { return nil }
        defer {
            var mutableCtx: UnsafeMutablePointer<AVFormatContext>? = ctx
            avformat_close_input(&mutableCtx)
        }
        guard ctx.pointee.nb_streams == 1,
              ctx.pointee.streams[0]?.pointee.codecpar?.pointee.codec_type == AVMEDIA_TYPE_AUDIO else { return nil }
        var pkt = av_packet_alloc()
        defer { av_packet_free(&pkt) }
        guard let pkt else { return nil }
        var packets = 0
        var bytes: Int64 = 0
        while av_read_frame(ctx, pkt) >= 0 {
            packets += 1
            bytes += Int64(pkt.pointee.size)
            av_packet_unref(pkt)
        }
        return packets > 0 ? (packets, bytes) : nil
    }

    private static let repairCondition = NSCondition()
    private static var pathsBeingRepaired = Set<String>()

    /// Repairs an already-cached `.m4a`/`.m4b` file that shows about twice its real length, by losslessly remuxing it
    /// in-place. Covers inflated duration headers and fragmented files (see `hasFragmentedMP4Layout`).
    /// Returns the true length when a repair was made. The original is untouched unless the copy is proven complete.
    /// - Parameter maxFragmentedBytes: fragmented files above this size are left for a later background pass.
    @discardableResult
    static func repairInflatedM4ADurationInPlace(
        url: URL,
        maxFragmentedBytes: Int64 = .max,
        nonBlocking: Bool = false
    ) -> Double? {
        guard url.isFileURL else { return nil }
        let ext = url.pathExtension.lowercased()
        guard ["m4a", "m4b"].contains(ext) else { return nil }

        // The library pass and a tap on the same song can meet here; the second one waits and finds a healthy file
        // unless `nonBlocking` is true (so main-thread callers return immediately instead of blocking).
        repairCondition.lock()
        if nonBlocking && pathsBeingRepaired.contains(url.path) {
            repairCondition.unlock()
            return nil
        }
        while pathsBeingRepaired.contains(url.path) { repairCondition.wait() }
        pathsBeingRepaired.insert(url.path)
        repairCondition.unlock()
        defer {
            repairCondition.lock()
            pathsBeingRepaired.remove(url.path)
            repairCondition.broadcast()
            repairCondition.unlock()
        }

        guard let info = probeMetadata(for: url),
              let expectedTrueDuration = info.durationSeconds,
              expectedTrueDuration > 2.0 else {
            return nil
        }
        let originalAttributes = try? FileManager.default.attributesOfItem(atPath: url.path)
        var sourceTally: (packets: Int, bytes: Int64)?
        if !info.hasInflatedDurationHeader {
            guard hasFragmentedMP4Layout(at: url),
                  let size = (originalAttributes?[.size] as? NSNumber)?.int64Value, size <= maxFragmentedBytes,
                  isMP4BoxStructureComplete(at: url),
                  let tally = soleAudioStreamTally(at: url) else {
                return nil
            }
            sourceTally = tally
        }

        let tempOut = FileManager.default.temporaryDirectory
            .appendingPathComponent("repair_\(UUID().uuidString).m4a")
        defer { try? FileManager.default.removeItem(at: tempOut) }

        guard remuxAudioTrackToM4A(inputURL: url, outputURL: tempOut),
              let repairedInfo = probeMetadata(for: tempOut),
              !repairedInfo.hasInflatedDurationHeader,
              let repairedDur = repairedInfo.durationSeconds,
              repairedDur > 1.0,
              abs(repairedDur - expectedTrueDuration) <= max(3.0, expectedTrueDuration * 0.05) else {
            return nil
        }
        if let sourceTally {
            guard !hasFragmentedMP4Layout(at: tempOut),
                  let newTally = soleAudioStreamTally(at: tempOut),
                  newTally == sourceTally else {
                return nil
            }
        }
        // The song may have been deleted or renamed meanwhile; don't bring it back.
        guard FileManager.default.fileExists(atPath: url.path) else { return nil }

        do {
            _ = try FileManager.default.replaceItemAt(url, withItemAt: tempOut)
            // The library sorts by this date, so a repaired song must not jump to the top as if newly added.
            if let modified = originalAttributes?[.modificationDate] as? Date {
                try? FileManager.default.setAttributes([.modificationDate: modified], ofItemAtPath: url.path)
            }
            MediaManager.ensureLockScreenReadableProtection(at: url)
            return repairedDur
        } catch {
            return nil
        }
    }

    /// Copies `AV_PKT_DATA_NEW_EXTRADATA` generated by `aac_adtstoasc` on Packet 0 into `outPar.extradata`
    /// so implicit-SBR HE-AAC sample_rate normalization and `expectedAACStep` work on MPEG-TS HLS inputs too.
    private static func applyNewExtradataIfPresent(from pkt: UnsafeMutablePointer<AVPacket>, to outPar: UnsafeMutablePointer<AVCodecParameters>) {
        let count = Int(pkt.pointee.side_data_elems)
        guard count > 0, let sideData = pkt.pointee.side_data else { return }
        for i in 0..<count {
            let sd = sideData[i]
            if sd.type == AV_PKT_DATA_NEW_EXTRADATA, let src = sd.data {
                let sz = Int(sd.size)
                guard sz >= 2, sz <= 4096 else { continue }
                if let alloc = av_mallocz(sz + Int(AV_INPUT_BUFFER_PADDING_SIZE)) {
                    memcpy(alloc, src, sz)
                    if let old = outPar.pointee.extradata {
                        av_free(old)
                    }
                    outPar.pointee.extradata = alloc.assumingMemoryBound(to: UInt8.self)
                    outPar.pointee.extradata_size = Int32(sz)
                }
                return
            }
        }
    }

    /// Normalizes implicit-SBR HE-AAC `sample_rate` on `outPar` to match its 2-byte `AudioSpecificConfig` core rate
    /// BEFORE `avformat_write_header`, returning the parsed AAC config when valid.
    @discardableResult
    private static func normalizeImplicitSBRAACParameters(
        _ outPar: UnsafeMutablePointer<AVCodecParameters>
    ) -> (coreSampleRate: Int, coreSamplesPerFrame: Int, isExplicitSBR: Bool)? {
        guard outPar.pointee.codec_id == AV_CODEC_ID_AAC,
              let extraPtr = outPar.pointee.extradata,
              outPar.pointee.extradata_size >= 2 else {
            return nil
        }
        let bytes = Array(UnsafeBufferPointer(start: extraPtr, count: Int(outPar.pointee.extradata_size)))
        guard let asc = Self.parseAACAudioSpecificConfig(bytes) else { return nil }
        if !asc.isExplicitSBR && Int(outPar.pointee.sample_rate) == asc.coreSampleRate * 2 {
            outPar.pointee.sample_rate = Int32(asc.coreSampleRate)
            outPar.pointee.frame_size = Int32(asc.coreSamplesPerFrame)
        }
        return asc
    }

    private static func extractEmbeddedArtwork(from ctx: UnsafeMutablePointer<AVFormatContext>) -> UIImage? {
        for i in 0 ..< Int(ctx.pointee.nb_streams) {
            if let stream = ctx.pointee.streams[i],
               (stream.pointee.disposition & AV_DISPOSITION_ATTACHED_PIC) != 0 {
                let pkt = stream.pointee.attached_pic
                if let data = pkt.data, pkt.size > 0 {
                    let imgData = Data(bytes: data, count: Int(pkt.size))
                    if let img = UIImage(data: imgData) {
                        return img
                    }
                }
            }
        }
        return nil
    }

    /// Reads only an embedded cover stream (`AV_DISPOSITION_ATTACHED_PIC`), skipping video frame decode.
    static func extractEmbeddedArtwork(from url: URL) -> UIImage? {
        _ = networkInitOnce
        var fmtCtx: UnsafeMutablePointer<AVFormatContext>?
        let target = url.isFileURL ? url.path : url.absoluteString
        guard avformat_open_input(&fmtCtx, target, nil, nil) == 0, let ctx = fmtCtx else {
            return nil
        }
        defer {
            var mutableCtx: UnsafeMutablePointer<AVFormatContext>? = ctx
            avformat_close_input(&mutableCtx)
        }
        guard avformat_find_stream_info(ctx, nil) >= 0 else { return nil }
        return extractEmbeddedArtwork(from: ctx)
    }

    static func extractArtworkOrFrame(from url: URL, at seconds: Double = 1.0, maxDimension: Int = 640) -> UIImage? {
        _ = networkInitOnce
        var fmtCtx: UnsafeMutablePointer<AVFormatContext>?
        let target = url.isFileURL ? url.path : url.absoluteString
        guard avformat_open_input(&fmtCtx, target, nil, nil) == 0, let ctx = fmtCtx else {
            return nil
        }
        defer {
            var mutableCtx: UnsafeMutablePointer<AVFormatContext>? = ctx
            avformat_close_input(&mutableCtx)
        }
        guard avformat_find_stream_info(ctx, nil) >= 0 else { return nil }

        // Check embedded album cover first
        if let embedded = extractEmbeddedArtwork(from: ctx) {
            return embedded
        }

        var videoStreamIdx: Int32 = -1
        for i in 0 ..< Int(ctx.pointee.nb_streams) {
            if let stream = ctx.pointee.streams[i],
               let par = stream.pointee.codecpar,
               par.pointee.codec_type == AVMEDIA_TYPE_VIDEO,
               (stream.pointee.disposition & AV_DISPOSITION_ATTACHED_PIC) == 0 {
                videoStreamIdx = Int32(i)
                break
            }
        }
        guard videoStreamIdx >= 0,
              let stream = ctx.pointee.streams[Int(videoStreamIdx)],
              let codecpar = stream.pointee.codecpar,
              let decoder = avcodec_find_decoder(codecpar.pointee.codec_id) else {
            return nil
        }

        var codecCtx: UnsafeMutablePointer<AVCodecContext>? = avcodec_alloc_context3(decoder)
        guard let decCtx = codecCtx else { return nil }
        defer { avcodec_free_context(&codecCtx) }

        guard avcodec_parameters_to_context(decCtx, codecpar) >= 0,
              avcodec_open2(decCtx, decoder, nil) >= 0 else {
            return nil
        }

        if seconds > 0 {
            let dur = (ctx.pointee.duration != Int64.min && ctx.pointee.duration > 0)
                ? Double(ctx.pointee.duration) / Double(AV_TIME_BASE)
                : 0
            let clampedSec = dur > 0 ? min(seconds, max(0, dur * 0.5)) : seconds
            if clampedSec > 0.2 {
                let seekTarget = Int64(clampedSec * Double(AV_TIME_BASE))
                _ = av_seek_frame(ctx, -1, seekTarget, AVSEEK_FLAG_BACKWARD)
                avcodec_flush_buffers(decCtx)
            }
        }

        var pkt = av_packet_alloc()
        var frame = av_frame_alloc()
        defer {
            av_packet_free(&pkt)
            av_frame_free(&frame)
        }
        guard let pkt, let frame else { return nil }

        var attempts = 0
        while attempts < 180, av_read_frame(ctx, pkt) >= 0 {
            defer { av_packet_unref(pkt) }
            if pkt.pointee.stream_index != videoStreamIdx { continue }
            attempts += 1
            if avcodec_send_packet(decCtx, pkt) >= 0 {
                if avcodec_receive_frame(decCtx, frame) == 0 {
                    return imageFromAVFrame(frame.pointee, maxDimension: maxDimension)
                }
            }
        }
        _ = avcodec_send_packet(decCtx, nil)
        if avcodec_receive_frame(decCtx, frame) == 0 {
            return imageFromAVFrame(frame.pointee, maxDimension: maxDimension)
        }
        return nil
    }

    private static func imageFromAVFrame(_ frame: AVFrame, maxDimension: Int) -> UIImage? {
        let srcW = Int(frame.width)
        let srcH = Int(frame.height)
        guard srcW > 0, srcH > 0, frame.format >= 0 else { return nil }

        let scale = max(srcW, srcH) > maxDimension ? Double(maxDimension) / Double(max(srcW, srcH)) : 1.0
        let dstW = max(2, Int((Double(srcW) * scale).rounded()) & ~1)
        let dstH = max(2, Int((Double(srcH) * scale).rounded()) & ~1)

        guard let swsCtx = sws_getContext(
            Int32(srcW),
            Int32(srcH),
            AVPixelFormat(rawValue: frame.format),
            Int32(dstW),
            Int32(dstH),
            AV_PIX_FMT_RGBA,
            SWS_BILINEAR,
            nil,
            nil,
            nil
        ) else {
            return nil
        }
        defer { sws_freeContext(swsCtx) }

        let bytesPerRow = dstW * 4
        var rgbaBuffer = [UInt8](repeating: 0, count: bytesPerRow * dstH)

        let srcPointers: [UnsafePointer<UInt8>?] = [
            UnsafePointer(frame.data.0),
            UnsafePointer(frame.data.1),
            UnsafePointer(frame.data.2),
            UnsafePointer(frame.data.3)
        ]
        var srcLinesizes: [Int32] = [
            frame.linesize.0,
            frame.linesize.1,
            frame.linesize.2,
            frame.linesize.3
        ]

        rgbaBuffer.withUnsafeMutableBufferPointer { bufPtr in
            var dstPointers: [UnsafeMutablePointer<UInt8>?] = [bufPtr.baseAddress, nil, nil, nil]
            var dstLinesizes: [Int32] = [Int32(bytesPerRow), 0, 0, 0]
            sws_scale(
                swsCtx,
                srcPointers,
                &srcLinesizes,
                0,
                Int32(srcH),
                &dstPointers,
                &dstLinesizes
            )
        }

        let cfData = Data(rgbaBuffer) as CFData
        guard let provider = CGDataProvider(data: cfData) else { return nil }
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        let bitmapInfo = CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue)
        guard let cgImage = CGImage(
            width: dstW,
            height: dstH,
            bitsPerComponent: 8,
            bitsPerPixel: 32,
            bytesPerRow: bytesPerRow,
            space: colorSpace,
            bitmapInfo: bitmapInfo,
            provider: provider,
            decode: nil,
            shouldInterpolate: true,
            intent: .defaultIntent
        ) else {
            return nil
        }
        return UIImage(cgImage: cgImage)
    }

    /// Remuxes an input container (such as MPEG-TS / local HLS / MKV / FLV with compatible H264/HEVC+AAC) into MP4.
    /// Does not require re-encoding. Returns false if codec combination isn't natively valid inside MP4.
    static func remuxToMP4(inputURL: URL, outputURL: URL, allowAllHLSExtensions: Bool = false) -> Bool {
        _ = networkInitOnce
        var inCtx: UnsafeMutablePointer<AVFormatContext>?
        var inOpts: OpaquePointer?
        if allowAllHLSExtensions {
            av_dict_set(&inOpts, "allowed_extensions", "ALL", 0)
            av_dict_set(&inOpts, "protocol_whitelist", "file,crypto,data", 0)
        }

        let inPath = inputURL.isFileURL ? inputURL.path : inputURL.absoluteString
        let openRet = avformat_open_input(&inCtx, inPath, nil, &inOpts)
        av_dict_free(&inOpts)
        guard openRet == 0, let inputFmtCtx = inCtx else { return false }
        defer {
            var ctx: UnsafeMutablePointer<AVFormatContext>? = inputFmtCtx
            avformat_close_input(&ctx)
        }

        guard avformat_find_stream_info(inputFmtCtx, nil) >= 0 else { return false }

        var outCtx: UnsafeMutablePointer<AVFormatContext>?
        let outPath = outputURL.path
        guard avformat_alloc_output_context2(&outCtx, nil, "mp4", outPath) >= 0,
              let outputFmtCtx = outCtx else {
            return false
        }

        var closedCleanly = false
        defer {
            if !closedCleanly {
                if let pb = outputFmtCtx.pointee.pb {
                    var pbCopy: UnsafeMutablePointer<AVIOContext>? = pb
                    avio_closep(&pbCopy)
                    outputFmtCtx.pointee.pb = nil
                }
                avformat_free_context(outputFmtCtx)
            }
        }

        let inputFormatName = inputFmtCtx.pointee.iformat?.pointee.name.flatMap { String(cString: $0) } ?? ""
        let isMPEGTS = inputFormatName.contains("mpegts") || inputFormatName.contains("hls")

        var streamMapping = [Int32: Int32]()
        var aacBSFs = [Int32: UnsafeMutablePointer<AVBSFContext>]()
        defer {
            for bsf in aacBSFs.values {
                var ptr: UnsafeMutablePointer<AVBSFContext>? = bsf
                av_bsf_free(&ptr)
            }
        }

        var nextOutIndex: Int32 = 0
        for i in 0 ..< Int(inputFmtCtx.pointee.nb_streams) {
            guard let inStream = inputFmtCtx.pointee.streams[i],
                  let codecpar = inStream.pointee.codecpar else { continue }
            let type = codecpar.pointee.codec_type
            guard type == AVMEDIA_TYPE_VIDEO || type == AVMEDIA_TYPE_AUDIO else { continue }
            if type == AVMEDIA_TYPE_VIDEO && (inStream.pointee.disposition & AV_DISPOSITION_ATTACHED_PIC) != 0 {
                continue
            }

            let codecID = codecpar.pointee.codec_id
            let supportedInMP4: Bool
            if type == AVMEDIA_TYPE_VIDEO {
                supportedInMP4 = [AV_CODEC_ID_H264, AV_CODEC_ID_HEVC, AV_CODEC_ID_MPEG4].contains(codecID)
            } else {
                supportedInMP4 = [AV_CODEC_ID_AAC, AV_CODEC_ID_MP3, AV_CODEC_ID_ALAC, AV_CODEC_ID_FLAC, AV_CODEC_ID_AC3, AV_CODEC_ID_EAC3].contains(codecID)
            }
            guard supportedInMP4 else { continue }

            guard let outStream = avformat_new_stream(outputFmtCtx, nil) else { continue }
            guard avcodec_parameters_copy(outStream.pointee.codecpar, codecpar) >= 0 else { continue }

            if codecID == AV_CODEC_ID_HEVC {
                outStream.pointee.codecpar.pointee.codec_tag = CMFormatDescription.MediaSubType.hevc.rawValue.bigEndian
            } else {
                outStream.pointee.codecpar.pointee.codec_tag = 0
            }

            if type == AVMEDIA_TYPE_AUDIO && codecID == AV_CODEC_ID_AAC && isMPEGTS,
               let filter = av_bsf_get_by_name("aac_adtstoasc") {
                var bsf: UnsafeMutablePointer<AVBSFContext>?
                if av_bsf_alloc(filter, &bsf) >= 0, let bsf {
                    avcodec_parameters_copy(bsf.pointee.par_in, codecpar)
                    bsf.pointee.time_base_in = inStream.pointee.time_base
                    if av_bsf_init(bsf) >= 0 {
                        avcodec_parameters_copy(outStream.pointee.codecpar, bsf.pointee.par_out)
                        aacBSFs[Int32(i)] = bsf
                    } else {
                        var freePtr: UnsafeMutablePointer<AVBSFContext>? = bsf
                        av_bsf_free(&freePtr)
                    }
                }
            }

            streamMapping[Int32(i)] = nextOutIndex
            nextOutIndex += 1
        }

        guard nextOutIndex > 0 else { return false }

        // Copy container-level metadata tags (title/artist/album) cleanly.
        _ = av_dict_copy(&outputFmtCtx.pointee.metadata, inputFmtCtx.pointee.metadata, 0)

        // Normalize implicit-SBR HE-AAC on any audio stream whose extradata is already available.
        for (_, outIndex) in streamMapping {
            if let outStream = outputFmtCtx.pointee.streams[Int(outIndex)],
               let outPar = outStream.pointee.codecpar,
               outPar.pointee.codec_type == AVMEDIA_TYPE_AUDIO {
                Self.normalizeImplicitSBRAACParameters(outPar)
            }
        }

        if let flags = outputFmtCtx.pointee.oformat?.pointee.flags, (flags & AVFMT_NOFILE) == 0 {
            var pb: UnsafeMutablePointer<AVIOContext>?
            guard avio_open(&pb, outPath, AVIO_FLAG_WRITE) >= 0 else {
                return false
            }
            outputFmtCtx.pointee.pb = pb
        }

        var muxOpts: OpaquePointer?
        av_dict_set(&muxOpts, "movflags", "+faststart", 0)
        let hdrRet = avformat_write_header(outputFmtCtx, &muxOpts)
        av_dict_free(&muxOpts)
        guard hdrRet >= 0 else {
            return false
        }

        var pkt = av_packet_alloc()
        defer { av_packet_free(&pkt) }
        guard let pkt else { return false }

        var lastDtsByOutStream = [Int32: Int64]()
        var nextDtsByOutStream = [Int32: Int64]()
        var dtsOffsetByOutStream = [Int32: Int64]()
        var writtenCount: Int64 = 0
        var writeFailed = false

        while av_read_frame(inputFmtCtx, pkt) >= 0 {
            let inIndex = pkt.pointee.stream_index
            guard let outIndex = streamMapping[inIndex],
                  let inStream = inputFmtCtx.pointee.streams[Int(inIndex)],
                  let outStream = outputFmtCtx.pointee.streams[Int(outIndex)] else {
                av_packet_unref(pkt)
                continue
            }
            let fallbackStep = Self.fallbackPacketDuration(for: outStream)

            if let bsf = aacBSFs[inIndex] {
                if av_bsf_send_packet(bsf, pkt) >= 0 {
                    av_packet_unref(pkt)
                    while av_bsf_receive_packet(bsf, pkt) >= 0 {
                        if dtsOffsetByOutStream[outIndex] == nil && pkt.pointee.dts != Int64.min {
                            let scaledFirst = av_rescale_q(pkt.pointee.dts, bsf.pointee.time_base_out, outStream.pointee.time_base)
                            dtsOffsetByOutStream[outIndex] = scaledFirst > 0 ? scaledFirst : 0
                        }
                        if !writeRescaledPacket(
                            pkt,
                            inTimeBase: bsf.pointee.time_base_out,
                            outTimeBase: outStream.pointee.time_base,
                            outIndex: outIndex,
                            outCtx: outputFmtCtx,
                            lastDtsByOutStream: &lastDtsByOutStream,
                            nextDtsByOutStream: &nextDtsByOutStream,
                            fallbackDuration: fallbackStep,
                            dtsOffset: dtsOffsetByOutStream[outIndex] ?? 0
                        ) {
                            writeFailed = true
                        } else {
                            writtenCount += 1
                        }
                        av_packet_unref(pkt)
                        if writeFailed { break }
                    }
                } else {
                    av_packet_unref(pkt)
                }
            } else {
                if dtsOffsetByOutStream[outIndex] == nil && pkt.pointee.dts != Int64.min {
                    let scaledFirst = av_rescale_q(pkt.pointee.dts, inStream.pointee.time_base, outStream.pointee.time_base)
                    dtsOffsetByOutStream[outIndex] = scaledFirst > 0 ? scaledFirst : 0
                }
                if !writeRescaledPacket(
                    pkt,
                    inTimeBase: inStream.pointee.time_base,
                    outTimeBase: outStream.pointee.time_base,
                    outIndex: outIndex,
                    outCtx: outputFmtCtx,
                    lastDtsByOutStream: &lastDtsByOutStream,
                    nextDtsByOutStream: &nextDtsByOutStream,
                    fallbackDuration: fallbackStep,
                    dtsOffset: dtsOffsetByOutStream[outIndex] ?? 0
                ) {
                    writeFailed = true
                } else {
                    writtenCount += 1
                }
                av_packet_unref(pkt)
            }
            if writeFailed { break }
        }

        // Flush any buffered BSF packets at EOF.
        if !writeFailed {
            for (inIndex, bsf) in aacBSFs {
                guard let outIndex = streamMapping[inIndex],
                      let outStream = outputFmtCtx.pointee.streams[Int(outIndex)] else { continue }
                let fallbackStep = Self.fallbackPacketDuration(for: outStream)
                if av_bsf_send_packet(bsf, nil) >= 0 {
                    while av_bsf_receive_packet(bsf, pkt) >= 0 {
                        if writeRescaledPacket(
                            pkt,
                            inTimeBase: bsf.pointee.time_base_out,
                            outTimeBase: outStream.pointee.time_base,
                            outIndex: outIndex,
                            outCtx: outputFmtCtx,
                            lastDtsByOutStream: &lastDtsByOutStream,
                            nextDtsByOutStream: &nextDtsByOutStream,
                            fallbackDuration: fallbackStep,
                            dtsOffset: dtsOffsetByOutStream[outIndex] ?? 0
                        ) {
                            writtenCount += 1
                        } else {
                            writeFailed = true
                        }
                        av_packet_unref(pkt)
                        if writeFailed { break }
                    }
                }
                if writeFailed { break }
            }
        }

        guard !writeFailed, writtenCount > 0 else { return false }
        let trailerRet = av_write_trailer(outputFmtCtx)
        if let pb = outputFmtCtx.pointee.pb {
            var pbCopy: UnsafeMutablePointer<AVIOContext>? = pb
            avio_closep(&pbCopy)
            outputFmtCtx.pointee.pb = nil
        }
        avformat_free_context(outputFmtCtx)
        closedCleanly = true
        return trailerRet >= 0
    }

    private static func fallbackPacketDuration(for outStream: UnsafeMutablePointer<AVStream>) -> Int64 {
        guard let par = outStream.pointee.codecpar else { return 1 }
        if par.pointee.codec_type == AVMEDIA_TYPE_AUDIO, par.pointee.sample_rate > 0 {
            let samplesPerFrame = Int64(par.pointee.frame_size > 0 ? par.pointee.frame_size : 1024)
            let scaled = av_rescale_q(
                samplesPerFrame,
                AVRational(num: 1, den: par.pointee.sample_rate),
                outStream.pointee.time_base
            )
            return max(1, scaled)
        }
        return 1
    }

    @discardableResult
    private static func writeRescaledPacket(
        _ pkt: UnsafeMutablePointer<AVPacket>,
        inTimeBase: AVRational,
        outTimeBase: AVRational,
        outIndex: Int32,
        outCtx: UnsafeMutablePointer<AVFormatContext>,
        lastDtsByOutStream: inout [Int32: Int64],
        nextDtsByOutStream: inout [Int32: Int64],
        fallbackDuration: Int64 = 1,
        dtsOffset: Int64 = 0
    ) -> Bool {
        av_packet_rescale_ts(pkt, inTimeBase, outTimeBase)
        pkt.pointee.stream_index = outIndex
        pkt.pointee.pos = -1

        let rawStep = pkt.pointee.duration > 0 ? pkt.pointee.duration : max(1, fallbackDuration)
        let origPtsDelta: Int64? = (pkt.pointee.dts != Int64.min && pkt.pointee.pts != Int64.min && pkt.pointee.pts >= pkt.pointee.dts)
            ? min(pkt.pointee.pts - pkt.pointee.dts, max(rawStep * 16, 90_000))
            : nil

        if pkt.pointee.dts == Int64.min {
            pkt.pointee.dts = nextDtsByOutStream[outIndex] ?? 0
            if pkt.pointee.pts != Int64.min && dtsOffset != 0 {
                pkt.pointee.pts -= dtsOffset
            }
        } else if dtsOffset != 0 {
            pkt.pointee.dts -= dtsOffset
            if pkt.pointee.pts != Int64.min {
                pkt.pointee.pts -= dtsOffset
            }
        }
        if let prevDts = lastDtsByOutStream[outIndex], pkt.pointee.dts <= prevDts {
            // Advance by a full frame step (not +1 tick = 0.02ms!) so concatenated HLS/TS PTS resets
            // never crush subsequent segments into an unplayable truncated tail.
            let desired = nextDtsByOutStream[outIndex] ?? (prevDts + max(1, rawStep))
            pkt.pointee.dts = max(prevDts + 1, desired)
            if let delta = origPtsDelta {
                pkt.pointee.pts = pkt.pointee.dts + delta
            } else {
                pkt.pointee.pts = pkt.pointee.dts
            }
        }
        if pkt.pointee.pts == Int64.min || pkt.pointee.pts < pkt.pointee.dts {
            pkt.pointee.pts = pkt.pointee.dts
        }
        let step = pkt.pointee.duration > 0 ? pkt.pointee.duration : max(1, fallbackDuration)
        if pkt.pointee.duration <= 0 {
            pkt.pointee.duration = step
        }
        lastDtsByOutStream[outIndex] = pkt.pointee.dts
        nextDtsByOutStream[outIndex] = pkt.pointee.dts + step

        return av_interleaved_write_frame(outCtx, pkt) >= 0
    }

    private static func readDictionary(_ dict: OpaquePointer?) -> [String: String] {
        guard let dict else { return [:] }
        var result: [String: String] = [:]
        var entry: UnsafeMutablePointer<AVDictionaryEntry>?
        while true {
            entry = av_dict_get(dict, "", entry, AV_DICT_IGNORE_SUFFIX)
            guard let current = entry else { break }
            if let keyPtr = current.pointee.key, let valPtr = current.pointee.value {
                let key = String(cString: keyPtr).lowercased()
                let value = String(cString: valPtr)
                result[key] = value
            }
        }
        return result
    }

    /// Decodes any FFmpeg-readable audio track (including `.webm` Opus/Vorbis, FLAC, OGG, MP3, MKV)
    /// into a standard 16-bit interleaved PCM `.wav` readable by `AVFoundation` / `WhisperKit` / `SFSpeechRecognizer`.
    static func decodeAudioToWAV(inputURL: URL, outputURL: URL, maxSeconds: Double = 900) -> Bool {
        _ = networkInitOnce
        var inCtx: UnsafeMutablePointer<AVFormatContext>?
        guard avformat_open_input(&inCtx, inputURL.path, nil, nil) == 0, let inputFmtCtx = inCtx else {
            return false
        }
        defer {
            var ctx: UnsafeMutablePointer<AVFormatContext>? = inputFmtCtx
            avformat_close_input(&ctx)
        }
        guard avformat_find_stream_info(inputFmtCtx, nil) >= 0 else { return false }

        var audioStreamIndex: Int32 = -1
        for i in 0 ..< Int(inputFmtCtx.pointee.nb_streams) {
            if let st = inputFmtCtx.pointee.streams[i],
               let par = st.pointee.codecpar,
               par.pointee.codec_type == AVMEDIA_TYPE_AUDIO {
                audioStreamIndex = Int32(i)
                break
            }
        }
        guard audioStreamIndex >= 0,
              let inStream = inputFmtCtx.pointee.streams[Int(audioStreamIndex)],
              let par = inStream.pointee.codecpar,
              let decoder = avcodec_find_decoder(par.pointee.codec_id),
              let allocatedCtx = avcodec_alloc_context3(decoder) else {
            return false
        }
        var decCtx: UnsafeMutablePointer<AVCodecContext>? = allocatedCtx
        defer { avcodec_free_context(&decCtx) }

        guard avcodec_parameters_to_context(allocatedCtx, par) >= 0,
              avcodec_open2(allocatedCtx, decoder, nil) >= 0 else {
            return false
        }

        var pkt = av_packet_alloc()
        var frame = av_frame_alloc()
        defer {
            av_packet_free(&pkt)
            av_frame_free(&frame)
        }
        guard let pkt, let frame else { return false }

        try? FileManager.default.removeItem(at: outputURL)
        FileManager.default.createFile(atPath: outputURL.path, contents: nil)
        guard let fh = try? FileHandle(forWritingTo: outputURL) else { return false }

        var wroteHeader = false
        var outChannels = 2
        var outSampleRate = 44100
        var writtenBytes: UInt64 = 0
        var writtenFrames: Int64 = 0
        var maxFrames: Int64 = Int64(44100.0 * maxSeconds)
        var succeeded = false

        defer {
            try? fh.close()
            if !succeeded {
                try? FileManager.default.removeItem(at: outputURL)
            }
        }

        func appendLE32(_ v: UInt32, into data: inout Data) {
            var le = v.littleEndian
            data.append(Data(bytes: &le, count: 4))
        }
        func appendLE16(_ v: UInt16, into data: inout Data) {
            var le = v.littleEndian
            data.append(Data(bytes: &le, count: 2))
        }

        func writePCMFrame(_ f: UnsafeMutablePointer<AVFrame>) -> Bool {
            let sr = min(384_000, max(8000, Int(f.pointee.sample_rate)))
            let srcCh = max(1, Int(f.pointee.ch_layout.nb_channels))
            let nSamples = Int(f.pointee.nb_samples)
            guard nSamples > 0 else { return true }

            if !wroteHeader {
                outChannels = min(2, srcCh)
                outSampleRate = sr
                maxFrames = Int64(Double(sr) * maxSeconds)
                var header = Data(capacity: 44)
                header.append(contentsOf: [0x52, 0x49, 0x46, 0x46]) // "RIFF"
                appendLE32(36, into: &header)
                header.append(contentsOf: [0x57, 0x41, 0x56, 0x45]) // "WAVE"
                header.append(contentsOf: [0x66, 0x6D, 0x74, 0x20]) // "fmt "
                appendLE32(16, into: &header)
                appendLE16(1, into: &header) // PCM
                appendLE16(UInt16(outChannels), into: &header)
                appendLE32(UInt32(outSampleRate), into: &header)
                appendLE32(UInt32(outSampleRate * outChannels * 2), into: &header)
                appendLE16(UInt16(outChannels * 2), into: &header)
                appendLE16(16, into: &header)
                header.append(contentsOf: [0x64, 0x61, 0x74, 0x61]) // "data"
                appendLE32(0, into: &header)
                do {
                    try fh.write(contentsOf: header)
                } catch {
                    return false
                }
                wroteHeader = true
            }

            let remaining = Int(max(0, maxFrames - writtenFrames))
            let count = min(nSamples, remaining)
            guard count > 0,
                  srcCh > 0,
                  outChannels > 0,
                  let extData = f.pointee.extended_data,
                  let rawPlane0 = extData[0] else { return true }
            let rawPlane1 = (outChannels > 1 && srcCh > 1) ? extData[1] : nil

            @inline(__always)
            func clampI16(_ x: Double) -> Int16 {
                guard x.isFinite else { return 0 }
                let c = max(-1.0, min(1.0, x))
                return Int16((c * 32767.0).rounded())
            }

            let fmt = AVSampleFormat(rawValue: f.pointee.format)
            var outI16 = [Int16](repeating: 0, count: count * outChannels)

            switch fmt {
            case AV_SAMPLE_FMT_FLTP:
                let ch0 = UnsafeRawPointer(rawPlane0).assumingMemoryBound(to: Float.self)
                let ch1 = rawPlane1.map { UnsafeRawPointer($0).assumingMemoryBound(to: Float.self) } ?? ch0
                for s in 0..<count {
                    outI16[s * outChannels] = clampI16(Double(ch0[s]))
                    if outChannels > 1 { outI16[s * outChannels + 1] = clampI16(Double(ch1[s])) }
                }
            case AV_SAMPLE_FMT_FLT:
                let buf = UnsafeRawPointer(rawPlane0).assumingMemoryBound(to: Float.self)
                for s in 0..<count {
                    outI16[s * outChannels] = clampI16(Double(buf[s * srcCh]))
                    if outChannels > 1 {
                        let rIdx = srcCh > 1 ? s * srcCh + 1 : s * srcCh
                        outI16[s * outChannels + 1] = clampI16(Double(buf[rIdx]))
                    }
                }
            case AV_SAMPLE_FMT_S16P:
                let ch0 = UnsafeRawPointer(rawPlane0).assumingMemoryBound(to: Int16.self)
                let ch1 = rawPlane1.map { UnsafeRawPointer($0).assumingMemoryBound(to: Int16.self) } ?? ch0
                for s in 0..<count {
                    outI16[s * outChannels] = ch0[s]
                    if outChannels > 1 { outI16[s * outChannels + 1] = ch1[s] }
                }
            case AV_SAMPLE_FMT_S16:
                let buf = UnsafeRawPointer(rawPlane0).assumingMemoryBound(to: Int16.self)
                for s in 0..<count {
                    outI16[s * outChannels] = buf[s * srcCh]
                    if outChannels > 1 {
                        let rIdx = srcCh > 1 ? s * srcCh + 1 : s * srcCh
                        outI16[s * outChannels + 1] = buf[rIdx]
                    }
                }
            case AV_SAMPLE_FMT_S32P:
                let ch0 = UnsafeRawPointer(rawPlane0).assumingMemoryBound(to: Int32.self)
                let ch1 = rawPlane1.map { UnsafeRawPointer($0).assumingMemoryBound(to: Int32.self) } ?? ch0
                for s in 0..<count {
                    outI16[s * outChannels] = clampI16(Double(ch0[s]) / 2147483648.0)
                    if outChannels > 1 { outI16[s * outChannels + 1] = clampI16(Double(ch1[s]) / 2147483648.0) }
                }
            case AV_SAMPLE_FMT_S32:
                let buf = UnsafeRawPointer(rawPlane0).assumingMemoryBound(to: Int32.self)
                for s in 0..<count {
                    outI16[s * outChannels] = clampI16(Double(buf[s * srcCh]) / 2147483648.0)
                    if outChannels > 1 {
                        let rIdx = srcCh > 1 ? s * srcCh + 1 : s * srcCh
                        outI16[s * outChannels + 1] = clampI16(Double(buf[rIdx]) / 2147483648.0)
                    }
                }
            case AV_SAMPLE_FMT_DBLP:
                let ch0 = UnsafeRawPointer(rawPlane0).assumingMemoryBound(to: Double.self)
                let ch1 = rawPlane1.map { UnsafeRawPointer($0).assumingMemoryBound(to: Double.self) } ?? ch0
                for s in 0..<count {
                    outI16[s * outChannels] = clampI16(ch0[s])
                    if outChannels > 1 { outI16[s * outChannels + 1] = clampI16(ch1[s]) }
                }
            case AV_SAMPLE_FMT_DBL:
                let buf = UnsafeRawPointer(rawPlane0).assumingMemoryBound(to: Double.self)
                for s in 0..<count {
                    outI16[s * outChannels] = clampI16(buf[s * srcCh])
                    if outChannels > 1 {
                        let rIdx = srcCh > 1 ? s * srcCh + 1 : s * srcCh
                        outI16[s * outChannels + 1] = clampI16(buf[rIdx])
                    }
                }
            case AV_SAMPLE_FMT_U8P:
                let ch0 = UnsafeRawPointer(rawPlane0).assumingMemoryBound(to: UInt8.self)
                let ch1 = rawPlane1.map { UnsafeRawPointer($0).assumingMemoryBound(to: UInt8.self) } ?? ch0
                for s in 0..<count {
                    outI16[s * outChannels] = Int16(Int(ch0[s]) - 128) * 256
                    if outChannels > 1 { outI16[s * outChannels + 1] = Int16(Int(ch1[s]) - 128) * 256 }
                }
            case AV_SAMPLE_FMT_U8:
                let buf = UnsafeRawPointer(rawPlane0).assumingMemoryBound(to: UInt8.self)
                for s in 0..<count {
                    outI16[s * outChannels] = Int16(Int(buf[s * srcCh]) - 128) * 256
                    if outChannels > 1 {
                        let rIdx = srcCh > 1 ? s * srcCh + 1 : s * srcCh
                        outI16[s * outChannels + 1] = Int16(Int(buf[rIdx]) - 128) * 256
                    }
                }
            default:
                return true
            }

            do {
                try outI16.withUnsafeBytes { rawBuf in
                    if let base = rawBuf.baseAddress {
                        let bytesToWrite = rawBuf.count
                        try fh.write(contentsOf: Data(bytes: base, count: bytesToWrite))
                        writtenBytes += UInt64(bytesToWrite)
                        writtenFrames += Int64(count)
                    }
                }
            } catch {
                return false
            }
            return true
        }

        while av_read_frame(inputFmtCtx, pkt) >= 0 {
            if pkt.pointee.stream_index == audioStreamIndex {
                if avcodec_send_packet(allocatedCtx, pkt) >= 0 {
                    while avcodec_receive_frame(allocatedCtx, frame) >= 0 {
                        let ok = writePCMFrame(frame)
                        av_frame_unref(frame)
                        if !ok {
                            av_packet_unref(pkt)
                            return false
                        }
                        if writtenFrames >= maxFrames { break }
                    }
                }
            }
            av_packet_unref(pkt)
            if writtenFrames >= maxFrames { break }
        }
        // Flush buffered decoder frames.
        if writtenFrames < maxFrames && avcodec_send_packet(allocatedCtx, nil) >= 0 {
            while avcodec_receive_frame(allocatedCtx, frame) >= 0 {
                let ok = writePCMFrame(frame)
                av_frame_unref(frame)
                if !ok { return false }
                if writtenFrames >= maxFrames { break }
            }
        }

        guard wroteHeader, writtenBytes > 0 else { return false }
        let safeDataBytes = UInt32(min(writtenBytes, UInt64(UInt32.max - 36)))
        let safeRiffSize = safeDataBytes &+ 36
        var dSize = Data(); appendLE32(safeDataBytes, into: &dSize)
        var rSize = Data(); appendLE32(safeRiffSize, into: &rSize)
        do {
            try fh.seek(toOffset: 4)
            try fh.write(contentsOf: rSize)
            try fh.seek(toOffset: 40)
            try fh.write(contentsOf: dSize)
        } catch {
            return false
        }
        succeeded = true
        return true
    }

    static func remuxAudioTrackToM4A(inputURL: URL, outputURL: URL) -> Bool {
        _ = networkInitOnce
        var inCtx: UnsafeMutablePointer<AVFormatContext>?
        guard avformat_open_input(&inCtx, inputURL.path, nil, nil) == 0, let inputFmtCtx = inCtx else {
            return false
        }
        defer {
            var ctx: UnsafeMutablePointer<AVFormatContext>? = inputFmtCtx
            avformat_close_input(&ctx)
        }
        guard avformat_find_stream_info(inputFmtCtx, nil) >= 0 else { return false }

        var audioStreamIndex: Int32 = -1
        for i in 0 ..< Int(inputFmtCtx.pointee.nb_streams) {
            if let st = inputFmtCtx.pointee.streams[i],
               let par = st.pointee.codecpar,
               par.pointee.codec_type == AVMEDIA_TYPE_AUDIO,
               [AV_CODEC_ID_AAC, AV_CODEC_ID_ALAC].contains(par.pointee.codec_id) {
                audioStreamIndex = Int32(i)
                break
            }
        }
        guard audioStreamIndex >= 0,
              let inStream = inputFmtCtx.pointee.streams[Int(audioStreamIndex)],
              let inPar = inStream.pointee.codecpar else {
            return false
        }

        var outCtx: UnsafeMutablePointer<AVFormatContext>?
        guard avformat_alloc_output_context2(&outCtx, nil, "mp4", outputURL.path) >= 0,
              let outputFmtCtx = outCtx else {
            return false
        }

        var closedCleanly = false
        defer {
            if !closedCleanly {
                if let pb = outputFmtCtx.pointee.pb {
                    var pbCopy: UnsafeMutablePointer<AVIOContext>? = pb
                    avio_closep(&pbCopy)
                    outputFmtCtx.pointee.pb = nil
                }
                avformat_free_context(outputFmtCtx)
            }
        }

        guard let outStream = avformat_new_stream(outputFmtCtx, nil),
              avcodec_parameters_copy(outStream.pointee.codecpar, inPar) >= 0 else {
            return false
        }
        outStream.pointee.codecpar.pointee.codec_tag = 0
        _ = av_dict_copy(&outputFmtCtx.pointee.metadata, inputFmtCtx.pointee.metadata, 0)

        let inFormatName = inputFmtCtx.pointee.iformat?.pointee.name.flatMap { String(cString: $0) } ?? ""
        let needsADTSFilter = inPar.pointee.codec_id == AV_CODEC_ID_AAC
            && (inFormatName.contains("mpegts") || inFormatName.contains("hls") || inFormatName == "aac")
        var audioBSF: UnsafeMutablePointer<AVBSFContext>?
        defer {
            if let bsf = audioBSF {
                var freePtr: UnsafeMutablePointer<AVBSFContext>? = bsf
                av_bsf_free(&freePtr)
            }
        }
        if needsADTSFilter, let filter = av_bsf_get_by_name("aac_adtstoasc") {
            var bsf: UnsafeMutablePointer<AVBSFContext>?
            if av_bsf_alloc(filter, &bsf) >= 0, let bsf {
                avcodec_parameters_copy(bsf.pointee.par_in, inPar)
                bsf.pointee.time_base_in = inStream.pointee.time_base
                if av_bsf_init(bsf) >= 0 {
                    avcodec_parameters_copy(outStream.pointee.codecpar, bsf.pointee.par_out)
                    audioBSF = bsf
                } else {
                    var freePtr: UnsafeMutablePointer<AVBSFContext>? = bsf
                    av_bsf_free(&freePtr)
                }
            }
        }

        var pkt = av_packet_alloc()
        defer { av_packet_free(&pkt) }
        guard let pkt else { return false }

        // Packet-0 BSF priming: `aac_adtstoasc` only generates the 2-byte AudioSpecificConfig on Packet 0
        // (via `AV_PKT_DATA_NEW_EXTRADATA`). Prime Packet 0 BEFORE `avformat_write_header` so implicit-SBR
        // HE-AAC sample_rate normalization and exact `expectedAACStep` work on MPEG-TS HLS inputs too!
        var primedAudioPackets: [UnsafeMutablePointer<AVPacket>] = []
        defer {
            for p in primedAudioPackets {
                var copy: UnsafeMutablePointer<AVPacket>? = p
                av_packet_free(&copy)
            }
        }
        if let audioBSF, let outPar = outStream.pointee.codecpar, outPar.pointee.extradata == nil {
            while av_read_frame(inputFmtCtx, pkt) >= 0 {
                if pkt.pointee.stream_index == audioStreamIndex {
                    if av_bsf_send_packet(audioBSF, pkt) >= 0 {
                        av_packet_unref(pkt)
                        while av_bsf_receive_packet(audioBSF, pkt) >= 0 {
                            Self.applyNewExtradataIfPresent(from: pkt, to: outPar)
                            if let cloned = av_packet_clone(pkt) {
                                primedAudioPackets.append(cloned)
                            }
                            av_packet_unref(pkt)
                        }
                        if !primedAudioPackets.isEmpty { break }
                    } else {
                        av_packet_unref(pkt)
                    }
                } else {
                    av_packet_unref(pkt)
                }
            }
        }

        // Normalize implicit-SBR HE-AAC sample_rate to match the 2-byte AudioSpecificConfig core rate
        // BEFORE writing the MP4 header so mdhd.timescale matches esds and never produces a 2x duration header.
        let parsedOutAAC = outStream.pointee.codecpar.flatMap { Self.normalizeImplicitSBRAACParameters($0) }

        if let flags = outputFmtCtx.pointee.oformat?.pointee.flags, (flags & AVFMT_NOFILE) == 0 {
            var pb: UnsafeMutablePointer<AVIOContext>?
            guard avio_open(&pb, outputURL.path, AVIO_FLAG_WRITE) >= 0 else { return false }
            outputFmtCtx.pointee.pb = pb
        }

        var muxOpts: OpaquePointer?
        av_dict_set(&muxOpts, "movflags", "+faststart", 0)
        let hdrRet = avformat_write_header(outputFmtCtx, &muxOpts)
        av_dict_free(&muxOpts)
        guard hdrRet >= 0 else { return false }

        var lastDts = [Int32: Int64]()
        var nextDts = [Int32: Int64]()
        let audioFallbackStep = Self.fallbackPacketDuration(for: outStream)
        let expectedAACStep: Int64? = parsedOutAAC.map { asc in
            max(1, av_rescale_q(
                Int64(asc.coreSamplesPerFrame),
                AVRational(num: 1, den: Int32(asc.coreSampleRate)),
                outStream.pointee.time_base
            ))
        }
        var aacPacketIndex: Int64 = 0
        var writtenCount: Int64 = 0
        var audioDtsOffset: Int64?
        var writeFailed = false

        func emitAudioPacket(_ packet: UnsafeMutablePointer<AVPacket>, inTB: AVRational) -> Bool {
            if let step = expectedAACStep {
                packet.pointee.stream_index = 0
                packet.pointee.pos = -1
                packet.pointee.dts = aacPacketIndex * step
                packet.pointee.pts = packet.pointee.dts
                packet.pointee.duration = step
                aacPacketIndex += 1
                let ok = av_interleaved_write_frame(outputFmtCtx, packet) >= 0
                if ok { writtenCount += 1 }
                return ok
            } else {
                if audioDtsOffset == nil && packet.pointee.dts != Int64.min {
                    let scaledFirst = av_rescale_q(packet.pointee.dts, inTB, outStream.pointee.time_base)
                    audioDtsOffset = scaledFirst > 0 ? scaledFirst : 0
                }
                let ok = writeRescaledPacket(
                    packet,
                    inTimeBase: inTB,
                    outTimeBase: outStream.pointee.time_base,
                    outIndex: 0,
                    outCtx: outputFmtCtx,
                    lastDtsByOutStream: &lastDts,
                    nextDtsByOutStream: &nextDts,
                    fallbackDuration: audioFallbackStep,
                    dtsOffset: audioDtsOffset ?? 0
                )
                if ok { writtenCount += 1 }
                return ok
            }
        }

        // Write any Packet-0 primed BSF packets first.
        if let audioBSF {
            for primed in primedAudioPackets {
                if !emitAudioPacket(primed, inTB: audioBSF.pointee.time_base_out) {
                    writeFailed = true
                    break
                }
            }
        }

        while !writeFailed && av_read_frame(inputFmtCtx, pkt) >= 0 {
            if pkt.pointee.stream_index == audioStreamIndex {
                if let audioBSF {
                    if av_bsf_send_packet(audioBSF, pkt) >= 0 {
                        av_packet_unref(pkt)
                        while av_bsf_receive_packet(audioBSF, pkt) >= 0 {
                            if !emitAudioPacket(pkt, inTB: audioBSF.pointee.time_base_out) {
                                writeFailed = true
                            }
                            av_packet_unref(pkt)
                            if writeFailed { break }
                        }
                    } else {
                        av_packet_unref(pkt)
                    }
                } else {
                    if !emitAudioPacket(pkt, inTB: inStream.pointee.time_base) {
                        writeFailed = true
                    }
                    av_packet_unref(pkt)
                }
            } else {
                av_packet_unref(pkt)
            }
        }

        // Flush any buffered packets inside `aac_adtstoasc` at EOF.
        if !writeFailed, let audioBSF, av_bsf_send_packet(audioBSF, nil) >= 0 {
            while av_bsf_receive_packet(audioBSF, pkt) >= 0 {
                if !emitAudioPacket(pkt, inTB: audioBSF.pointee.time_base_out) {
                    writeFailed = true
                }
                av_packet_unref(pkt)
                if writeFailed { break }
            }
        }

        guard !writeFailed, writtenCount > 0 else { return false }
        let trailerRet = av_write_trailer(outputFmtCtx)
        if let pb = outputFmtCtx.pointee.pb {
            var pbCopy: UnsafeMutablePointer<AVIOContext>? = pb
            avio_closep(&pbCopy)
            outputFmtCtx.pointee.pb = nil
        }
        avformat_free_context(outputFmtCtx)
        closedCleanly = true
        return trailerRet >= 0
    }

    /// Losslessly muxes a separate video stream and audio stream (e.g. adaptive HD MP4 + M4A) into one synced MP4.
    static func muxVideoAndAudioToMP4(videoURL: URL, audioURL: URL, outputURL: URL) -> Bool {
        _ = networkInitOnce
        var videoCtx: UnsafeMutablePointer<AVFormatContext>?
        var audioCtx: UnsafeMutablePointer<AVFormatContext>?

        guard avformat_open_input(&videoCtx, videoURL.path, nil, nil) == 0, let vFmtCtx = videoCtx else { return false }
        defer {
            var ctx: UnsafeMutablePointer<AVFormatContext>? = vFmtCtx
            avformat_close_input(&ctx)
        }

        guard avformat_open_input(&audioCtx, audioURL.path, nil, nil) == 0, let aFmtCtx = audioCtx else { return false }
        defer {
            var ctx: UnsafeMutablePointer<AVFormatContext>? = aFmtCtx
            avformat_close_input(&ctx)
        }

        guard avformat_find_stream_info(vFmtCtx, nil) >= 0,
              avformat_find_stream_info(aFmtCtx, nil) >= 0 else {
            return false
        }

        var inVideoIdx: Int32 = -1
        for i in 0 ..< Int(vFmtCtx.pointee.nb_streams) {
            if let st = vFmtCtx.pointee.streams[i],
               let par = st.pointee.codecpar,
               par.pointee.codec_type == AVMEDIA_TYPE_VIDEO,
               [AV_CODEC_ID_H264, AV_CODEC_ID_HEVC, AV_CODEC_ID_MPEG4].contains(par.pointee.codec_id) {
                inVideoIdx = Int32(i)
                break
            }
        }

        var inAudioIdx: Int32 = -1
        for i in 0 ..< Int(aFmtCtx.pointee.nb_streams) {
            if let st = aFmtCtx.pointee.streams[i],
               let par = st.pointee.codecpar,
               par.pointee.codec_type == AVMEDIA_TYPE_AUDIO,
               [AV_CODEC_ID_AAC, AV_CODEC_ID_MP3, AV_CODEC_ID_ALAC, AV_CODEC_ID_FLAC, AV_CODEC_ID_AC3, AV_CODEC_ID_EAC3].contains(par.pointee.codec_id) {
                inAudioIdx = Int32(i)
                break
            }
        }

        guard inVideoIdx >= 0, inAudioIdx >= 0,
              let vInStream = vFmtCtx.pointee.streams[Int(inVideoIdx)],
              let aInStream = aFmtCtx.pointee.streams[Int(inAudioIdx)],
              let vPar = vInStream.pointee.codecpar,
              let aPar = aInStream.pointee.codecpar else {
            return false
        }

        var outCtx: UnsafeMutablePointer<AVFormatContext>?
        guard avformat_alloc_output_context2(&outCtx, nil, "mp4", outputURL.path) >= 0,
              let outputFmtCtx = outCtx else {
            return false
        }

        var closedCleanly = false
        defer {
            if !closedCleanly {
                if let pb = outputFmtCtx.pointee.pb {
                    var pbCopy: UnsafeMutablePointer<AVIOContext>? = pb
                    avio_closep(&pbCopy)
                    outputFmtCtx.pointee.pb = nil
                }
                avformat_free_context(outputFmtCtx)
            }
        }

        guard let outVStream = avformat_new_stream(outputFmtCtx, nil),
              let outAStream = avformat_new_stream(outputFmtCtx, nil),
              avcodec_parameters_copy(outVStream.pointee.codecpar, vPar) >= 0,
              avcodec_parameters_copy(outAStream.pointee.codecpar, aPar) >= 0 else {
            return false
        }
        outVStream.pointee.codecpar.pointee.codec_tag = vPar.pointee.codec_id == AV_CODEC_ID_HEVC
            ? CMFormatDescription.MediaSubType.hevc.rawValue.bigEndian
            : 0
        outAStream.pointee.codecpar.pointee.codec_tag = 0

        let audioFormatName = aFmtCtx.pointee.iformat?.pointee.name.flatMap { String(cString: $0) } ?? ""
        let needsADTSFilter = aPar.pointee.codec_id == AV_CODEC_ID_AAC
            && (audioFormatName.contains("mpegts") || audioFormatName.contains("hls") || audioFormatName == "aac")
        var audioBSF: UnsafeMutablePointer<AVBSFContext>?
        defer {
            if let bsf = audioBSF {
                var freePtr: UnsafeMutablePointer<AVBSFContext>? = bsf
                av_bsf_free(&freePtr)
            }
        }
        if needsADTSFilter, let filter = av_bsf_get_by_name("aac_adtstoasc") {
            var bsf: UnsafeMutablePointer<AVBSFContext>?
            if av_bsf_alloc(filter, &bsf) >= 0, let bsf {
                avcodec_parameters_copy(bsf.pointee.par_in, aPar)
                bsf.pointee.time_base_in = aInStream.pointee.time_base
                if av_bsf_init(bsf) >= 0 {
                    avcodec_parameters_copy(outAStream.pointee.codecpar, bsf.pointee.par_out)
                    audioBSF = bsf
                } else {
                    var freePtr: UnsafeMutablePointer<AVBSFContext>? = bsf
                    av_bsf_free(&freePtr)
                }
            }
        }

        var pkt = av_packet_alloc()
        defer { av_packet_free(&pkt) }
        guard let pkt else { return false }

        // Packet-0 BSF priming for MPEG-TS HLS audio in muxVideoAndAudioToMP4 too.
        var primedAudioPackets: [UnsafeMutablePointer<AVPacket>] = []
        defer {
            for p in primedAudioPackets {
                var copy: UnsafeMutablePointer<AVPacket>? = p
                av_packet_free(&copy)
            }
        }
        if let audioBSF, let outAPar = outAStream.pointee.codecpar, outAPar.pointee.extradata == nil {
            while av_read_frame(aFmtCtx, pkt) >= 0 {
                if pkt.pointee.stream_index == inAudioIdx {
                    if av_bsf_send_packet(audioBSF, pkt) >= 0 {
                        av_packet_unref(pkt)
                        while av_bsf_receive_packet(audioBSF, pkt) >= 0 {
                            Self.applyNewExtradataIfPresent(from: pkt, to: outAPar)
                            if let cloned = av_packet_clone(pkt) {
                                primedAudioPackets.append(cloned)
                            }
                            av_packet_unref(pkt)
                        }
                        if !primedAudioPackets.isEmpty { break }
                    } else {
                        av_packet_unref(pkt)
                    }
                } else {
                    av_packet_unref(pkt)
                }
            }
        }

        let parsedOutAAC = outAStream.pointee.codecpar.flatMap { Self.normalizeImplicitSBRAACParameters($0) }

        if let flags = outputFmtCtx.pointee.oformat?.pointee.flags, (flags & AVFMT_NOFILE) == 0 {
            var pb: UnsafeMutablePointer<AVIOContext>?
            guard avio_open(&pb, outputURL.path, AVIO_FLAG_WRITE) >= 0 else { return false }
            outputFmtCtx.pointee.pb = pb
        }

        var muxOpts: OpaquePointer?
        av_dict_set(&muxOpts, "movflags", "+faststart", 0)
        let hdrRet = avformat_write_header(outputFmtCtx, &muxOpts)
        av_dict_free(&muxOpts)
        guard hdrRet >= 0 else { return false }

        var lastDts = [Int32: Int64]()
        var nextDts = [Int32: Int64]()
        let audioFallbackStep = Self.fallbackPacketDuration(for: outAStream)
        let expectedAACStep: Int64? = parsedOutAAC.map { asc in
            max(1, av_rescale_q(
                Int64(asc.coreSamplesPerFrame),
                AVRational(num: 1, den: Int32(asc.coreSampleRate)),
                outAStream.pointee.time_base
            ))
        }
        var aacPacketIndex: Int64 = 0
        var videoDtsOffset: Int64?
        var audioDtsOffset: Int64?
        var videoWritten: Int64 = 0
        var audioWritten: Int64 = 0
        var writeFailed = false

        var primedCursor = 0
        var videoEOF = false
        var audioEOF = false
        var lastVideoSec: Double = 0
        var lastAudioSec: Double = 0

        func writeMuxAudio(_ packet: UnsafeMutablePointer<AVPacket>, inTB: AVRational) -> Bool {
            if let step = expectedAACStep {
                packet.pointee.stream_index = 1
                packet.pointee.pos = -1
                packet.pointee.dts = aacPacketIndex * step
                packet.pointee.pts = packet.pointee.dts
                packet.pointee.duration = step
                aacPacketIndex += 1
                let ok = av_interleaved_write_frame(outputFmtCtx, packet) >= 0
                if ok {
                    audioWritten += 1
                    let tb = outAStream.pointee.time_base
                    if tb.den > 0 { lastAudioSec = Double(aacPacketIndex * step) * Double(tb.num) / Double(tb.den) }
                }
                return ok
            } else {
                if audioDtsOffset == nil && packet.pointee.dts != Int64.min {
                    let scaledFirst = av_rescale_q(packet.pointee.dts, inTB, outAStream.pointee.time_base)
                    audioDtsOffset = scaledFirst > 0 ? scaledFirst : 0
                }
                let ok = writeRescaledPacket(
                    packet,
                    inTimeBase: inTB,
                    outTimeBase: outAStream.pointee.time_base,
                    outIndex: 1,
                    outCtx: outputFmtCtx,
                    lastDtsByOutStream: &lastDts,
                    nextDtsByOutStream: &nextDts,
                    fallbackDuration: audioFallbackStep,
                    dtsOffset: audioDtsOffset ?? 0
                )
                if ok {
                    audioWritten += 1
                    let tb = outAStream.pointee.time_base
                    if tb.den > 0, let d = lastDts[1] { lastAudioSec = Double(d) * Double(tb.num) / Double(tb.den) }
                }
                return ok
            }
        }

        // Interleave video and audio reads by current timeline seconds so FFmpeg's interleave buffer stays O(1) RAM.
        while !writeFailed && (!videoEOF || !audioEOF) {
            let pickVideo = !videoEOF && (audioEOF || lastVideoSec <= lastAudioSec)
            if pickVideo {
                var gotVideo = false
                while av_read_frame(vFmtCtx, pkt) >= 0 {
                    if pkt.pointee.stream_index == inVideoIdx {
                        if videoDtsOffset == nil && pkt.pointee.dts != Int64.min {
                            let scaledFirst = av_rescale_q(pkt.pointee.dts, vInStream.pointee.time_base, outVStream.pointee.time_base)
                            videoDtsOffset = scaledFirst > 0 ? scaledFirst : 0
                        }
                        if writeRescaledPacket(
                            pkt,
                            inTimeBase: vInStream.pointee.time_base,
                            outTimeBase: outVStream.pointee.time_base,
                            outIndex: 0,
                            outCtx: outputFmtCtx,
                            lastDtsByOutStream: &lastDts,
                            nextDtsByOutStream: &nextDts,
                            dtsOffset: videoDtsOffset ?? 0
                        ) {
                            videoWritten += 1
                            let tb = outVStream.pointee.time_base
                            if tb.den > 0, let d = lastDts[0] { lastVideoSec = Double(d) * Double(tb.num) / Double(tb.den) }
                        } else {
                            writeFailed = true
                        }
                        av_packet_unref(pkt)
                        gotVideo = true
                        break
                    }
                    av_packet_unref(pkt)
                }
                if !gotVideo { videoEOF = true }
            } else {
                if let audioBSF, primedCursor < primedAudioPackets.count {
                    let primed = primedAudioPackets[primedCursor]
                    primedCursor += 1
                    if !writeMuxAudio(primed, inTB: audioBSF.pointee.time_base_out) {
                        writeFailed = true
                    }
                    continue
                }
                var gotAudio = false
                while av_read_frame(aFmtCtx, pkt) >= 0 {
                    if pkt.pointee.stream_index == inAudioIdx {
                        if let audioBSF {
                            if av_bsf_send_packet(audioBSF, pkt) >= 0 {
                                av_packet_unref(pkt)
                                while av_bsf_receive_packet(audioBSF, pkt) >= 0 {
                                    if !writeMuxAudio(pkt, inTB: audioBSF.pointee.time_base_out) {
                                        writeFailed = true
                                    }
                                    av_packet_unref(pkt)
                                    if writeFailed { break }
                                }
                            } else {
                                av_packet_unref(pkt)
                            }
                        } else {
                            if !writeMuxAudio(pkt, inTB: aInStream.pointee.time_base) {
                                writeFailed = true
                            }
                            av_packet_unref(pkt)
                        }
                        gotAudio = true
                        break
                    }
                    av_packet_unref(pkt)
                }
                if !gotAudio {
                    // Flush BSF at audio EOF.
                    if !writeFailed, let audioBSF, av_bsf_send_packet(audioBSF, nil) >= 0 {
                        while av_bsf_receive_packet(audioBSF, pkt) >= 0 {
                            if !writeMuxAudio(pkt, inTB: audioBSF.pointee.time_base_out) {
                                writeFailed = true
                            }
                            av_packet_unref(pkt)
                            if writeFailed { break }
                        }
                    }
                    audioEOF = true
                }
            }
        }

        guard !writeFailed, videoWritten > 0, audioWritten > 0 else { return false }
        let trailerRet = av_write_trailer(outputFmtCtx)
        if let pb = outputFmtCtx.pointee.pb {
            var pbCopy: UnsafeMutablePointer<AVIOContext>? = pb
            avio_closep(&pbCopy)
            outputFmtCtx.pointee.pb = nil
        }
        avformat_free_context(outputFmtCtx)
        closedCleanly = true
        return trailerRet >= 0
    }
}
