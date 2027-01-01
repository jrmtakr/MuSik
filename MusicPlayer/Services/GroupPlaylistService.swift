import Compression
import Foundation
import Observation
import UIKit

struct GroupPlaylistTrack: Identifiable, Hashable, Codable {
    let id: UUID
    var title: String
    var artist: String
    var youtubeVideoID: String?
    var durationSeconds: Double?
    var artworkURLString: String? = nil
    var addedBy: String
    var addedAt: TimeInterval
    var note: String? = nil
    var sticker: String? = nil
    var gifURL: String? = nil
    var addedBySenderID: String? = nil

    var formattedDuration: String? {
        guard let durationSeconds, durationSeconds.isFinite, durationSeconds > 0 else { return nil }
        return MediaTimeFormatter.format(durationSeconds)
    }

    var hasMessageOrSticker: Bool {
        let cleanNote = note?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let cleanSticker = sticker?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let cleanGif = gifURL?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return !cleanNote.isEmpty || !cleanSticker.isEmpty || !cleanGif.isEmpty
    }
}

struct GroupPlaylistMessage: Identifiable, Hashable, Codable {
    let id: UUID
    var senderID: String
    var senderName: String
    var text: String?
    var sticker: String?
    var gifURL: String? = nil
    var trackID: UUID?
    var trackTitle: String?
    var trackArtist: String?
    var timestamp: TimeInterval

    var hasContent: Bool {
        let cleanText = text?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let cleanSticker = sticker?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let cleanGif = gifURL?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return !cleanText.isEmpty || !cleanSticker.isEmpty || !cleanGif.isEmpty
    }
}

enum GroupPlaylistStickerPalette {
    static let presets: [(code: String, label: String)] = [
        ("[wronged]", "Wronged"),
        ("[lovely]", "Lovely"),
        ("[proud]", "Proud"),
        ("[laughwithtears]", "LOL Tears"),
        ("[flushed]", "Flushed"),
        ("[cool]", "Cool"),
        ("[cry]", "Cry"),
        ("[scream]", "Scream"),
        ("[rage]", "Rage"),
        ("[yummy]", "Yummy"),
        ("[thinking]", "Thinking"),
        ("[nap]", "Nap"),
        ("[angel]", "Angel"),
        ("[evil]", "Evil"),
        ("[wicked]", "Wicked"),
        ("[wow]", "Wow")
    ]

    static func displayName(for rawSticker: String) -> String {
        let trimmed = rawSticker.trimmingCharacters(in: .whitespacesAndNewlines)
        let lower = trimmed.lowercased()
        if let hit = presets.first(where: { $0.code == lower }) {
            return hit.label
        }
        if lower.hasPrefix("http://") || lower.hasPrefix("https://") {
            return "Sticker"
        }
        return trimmed
    }

    static func isTikTokCode(_ rawSticker: String) -> Bool {
        let lower = rawSticker.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return presets.contains(where: { $0.code == lower })
    }
}

enum GroupPlaylistEventKind: String, Codable, Hashable {
    case createRoom
    case joinPresence
    case renamePlaylist
    case addTrack
    case updateTrackVideoID
    case removeTrack
    case postMessage
    case snapshot
}

struct GroupPlaylistEventPayload: Codable, Hashable, Identifiable {
    let id: UUID
    let senderID: String
    let senderName: String
    let timestamp: TimeInterval
    let kind: GroupPlaylistEventKind
    var playlistName: String?
    var track: GroupPlaylistTrack?
    var trackID: UUID?
    var youtubeVideoID: String?
    var needsSnapshot: Bool?
    var tracks: [GroupPlaylistTrack]?
    var message: GroupPlaylistMessage?
    var messages: [GroupPlaylistMessage]?
    var removedTrackTimestamps: [UUID: TimeInterval]?
    var members: [String]?
    var nameUpdatedAt: TimeInterval?
    var nameUpdatedBy: String?
    var memberNamesBySenderID: [String: String]?
    var memberNameUpdatedAt: [String: TimeInterval]? = nil
    var lastSequenceBySender: [String: Int]? = nil
}

/// Compact wire envelope sent over Messages (or `.musegroup` file for large playlists).
/// Zero servers, zero rate limits, zero accounts.
struct GroupSyncEnvelope: Codable, Equatable {
    var v: Int = 1
    var code: String
    var name: String
    var senderID: String
    var senderName: String
    var seq: Int
    var digest: String
    var events: [GroupPlaylistEventPayload]
}

/// Compresses and wraps `GroupSyncEnvelope` inside `MJRM1.<url-safe-base64-zlib+crc32>.END` tokens
/// so updates survive iMessage Tapbacks, smart quotes, emojis, and SMS splitting cleanly.
enum GroupSyncCodec {
    static let prefix = "MJRM1."
    static let suffix = ".END"
    static let smsSafeCharacterLimit = 1_200

    static func encode(_ envelope: GroupSyncEnvelope) -> String? {
        guard let raw = try? JSONEncoder().encode(envelope) else { return nil }
        let compressed = zlibCompress(raw) ?? raw
        let flag: UInt8 = (compressed.count < raw.count) ? 1 : 0
        let payload = (flag == 1) ? compressed : raw

        var framed = Data()
        framed.append(flag)
        var crc = crc32(payload).bigEndian
        withUnsafeBytes(of: &crc) { framed.append(contentsOf: $0) }
        framed.append(payload)

        let b64 = framed.base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
        return "\(prefix)\(b64)\(suffix)"
    }

    static func decode(token: String) -> GroupSyncEnvelope? {
        var clean = token.trimmingCharacters(in: .whitespacesAndNewlines)
        if clean.hasPrefix(prefix) { clean = String(clean.dropFirst(prefix.count)) }
        if clean.hasSuffix(suffix) { clean = String(clean.dropLast(suffix.count)) }
        guard !clean.isEmpty else { return nil }

        var b64 = clean
            .replacingOccurrences(of: "-", with: "+")
            .replacingOccurrences(of: "_", with: "/")
        while b64.count % 4 != 0 { b64 += "=" }
        guard let framed = Data(base64Encoded: b64), framed.count > 5 else { return nil }

        let flag = framed[framed.startIndex]
        let expectedCRC: UInt32 = framed[framed.startIndex + 1 ..< framed.startIndex + 5]
            .reduce(0) { ($0 << 8) | UInt32($1) }
        let payload = framed.subdata(in: (framed.startIndex + 5)..<framed.endIndex)
        guard crc32(payload) == expectedCRC else { return nil }

        let jsonBytes: Data
        if flag == 1 {
            guard let inflated = zlibDecompress(payload) else { return nil }
            jsonBytes = inflated
        } else if flag == 0 {
            jsonBytes = payload
        } else {
            return nil
        }
        return try? JSONDecoder().decode(GroupSyncEnvelope.self, from: jsonBytes)
    }

    /// Extracts every valid `MJRM1.<payload>.END` token from arbitrary text (including Tapbacks, quotes, URLs).
    static func extractTokens(from text: String) -> [String] {
        guard let regex = try? NSRegularExpression(pattern: #"MJRM1\.[A-Za-z0-9_-]+\.END"#, options: []) else {
            return []
        }
        let ns = text as NSString
        let matches = regex.matches(in: text, range: NSRange(location: 0, length: ns.length))
        var seen: Set<String> = []
        var tokens: [String] = []
        for match in matches {
            let tok = ns.substring(with: match.range)
            if seen.insert(tok).inserted {
                tokens.append(tok)
            }
        }
        return tokens
    }

    static func crc32(_ data: Data) -> UInt32 {
        var crc: UInt32 = 0xFFFF_FFFF
        for byte in data {
            crc ^= UInt32(byte)
            for _ in 0..<8 {
                let mask = UInt32(bitPattern: -Int32(crc & 1))
                crc = (crc >> 1) ^ (0xEDB8_8320 & mask)
            }
        }
        return ~crc
    }

    private static func zlibCompress(_ data: Data) -> Data? {
        guard !data.isEmpty else { return Data() }
        let capacity = max(64, data.count + 64)
        var output = Data(count: capacity)
        let written: Int = output.withUnsafeMutableBytes { dst in
            data.withUnsafeBytes { src in
                guard let dstBase = dst.bindMemory(to: UInt8.self).baseAddress,
                      let srcBase = src.bindMemory(to: UInt8.self).baseAddress else { return 0 }
                return compression_encode_buffer(
                    dstBase,
                    capacity,
                    srcBase,
                    data.count,
                    nil,
                    COMPRESSION_ZLIB
                )
            }
        }
        guard written > 0 else { return nil }
        output.count = written
        return output
    }

    private static func zlibDecompress(_ data: Data) -> Data? {
        guard !data.isEmpty else { return Data() }
        var capacity = max(256, data.count * 6)
        for _ in 0..<5 {
            var output = Data(count: capacity)
            let written: Int = output.withUnsafeMutableBytes { dst in
                data.withUnsafeBytes { src in
                    guard let dstBase = dst.bindMemory(to: UInt8.self).baseAddress,
                          let srcBase = src.bindMemory(to: UInt8.self).baseAddress else { return 0 }
                    return compression_decode_buffer(
                        dstBase,
                        capacity,
                        srcBase,
                        data.count,
                        nil,
                        COMPRESSION_ZLIB
                    )
                }
            }
            if written > 0 && written < capacity {
                output.count = written
                return output
            }
            capacity = min(capacity * 4, 8 * 1024 * 1024)
        }
        return nil
    }
}

struct GroupOutgoingSyncPayload: Identifiable {
    let id = UUID()
    let groupID: UUID
    let text: String
    let fileURL: URL?
    let eventIDs: [UUID]
    let isLarge: Bool
    let includesFullSnapshot: Bool
}

struct GroupSyncIngestResult: Equatable {
    let appliedCount: Int
    let groupIDs: [UUID]
    let groupNames: [String]
    let spooledOffline: Bool
}

struct GroupPlaylist: Identifiable, Hashable, Codable {
    let id: UUID
    let code: String
    var name: String
    var tracks: [GroupPlaylistTrack] = []
    var messages: [GroupPlaylistMessage] = []
    var removedTrackTimestamps: [UUID: TimeInterval] = [:]
    var appliedEventIDs: [UUID] = []
    var knownMembers: [String] = []
    var createdAt: Date = .now
    var lastSyncedAt: Date?

    // Messages + Shortcuts sync metadata (all optional/defaulted for backwards-compatible decoding)
    var nameUpdatedAt: TimeInterval = 0
    var nameUpdatedBy: String = ""
    var memberNamesBySenderID: [String: String] = [:]
    var memberNameUpdatedAt: [String: TimeInterval] = [:]
    var pendingOutbox: [GroupPlaylistEventPayload] = []
    var outgoingSequence: Int = 0
    var lastSequenceBySender: [String: Int] = [:]
    var isOutOfSync: Bool = false
    var needsFullSnapshot: Bool = false
    var unseenTrackIDs: [UUID] = []

    enum CodingKeys: String, CodingKey {
        case id
        case code
        case name
        case tracks
        case messages
        case removedTrackTimestamps
        case appliedEventIDs
        case knownMembers
        case createdAt
        case lastSyncedAt
        case nameUpdatedAt
        case nameUpdatedBy
        case memberNamesBySenderID
        case memberNameUpdatedAt
        case pendingOutbox
        case outgoingSequence
        case lastSequenceBySender
        case isOutOfSync
        case needsFullSnapshot
        case unseenTrackIDs
    }

    init(
        id: UUID,
        code: String,
        name: String,
        tracks: [GroupPlaylistTrack] = [],
        messages: [GroupPlaylistMessage] = [],
        removedTrackTimestamps: [UUID: TimeInterval] = [:],
        appliedEventIDs: [UUID] = [],
        knownMembers: [String] = [],
        createdAt: Date = .now,
        lastSyncedAt: Date? = nil,
        nameUpdatedAt: TimeInterval = 0,
        nameUpdatedBy: String = "",
        memberNamesBySenderID: [String: String] = [:],
        memberNameUpdatedAt: [String: TimeInterval] = [:],
        pendingOutbox: [GroupPlaylistEventPayload] = [],
        outgoingSequence: Int = 0,
        lastSequenceBySender: [String: Int] = [:],
        isOutOfSync: Bool = false,
        needsFullSnapshot: Bool = false,
        unseenTrackIDs: [UUID] = []
    ) {
        self.id = id
        self.code = code
        self.name = name
        self.tracks = tracks
        self.messages = messages
        self.removedTrackTimestamps = removedTrackTimestamps
        self.appliedEventIDs = appliedEventIDs
        self.knownMembers = knownMembers
        self.createdAt = createdAt
        self.lastSyncedAt = lastSyncedAt
        self.nameUpdatedAt = nameUpdatedAt
        self.nameUpdatedBy = nameUpdatedBy
        self.memberNamesBySenderID = memberNamesBySenderID
        self.memberNameUpdatedAt = memberNameUpdatedAt
        self.pendingOutbox = pendingOutbox
        self.outgoingSequence = outgoingSequence
        self.lastSequenceBySender = lastSequenceBySender
        self.isOutOfSync = isOutOfSync
        self.needsFullSnapshot = needsFullSnapshot
        self.unseenTrackIDs = unseenTrackIDs
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(UUID.self, forKey: .id)
        code = try c.decode(String.self, forKey: .code)
        name = try c.decode(String.self, forKey: .name)
        tracks = try c.decodeIfPresent([GroupPlaylistTrack].self, forKey: .tracks) ?? []
        messages = try c.decodeIfPresent([GroupPlaylistMessage].self, forKey: .messages) ?? []
        removedTrackTimestamps = try c.decodeIfPresent([UUID: TimeInterval].self, forKey: .removedTrackTimestamps) ?? [:]
        appliedEventIDs = try c.decodeIfPresent([UUID].self, forKey: .appliedEventIDs) ?? []
        knownMembers = try c.decodeIfPresent([String].self, forKey: .knownMembers) ?? []
        createdAt = try c.decodeIfPresent(Date.self, forKey: .createdAt) ?? .now
        lastSyncedAt = try c.decodeIfPresent(Date.self, forKey: .lastSyncedAt)
        nameUpdatedAt = try c.decodeIfPresent(TimeInterval.self, forKey: .nameUpdatedAt) ?? 0
        nameUpdatedBy = try c.decodeIfPresent(String.self, forKey: .nameUpdatedBy) ?? ""
        memberNamesBySenderID = try c.decodeIfPresent([String: String].self, forKey: .memberNamesBySenderID) ?? [:]
        memberNameUpdatedAt = try c.decodeIfPresent([String: TimeInterval].self, forKey: .memberNameUpdatedAt) ?? [:]
        pendingOutbox = try c.decodeIfPresent([GroupPlaylistEventPayload].self, forKey: .pendingOutbox) ?? []
        outgoingSequence = try c.decodeIfPresent(Int.self, forKey: .outgoingSequence) ?? 0
        lastSequenceBySender = try c.decodeIfPresent([String: Int].self, forKey: .lastSequenceBySender) ?? [:]
        isOutOfSync = try c.decodeIfPresent(Bool.self, forKey: .isOutOfSync) ?? false
        needsFullSnapshot = try c.decodeIfPresent(Bool.self, forKey: .needsFullSnapshot) ?? false
        unseenTrackIDs = try c.decodeIfPresent([UUID].self, forKey: .unseenTrackIDs) ?? []
    }

    var sortedMessages: [GroupPlaylistMessage] {
        messages.sorted { lhs, rhs in
            if lhs.timestamp != rhs.timestamp { return lhs.timestamp < rhs.timestamp }
            return lhs.id.uuidString < rhs.id.uuidString
        }
    }

    var formattedCode: String {
        let clean = GroupPlaylistService.normalizeCode(code)
        if clean.count == 8 {
            return "\(clean.prefix(4))-\(clean.suffix(4))"
        }
        return clean
    }

    var inviteLinkString: String {
        var comps = URLComponents()
        comps.scheme = "musicplayer"
        comps.host = "group"
        comps.queryItems = [
            URLQueryItem(name: "code", value: formattedCode),
            URLQueryItem(name: "name", value: name)
        ]
        return comps.string ?? "musicplayer://group?code=\(formattedCode)"
    }

    var shareMessage: String {
        "Join my Group Playlist \"\(name)\" in MuseJRM!\n\nCode: \(formattedCode)\nLink: \(inviteLinkString)\n\nSend updates in our group chat — with the one-time Shortcuts Auto-Sync rule, MuseJRM updates automatically with zero servers or limits."
    }

    var stateDigest: String {
        let trackKeys = tracks.map(\.id.uuidString).sorted().joined(separator: ",")
        let removedKeys = removedTrackTimestamps.keys.map(\.uuidString).sorted().joined(separator: ",")
        let combined = "\(name)|\(trackKeys)|\(removedKeys)"
        return String(format: "%08x", GroupSyncCodec.crc32(Data(combined.utf8)))
    }
}

@MainActor
@Observable
final class GroupPlaylistService {
    static let shared = GroupPlaylistService()

    enum GroupTrackSortOrder: String, CaseIterable {
        case mostRecent
        case playlistOrder
    }

    var groups: [GroupPlaylist] = []
    var userDisplayName: String {
        didSet {
            UserDefaults.standard.set(userDisplayName, forKey: Self.memberNameDefaultsKey)
        }
    }
    var hasConfirmedDisplayName: Bool {
        didSet {
            UserDefaults.standard.set(hasConfirmedDisplayName, forKey: Self.hasConfirmedNameDefaultsKey)
        }
    }
    var trackSortOrder: GroupTrackSortOrder {
        didSet {
            UserDefaults.standard.set(trackSortOrder.rawValue, forKey: Self.trackSortOrderDefaultsKey)
        }
    }
    var autoSaveIncomingTracks: Bool {
        didSet {
            UserDefaults.standard.set(autoSaveIncomingTracks, forKey: Self.autoSaveDefaultsKey)
        }
    }
    var pendingOpenGroupID: UUID?
    var liveConnectedGroupID: UUID?
    var resolvingTrackID: UUID?
    var activeGroupID: UUID?
    var activeGroupTrackID: UUID?
    var lastSyncError: String?

    var localSenderID: String { deviceSenderID }

    var needsDisplayNameSetup: Bool {
        if !hasConfirmedDisplayName { return true }
        let trimmed = userDisplayName.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty { return true }
        let lower = trimmed.lowercased()
        if lower == "iphone" || lower == "ipad" || lower == "guest" || lower == "me" {
            return true
        }
        let deviceName = UIDevice.current.name.trimmingCharacters(in: .whitespacesAndNewlines)
        if !deviceName.isEmpty && trimmed.caseInsensitiveCompare(deviceName) == .orderedSame {
            return true
        }
        return false
    }

    @ObservationIgnored private let deviceSenderID: String
    @ObservationIgnored private var groupPlayGeneration: UInt64 = 0
    @ObservationIgnored private var consecutivePlaybackFailures = 0
    @ObservationIgnored private var shuffleBag = ShuffleBag()
    @ObservationIgnored private var stepPlaybackTask: Task<Void, Never>?
    @ObservationIgnored private var nextTrackPrewarmTask: Task<Void, Never>?
    @ObservationIgnored private var networkPrewarmDebounceTask: Task<Void, Never>?
    @ObservationIgnored private var networkObserver: NSObjectProtocol?
    @ObservationIgnored private var leftGroupCodes: Set<String> = []

    private static let memberNameDefaultsKey = "musicplayer.group.memberName"
    private static let hasConfirmedNameDefaultsKey = "musicplayer.group.hasConfirmedName"
    private static let trackSortOrderDefaultsKey = "musicplayer.group.trackSortOrder"
    private static let leftGroupCodesDefaultsKey = "musicplayer.group.leftGroupCodes"
    private static let senderIDDefaultsKey = "musicplayer.group.senderID"
    private static let autoSaveDefaultsKey = "musicplayer.group.autoSave"
    private static let pendingTokensSpoolKey = "musicplayer.group.pendingSyncTokens"
    nonisolated private static let alphabet = Array("ABCDEFGHJKLMNPQRSTUVWXYZ23456789")

    private init() {
        let d = UserDefaults.standard
        if let savedSender = d.string(forKey: Self.senderIDDefaultsKey), !savedSender.isEmpty {
            self.deviceSenderID = savedSender
        } else {
            let fresh = UUID().uuidString
            d.set(fresh, forKey: Self.senderIDDefaultsKey)
            self.deviceSenderID = fresh
        }

        let storedName = d.string(forKey: Self.memberNameDefaultsKey)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        self.userDisplayName = storedName.isEmpty ? UIDevice.current.name : storedName
        self.hasConfirmedDisplayName = d.bool(forKey: Self.hasConfirmedNameDefaultsKey)
        if let rawSort = d.string(forKey: Self.trackSortOrderDefaultsKey),
           let parsedSort = GroupTrackSortOrder(rawValue: rawSort) {
            self.trackSortOrder = parsedSort
        } else {
            self.trackSortOrder = .mostRecent
        }
        self.autoSaveIncomingTracks = d.bool(forKey: Self.autoSaveDefaultsKey)
        if let savedLeft = d.stringArray(forKey: Self.leftGroupCodesDefaultsKey) {
            self.leftGroupCodes = Set(savedLeft.map { Self.normalizeCode($0) }.filter { !$0.isEmpty })
        }
        _ = LibraryRestore.recoverAtLaunch
        loadGroups()
        _ = drainPendingSyncTokens()

        networkObserver = NotificationCenter.default.addObserver(
            forName: NetworkStatus.pathDidChangeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.networkPrewarmDebounceTask?.cancel()
                guard NetworkStatus.shared.isConnected,
                      self.activeGroupID != nil,
                      self.activeGroupTrackID != nil else { return }
                self.networkPrewarmDebounceTask = Task { @MainActor [weak self] in
                    try? await Task.sleep(nanoseconds: 600_000_000)
                    guard !Task.isCancelled,
                          let self,
                          NetworkStatus.shared.isConnected,
                          let gid = self.activeGroupID,
                          let tid = self.activeGroupTrackID else { return }
                    self.prewarmNextGroupTrack(after: tid, in: gid)
                }
            }
        }
    }

    // MARK: - Identity, Unseen & Track Ordering

    func updateDisplayName(_ raw: String, broadcast: Bool = true) {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        userDisplayName = trimmed
        hasConfirmedDisplayName = true
        let now = Date().timeIntervalSince1970

        for idx in groups.indices {
            groups[idx].memberNamesBySenderID[deviceSenderID] = trimmed
            groups[idx].memberNameUpdatedAt[deviceSenderID] = max(groups[idx].memberNameUpdatedAt[deviceSenderID] ?? 0, now)
            rebuildKnownMembers(at: idx, extraNames: [])
            for tIdx in groups[idx].tracks.indices {
                if groups[idx].tracks[tIdx].addedBySenderID == deviceSenderID {
                    groups[idx].tracks[tIdx].addedBy = trimmed
                }
            }
            for mIdx in groups[idx].messages.indices {
                if groups[idx].messages[mIdx].senderID == deviceSenderID {
                    groups[idx].messages[mIdx].senderName = trimmed
                }
            }
            if broadcast {
                let joinEvt = GroupPlaylistEventPayload(
                    id: UUID(),
                    senderID: deviceSenderID,
                    senderName: trimmed,
                    timestamp: now,
                    kind: .joinPresence
                )
                applyEvent(joinEvt, toGroupID: groups[idx].id, queueInOutbox: true, deferSave: true)
            }
        }
        if !groups.isEmpty {
            saveGroups()
        }
    }

    func resolvedAdder(for track: GroupPlaylistTrack, in group: GroupPlaylist) -> (label: String, isYou: Bool) {
        if let sid = track.addedBySenderID?.trimmingCharacters(in: .whitespacesAndNewlines), !sid.isEmpty {
            if sid == deviceSenderID {
                return ("You", true)
            }
            if let mapped = group.memberNamesBySenderID[sid]?.trimmingCharacters(in: .whitespacesAndNewlines), !mapped.isEmpty {
                return (mapped, false)
            }
        }
        let raw = track.addedBy.trimmingCharacters(in: .whitespacesAndNewlines)
        if !raw.isEmpty && raw.caseInsensitiveCompare(normalizedSenderName) == .orderedSame {
            return ("You", true)
        }
        return (raw.isEmpty ? "Friend" : raw, false)
    }

    func unseenCount(for group: GroupPlaylist) -> Int {
        guard !group.unseenTrackIDs.isEmpty else { return 0 }
        let existingIDs = Set(group.tracks.map(\.id))
        return group.unseenTrackIDs.filter { existingIDs.contains($0) }.count
    }

    func markGroupViewed(id: UUID) {
        guard let idx = groups.firstIndex(where: { $0.id == id }) else { return }
        guard !groups[idx].unseenTrackIDs.isEmpty else { return }
        groups[idx].unseenTrackIDs = []
        saveGroups()
    }

    func orderedTracks(for group: GroupPlaylist) -> [GroupPlaylistTrack] {
        switch trackSortOrder {
        case .mostRecent:
            return group.tracks.sorted { lhs, rhs in
                if lhs.addedAt != rhs.addedAt { return lhs.addedAt > rhs.addedAt }
                return lhs.id.uuidString > rhs.id.uuidString
            }
        case .playlistOrder:
            return group.tracks.sorted { lhs, rhs in
                if lhs.addedAt != rhs.addedAt { return lhs.addedAt < rhs.addedAt }
                return lhs.id.uuidString < rhs.id.uuidString
            }
        }
    }

    private func persistLeftGroupCodes() {
        UserDefaults.standard.set(Array(leftGroupCodes).sorted(), forKey: Self.leftGroupCodesDefaultsKey)
    }

    // MARK: - Code / Link Parsing

    nonisolated static func generateRoomCode() -> String {
        let chars = (0..<8).map { _ in alphabet.randomElement()! }
        return "\(String(chars.prefix(4)))-\(String(chars.suffix(4)))"
    }

    nonisolated static func normalizeCode(_ raw: String) -> String {
        raw.uppercased().filter { $0.isASCII && ($0.isLetter || $0.isNumber) }
    }

    nonisolated static func parseInviteInput(_ rawInput: String) -> (code: String, name: String?)? {
        let trimmed = rawInput.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }

        // 1. Direct Messages sync token (`MJRM1....END`)
        if let token = GroupSyncCodec.extractTokens(from: trimmed).first,
           let envelope = GroupSyncCodec.decode(token: token) {
            let norm = normalizeCode(envelope.code)
            if norm.count >= 6 {
                return (norm, envelope.name.trimmingCharacters(in: .whitespacesAndNewlines))
            }
        }

        // 2. musicplayer:// or musejrm:// invite link
        if let urlRange = trimmed.range(of: "(?:musicplayer|musejrm)://[^\\s]+", options: [.regularExpression, .caseInsensitive]),
           let url = URL(string: String(trimmed[urlRange])),
           let comps = URLComponents(url: url, resolvingAgainstBaseURL: false) {
            let codeParam = comps.queryItems?.first(where: { $0.name.lowercased() == "code" })?.value ?? ""
            let nameParam = comps.queryItems?.first(where: { $0.name.lowercased() == "name" })?.value
            let norm = normalizeCode(codeParam)
            if norm.count >= 6 {
                return (norm, nameParam?.trimmingCharacters(in: .whitespacesAndNewlines))
            }
        }

        // 3. Formatted pattern XXXX-XXXX inside shared invite text
        if let dashedRange = trimmed.range(of: "\\b[A-Za-z0-9]{4}-[A-Za-z0-9]{4}\\b", options: .regularExpression) {
            let norm = normalizeCode(String(trimmed[dashedRange]))
            if norm.count == 8 {
                return (norm, nil)
            }
        }

        // 4. Fallback to raw alphanumeric code
        let norm = normalizeCode(trimmed)
        if norm.count >= 6 && norm.count <= 16 {
            return (norm, nil)
        }
        return nil
    }

    // MARK: - Create / Join / Leave

    @discardableResult
    func createGroupPlaylist(name: String) async -> GroupPlaylist {
        let cleanName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let finalName = cleanName.isEmpty ? "Group Vibes" : cleanName
        let rawCode = Self.generateRoomCode()
        let normCode = Self.normalizeCode(rawCode)
        let sender = normalizedSenderName
        let now = Date().timeIntervalSince1970

        let group = GroupPlaylist(
            id: UUID(),
            code: normCode,
            name: finalName,
            tracks: [],
            removedTrackTimestamps: [:],
            appliedEventIDs: [],
            knownMembers: [sender],
            createdAt: .now,
            lastSyncedAt: .now,
            nameUpdatedAt: now,
            nameUpdatedBy: deviceSenderID,
            memberNamesBySenderID: [deviceSenderID: sender],
            memberNameUpdatedAt: [deviceSenderID: now]
        )
        if leftGroupCodes.remove(normCode) != nil {
            persistLeftGroupCodes()
        }
        groups.insert(group, at: 0)
        saveGroups()

        let evt = GroupPlaylistEventPayload(
            id: UUID(),
            senderID: deviceSenderID,
            senderName: sender,
            timestamp: now,
            kind: .createRoom,
            playlistName: finalName,
            members: [sender]
        )
        applyEvent(evt, toGroupID: group.id, queueInOutbox: true)
        return groups.first(where: { $0.id == group.id }) ?? group
    }

    @discardableResult
    func joinGroupPlaylist(input: String) async -> GroupPlaylist? {
        lastSyncError = nil
        // If the input contains an embedded Messages sync token, ingest it immediately so the full playlist arrives!
        let tokens = GroupSyncCodec.extractTokens(from: input)
        if !tokens.isEmpty {
            for tok in tokens {
                if let env = GroupSyncCodec.decode(token: tok) {
                    let code = Self.normalizeCode(env.code)
                    if leftGroupCodes.remove(code) != nil {
                        persistLeftGroupCodes()
                    }
                }
            }
            let ingest = ingestSyncText(input, allowRejoin: true)
            if let firstID = ingest.groupIDs.first,
               let joined = groups.first(where: { $0.id == firstID }) {
                pendingOpenGroupID = joined.id
                return joined
            }
        }

        guard let parsed = Self.parseInviteInput(input) else {
            lastSyncError = "Enter a valid 8-character Group Code, Invite Link, or Messages Sync Update."
            return nil
        }

        if leftGroupCodes.remove(parsed.code) != nil {
            persistLeftGroupCodes()
        }

        if let existing = groups.first(where: { Self.normalizeCode($0.code) == parsed.code }) {
            pendingOpenGroupID = existing.id
            _ = drainPendingSyncTokens()
            return groups.first(where: { $0.id == existing.id }) ?? existing
        }

        let initialName = (parsed.name?.isEmpty == false ? parsed.name! : "Shared Playlist \(String(parsed.code.prefix(4)))")
        let sender = normalizedSenderName
        let now = Date().timeIntervalSince1970
        let newGroup = GroupPlaylist(
            id: UUID(),
            code: parsed.code,
            name: initialName,
            tracks: [],
            removedTrackTimestamps: [:],
            appliedEventIDs: [],
            knownMembers: [sender],
            createdAt: .now,
            lastSyncedAt: .now,
            nameUpdatedAt: 0,
            nameUpdatedBy: "",
            memberNamesBySenderID: [deviceSenderID: sender],
            memberNameUpdatedAt: [deviceSenderID: now]
        )
        groups.insert(newGroup, at: 0)
        saveGroups()
        pendingOpenGroupID = newGroup.id

        let joinEvt = GroupPlaylistEventPayload(
            id: UUID(),
            senderID: deviceSenderID,
            senderName: sender,
            timestamp: now,
            kind: .joinPresence,
            needsSnapshot: true
        )
        applyEvent(joinEvt, toGroupID: newGroup.id, queueInOutbox: true)
        return groups.first(where: { $0.id == newGroup.id })
    }

    func leaveGroupPlaylist(id: UUID) {
        if let leaving = groups.first(where: { $0.id == id }) {
            let normCode = Self.normalizeCode(leaving.code)
            if !normCode.isEmpty {
                leftGroupCodes.insert(normCode)
                persistLeftGroupCodes()
            }
        }
        groups.removeAll { $0.id == id }
        saveGroups()
        if activeGroupID == id {
            clearActiveGroupPlaybackState()
        }
    }

    func clearActiveGroupPlaybackState() {
        groupPlayGeneration &+= 1
        consecutivePlaybackFailures = 0
        activeGroupID = nil
        activeGroupTrackID = nil
        shuffleBag.reset()
        stepPlaybackTask?.cancel()
        stepPlaybackTask = nil
        nextTrackPrewarmTask?.cancel()
        nextTrackPrewarmTask = nil
        networkPrewarmDebounceTask?.cancel()
        networkPrewarmDebounceTask = nil
    }

    func renameGroupPlaylist(id: UUID, to newName: String) {
        let trimmed = newName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              groups.contains(where: { $0.id == id }) else { return }

        let evt = GroupPlaylistEventPayload(
            id: UUID(),
            senderID: deviceSenderID,
            senderName: normalizedSenderName,
            timestamp: Date().timeIntervalSince1970,
            kind: .renamePlaylist,
            playlistName: trimmed
        )
        applyEvent(evt, toGroupID: id, queueInOutbox: true)
    }

    // MARK: - Song Mutations & Messages

    var defaultMessageGroup: GroupPlaylist? {
        if let activeGroupID, let active = groups.first(where: { $0.id == activeGroupID }) {
            return active
        }
        return groups.first(where: { !$0.messages.isEmpty }) ?? groups.first
    }

    var totalMessagesCount: Int {
        groups.reduce(0) { $0 + $1.messages.count }
    }

    private func normalizedOptional(_ value: String?) -> String? {
        guard let value else { return nil }
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    private nonisolated static func normalizedTrackField(_ raw: String) -> String {
        let folded = raw.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: .current)
        let kept = folded.unicodeScalars.map { CharacterSet.alphanumerics.contains($0) ? Character($0) : " " }
        return String(kept).split(separator: " ").joined(separator: " ")
    }

    private func containsDuplicateTrack(
        in group: GroupPlaylist,
        title: String,
        artist: String,
        youtubeVideoID: String?,
        durationSeconds: Double?
    ) -> Bool {
        if let vid = normalizedOptional(youtubeVideoID),
           group.tracks.contains(where: { $0.youtubeVideoID == vid }) {
            return true
        }
        let normTitle = Self.normalizedTrackField(title)
        guard !normTitle.isEmpty else { return false }
        let normArtist = Self.normalizedTrackField(artist)
        for existing in group.tracks {
            guard Self.normalizedTrackField(existing.title) == normTitle else { continue }
            let existingArtist = Self.normalizedTrackField(existing.artist)
            let artistMatches = (normArtist.isEmpty && existingArtist.isEmpty)
                || (!normArtist.isEmpty && existingArtist == normArtist)
            guard artistMatches else { continue }
            if let d1 = durationSeconds, d1 > 0, let d2 = existing.durationSeconds, d2 > 0 {
                if abs(d1 - d2) <= 5.0 {
                    return true
                }
            } else {
                return true
            }
        }
        return false
    }

    func sendLocalItem(
        _ item: MediaItem,
        to groupID: UUID,
        note: String? = nil,
        sticker: String? = nil,
        gifURL: String? = nil
    ) {
        guard let group = groups.first(where: { $0.id == groupID }) else { return }
        let existingVID = normalizedOptional(MediaManager.shared.sourceVideoID(for: item))
        let cleanArtist = (item.artist ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        if containsDuplicateTrack(
            in: group,
            title: item.displayTitle,
            artist: cleanArtist,
            youtubeVideoID: existingVID,
            durationSeconds: item.durationSeconds
        ) {
            MediaManager.shared.statusMessage = "Already in \(group.name)"
            return
        }
        let cleanNote = normalizedOptional(note)
        let cleanSticker = normalizedOptional(sticker)
        let cleanGif = normalizedOptional(gifURL)
        let derivedArt = existingVID.map { "https://i.ytimg.com/vi/\($0)/hqdefault.jpg" }
        let nowTS = Date().timeIntervalSince1970

        let track = GroupPlaylistTrack(
            id: UUID(),
            title: item.displayTitle,
            artist: cleanArtist,
            youtubeVideoID: existingVID,
            durationSeconds: item.durationSeconds,
            artworkURLString: derivedArt,
            addedBy: normalizedSenderName,
            addedAt: nowTS,
            note: cleanNote,
            sticker: cleanSticker,
            gifURL: cleanGif,
            addedBySenderID: deviceSenderID
        )

        var attachedMessage: GroupPlaylistMessage?
        if cleanNote != nil || cleanSticker != nil || cleanGif != nil {
            attachedMessage = GroupPlaylistMessage(
                id: UUID(),
                senderID: deviceSenderID,
                senderName: normalizedSenderName,
                text: cleanNote,
                sticker: cleanSticker,
                gifURL: cleanGif,
                trackID: track.id,
                trackTitle: track.title,
                trackArtist: cleanArtist,
                timestamp: nowTS
            )
        }

        let evt = GroupPlaylistEventPayload(
            id: UUID(),
            senderID: deviceSenderID,
            senderName: normalizedSenderName,
            timestamp: nowTS,
            kind: .addTrack,
            track: track,
            message: attachedMessage
        )
        applyEvent(evt, toGroupID: groupID, queueInOutbox: true)
        MediaManager.shared.statusMessage = "Added \"\(track.title)\" to \(group.name)"

        if existingVID == nil {
            Task {
                if let resolvedVID = await PlaylistURLImporter.findBestYouTubeVideoID(
                    title: track.title,
                    artist: track.artist,
                    expectedDurationSeconds: TrendingArtistsService.trustworthyExpectedTrackDuration(track.durationSeconds)
                ) {
                    let shouldQueueInOutbox = groups
                        .first(where: { $0.id == groupID })?
                        .pendingOutbox
                        .contains(where: { $0.kind == .addTrack && $0.track?.id == track.id }) ?? false
                    let updateEvt = GroupPlaylistEventPayload(
                        id: UUID(),
                        senderID: deviceSenderID,
                        senderName: normalizedSenderName,
                        timestamp: Date().timeIntervalSince1970,
                        kind: .updateTrackVideoID,
                        trackID: track.id,
                        youtubeVideoID: resolvedVID
                    )
                    applyEvent(updateEvt, toGroupID: groupID, queueInOutbox: shouldQueueInOutbox)
                }
            }
        }
    }

    func sendSearchedSong(
        title: String,
        artist: String,
        youtubeVideoID: String?,
        durationSeconds: Double?,
        artworkURLString: String? = nil,
        to groupID: UUID,
        note: String? = nil,
        sticker: String? = nil,
        gifURL: String? = nil
    ) {
        guard let group = groups.first(where: { $0.id == groupID }) else { return }
        let cleanTitle = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanTitle.isEmpty else { return }
        let cleanArtist = artist.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanVID = normalizedOptional(youtubeVideoID)
        if containsDuplicateTrack(
            in: group,
            title: cleanTitle,
            artist: cleanArtist,
            youtubeVideoID: cleanVID,
            durationSeconds: durationSeconds
        ) {
            MediaManager.shared.statusMessage = "Already in \(group.name)"
            return
        }
        let cleanNote = normalizedOptional(note)
        let cleanSticker = normalizedOptional(sticker)
        let cleanGif = normalizedOptional(gifURL)
        let cleanArt = normalizedOptional(artworkURLString)
            ?? cleanVID.map { "https://i.ytimg.com/vi/\($0)/hqdefault.jpg" }
        let nowTS = Date().timeIntervalSince1970

        let track = GroupPlaylistTrack(
            id: UUID(),
            title: cleanTitle,
            artist: cleanArtist,
            youtubeVideoID: cleanVID,
            durationSeconds: durationSeconds,
            artworkURLString: cleanArt,
            addedBy: normalizedSenderName,
            addedAt: nowTS,
            note: cleanNote,
            sticker: cleanSticker,
            gifURL: cleanGif,
            addedBySenderID: deviceSenderID
        )

        var attachedMessage: GroupPlaylistMessage?
        if cleanNote != nil || cleanSticker != nil || cleanGif != nil {
            attachedMessage = GroupPlaylistMessage(
                id: UUID(),
                senderID: deviceSenderID,
                senderName: normalizedSenderName,
                text: cleanNote,
                sticker: cleanSticker,
                gifURL: cleanGif,
                trackID: track.id,
                trackTitle: track.title,
                trackArtist: cleanArtist,
                timestamp: nowTS
            )
        }

        let evt = GroupPlaylistEventPayload(
            id: UUID(),
            senderID: deviceSenderID,
            senderName: normalizedSenderName,
            timestamp: nowTS,
            kind: .addTrack,
            track: track,
            message: attachedMessage
        )
        applyEvent(evt, toGroupID: groupID, queueInOutbox: true)
        MediaManager.shared.statusMessage = "Added \"\(cleanTitle)\" to \(group.name)"

        if cleanVID == nil {
            Task {
                if let resolvedVID = await PlaylistURLImporter.findBestYouTubeVideoID(
                    title: cleanTitle,
                    artist: cleanArtist,
                    expectedDurationSeconds: TrendingArtistsService.trustworthyExpectedTrackDuration(durationSeconds)
                ) {
                    let shouldQueueInOutbox = groups
                        .first(where: { $0.id == groupID })?
                        .pendingOutbox
                        .contains(where: { $0.kind == .addTrack && $0.track?.id == track.id }) ?? false
                    let updateEvt = GroupPlaylistEventPayload(
                        id: UUID(),
                        senderID: deviceSenderID,
                        senderName: normalizedSenderName,
                        timestamp: Date().timeIntervalSince1970,
                        kind: .updateTrackVideoID,
                        trackID: track.id,
                        youtubeVideoID: resolvedVID
                    )
                    applyEvent(updateEvt, toGroupID: groupID, queueInOutbox: shouldQueueInOutbox)
                }
            }
        }
    }

    func sendMessage(
        text: String?,
        sticker: String?,
        gifURL: String? = nil,
        attachedTrack: GroupPlaylistTrack? = nil,
        to groupID: UUID
    ) {
        guard let group = groups.first(where: { $0.id == groupID }) else { return }
        let cleanText = normalizedOptional(text)
        let cleanSticker = normalizedOptional(sticker)
        let cleanGif = normalizedOptional(gifURL)
        guard cleanText != nil || cleanSticker != nil || cleanGif != nil else { return }

        let nowTS = Date().timeIntervalSince1970
        let existingTrackID = attachedTrack.flatMap { candidate in
            group.tracks.contains(where: { $0.id == candidate.id }) ? candidate.id : nil
        }
        let msg = GroupPlaylistMessage(
            id: UUID(),
            senderID: deviceSenderID,
            senderName: normalizedSenderName,
            text: cleanText,
            sticker: cleanSticker,
            gifURL: cleanGif,
            trackID: existingTrackID,
            trackTitle: attachedTrack?.title,
            trackArtist: attachedTrack?.artist,
            timestamp: nowTS
        )

        let evt = GroupPlaylistEventPayload(
            id: UUID(),
            senderID: deviceSenderID,
            senderName: normalizedSenderName,
            timestamp: nowTS,
            kind: .postMessage,
            message: msg
        )
        applyEvent(evt, toGroupID: groupID, queueInOutbox: true)
    }

    func removeTrack(_ trackID: UUID, from groupID: UUID) {
        guard let idx = groups.firstIndex(where: { $0.id == groupID }) else { return }
        // Causal Lamport timestamp guarantees a removal always wins over an add even with device clock skew.
        let trackAddedAt = groups[idx].tracks.first(where: { $0.id == trackID })?.addedAt ?? 0
        let existingRemoved = groups[idx].removedTrackTimestamps[trackID] ?? 0
        let causalTS = max(Date().timeIntervalSince1970, trackAddedAt + 0.001, existingRemoved + 0.001)

        let evt = GroupPlaylistEventPayload(
            id: UUID(),
            senderID: deviceSenderID,
            senderName: normalizedSenderName,
            timestamp: causalTS,
            kind: .removeTrack,
            trackID: trackID
        )
        applyEvent(evt, toGroupID: groupID, queueInOutbox: true)
    }

    // MARK: - Messages + Shortcuts Sync (Zero Servers, Zero Limits)

    func startObservingGroup(id: UUID) {
        _ = drainPendingSyncTokens()
        liveConnectedGroupID = groups.contains(where: { $0.id == id }) ? id : nil
    }

    func stopObservingGroup() {
        liveConnectedGroupID = nil
    }

    func refreshGroup(id: UUID) async {
        _ = drainPendingSyncTokens()
        if let idx = groups.firstIndex(where: { $0.id == id }) {
            groups[idx].lastSyncedAt = .now
            saveGroups()
        }
    }

    /// Builds a batched Messages sync payload (and optional `.musegroup` file for large playlists).
    /// Outbox items are NOT cleared until `markOutgoingEventsSent` is called after Messages reports `.sent`.
    func prepareOutgoingSync(
        for groupID: UUID,
        includeFullSnapshot: Bool = false
    ) -> GroupOutgoingSyncPayload? {
        guard let idx = groups.firstIndex(where: { $0.id == groupID }) else { return nil }
        let group = groups[idx]
        let sender = normalizedSenderName
        let nextSeq = group.outgoingSequence + 1

        let generatesSnapshot = includeFullSnapshot || group.needsFullSnapshot || group.pendingOutbox.isEmpty
        let events: [GroupPlaylistEventPayload]
        if generatesSnapshot {
            let compactTracks = group.tracks.map { track -> GroupPlaylistTrack in
                var wireTrack = track
                if let vid = wireTrack.youtubeVideoID, !vid.isEmpty {
                    wireTrack.artworkURLString = nil
                }
                return wireTrack
            }
            var seqSnapshot = group.lastSequenceBySender
            seqSnapshot[deviceSenderID] = max(seqSnapshot[deviceSenderID] ?? 0, nextSeq)
            let snapshot = GroupPlaylistEventPayload(
                id: UUID(),
                senderID: deviceSenderID,
                senderName: sender,
                timestamp: Date().timeIntervalSince1970,
                kind: .snapshot,
                playlistName: group.name,
                tracks: compactTracks,
                messages: Array(group.messages.suffix(25)),
                removedTrackTimestamps: group.removedTrackTimestamps,
                members: group.knownMembers,
                nameUpdatedAt: group.nameUpdatedAt,
                nameUpdatedBy: group.nameUpdatedBy,
                memberNamesBySenderID: group.memberNamesBySenderID,
                memberNameUpdatedAt: group.memberNameUpdatedAt,
                lastSequenceBySender: seqSnapshot
            )
            events = [snapshot]
        } else {
            events = compactOutbox(group.pendingOutbox, group: group)
        }

        let envelope = GroupSyncEnvelope(
            v: 1,
            code: Self.normalizeCode(group.code),
            name: group.name,
            senderID: deviceSenderID,
            senderName: sender,
            seq: nextSeq,
            digest: group.stateDigest,
            events: events
        )
        guard let token = GroupSyncCodec.encode(envelope) else { return nil }

        let summary = humanSummary(for: events, group: group, includeFullSnapshot: includeFullSnapshot || group.needsFullSnapshot)
        let messageText = "\(summary)\n\(token)"
        let isLarge = messageText.count > GroupSyncCodec.smsSafeCharacterLimit
        let fileURL: URL? = isLarge ? writeSyncFile(envelope: envelope, groupName: group.name) : nil

        return GroupOutgoingSyncPayload(
            groupID: groupID,
            text: messageText,
            fileURL: fileURL,
            eventIDs: group.pendingOutbox.map(\.id),
            isLarge: isLarge,
            includesFullSnapshot: generatesSnapshot
        )
    }

    /// Call ONLY after Messages/Share confirms the update actually went out.
    func markOutgoingEventsSent(_ eventIDs: [UUID], for groupID: UUID, clearOutOfSync: Bool = false) {
        guard let idx = groups.firstIndex(where: { $0.id == groupID }) else { return }
        let sentSet = Set(eventIDs)
        groups[idx].pendingOutbox.removeAll { sentSet.contains($0.id) }
        if clearOutOfSync {
            groups[idx].isOutOfSync = false
        }
        if clearOutOfSync || groups[idx].pendingOutbox.isEmpty {
            groups[idx].needsFullSnapshot = false
        }
        groups[idx].outgoingSequence += 1
        groups[idx].lastSyncedAt = .now
        saveGroups()
    }

    /// Processes one or more `MJRM1....END` tokens from pasted text, a deep link, or the Shortcuts Automation intent.
    @discardableResult
    func ingestSyncText(_ rawText: String, allowRejoin: Bool = false) -> GroupSyncIngestResult {
        let tokens = GroupSyncCodec.extractTokens(from: rawText)
        guard !tokens.isEmpty else {
            return GroupSyncIngestResult(appliedCount: 0, groupIDs: [], groupNames: [], spooledOffline: false)
        }

        // If storage isn't unlocked yet (e.g. cold locked-screen Shortcuts run), spool to UserDefaults for safe drain.
        if !groupsFile.isLoaded {
            loadGroups()
        }
        if !groupsFile.isLoaded {
            spoolPendingSyncTokens(tokens)
            return GroupSyncIngestResult(appliedCount: 0, groupIDs: [], groupNames: [], spooledOffline: true)
        }

        var appliedCount = 0
        var touchedIDs: [UUID] = []
        var touchedNames: [String] = []
        var appliedTokens: [String] = []

        for token in tokens {
            guard let envelope = GroupSyncCodec.decode(token: token) else { continue }
            if let group = applyEnvelope(envelope, allowRejoin: allowRejoin, deferSave: true) {
                appliedCount += 1
                appliedTokens.append(token)
                if !touchedIDs.contains(group.id) {
                    touchedIDs.append(group.id)
                    touchedNames.append(group.name)
                }
            }
        }
        if appliedCount > 0 && !saveGroups() {
            spoolPendingSyncTokens(appliedTokens)
            return GroupSyncIngestResult(
                appliedCount: 0,
                groupIDs: touchedIDs,
                groupNames: touchedNames,
                spooledOffline: true
            )
        }
        return GroupSyncIngestResult(
            appliedCount: appliedCount,
            groupIDs: touchedIDs,
            groupNames: touchedNames,
            spooledOffline: false
        )
    }

    /// Safe entry point for `ImportGroupSyncIntent` (Shortcuts Personal Automation).
    @discardableResult
    func ingestSyncTextFromIntent(_ rawText: String) -> GroupSyncIngestResult {
        ingestSyncText(rawText)
    }

    /// Imports a `.musegroup` file shared from Messages/Files for large playlists.
    @discardableResult
    func importSyncFile(at url: URL) -> GroupPlaylist? {
        let accessed = url.startAccessingSecurityScopedResource()
        defer { if accessed { url.stopAccessingSecurityScopedResource() } }
        guard let data = try? Data(contentsOf: url) else {
            lastSyncError = "Could not open group playlist sync file."
            return nil
        }
        if let envelope = try? JSONDecoder().decode(GroupSyncEnvelope.self, from: data) {
            let code = Self.normalizeCode(envelope.code)
            if leftGroupCodes.remove(code) != nil {
                persistLeftGroupCodes()
            }
            if let group = applyEnvelope(envelope, allowRejoin: true, deferSave: false) {
                pendingOpenGroupID = group.id
                return group
            }
            if let existing = groups.first(where: { Self.normalizeCode($0.code) == code }) {
                pendingOpenGroupID = existing.id
                return existing
            }
        }
        if let text = String(data: data, encoding: .utf8) {
            for tok in GroupSyncCodec.extractTokens(from: text) {
                if let env = GroupSyncCodec.decode(token: tok) {
                    let code = Self.normalizeCode(env.code)
                    if leftGroupCodes.remove(code) != nil {
                        persistLeftGroupCodes()
                    }
                }
            }
            let res = ingestSyncText(text, allowRejoin: true)
            if let gid = res.groupIDs.first, let group = groups.first(where: { $0.id == gid }) {
                pendingOpenGroupID = group.id
                return group
            }
        }
        lastSyncError = "That file isn't a valid MuseJRM Group Playlist update."
        return nil
    }

    @discardableResult
    func drainPendingSyncTokens() -> Int {
        let d = UserDefaults.standard
        guard let spooled = d.stringArray(forKey: Self.pendingTokensSpoolKey), !spooled.isEmpty else { return 0 }
        if !groupsFile.isLoaded { loadGroups() }
        guard groupsFile.isLoaded else { return 0 }
        var applied = 0
        for token in spooled {
            if let envelope = GroupSyncCodec.decode(token: token),
               applyEnvelope(envelope, allowRejoin: false, deferSave: true) != nil {
                applied += 1
            }
        }
        if applied == 0 {
            d.removeObject(forKey: Self.pendingTokensSpoolKey)
            return 0
        }
        if saveGroups() {
            d.removeObject(forKey: Self.pendingTokensSpoolKey)
            return applied
        } else {
            spoolPendingSyncTokens(spooled)
            return 0
        }
    }

    private func spoolPendingSyncTokens(_ tokens: [String]) {
        let d = UserDefaults.standard
        var existing = d.stringArray(forKey: Self.pendingTokensSpoolKey) ?? []
        for token in tokens where !existing.contains(token) {
            existing.append(token)
        }
        if existing.count > 100 {
            existing.removeFirst(existing.count - 100)
        }
        d.set(existing, forKey: Self.pendingTokensSpoolKey)
    }

    @discardableResult
    private func applyEnvelope(
        _ envelope: GroupSyncEnvelope,
        allowRejoin: Bool = false,
        deferSave: Bool = false
    ) -> GroupPlaylist? {
        let normCode = Self.normalizeCode(envelope.code)
        guard normCode.count >= 6 else { return nil }
        if !allowRejoin && leftGroupCodes.contains(normCode) {
            return nil
        }

        let groupID: UUID
        var didAutoCreate = false
        if let existing = groups.first(where: { Self.normalizeCode($0.code) == normCode }) {
            groupID = existing.id
        } else {
            let cleanName = envelope.name.trimmingCharacters(in: .whitespacesAndNewlines)
            let hasNameEvent = envelope.events.contains {
                $0.kind == .createRoom || $0.kind == .renamePlaylist || $0.kind == .snapshot
            }
            let now = Date().timeIntervalSince1970
            let initialNameTS = hasNameEvent ? 0 : (envelope.events.map(\.timestamp).min() ?? now)
            let initialNameBy = hasNameEvent ? "" : envelope.senderID
            let created = GroupPlaylist(
                id: UUID(),
                code: normCode,
                name: cleanName.isEmpty ? "Shared Playlist \(String(normCode.prefix(4)))" : cleanName,
                knownMembers: [normalizedSenderName],
                createdAt: .now,
                lastSyncedAt: .now,
                nameUpdatedAt: initialNameTS,
                nameUpdatedBy: initialNameBy,
                memberNamesBySenderID: [deviceSenderID: normalizedSenderName],
                memberNameUpdatedAt: [deviceSenderID: now]
            )
            groups.insert(created, at: 0)
            groupID = created.id
            didAutoCreate = true
        }

        let hasSnapshot = envelope.events.contains { $0.kind == .snapshot }
        let hadAllEventsBefore: Bool = {
            guard let idx = groups.firstIndex(where: { $0.id == groupID }) else { return false }
            let applied = Set(groups[idx].appliedEventIDs)
            return !envelope.events.isEmpty && envelope.events.allSatisfy { applied.contains($0.id) }
        }()
        let prevLastSeq: Int = {
            guard let idx = groups.firstIndex(where: { $0.id == groupID }) else { return 0 }
            return groups[idx].lastSequenceBySender[envelope.senderID] ?? 0
        }()

        var newEventsApplied = 0
        for event in envelope.events {
            if applyEvent(event, toGroupID: groupID, queueInOutbox: false, deferSave: true) {
                newEventsApplied += 1
            }
        }

        guard let idx = groups.firstIndex(where: { $0.id == groupID }) else { return nil }

        // Ignore no-op Tapback replays: don't bump timestamps, don't save disk, don't report updated.
        if newEventsApplied == 0 && !didAutoCreate {
            if groups[idx].isOutOfSync,
               !envelope.digest.isEmpty,
               envelope.digest == groups[idx].stateDigest {
                groups[idx].isOutOfSync = false
                if !deferSave {
                    saveGroups()
                }
            }
            return nil
        }

        if envelope.senderID != deviceSenderID, envelope.seq > 0 {
            if !hasSnapshot && !hadAllEventsBefore && envelope.seq > prevLastSeq {
                if (prevLastSeq > 0 && envelope.seq > prevLastSeq + 1) || (prevLastSeq == 0 && envelope.seq > 1) {
                    groups[idx].isOutOfSync = true
                }
            }
            groups[idx].lastSequenceBySender[envelope.senderID] = max(groups[idx].lastSequenceBySender[envelope.senderID] ?? prevLastSeq, envelope.seq)
            if groups[idx].isOutOfSync && envelope.seq < prevLastSeq && newEventsApplied > 0 {
                groups[idx].isOutOfSync = false
            }
        }

        if hasSnapshot || (!envelope.digest.isEmpty && envelope.digest == groups[idx].stateDigest) {
            groups[idx].isOutOfSync = false
        }
        groups[idx].lastSyncedAt = .now
        if !deferSave {
            saveGroups()
        }
        return groups[idx]
    }

    private func compactOutbox(_ outbox: [GroupPlaylistEventPayload], group: GroupPlaylist) -> [GroupPlaylistEventPayload] {
        // Coalesce videoID updates directly into pending addTrack events to keep SMS tokens tiny.
        var vidByTrack: [UUID: String] = [:]
        for evt in outbox where evt.kind == .updateTrackVideoID {
            if let tid = evt.trackID, let vid = evt.youtubeVideoID {
                vidByTrack[tid] = vid
            }
        }
        var result: [GroupPlaylistEventPayload] = []
        var mergedVIDTrackIDs: Set<UUID> = []
        for var evt in outbox {
            if evt.kind == .addTrack, var track = evt.track {
                if let vid = vidByTrack[track.id] {
                    track.youtubeVideoID = vid
                    evt.track = track
                    mergedVIDTrackIDs.insert(track.id)
                }
                result.append(evt)
            } else if evt.kind == .updateTrackVideoID, let tid = evt.trackID, mergedVIDTrackIDs.contains(tid) {
                continue
            } else {
                result.append(evt)
            }
        }
        return result
    }

    private func humanSummary(
        for events: [GroupPlaylistEventPayload],
        group: GroupPlaylist,
        includeFullSnapshot: Bool
    ) -> String {
        if includeFullSnapshot || events.contains(where: { $0.kind == .snapshot }) {
            return "🎵 \(group.name) — Full Playlist Sync (\(group.tracks.count) \(group.tracks.count == 1 ? "song" : "songs"))"
        }
        let added = events.compactMap { $0.kind == .addTrack ? $0.track : nil }
        let removedCount = events.filter { $0.kind == .removeTrack }.count
        let messagesCount = events.filter { $0.kind == .postMessage }.count
        if added.count == 1, removedCount == 0, messagesCount == 0, let first = added.first {
            let byArtist = first.artist.isEmpty ? "" : " — \(first.artist)"
            return "🎵 \(group.name): Added \"\(first.title)\"\(byArtist)"
        }
        var parts: [String] = []
        if !added.isEmpty { parts.append("+\(added.count) \(added.count == 1 ? "song" : "songs")") }
        if removedCount > 0 { parts.append("-\(removedCount) removed") }
        if messagesCount > 0 { parts.append("\(messagesCount) \(messagesCount == 1 ? "note" : "notes")") }
        if parts.isEmpty {
            return "🎵 \(group.name) updated"
        }
        return "🎵 \(group.name): " + parts.joined(separator: ", ")
    }

    private func writeSyncFile(envelope: GroupSyncEnvelope, groupName: String) -> URL? {
        let safe = groupName
            .replacingOccurrences(of: "[^A-Za-z0-9 _-]", with: "", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let baseName = safe.isEmpty ? "MuseJRM-Group" : String(safe.prefix(32))
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("\(baseName).musegroup")
        guard let data = try? JSONEncoder().encode(envelope) else { return nil }
        do {
            try data.write(to: url, options: [.atomic])
            return url
        } catch {
            return nil
        }
    }

    // MARK: - CRDT Event Application

    @discardableResult
    private func applyEvent(
        _ event: GroupPlaylistEventPayload,
        toGroupID groupID: UUID,
        queueInOutbox: Bool,
        deferSave: Bool = false
    ) -> Bool {
        guard let idx = groups.firstIndex(where: { $0.id == groupID }) else { return false }
        if groups[idx].appliedEventIDs.contains(event.id) {
            return false
        }

        groups[idx].appliedEventIDs.append(event.id)
        if groups[idx].appliedEventIDs.count > 600 {
            groups[idx].appliedEventIDs.removeFirst(groups[idx].appliedEventIDs.count - 600)
        }

        let isRemoteEvent = event.senderID != deviceSenderID
        let shouldMarkUnseen = isRemoteEvent && liveConnectedGroupID != groupID

        let cleanMember = event.senderName.trimmingCharacters(in: .whitespacesAndNewlines)
        if !event.senderID.isEmpty, !cleanMember.isEmpty {
            let currentTS = groups[idx].memberNameUpdatedAt[event.senderID] ?? 0
            if event.senderID != deviceSenderID {
                if event.timestamp >= currentTS || groups[idx].memberNamesBySenderID[event.senderID] == nil {
                    groups[idx].memberNamesBySenderID[event.senderID] = cleanMember
                    groups[idx].memberNameUpdatedAt[event.senderID] = max(currentTS, event.timestamp)
                    rebuildKnownMembers(at: idx, extraNames: [])
                }
            } else if event.timestamp >= currentTS {
                groups[idx].memberNamesBySenderID[event.senderID] = cleanMember
                groups[idx].memberNameUpdatedAt[event.senderID] = max(currentTS, event.timestamp)
                rebuildKnownMembers(at: idx, extraNames: [])
            }
        } else if !cleanMember.isEmpty && !groups[idx].knownMembers.contains(where: { $0.caseInsensitiveCompare(cleanMember) == .orderedSame }) {
            groups[idx].knownMembers.append(cleanMember)
            groups[idx].knownMembers.sort { $0.localizedCaseInsensitiveCompare($1) == .orderedAscending }
        }

        switch event.kind {
        case .createRoom, .renamePlaylist:
            if let newName = event.playlistName?.trimmingCharacters(in: .whitespacesAndNewlines), !newName.isEmpty {
                let currentTS = groups[idx].nameUpdatedAt
                let currentBy = groups[idx].nameUpdatedBy
                if event.timestamp > currentTS || (event.timestamp == currentTS && event.senderID >= currentBy) {
                    groups[idx].name = newName
                    groups[idx].nameUpdatedAt = event.timestamp
                    groups[idx].nameUpdatedBy = event.senderID
                }
            }

        case .joinPresence:
            break

        case .addTrack:
            guard var track = event.track else { break }
            if (track.addedBySenderID ?? "").isEmpty && !event.senderID.isEmpty {
                track.addedBySenderID = event.senderID
            }
            if (track.artworkURLString ?? "").isEmpty,
               let vid = track.youtubeVideoID, !vid.isEmpty {
                track.artworkURLString = "https://i.ytimg.com/vi/\(vid)/hqdefault.jpg"
            }
            if let removedAt = groups[idx].removedTrackTimestamps[track.id], removedAt >= track.addedAt {
                break
            }
            if !groups[idx].tracks.contains(where: { $0.id == track.id }) {
                groups[idx].tracks.append(track)
                sortTracks(&groups[idx].tracks)
                if shouldMarkUnseen && !groups[idx].unseenTrackIDs.contains(track.id) {
                    groups[idx].unseenTrackIDs.append(track.id)
                }
            }
            if let msg = event.message, msg.hasContent,
               !groups[idx].messages.contains(where: { $0.id == msg.id }) {
                groups[idx].messages.append(msg)
                sortMessages(&groups[idx].messages)
            }

        case .updateTrackVideoID:
            if let trackID = event.trackID,
               let vid = event.youtubeVideoID, !vid.isEmpty,
               let tIdx = groups[idx].tracks.firstIndex(where: { $0.id == trackID }) {
                groups[idx].tracks[tIdx].youtubeVideoID = vid
                if (groups[idx].tracks[tIdx].artworkURLString ?? "").isEmpty {
                    groups[idx].tracks[tIdx].artworkURLString = "https://i.ytimg.com/vi/\(vid)/hqdefault.jpg"
                }
            }

        case .removeTrack:
            if let trackID = event.trackID {
                let trackAddedAt = groups[idx].tracks.first(where: { $0.id == trackID })?.addedAt ?? 0
                let existingRemoved = groups[idx].removedTrackTimestamps[trackID] ?? 0
                groups[idx].removedTrackTimestamps[trackID] = max(existingRemoved, event.timestamp, trackAddedAt + 0.001)
                groups[idx].tracks.removeAll { $0.id == trackID }
                groups[idx].unseenTrackIDs.removeAll { $0 == trackID }
            }

        case .postMessage:
            if let msg = event.message, msg.hasContent,
               !groups[idx].messages.contains(where: { $0.id == msg.id }) {
                groups[idx].messages.append(msg)
                sortMessages(&groups[idx].messages)
            }

        case .snapshot:
            if let title = event.playlistName?.trimmingCharacters(in: .whitespacesAndNewlines),
               !title.isEmpty {
                let remoteTS = event.nameUpdatedAt ?? event.timestamp
                let remoteBy = event.nameUpdatedBy ?? event.senderID
                let currentTS = groups[idx].nameUpdatedAt
                let currentBy = groups[idx].nameUpdatedBy
                if remoteTS > currentTS || (remoteTS == currentTS && remoteBy >= currentBy) {
                    groups[idx].name = title
                    groups[idx].nameUpdatedAt = remoteTS
                    groups[idx].nameUpdatedBy = remoteBy
                }
            }
            if let remoteMemberMap = event.memberNamesBySenderID {
                for (sid, name) in remoteMemberMap {
                    // Never overwrite our own local display name from a remote snapshot.
                    if sid == deviceSenderID { continue }
                    let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
                    guard !sid.isEmpty && !trimmed.isEmpty else { continue }
                    let remoteNameTS = event.memberNameUpdatedAt?[sid] ?? event.timestamp
                    let localNameTS = groups[idx].memberNameUpdatedAt[sid] ?? 0
                    if remoteNameTS >= localNameTS || groups[idx].memberNamesBySenderID[sid] == nil {
                        groups[idx].memberNamesBySenderID[sid] = trimmed
                        groups[idx].memberNameUpdatedAt[sid] = max(localNameTS, remoteNameTS)
                    }
                }
            }
            if let remoteMemberMap = event.memberNamesBySenderID, !remoteMemberMap.isEmpty {
                rebuildKnownMembers(at: idx, extraNames: [])
            } else if let remoteMembers = event.members {
                rebuildKnownMembers(at: idx, extraNames: remoteMembers)
            }
            if let remoteSeqs = event.lastSequenceBySender {
                for (sid, seq) in remoteSeqs where sid != deviceSenderID && seq > 0 {
                    groups[idx].lastSequenceBySender[sid] = max(groups[idx].lastSequenceBySender[sid] ?? 0, seq)
                }
            }
            if let remoteRemoved = event.removedTrackTimestamps {
                for (tid, ts) in remoteRemoved {
                    groups[idx].removedTrackTimestamps[tid] = max(groups[idx].removedTrackTimestamps[tid] ?? 0, ts)
                }
            }
            if let remoteTracks = event.tracks {
                for var t in remoteTracks {
                    if (t.artworkURLString ?? "").isEmpty,
                       let vid = t.youtubeVideoID, !vid.isEmpty {
                        t.artworkURLString = "https://i.ytimg.com/vi/\(vid)/hqdefault.jpg"
                    }
                    if let removedAt = groups[idx].removedTrackTimestamps[t.id], removedAt >= t.addedAt {
                        continue
                    }
                    if let existingIdx = groups[idx].tracks.firstIndex(where: { $0.id == t.id }) {
                        // Backfill resolved videoID, artwork, or senderID if we didn't have it locally.
                        if (groups[idx].tracks[existingIdx].youtubeVideoID ?? "").isEmpty,
                           let remoteVID = t.youtubeVideoID, !remoteVID.isEmpty {
                            groups[idx].tracks[existingIdx].youtubeVideoID = remoteVID
                        }
                        if (groups[idx].tracks[existingIdx].artworkURLString ?? "").isEmpty,
                           let remoteArt = t.artworkURLString, !remoteArt.isEmpty {
                            groups[idx].tracks[existingIdx].artworkURLString = remoteArt
                        }
                        if (groups[idx].tracks[existingIdx].addedBySenderID ?? "").isEmpty,
                           let remoteSID = t.addedBySenderID, !remoteSID.isEmpty {
                            groups[idx].tracks[existingIdx].addedBySenderID = remoteSID
                        }
                    } else {
                        groups[idx].tracks.append(t)
                        if shouldMarkUnseen && !groups[idx].unseenTrackIDs.contains(t.id) {
                            groups[idx].unseenTrackIDs.append(t.id)
                        }
                    }
                }
                sortTracks(&groups[idx].tracks)
            }
            if let remoteMessages = event.messages {
                for m in remoteMessages where m.hasContent {
                    if !groups[idx].messages.contains(where: { $0.id == m.id }) {
                        groups[idx].messages.append(m)
                    }
                }
                sortMessages(&groups[idx].messages)
            }
        }

        // Copy the lookup table out first to avoid exclusivity violations while mutating `groups`.
        let removedTimestamps = groups[idx].removedTrackTimestamps
        groups[idx].tracks.removeAll { track in
            if let removedAt = removedTimestamps[track.id], removedAt >= track.addedAt {
                return true
            }
            return false
        }
        if !groups[idx].unseenTrackIDs.isEmpty {
            let remainingTrackIDs = Set(groups[idx].tracks.map(\.id))
            groups[idx].unseenTrackIDs.removeAll { !remainingTrackIDs.contains($0) }
        }

        if queueInOutbox {
            groups[idx].pendingOutbox.append(event)
            if groups[idx].pendingOutbox.count > 120 {
                groups[idx].pendingOutbox.removeFirst(groups[idx].pendingOutbox.count - 120)
                groups[idx].needsFullSnapshot = true
            }
        }

        groups[idx].lastSyncedAt = .now
        if !deferSave {
            saveGroups()
        }
        return true
    }

    private func rebuildKnownMembers(at idx: Int, extraNames: [String]) {
        var result: [String] = []
        var seen: Set<String> = []
        let mappedNames = groups[idx].memberNamesBySenderID
            .sorted { $0.key < $1.key }
            .map(\.value)
        for name in mappedNames + extraNames {
            let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty, seen.insert(trimmed.lowercased()).inserted {
                result.append(trimmed)
            }
        }
        result.sort { $0.localizedCaseInsensitiveCompare($1) == .orderedAscending }
        if !result.isEmpty {
            groups[idx].knownMembers = result
        }
    }

    private func sortTracks(_ list: inout [GroupPlaylistTrack]) {
        list.sort { lhs, rhs in
            if lhs.addedAt != rhs.addedAt { return lhs.addedAt < rhs.addedAt }
            return lhs.id.uuidString < rhs.id.uuidString
        }
    }

    private func sortMessages(_ list: inout [GroupPlaylistMessage]) {
        list.sort { lhs, rhs in
            if lhs.timestamp != rhs.timestamp { return lhs.timestamp < rhs.timestamp }
            return lhs.id.uuidString < rhs.id.uuidString
        }
    }

    // MARK: - Playback & Local Matching

    func matchingLocalItem(for track: GroupPlaylistTrack) -> MediaItem? {
        MediaManager.shared.findVerifiedLocalMatch(
            title: track.title,
            artist: track.artist.isEmpty ? nil : track.artist,
            expectedDuration: TrendingArtistsService.trustworthyExpectedTrackDuration(track.durationSeconds),
            videoID: track.youtubeVideoID
        )
    }

    func playTrack(
        _ track: GroupPlaylistTrack,
        in groupID: UUID,
        downloader: WebMediaDownloader,
        saveOfflineOnly: Bool = false,
        isAutoAdvance: Bool = false
    ) async -> Bool {
        var playGen: UInt64 = 0
        let startIntentGen = MediaManager.shared.playbackIntentGeneration
        if !saveOfflineOnly {
            if !isAutoAdvance {
                consecutivePlaybackFailures = 0
            }
            groupPlayGeneration &+= 1
            playGen = groupPlayGeneration
            activeGroupID = groupID
            activeGroupTrackID = track.id

            if let group = groups.first(where: { $0.id == groupID }) {
                let orderedIDs = orderedTracks(for: group).map(\.id.uuidString)
                shuffleBag.sync(queue: orderedIDs, current: track.id.uuidString, contextKey: groupID.uuidString)
            }

            MediaManager.shared.externalQueueNextHandler = { [weak self] isManualSkip in
                guard let self else { return false }
                return self.stepGroupPlayback(offset: 1, downloader: downloader, isManualSkip: isManualSkip)
            }
            MediaManager.shared.externalQueuePreviousHandler = { [weak self] in
                guard let self else { return false }
                return self.stepGroupPlayback(offset: -1, downloader: downloader, isManualSkip: true)
            }
        }

        func isStillValidPlayback() -> Bool {
            saveOfflineOnly || (
                groupPlayGeneration == playGen &&
                activeGroupID == groupID &&
                MediaManager.shared.playbackIntentGeneration == startIntentGen &&
                !Task.isCancelled
            )
        }

        if let localMatch = matchingLocalItem(for: track) {
            if saveOfflineOnly { return true }
            if isAutoAdvance && MediaManager.shared.isUserPaused { return false }
            let started = MediaManager.shared.play(localMatch, inPlaylist: nil, keepExternalQueue: true)
            if started {
                consecutivePlaybackFailures = 0
                prewarmNextGroupTrack(after: track.id, in: groupID)
            }
            return started
        }

        resolvingTrackID = track.id
        defer {
            if resolvingTrackID == track.id {
                resolvingTrackID = nil
            }
        }

        var videoID = track.youtubeVideoID
        let safeExpectedDur = TrendingArtistsService.trustworthyExpectedTrackDuration(track.durationSeconds)
        if videoID == nil {
            videoID = await PlaylistURLImporter.findBestYouTubeVideoID(
                title: track.title,
                artist: track.artist,
                expectedDurationSeconds: safeExpectedDur
            )
            guard isStillValidPlayback() else { return false }
            if let videoID,
               let idx = groups.firstIndex(where: { $0.id == groupID }),
               let tIdx = groups[idx].tracks.firstIndex(where: { $0.id == track.id }) {
                groups[idx].tracks[tIdx].youtubeVideoID = videoID
                saveGroups()
            }
        }

        guard isStillValidPlayback() else { return false }
        if let vid = videoID, !vid.isEmpty,
           let localByVID = MediaManager.shared.existingMediaItem(forVideoID: vid) {
            if saveOfflineOnly { return true }
            if isAutoAdvance && MediaManager.shared.isUserPaused { return false }
            let started = MediaManager.shared.play(localByVID, inPlaylist: nil, keepExternalQueue: true)
            if started {
                prewarmNextGroupTrack(after: track.id, in: groupID)
            }
            return started
        }
        guard let vid = videoID,
              let watchURL = URL(string: "https://www.youtube.com/watch?v=\(vid)") else {
            MediaManager.shared.errorMessage = "Could not load stream for \"\(track.title)\"."
            return false
        }
        let resolved = await YouTubeStreamResolver.resolveStreamsWithUnrestrictedFallback(
            for: watchURL,
            videoID: vid,
            titleHint: track.title,
            authorHint: track.artist,
            durationHint: safeExpectedDur,
            interactiveFast: true,
            preferAudio: true
        )
        guard isStillValidPlayback() else { return false }
        guard let resolved, !resolved.streams.isEmpty else {
            MediaManager.shared.errorMessage = "Could not load stream for \"\(track.title)\"."
            return false
        }

        if !saveOfflineOnly && isAutoAdvance && MediaManager.shared.isUserPaused {
            return false
        }

        let orderedRemote = DiscoverQueueService.prioritizedPlayableStreams(
            from: resolved.streams,
            preferVideo: false
        )
        guard let primary = orderedRemote.first else {
            MediaManager.shared.errorMessage = "No playable audio/video stream found for \"\(track.title)\"."
            return false
        }

        let verifiedDur = (resolved.durationSeconds ?? 0) > 10 ? resolved.durationSeconds : safeExpectedDur
        let resolvedArtwork = track.artworkURLString.flatMap(URL.init(string:))
            ?? URL(string: "https://i.ytimg.com/vi/\(vid)/hqdefault.jpg")
        let taggedPrimary = DetectedBrowserMedia(
            url: primary.url,
            pairedAudioURL: primary.pairedAudioURL,
            isHLS: primary.isHLS,
            isAudio: primary.isAudio,
            title: track.title,
            author: track.artist.isEmpty ? resolved.author : track.artist,
            qualityLabel: primary.qualityLabel,
            referer: primary.referer,
            customHeaders: primary.customHeaders,
            durationSeconds: verifiedDur ?? primary.durationSeconds,
            isActivelyPlaying: !saveOfflineOnly
        )

        if saveOfflineOnly || autoSaveIncomingTracks {
            var localOrSaved: MediaItem? = MediaManager.shared.existingMediaItem(forVideoID: vid)
                ?? matchingLocalItem(for: track)
            if localOrSaved == nil,
               !downloader.isDownloadAlreadyActive(url: taggedPrimary.url, videoID: vid, title: track.title) {
                let audioOnlyPreferred = AppSettings.shouldCacheAudioOnly(isOnCellular: NetworkStatus.shared.isOnCellular)
                localOrSaved = await downloader.downloadGroupTrackOffline(
                    taggedPrimary,
                    fallbackStreams: Array(orderedRemote.dropFirst()),
                    sourceVideoID: vid,
                    preferAudioOnly: audioOnlyPreferred,
                    isVerifiedCatalogMetadata: !track.artist.isEmpty
                )
            }
            if !saveOfflineOnly {
                guard isStillValidPlayback() else { return false }
                if let savedItem = localOrSaved {
                    if isAutoAdvance && MediaManager.shared.isUserPaused { return false }
                    let started = MediaManager.shared.play(savedItem, inPlaylist: nil, keepExternalQueue: true)
                    if started {
                        prewarmNextGroupTrack(after: track.id, in: groupID)
                    }
                    return started
                }
            }
            if saveOfflineOnly {
                return localOrSaved != nil
            }
        }

        guard isStillValidPlayback() else { return false }
        if isAutoAdvance && MediaManager.shared.isUserPaused { return false }

        let primaryRemote = orderedRemote.first ?? taggedPrimary
        let remoteFallbacks = orderedRemote.dropFirst().map {
            RemoteStreamCandidate(
                url: $0.url,
                headers: $0.customHeaders,
                isVideo: DiscoverQueueService.candidateIsVideo($0, preferVideo: false)
            )
        }
        let expectedPlayGen = playGen
        MediaManager.shared.playRemoteStream(
            url: primaryRemote.url,
            title: track.title,
            artist: taggedPrimary.author,
            headers: primaryRemote.customHeaders,
            isVideo: DiscoverQueueService.candidateIsVideo(primaryRemote, preferVideo: false),
            keepExternalQueue: true,
            sourceVideoID: vid,
            artworkURL: resolvedArtwork,
            durationSeconds: verifiedDur,
            fallbackCandidates: remoteFallbacks,
            onRetryResolve: {
                guard let fresh = await YouTubeStreamResolver.resolveStreamsWithUnrestrictedFallback(
                    for: watchURL,
                    videoID: vid,
                    titleHint: track.title,
                    authorHint: track.artist,
                    durationHint: verifiedDur,
                    bypassCache: true,
                    interactiveFast: true,
                    preferAudio: true,
                    preferAlternateClients: true
                ) else { return nil }
                return DiscoverQueueService.prioritizedPlayableStreams(from: fresh.streams, preferVideo: false).map {
                    RemoteStreamCandidate(
                        url: $0.url,
                        headers: $0.customHeaders,
                        isVideo: DiscoverQueueService.candidateIsVideo($0, preferVideo: false)
                    )
                }
            },
            onTerminalFailure: { [weak self] in
                guard let self,
                      !MediaManager.shared.isUserPaused,
                      self.groupPlayGeneration == expectedPlayGen,
                      self.activeGroupID == groupID,
                      self.activeGroupTrackID == track.id,
                      let group = self.groups.first(where: { $0.id == groupID }),
                      group.tracks.count > 1 else {
                    return false
                }
                if MediaManager.shared.currentTime > 5 {
                    self.consecutivePlaybackFailures = 0
                }
                let cap = min(group.tracks.count, 5)
                guard self.consecutivePlaybackFailures < cap else {
                    return false
                }
                self.consecutivePlaybackFailures += 1
                return self.stepGroupPlayback(
                    offset: 1,
                    downloader: downloader,
                    isManualSkip: false,
                    consecutiveFailures: self.consecutivePlaybackFailures
                )
            }
        )
        prewarmNextGroupTrack(after: track.id, in: groupID)
        return true
    }

    private func peekUpcomingTracks(after trackID: UUID, in group: GroupPlaylist, limit: Int) -> [GroupPlaylistTrack] {
        let tracks = orderedTracks(for: group)
        guard tracks.count > 1, limit > 0 else { return [] }
        let media = MediaManager.shared
        var results: [GroupPlaylistTrack] = []
        var seenIDs: Set<UUID> = [trackID]

        if media.isShuffleEnabled {
            var bagCopy = shuffleBag
            let queueIDs = tracks.map(\.id.uuidString)
            let allowNewCycle = media.repeatMode != .off
            var cursorID = trackID.uuidString
            for _ in 0..<limit {
                guard let nextID = bagCopy.next(
                    queue: queueIDs,
                    current: cursorID,
                    contextKey: group.id.uuidString,
                    consume: true,
                    allowNewCycle: allowNewCycle
                ), let matched = tracks.first(where: { $0.id.uuidString == nextID }) else {
                    break
                }
                if seenIDs.insert(matched.id).inserted {
                    results.append(matched)
                }
                cursorID = nextID
            }
            return results
        }

        guard let currentIdx = tracks.firstIndex(where: { $0.id == trackID }) else { return [] }
        for step in 1...limit {
            if currentIdx + step >= tracks.count && media.repeatMode == .off {
                break
            }
            let candidate = tracks[(currentIdx + step) % tracks.count]
            if seenIDs.insert(candidate.id).inserted {
                results.append(candidate)
            }
        }
        return results
    }

    private func prewarmNextGroupTrack(after currentTrackID: UUID, in groupID: UUID) {
        nextTrackPrewarmTask?.cancel()
        guard let group = groups.first(where: { $0.id == groupID }) else {
            return
        }
        let upcoming = peekUpcomingTracks(after: currentTrackID, in: group, limit: 2)
            .filter { matchingLocalItem(for: $0) == nil }
        guard !upcoming.isEmpty else {
            return
        }
        let info = ProcessInfo.processInfo
        guard info.thermalState != .critical else { return }

        nextTrackPrewarmTask = Task { [weak self] in
            guard let self else { return }
            let pathGenBefore = NetworkStatus.shared.pathGeneration
            await withTaskGroup(of: Void.self) { taskGroup in
                for (offset, nextTrack) in upcoming.enumerated() {
                    taskGroup.addTask { @MainActor [weak self] in
                        guard let self, !Task.isCancelled else { return }
                        let safeDur = TrendingArtistsService.trustworthyExpectedTrackDuration(nextTrack.durationSeconds)
                        var videoID = nextTrack.youtubeVideoID
                        if (videoID ?? "").isEmpty {
                            videoID = await PlaylistURLImporter.findBestYouTubeVideoID(
                                title: nextTrack.title,
                                artist: nextTrack.artist,
                                expectedDurationSeconds: safeDur
                            )
                            guard !Task.isCancelled else { return }
                            if let vid = videoID, !vid.isEmpty,
                               let gIdx = self.groups.firstIndex(where: { $0.id == groupID }),
                               let tIdx = self.groups[gIdx].tracks.firstIndex(where: { $0.id == nextTrack.id }) {
                                self.groups[gIdx].tracks[tIdx].youtubeVideoID = vid
                                if (self.groups[gIdx].tracks[tIdx].artworkURLString ?? "").isEmpty {
                                    self.groups[gIdx].tracks[tIdx].artworkURLString = "https://i.ytimg.com/vi/\(vid)/hqdefault.jpg"
                                }
                                self.saveGroups()
                            }
                        }
                        guard !Task.isCancelled,
                              let vid = videoID, !vid.isEmpty,
                              MediaManager.shared.existingMediaItem(forVideoID: vid) == nil,
                              let watchURL = URL(string: "https://www.youtube.com/watch?v=\(vid)") else {
                            return
                        }
                        guard let resolved = await YouTubeStreamResolver.resolveStreamsWithUnrestrictedFallback(
                            for: watchURL,
                            videoID: vid,
                            titleHint: nextTrack.title,
                            authorHint: nextTrack.artist,
                            durationHint: safeDur,
                            allowBrowserResolver: false,
                            preferAudio: true
                        ), !resolved.streams.isEmpty else {
                            return
                        }
                        guard !Task.isCancelled,
                              NetworkStatus.shared.pathGeneration == pathGenBefore,
                              !NetworkStatus.shared.isConstrained else {
                            return
                        }
                        let audioStreams = DiscoverQueueService.prioritizedPlayableStreams(from: resolved.streams, preferVideo: false)
                        if let nextAudio = audioStreams.first(where: {
                            LocalMediaCacheProxy.isCacheableAudioPrefetchCandidate(
                                url: $0.url,
                                isVideo: DiscoverQueueService.candidateIsVideo($0, preferVideo: false),
                                isHLS: $0.isHLS
                            )
                        }) {
                            await LocalMediaCacheProxy.prepareOpening(
                                of: nextAudio.url,
                                headers: nextAudio.customHeaders,
                                bytes: JamSongs.openingBytes,
                                imminent: offset == 0
                            )
                        }
                    }
                }
            }
        }
    }

    private func stepGroupPlayback(
        offset: Int,
        downloader: WebMediaDownloader,
        isManualSkip: Bool,
        consecutiveFailures: Int = 0
    ) -> Bool {
        if consecutiveFailures == 0 {
            consecutivePlaybackFailures = 0
        }
        guard let gid = activeGroupID,
              let group = groups.first(where: { $0.id == gid }) else {
            return false
        }
        let tracks = orderedTracks(for: group)
        guard !tracks.isEmpty else { return false }

        let currentIdx = activeGroupTrackID.flatMap { tid in tracks.firstIndex(where: { $0.id == tid }) } ?? 0
        let count = tracks.count
        let media = MediaManager.shared
        let nextTrack: GroupPlaylistTrack
        if media.isShuffleEnabled && count > 1 {
            let queueIDs = tracks.map(\.id.uuidString)
            let currentID = activeGroupTrackID?.uuidString
            let ctx = gid.uuidString
            if offset < 0 {
                if let prevID = shuffleBag.previous(queue: queueIDs, current: currentID, contextKey: ctx),
                   let prev = tracks.first(where: { $0.id.uuidString == prevID }) {
                    nextTrack = prev
                } else {
                    let fallbackIdx = ((currentIdx + offset) % count + count) % count
                    nextTrack = tracks[fallbackIdx]
                }
            } else {
                let allowNewCycle = isManualSkip || media.repeatMode != .off
                if let nextID = shuffleBag.next(
                    queue: queueIDs,
                    current: currentID,
                    contextKey: ctx,
                    consume: true,
                    allowNewCycle: allowNewCycle
                ), let picked = tracks.first(where: { $0.id.uuidString == nextID }) {
                    nextTrack = picked
                } else if !allowNewCycle {
                    media.pause()
                    return true
                } else {
                    let fallbackIdx = ((currentIdx + offset) % count + count) % count
                    nextTrack = tracks[fallbackIdx]
                }
            }
        } else if !isManualSkip && offset > 0 && currentIdx + offset >= count && media.repeatMode == .off {
            media.pause()
            return true
        } else {
            let nextIdx = ((currentIdx + offset) % count + count) % count
            nextTrack = tracks[nextIdx]
        }

        activeGroupTrackID = nextTrack.id
        stepPlaybackTask?.cancel()
        let genBeforeStep = groupPlayGeneration
        let expectedGen = genBeforeStep &+ 1
        let startIntentGen = media.playbackIntentGeneration

        stepPlaybackTask = Task { @MainActor [weak self] in
            guard let self,
                  !Task.isCancelled,
                  self.groupPlayGeneration == genBeforeStep,
                  self.activeGroupID == gid else { return }
            let ok = await self.playTrack(
                nextTrack,
                in: gid,
                downloader: downloader,
                saveOfflineOnly: false,
                isAutoAdvance: !isManualSkip && !media.isUserPaused
            )
            if !ok,
               !Task.isCancelled,
               self.groupPlayGeneration == expectedGen,
               MediaManager.shared.playbackIntentGeneration == startIntentGen,
               !MediaManager.shared.isUserPaused {
                let nextFailures = consecutiveFailures + 1
                let cap = min(count, 5)
                if count > 1 && nextFailures < cap && self.activeGroupID == gid {
                    self.consecutivePlaybackFailures = nextFailures
                    _ = self.stepGroupPlayback(
                        offset: offset >= 0 ? 1 : -1,
                        downloader: downloader,
                        isManualSkip: false,
                        consecutiveFailures: nextFailures
                    )
                } else {
                    MediaManager.shared.pause()
                }
            }
        }
        return true
    }

    // MARK: - Persistence & Helpers

    private var normalizedSenderName: String {
        let trimmed = userDisplayName.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? UIDevice.current.name : trimmed
    }

    @ObservationIgnored private let groupsFile = RecordFile<[GroupPlaylist]>(
        url: LibraryRestore.appLibrary.appSupport.appendingPathComponent("group_playlists.json")
    )

    @discardableResult
    private func saveGroups() -> Bool {
        if !groupsFile.isLoaded { loadGroups() }
        return groupsFile.save(groups)
    }

    private func loadGroups(forceReplace: Bool = false) {
        let wasLoaded = groupsFile.isLoaded
        switch groupsFile.load() {
        case .value(let saved), .spareCopy(let saved):
            if forceReplace {
                groups = saved
            } else {
                let added = wasLoaded ? [] : groups.filter { group in !saved.contains { $0.id == group.id } }
                groups = saved + added
            }
        case .none:
            if forceReplace {
                groups = []
                clearActiveGroupPlaybackState()
            }
        case .lost, .unavailable:
            break
        }
    }

    // MARK: - Restoring a backup

    func reloadFromDisk() {
        loadGroups(forceReplace: true)
    }

    func addMissing(fromBackup data: Data) {
        guard let backup = try? JSONDecoder().decode([GroupPlaylist].self, from: data) else { return }
        var changed = false
        for var backedUp in backup {
            if let existingIdx = groups.firstIndex(where: {
                $0.id == backedUp.id || Self.normalizeCode($0.code) == Self.normalizeCode(backedUp.code)
            }) {
                // Merge tracks, messages, tombstones, and sync sequence numbers instead of discarding updates from the backup.
                if backedUp.outgoingSequence > groups[existingIdx].outgoingSequence {
                    groups[existingIdx].outgoingSequence = backedUp.outgoingSequence
                    changed = true
                }
                for (sid, seq) in backedUp.lastSequenceBySender {
                    let prev = groups[existingIdx].lastSequenceBySender[sid] ?? 0
                    if seq > prev {
                        groups[existingIdx].lastSequenceBySender[sid] = seq
                        changed = true
                    }
                }
                for (tid, ts) in backedUp.removedTrackTimestamps {
                    let prev = groups[existingIdx].removedTrackTimestamps[tid] ?? 0
                    if ts > prev {
                        groups[existingIdx].removedTrackTimestamps[tid] = ts
                        changed = true
                    }
                }
                for track in backedUp.tracks {
                    if let removedAt = groups[existingIdx].removedTrackTimestamps[track.id], removedAt >= track.addedAt {
                        continue
                    }
                    if !groups[existingIdx].tracks.contains(where: { $0.id == track.id }) {
                        groups[existingIdx].tracks.append(track)
                        changed = true
                    }
                }
                // Prune any local tracks that are now tombstoned by merged removedTrackTimestamps.
                let mergedRemoved = groups[existingIdx].removedTrackTimestamps
                let beforeCount = groups[existingIdx].tracks.count
                groups[existingIdx].tracks.removeAll { track in
                    if let removedAt = mergedRemoved[track.id], removedAt >= track.addedAt {
                        return true
                    }
                    return false
                }
                if groups[existingIdx].tracks.count != beforeCount {
                    changed = true
                }
                if !groups[existingIdx].unseenTrackIDs.isEmpty {
                    let remainingIDs = Set(groups[existingIdx].tracks.map(\.id))
                    groups[existingIdx].unseenTrackIDs.removeAll { !remainingIDs.contains($0) }
                }
                for msg in backedUp.messages where msg.hasContent {
                    if !groups[existingIdx].messages.contains(where: { $0.id == msg.id }) {
                        groups[existingIdx].messages.append(msg)
                        changed = true
                    }
                }
                sortTracks(&groups[existingIdx].tracks)
                sortMessages(&groups[existingIdx].messages)
            } else {
                let backedUpRemoved = backedUp.removedTrackTimestamps
                backedUp.tracks.removeAll { track in
                    if let removedAt = backedUpRemoved[track.id], removedAt >= track.addedAt {
                        return true
                    }
                    return false
                }
                groups.append(backedUp)
                changed = true
            }
        }
        if changed {
            saveGroups()
        }
    }
}
