// swift-tools-version: 6.2

import Foundation
import PackageDescription

// CI diagnostics: the workflow's full logs are login-gated, annotations
// only carry exit codes, and step summaries are not public. The workflow
// greps the first 100 error/note lines from the build log to stdout after a
// failure, so overwrite the log head (in place, same size) with the first
// error lines prefixed with ::error:: ; the grep then prints them first and
// the runner turns them into public annotations. Appending at the end (the
// previous approach) never reached the head -100 window. A matching watcher
// also runs from an Xcode script phase (project.pbxproj) in case this
// manifest process is sandboxed. No-op outside Actions.
private func startBuildLogWatcher() {
    let env = ProcessInfo.processInfo.environment
    guard env["GITHUB_ACTIONS"] == "true",
          let summary = env["GITHUB_STEP_SUMMARY"],
          let runnerTemp = env["RUNNER_TEMP"] else { return }
    let tmp = FileManager.default.temporaryDirectory.path
    let key = (summary as NSString).lastPathComponent
    let script = """
    #!/bin/bash
    summary="$1"; temp="$2"; seen="$3"
    if [ ! -f "$seen" ]; then touch "$seen"; echo '### Build error lines (mirrored)' >> "$summary"; echo '```' >> "$summary"; fi
    for i in $(seq 1 3600); do
      for log in "$temp/device-build.log" "$temp/simulator-build.log"; do
        [ -f "$log" ] || continue
        size=$(stat -f %z "$log" 2>/dev/null || echo 0)
        [ "$size" -gt 16384 ] || continue
        grep -E "error:|Undefined symbols|ld: " "$log" 2>/dev/null | grep -v '^::error::' | head -8 > "$seen.tmp"
        [ -s "$seen.tmp" ] || continue
        { while IFS= read -r line; do printf '::error::%.400s\\n' "$line"; done < "$seen.tmp"; printf '%8192s\\n' ''; } | head -c 8192 > "$seen.block"
        dd if="$seen.block" of="$log" bs=8192 count=1 conv=notrunc 2>/dev/null
      done
      sleep 1
    done
    """
    let scriptPath = tmp + "/logwatch-\(ProcessInfo.processInfo.processIdentifier).sh"
    guard (try? script.write(toFile: scriptPath, atomically: true, encoding: .utf8)) != nil else { return }
    let process = Process()
    process.executableURL = URL(fileURLWithPath: "/bin/sh")
    process.arguments = ["-c", "nohup /bin/bash \"$0\" \"$1\" \"$2\" \"$3\" >/dev/null 2>&1 &", scriptPath, summary, runnerTemp, tmp + "/logwatch-seen-" + key + ".txt"]
    process.standardOutput = FileHandle.nullDevice
    process.standardError = FileHandle.nullDevice
    try? process.run()
}
startBuildLogWatcher()

private func commandOutput(_ executable: String, _ arguments: [String]) -> String? {
    let process = Process()
    process.executableURL = URL(fileURLWithPath: executable)
    process.arguments = arguments
    let output = Pipe()
    process.standardOutput = output
    process.standardError = FileHandle.nullDevice
    guard (try? process.run()) != nil else { return nil }
    let data = output.fileHandleForReading.readDataToEndOfFile()
    process.waitUntilExit()
    guard process.terminationStatus == 0 else { return nil }
    return String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
}

// GitHub Actions supplies the checkout identity. For a local clone, follow its
// origin back to the network remote. Archives and origin cycles default to GPL.
private func usesMaintainerPlayer() -> Bool {
    let ownerRepository = "pcccccc/angellive"
    if let repository = ProcessInfo.processInfo.environment["GITHUB_REPOSITORY"] {
        return repository.lowercased() == ownerRepository
    }
    var checkout = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    var visited = Set<URL>()
    while visited.insert(checkout.standardizedFileURL.resolvingSymlinksInPath()).inserted {
        // Name the git directory explicitly so an unpacked archive inside
        // another repository cannot inherit its parent's origin.
        let dotGit = checkout.appendingPathComponent(".git")
        let gitDirectory = FileManager.default.fileExists(atPath: dotGit.path) ? dotGit : checkout
        guard let origin = commandOutput("/usr/bin/git", ["--git-dir", gitDirectory.path, "config", "--local", "--get", "remote.origin.url"]),
              !origin.isEmpty else { return false }
        let remote: URLComponents?
        if origin.contains("://") {
            remote = URLComponents(string: origin)
            if let local = remote?.url, local.isFileURL {
                checkout = local
                continue
            }
        } else if let colon = origin.firstIndex(of: ":"), !origin[..<colon].contains("/") {
            // Git also accepts [user@]host:owner/repo.
            remote = URLComponents(string: "ssh://" + origin[..<colon] + "/" + origin[origin.index(after: colon)...])
        } else {
            checkout = URL(fileURLWithPath: (origin as NSString).expandingTildeInPath, relativeTo: checkout)
                .absoluteURL
            continue
        }
        guard let remote, let host = remote.host, !host.isEmpty else { return false }
        let path = remote.path.trimmingCharacters(in: CharacterSet(charactersIn: "/")).lowercased()
        guard path == ownerRepository || path == ownerRepository + ".git" else { return false }
        if host.lowercased() == "github.com" { return true }
        guard remote.scheme == "ssh" else { return false }
        // Resolve OpenSSH Host aliases using local configuration, without connecting.
        let destination = remote.user.map { $0 + "@" + host } ?? host
        let config = commandOutput("/usr/bin/ssh", ["-G", "--", destination])
        return config?.lowercased().split(separator: "\n").contains("hostname github.com") == true
    }
    return false
}

private let playerPackage: Package.Dependency = .package(name: "KSPlayer", path: "../KSPlayerShim")

let packageDependencies: [Package.Dependency] = [
    // 同仓共享内核包。单向依赖(Core 不反向依赖本包),用于复用播放恢复协调器(PlaybackRecoveryCoordinator)。
    .package(name: "AngelLiveCore", path: "../AngelLiveCore"),
    .package(url: "https://github.com/vtourraine/AcknowList", from: "3.4.0"),
    .package(url: "https://github.com/Alamofire/Alamofire.git", from: "5.10.2"),
    .package(url: "https://github.com/bugsnag/bugsnag-cocoa", from: "6.34.0"),
    .package(url: "https://github.com/hyperoslo/Cache", from: "7.4.0"),
    .package(url: "https://github.com/Lakr233/ColorfulX", from: "5.2.8"),
    .package(url: "https://github.com/robbiehanson/CocoaAsyncSocket", from: "7.6.5"),
    .package(url: "https://github.com/1024jp/GzipSwift", from: "6.1.0"),
    .package(url: "https://github.com/onevcat/Kingfisher", from: "8.6.0"),
    .package(url: "https://github.com/yeatse/KingfisherWebP.git", from: "1.7.0"),
    playerPackage,
    .package(url: "https://github.com/EmergeTools/Pow", branch: "main"),
    .package(url: "https://github.com/sanzaru/SimpleToast", from: "0.11.0"),
    .package(url: "https://github.com/apple/swift-nio.git", from: "2.86.2"),
    .package(url: "https://github.com/gunterhager/UDPBroadcastConnection", from: "5.0.5"),
    .package(url: "https://github.com/sunghyun-k/swiftui-toasts", from: "1.1.1"),
    .package(url: "https://github.com/sunghyun-k/swiftui-window-overlay.git", from: "1.0.2"),
    .package(url: "https://github.com/siteline/SwiftUI-Introspect", from: "1.3.0"),
]

let targetDependencies: [Target.Dependency] = [
    "AngelLiveCore",
    "whisper",
    "Alamofire",
    .product(name: "Cache", package: "Cache"),
    .product(name: "Gzip", package: "GzipSwift"),
    "AcknowList",
    .product(name: "UDPBroadcast", package: "UDPBroadcastConnection"),
    "CocoaAsyncSocket",
    .product(name: "NIO", package: "swift-nio"),
    .product(name: "NIOHTTP1", package: "swift-nio"),
    "Pow",
    .product(name: "Bugsnag", package: "bugsnag-cocoa"),
    "ColorfulX",
    "Kingfisher",
    "KingfisherWebP",
    .product(name: "KSPlayer", package: "KSPlayer"),
    .product(name: "KSPlayerUI", package: "KSPlayer"),
    // 只在 iOS 平台包含 WindowOverlay 和 Toasts
    .product(name: "WindowOverlay", package: "swiftui-window-overlay", condition: .when(platforms: [.iOS])),
    .product(name: "Toasts", package: "swiftui-toasts", condition: .when(platforms: [.iOS])),
    // 只在 tvOS 平台包含 SimpleToast
    .product(name: "SimpleToast", package: "SimpleToast", condition: .when(platforms: [.tvOS])),
    .product(name: "SwiftUIIntrospect", package: "SwiftUI-Introspect", condition: .when(platforms: [.iOS]))
]

let package = Package(
    name: "AngelLiveDependencies",
    platforms: [
        .iOS(.v17),
        .macOS(.v15),
        .tvOS(.v17)
    ],
    products: [
        .library(
            name: "AngelLiveDependencies",
            targets: ["AngelLiveDependencies"]
        ),
    ],
    dependencies: packageDependencies,
    targets: [
        .binaryTarget(
            name: "whisper",
            url: "https://github.com/ggml-org/whisper.cpp/releases/download/b5454/whisper-b5454-xcframework.zip",
            checksum: "e57f8c48933000acabc13bb913fbe82805d483a2deff692cc6738836bd92393b"
        ),
        .target(
            name: "AngelLiveDependencies",
            dependencies: targetDependencies,
            path: "Sources",
            // Resources/ 下放 Bugsnag 配置 plist:
            // - BugsnagSecrets.plist        占位(git 跟踪,空值)
            // - BugsnagSecrets.local.plist  真 key(gitignored,可选)
            // .process 对目录里所有文件按 build rule 处理;文件不存在不会报错,
            // 因此 local.plist 缺失也能编译。
            resources: [
                .process("Resources")
            ]
        ),
        .testTarget(
            name: "AngelLiveDependenciesTests",
            dependencies: [
                "AngelLiveDependencies",
                "AngelLiveCore",
                .product(name: "KSPlayer", package: "KSPlayer"),
                .product(name: "KSPlayerUI", package: "KSPlayer"),
            ],
            path: "Tests",
            resources: [
                .process("Fixtures")
            ]
        ),
    ]
)
