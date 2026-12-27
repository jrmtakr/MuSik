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
    var pendingOutbox: [GroupPlaylistEventPayload] = []
    var outgoingSequence: Int = 0
    var lastSequenceBySender: [String: Int] = [:]
    var isOutOfSync: Bool = false
    var needsFullSnapshot: Bool = false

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
        case pendingOutbox
        case outgoingSequence
        case lastSequenceBySender
        case isOutOfSync
        case needsFullSnapshot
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
        pendingOutbox: [GroupPlaylistEventPayload] = [],
        outgoingSequence: Int = 0,
        lastSequenceBySender: [String: Int] = [:],
        isOutOfSync: Bool = false,
        needsFullSnapshot: Bool = false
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
        self.pendingOutbox = pendingOutbox
        self.outgoingSequence = outgoingSequence
        self.lastSequenceBySender = lastSequenceBySender
        self.isOutOfSync = isOutOfSync
        self.needsFullSnapshot = needsFullSnapshot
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
        pendingOutbox = try c.decodeIfPresent([GroupPlaylistEventPayload].self, forKey: .pendingOutbox) ?? []
        outgoingSequence = try c.decodeIfPresent(Int.self, forKey: .outgoingSequence) ?? 0
        lastSequenceBySender = try c.decodeIfPresent([String: Int].self, forKey: .lastSequenceBySender) ?? [:]
        isOutOfSync = try c.decodeIfPresent(Bool.self, forKey: .isOutOfSync) ?? false
        needsFullSnapshot = try c.decodeIfPresent(Bool.self, forKey: .needsFullSnapshot) ?? false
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

    var groups: [GroupPlaylist] = []
    var userDisplayName: String {
        didSet {
            UserDefaults.standard.set(userDisplayName, forKey: Self.memberNameDefaultsKey)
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

    @ObservationIgnored private let deviceSenderID: String
    @ObservationIgnored private var groupPlayGeneration: UInt64 = 0

    private static let memberNameDefaultsKey = "musicplayer.group.memberName"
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
        self.autoSaveIncomingTracks = d.bool(forKey: Self.autoSaveDefaultsKey)
        _ = LibraryRestore.recoverAtLaunch
        loadGroups()
        _ = drainPendingSyncTokens()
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
            memberNamesBySenderID: [deviceSenderID: sender]
        )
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
            let ingest = ingestSyncText(input)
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
            memberNamesBySenderID: [deviceSenderID: sender]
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
        groups.removeAll { $0.id == id }
        saveGroups()
        if activeGroupID == id {
            clearActiveGroupPlaybackState()
        }
    }

    func clearActiveGroupPlaybackState() {
        activeGroupID = nil
        activeGroupTrackID = nil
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

    func sendLocalItem(
        _ item: MediaItem,
        to groupID: UUID,
        note: String? = nil,
        sticker: String? = nil,
        gifURL: String? = nil
    ) {
        guard let group = groups.first(where: { $0.id == groupID }) else { return }
        let existingVID = MediaManager.shared.sourceVideoID(for: item)
        let cleanArtist = (item.artist ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanNote = normalizedOptional(note)
        let cleanSticker = normalizedOptional(sticker)
        let cleanGif = normalizedOptional(gifURL)
        let nowTS = Date().timeIntervalSince1970

        let track = GroupPlaylistTrack(
            id: UUID(),
            title: item.displayTitle,
            artist: cleanArtist,
            youtubeVideoID: existingVID,
            durationSeconds: item.durationSeconds,
            addedBy: normalizedSenderName,
            addedAt: nowTS,
            note: cleanNote,
            sticker: cleanSticker,
            gifURL: cleanGif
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
        let cleanNote = normalizedOptional(note)
        let cleanSticker = normalizedOptional(sticker)
        let cleanGif = normalizedOptional(gifURL)
        let cleanArt = normalizedOptional(artworkURLString)
        let cleanVID = normalizedOptional(youtubeVideoID)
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
            gifURL: cleanGif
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
            let snapshot = GroupPlaylistEventPayload(
                id: UUID(),
                senderID: deviceSenderID,
                senderName: sender,
                timestamp: Date().timeIntervalSince1970,
                kind: .snapshot,
                playlistName: group.name,
                tracks: group.tracks,
                messages: Array(group.messages.suffix(80)),
                removedTrackTimestamps: group.removedTrackTimestamps,
                members: group.knownMembers,
                nameUpdatedAt: group.nameUpdatedAt,
                nameUpdatedBy: group.nameUpdatedBy,
                memberNamesBySenderID: group.memberNamesBySenderID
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
    func ingestSyncText(_ rawText: String) -> GroupSyncIngestResult {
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
            if let group = applyEnvelope(envelope) {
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
        if let envelope = try? JSONDecoder().decode(GroupSyncEnvelope.self, from: data),
           let group = applyEnvelope(envelope) {
            pendingOpenGroupID = group.id
            return group
        }
        if let text = String(data: data, encoding: .utf8) {
            let res = ingestSyncText(text)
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
            if let envelope = GroupSyncCodec.decode(token: token), applyEnvelope(envelope) != nil {
                applied += 1
            }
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
    private func applyEnvelope(_ envelope: GroupSyncEnvelope) -> GroupPlaylist? {
        let normCode = Self.normalizeCode(envelope.code)
        guard normCode.count >= 6 else { return nil }

        let groupID: UUID
        if let existing = groups.first(where: { Self.normalizeCode($0.code) == normCode }) {
            groupID = existing.id
        } else {
            let cleanName = envelope.name.trimmingCharacters(in: .whitespacesAndNewlines)
            let created = GroupPlaylist(
                id: UUID(),
                code: normCode,
                name: cleanName.isEmpty ? "Shared Playlist \(String(normCode.prefix(4)))" : cleanName,
                knownMembers: [normalizedSenderName],
                createdAt: .now,
                lastSyncedAt: .now,
                memberNamesBySenderID: [deviceSenderID: normalizedSenderName]
            )
            groups.insert(created, at: 0)
            groupID = created.id
        }

        let hasSnapshot = envelope.events.contains { $0.kind == .snapshot }
        let hadAllEventsBefore: Bool = {
            guard let idx = groups.firstIndex(where: { $0.id == groupID }) else { return false }
            let applied = Set(groups[idx].appliedEventIDs)
            return !envelope.events.isEmpty && envelope.events.allSatisfy { applied.contains($0.id) }
        }()
        if let idx = groups.firstIndex(where: { $0.id == groupID }),
           envelope.senderID != deviceSenderID,
           envelope.seq > 0 {
            let lastSeq = groups[idx].lastSequenceBySender[envelope.senderID] ?? 0
            if !hasSnapshot && !hadAllEventsBefore && envelope.seq > lastSeq {
                if (lastSeq > 0 && envelope.seq > lastSeq + 1) || (lastSeq == 0 && envelope.seq > 1) {
                    groups[idx].isOutOfSync = true
                }
            }
            groups[idx].lastSequenceBySender[envelope.senderID] = max(lastSeq, envelope.seq)
        }

        for event in envelope.events {
            applyEvent(event, toGroupID: groupID, queueInOutbox: false)
        }

        if let idx = groups.firstIndex(where: { $0.id == groupID }) {
            if hasSnapshot {
                groups[idx].isOutOfSync = false
            }
            groups[idx].lastSyncedAt = .now
            saveGroups()
            return groups[idx]
        }
        return nil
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

    private func applyEvent(
        _ event: GroupPlaylistEventPayload,
        toGroupID groupID: UUID,
        queueInOutbox: Bool
    ) {
        guard let idx = groups.firstIndex(where: { $0.id == groupID }) else { return }
        if groups[idx].appliedEventIDs.contains(event.id) {
            return
        }

        groups[idx].appliedEventIDs.append(event.id)
        if groups[idx].appliedEventIDs.count > 600 {
            groups[idx].appliedEventIDs.removeFirst(groups[idx].appliedEventIDs.count - 600)
        }

        let cleanMember = event.senderName.trimmingCharacters(in: .whitespacesAndNewlines)
        if !event.senderID.isEmpty, !cleanMember.isEmpty {
            groups[idx].memberNamesBySenderID[event.senderID] = cleanMember
            rebuildKnownMembers(at: idx, extraNames: [])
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
            guard let track = event.track else { break }
            if let removedAt = groups[idx].removedTrackTimestamps[track.id], removedAt >= track.addedAt {
                break
            }
            if !groups[idx].tracks.contains(where: { $0.id == track.id }) {
                groups[idx].tracks.append(track)
                sortTracks(&groups[idx].tracks)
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
            }

        case .removeTrack:
            if let trackID = event.trackID {
                let trackAddedAt = groups[idx].tracks.first(where: { $0.id == trackID })?.addedAt ?? 0
                let existingRemoved = groups[idx].removedTrackTimestamps[trackID] ?? 0
                groups[idx].removedTrackTimestamps[trackID] = max(existingRemoved, event.timestamp, trackAddedAt + 0.001)
                groups[idx].tracks.removeAll { $0.id == trackID }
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
                    let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
                    if !sid.isEmpty && !trimmed.isEmpty {
                        groups[idx].memberNamesBySenderID[sid] = trimmed
                    }
                }
            }
            if let remoteMembers = event.members {
                rebuildKnownMembers(at: idx, extraNames: remoteMembers)
            } else if event.memberNamesBySenderID != nil {
                rebuildKnownMembers(at: idx, extraNames: [])
            }
            if let remoteRemoved = event.removedTrackTimestamps {
                for (tid, ts) in remoteRemoved {
                    groups[idx].removedTrackTimestamps[tid] = max(groups[idx].removedTrackTimestamps[tid] ?? 0, ts)
                }
            }
            if let remoteTracks = event.tracks {
                for t in remoteTracks {
                    if let removedAt = groups[idx].removedTrackTimestamps[t.id], removedAt >= t.addedAt {
                        continue
                    }
                    if let existingIdx = groups[idx].tracks.firstIndex(where: { $0.id == t.id }) {
                        // Backfill resolved videoID or artwork if we didn't have it locally.
                        if (groups[idx].tracks[existingIdx].youtubeVideoID ?? "").isEmpty,
                           let remoteVID = t.youtubeVideoID, !remoteVID.isEmpty {
                            groups[idx].tracks[existingIdx].youtubeVideoID = remoteVID
                        }
                        if (groups[idx].tracks[existingIdx].artworkURLString ?? "").isEmpty,
                           let remoteArt = t.artworkURLString, !remoteArt.isEmpty {
                            groups[idx].tracks[existingIdx].artworkURLString = remoteArt
                        }
                    } else {
                        groups[idx].tracks.append(t)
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

        if queueInOutbox {
            groups[idx].pendingOutbox.append(event)
            if groups[idx].pendingOutbox.count > 120 {
                groups[idx].pendingOutbox.removeFirst(groups[idx].pendingOutbox.count - 120)
                groups[idx].needsFullSnapshot = true
            }
        }

        groups[idx].lastSyncedAt = .now
        saveGroups()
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
        if !saveOfflineOnly {
            groupPlayGeneration &+= 1
            playGen = groupPlayGeneration
            activeGroupID = groupID
            activeGroupTrackID = track.id

            MediaManager.shared.externalQueueNextHandler = { [weak self] in
                guard let self else { return false }
                return self.stepGroupPlayback(offset: 1, downloader: downloader, isManualSkip: false)
            }
            MediaManager.shared.externalQueuePreviousHandler = { [weak self] in
                guard let self else { return false }
                return self.stepGroupPlayback(offset: -1, downloader: downloader, isManualSkip: true)
            }
        }

        if let localMatch = matchingLocalItem(for: track) {
            if saveOfflineOnly { return true }
            if isAutoAdvance && MediaManager.shared.isUserPaused { return false }
            return MediaManager.shared.play(localMatch, inPlaylist: nil, keepExternalQueue: true)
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
            if !saveOfflineOnly && (groupPlayGeneration != playGen || Task.isCancelled) { return false }
            if let videoID,
               let idx = groups.firstIndex(where: { $0.id == groupID }),
               let tIdx = groups[idx].tracks.firstIndex(where: { $0.id == track.id }) {
                groups[idx].tracks[tIdx].youtubeVideoID = videoID
                saveGroups()
            }
        }

        if !saveOfflineOnly && (groupPlayGeneration != playGen || Task.isCancelled) { return false }
        if let vid = videoID, !vid.isEmpty,
           let localByVID = MediaManager.shared.existingMediaItem(forVideoID: vid) {
            if saveOfflineOnly { return true }
            if isAutoAdvance && MediaManager.shared.isUserPaused { return false }
            return MediaManager.shared.play(localByVID, inPlaylist: nil, keepExternalQueue: true)
        }
        guard let vid = videoID,
              let watchURL = URL(string: "https://www.youtube.com/watch?v=\(vid)"),
              let resolved = await YouTubeStreamResolver.resolveStreamsWithUnrestrictedFallback(
                  for: watchURL,
                  videoID: vid,
                  titleHint: track.title,
                  authorHint: track.artist,
                  durationHint: safeExpectedDur
              ),
              !resolved.streams.isEmpty else {
            MediaManager.shared.errorMessage = "Could not load stream for \"\(track.title)\"."
            return false
        }

        if !saveOfflineOnly {
            guard groupPlayGeneration == playGen, !Task.isCancelled else { return false }
            if isAutoAdvance && MediaManager.shared.isUserPaused { return false }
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
            if !saveOfflineOnly, let savedItem = localOrSaved {
                guard groupPlayGeneration == playGen, !Task.isCancelled else { return false }
                if isAutoAdvance && MediaManager.shared.isUserPaused { return false }
                return MediaManager.shared.play(savedItem, inPlaylist: nil, keepExternalQueue: true)
            }
            if saveOfflineOnly {
                return localOrSaved != nil
            }
        }

        let primaryRemote = orderedRemote.first ?? taggedPrimary
        let remoteFallbacks = orderedRemote.dropFirst().map {
            RemoteStreamCandidate(
                url: $0.url,
                headers: $0.customHeaders,
                isVideo: DiscoverQueueService.candidateIsVideo($0, preferVideo: false)
            )
        }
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
                      self.activeGroupID == groupID,
                      let group = self.groups.first(where: { $0.id == groupID }),
                      group.tracks.count > 1 else {
                    return false
                }
                return self.stepGroupPlayback(offset: 1, downloader: downloader, isManualSkip: false)
            }
        )
        return true
    }

    private func stepGroupPlayback(offset: Int, downloader: WebMediaDownloader, isManualSkip: Bool) -> Bool {
        guard let gid = activeGroupID,
              let group = groups.first(where: { $0.id == gid }),
              !group.tracks.isEmpty else {
            return false
        }

        let currentIdx = activeGroupTrackID.flatMap { tid in group.tracks.firstIndex(where: { $0.id == tid }) } ?? 0
        let count = group.tracks.count
        let media = MediaManager.shared
        let nextIdx: Int
        if media.isShuffleEnabled && count > 1 {
            let candidates = group.tracks.indices.filter { $0 != currentIdx }
            nextIdx = candidates.randomElement() ?? ((currentIdx + offset) % count + count) % count
        } else if !isManualSkip && offset > 0 && currentIdx + offset >= count && media.repeatMode == .off {
            media.pause()
            return true
        } else {
            nextIdx = ((currentIdx + offset) % count + count) % count
        }
        let nextTrack = group.tracks[nextIdx]

        Task { @MainActor [weak self] in
            guard let self else { return }
            let ok = await self.playTrack(
                nextTrack,
                in: gid,
                downloader: downloader,
                saveOfflineOnly: false,
                isAutoAdvance: !isManualSkip && !media.isUserPaused
            )
            if !ok && !MediaManager.shared.isUserPaused {
                MediaManager.shared.pause()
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
        case .none, .lost, .unavailable:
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
        for backedUp in backup {
            if let existingIdx = groups.firstIndex(where: {
                $0.id == backedUp.id || Self.normalizeCode($0.code) == Self.normalizeCode(backedUp.code)
            }) {
                // Merge tracks, messages, and tombstones instead of discarding updates from the backup.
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
                for msg in backedUp.messages where msg.hasContent {
                    if !groups[existingIdx].messages.contains(where: { $0.id == msg.id }) {
                        groups[existingIdx].messages.append(msg)
                        changed = true
                    }
                }
                sortTracks(&groups[existingIdx].tracks)
                sortMessages(&groups[existingIdx].messages)
            } else {
                groups.append(backedUp)
                changed = true
            }
        }
        if changed {
            saveGroups()
        }
    }
}
