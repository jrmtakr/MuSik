import Foundation

/// Cuts Jam packets into pieces small enough for Bluetooth and puts them back together.
///
/// Every piece starts with two bytes: which packet it belongs to, and its place in it (the top bit marks the last one).
enum JamFraming {
    static let header = 2

    /// Packets waiting to go out over one Bluetooth link. Short ones (pings, which keep the phones' clocks together)
    /// don't wait behind long ones. When too much piles up, new long packets are dropped; the Jam sends them again.
    struct Outbox {
        private struct Packet {
            let id: UInt8
            let data: Data
            var sent = 0
            var index: UInt8 = 0
        }

        static let shortSize = 420
        static let mostWaiting = 12
        static let mostLongWaiting = 96
        private var short: [Packet] = []
        private var long: [Packet] = []
        private var nextID: UInt8 = 0

        var isEmpty: Bool { short.isEmpty && long.isEmpty }

        mutating func add(_ data: Data) {
            guard !data.isEmpty else { return }
            let packet = Packet(id: nextID, data: data)
            nextID &+= 1
            if data.count <= Self.shortSize {
                if short.count >= Self.mostWaiting {
                    // Never drop an in-progress multi-piece short packet; evict the next oldest unstarted one.
                    let evictIndex = (short.count > 1 && short[0].sent > 0) ? 1 : 0
                    short.remove(at: evictIndex)
                }
                short.append(packet)
            } else if long.count < Self.mostLongWaiting {
                long.append(packet)
            }
        }

        /// The next piece. It stays first in line until `sent()` says it went out.
        func next(size: Int) -> Data? {
            guard size > JamFraming.header, let packet = short.first ?? long.first else { return nil }
            let room = max(1, size - JamFraming.header)
            let start = packet.data.startIndex + packet.sent
            let end = min(start + room, packet.data.endIndex)
            let isLast = end == packet.data.endIndex
            return Data([packet.id, packet.index | (isLast ? 0x80 : 0)]) + packet.data[start..<end]
        }

        mutating func sent(_ piece: Data) {
            func move(_ list: inout [Packet]) {
                list[0].sent += piece.count - JamFraming.header
                list[0].index &+= 1
                if list[0].sent >= list[0].data.count { list.removeFirst() }
            }
            if !short.isEmpty { move(&short) } else if !long.isEmpty { move(&long) }
        }
    }

    struct Inbox {
        private var parts: [UInt8: (next: UInt8, data: Data)] = [:]

        /// Returns a whole packet once its last piece is in.
        mutating func add(_ piece: Data) -> Data? {
            guard piece.count > JamFraming.header else { return nil }
            let id = piece[piece.startIndex], place = piece[piece.startIndex + 1]
            let index = place & 0x7f
            if index == 0 { parts[id] = (0, Data()) }
            guard var packet = parts[id], packet.next == index, packet.data.count < 4096 else {
                parts[id] = nil
                return nil
            }
            packet.data.append(piece.dropFirst(JamFraming.header))
            packet.next += 1
            if place & 0x80 != 0 {
                parts[id] = nil
                return packet.data
            }
            parts[id] = packet
            return nil
        }
    }
}
