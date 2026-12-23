// swift-tools-version:5.9
import PackageDescription
let package = Package(name: "MusicPlayer", targets: [
  .target(name: "MusicPlayer"), .executableTarget(name: "jamnode", dependencies: ["MusicPlayer"]),
  .testTarget(name: "MusicPlayerTests", dependencies: ["MusicPlayer"])])
