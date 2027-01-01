// swift-tools-version: 6.2
import PackageDescription
// Drop-in replacement for KSPlayer/KSPlayerUI: system AVPlayer engine
// plus a real VLCKit engine (FLV/AV1/Opus lines AVPlayer cannot decode).
let package = Package(
    name: "KSPlayer",
    platforms: [.iOS(.v17), .macOS(.v15), .tvOS(.v17)],
    products: [
        .library(name: "KSPlayer", targets: ["KSPlayer"]),
        .library(name: "KSPlayerUI", targets: ["KSPlayerUI"]),
    ],
    dependencies: [
        .package(url: "https://code.videolan.org/videolan/VLCKit.git", exact: "4.0.0-a22"),
    ],
    targets: [
        .target(name: "KSPlayer",
                dependencies: [.product(name: "VLCKit", package: "VLCKit")],
                swiftSettings: [.swiftLanguageMode(.v5)]),
        .target(name: "KSPlayerUI", dependencies: ["KSPlayer"], swiftSettings: [.swiftLanguageMode(.v5)]),
    ]
)
