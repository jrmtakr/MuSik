import AVFoundation

/// A simple tune that repeats every 16 seconds. It shows whether two phones play in step, and keeps the app running with
/// the phone locked, the way music does.
@MainActor
final class JamBeat {
    static let length = 16.0

    private var player: AVAudioPlayer?
    private var sync = JamSync()

    var isMuted = false { didSet { player?.volume = isMuted ? 0 : 1 } }

    func start(muted: Bool = false) {
        if player == nil {
            try? AVAudioSession.sharedInstance().setCategory(.playback)
            try? AVAudioSession.sharedInstance().setActive(true)
            player = try? AVAudioPlayer(data: Self.tune)
            player?.numberOfLoops = -1
            player?.enableRate = true
            sync.reset()
        }
        isMuted = muted
        player?.play()
    }

    func stop() {
        guard player != nil else { return }
        player?.stop()
        player = nil
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
    }

    /// Returns how far this phone is ahead of the Jam, in seconds.
    func follow(hostTime: TimeInterval) -> Double? {
        guard let player else { return nil }
        if !player.isPlaying { player.play() } // after a call, for example
        let target = hostTime.truncatingRemainder(dividingBy: Self.length)
        let gap = Self.gap(player.currentTime, target)
        switch sync.step(gap: gap, now: JamClock.now) {
        case .hold: break
        case .pace(let rate): player.rate = Float(rate)
        case .jump(let lead): player.currentTime = (target + lead).truncatingRemainder(dividingBy: Self.length)
        }
        return gap
    }

    /// The short way around the loop.
    nonisolated static func gap(_ a: Double, _ b: Double) -> Double {
        var gap = (a - b).truncatingRemainder(dividingBy: length)
        if gap > length / 2 { gap -= length }
        if gap < -length / 2 { gap += length }
        return gap
    }

    nonisolated static let tune: Data = {
        let rate = 22_050
        let notes = [220.0, 277.18, 329.63, 440, 329.63, 277.18, 246.94, 329.63]
        var sound = Data()
        for i in 0..<Int(length) * rate {
            let t = Double(i) / Double(rate)
            let beat = Int(t * 2)
            let inBeat = t * 2 - Double(beat)
            let wave: Double = sin(2 * Double.pi * notes[beat % 8] * t)
            let loudness: Double = exp(-3 * inBeat) * min(1, inBeat * 80)
            let tone = wave * loudness
            withUnsafeBytes(of: Int16(tone * 9000).littleEndian) { sound.append(contentsOf: $0) }
        }
        func number<T: FixedWidthInteger>(_ v: T) -> Data { withUnsafeBytes(of: v.littleEndian) { Data($0) } }
        var file = Data("RIFF".utf8)
        file.append(number(UInt32(36 + sound.count)))
        file.append(Data("WAVEfmt ".utf8))
        file.append(number(UInt32(16)))
        file.append(number(UInt16(1))) // plain samples
        file.append(number(UInt16(1))) // one channel
        file.append(number(UInt32(rate)))
        file.append(number(UInt32(rate * 2)))
        file.append(number(UInt16(2)))
        file.append(number(UInt16(16)))
        file.append(Data("data".utf8))
        file.append(number(UInt32(sound.count)))
        file.append(sound)
        return file
    }()
}
