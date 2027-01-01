// swift-tools-version: 6.2
import PackageDescription
// System AVPlayer-backed drop-in replacement for KSPlayer/KSPlayerUI.
// No MPV/VLC dependencies (owner decision 2027-01-01: ship first, extend later).
let package = Package(
    name: "KSPlayer",
    platforms: [.iOS(.v17), .macOS(.v15), .tvOS(.v17)],
    products: [
        .library(name: "KSPlayer", targets: ["KSPlayer"]),
        .library(name: "KSPlayerUI", targets: ["KSPlayerUI"]),
    ],
    targets: [
        .target(name: "KSPlayer", swiftSettings: [.swiftLanguageMode(.v5)]),
        .target(name: "KSPlayerUI", dependencies: ["KSPlayer"], swiftSettings: [.swiftLanguageMode(.v5)]),
    ]
)
