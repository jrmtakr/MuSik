// swift-tools-version:5.9
import PackageDescription

// The part without screens, so its tests also run without a Mac.
let package = Package(name: "JamTest", targets: [
    .target(name: "JamTest", path: ".", sources: ["Core", "Engine"]),
    .testTarget(name: "JamTestTests", dependencies: ["JamTest"], path: "Tests"),
])
