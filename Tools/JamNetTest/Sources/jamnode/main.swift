import Foundation
@testable import MusicPlayer
setvbuf(stdout, nil, _IOLBF, 0)
let a = CommandLine.arguments // name host|guest key-hex router|- mobileif|-
let key = Data(stride(from: 0, to: 32, by: 2).map { UInt8(a[3].dropFirst($0).prefix(2), radix: 16)! })
let toy = JamSealer(seal: { key + $0 }, open: { $0.starts(with: key) ? Data($0.dropFirst(16)) : nil })
let d = JamLinkDriver(key: key, selfID: .random(in: 1...(.max)), name: a[1], isHost: a[2] == "host", sealer: toy)
func net(_ r: String, _ m: String) -> JamLinkDriver.Network {
  .init(router: r == "-" ? nil : JamEndpoint(bytes: r.split(separator: ".").map { UInt8($0)! }, port: 1), mobileInterface: m == "-" ? nil : m)
}
d.onMessage = { print("MSG", String(decoding: $0, as: UTF8.self)) }
d.onPeersChanged = { print("PEERS", $0.map { "\($0.name)=\($0.isDirect ? "direct" : $0.reach == .lost ? "lost" : "via")" }.sorted().joined(separator: " ")) }
d.start(network: net(a[4], a[5]))
while let line = readLine() {
  let p = line.split(separator: " ", maxSplits: 2).map(String.init)
  switch p.first {
  case "invite": let i = d.invite(isReply: false); print("INVITE", i.encoded, i.endpoints.map(\.description).joined(separator: ","))
  case "add": d.add(JamInvite(encoded: p[1])!)
  case "pub": d.publish(Data(p[1].utf8))
  case "net": d.networkChanged(net(p[1], p[2]))
  case "off": print("OFFSET", d.hostClockOffset() ?? .nan)
  case "quit": d.stop(); sleep(1); exit(0)
  default: break
  }
}
