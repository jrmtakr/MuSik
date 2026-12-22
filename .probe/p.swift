import AVFoundation
let sem = DispatchSemaphore(value: 0)
Task {
  for f in CommandLine.arguments.dropFirst() {
    let u = URL(fileURLWithPath: f)
    let a = AVURLAsset(url: u)
    let d = try? await a.load(.duration).seconds
    let t = try? await a.loadTracks(withMediaType: .audio).first?.load(.timeRange).duration.seconds
    var e = -1.0
    if let file = try? AVAudioFile(forReading: u) { e = Double(file.length) / file.processingFormat.sampleRate }
    print("::notice title=\(f)::AVURLAsset=\(d ?? -1) track=\(t ?? -1) AVAudioFile=\(e)")
    let item = AVPlayerItem(asset: AVURLAsset(url: u)); let p = AVPlayer(playerItem: item); p.volume = 0
    item.forwardPlaybackEndTime = CMTime(seconds: 60.05, preferredTimescale: 600)
    var ended = false
    let o = NotificationCenter.default.addObserver(forName: .AVPlayerItemDidPlayToEndTime, object: item, queue: nil) { _ in ended = true }
    try? await Task.sleep(nanoseconds: 1_000_000_000)
    _ = await p.seek(to: CMTime(seconds: 57, preferredTimescale: 600))
    p.play(); try? await Task.sleep(nanoseconds: 6_000_000_000)
    print("::notice title=\(f) player::status=\(item.status.rawValue) duration=\(item.duration.seconds) endFired=\(ended) at=\(p.currentTime().seconds)")
    NotificationCenter.default.removeObserver(o)
  }
  sem.signal()
}
sem.wait()
