import Foundation

/// Where friends were last time. When nobody changed networks since, their phones find each other again without a link.
struct JamMemory: Codable, Equatable {
    struct Friend: Codable, Equatable, Identifiable {
        var id: UInt64
        var name: String
        /// Their address, packed the way a link carries it. For a host it's an invite to their Jam.
        var code: String
        var seen: Date

        var invite: JamInvite? { JamInvite(encoded: code) }
    }

    /// This phone's own Jam keeps its key, so friends from last time still have the right one.
    var key = JamSealer.newKey()
    /// Friends who were in this phone's Jam.
    var guests: [Friend] = []
    /// Friends whose Jams this phone was in.
    var hosts: [Friend] = []

    mutating func remember(_ friend: Friend, asHost: Bool) {
        guard friend.invite?.peerID == friend.id else { return }
        if asHost {
            hosts = Self.adding(friend, to: hosts)
        } else if friend.invite?.key == key {
            guests = Self.adding(friend, to: guests)
        }
    }

    /// Friends from before need a new link after this.
    mutating func forgetGuests() {
        key = JamSealer.newKey()
        guests = []
    }

    private static func adding(_ friend: Friend, to list: [Friend]) -> [Friend] {
        Array(([friend] + list.filter { $0.id != friend.id }).prefix(20))
    }
}

/// What phones in the Jam tell each other about themselves, so they can find each other next time.
struct JamCard: Codable, Equatable {
    var id: UInt64
    var name: String
    var isHost: Bool
    var code: String
}
