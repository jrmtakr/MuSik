import Foundation
import Network
import Observation
import UIKit

struct PartyQueueEntry: Identifiable, Hashable, Codable {
    let id: UUID
    var title: String
    var artist: String
    var youtubeVideoID: String?
    var durationSeconds: Double?
    var artworkURLString: String? = nil
    var queuedBy: String
    var queuedBySenderID: String
    var localQueuedAt: TimeInterval
    var serverQueuedAt: TimeInterval?

    var effectiveOrderTime: TimeInterval {
        serverQueuedAt ?? localQueuedAt
    }

    var formattedDuration: String? {
        guard let durationSeconds, durationSeconds.isFinite, durationSeconds > 0 else { return nil }
        return MediaTimeFormatter.format(durationSeconds)
    }
}

struct JamParticipant: Identifiable, Hashable, Codable, Sendable {
    let id: String // senderID
    var name: String
    var isHost: Bool
    var lastSeenAt: TimeInterval
}

struct JamPlaybackState: Hashable, Codable, Sendable {
    var entryID: UUID?
    var title: String
    var artist: String
    var youtubeVideoID: String?
    var durationSeconds: Double?
    var isPlaying: Bool
    var positionSeconds: Double
    var playbackRate: Float
    var updatedAt: TimeInterval
    var updatedBy: String

    func estimatedPosition(at now: Date = .now) -> Double {
        guard isPlaying else { return max(0, positionSeconds) }
        let elapsed = max(0, now.timeIntervalSince1970 - updatedAt)
        let raw = positionSeconds + elapsed * Double(max(0.5, playbackRate))
        if let durationSeconds, durationSeconds > 0 {
            return min(durationSeconds, max(0, raw))
        }
        return max(0, raw)
    }
}

struct NearbyJamSession: Identifiable, Hashable, Sendable {
    let id: String
    let code: String
    let name: String
    let hostName: String
    /// Leads to the host's phone. Nil when the host runs an older version of the app.
    var link: String? = nil

    var formattedCode: String {
        let clean = GroupPlaylistService.normalizeCode(code)
        if clean.count == 8 {
            return "\(clean.prefix(4))-\(clean.suffix(4))"
        }
        return clean
    }
}

struct PartyQueueSession: Identifiable, Hashable, Codable {
    let id: UUID
    let code: String
    var name: String
    var upNext: [PartyQueueEntry] = []
    var nowPlayingEntry: PartyQueueEntry?
    var playedHistory: [PartyQueueEntry] = []
    var removedTimestamps: [UUID: TimeInterval] = [:]
    var consumedEntryIDs: [UUID: TimeInterval] = [:]
    var appliedEventIDs: [UUID] = []
    var knownMembers: [String] = []
    var createdAt: Date = .now
    var lastSyncedAt: Date?

    // 1-to-1 Spotify Jam fields (all optional so older saved sessions still decode cleanly)
    var hostSenderID: String?
    var hostName: String?
    var guestsCanControlPlayback: Bool?
    var participants: [JamParticipant]?
    var kickedSenderIDs: [String]?
    var livePlayback: JamPlaybackState?
    var isEnded: Bool?
    /// Locks everything the phones in this Jam send each other. Travels only inside invite links.
    var linkKey: Data?

    var allowsGuestControls: Bool {
        guestsCanControlPlayback ?? true
    }

    var activeParticipantsList: [JamParticipant] {
        let now = Date().timeIntervalSince1970
        let list = (participants ?? []).filter { p in
            !(kickedSenderIDs ?? []).contains(p.id) && (now - p.lastSeenAt < 180 || p.isHost)
        }
        return list.sorted { lhs, rhs in
            if lhs.isHost != rhs.isHost { return lhs.isHost }
            return lhs.lastSeenAt > rhs.lastSeenAt
        }
    }

    var formattedCode: String {
        let clean = GroupPlaylistService.normalizeCode(code)
        if clean.count == 8 {
            return "\(clean.prefix(4))-\(clean.suffix(4))"
        }
        return clean
    }
}

private enum PartyQueueEventKind: String, Codable {
    case createParty
    case joinPresence
    case heartbeat
    case leaveParty
    case renameParty
    case enqueueTrack
    case updateEntryVideoID
    case removeEntry
    case startPlaybackEntry
    case clearPlayedHistory
    case reorderBlendEntries
    case playbackSync
    case remoteCommand
    case setGuestControl
    case kickMember
    case endJam
    case snapshot
}

private enum JamRemoteAction: String, Codable {
    case play
    case pause
    case next
    case seek
}

private struct PartyQueueEventPayload: Codable {
    let id: UUID
    let senderID: String
    let senderName: String
    let timestamp: TimeInterval
    let kind: PartyQueueEventKind
    var partyName: String?
    var entry: PartyQueueEntry?
    var entryID: UUID?
    var youtubeVideoID: String?
    var needsSnapshot: Bool?
    var orderedEntryIDs: [UUID]?
    var upNext: [PartyQueueEntry]?
    var nowPlayingEntry: PartyQueueEntry?
    var playedHistory: [PartyQueueEntry]?
    var removedTimestamps: [UUID: TimeInterval]?
    var consumedEntryIDs: [UUID: TimeInterval]?
    var members: [String]?
    var hostSenderID: String?
    var hostName: String?
    var guestsCanControlPlayback: Bool?
    var playbackState: JamPlaybackState?
    var remoteAction: JamRemoteAction?
    var seekPosition: Double?
    var targetSenderID: String?
}

@MainActor
@Observable
final class PartyQueueService {
    static let shared = PartyQueueService()

    var parties: [PartyQueueSession] = []
    var pendingOpenPartyID: UUID?
    var liveConnectedPartyID: UUID?
    var resolvingEntryID: UUID?
    var activePartyID: UUID?
    var lastSyncError: String?
    /// Jams around this phone, over Bluetooth or on the same Wi-Fi.
    var nearbyJams: [NearbyJamSession] {
        bluetoothJams + wifiJams.filter { jam in !bluetoothJams.contains { $0.code == jam.code } }
    }
    private var wifiJams: [NearbyJamSession] = []
    private var bluetoothJams: [NearbyJamSession] = []

    var autoSavePartyTracks: Bool {
        didSet {
            UserDefaults.standard.set(autoSavePartyTracks, forKey: Self.autoSaveDefaultsKey)
        }
    }

    /// True = Spotify "Listen together" on your own phone/earbuds; false = "Control host's speaker only".
    var listenOnThisDevice: Bool {
        didSet {
            UserDefaults.standard.set(listenOnThisDevice, forKey: Self.listenTogetherDefaultsKey)
            if !listenOnThisDevice, let activePartyID, !isHost(of: activePartyID) {
                if MediaManager.shared.isPlaying {
                    MediaManager.shared.pause()
                }
            } else if listenOnThisDevice, let activePartyID,
                      let party = parties.first(where: { $0.id == activePartyID }),
                      let state = party.livePlayback {
                Task { await applyRemotePlaybackToGuestDevice(state, in: party) }
            }
        }
    }

    var localSenderID: String { deviceSenderID }

    @ObservationIgnored private let deviceSenderID: String
    @ObservationIgnored private var link: (partyID: UUID, driver: JamLinkDriver)?
    @ObservationIgnored private var linkNetwork = JamLinkDriver.Network()
    @ObservationIgnored private var mobileInterface: String?
    @ObservationIgnored private var linkMonitors: [NWPathMonitor] = []
    /// Everyone on the link and how this phone reaches them.
    private(set) var linkPeers: [JamLinkedPeer] = []
    @ObservationIgnored private var hostSyncLoopTask: Task<Void, Never>?
    @ObservationIgnored private var participantHeartbeatTask: Task<Void, Never>?
    @ObservationIgnored private var guestSyncTask: Task<Void, Never>?
    @ObservationIgnored private var partyPlayGeneration: UInt64 = 0
    @ObservationIgnored private var lastSnapshotBroadcastByParty: [UUID: Date] = [:]
    @ObservationIgnored private var lastGuestSyncedSignature: String?
    @ObservationIgnored private var lastGuestSyncedTrackID: UUID?
    @ObservationIgnored private var lastGuestHostWasPlaying: Bool?
    @ObservationIgnored private var bonjourListener: NWListener?
    @ObservationIgnored private var bonjourBrowser: NWBrowser?
    @ObservationIgnored private var bluetoothHost: JamBluetoothHost?
    @ObservationIgnored private var bluetoothGuest: JamBluetoothGuest?

    // Staying in step while the phone is locked
    @ObservationIgnored private var wakefulnessTask: Task<Void, Never>?
    @ObservationIgnored private var stayAwakeID = UIBackgroundTaskIdentifier.invalid
    @ObservationIgnored private var quietSince: Date?
    @ObservationIgnored private var isResting = false
    @ObservationIgnored private var waitingForSongSince: Date?
    /// The Jam is playing, and this phone is about to join in as soon as its song has loaded.
    @ObservationIgnored private(set) var isWaitingForSong = false

    private static let senderIDDefaultsKey = "musicplayer.party.senderID"
    private static let autoSaveDefaultsKey = "musicplayer.party.autoSave"
    private static let listenTogetherDefaultsKey = "musicplayer.party.listenTogether"

    private init() {
        let d = UserDefaults.standard
        if let saved = d.string(forKey: Self.senderIDDefaultsKey), !saved.isEmpty {
            self.deviceSenderID = saved
        } else {
            let fresh = UUID().uuidString
            d.set(fresh, forKey: Self.senderIDDefaultsKey)
            self.deviceSenderID = fresh
        }
        self.autoSavePartyTracks = d.bool(forKey: Self.autoSaveDefaultsKey)
        if d.object(forKey: Self.listenTogetherDefaultsKey) == nil {
            d.set(true, forKey: Self.listenTogetherDefaultsKey)
        }
        self.listenOnThisDevice = d.bool(forKey: Self.listenTogetherDefaultsKey)
        loadParties()
    }

    func isHost(of partyID: UUID) -> Bool {
        guard let party = parties.first(where: { $0.id == partyID }) else { return false }
        if let hostID = party.hostSenderID, !hostID.isEmpty {
            return hostID == deviceSenderID
        }
        // Only treat legacy nil hostSenderID as host if this device is explicitly marked as host in participants.
        return party.participants?.first(where: { $0.id == deviceSenderID })?.isHost == true
    }

    nonisolated static func isStaleTransientEvent(eventTimestamp: TimeInterval, serverTime: TimeInterval?, now: TimeInterval = Date().timeIntervalSince1970) -> Bool {
        let refTime = serverTime ?? eventTimestamp
        return (now - refTime) > 15.0
    }

    func canControlPlayback(in partyID: UUID) -> Bool {
        guard let party = parties.first(where: { $0.id == partyID }) else { return false }
        return isHost(of: partyID) || party.allowsGuestControls
    }

    func currentJamTitle(for partyID: UUID) -> String {
        parties.first(where: { $0.id == partyID })?.name ?? "Jam"
    }

    var activeJamSession: PartyQueueSession? {
        guard let activePartyID else { return nil }
        return parties.first(where: { $0.id == activePartyID && $0.isEnded != true })
    }

    // MARK: - Create / Join / Leave

    @discardableResult
    func createParty(name: String, guestsCanControl: Bool = true) async -> PartyQueueSession {
        let cleanName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let finalName = cleanName.isEmpty ? "\(currentMemberName)'s Jam" : cleanName
        let code = GroupPlaylistService.normalizeCode(GroupPlaylistService.generateRoomCode())
        let member = currentMemberName
        let now = Date().timeIntervalSince1970

        var seededUpNext: [PartyQueueEntry] = []
        var initialPlayback: JamPlaybackState?
        var seededNowPlaying: PartyQueueEntry?

        // Seed currently playing song into the Jam automatically, just like Spotify Jam!
        if let current = MediaManager.shared.currentItem {
            let currentEntry = PartyQueueEntry(
                id: UUID(),
                title: current.displayTitle,
                artist: (current.artist ?? "").trimmingCharacters(in: .whitespacesAndNewlines),
                youtubeVideoID: MediaManager.shared.sourceVideoID(for: current),
                durationSeconds: MediaManager.shared.duration > 0 ? MediaManager.shared.duration : current.durationSeconds,
                queuedBy: member,
                queuedBySenderID: deviceSenderID,
                localQueuedAt: now,
                serverQueuedAt: nil
            )
            seededNowPlaying = currentEntry
            initialPlayback = JamPlaybackState(
                entryID: currentEntry.id,
                title: currentEntry.title,
                artist: currentEntry.artist,
                youtubeVideoID: currentEntry.youtubeVideoID,
                durationSeconds: currentEntry.durationSeconds,
                isPlaying: MediaManager.shared.isPlaying,
                positionSeconds: MediaManager.shared.currentTime,
                playbackRate: MediaManager.shared.playbackRate,
                updatedAt: now,
                updatedBy: member
            )
        } else {
            seededUpNext = []
        }

        let party = PartyQueueSession(
            id: UUID(),
            code: code,
            name: finalName,
            upNext: seededUpNext,
            nowPlayingEntry: seededNowPlaying,
            playedHistory: [],
            removedTimestamps: [:],
            consumedEntryIDs: [:],
            appliedEventIDs: [],
            knownMembers: [member],
            createdAt: .now,
            lastSyncedAt: .now,
            hostSenderID: deviceSenderID,
            hostName: member,
            guestsCanControlPlayback: guestsCanControl,
            participants: [JamParticipant(id: deviceSenderID, name: member, isHost: true, lastSeenAt: now)],
            kickedSenderIDs: [],
            livePlayback: initialPlayback,
            isEnded: false,
            linkKey: JamSealer.newKey()
        )
        parties.insert(party, at: 0)
        activePartyID = party.id
        installJamExternalQueueHandlers(for: party.id)
        saveParties()

        let evt = PartyQueueEventPayload(
            id: UUID(),
            senderID: deviceSenderID,
            senderName: member,
            timestamp: now,
            kind: .createParty,
            partyName: finalName,
            nowPlayingEntry: seededNowPlaying,
            members: [member],
            hostSenderID: deviceSenderID,
            hostName: member,
            guestsCanControlPlayback: guestsCanControl,
            playbackState: initialPlayback
        )
        applyEvent(evt, serverTime: nil, toPartyID: party.id)
        startObservingParty(id: party.id)
        publishEvent(evt, in: party.id)
        return parties.first(where: { $0.id == party.id }) ?? party
    }

    /// Takes an invite link, the reply a friend sent back, or the code of a Jam on the same Wi-Fi.
    @discardableResult
    func joinParty(input: String, opensScreen: Bool = true) async -> PartyQueueSession? {
        lastSyncError = nil
        guard let parsed = GroupPlaylistService.parseInviteInput(input) else {
            lastSyncError = "That isn't a Jam link. Ask your friend to send a new one."
            return nil
        }
        let nearby = nearbyJams.first { GroupPlaylistService.normalizeCode($0.code) == parsed.code }
        let invite = Self.jamInvite(in: input) ?? nearby?.link.flatMap(JamInvite.init(encoded:))
        let existing = parties.first { GroupPlaylistService.normalizeCode($0.code) == parsed.code && $0.isEnded != true }

        if let existing {
            if let invite {
                guard isHost(of: existing.id) == false || existing.linkKey == nil || existing.linkKey == invite.key else {
                    lastSyncError = "That link is from an older Jam. Send your friend a new invite."
                    return nil
                }
                setLinkKey(invite.key, partyID: existing.id)
            }
            if opensScreen { pendingOpenPartyID = existing.id }
            activePartyID = existing.id
            startObservingParty(id: existing.id)
            if let invite, link?.partyID == existing.id { link?.driver.add(invite) }
            return parties.first(where: { $0.id == existing.id }) ?? existing
        }

        guard let invite else {
            lastSyncError = "A code only works when you're on the same Wi-Fi. Ask your friend to send you a link."
            return nil
        }
        guard !invite.isReply else {
            lastSyncError = "That Jam has ended. Start a new one and invite your friend again."
            return nil
        }

        let name = parsed.name ?? nearby?.name ?? ""
        let member = currentMemberName
        let now = Date().timeIntervalSince1970
        let party = PartyQueueSession(
            id: UUID(),
            code: parsed.code,
            name: name.isEmpty ? "Jam \(parsed.code.prefix(4))" : name,
            knownMembers: [member],
            hostName: Self.inviteSender(in: input) ?? nearby?.hostName,
            guestsCanControlPlayback: true,
            participants: [JamParticipant(id: deviceSenderID, name: member, isHost: false, lastSeenAt: now)],
            kickedSenderIDs: [],
            isEnded: false,
            linkKey: invite.key
        )
        parties.insert(party, at: 0)
        saveParties()
        if opensScreen { pendingOpenPartyID = party.id }
        activePartyID = party.id
        startObservingParty(id: party.id)
        link?.driver.add(invite)
        return parties.first(where: { $0.id == party.id }) ?? party
    }

    private func setLinkKey(_ key: Data, partyID: UUID) {
        guard let idx = parties.firstIndex(where: { $0.id == partyID }), parties[idx].linkKey != key else { return }
        parties[idx].linkKey = key
        if link?.partyID == partyID { stopObservingParty() }
        saveParties()
    }

    func leaveParty(id: UUID) {
        if let party = parties.first(where: { $0.id == id }) {
            let evt = PartyQueueEventPayload(
                id: UUID(),
                senderID: deviceSenderID,
                senderName: currentMemberName,
                timestamp: Date().timeIntervalSince1970,
                kind: .leaveParty,
                targetSenderID: deviceSenderID
            )
            publishEvent(evt, in: id)
        }
        if link?.partyID == id {
            stopObservingParty()
        }
        if isHost(of: id) {
            stopBonjourAdvertising()
        }
        parties.removeAll { $0.id == id }
        saveParties()
        if activePartyID == id {
            activePartyID = nil
            hostSyncLoopTask?.cancel()
            hostSyncLoopTask = nil
            MediaManager.shared.externalQueueNextHandler = nil
            MediaManager.shared.externalQueuePreviousHandler = nil
        }
    }

    func endJamForEveryone(id: UUID) {
        guard isHost(of: id), let party = parties.first(where: { $0.id == id }) else {
            leaveParty(id: id)
            return
        }
        let evt = PartyQueueEventPayload(
            id: UUID(),
            senderID: deviceSenderID,
            senderName: currentMemberName,
            timestamp: Date().timeIntervalSince1970,
            kind: .endJam
        )
        publishEvent(evt, in: id)
        leaveParty(id: id)
    }

    func kickParticipant(_ participantID: String, from partyID: UUID) {
        guard isHost(of: partyID), participantID != deviceSenderID,
              let party = parties.first(where: { $0.id == partyID }) else { return }
        let evt = PartyQueueEventPayload(
            id: UUID(),
            senderID: deviceSenderID,
            senderName: currentMemberName,
            timestamp: Date().timeIntervalSince1970,
            kind: .kickMember,
            targetSenderID: participantID
        )
        applyEvent(evt, serverTime: nil, toPartyID: partyID)
        publishEvent(evt, in: partyID)
        if link?.partyID == partyID, let id = JamLinkID.make(from: participantID) {
            link?.driver.remove(id)
        }
    }

    func setGuestsCanControl(_ enabled: Bool, in partyID: UUID) {
        guard isHost(of: partyID), let party = parties.first(where: { $0.id == partyID }) else { return }
        let evt = PartyQueueEventPayload(
            id: UUID(),
            senderID: deviceSenderID,
            senderName: currentMemberName,
            timestamp: Date().timeIntervalSince1970,
            kind: .setGuestControl,
            guestsCanControlPlayback: enabled
        )
        applyEvent(evt, serverTime: nil, toPartyID: partyID)
        publishEvent(evt, in: partyID)
    }

    func renameParty(id: UUID, to newName: String) {
        let trimmed = newName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              let party = parties.first(where: { $0.id == id }) else { return }

        let evt = PartyQueueEventPayload(
            id: UUID(),
            senderID: deviceSenderID,
            senderName: currentMemberName,
            timestamp: Date().timeIntervalSince1970,
            kind: .renameParty,
            partyName: trimmed
        )
        applyEvent(evt, serverTime: nil, toPartyID: id)
        if isHost(of: id), let updated = parties.first(where: { $0.id == id }) {
            startBonjourAdvertising(for: updated)
            showToPhonesNearby(updated)
        }
        publishEvent(evt, in: id)
    }

    // MARK: - Queueing, Reordering & Blend Actions

    func queueLocalItem(_ item: MediaItem, to partyID: UUID, silent: Bool = false) {
        guard let party = parties.first(where: { $0.id == partyID }) else { return }
        let existingVID = MediaManager.shared.sourceVideoID(for: item)
        let cleanArtist = (item.artist ?? "").trimmingCharacters(in: .whitespacesAndNewlines)

        let entry = PartyQueueEntry(
            id: UUID(),
            title: item.displayTitle,
            artist: cleanArtist,
            youtubeVideoID: existingVID,
            durationSeconds: item.durationSeconds,
            queuedBy: currentMemberName,
            queuedBySenderID: deviceSenderID,
            localQueuedAt: Date().timeIntervalSince1970,
            serverQueuedAt: nil
        )

        let evt = PartyQueueEventPayload(
            id: UUID(),
            senderID: deviceSenderID,
            senderName: currentMemberName,
            timestamp: entry.localQueuedAt,
            kind: .enqueueTrack,
            entry: entry
        )
        applyEvent(evt, serverTime: nil, toPartyID: partyID)
        if !silent {
            AppHaptics.light()
            MediaManager.shared.statusMessage = "Added \"\(entry.title)\" to \(party.name)"
        }

        Task {
            publishEvent(evt, in: partyID)
            if existingVID == nil,
               let resolvedVID = await PlaylistURLImporter.findBestYouTubeVideoID(
                   title: entry.title,
                   artist: entry.artist,
                   expectedDurationSeconds: TrendingArtistsService.trustworthyExpectedTrackDuration(entry.durationSeconds)
               ) {
                let vidEvt = PartyQueueEventPayload(
                    id: UUID(),
                    senderID: deviceSenderID,
                    senderName: currentMemberName,
                    timestamp: Date().timeIntervalSince1970,
                    kind: .updateEntryVideoID,
                    entryID: entry.id,
                    youtubeVideoID: resolvedVID
                )
                applyEvent(vidEvt, serverTime: nil, toPartyID: partyID)
                publishEvent(vidEvt, in: partyID)
            }
        }
    }

    func queueSearchedSong(
        title: String,
        artist: String,
        youtubeVideoID: String?,
        durationSeconds: Double?,
        artworkURLString: String? = nil,
        to partyID: UUID
    ) {
        guard let party = parties.first(where: { $0.id == partyID }) else { return }
        let cleanTitle = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanTitle.isEmpty else { return }
        let cleanArtist = artist.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanVID = youtubeVideoID?.trimmingCharacters(in: .whitespacesAndNewlines)
        let effectiveVID = (cleanVID?.isEmpty == false) ? cleanVID : nil
        let cleanArt = artworkURLString?.trimmingCharacters(in: .whitespacesAndNewlines)
        let effectiveArt = (cleanArt?.isEmpty == false) ? cleanArt : nil

        let now = Date().timeIntervalSince1970
        let entry = PartyQueueEntry(
            id: UUID(),
            title: cleanTitle,
            artist: cleanArtist,
            youtubeVideoID: effectiveVID,
            durationSeconds: durationSeconds,
            artworkURLString: effectiveArt,
            queuedBy: currentMemberName,
            queuedBySenderID: deviceSenderID,
            localQueuedAt: now,
            serverQueuedAt: nil
        )

        let evt = PartyQueueEventPayload(
            id: UUID(),
            senderID: deviceSenderID,
            senderName: currentMemberName,
            timestamp: now,
            kind: .enqueueTrack,
            entry: entry
        )
        applyEvent(evt, serverTime: nil, toPartyID: partyID)
        AppHaptics.light()
        MediaManager.shared.statusMessage = "Added \"\(cleanTitle)\" to \(party.name)"

        Task {
            publishEvent(evt, in: partyID)
            if effectiveVID == nil,
               let resolvedVID = await PlaylistURLImporter.findBestYouTubeVideoID(
                   title: cleanTitle,
                   artist: cleanArtist,
                   expectedDurationSeconds: TrendingArtistsService.trustworthyExpectedTrackDuration(durationSeconds)
               ) {
                let vidEvt = PartyQueueEventPayload(
                    id: UUID(),
                    senderID: deviceSenderID,
                    senderName: currentMemberName,
                    timestamp: Date().timeIntervalSince1970,
                    kind: .updateEntryVideoID,
                    entryID: entry.id,
                    youtubeVideoID: resolvedVID
                )
                applyEvent(vidEvt, serverTime: nil, toPartyID: partyID)
                publishEvent(vidEvt, in: partyID)
            }
        }
    }

    func requeueHistoryEntry(_ oldEntry: PartyQueueEntry, in partyID: UUID) {
        queueSearchedSong(
            title: oldEntry.title,
            artist: oldEntry.artist,
            youtubeVideoID: oldEntry.youtubeVideoID,
            durationSeconds: oldEntry.durationSeconds,
            artworkURLString: oldEntry.artworkURLString,
            to: partyID
        )
    }

    func moveUpNext(from source: IndexSet, to destination: Int, in partyID: UUID) {
        guard canControlPlayback(in: partyID),
              let idx = parties.firstIndex(where: { $0.id == partyID }) else { return }
        var reordered = parties[idx].upNext
        reordered.move(fromOffsets: source, toOffset: destination)
        let orderedIDs = reordered.map(\.id)
        let evt = PartyQueueEventPayload(
            id: UUID(),
            senderID: deviceSenderID,
            senderName: currentMemberName,
            timestamp: Date().timeIntervalSince1970,
            kind: .reorderBlendEntries,
            orderedEntryIDs: orderedIDs
        )
        applyEvent(evt, serverTime: nil, toPartyID: partyID)
        publishEvent(evt, in: partyID)
    }

    func blendMyFavorites(into partyID: UUID, maxCount: Int = 5) {
        let favs = MediaManager.shared.favoriteItems
        let pool = favs.isEmpty ? Array(MediaManager.shared.audioItems.shuffled().prefix(maxCount)) : Array(favs.shuffled().prefix(maxCount))
        guard !pool.isEmpty else {
            MediaManager.shared.errorMessage = "No songs in your Favorites or Library to blend yet."
            return
        }
        for item in pool {
            queueLocalItem(item, to: partyID, silent: true)
        }
        AppHaptics.success()
        MediaManager.shared.statusMessage = "Added \(pool.count) songs to Jam Blend"
    }

    func interleaveBlendOrder(in partyID: UUID) {
        guard canControlPlayback(in: partyID),
              let party = parties.first(where: { $0.id == partyID }), party.upNext.count > 1 else { return }

        var buckets: [String: [PartyQueueEntry]] = [:]
        var senderOrder: [String] = []
        for entry in party.upNext {
            let key = entry.queuedBySenderID
            if buckets[key] == nil {
                senderOrder.append(key)
            }
            buckets[key, default: []].append(entry)
        }

        var blended: [PartyQueueEntry] = []
        var progressed = true
        while progressed {
            progressed = false
            for key in senderOrder {
                if var list = buckets[key], !list.isEmpty {
                    blended.append(list.removeFirst())
                    buckets[key] = list
                    progressed = true
                }
            }
        }

        let orderedIDs = blended.map(\.id)
        let evt = PartyQueueEventPayload(
            id: UUID(),
            senderID: deviceSenderID,
            senderName: currentMemberName,
            timestamp: Date().timeIntervalSince1970,
            kind: .reorderBlendEntries,
            orderedEntryIDs: orderedIDs
        )
        applyEvent(evt, serverTime: nil, toPartyID: partyID)
        publishEvent(evt, in: partyID)
    }

    func removeEntry(_ entryID: UUID, from partyID: UUID) {
        guard let party = parties.first(where: { $0.id == partyID }) else { return }
        // Guests can always remove tracks they queued themselves, or any track if guest control is enabled.
        let isOwn = party.upNext.first(where: { $0.id == entryID })?.queuedBySenderID == deviceSenderID
        guard isOwn || canControlPlayback(in: partyID) else { return }

        let evt = PartyQueueEventPayload(
            id: UUID(),
            senderID: deviceSenderID,
            senderName: currentMemberName,
            timestamp: Date().timeIntervalSince1970,
            kind: .removeEntry,
            entryID: entryID
        )
        applyEvent(evt, serverTime: nil, toPartyID: partyID)
        publishEvent(evt, in: partyID)
    }

    // MARK: - 1-to-1 Spotify Jam Playback & Live Sync

    func toggleJamPlayPause(in partyID: UUID, downloader: WebMediaDownloader) async {
        guard canControlPlayback(in: partyID),
              let party = parties.first(where: { $0.id == partyID }) else { return }

        if isHost(of: partyID) {
            if MediaManager.shared.currentItem != nil {
                MediaManager.shared.togglePlayPause()
                await broadcastHostPlaybackState(for: partyID)
            } else {
                _ = await startOrAdvanceFIFOPlayback(in: partyID, downloader: downloader)
            }
            return
        }

        let currentlyPlaying = party.livePlayback?.isPlaying ?? false
        let action: JamRemoteAction = currentlyPlaying ? .pause : .play
        let evt = PartyQueueEventPayload(
            id: UUID(),
            senderID: deviceSenderID,
            senderName: currentMemberName,
            timestamp: Date().timeIntervalSince1970,
            kind: .remoteCommand,
            remoteAction: action
        )
        publishEvent(evt, in: partyID)
    }

    func seekJam(to position: Double, in partyID: UUID) async {
        guard canControlPlayback(in: partyID),
              let party = parties.first(where: { $0.id == partyID }) else { return }
        let clamped = max(0, position)
        if isHost(of: partyID) {
            MediaManager.shared.seek(to: clamped)
            await broadcastHostPlaybackState(for: partyID)
            return
        }
        let evt = PartyQueueEventPayload(
            id: UUID(),
            senderID: deviceSenderID,
            senderName: currentMemberName,
            timestamp: Date().timeIntervalSince1970,
            kind: .remoteCommand,
            remoteAction: .seek,
            seekPosition: clamped
        )
        publishEvent(evt, in: partyID)
    }

    func startOrAdvanceFIFOPlayback(
        in partyID: UUID,
        downloader: WebMediaDownloader,
        specificEntry: PartyQueueEntry? = nil
    ) async -> Bool {
        guard let party = parties.first(where: { $0.id == partyID }) else { return false }

        // If a guest with permission taps a specific song or Next while controlling the Jam:
        // update & broadcast so the Host jumps to it too!
        guard let targetEntry = specificEntry ?? party.upNext.first ?? party.nowPlayingEntry else {
            MediaManager.shared.errorMessage = "Jam queue is empty. Add a song first!"
            return false
        }

        activePartyID = partyID
        installJamExternalQueueHandlers(for: partyID)

        startObservingParty(id: partyID)

        let now = Date().timeIntervalSince1970
        let newState = JamPlaybackState(
            entryID: targetEntry.id,
            title: targetEntry.title,
            artist: targetEntry.artist,
            youtubeVideoID: targetEntry.youtubeVideoID,
            durationSeconds: targetEntry.durationSeconds,
            isPlaying: true,
            positionSeconds: 0,
            playbackRate: MediaManager.shared.playbackRate,
            updatedAt: now,
            updatedBy: currentMemberName
        )

        if party.upNext.contains(where: { $0.id == targetEntry.id }) || isHost(of: partyID) {
            let startEvt = PartyQueueEventPayload(
                id: UUID(),
                senderID: deviceSenderID,
                senderName: currentMemberName,
                timestamp: now,
                kind: .startPlaybackEntry,
                entryID: targetEntry.id,
                playbackState: newState
            )
            applyEvent(startEvt, serverTime: nil, toPartyID: partyID)
            publishEvent(startEvt, in: partyID)
        } else if canControlPlayback(in: partyID) {
            let startEvt = PartyQueueEventPayload(
                id: UUID(),
                senderID: deviceSenderID,
                senderName: currentMemberName,
                timestamp: now,
                kind: .startPlaybackEntry,
                entryID: targetEntry.id,
                playbackState: newState
            )
            applyEvent(startEvt, serverTime: nil, toPartyID: partyID)
            publishEvent(startEvt, in: partyID)
            if !listenOnThisDevice {
                return true
            }
        }

        if !isHost(of: partyID) && !listenOnThisDevice {
            return true
        }

        let ok = await loadAndPlayEntryLocally(targetEntry, in: partyID, downloader: downloader)
        if ok && isHost(of: partyID) {
            await broadcastHostPlaybackState(for: partyID)
        }
        return ok
    }

    private func installJamExternalQueueHandlers(for partyID: UUID) {
        MediaManager.shared.externalQueueNextHandler = { [weak self] in
            guard let self,
                  self.activePartyID == partyID,
                  let party = self.parties.first(where: { $0.id == partyID }),
                  party.isEnded != true,
                  !party.upNext.isEmpty else {
                return false
            }
            Task { @MainActor [weak self] in
                guard let self else { return }
                let started = await self.startOrAdvanceFIFOPlayback(in: partyID, downloader: WebMediaDownloader.shared)
                if !started && !MediaManager.shared.isUserPaused {
                    MediaManager.shared.pause()
                }
            }
            return true
        }
        MediaManager.shared.externalQueuePreviousHandler = { [weak self] in
            guard let self, self.activePartyID == partyID else { return false }
            MediaManager.shared.seek(to: 0)
            Task { @MainActor in
                await PartyQueueService.shared.broadcastHostPlaybackState(for: partyID)
            }
            return true
        }
    }

    private func loadAndPlayEntryLocally(
        _ targetEntry: PartyQueueEntry,
        in partyID: UUID,
        downloader: WebMediaDownloader,
        initialSeekTime: Double = 0,
        respectUserPause: Bool = false
    ) async -> Bool {
        partyPlayGeneration &+= 1
        let gen = partyPlayGeneration

        if let localMatch = matchingLocalItem(for: targetEntry) {
            if respectUserPause && MediaManager.shared.isUserPaused { return false }
            let started = MediaManager.shared.play(localMatch, inPlaylist: nil, keepExternalQueue: true)
            if started && initialSeekTime > 1.5 {
                MediaManager.shared.seek(to: initialSeekTime, resumeAfterSeek: true)
            }
            lastGuestSyncedTrackID = targetEntry.id
            return started
        }

        resolvingEntryID = targetEntry.id
        defer {
            if resolvingEntryID == targetEntry.id {
                resolvingEntryID = nil
            }
        }

        var videoID = targetEntry.youtubeVideoID
        let safeExpectedDur = TrendingArtistsService.trustworthyExpectedTrackDuration(targetEntry.durationSeconds)
        if videoID == nil {
            videoID = await PlaylistURLImporter.findBestYouTubeVideoID(
                title: targetEntry.title,
                artist: targetEntry.artist,
                expectedDurationSeconds: safeExpectedDur
            )
            guard partyPlayGeneration == gen, !Task.isCancelled else { return false }
            if let videoID {
                let updateEvt = PartyQueueEventPayload(
                    id: UUID(),
                    senderID: deviceSenderID,
                    senderName: currentMemberName,
                    timestamp: Date().timeIntervalSince1970,
                    kind: .updateEntryVideoID,
                    entryID: targetEntry.id,
                    youtubeVideoID: videoID
                )
                applyEvent(updateEvt, serverTime: nil, toPartyID: partyID)
                if let currentParty = parties.first(where: { $0.id == partyID }) {
                    publishEvent(updateEvt, in: partyID)
                }
            }
        }

        guard partyPlayGeneration == gen, !Task.isCancelled else { return false }
        if let vid = videoID, !vid.isEmpty,
           let localByVID = MediaManager.shared.existingMediaItem(forVideoID: vid) {
            if respectUserPause && MediaManager.shared.isUserPaused { return false }
            let started = MediaManager.shared.play(localByVID, inPlaylist: nil, keepExternalQueue: true)
            if started && initialSeekTime > 1.5 {
                MediaManager.shared.seek(to: initialSeekTime, resumeAfterSeek: true)
            }
            lastGuestSyncedTrackID = targetEntry.id
            return started
        }
        guard let vid = videoID,
              let watchURL = URL(string: "https://www.youtube.com/watch?v=\(vid)"),
              let resolved = await YouTubeStreamResolver.resolveStreamsWithUnrestrictedFallback(
                  for: watchURL,
                  videoID: vid,
                  titleHint: targetEntry.title,
                  authorHint: targetEntry.artist,
                  durationHint: safeExpectedDur
              ),
              !resolved.streams.isEmpty else {
            MediaManager.shared.errorMessage = "Could not load \"\(targetEntry.title)\"."
            return false
        }

        guard partyPlayGeneration == gen, !Task.isCancelled else { return false }
        if respectUserPause && MediaManager.shared.isUserPaused { return false }

        // Keep HLS streams as valid fallback (prioritizedPlayableStreams already orders audio -> direct -> HLS).
        let orderedRemote = DiscoverQueueService.prioritizedPlayableStreams(
            from: resolved.streams,
            preferVideo: false
        )
        guard let primary = orderedRemote.first else { return false }

        let verifiedDur = (resolved.durationSeconds ?? 0) > 10 ? resolved.durationSeconds : safeExpectedDur
        let resolvedArtwork = targetEntry.artworkURLString.flatMap(URL.init(string:))
            ?? URL(string: "https://i.ytimg.com/vi/\(vid)/hqdefault.jpg")
        let taggedPrimary = DetectedBrowserMedia(
            url: primary.url,
            pairedAudioURL: primary.pairedAudioURL,
            isHLS: primary.isHLS,
            isAudio: primary.isAudio,
            title: targetEntry.title,
            author: targetEntry.artist.isEmpty ? resolved.author : targetEntry.artist,
            qualityLabel: primary.qualityLabel,
            referer: primary.referer,
            customHeaders: primary.customHeaders,
            durationSeconds: verifiedDur ?? primary.durationSeconds,
            isActivelyPlaying: true
        )

        let audioOnlyPreferred = AppSettings.shouldCacheAudioOnly(isOnCellular: NetworkStatus.shared.isOnCellular)
        if autoSavePartyTracks,
           !downloader.isDownloadAlreadyActive(url: taggedPrimary.url, videoID: vid, title: targetEntry.title),
           let saved = await downloader.downloadGroupTrackOffline(
               taggedPrimary,
               fallbackStreams: Array(orderedRemote.dropFirst()),
               sourceVideoID: vid,
               preferAudioOnly: audioOnlyPreferred,
               isVerifiedCatalogMetadata: !targetEntry.artist.isEmpty
           ) {
            guard partyPlayGeneration == gen, !Task.isCancelled else { return false }
            if respectUserPause && MediaManager.shared.isUserPaused { return false }
            let started = MediaManager.shared.play(saved, inPlaylist: nil, keepExternalQueue: true)
            if started && initialSeekTime > 1.5 {
                MediaManager.shared.seek(to: initialSeekTime, resumeAfterSeek: true)
            }
            lastGuestSyncedTrackID = targetEntry.id
            return started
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
            title: targetEntry.title,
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
                    titleHint: targetEntry.title,
                    authorHint: targetEntry.artist,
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
                      self.activePartyID == partyID,
                      let party = self.parties.first(where: { $0.id == partyID }),
                      party.isEnded != true,
                      !party.upNext.isEmpty else {
                    return false
                }
                Task { @MainActor [weak self] in
                    _ = await self?.startOrAdvanceFIFOPlayback(in: partyID, downloader: WebMediaDownloader.shared)
                }
                return true
            },
            initialSeekTime: initialSeekTime
        )
        lastGuestSyncedTrackID = targetEntry.id
        return true
    }

    func matchingLocalItem(for entry: PartyQueueEntry) -> MediaItem? {
        MediaManager.shared.findVerifiedLocalMatch(
            title: entry.title,
            artist: entry.artist.isEmpty ? nil : entry.artist,
            expectedDuration: TrendingArtistsService.trustworthyExpectedTrackDuration(entry.durationSeconds),
            videoID: entry.youtubeVideoID
        )
    }

    // MARK: - Host Sync Heartbeat & Guest Playback Alignment

    private func startHostSyncLoopIfNeeded(for partyID: UUID) {
        hostSyncLoopTask?.cancel()
        guard isHost(of: partyID) else { return }
        hostSyncLoopTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(2.5))
                guard let self, !Task.isCancelled else { break }
                guard self.activePartyID == partyID, self.isHost(of: partyID) else { break }
                await self.broadcastHostPlaybackState(for: partyID)
            }
        }
    }

    func broadcastHostPlaybackState(for partyID: UUID) async {
        guard isHost(of: partyID), let idx = parties.firstIndex(where: { $0.id == partyID }) else { return }
        guard let item = MediaManager.shared.currentItem else { return }

        let now = Date().timeIntervalSince1970
        let existingEntry = parties[idx].nowPlayingEntry
        let entryID: UUID
        if let existingEntry, normalizedComparable(existingEntry.title) == normalizedComparable(item.displayTitle) {
            entryID = existingEntry.id
        } else {
            let freshEntry = PartyQueueEntry(
                id: UUID(),
                title: item.displayTitle,
                artist: (item.artist ?? "").trimmingCharacters(in: .whitespacesAndNewlines),
                youtubeVideoID: MediaManager.shared.sourceVideoID(for: item),
                durationSeconds: MediaManager.shared.duration > 0 ? MediaManager.shared.duration : item.durationSeconds,
                queuedBy: currentMemberName,
                queuedBySenderID: deviceSenderID,
                localQueuedAt: now,
                serverQueuedAt: nil
            )
            parties[idx].nowPlayingEntry = freshEntry
            entryID = freshEntry.id
        }

        let state = JamPlaybackState(
            entryID: entryID,
            title: item.displayTitle,
            artist: (item.artist ?? "").trimmingCharacters(in: .whitespacesAndNewlines),
            youtubeVideoID: MediaManager.shared.sourceVideoID(for: item),
            durationSeconds: MediaManager.shared.duration > 0 ? MediaManager.shared.duration : item.durationSeconds,
            isPlaying: MediaManager.shared.isPlaying,
            positionSeconds: MediaManager.shared.currentTime,
            playbackRate: MediaManager.shared.playbackRate,
            updatedAt: now,
            updatedBy: currentMemberName
        )

        // Only broadcast when track/playState changes OR >4s since last network push to keep bandwidth light.
        let prev = parties[idx].livePlayback
        let trackChanged = prev?.title != state.title || prev?.isPlaying != state.isPlaying
        let driftFromExpected = prev.map { abs($0.estimatedPosition() - state.positionSeconds) > 2.2 } ?? true
        let age = now - (prev?.updatedAt ?? 0)
        guard trackChanged || driftFromExpected || age >= 4.0 else { return }

        parties[idx].livePlayback = state
        saveParties()

        let evt = PartyQueueEventPayload(
            id: UUID(),
            senderID: deviceSenderID,
            senderName: currentMemberName,
            timestamp: now,
            kind: .playbackSync,
            nowPlayingEntry: parties[idx].nowPlayingEntry,
            playbackState: state
        )
        publishEvent(evt, in: partyID)
    }

    private func scheduleGuestSync(_ state: JamPlaybackState, in party: PartyQueueSession, serverTime: TimeInterval? = nil) {
        // Avoid cancelling/double-loading a track that is already resolving for the exact same entryID.
        if let resolvingID = resolvingEntryID, resolvingID == state.entryID {
            return
        }
        guestSyncTask?.cancel()
        guestSyncTask = Task { @MainActor [weak self] in
            await self?.applyRemotePlaybackToGuestDevice(state, in: party, serverTime: serverTime)
        }
    }

    private func applyRemotePlaybackToGuestDevice(_ state: JamPlaybackState, in party: PartyQueueSession, serverTime: TimeInterval? = nil) async {
        guard !isHost(of: party.id), listenOnThisDevice, party.isEnded != true else { return }

        let sig = "\(state.entryID?.uuidString ?? state.title)|\(state.isPlaying)|\(Int(state.updatedAt))"
        if sig == lastGuestSyncedSignature { return }
        lastGuestSyncedSignature = sig

        // Compensate host/guest clock skew when a shared timestamp is available.
        let skewOffset: TimeInterval = {
            guard let serverTime else { return 0 }
            let delta = serverTime - state.updatedAt
            return abs(delta) < 120 ? delta : 0
        }()
        let elapsedSinceUpdate = max(0, Date().timeIntervalSince1970 - (state.updatedAt + skewOffset))
        let rawDesired = state.isPlaying
            ? (state.positionSeconds + elapsedSinceUpdate * Double(max(0.25, state.playbackRate)))
            : state.positionSeconds
        let desiredPos = state.durationSeconds.map { min(rawDesired, max(0, $0 - 0.5)) } ?? rawDesired

        let isSameTrack: Bool = {
            if let eid = state.entryID, eid == lastGuestSyncedTrackID, MediaManager.shared.currentItem != nil {
                return true
            }
            if let cur = MediaManager.shared.currentItem,
               normalizedComparable(cur.displayTitle) == normalizedComparable(state.title) {
                return true
            }
            return false
        }()

        let prevHostPlaying = lastGuestHostWasPlaying
        lastGuestHostWasPlaying = state.isPlaying

        if !isSameTrack {
            // Respect guest's local pause if host is also paused; otherwise load new track seeking once ready.
            // Only reuse `party.nowPlayingEntry` when its ID matches `state.entryID` so stale metadata never wins.
            let entry: PartyQueueEntry = {
                if let existing = party.nowPlayingEntry,
                   let stateEntryID = state.entryID,
                   existing.id == stateEntryID {
                    return existing
                }
                return PartyQueueEntry(
                    id: state.entryID ?? UUID(),
                    title: state.title,
                    artist: state.artist,
                    youtubeVideoID: state.youtubeVideoID,
                    durationSeconds: state.durationSeconds,
                    queuedBy: party.hostName ?? "Host",
                    queuedBySenderID: party.hostSenderID ?? "",
                    localQueuedAt: state.updatedAt,
                    serverQueuedAt: nil
                )
            }()
            let ok = await loadAndPlayEntryLocally(
                entry,
                in: party.id,
                downloader: WebMediaDownloader.shared,
                initialSeekTime: desiredPos > 1.5 ? desiredPos : 0
            )
            if ok && !state.isPlaying {
                MediaManager.shared.pause()
            }
            return
        }

        // Only auto-resume guest when host transitions paused -> playing (never override a guest's local pause every 4s!).
        if state.isPlaying && !MediaManager.shared.isPlaying {
            if !MediaManager.shared.isUserPaused || prevHostPlaying == false {
                MediaManager.shared.resume()
            }
        } else if !state.isPlaying && MediaManager.shared.isPlaying {
            MediaManager.shared.pause()
        }

        let localPos = MediaManager.shared.currentTime
        if state.isPlaying && MediaManager.shared.isPlaying && abs(localPos - desiredPos) > 3.5 {
            MediaManager.shared.seek(to: desiredPos)
        }
    }

    // MARK: - Nearby Wi-Fi Jam Discovery (Bonjour _musejrm-jam._tcp)

    func startBonjourDiscovery() {
        guard bonjourBrowser == nil else { return }
        let params = NWParameters.tcp
        params.includePeerToPeer = true
        let browser = NWBrowser(for: .bonjour(type: "_musejrm-jam._tcp", domain: nil), using: params)
        browser.browseResultsChangedHandler = { [weak self] results, _ in
            Task { @MainActor [weak self] in
                guard let self else { return }
                var found: [NearbyJamSession] = []
                for res in results {
                    if case .bonjour(let txt) = res.metadata,
                       let code = txt["code"], !code.isEmpty {
                        let norm = GroupPlaylistService.normalizeCode(code)
                        if self.parties.contains(where: { GroupPlaylistService.normalizeCode($0.code) == norm && self.isHost(of: $0.id) }) {
                            continue
                        }
                        let name = txt["name"] ?? "Nearby Jam"
                        let host = txt["host"] ?? "Friend"
                        if !found.contains(where: { $0.code == norm }) {
                            found.append(NearbyJamSession(id: norm, code: norm, name: name, hostName: host, link: txt["link"]))
                        }
                    }
                }
                self.wifiJams = found
            }
        }
        browser.start(queue: .main)
        bonjourBrowser = browser
        nearbyGuest?.setBrowsing(true)
    }

    func stopBonjourDiscovery() {
        bonjourBrowser?.cancel()
        bonjourBrowser = nil
        wifiJams = []
        bluetoothJams = []
        bluetoothGuest?.setBrowsing(false)
    }

    private func startBonjourAdvertising(for party: PartyQueueSession) {
        stopBonjourAdvertising()
        guard let listener = try? NWListener(using: .tcp) else { return }
        var txt = NWTXTRecord()
        txt["code"] = party.code
        txt["name"] = party.name
        txt["host"] = currentMemberName
        if link?.partyID == party.id, let invite = link?.driver.invite(isReply: false), !invite.endpoints.isEmpty {
            txt["link"] = invite.encoded
        }
        listener.service = NWListener.Service(
            name: "MuseJRM-\(String(party.code.prefix(4)))",
            type: "_musejrm-jam._tcp",
            domain: nil,
            txtRecord: txt
        )
        listener.newConnectionHandler = { conn in
            conn.cancel()
        }
        listener.start(queue: .main)
        bonjourListener = listener
    }

    private func stopBonjourAdvertising() {
        bonjourListener?.cancel()
        bonjourListener = nil
    }

    // MARK: - Phones right next to each other (Bluetooth)

    /// The simulator has no Bluetooth.
    private var nearbyGuest: JamBluetoothGuest? {
        #if targetEnvironment(simulator)
        return nil
        #else
        if let bluetoothGuest { return bluetoothGuest }
        let guest = JamBluetoothGuest()
        guest.onFound = { [weak self] cards in
            Task { @MainActor in
                guard let self else { return }
                self.bluetoothJams = cards.compactMap { card in
                    let code = GroupPlaylistService.normalizeCode(card.code)
                    guard !self.parties.contains(where: {
                        GroupPlaylistService.normalizeCode($0.code) == code && self.isHost(of: $0.id)
                    }) else { return nil }
                    return NearbyJamSession(id: code, code: code, name: card.name, hostName: card.host, link: card.link)
                }
            }
        }
        bluetoothGuest = guest
        return guest
        #endif
    }

    private func showToPhonesNearby(_ party: PartyQueueSession) {
        #if !targetEnvironment(simulator)
        guard let link, link.partyID == party.id, isHost(of: party.id) else { return }
        let card = JamCard(code: party.code, name: party.name, host: currentMemberName,
                           link: link.driver.invite(isReply: false).encoded)
        if let bluetoothHost {
            bluetoothHost.update(card)
        } else {
            bluetoothHost = JamBluetoothHost(card: card, driver: link.driver)
        }
        #endif
    }

    // MARK: - Locked phones

    /// iOS puts an app that isn't playing to sleep within seconds of the screen locking. While the music plays none of
    /// this matters. In a short pause the phone stays awake for as long as iOS allows for free. After that it rests:
    /// a friend next to it can wake it over Bluetooth, and otherwise it catches up when it's opened or play is pressed.
    private func checkWakefulness() {
        guard let link else { return }
        let party = parties.first { $0.id == link.partyID }
        let media = MediaManager.shared
        let jamPlays = party?.livePlayback?.isPlaying == true && party?.isEnded != true && activePartyID == link.partyID
            && (listenOnThisDevice || isHost(of: link.partyID))
        let isMissing = jamPlays && !media.isPlaying && (resolvingEntryID != nil || !media.isUserPaused)
        waitingForSongSince = isMissing ? waitingForSongSince ?? .now : nil
        let isWaiting = waitingForSongSince.map { Date().timeIntervalSince($0) < 180 } ?? false
        if isWaiting != isWaitingForSong {
            isWaitingForSong = isWaiting
            BackgroundWorkCoordinator.shared.refreshBackgroundState()
        }

        guard UIApplication.shared.applicationState == .background else {
            quietSince = nil
            wakeUp()
            letSleep()
            return
        }
        if media.isPlaying || isWaiting {
            quietSince = nil
            wakeUp()
            stayAwake()
            return
        }
        guard !isResting else { return }
        stayAwake()
        let since = quietSince ?? .now
        quietSince = since
        if Date().timeIntervalSince(since) > 20 { rest() }
    }

    /// A guest's song ended. The host picks the next one, so this phone waits for it instead of playing something of its
    /// own. Without a host in reach, it carries on with the Jam's queue by itself.
    private func songEnded(in partyID: UUID) -> Bool {
        guard activePartyID == partyID, !isHost(of: partyID), listenOnThisDevice,
              let party = parties.first(where: { $0.id == partyID }), party.isEnded != true else { return false }
        let endedID = lastGuestSyncedTrackID
        waitingForSongSince = .now
        isWaitingForSong = true
        BackgroundWorkCoordinator.shared.refreshBackgroundState()
        Task { [weak self] in
            for _ in 0..<12 {
                try? await Task.sleep(for: .seconds(0.5))
                guard let self, self.activePartyID == partyID, self.lastGuestSyncedTrackID == endedID,
                      self.resolvingEntryID == nil else { return }
                if !self.reachesHost(of: partyID) { break }
            }
            guard let self, !self.reachesHost(of: partyID), !MediaManager.shared.isPlaying,
                  let next = self.parties.first(where: { $0.id == partyID })?.upNext
                      .first(where: { $0.id != endedID }) else { return }
            _ = await self.loadAndPlayEntryLocally(next, in: partyID, downloader: WebMediaDownloader.shared)
        }
        return true
    }

    private func reachesHost(of partyID: UUID) -> Bool {
        guard let host = parties.first(where: { $0.id == partyID })?.hostSenderID,
              let id = JamLinkID.make(from: host) else { return false }
        return linkPeers.contains { $0.id == id && $0.reach != .lost }
    }

    private func wakeUp() {
        guard isResting else { return }
        isResting = false
        link?.driver.setResting(false)
    }

    private func rest() {
        isResting = true
        link?.driver.setResting(true)
        Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(0.5)) // Bluetooth needs a moment to pass it on
            if self?.isResting == true { self?.letSleep() }
        }
    }

    /// Something came in over Bluetooth while the app was asleep. iOS allows about ten seconds.
    private func stirred() {
        guard isResting else { return }
        quietSince = Date().addingTimeInterval(-13)
        wakeUp()
        stayAwake()
    }

    private func stayAwake() {
        guard stayAwakeID == .invalid else { return }
        stayAwakeID = UIApplication.shared.beginBackgroundTask(withName: "MuseJRM.Jam") { [weak self] in
            MainActor.assumeIsolated {
                guard let self else { return }
                if !MediaManager.shared.isPlaying {
                    self.isResting = true
                    self.link?.driver.setResting(true)
                }
                self.letSleep()
            }
        }
    }

    private func letSleep() {
        guard stayAwakeID != .invalid else { return }
        UIApplication.shared.endBackgroundTask(stayAwakeID)
        stayAwakeID = .invalid
    }

    // MARK: - Direct link between the phones

    /// Joins the phones to each other. Leaving the Jam screen keeps the link, so a guest still hears the next song.
    func startObservingParty(id: UUID) {
        guard let party = parties.first(where: { $0.id == id }), party.isEnded != true else { return }
        // Looking at an old Jam doesn't hang up the one that's playing.
        if let link, link.partyID != id, link.partyID == activePartyID { return }
        startLink(for: party)
        if isHost(of: id), activePartyID == id {
            startHostSyncLoopIfNeeded(for: id)
        }
    }

    func stopObservingParty() {
        participantHeartbeatTask?.cancel()
        participantHeartbeatTask = nil
        guestSyncTask?.cancel()
        guestSyncTask = nil
        if activePartyID == nil {
            hostSyncLoopTask?.cancel()
            hostSyncLoopTask = nil
        }
        if let driver = link?.driver {
            driver.stop()
            // The goodbye goes out over Bluetooth too.
            let host = bluetoothHost, guest = bluetoothGuest
            DispatchQueue.main.asyncAfter(deadline: .now() + 3.2) {
                host?.stop()
                guest?.leave(driver)
            }
        }
        bluetoothHost = nil
        link = nil
        wakefulnessTask?.cancel()
        wakefulnessTask = nil
        letSleep()
        isResting = false
        isWaitingForSong = false
        waitingForSongSince = nil
        MediaManager.shared.songEndedHandler = nil
        MediaManager.shared.mayStartFromBackground = false
        linkPeers = []
        liveConnectedPartyID = nil
        linkMonitors.forEach { $0.cancel() }
        linkMonitors = []
    }

    /// Knocks on everyone's phone again and asks for anything this phone missed.
    func refreshParty(id: UUID) async {
        startObservingParty(id: id)
        guard let link, link.partyID == id else { return }
        link.driver.nudge()
        askForSnapshot(id)
    }

    /// The app is back on screen. iOS may have paused it, which cuts every link.
    func appBecameActive() {
        checkWakefulness()
        link?.driver.nudge()
        bluetoothGuest?.lookAgain()
    }

    private func startLink(for party: PartyQueueSession) {
        guard link?.partyID != party.id else { return }
        var party = party
        if party.linkKey == nil, isHost(of: party.id) {
            party.linkKey = JamSealer.newKey()
            setLinkKey(party.linkKey!, partyID: party.id)
        }
        guard let key = party.linkKey, let selfID = JamLinkID.make(from: deviceSenderID) else { return }
        stopObservingParty()

        let driver = JamLinkDriver(
            key: key,
            selfID: selfID,
            name: currentMemberName,
            isHost: isHost(of: party.id),
            sealer: JamSealer(key: key)
        )
        let partyID = party.id
        // The main queue keeps messages in the order they came.
        driver.onMessage = { [weak self] body in
            DispatchQueue.main.async { MainActor.assumeIsolated { self?.received(body, partyID: partyID) } }
        }
        driver.onLive = driver.onMessage
        driver.onPeersChanged = { [weak self] peers in
            DispatchQueue.main.async { MainActor.assumeIsolated { self?.peersChanged(peers, partyID: partyID) } }
        }
        driver.onAddressesChanged = { [weak self] in
            DispatchQueue.main.async { MainActor.assumeIsolated { self?.addressesChanged(partyID: partyID) } }
        }
        link = (partyID, driver)
        liveConnectedPartyID = isHost(of: partyID) ? partyID : nil
        driver.start(network: linkNetwork)
        watchNetwork()
        if isHost(of: partyID) {
            showToPhonesNearby(party)
        } else {
            nearbyGuest?.join(code: party.code, driver: driver)
        }
        MediaManager.shared.mayStartFromBackground = true
        MediaManager.shared.songEndedHandler = { [weak self] in self?.songEnded(in: partyID) ?? false }
        wakefulnessTask = Task { [weak self] in
            while !Task.isCancelled {
                self?.checkWakefulness()
                try? await Task.sleep(for: .seconds(2))
            }
        }

        participantHeartbeatTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(25))
                guard let self, !Task.isCancelled else { break }
                self.markPresence(partyID: partyID)
            }
        }
    }

    /// Friends on the same Wi-Fi see the Jam and can walk right in, so what they see has to lead to the right address.
    private func addressesChanged(partyID: UUID) {
        guard link?.partyID == partyID, isHost(of: partyID),
              let party = parties.first(where: { $0.id == partyID }) else { return }
        startBonjourAdvertising(for: party)
        showToPhonesNearby(party)
    }

    /// Follows Wi-Fi and mobile data separately. With both links ready, walking out of the house doesn't drop the Jam.
    private func watchNetwork() {
        let main = NWPathMonitor()
        main.pathUpdateHandler = { [weak self] path in
            let onWiFi = path.status == .satisfied && (path.usesInterfaceType(.wifi) || path.usesInterfaceType(.wiredEthernet))
            let router = onWiFi ? path.gateways.compactMap(Self.ipv4Router).first : nil
            Task { @MainActor in
                guard let self else { return }
                self.linkNetwork.isOnMobileOnly = !onWiFi
                self.linkNetwork.router = router
                self.linkNetworkChanged()
            }
        }
        let mobile = NWPathMonitor(requiredInterfaceType: .cellular)
        mobile.pathUpdateHandler = { [weak self] path in
            let name = path.status == .satisfied ? path.availableInterfaces.first { $0.type == .cellular }?.name : nil
            Task { @MainActor in
                guard let self else { return }
                self.mobileInterface = name
                self.linkNetworkChanged()
            }
        }
        linkMonitors = [main, mobile]
        linkMonitors.forEach { $0.start(queue: DispatchQueue(label: "musejrm.jam-network")) }
    }

    nonisolated private static func ipv4Router(_ endpoint: NWEndpoint) -> JamEndpoint? {
        guard case .hostPort(host: .ipv4(let address), port: _) = endpoint else { return nil }
        return JamEndpoint(bytes: Array(address.rawValue), port: 5351)
    }

    private func linkNetworkChanged() {
        // Only needed next to Wi-Fi. Without Wi-Fi the main link already runs over mobile data.
        linkNetwork.mobileInterface = linkNetwork.isOnMobileOnly ? nil : mobileInterface
        link?.driver.networkChanged(linkNetwork)
    }

    private func received(_ body: Data, partyID: UUID) {
        guard link?.partyID == partyID,
              let event = try? JSONDecoder().decode(PartyQueueEventPayload.self, from: body) else { return }
        stirred()
        receive(event, partyID: partyID)
    }

    /// Something another phone in the Jam sent.
    private func receive(_ event: PartyQueueEventPayload, partyID: UUID) {
        guard event.senderID != deviceSenderID else { return }
        var event = event
        // The host's clock and this phone's never agree exactly. Shift the time so both play the same moment.
        if let hostID = parties.first(where: { $0.id == partyID })?.hostSenderID, event.senderID == hostID,
           let ahead = link?.driver.hostClockOffset(), abs(ahead) < 120 {
            event.playbackState?.updatedAt -= ahead
        }
        applyEvent(event, serverTime: nil, toPartyID: partyID)

        if event.kind == .joinPresence, event.needsSnapshot == true, answersSnapshot(for: event.senderID, partyID: partyID) {
            sendSnapshot(partyID)
        }
    }

    /// One phone is enough to bring somebody up to date: the host, or whoever comes first when the host is the one asking.
    private func answersSnapshot(for asker: String, partyID: UUID) -> Bool {
        if isHost(of: partyID) { return true }
        guard let party = parties.first(where: { $0.id == partyID }) else { return false }
        let askerID = JamLinkID.make(from: asker)
        let hostID = party.hostSenderID.flatMap(JamLinkID.make)
        let reached = linkPeers.filter { $0.reach != .lost && $0.id != askerID }.map(\.id)
        if let hostID, reached.contains(hostID) { return false }
        guard let own = JamLinkID.make(from: deviceSenderID) else { return false }
        return own < reached.min() ?? .max
    }

    private func sendSnapshot(_ partyID: UUID) {
        guard let party = parties.first(where: { $0.id == partyID }),
              !party.upNext.isEmpty || party.nowPlayingEntry != nil || party.livePlayback != nil || isHost(of: partyID),
              Date().timeIntervalSince(lastSnapshotBroadcastByParty[partyID] ?? .distantPast) > 4 else { return }
        lastSnapshotBroadcastByParty[partyID] = .now
        publishEvent(
            PartyQueueEventPayload(
                id: UUID(),
                senderID: deviceSenderID,
                senderName: currentMemberName,
                timestamp: Date().timeIntervalSince1970,
                kind: .snapshot,
                partyName: party.name,
                upNext: party.upNext,
                nowPlayingEntry: party.nowPlayingEntry,
                playedHistory: Array(party.playedHistory.prefix(30)),
                removedTimestamps: party.removedTimestamps,
                consumedEntryIDs: party.consumedEntryIDs,
                members: party.knownMembers,
                hostSenderID: party.hostSenderID,
                hostName: party.hostName,
                guestsCanControlPlayback: party.allowsGuestControls,
                playbackState: party.livePlayback
            ),
            in: partyID
        )
    }

    private func askForSnapshot(_ partyID: UUID) {
        publishEvent(
            PartyQueueEventPayload(
                id: UUID(),
                senderID: deviceSenderID,
                senderName: currentMemberName,
                timestamp: Date().timeIntervalSince1970,
                kind: .joinPresence,
                needsSnapshot: true
            ),
            in: partyID
        )
    }

    private func peersChanged(_ peers: [JamLinkedPeer], partyID: UUID) {
        guard link?.partyID == partyID else { return }
        let before = Set(linkPeers.filter { $0.reach != .lost }.map(\.id))
        linkPeers = peers
        let now = Set(peers.filter { $0.reach != .lost }.map(\.id))
        liveConnectedPartyID = isHost(of: partyID) || !now.isEmpty ? partyID : nil
        markPresence(partyID: partyID)
        // The first phone reached after being alone: ask what happened, and hand over songs added in the meantime.
        if before.isEmpty, !now.isEmpty {
            askForSnapshot(partyID)
            sendSnapshot(partyID)
        }
    }

    private func markPresence(partyID: UUID) {
        guard let idx = parties.firstIndex(where: { $0.id == partyID }) else { return }
        let here = Set(linkPeers.filter { $0.reach != .lost }.map(\.id))
        let now = Date().timeIntervalSince1970
        var list = parties[idx].participants ?? []
        for i in list.indices where list[i].id == deviceSenderID || JamLinkID.make(from: list[i].id).map(here.contains) == true {
            list[i].lastSeenAt = now
        }
        parties[idx].participants = list
    }

    /// How this phone reaches somebody in the Jam. Nil for this phone, or when they never showed up on the link.
    func connection(to senderID: String) -> JamLinkedPeer.Reach? {
        guard senderID != deviceSenderID, let id = JamLinkID.make(from: senderID) else { return nil }
        return linkPeers.first { $0.id == id }?.reach
    }

    /// Friends this phone reaches right now, directly or through somebody else.
    func reachedFriends(in partyID: UUID) -> Int {
        liveConnectedPartyID == partyID ? linkPeers.filter { $0.reach != .lost }.count : 0
    }

    /// A guest who never reached the host yet: all there is to show is how to get in.
    func isStillJoining(_ party: PartyQueueSession) -> Bool {
        !isHost(of: party.id) && (party.hostSenderID ?? "").isEmpty && party.linkKey != nil
    }

    func linkedName(_ id: JamPeerID) -> String? { linkPeers.first { $0.id == id }?.name }

    private func publishEvent(_ event: PartyQueueEventPayload, in partyID: UUID) {
        guard let body = try? JSONEncoder().encode(event) else { return }
        #if DEBUG
        onPublishForTesting?(body, partyID)
        #endif
        if link == nil { startObservingParty(id: partyID) }
        guard let link, link.partyID == partyID else { return }
        // The playing position goes out every few seconds and only the newest matters. Everything else must arrive.
        if event.kind == .playbackSync {
            if body.count <= JamLinkCore.chunk {
                link.driver.publishLive(body)
                return
            }
            var short = event
            short.nowPlayingEntry?.artworkURLString = nil
            if let shorter = try? JSONEncoder().encode(short), shorter.count <= JamLinkCore.chunk {
                link.driver.publishLive(shorter)
                return
            }
        }
        link.driver.publish(body)
    }

    #if DEBUG
    /// Lets tests carry messages between two Jams without a network.
    @ObservationIgnored var onPublishForTesting: ((Data, UUID) -> Void)?

    func setPeersForTesting(_ peers: [JamLinkedPeer], partyID: UUID) {
        linkPeers = peers
        liveConnectedPartyID = partyID
    }

    func receiveForTesting(_ body: Data, partyID: UUID, evenOwn: Bool = false) {
        guard let event = try? JSONDecoder().decode(PartyQueueEventPayload.self, from: body) else { return }
        if evenOwn { applyEvent(event, serverTime: nil, toPartyID: partyID) } else { receive(event, partyID: partyID) }
    }
    #endif

    // MARK: - Invite links

    /// A link that leads straight to this phone. It carries the Jam's key and where this phone is right now, so it has
    /// to be made fresh each time.
    func inviteLink(for partyID: UUID, isReply: Bool = false) -> String? {
        guard let party = parties.first(where: { $0.id == partyID }) else { return nil }
        startObservingParty(id: partyID)
        guard let link, link.partyID == partyID else { return nil }
        let invite = link.driver.invite(isReply: isReply)
        guard !invite.endpoints.isEmpty else { return nil }
        var comps = URLComponents()
        comps.scheme = "musicplayer"
        comps.host = "jam"
        comps.queryItems = [
            URLQueryItem(name: "code", value: party.formattedCode),
            URLQueryItem(name: "name", value: party.name),
            URLQueryItem(name: "from", value: currentMemberName),
            URLQueryItem(name: "link", value: invite.encoded)
        ]
        return comps.string
    }

    /// Who sent the invite, so the join screen can say their name before the phones are linked.
    nonisolated static func inviteSender(in text: String) -> String? {
        guard let range = text.range(of: "musicplayer://[^\\s]+", options: .regularExpression),
              let comps = URLComponents(string: String(text[range])),
              let name = comps.queryItems?.first(where: { $0.name == "from" })?.value, !name.isEmpty else { return nil }
        return name
    }

    nonisolated static func jamInvite(in text: String) -> JamInvite? {
        guard let range = text.range(of: "[?&]link=[A-Za-z0-9_-]+", options: .regularExpression) else { return nil }
        return JamInvite(encoded: String(text[range].dropFirst(6)))
    }

    private func applyEvent(
        _ event: PartyQueueEventPayload,
        serverTime: TimeInterval?,
        toPartyID partyID: UUID
    ) {
        guard let idx = parties.firstIndex(where: { $0.id == partyID }) else { return }

        if event.kind == .enqueueTrack,
           let entry = event.entry,
           let serverTime,
           let localIdx = parties[idx].upNext.firstIndex(where: { $0.id == entry.id }),
           parties[idx].upNext[localIdx].serverQueuedAt == nil {
            parties[idx].upNext[localIdx].serverQueuedAt = serverTime
            sortUpNextFIFO(&parties[idx].upNext)
            saveParties()
        }

        // Exclude high-frequency periodic `.playbackSync` & `.heartbeat` events from the 600-item
        // structural dedup buffer so older `.remoteCommand` / `.startPlaybackEntry` events are NEVER
        // evicted and replayed on `since=all` polls after 40+ minutes!
        let isPeriodicHeartbeat = (event.kind == .playbackSync || event.kind == .heartbeat)
        if !isPeriodicHeartbeat {
            if parties[idx].appliedEventIDs.contains(event.id) {
                return
            }
            parties[idx].appliedEventIDs.append(event.id)
            if parties[idx].appliedEventIDs.count > 600 {
                parties[idx].appliedEventIDs.removeFirst(parties[idx].appliedEventIDs.count - 600)
            }
        }

        let cleanMember = event.senderName.trimmingCharacters(in: .whitespacesAndNewlines)
        if !cleanMember.isEmpty && !parties[idx].knownMembers.contains(cleanMember) {
            parties[idx].knownMembers.append(cleanMember)
        }

        // Update participant presence list
        if !event.senderID.isEmpty, event.kind != .leaveParty {
            var plist = parties[idx].participants ?? []
            let isEventHost = (event.hostSenderID ?? parties[idx].hostSenderID) == event.senderID
            if let pIdx = plist.firstIndex(where: { $0.id == event.senderID }) {
                if !cleanMember.isEmpty { plist[pIdx].name = cleanMember }
                plist[pIdx].lastSeenAt = max(plist[pIdx].lastSeenAt, event.timestamp)
                plist[pIdx].isHost = plist[pIdx].isHost || isEventHost
            } else if !cleanMember.isEmpty {
                plist.append(JamParticipant(id: event.senderID, name: cleanMember, isHost: isEventHost, lastSeenAt: event.timestamp))
            }
            parties[idx].participants = plist
        }

        switch event.kind {
        case .createParty:
            if let hostID = event.hostSenderID, !hostID.isEmpty {
                parties[idx].hostSenderID = hostID
                parties[idx].hostName = event.hostName
            }
            if let newName = event.partyName?.trimmingCharacters(in: .whitespacesAndNewlines), !newName.isEmpty {
                parties[idx].name = newName
            }
            if let allow = event.guestsCanControlPlayback {
                parties[idx].guestsCanControlPlayback = allow
            }
            if let nowPlaying = event.nowPlayingEntry {
                parties[idx].nowPlayingEntry = nowPlaying
            }
            if let state = event.playbackState {
                parties[idx].livePlayback = state
            }

        case .renameParty:
            if let newName = event.partyName?.trimmingCharacters(in: .whitespacesAndNewlines), !newName.isEmpty {
                parties[idx].name = newName
            }

        case .joinPresence, .heartbeat:
            break

        case .leaveParty:
            if let leaver = event.targetSenderID ?? (event.senderID.isEmpty ? nil : event.senderID) {
                parties[idx].participants?.removeAll { $0.id == leaver }
            }

        case .setGuestControl:
            if let allow = event.guestsCanControlPlayback {
                parties[idx].guestsCanControlPlayback = allow
            }

        case .kickMember:
            if let victim = event.targetSenderID {
                var kicked = parties[idx].kickedSenderIDs ?? []
                if !kicked.contains(victim) { kicked.append(victim) }
                parties[idx].kickedSenderIDs = kicked
                parties[idx].participants?.removeAll { $0.id == victim }
                if victim == deviceSenderID {
                    parties[idx].isEnded = true
                    if activePartyID == partyID {
                        activePartyID = nil
                        hostSyncLoopTask?.cancel()
                        hostSyncLoopTask = nil
                        MediaManager.shared.externalQueueNextHandler = nil
                        MediaManager.shared.externalQueuePreviousHandler = nil
                    }
                    if link?.partyID == partyID { stopObservingParty() }
                    lastSyncError = "Removed from \"\(parties[idx].name)\" by the host."
                }
            }

        case .endJam:
            parties[idx].isEnded = true
            if activePartyID == partyID {
                activePartyID = nil
                hostSyncLoopTask?.cancel()
                hostSyncLoopTask = nil
                MediaManager.shared.externalQueueNextHandler = nil
                MediaManager.shared.externalQueuePreviousHandler = nil
            }
            if link?.partyID == partyID { stopObservingParty() }

        case .enqueueTrack:
            guard var entry = event.entry else { break }
            if let serverTime {
                entry.serverQueuedAt = serverTime
            }
            if parties[idx].removedTimestamps[entry.id] != nil || parties[idx].consumedEntryIDs[entry.id] != nil {
                break
            }
            if !parties[idx].upNext.contains(where: { $0.id == entry.id }) {
                parties[idx].upNext.append(entry)
                sortUpNextFIFO(&parties[idx].upNext)
            }

        case .updateEntryVideoID:
            guard let entryID = event.entryID, let vid = event.youtubeVideoID, !vid.isEmpty else { break }
            if let upIdx = parties[idx].upNext.firstIndex(where: { $0.id == entryID }) {
                parties[idx].upNext[upIdx].youtubeVideoID = vid
            }
            if parties[idx].nowPlayingEntry?.id == entryID {
                parties[idx].nowPlayingEntry?.youtubeVideoID = vid
            }
            if let hIdx = parties[idx].playedHistory.firstIndex(where: { $0.id == entryID }) {
                parties[idx].playedHistory[hIdx].youtubeVideoID = vid
            }

        case .removeEntry:
            if let entryID = event.entryID {
                parties[idx].removedTimestamps[entryID] = max(
                    parties[idx].removedTimestamps[entryID] ?? 0,
                    event.timestamp
                )
                parties[idx].upNext.removeAll { $0.id == entryID }
                if parties[idx].nowPlayingEntry?.id == entryID {
                    parties[idx].nowPlayingEntry = nil
                }
            }

        case .startPlaybackEntry:
            guard let entryID = event.entryID else { break }
            parties[idx].consumedEntryIDs[entryID] = max(parties[idx].consumedEntryIDs[entryID] ?? 0, event.timestamp)
            if let previousPlaying = parties[idx].nowPlayingEntry, previousPlaying.id != entryID {
                if !parties[idx].playedHistory.contains(where: { $0.id == previousPlaying.id }) {
                    parties[idx].playedHistory.insert(previousPlaying, at: 0)
                    if parties[idx].playedHistory.count > 40 {
                        parties[idx].playedHistory.removeLast(parties[idx].playedHistory.count - 40)
                    }
                }
            }
            if let foundIdx = parties[idx].upNext.firstIndex(where: { $0.id == entryID }) {
                let target = parties[idx].upNext.remove(at: foundIdx)
                parties[idx].nowPlayingEntry = target
            }
            if let state = event.playbackState {
                parties[idx].livePlayback = state
                let updatedParty = parties[idx]
                let isFresh = !Self.isStaleTransientEvent(eventTimestamp: event.timestamp, serverTime: serverTime)
                if event.senderID != deviceSenderID && activePartyID == partyID && isFresh {
                    if isHost(of: partyID) {
                        if let entry = parties[idx].nowPlayingEntry {
                            Task {
                                _ = await self.loadAndPlayEntryLocally(entry, in: partyID, downloader: WebMediaDownloader.shared)
                                await self.broadcastHostPlaybackState(for: partyID)
                            }
                        }
                    } else {
                        scheduleGuestSync(state, in: updatedParty, serverTime: serverTime)
                    }
                }
            }

        case .playbackSync:
            if let nowEntry = event.nowPlayingEntry {
                parties[idx].nowPlayingEntry = nowEntry
            }
            if let state = event.playbackState {
                let currentUpdated = parties[idx].livePlayback?.updatedAt ?? 0
                if state.updatedAt >= currentUpdated - 0.5 {
                    parties[idx].livePlayback = state
                    let updatedParty = parties[idx]
                    if event.senderID != deviceSenderID && activePartyID == partyID && !isHost(of: partyID) {
                        scheduleGuestSync(state, in: updatedParty, serverTime: serverTime)
                    }
                }
            }

        case .remoteCommand:
            guard event.senderID != deviceSenderID,
                  activePartyID == partyID,
                  !Self.isStaleTransientEvent(eventTimestamp: event.timestamp, serverTime: serverTime),
                  isHost(of: partyID),
                  parties[idx].allowsGuestControls,
                  let action = event.remoteAction else { break }
            Task {
                switch action {
                case .play:
                    MediaManager.shared.resume()
                    await self.broadcastHostPlaybackState(for: partyID)
                case .pause:
                    MediaManager.shared.pause()
                    await self.broadcastHostPlaybackState(for: partyID)
                case .next:
                    _ = await self.startOrAdvanceFIFOPlayback(in: partyID, downloader: WebMediaDownloader.shared)
                case .seek:
                    if let pos = event.seekPosition {
                        MediaManager.shared.seek(to: pos)
                        await self.broadcastHostPlaybackState(for: partyID)
                    }
                }
            }

        case .clearPlayedHistory:
            parties[idx].playedHistory.removeAll()

        case .reorderBlendEntries:
            if let orderedIDs = event.orderedEntryIDs, !orderedIDs.isEmpty {
                let orderMap = Dictionary(
                    orderedIDs.enumerated().map { ($1, $0) },
                    uniquingKeysWith: { first, _ in first }
                )
                parties[idx].upNext.sort { lhs, rhs in
                    let li = orderMap[lhs.id] ?? Int.max
                    let ri = orderMap[rhs.id] ?? Int.max
                    if li != ri { return li < ri }
                    return fifoPrecedes(lhs, rhs)
                }
            }

        case .snapshot:
            if let hostID = event.hostSenderID, !hostID.isEmpty, parties[idx].hostSenderID == nil {
                parties[idx].hostSenderID = hostID
                parties[idx].hostName = event.hostName
            }
            if let allow = event.guestsCanControlPlayback {
                parties[idx].guestsCanControlPlayback = allow
            }
            if let title = event.partyName?.trimmingCharacters(in: .whitespacesAndNewlines),
               !title.isEmpty,
               parties[idx].upNext.isEmpty && parties[idx].nowPlayingEntry == nil {
                parties[idx].name = title
            }
            if let remoteMembers = event.members {
                for m in remoteMembers where !m.isEmpty && !parties[idx].knownMembers.contains(m) {
                    parties[idx].knownMembers.append(m)
                }
            }
            if let remoteRemoved = event.removedTimestamps {
                for (id, ts) in remoteRemoved {
                    parties[idx].removedTimestamps[id] = max(parties[idx].removedTimestamps[id] ?? 0, ts)
                }
            }
            if let remoteConsumed = event.consumedEntryIDs {
                for (id, ts) in remoteConsumed {
                    parties[idx].consumedEntryIDs[id] = max(parties[idx].consumedEntryIDs[id] ?? 0, ts)
                }
            }
            if parties[idx].nowPlayingEntry == nil, let remoteNow = event.nowPlayingEntry,
               parties[idx].removedTimestamps[remoteNow.id] == nil {
                parties[idx].nowPlayingEntry = remoteNow
            }
            if let remoteState = event.playbackState, parties[idx].livePlayback == nil {
                parties[idx].livePlayback = remoteState
            }
            if let remoteUpNext = event.upNext {
                for e in remoteUpNext {
                    if parties[idx].removedTimestamps[e.id] != nil || parties[idx].consumedEntryIDs[e.id] != nil {
                        continue
                    }
                    if !parties[idx].upNext.contains(where: { $0.id == e.id }) {
                        parties[idx].upNext.append(e)
                    }
                }
                sortUpNextFIFO(&parties[idx].upNext)
            }
            if let remoteHistory = event.playedHistory {
                for h in remoteHistory where !parties[idx].playedHistory.contains(where: { $0.id == h.id }) {
                    parties[idx].playedHistory.append(h)
                }
            }
        }

        // Copy the lookup tables out first. Reading `parties` inside a closure that is mutating `parties`
        // is an exclusivity violation, which aborts the app as soon as the queue holds one song.
        let removedIDs = parties[idx].removedTimestamps
        let consumedIDs = parties[idx].consumedEntryIDs
        parties[idx].upNext.removeAll { entry in
            removedIDs[entry.id] != nil || consumedIDs[entry.id] != nil
        }

        parties[idx].lastSyncedAt = .now
        saveParties()
    }

    private func fifoPrecedes(_ lhs: PartyQueueEntry, _ rhs: PartyQueueEntry) -> Bool {
        if let ls = lhs.serverQueuedAt, let rs = rhs.serverQueuedAt, abs(ls - rs) > 1.5 {
            return ls < rs
        }
        if abs(lhs.localQueuedAt - rhs.localQueuedAt) > 0.0005 {
            return lhs.localQueuedAt < rhs.localQueuedAt
        }
        return lhs.id.uuidString < rhs.id.uuidString
    }

    private func sortUpNextFIFO(_ list: inout [PartyQueueEntry]) {
        list.sort { fifoPrecedes($0, $1) }
    }

    // MARK: - Persistence & Helpers

    private var currentMemberName: String {
        let trimmed = GroupPlaylistService.shared.userDisplayName.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? UIDevice.current.name : trimmed
    }

    private func normalizedComparable(_ text: String) -> String {
        text.folding(options: [.diacriticInsensitive, .caseInsensitive], locale: .current)
            .lowercased()
            .replacingOccurrences(of: "[^a-z0-9]", with: "", options: .regularExpression)
    }

    private var persistenceFileURL: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        try? FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        return base.appendingPathComponent("party_queues.json")
    }

    private func saveParties() {
        guard let data = try? JSONEncoder().encode(parties) else { return }
        try? data.write(to: persistenceFileURL, options: [.atomic])
    }

    private func loadParties() {
        guard let data = try? Data(contentsOf: persistenceFileURL),
              let decoded = try? JSONDecoder().decode([PartyQueueSession].self, from: data) else {
            return
        }
        parties = decoded
    }
}
