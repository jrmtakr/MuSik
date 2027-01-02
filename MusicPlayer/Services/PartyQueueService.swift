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
    /// When exactly the host's speaker was at `positionSeconds`, on `JamClock`. Nil while nothing comes out of it.
    var measuredAt: TimeInterval? = nil
    /// The host plays a file of its own.
    var isOwnFile: Bool? = nil

    /// Where the host is in the song at a moment on this phone's `JamClock`.
    func measuredPosition(at now: TimeInterval) -> Double? {
        guard isPlaying, let measuredAt else { return nil }
        return positionSeconds + (now - measuredAt) * Double(max(0.25, playbackRate))
    }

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
    /// Last invite/peer endpoints known for this Jam so rejoining after an app restart reconnects automatically.
    var lastKnownInvite: String? = nil
    /// True after a manual reorder/interleave so new `.enqueueTrack` events append to the end instead of re-sorting by timestamp.
    var hasCustomUpNextOrder: Bool? = nil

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
    var timestamp: TimeInterval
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
    var kickedSenderIDs: [String]?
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
                lastGuestSyncedSignature = nil
                if let entryID = state.entryID {
                    guestLoadRetryCountByEntry[entryID] = 0
                }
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
    @ObservationIgnored private var isAdvancingFIFO = false
    @ObservationIgnored private var lastFIFOReturnedDueToDebounce = false
    @ObservationIgnored private var lastFIFOAdvanceAt: Date = .distantPast
    @ObservationIgnored private var networkPathObserver: NSObjectProtocol?
    @ObservationIgnored private var networkQueueRefreshTask: Task<Void, Never>?
    @ObservationIgnored private var lastSnapshotBroadcastByParty: [UUID: [String: Date]] = [:]
    @ObservationIgnored private var lastGuestSyncedSignature: String?
    @ObservationIgnored private var lastGuestSyncedTrackID: UUID?
    @ObservationIgnored private var lastGuestHostWasPlaying: Bool?
    @ObservationIgnored private var guestLoadRetryCountByEntry: [UUID: Int] = [:]
    @ObservationIgnored private var offlineFallbackConsumedIDs: Set<UUID> = []
    @ObservationIgnored private var bonjourDiscoveryRefCount = 0
    @ObservationIgnored private let songs = JamSongs()
    @ObservationIgnored private let shelf = JamShelf()
    @ObservationIgnored private var sync = JamSync()
    @ObservationIgnored private var syncTask: Task<Void, Never>?
    @ObservationIgnored private var recordingCheckedEntryID: UUID?
    @ObservationIgnored private var friendSongID: UUID?
    /// The saved song this phone plays for the Jam.
    @ObservationIgnored private var jamCopyPath: String?
    @ObservationIgnored private var lastPreparedQueue: [String]?
    @ObservationIgnored private var lookupTask: Task<Void, Never>?
    @ObservationIgnored private var lookedUp: Set<UUID> = []
    /// Songs of a Jam that are being saved to the library right now.
    private(set) var savingEntryIDs: Set<UUID> = []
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

    @ObservationIgnored private var hasLookedForLastJam = false
    private static let lastJamKey = "musicplayer.party.last"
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
        networkPathObserver = NotificationCenter.default.addObserver(
            forName: NetworkStatus.pathDidChangeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.networkQueueRefreshTask?.cancel()
                guard NetworkStatus.shared.isConnected, self.activePartyID != nil else { return }
                self.networkQueueRefreshTask = Task { @MainActor [weak self] in
                    try? await Task.sleep(nanoseconds: 600_000_000)
                    guard !Task.isCancelled,
                          let self,
                          NetworkStatus.shared.isConnected,
                          let activeID = self.activePartyID else { return }
                    self.lastPreparedQueue = nil
                    self.queueChanged(in: activeID)
                }
            }
        }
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
                if !invite.isReply, let idx = parties.firstIndex(where: { $0.id == existing.id }) {
                    parties[idx].lastKnownInvite = invite.encoded
                    saveParties()
                }
            }
            if opensScreen { pendingOpenPartyID = existing.id }
            activePartyID = existing.id
            if isHost(of: existing.id) { installJamExternalQueueHandlers(for: existing.id) }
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
            linkKey: invite.key,
            lastKnownInvite: invite.encoded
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
        let wasHost = isHost(of: id)
        if parties.contains(where: { $0.id == id }) {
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
        teardownJamSession(for: id, pauseJamAudio: !wasHost)
        finishParty(id)
    }

    private func teardownJamSession(for partyID: UUID, pauseJamAudio: Bool) {
        lastSnapshotBroadcastByParty[partyID] = nil
        let isActiveOrObserved = (activePartyID == partyID) || (link?.partyID == partyID) || (activePartyID == nil && link == nil)
        guard isActiveOrObserved else { return }

        let hadFriendSong = (friendSongID != nil)
        let shouldPause = (pauseJamAudio || (!isHost(of: partyID) && hadFriendSong))
            && MediaManager.shared.isPlayingJam
            && MediaManager.shared.isPlaying

        partyPlayGeneration &+= 1
        resolvingEntryID = nil
        dropFriendSong()
        guestSyncTask?.cancel()
        guestSyncTask = nil
        if isHost(of: partyID) {
            stopBonjourAdvertising()
        }
        stopObservingParty()
        hostSyncLoopTask?.cancel()
        hostSyncLoopTask = nil
        networkQueueRefreshTask?.cancel()
        networkQueueRefreshTask = nil
        MediaManager.shared.songEndedHandler = nil
        MediaManager.shared.externalQueueNextHandler = nil
        MediaManager.shared.externalQueuePreviousHandler = nil
        if shouldPause {
            MediaManager.shared.pause()
        }
        MediaManager.shared.isPlayingJam = false
        if activePartyID == partyID {
            activePartyID = nil
        }
        lastGuestSyncedSignature = nil
        lastGuestSyncedTrackID = nil
        lastGuestHostWasPlaying = nil
        jamCopyPath = nil
    }

    /// Switches the active Jam connection cleanly to another open Jam.
    func switchActiveParty(to partyID: UUID) {
        guard let party = parties.first(where: { $0.id == partyID }), party.isEnded != true else { return }
        guard activePartyID != partyID else {
            startObservingParty(id: partyID)
            return
        }
        if let previousID = activePartyID {
            teardownJamSession(for: previousID, pauseJamAudio: !isHost(of: previousID))
        }
        activePartyID = partyID
        if isHost(of: partyID) {
            installJamExternalQueueHandlers(for: partyID)
        }
        startObservingParty(id: partyID)
    }

    /// Jams that are over and had music, newest first. Their songs are only names here, never audio.
    var pastJams: [PartyQueueSession] {
        parties.filter { $0.isEnded == true && !$0.playedHistory.isEmpty }.sorted { $0.createdAt > $1.createdAt }
    }

    /// Keeps what was played and who was there, and forgets everything that only a running Jam needs.
    private func finishParty(_ id: UUID) {
        guard let idx = parties.firstIndex(where: { $0.id == id }) else { return }
        var party = parties[idx]
        if let last = party.nowPlayingEntry, !party.playedHistory.contains(where: { $0.id == last.id }) {
            party.playedHistory.insert(last, at: 0)
        }
        party.nowPlayingEntry = nil
        party.livePlayback = nil
        party.upNext = []
        party.hasCustomUpNextOrder = nil
        party.appliedEventIDs = []
        party.removedTimestamps = [:]
        party.consumedEntryIDs = [:]
        party.linkKey = nil
        party.isEnded = true
        if party.playedHistory.isEmpty { parties.remove(at: idx) } else { parties[idx] = party }
        let old = Set(pastJams.dropFirst(100).map(\.id))
        if !old.isEmpty { parties.removeAll { old.contains($0.id) } }
        saveParties()
    }

    func deletePastJam(_ id: UUID) {
        parties.removeAll { $0.id == id && $0.isEnded == true }
        saveParties()
    }

    func endJamForEveryone(id: UUID) {
        guard isHost(of: id), parties.contains(where: { $0.id == id }) else {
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
        teardownJamSession(for: id, pauseJamAudio: false)
        finishParty(id)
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
        if let activeDriver = link?.partyID == partyID ? link?.driver : nil,
           let id = JamLinkID.make(from: participantID) {
            // Delay transport removal slightly so the reliable `.kickMember` packet can retransmit while
            // app-level `kickedSenderIDs` already ignores any incoming events from the kicked peer.
            Task { @MainActor [weak self] in
                try? await Task.sleep(for: .seconds(1))
                guard let self, self.link?.driver === activeDriver else { return }
                activeDriver.remove(id)
            }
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
        guard isHost(of: id), !trimmed.isEmpty,
              parties.contains(where: { $0.id == id }) else { return }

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

    func updateLocalDisplayName(_ newName: String) {
        let cleaned = newName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleaned.isEmpty else { return }
        link?.driver.rename(cleaned)
        if let activePartyID, isHost(of: activePartyID),
           let party = parties.first(where: { $0.id == activePartyID }) {
            startBonjourAdvertising(for: party)
            showToPhonesNearby(party)
        }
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
        publishEvent(evt, in: partyID)
        if !silent {
            AppHaptics.light()
            MediaManager.shared.statusMessage = "Added \"\(entry.title)\" to \(party.name)"
        }

        if existingVID == nil {
            Task {
                if let resolvedVID = await PlaylistURLImporter.findBestYouTubeVideoID(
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
        publishEvent(evt, in: partyID)
        AppHaptics.light()
        MediaManager.shared.statusMessage = "Added \"\(cleanTitle)\" to \(party.name)"

        if effectiveVID == nil {
            Task {
                if let resolvedVID = await PlaylistURLImporter.findBestYouTubeVideoID(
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
                await broadcastHostPlaybackState(for: partyID, force: true)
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
            await broadcastHostPlaybackState(for: partyID, force: true)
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

    private func isPartyStillActive(_ partyID: UUID) -> Bool {
        activePartyID == partyID &&
        parties.first(where: { $0.id == partyID })?.isEnded != true
    }

    func startOrAdvanceFIFOPlayback(
        in partyID: UUID,
        downloader: WebMediaDownloader,
        specificEntry: PartyQueueEntry? = nil
    ) async -> Bool {
        lastFIFOReturnedDueToDebounce = false
        guard let party = parties.first(where: { $0.id == partyID }) else { return false }
        let isKicked = (party.kickedSenderIDs ?? []).contains(deviceSenderID)
        let isMember = isHost(of: partyID)
            || (party.participants?.contains(where: { $0.id == deviceSenderID }) ?? true)
        guard party.isEnded != true, !isKicked, isMember else { return false }
        guard activePartyID == nil || activePartyID == partyID else { return false }

        guard !isAdvancingFIFO else {
            lastFIFOReturnedDueToDebounce = true
            return false
        }
        let now = Date().timeIntervalSince1970
        if specificEntry == nil {
            if let live = party.livePlayback,
               party.nowPlayingEntry != nil,
               live.entryID == party.nowPlayingEntry?.id,
               live.positionSeconds < 1.5,
               (now - live.updatedAt) < 1.0 {
                lastFIFOReturnedDueToDebounce = true
                return false
            }
            if Date().timeIntervalSince(lastFIFOAdvanceAt) < 1.0 {
                lastFIFOReturnedDueToDebounce = true
                return false
            }
        }
        isAdvancingFIFO = true
        lastFIFOAdvanceAt = Date()
        defer { isAdvancingFIFO = false }

        // If a guest with permission taps a specific song or Next while controlling the Jam:
        // update & broadcast so the Host jumps to it too!
        guard let targetEntry = specificEntry ?? party.upNext.first ?? party.nowPlayingEntry else {
            MediaManager.shared.errorMessage = "Jam queue is empty. Add a song first!"
            return false
        }

        activePartyID = partyID
        installJamExternalQueueHandlers(for: partyID)

        startObservingParty(id: partyID)
        // The host's own copy is what everyone is going to hear, so its length and upload go along.
        let ownCopy = isHost(of: partyID) ? matchingLocalItem(for: targetEntry) : nil
        let newState = JamPlaybackState(
            entryID: targetEntry.id,
            title: targetEntry.title,
            artist: targetEntry.artist,
            youtubeVideoID: ownCopy.map { MediaManager.shared.sourceVideoID(for: $0) } ?? targetEntry.youtubeVideoID,
            durationSeconds: ownCopy?.durationSeconds ?? targetEntry.durationSeconds,
            isPlaying: true,
            positionSeconds: 0,
            playbackRate: MediaManager.shared.playbackRate,
            updatedAt: now,
            updatedBy: currentMemberName,
            isOwnFile: isHost(of: partyID) && ownCopy != nil
        )

        if party.upNext.contains(where: { $0.id == targetEntry.id }) || isHost(of: partyID) {
            let startEvt = PartyQueueEventPayload(
                id: UUID(),
                senderID: deviceSenderID,
                senderName: currentMemberName,
                timestamp: now,
                kind: .startPlaybackEntry,
                entry: targetEntry,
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
                entry: targetEntry,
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

        let ok = await loadAndPlayEntryLocally(targetEntry, in: partyID, downloader: downloader,
                                               matching: isHost(of: partyID) ? nil : newState)
        if ok && isHost(of: partyID) && isPartyStillActive(partyID) {
            await broadcastHostPlaybackState(for: partyID, force: true)
        }
        return ok
    }

    private func installJamExternalQueueHandlers(for partyID: UUID) {
        MediaManager.shared.externalQueueNextHandler = { [weak self] _ in
            guard let self,
                  self.activePartyID == partyID,
                  let party = self.parties.first(where: { $0.id == partyID }),
                  party.isEnded != true else {
                return false
            }
            // Next on the lock screen skips for everyone, or does nothing when the host turned that off.
            guard self.canControlPlayback(in: partyID) else { return true }
            // Never fall through into the host's personal library or Discover Queue when the Jam queue runs dry.
            guard !party.upNext.isEmpty else {
                if self.isHost(of: partyID) {
                    MediaManager.shared.pause()
                    Task { @MainActor [weak self] in
                        await self?.broadcastHostPlaybackState(for: partyID, force: true)
                    }
                }
                return true
            }
            Task { @MainActor [weak self] in
                guard let self else { return }
                let started = await self.startOrAdvanceFIFOPlayback(in: partyID, downloader: WebMediaDownloader.shared)
                if !started && !self.lastFIFOReturnedDueToDebounce && self.resolvingEntryID == nil && !MediaManager.shared.isUserPaused {
                    MediaManager.shared.pause()
                }
            }
            return true
        }
        MediaManager.shared.externalQueuePreviousHandler = { [weak self] in
            guard let self, self.activePartyID == partyID else { return false }
            Task { @MainActor [weak self] in await self?.seekJam(to: 0, in: partyID) }
            return true
        }
        MediaManager.shared.isPlayingJam = true
    }

    private enum SongSource {
        case friend(JamIncomingSong)
        case internet(YouTubeResolvedResult)
    }

    /// Starts a song on this phone. `state` is what the host plays, so that a guest gets the very same recording.
    /// Nothing is saved: a song this phone doesn't have plays while it's still arriving.
    private func loadAndPlayEntryLocally(
        _ targetEntry: PartyQueueEntry,
        in partyID: UUID,
        downloader: WebMediaDownloader,
        matching state: JamPlaybackState? = nil
    ) async -> Bool {
        guard isPartyStillActive(partyID) else { return false }
        partyPlayGeneration &+= 1
        let gen = partyPlayGeneration
        let startIntentGen = MediaManager.shared.playbackIntentGeneration
        func isStillValidLoad() -> Bool {
            partyPlayGeneration == gen &&
            !Task.isCancelled &&
            isPartyStillActive(partyID) &&
            MediaManager.shared.playbackIntentGeneration == startIntentGen
        }
        if let friendSongID, friendSongID != targetEntry.id { dropFriendSong() }

        let anyCopy = matchingLocalItem(for: targetEntry)
        if let anyCopy, state.map({ isSameRecording(anyCopy, entry: targetEntry, state: $0) }) ?? true {
            return playSavedCopy(anyCopy, of: targetEntry, in: partyID)
        }

        resolvingEntryID = targetEntry.id
        defer {
            if resolvingEntryID == targetEntry.id, partyPlayGeneration == gen {
                resolvingEntryID = nil
            }
        }

        var videoID = targetEntry.youtubeVideoID
        let safeExpectedDur = TrendingArtistsService.trustworthyExpectedTrackDuration(targetEntry.durationSeconds)
        let hostHasFile = state?.isOwnFile == true
        if (videoID ?? "").isEmpty, !hostHasFile {
            videoID = await findVideoID(of: targetEntry, in: partyID)
            guard isStillValidLoad() else { return false }
        }
        if let vid = videoID, !vid.isEmpty,
           let localByVID = MediaManager.shared.existingMediaItem(forVideoID: vid),
           state.map({ isSameRecording(localByVID, entry: targetEntry, state: $0) }) ?? true {
            return playSavedCopy(localByVID, of: targetEntry, in: partyID)
        }

        // A friend on the same Wi-Fi is quicker than the internet, unless the song's opening is ready already.
        // Whoever answers first wins.
        let song = videoID.flatMap { $0.isEmpty ? nil : JamSongs.Song(videoID: $0, title: targetEntry.title, artist: targetEntry.artist, duration: safeExpectedDur) }
        let driver = link?.partyID == partyID ? link?.driver : nil
        let isReady = song.map { songs.isReady($0.videoID) } ?? false
        var searches: [@MainActor () async -> SongSource?] = []
        if let song {
            searches.append { [songs] in
                guard let result = await songs.streams(for: song), !JamSongs.playable(result).isEmpty else { return nil }
                // The upload isn't what the host is listening to, so ask for the host's own file instead.
                if hostHasFile, let theirs = state?.durationSeconds, let found = result.durationSeconds,
                   theirs > 10, found > 10, abs(theirs - found) > 1.5 { return nil }
                return .internet(result)
            }
        }
        if let driver, !isReady {
            searches.append { await driver.song(targetEntry.id, onlyIfQuick: true).map(SongSource.friend) }
        }
        var source = await FirstFound<SongSource>().of(searches)
        guard isStillValidLoad() else {
            driver?.stopSong(targetEntry.id)
            return false
        }
        if source == nil, let driver {
            source = await driver.song(targetEntry.id, onlyIfQuick: false).map(SongSource.friend)
            guard isStillValidLoad() else {
                driver.stopSong(targetEntry.id)
                return false
            }
        }
        // Another recording of the song still beats silence.
        if source == nil, let anyCopy { return playSavedCopy(anyCopy, of: targetEntry, in: partyID) }
        if source == nil, let song, let result = await songs.streams(for: song) { source = .internet(result) }
        guard isStillValidLoad() else { return false }
        guard let source else {
            MediaManager.shared.errorMessage = "Could not load \"\(targetEntry.title)\"."
            return false
        }

        var candidates: [RemoteStreamCandidate]
        var author = targetEntry.artist
        var length = safeExpectedDur
        let isFriendSource: Bool
        switch source {
        case .friend(let incoming):
            isFriendSource = true
            LocalMediaCacheProxy.shared.start()
            JamSongServer.add(incoming)
            friendSongID = incoming.id
            candidates = [RemoteStreamCandidate(url: incoming.url, headers: nil, isVideo: false)]
            if let theirs = state?.durationSeconds, theirs > 10 { length = theirs }
        case .internet(let result):
            isFriendSource = false
            driver?.stopSong(targetEntry.id)
            let streams = JamSongs.playable(result)
            candidates = Self.candidates(from: streams)
            if author.isEmpty { author = result.author ?? "" }
            if let found = result.durationSeconds, found > 10 { length = found }
            if autoSavePartyTracks, let first = streams.first {
                // Saving comes second. The song plays right away either way.
                Task { await self.save(first, others: Array(streams.dropFirst()), of: targetEntry, videoID: videoID, downloader: downloader) }
            }
        }
        guard let primary = candidates.first else { return false }

        startsJamSong(targetEntry, in: partyID)
        let retryResolve: (@MainActor () async -> [RemoteStreamCandidate]?)?
        if isFriendSource {
            retryResolve = nil
        } else {
            retryResolve = { [songs] in
                guard let song, let page = URL(string: "https://www.youtube.com/watch?v=\(song.videoID)") else { return nil }
                songs.forget(song.videoID)
                guard let fresh = await YouTubeStreamResolver.resolveStreamsWithUnrestrictedFallback(
                    for: page,
                    videoID: song.videoID,
                    titleHint: song.title,
                    authorHint: song.artist,
                    durationHint: length,
                    bypassCache: true,
                    interactiveFast: true,
                    preferAudio: true,
                    preferAlternateClients: true
                ) else { return nil }
                return Self.candidates(from: JamSongs.playable(fresh))
            }
        }
        var startedStreamGen: UInt64?
        MediaManager.shared.playRemoteStream(
            url: primary.url,
            title: targetEntry.title,
            artist: author,
            headers: primary.headers,
            isVideo: primary.isVideo,
            keepExternalQueue: true,
            sourceVideoID: videoID,
            artworkURL: targetEntry.artworkURLString.flatMap(URL.init(string:))
                ?? videoID.flatMap { URL(string: "https://i.ytimg.com/vi/\($0)/hqdefault.jpg") },
            durationSeconds: length,
            fallbackCandidates: Array(candidates.dropFirst()),
            onRetryResolve: retryResolve,
            onTerminalFailure: { [weak self] in
                guard let self,
                      !MediaManager.shared.isUserPaused,
                      self.partyPlayGeneration == gen,
                      (startedStreamGen == nil || MediaManager.shared.playbackIntentGeneration == startedStreamGen),
                      self.activePartyID == partyID,
                      let party = self.parties.first(where: { $0.id == partyID }),
                      party.isEnded != true else {
                    return false
                }
                // A guest whose song won't load tries again with the host's next message, a few seconds later, instead
                // of skipping it for everybody — even when `upNext` is empty.
                guard self.isHost(of: partyID) else {
                    self.lastGuestSyncedTrackID = nil
                    self.dropFriendSong()
                    return true
                }
                guard !party.upNext.isEmpty else {
                    return false
                }
                let failureGen = MediaManager.shared.playbackIntentGeneration
                Task { @MainActor [weak self] in
                    guard !Task.isCancelled,
                          let self,
                          self.partyPlayGeneration == gen,
                          self.activePartyID == partyID,
                          MediaManager.shared.playbackIntentGeneration == failureGen,
                          !MediaManager.shared.isUserPaused else { return }
                    _ = await self.startOrAdvanceFIFOPlayback(in: partyID, downloader: WebMediaDownloader.shared)
                }
                return true
            },
            initialSeekTime: startPosition(of: targetEntry.id, in: partyID)
        )
        startedStreamGen = MediaManager.shared.playbackIntentGeneration
        return true
    }

    private static func candidates(from streams: [DetectedBrowserMedia]) -> [RemoteStreamCandidate] {
        streams.map {
            RemoteStreamCandidate(url: $0.url, headers: $0.customHeaders,
                                  isVideo: DiscoverQueueService.candidateIsVideo($0, preferVideo: false))
        }
    }

    private func playSavedCopy(_ item: MediaItem, of entry: PartyQueueEntry, in partyID: UUID) -> Bool {
        if resolvingEntryID != nil { resolvingEntryID = nil }
        startsJamSong(entry, in: partyID)
        jamCopyPath = item.relativePath
        let started = MediaManager.shared.play(item, inPlaylist: nil, keepExternalQueue: true)
        let position = startPosition(of: entry.id, in: partyID)
        if started && position > 0.5 {
            MediaManager.shared.seek(to: position, resumeAfterSeek: true, exact: true)
        }
        return started
    }

    private func startsJamSong(_ entry: PartyQueueEntry, in partyID: UUID) {
        lastGuestSyncedTrackID = entry.id
        jamCopyPath = nil
        sync.reset()
        MediaManager.shared.setPace(1)
        installJamExternalQueueHandlers(for: partyID)
    }

    /// Where the host is in the song by now. Finding a song takes a moment, so this is asked right before it starts.
    private func startPosition(of entryID: UUID, in partyID: UUID) -> Double {
        guard !isHost(of: partyID), let state = parties.first(where: { $0.id == partyID })?.livePlayback,
              state.entryID == entryID else { return 0 }
        if let now = state.measuredPosition(at: JamClock.now) { return now + 0.15 }
        // The host is still loading it too.
        return state.positionSeconds > 1.5 ? state.positionSeconds : 0
    }

    private func dropFriendSong() {
        guard let id = friendSongID else { return }
        friendSongID = nil
        link?.driver.stopSong(id)
        JamSongServer.remove(id)
    }

    /// The upload a song without one stands for. Everyone gets told, so all phones play the same one.
    private func findVideoID(of entry: PartyQueueEntry, in partyID: UUID) async -> String? {
        let videoID = await PlaylistURLImporter.findBestYouTubeVideoID(
            title: entry.title,
            artist: entry.artist,
            expectedDurationSeconds: TrendingArtistsService.trustworthyExpectedTrackDuration(entry.durationSeconds)
        )
        guard let videoID, !videoID.isEmpty else { return nil }
        // Somebody else was quicker.
        if let party = parties.first(where: { $0.id == partyID }),
           let known = ([party.nowPlayingEntry] + party.upNext).compactMap({ $0 }).first(where: { $0.id == entry.id })?.youtubeVideoID,
           !known.isEmpty { return known }
        let event = PartyQueueEventPayload(
            id: UUID(),
            senderID: deviceSenderID,
            senderName: currentMemberName,
            timestamp: Date().timeIntervalSince1970,
            kind: .updateEntryVideoID,
            entryID: entry.id,
            youtubeVideoID: videoID
        )
        applyEvent(event, serverTime: nil, toPartyID: partyID)
        if parties.contains(where: { $0.id == partyID }) { publishEvent(event, in: partyID) }
        return videoID
    }

    // MARK: - Saving a song somebody liked

    /// Saves one song of a Jam to the library. Playing it never does.
    func saveSong(_ entry: PartyQueueEntry, downloader: WebMediaDownloader) async -> Bool {
        if matchingLocalItem(for: entry) != nil { return true }
        savingEntryIDs.insert(entry.id)
        defer { savingEntryIDs.remove(entry.id) }
        var videoID = entry.youtubeVideoID
        if (videoID ?? "").isEmpty {
            videoID = await PlaylistURLImporter.findBestYouTubeVideoID(
                title: entry.title, artist: entry.artist,
                expectedDurationSeconds: TrendingArtistsService.trustworthyExpectedTrackDuration(entry.durationSeconds))
        }
        guard let videoID, let result = await songs.streams(for: .init(
            videoID: videoID, title: entry.title, artist: entry.artist,
            duration: TrendingArtistsService.trustworthyExpectedTrackDuration(entry.durationSeconds))),
            case let streams = JamSongs.playable(result), let first = streams.first else {
            MediaManager.shared.errorMessage = "Could not save \"\(entry.title)\"."
            return false
        }
        let isSaved = await save(first, others: Array(streams.dropFirst()), of: entry, videoID: videoID, downloader: downloader)
        if isSaved {
            MediaManager.shared.statusMessage = "Saved \"\(entry.title)\""
        } else {
            MediaManager.shared.errorMessage = "Could not save \"\(entry.title)\"."
        }
        return isSaved
    }

    @discardableResult
    private func save(_ stream: DetectedBrowserMedia, others: [DetectedBrowserMedia], of entry: PartyQueueEntry,
                      videoID: String?, downloader: WebMediaDownloader) async -> Bool {
        guard !downloader.isDownloadAlreadyActive(url: stream.url, videoID: videoID, title: entry.title) else { return true }
        let media = DetectedBrowserMedia(
            url: stream.url,
            pairedAudioURL: stream.pairedAudioURL,
            isHLS: stream.isHLS,
            isAudio: stream.isAudio,
            title: entry.title,
            author: entry.artist.isEmpty ? stream.author : entry.artist,
            qualityLabel: stream.qualityLabel,
            referer: stream.referer,
            customHeaders: stream.customHeaders,
            durationSeconds: stream.durationSeconds ?? entry.durationSeconds,
            isActivelyPlaying: true
        )
        return await downloader.downloadGroupTrackOffline(
            media,
            fallbackStreams: others,
            sourceVideoID: videoID,
            preferAudioOnly: AppSettings.shouldCacheAudioOnly(isOnCellular: NetworkStatus.shared.isOnCellular),
            isVerifiedCatalogMetadata: !entry.artist.isEmpty
        ) != nil
    }

    // MARK: - Getting the queue ready

    /// Keeps the openings of the next songs in memory so that a skip plays at once, and lists the songs this phone can
    /// pass on. Runs only when the queue really changed.
    private func queueChanged(in partyID: UUID) {
        guard activePartyID == partyID, link?.partyID == partyID,
              let party = parties.first(where: { $0.id == partyID }), party.isEnded != true else { return }
        let queue = [party.nowPlayingEntry].compactMap { $0 } + party.upNext
        let signature = queue.map { "\($0.id)\($0.youtubeVideoID ?? "")" }
        guard signature != lastPreparedQueue else { return }
        lastPreparedQueue = signature
        let isHost = isHost(of: partyID)

        var saved: [UUID: JamSongShare.Saved] = [:]
        var missing: [PartyQueueEntry] = []
        for entry in queue.prefix(JamSongs.songsReady + 1) {
            guard let item = matchingLocalItem(for: entry), !item.isVideo else {
                if entry.id != party.nowPlayingEntry?.id { missing.append(entry) }
                continue
            }
            // The host's copy is what everyone listens to. Anyone else's only counts when it's the same recording.
            if isHost || Self.isSameRecording(videoID: MediaManager.shared.sourceVideoID(for: item), duration: item.durationSeconds,
                                              asVideoID: entry.youtubeVideoID, duration: entry.durationSeconds) {
                let size = (try? item.fileURL.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
                saved[entry.id] = .init(url: item.fileURL, size: size, fileExtension: item.fileURL.pathExtension.lowercased())
            }
        }
        shelf.set(saved)

        guard listenOnThisDevice || isHost else { return }
        songs.prepare(missing.compactMap { entry in
            guard let id = entry.youtubeVideoID, !id.isEmpty else { return nil }
            return .init(videoID: id, title: entry.title, artist: entry.artist,
                         duration: TrendingArtistsService.trustworthyExpectedTrackDuration(entry.durationSeconds))
        })
        // One phone looks up the uploads ahead of time, for the whole Jam.
        guard isHost, lookupTask == nil,
              let next = missing.first(where: { ($0.youtubeVideoID ?? "").isEmpty && !lookedUp.contains($0.id) }) else { return }
        lookedUp.insert(next.id)
        lookupTask = Task { [weak self] in
            _ = await self?.findVideoID(of: next, in: partyID)
            self?.lookupTask = nil
            self?.lastPreparedQueue = nil
            self?.queueChanged(in: partyID)
        }
    }

    // MARK: - The same recording for everyone

    /// Two uploads of a song can have different openings, which would put the phones out of step for the whole song.
    nonisolated static func isSameRecording(videoID: String?, duration: Double?, asVideoID other: String?, duration otherDuration: Double?) -> Bool {
        let gap: Double? = if let duration, let otherDuration, duration > 10, otherDuration > 10 { abs(duration - otherDuration) } else { nil }
        if let videoID, !videoID.isEmpty, videoID == other { return (gap ?? 0) <= 1.5 }
        return gap.map { $0 <= 0.5 } ?? false
    }

    private func isSameRecording(_ item: MediaItem, entry: PartyQueueEntry, state: JamPlaybackState) -> Bool {
        // Until the host's own length is known, there's only the catalog's, which is often rounded.
        Self.isSameRecording(videoID: MediaManager.shared.sourceVideoID(for: item), duration: item.durationSeconds,
                             asVideoID: state.youtubeVideoID ?? entry.youtubeVideoID,
                             duration: state.durationSeconds ?? entry.durationSeconds)
    }

    /// The host turned out to play another recording than this phone does.
    private func playsAnotherRecording(than state: JamPlaybackState) -> Bool {
        let media = MediaManager.shared
        guard state.measuredAt != nil, media.isPlaying, state.entryID != recordingCheckedEntryID, media.duration > 10,
              let theirs = state.durationSeconds, theirs > 10 else { return false }
        return abs(media.duration - theirs) > 1.5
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
                guard let self, self.activePartyID == partyID, self.isHost(of: partyID) else { break }
                await self.broadcastHostPlaybackState(for: partyID)
                // A song that just started: the others want to know the exact moment it's heard.
                let isStarting = MediaManager.shared.isPlaying && MediaManager.shared.audibleTime() == nil
                    || self.resolvingEntryID != nil
                try? await Task.sleep(for: .seconds(isStarting ? 0.2 : 1))
            }
        }
    }

    func broadcastHostPlaybackState(for partyID: UUID, force: Bool = false) async {
        guard isHost(of: partyID), let idx = parties.firstIndex(where: { $0.id == partyID }) else { return }
        // While the next song is loading, the player still holds the last one.
        guard resolvingEntryID == nil, let item = MediaManager.shared.currentItem else { return }

        let now = Date().timeIntervalSince1970
        let existingEntry = parties[idx].nowPlayingEntry
        let entryID: UUID
        // A saved copy may be titled a little differently and still be the Jam's song.
        let isJamSong = item.relativePath == jamCopyPath && existingEntry?.id == lastGuestSyncedTrackID
        let existingNorm = existingEntry.map { normalizedComparable(MediaManager.stripYouTubeTagNoise(from: $0.title)) } ?? ""
        let itemNorm = normalizedComparable(MediaManager.stripYouTubeTagNoise(from: item.displayTitle))
        if let existingEntry, isJamSong || (!existingNorm.isEmpty && existingNorm == itemNorm) {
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

        let heard = MediaManager.shared.audibleTime()
        let state = JamPlaybackState(
            entryID: entryID,
            title: parties[idx].nowPlayingEntry?.title ?? item.displayTitle,
            artist: parties[idx].nowPlayingEntry?.artist ?? (item.artist ?? "").trimmingCharacters(in: .whitespacesAndNewlines),
            youtubeVideoID: MediaManager.shared.sourceVideoID(for: item),
            durationSeconds: MediaManager.shared.duration > 0 ? MediaManager.shared.duration : item.durationSeconds,
            isPlaying: MediaManager.shared.isPlaying,
            positionSeconds: heard ?? MediaManager.shared.currentTime,
            playbackRate: MediaManager.shared.playbackRate,
            updatedAt: now,
            updatedBy: currentMemberName,
            measuredAt: heard == nil ? nil : JamClock.now,
            isOwnFile: !item.relativePath.hasPrefix("__remote__/")
        )

        // Only when something changed, or every few seconds for whoever missed the last one.
        let prev = parties[idx].livePlayback
        let changed = prev?.entryID != state.entryID || prev?.isPlaying != state.isPlaying
        guard force || Self.isWorthSending(state, after: prev) else { return }

        parties[idx].livePlayback = state
        if changed { saveParties() }

        let evt = PartyQueueEventPayload(
            id: UUID(),
            senderID: deviceSenderID,
            senderName: currentMemberName,
            timestamp: now,
            kind: .playbackSync,
            nowPlayingEntry: parties[idx].nowPlayingEntry,
            playbackState: state
        )
        publishEvent(evt, in: partyID, wakes: changed)
    }

    nonisolated static func isWorthSending(_ state: JamPlaybackState, after last: JamPlaybackState?) -> Bool {
        guard let last, last.entryID == state.entryID, last.isPlaying == state.isPlaying, last.playbackRate == state.playbackRate,
              state.updatedAt - last.updatedAt < 4 else { return true }
        if let measuredAt = state.measuredAt {
            guard let expected = last.measuredPosition(at: measuredAt) else { return true }
            return abs(expected - state.positionSeconds) > 0.06
        }
        return abs(last.estimatedPosition(at: Date(timeIntervalSince1970: state.updatedAt)) - state.positionSeconds) > 2.2
    }

    /// Once a second, a guest's phone checks that it's on the same moment as the host's and corrects itself.
    private func keepInStep(in partyID: UUID) {
        guard activePartyID == partyID, !isHost(of: partyID), listenOnThisDevice else { return }
        let media = MediaManager.shared
        guard resolvingEntryID == nil, media.isPlayingJam,
              let state = parties.first(where: { $0.id == partyID })?.livePlayback, state.entryID == lastGuestSyncedTrackID,
              let measuredAt = state.measuredAt, let own = media.audibleTime() else {
            sync.reset()
            media.setPace(1)
            return
        }
        let now = JamClock.now
        // Nothing heard from the host for a while. It just plays on, at normal speed.
        guard now - measuredAt < 15, let host = state.measuredPosition(at: now),
              media.duration <= 0 || host < media.duration - 4 else {
            media.setPace(1)
            return
        }
        switch sync.step(gap: own - host, now: now) {
        case .hold: break
        case .pace(let pace):
            media.setPace(pace * Double(max(0.25, state.playbackRate) / max(0.25, media.playbackRate)))
        case .jump(let lead):
            media.setPace(1)
            media.seek(to: host + lead, resumeAfterSeek: true, exact: true)
        }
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

    /// Forces a guest phone to re-align with whatever the host is playing right now, even when guest controls are off.
    func syncGuestToHost(in partyID: UUID) async {
        guard !isHost(of: partyID), let party = parties.first(where: { $0.id == partyID }), party.isEnded != true else { return }
        activePartyID = partyID
        lastGuestSyncedSignature = nil
        lastGuestSyncedTrackID = nil
        guestLoadRetryCountByEntry.removeAll()
        if let state = party.livePlayback {
            await applyRemotePlaybackToGuestDevice(state, in: party)
        } else {
            await refreshParty(id: partyID)
        }
    }

    private func applyRemotePlaybackToGuestDevice(_ state: JamPlaybackState, in party: PartyQueueSession, serverTime: TimeInterval? = nil) async {
        guard !isHost(of: party.id), listenOnThisDevice, party.isEnded != true else { return }
        // Never steal audio while the guest is using Siri, on a phone call, or interrupted by another app.
        guard !MediaManager.shared.isAudioSessionInterrupted else { return }

        let sig = "\(state.entryID?.uuidString ?? state.title)|\(state.isPlaying)|\(state.updatedAt)"
        if sig == lastGuestSyncedSignature { return }
        lastGuestSyncedSignature = sig

        // Compensate host/guest clock skew when a shared timestamp is available.
        let skewOffset: TimeInterval = {
            guard let serverTime else { return 0 }
            let delta = serverTime - state.updatedAt
            return abs(delta) < 120 ? delta : 0
        }()
        let nowTS = Date().timeIntervalSince1970
        let isStaleState = (nowTS - state.updatedAt) > 15.0
        let effectiveIsPlaying = state.isPlaying && !isStaleState
        let elapsedSinceUpdate = max(0, nowTS - (state.updatedAt + skewOffset))
        let rawDesired = effectiveIsPlaying
            ? (state.positionSeconds + elapsedSinceUpdate * Double(max(0.25, state.playbackRate)))
            : state.positionSeconds
        let desiredPos = state.durationSeconds.map { min(rawDesired, max(0, $0 - 4.0)) } ?? rawDesired

        let isSameTrack: Bool = {
            guard MediaManager.shared.isPlayingJam, let cur = MediaManager.shared.currentItem else { return false }
            if let eid = state.entryID, eid == lastGuestSyncedTrackID {
                return true
            }
            if state.entryID == nil {
                let curNorm = normalizedComparable(cur.displayTitle)
                let stateNorm = normalizedComparable(state.title)
                if !curNorm.isEmpty && curNorm == stateNorm {
                    return true
                }
            }
            return false
        }()

        let prevHostPlaying = lastGuestHostWasPlaying
        lastGuestHostWasPlaying = effectiveIsPlaying

        let isOtherRecording = isSameTrack && playsAnotherRecording(than: state)
        if isOtherRecording { recordingCheckedEntryID = state.entryID }
        if !isSameTrack || isOtherRecording {
            // Respect guest's local pause if host is also paused; otherwise load new track seeking once ready.
            // Only reuse `party.nowPlayingEntry` when its ID matches `state.entryID` so stale metadata never wins.
            let entry: PartyQueueEntry = {
                if var existing = party.nowPlayingEntry,
                   let stateEntryID = state.entryID,
                   existing.id == stateEntryID {
                    existing.youtubeVideoID = state.youtubeVideoID ?? existing.youtubeVideoID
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
            let attempts = guestLoadRetryCountByEntry[entry.id] ?? 0
            if attempts >= 3 { return }
            let ok = await loadAndPlayEntryLocally(
                entry,
                in: party.id,
                downloader: WebMediaDownloader.shared,
                matching: state
            )
            guard !Task.isCancelled, isPartyStillActive(party.id) else { return }
            if ok {
                guestLoadRetryCountByEntry[entry.id] = 0
                offlineFallbackConsumedIDs.removeAll()
            } else {
                guestLoadRetryCountByEntry[entry.id] = attempts + 1
            }
            // The host may have paused or gone on while this was loading.
            let latest = parties.first(where: { $0.id == party.id })?.livePlayback
            if ok, latest?.entryID == entry.id, (latest?.isPlaying == false || isStaleState) {
                MediaManager.shared.pause()
            }
            return
        }

        // Only auto-resume guest when host transitions paused -> playing (never override a guest's local pause every 4s!).
        if effectiveIsPlaying && !MediaManager.shared.isPlaying {
            if !MediaManager.shared.isUserPaused || prevHostPlaying == false {
                MediaManager.shared.resume()
            }
        } else if !effectiveIsPlaying && MediaManager.shared.isPlaying {
            MediaManager.shared.pause()
        }

        let localPos = MediaManager.shared.currentTime
        if !effectiveIsPlaying, abs(localPos - desiredPos) > 0.1 {
            // Everyone waits on the same spot, so they carry on together.
            MediaManager.shared.seek(to: desiredPos, exact: true)
        }
        // With an exact time from the host, `keepInStep` does this far more precisely.
        if state.measuredAt == nil, effectiveIsPlaying && MediaManager.shared.isPlaying && abs(localPos - desiredPos) > 3.5 {
            MediaManager.shared.seek(to: desiredPos)
        }
    }

    // MARK: - Nearby Wi-Fi Jam Discovery (Bonjour _musejrm-jam._tcp)

    func startBonjourDiscovery() {
        bonjourDiscoveryRefCount += 1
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
        bonjourDiscoveryRefCount = max(0, bonjourDiscoveryRefCount - 1)
        guard bonjourDiscoveryRefCount == 0 else { return }
        bonjourBrowser?.cancel()
        bonjourBrowser = nil
        wifiJams = []
        bluetoothJams = []
        bluetoothGuest?.setBrowsing(false)
    }

    private func startBonjourAdvertising(for party: PartyQueueSession) {
        stopBonjourAdvertising()
        let params = NWParameters.tcp
        params.includePeerToPeer = true
        guard let listener = try? NWListener(using: params) else { return }
        var txt = NWTXTRecord()
        txt["code"] = party.code
        txt["name"] = String(party.name.prefix(32))
        txt["host"] = String(currentMemberName.prefix(24))
        if link?.partyID == party.id, var invite = link?.driver.invite(isReply: false), !invite.endpoints.isEmpty {
            // Keep TXT record compact (< 255 bytes per DNS-SD value) so Bonjour never truncates or rejects it.
            invite.others = []
            invite.endpoints = Array(invite.endpoints.prefix(3))
            let encoded = invite.encoded
            if encoded.utf8.count <= 220 {
                txt["link"] = encoded
            }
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
        let card = JamBeacon(code: party.code, name: party.name, host: currentMemberName,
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
        guard MediaManager.shared.isPlayingJam,
              activePartyID == partyID, !isHost(of: partyID), listenOnThisDevice,
              let party = parties.first(where: { $0.id == partyID }), party.isEnded != true else { return false }
        let endedID = lastGuestSyncedTrackID
        waitingForSongSince = .now
        isWaitingForSong = true
        BackgroundWorkCoordinator.shared.refreshBackgroundState()
        Task { [weak self] in
            for _ in 0..<40 {
                try? await Task.sleep(for: .seconds(0.5))
                guard let self, self.isPartyStillActive(partyID), self.lastGuestSyncedTrackID == endedID,
                      self.resolvingEntryID == nil else { return }
            }
            guard let self, self.isPartyStillActive(partyID), !self.reachesHost(of: partyID), !MediaManager.shared.isPlaying else { return }
            if let endedID { self.offlineFallbackConsumedIDs.insert(endedID) }
            guard let next = self.parties.first(where: { $0.id == partyID })?.upNext
                .first(where: { !self.offlineFallbackConsumedIDs.contains($0.id) }) else { return }
            self.offlineFallbackConsumedIDs.insert(next.id)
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

    func stopObservingParty(immediately: Bool = false) {
        participantHeartbeatTask?.cancel()
        participantHeartbeatTask = nil
        guestSyncTask?.cancel()
        guestSyncTask = nil
        syncTask?.cancel()
        syncTask = nil
        sync.reset()
        MediaManager.shared.setPace(1)
        songs.stop()
        shelf.set([:])
        lastPreparedQueue = nil
        if activePartyID == nil {
            hostSyncLoopTask?.cancel()
            hostSyncLoopTask = nil
        }
        if let driver = link?.driver {
            driver.stop(immediately: immediately)
            let host = bluetoothHost, guest = bluetoothGuest
            if immediately {
                host?.stop()
                guest?.leave(driver)
            } else {
                // The goodbye goes out over Bluetooth too.
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) {
                    host?.stop()
                    guest?.leave(driver)
                }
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
        BackgroundWorkCoordinator.shared.refreshBackgroundState()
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
        rejoinLastJam()
        checkWakefulness()
        link?.driver.nudge()
        bluetoothGuest?.lookAgain()
    }

    /// Immediately re-evaluates background wakefulness when the app leaves the screen so sockets stay alive cleanly.
    func appDidEnterBackground() {
        checkWakefulness()
    }

    /// iOS closed the app in the middle of a Jam: opening it again soon after goes right back in.
    private func rejoinLastJam() {
        guard !hasLookedForLastJam else { return }
        hasLookedForLastJam = true
        guard activePartyID == nil, link == nil, !MediaManager.shared.isPlaying,
              let last = UserDefaults.standard.dictionary(forKey: Self.lastJamKey),
              let id = (last["id"] as? String).flatMap(UUID.init(uuidString:)), let at = last["at"] as? TimeInterval,
              Self.shouldRejoin(lastSeen: at, now: Date().timeIntervalSince1970),
              let party = parties.first(where: { $0.id == id && $0.isEnded != true }) else { return }
        activePartyID = id
        if isHost(of: id) {
            installJamExternalQueueHandlers(for: id)
        } else {
            // Brief LAN/Bluetooth scan helps guests rediscover the host's current address after app restart.
            startBonjourDiscovery()
            Task { @MainActor [weak self] in
                try? await Task.sleep(for: .seconds(8))
                guard let self else { return }
                if let nearby = self.nearbyJams.first(where: { GroupPlaylistService.normalizeCode($0.code) == GroupPlaylistService.normalizeCode(party.code) }),
                   let linkStr = nearby.link,
                   let invite = JamInvite(encoded: linkStr),
                   self.link?.partyID == id {
                    self.link?.driver.add(invite)
                }
                self.stopBonjourDiscovery()
            }
        }
        startObservingParty(id: id)
    }

    /// Half an hour later nobody expects the music to start by itself.
    nonisolated static func shouldRejoin(lastSeen: TimeInterval, now: TimeInterval) -> Bool {
        (0..<1800).contains(now - lastSeen)
    }

    private func startLink(for party: PartyQueueSession) {
        guard link?.partyID != party.id else { return }
        var party = party
        if party.linkKey == nil, isHost(of: party.id) {
            party.linkKey = JamSealer.newKey()
            setLinkKey(party.linkKey!, partyID: party.id)
        }
        guard let key = party.linkKey, let selfID = JamLinkID.make(from: deviceSenderID) else { return }
        stopObservingParty(immediately: true)

        let driver = JamLinkDriver(
            key: key,
            selfID: selfID,
            name: currentMemberName,
            isHost: isHost(of: party.id),
            sealer: JamSealer(key: key)
        )
        let partyID = party.id
        // The main queue keeps messages in the order they came; ignore callbacks from any superseded driver.
        driver.onMessage = { [weak self, weak driver] body in
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard let self, let driver, self.link?.driver === driver else { return }
                    self.received(body, partyID: partyID)
                }
            }
        }
        driver.onLive = driver.onMessage
        driver.onPeersChanged = { [weak self, weak driver] peers in
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard let self, let driver, self.link?.driver === driver else { return }
                    self.peersChanged(peers, partyID: partyID)
                }
            }
        }
        driver.onAddressesChanged = { [weak self, weak driver] in
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard let self, let driver, self.link?.driver === driver else { return }
                    self.addressesChanged(partyID: partyID)
                }
            }
        }
        link = (partyID, driver)
        liveConnectedPartyID = isHost(of: partyID) ? partyID : nil
        driver.shareSongs { [shelf] in shelf.song($0) }
        driver.start(network: linkNetwork, port: Self.jamPort)
        // Re-seed persisted invite endpoints and ban list so restarts reconnect and kicked peers stay blocked.
        if let savedInviteStr = party.lastKnownInvite, let savedInvite = JamInvite(encoded: savedInviteStr) {
            driver.add(savedInvite)
        }
        for kicked in party.kickedSenderIDs ?? [] {
            if let peerID = JamLinkID.make(from: kicked) {
                driver.remove(peerID)
            }
        }
        watchNetwork()
        lastPreparedQueue = nil
        queueChanged(in: partyID)
        syncTask = Task { [weak self] in
            while !Task.isCancelled {
                self?.keepInStep(in: partyID)
                try? await Task.sleep(for: .seconds(1))
            }
        }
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
                self.linkNetwork.pathGeneration &+= 1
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

    /// Picked once per phone, so that a link still works after the app was closed and opened again.
    private static var jamPort: UInt16 {
        let key = "musicplayer.party.port"
        if let saved = UInt16(exactly: UserDefaults.standard.integer(forKey: key)), saved >= 49152 { return saved }
        let port = UInt16.random(in: 49152...65000)
        UserDefaults.standard.set(Int(port), forKey: key)
        return port
    }

    private func linkNetworkChanged() {
        // Keep the cellular socket open even after Wi-Fi drops so the active cellular NAT mapping is never torn down mid-handoff.
        linkNetwork.mobileInterface = mobileInterface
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
        let ahead = link?.driver.hostClockOffset()
        if let hostID = parties.first(where: { $0.id == partyID })?.hostSenderID, event.senderID == hostID, let ahead {
            event.timestamp -= ahead
            event.playbackState?.updatedAt -= ahead
            if let measuredAt = event.playbackState?.measuredAt { event.playbackState?.measuredAt = measuredAt - ahead }
        } else {
            event.playbackState?.measuredAt = nil
        }
        applyEvent(event, serverTime: nil, toPartyID: partyID, isLiveDelivery: true)

        if event.kind == .joinPresence, event.needsSnapshot == true, answersSnapshot(for: event.senderID, partyID: partyID) {
            sendSnapshot(partyID, forRequester: event.senderID)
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

    private func sendSnapshot(_ partyID: UUID, forRequester requesterID: String? = nil) {
        guard let party = parties.first(where: { $0.id == partyID }),
              !party.upNext.isEmpty || party.nowPlayingEntry != nil || party.livePlayback != nil || isHost(of: partyID) else { return }
        let requesterKey = requesterID ?? "__broadcast__"
        let cooldown: TimeInterval = requesterID == nil ? 4.0 : 2.5
        let now = Date()
        let lastSent = lastSnapshotBroadcastByParty[partyID]?[requesterKey] ?? .distantPast
        guard now.timeIntervalSince(lastSent) > cooldown else { return }
        var perRequester = lastSnapshotBroadcastByParty[partyID] ?? [:]
        if perRequester.count > 32 {
            perRequester = perRequester.filter { now.timeIntervalSince($0.value) < 60 }
        }
        perRequester[requesterKey] = now
        lastSnapshotBroadcastByParty[partyID] = perRequester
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
                playbackState: party.livePlayback,
                kickedSenderIDs: party.kickedSenderIDs
            ),
            in: partyID
        )
    }

    func askForSnapshot(_ partyID: UUID) {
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
        if activePartyID == partyID, !here.isEmpty {
            UserDefaults.standard.set(["id": partyID.uuidString, "at": now], forKey: Self.lastJamKey)
        }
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

    private func publishEvent(_ event: PartyQueueEventPayload, in partyID: UUID, wakes: Bool = false) {
        guard let body = try? JSONEncoder().encode(event) else { return }
        #if DEBUG
        onPublishForTesting?(body, partyID)
        #endif
        if link == nil { startObservingParty(id: partyID) }
        guard let link, link.partyID == partyID else { return }
        // The playing position goes out every few seconds and only the newest matters. Everything else must arrive.
        if event.kind == .playbackSync {
            if body.count <= JamLinkCore.chunk {
                link.driver.publishLive(body, wakes: wakes)
                return
            }
            var short = event
            short.nowPlayingEntry?.artworkURLString = nil
            if let shorter = try? JSONEncoder().encode(short), shorter.count <= JamLinkCore.chunk {
                link.driver.publishLive(shorter, wakes: wakes)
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
        guard let range = text.range(of: "(?:musicplayer|musejrm)://[^\\s]+", options: [.regularExpression, .caseInsensitive]),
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
        toPartyID partyID: UUID,
        isLiveDelivery: Bool = false
    ) {
        guard let idx = parties.firstIndex(where: { $0.id == partyID }) else { return }
        // Ignore all events from kicked members.
        if !event.senderID.isEmpty, (parties[idx].kickedSenderIDs ?? []).contains(event.senderID) {
            return
        }
        let knownHostID = parties[idx].hostSenderID
        let senderIsHost: Bool = {
            guard let knownHostID, !knownHostID.isEmpty else { return true }
            return event.senderID == knownHostID
        }()
        let senderMayControl = senderIsHost || parties[idx].allowsGuestControls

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
            guard senderIsHost else { break }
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
            guard senderIsHost else { break }
            if let allow = event.guestsCanControlPlayback {
                parties[idx].guestsCanControlPlayback = allow
            }

        case .kickMember:
            guard senderIsHost else { break }
            if let victim = event.targetSenderID {
                var kicked = parties[idx].kickedSenderIDs ?? []
                if !kicked.contains(victim) { kicked.append(victim) }
                parties[idx].kickedSenderIDs = kicked
                parties[idx].participants?.removeAll { $0.id == victim }
                if victim == deviceSenderID {
                    parties[idx].isEnded = true
                    teardownJamSession(for: partyID, pauseJamAudio: true)
                    lastSyncError = "Removed from \"\(parties[idx].name)\" by the host."
                }
            }

        case .endJam:
            guard senderIsHost else { break }
            parties[idx].isEnded = true
            teardownJamSession(for: partyID, pauseJamAudio: true)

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
                if parties[idx].hasCustomUpNextOrder != true {
                    sortUpNextFIFO(&parties[idx].upNext)
                }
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
                let isOwnEntry = parties[idx].upNext.first(where: { $0.id == entryID })?.queuedBySenderID == event.senderID
                guard senderMayControl || isOwnEntry else { break }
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
            guard senderMayControl, let entryID = event.entryID else { break }
            parties[idx].consumedEntryIDs[entryID] = max(parties[idx].consumedEntryIDs[entryID] ?? 0, event.timestamp)
            if let previousPlaying = parties[idx].nowPlayingEntry, previousPlaying.id != entryID {
                if !parties[idx].playedHistory.contains(where: { $0.id == previousPlaying.id }) {
                    parties[idx].playedHistory.insert(previousPlaying, at: 0)
                    if parties[idx].playedHistory.count > 300 {
                        parties[idx].playedHistory.removeLast(parties[idx].playedHistory.count - 300)
                    }
                }
            }
            if let foundIdx = parties[idx].upNext.firstIndex(where: { $0.id == entryID }) {
                let target = parties[idx].upNext.remove(at: foundIdx)
                parties[idx].nowPlayingEntry = target
            } else if let fallbackEntry = event.entry {
                parties[idx].nowPlayingEntry = fallbackEntry
            }
            if let state = event.playbackState {
                parties[idx].livePlayback = state
                let updatedParty = parties[idx]
                let isFresh = isLiveDelivery || !Self.isStaleTransientEvent(eventTimestamp: event.timestamp, serverTime: serverTime)
                if event.senderID != deviceSenderID && activePartyID == partyID && isFresh {
                    if isHost(of: partyID) {
                        if let entry = parties[idx].nowPlayingEntry {
                            Task {
                                _ = await self.loadAndPlayEntryLocally(entry, in: partyID, downloader: WebMediaDownloader.shared)
                                await self.broadcastHostPlaybackState(for: partyID, force: true)
                            }
                        }
                    } else {
                        scheduleGuestSync(state, in: updatedParty, serverTime: serverTime)
                    }
                }
            }

        case .playbackSync:
            guard senderIsHost else { break }
            if (parties[idx].hostSenderID ?? "").isEmpty, !event.senderID.isEmpty {
                parties[idx].hostSenderID = event.senderID
                let cleanHostName = event.senderName.trimmingCharacters(in: .whitespacesAndNewlines)
                if !cleanHostName.isEmpty && (parties[idx].hostName ?? "").isEmpty {
                    parties[idx].hostName = cleanHostName
                }
                if var plist = parties[idx].participants,
                   let pIdx = plist.firstIndex(where: { $0.id == event.senderID }) {
                    plist[pIdx].isHost = true
                    parties[idx].participants = plist
                }
                saveParties()
            }
            if let nowEntry = event.nowPlayingEntry {
                parties[idx].nowPlayingEntry = nowEntry
            }
            if let state = event.playbackState {
                let currentUpdated = parties[idx].livePlayback?.updatedAt ?? 0
                let hostChangedTrack = parties[idx].livePlayback?.entryID != state.entryID
                if hostChangedTrack || state.updatedAt >= currentUpdated - 0.5 {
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
                  isLiveDelivery || !Self.isStaleTransientEvent(eventTimestamp: event.timestamp, serverTime: serverTime),
                  isHost(of: partyID),
                  parties[idx].allowsGuestControls,
                  let action = event.remoteAction else { break }
            Task {
                switch action {
                case .play:
                    if MediaManager.shared.currentItem != nil {
                        MediaManager.shared.resume()
                        await self.broadcastHostPlaybackState(for: partyID, force: true)
                    } else {
                        _ = await self.startOrAdvanceFIFOPlayback(in: partyID, downloader: WebMediaDownloader.shared)
                    }
                case .pause:
                    MediaManager.shared.pause()
                    await self.broadcastHostPlaybackState(for: partyID, force: true)
                case .next:
                    _ = await self.startOrAdvanceFIFOPlayback(in: partyID, downloader: WebMediaDownloader.shared)
                case .seek:
                    if let pos = event.seekPosition {
                        MediaManager.shared.seek(to: pos)
                        await self.broadcastHostPlaybackState(for: partyID, force: true)
                    }
                }
            }

        case .clearPlayedHistory:
            parties[idx].playedHistory.removeAll()

        case .reorderBlendEntries:
            guard senderMayControl else { break }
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
                parties[idx].hasCustomUpNextOrder = true
            }

        case .snapshot:
            if let hostID = event.hostSenderID, !hostID.isEmpty, parties[idx].hostSenderID == nil {
                parties[idx].hostSenderID = hostID
                parties[idx].hostName = event.hostName
            }
            if senderIsHost, let remoteKicked = event.kickedSenderIDs, !remoteKicked.isEmpty {
                var kicked = parties[idx].kickedSenderIDs ?? []
                for victim in remoteKicked where !kicked.contains(victim) {
                    kicked.append(victim)
                    parties[idx].participants?.removeAll { $0.id == victim }
                }
                parties[idx].kickedSenderIDs = kicked
                if kicked.contains(deviceSenderID) {
                    parties[idx].isEnded = true
                    teardownJamSession(for: partyID, pauseJamAudio: true)
                    lastSyncError = "Removed from \"\(parties[idx].name)\" by the host."
                }
            }
            if let allow = event.guestsCanControlPlayback {
                parties[idx].guestsCanControlPlayback = allow
            }
            if let title = event.partyName?.trimmingCharacters(in: .whitespacesAndNewlines),
               !title.isEmpty,
               senderIsHost || (parties[idx].upNext.isEmpty && parties[idx].nowPlayingEntry == nil) {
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
            let remoteStateIsNewer: Bool = {
                guard let remoteState = event.playbackState else { return false }
                let currentUpdated = parties[idx].livePlayback?.updatedAt ?? 0
                return parties[idx].livePlayback == nil || (senderIsHost && remoteState.updatedAt > currentUpdated)
            }()
            if let remoteNow = event.nowPlayingEntry,
               parties[idx].removedTimestamps[remoteNow.id] == nil,
               parties[idx].nowPlayingEntry == nil || (senderIsHost && (remoteStateIsNewer || event.playbackState == nil)) {
                parties[idx].nowPlayingEntry = remoteNow
            }
            if remoteStateIsNewer, let remoteState = event.playbackState {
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
                if parties[idx].hasCustomUpNextOrder != true {
                    sortUpNextFIFO(&parties[idx].upNext)
                }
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
        if parties[idx].upNext.isEmpty {
            parties[idx].hasCustomUpNextOrder = nil
        }

        parties[idx].lastSyncedAt = .now
        // The playing position comes every few seconds. Writing all of it down each time would only cost battery.
        if event.kind != .playbackSync { saveParties() }
        if parties[idx].isEnded == true { finishParty(partyID) } else { queueChanged(in: partyID) }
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

    nonisolated static func normalizedComparable(_ text: String) -> String {
        text.folding(options: [.diacriticInsensitive, .caseInsensitive], locale: .current)
            .lowercased()
            .replacingOccurrences(of: "[^\\p{L}\\p{N}]", with: "", options: .regularExpression)
    }

    private func normalizedComparable(_ text: String) -> String {
        Self.normalizedComparable(text)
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
