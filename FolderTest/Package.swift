// swift-tools-version:5.9
import PackageDescription

// The part without screens, so its tests also run without a Mac.
let package = Package(name: "FolderTest", targets: [
    .target(name: "FolderTest", path: ".", sources: ["Engine", "Jam"]),
    .testTarget(name: "FolderTestTests", dependencies: ["FolderTest"], path: "Tests"),
])
