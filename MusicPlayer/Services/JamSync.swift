import Foundation

/// Keeps a guest's phone on the same moment of the song as the host's. Small gaps are closed by playing a touch faster or
/// slower for a few seconds, which nobody hears. Only big ones are jumped, because a jump can be heard.
struct JamSync {
    enum Step: Equatable {
        case hold
        /// Play at this share of the Jam's speed.
        case pace(Double)
        /// Jump this far ahead of where the host is right now, to make up for the time the jump itself takes.
        case jump(lead: Double)
    }

    /// Gaps smaller than this can't be heard, even with two phones side by side.
    static let closeEnough = 0.012
    private static let jumpOver = 0.4
    private static let mostPace = 0.04
    private static let jumpPause = 3.0

    private var recent: [Double] = []
    private var lastJump: TimeInterval?
    private var lead = 0.12
    private var measuresJump = false
    private var isPacing = false

    /// A new song, or the music stopped. What a jump costs on this phone is still good to know.
    mutating func reset() {
        recent = []
        lastJump = nil
        measuresJump = false
        isPacing = false
    }

    /// `gap` is how far this phone is ahead of the host, in seconds of the song. Call about once a second.
    mutating func step(gap: Double, now: TimeInterval) -> Step {
        guard gap.isFinite else { return .hold }
        if let lastJump, now - lastJump < 1 { return .hold } // still settling
        if measuresJump {
            measuresJump = false
            recent = []
            if abs(gap) < 1.5 { lead = min(1.5, max(0, lead - gap * 0.8)) }
        }
        recent = Array((recent + [gap]).suffix(3))
        // One odd reading, such as a hiccup in the clock, doesn't move anything.
        let typical = recent.sorted()[recent.count / 2]

        if abs(gap) > Self.jumpOver, abs(typical) > Self.jumpOver {
            if let lastJump, now - lastJump < Self.jumpPause { return .hold }
            lastJump = now
            measuresJump = true
            isPacing = false
            return .jump(lead: lead)
        }
        // Once it's correcting, it goes on until the gap is really gone instead of stopping right at the edge.
        if abs(typical) < (isPacing ? Self.closeEnough / 3 : Self.closeEnough) {
            isPacing = false
            return .pace(1)
        }
        isPacing = true
        return .pace(1 - min(Self.mostPace, max(-Self.mostPace, typical / 3)))
    }
}
