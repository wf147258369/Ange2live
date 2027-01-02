//
//  LiveRecording.swift
//  AngelLive
//
//  直播录像：下载当前播放流（HLS 分片 / 直链）保存到本地，可回放、分享、存相册。
//
//  HLS 录像走播放器同一个 loopback 代理：CB 的 master 单次有效，
//  录像自己再拉必 403（假录制、永远 0 字节）；代理里有 master
//  缓存，variant/分片也带插件请求头。ST 原画地址没有 .m3u8
//  后缀，必须按内容探测，不能只看后缀（否则录到播放列表文本）。
//

import SwiftUI
import Combine
import AVKit
import Photos
import UIKit
import KSPlayer
import AngelLiveCore

struct LiveRecordingFile: Identifiable, Hashable {
    var id: String { url.path }
    let url: URL
    let date: Date
    let size: Int64
    var name: String { url.deletingPathExtension().lastPathComponent }
}

@MainActor
final class LiveRecorder: ObservableObject {
    nonisolated let objectWillChange = ObservableObjectPublisher()
    static let shared = LiveRecorder()

    @Published private(set) var recordingName: String? = nil
    @Published private(set) var bytes: Int64 = 0
    @Published private(set) var seconds: Int = 0
    @Published var lastMessage: String? = nil

    private var task: Task<Void, Never>? = nil
    // Dedicated session per recording: stop() invalidates it, which
    // aborts in-flight segment/byte-stream downloads immediately.
    // Task cancellation alone does not reliably interrupt
    // URLSession.AsyncBytes iteration, so a stopped recording could
    // keep downloading (and keep the file open) indefinitely.
    private var session: URLSession? = nil
    private(set) var started: Date? = nil
    private var timer: Timer? = nil
    private var bgTask: UIBackgroundTaskIdentifier = .invalid
    // Silent-audio keepalive: audio background mode only keeps the
    // app alive while audio is actually playing. A background task
    // alone buys ~30s, then iOS suspends us and the download dies
    // (主人: 后台不能录像). Looping near-silent audio holds the
    // session for lock-screen/background recording.
    private var keepalivePlayer: AVAudioPlayer? = nil
    private var lifecycleObservers: [NSObjectProtocol] = []
    // Bumped on every start/stop so a retired run can never clear or
    // message over its replacement.
    private var generation = 0

    var isRecording: Bool { recordingName != nil }

    /// Flag-only publisher for host views (tab badge, room menu).
    /// Observing the whole recorder rebuilt those trees on every
    /// bytes/seconds tick: menu taps were swallowed (停止录像没反应)
    /// and popping the room crashed under the rebuild storm.
    var isRecordingPublisher: AnyPublisher<Bool, Never> {
        $recordingName.map { $0 != nil }.removeDuplicates().eraseToAnyPublisher()
    }
    var statusText: String {
        String(format: "%02d:%02d · %.1fMB", seconds / 60, seconds % 60, Double(bytes) / 1_048_576)
    }

    nonisolated static var directory: URL {
        let d = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Recordings", isDirectory: true)
        try? FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
        return d
    }

    func start(name: String, url: URL, headers: [String: String]?, userAgent: String?, download: Bool = false) {
        stop(showMessage: false)
        generation += 1
        let gen = generation
        let safe = name.components(separatedBy: CharacterSet(charactersIn: "/\\:?%*|\"<>"))
            .joined(separator: "-")
        recordingName = safe.isEmpty ? "直播" : safe
        bytes = 0
        seconds = 0
        started = Date()
        let tick = Timer(timeInterval: 1, repeats: true) { [weak self] _ in
            Task { @MainActor in
                guard let self, let s = self.started else { return }
                self.seconds = Int(Date().timeIntervalSince(s))
                // 保活看门狗:后台被系统/播放器打断后每秒自检重启,
                // PandaTV 划后台录像自己停就是保活断了被挂起。
                if self.isRecording, self.keepalivePlayer?.isPlaying != true {
                    self.startKeepalive()
                }
            }
        }
        RunLoop.main.add(tick, forMode: .common)
        timer = tick
        // 后台继续录：audio 后台模式 + 静音保活 + 后台任务续期。
        // 只申请后台任务约30秒就被系统挂起，录制就断了。
        startKeepalive()
        beginBackgroundTask()
        let config = URLSessionConfiguration.ephemeral
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        config.timeoutIntervalForRequest = 20
        config.httpMaximumConnectionsPerHost = 8
        let recordingSession = URLSession(configuration: config)
        session = recordingSession
        let recordName = recordingName ?? "直播"
        // Recording downloads run off the main actor: segment fetches
        // and per-byte direct-stream reads on main froze the UI.
        task = Task.detached(priority: .utility) { [weak self] in
            await self?.run(name: recordName, generation: gen, url: url,
                            headers: headers ?? [:], userAgent: userAgent,
                            session: recordingSession, download: download)
        }
        lastMessage = download ? "开始下载" : "开始录像"
        objectWillChange.send()
    }

    private func beginBackgroundTask() {
        if bgTask != .invalid { UIApplication.shared.endBackgroundTask(bgTask) }
        bgTask = UIApplication.shared.beginBackgroundTask(withName: "live-recording") { [weak self] in
            // Expiring: renew instead of stopping the recording.
            // The silent-audio session is what actually holds us;
            // this just keeps a fresh assertion registered.
            Task { @MainActor in
                guard let self, self.isRecording else { return }
                self.beginBackgroundTask()
            }
        }
    }

    private func startKeepalive() {
        // Lock-screen: pure digital silence + mixWithOthers gets
        // treated as no audible audio and iOS suspends us; on
        // return the segment loop then fails repeatedly and the
        // recording auto-stopped (主人: 锁屏回去卡一二秒自动停止).
        // Use a real (inaudibly low) tone, no mixWithOthers, and
        // re-assert on interruption / foreground return.
        let session = AVAudioSession.sharedInstance()
        try? session.setCategory(.playback, mode: .default, options: [])
        try? session.setActive(true)
        if keepalivePlayer == nil {
            keepalivePlayer = try? AVAudioPlayer(data: Self.keepaliveWAV())
            keepalivePlayer?.numberOfLoops = -1
            keepalivePlayer?.volume = 0.05
            keepalivePlayer?.prepareToPlay()
        }
        if keepalivePlayer?.isPlaying != true { keepalivePlayer?.play() }
        installLifecycleObservers()
    }

    private func installLifecycleObservers() {
        guard lifecycleObservers.isEmpty else { return }
        let center = NotificationCenter.default
        let names: [Notification.Name] = [
            AVAudioSession.interruptionNotification,
            AVAudioSession.mediaServicesWereResetNotification,
            UIApplication.didBecomeActiveNotification,
            UIApplication.willResignActiveNotification,
            UIApplication.didEnterBackgroundNotification,
        ]
        for name in names {
            lifecycleObservers.append(center.addObserver(
                forName: name, object: nil, queue: .main) { [weak self] note in
                Task { @MainActor in
                    guard let self, self.isRecording else { return }
                    if note.name == AVAudioSession.interruptionNotification,
                       let raw = note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt,
                       AVAudioSession.InterruptionType(rawValue: raw) == .began {
                        return // wait for .ended / foreground
                    }
                    self.startKeepalive()
                    self.beginBackgroundTask()
                }
            })
        }
    }

    private func stopKeepalive() {
        for o in lifecycleObservers { NotificationCenter.default.removeObserver(o) }
        lifecycleObservers = []
        keepalivePlayer?.stop()
        keepalivePlayer = nil
        if bgTask != .invalid {
            UIApplication.shared.endBackgroundTask(bgTask)
            bgTask = .invalid
        }
    }

    /// 1s of 8kHz 16-bit mono silence as an in-memory WAV.
    private static func keepaliveWAV() -> Data {
        let sampleRate = 8000, samples = sampleRate
        var data = Data()
        func append(_ string: String) { data.append(Data(string.utf8)) }
        func append32(_ value: UInt32) { var v = value.littleEndian; data.append(Data(bytes: &v, count: 4)) }
        func append16(_ value: UInt16) { var v = value.littleEndian; data.append(Data(bytes: &v, count: 2)) }
        append("RIFF"); append32(UInt32(36 + samples * 2)); append("WAVE")
        append("fmt "); append32(16); append16(1); append16(1)
        append32(UInt32(sampleRate)); append32(UInt32(sampleRate * 2))
        append16(2); append16(16)
        append("data"); append32(UInt32(samples * 2))
        // 30Hz sine at tiny amplitude: real samples so the audio
        // session counts as playing, effectively inaudible.
        for i in 0..<samples {
            let v = Int16(2400.0 * sin(2.0 * Double.pi * 30.0 * Double(i) / Double(sampleRate)))
            var le = v.littleEndian
            data.append(Data(bytes: &le, count: 2))
        }
        return data
    }

    func stop(showMessage: Bool = true) {
        generation += 1
        stopKeepalive()
        task?.cancel()
        task = nil
        session?.invalidateAndCancel()
        session = nil
        timer?.invalidate()
        timer = nil
        if recordingName != nil, showMessage {
            lastMessage = bytes > 0 ? "正在合并声音…" : "没录到画面，流可能被拦了"
        }
        recordingName = nil
        started = nil
        objectWillChange.send()
    }

    private func addBytes(_ count: Int64, generation gen: Int) {
        guard gen == generation else { return }
        bytes += count
    }

    /// run() ended on its own (stream ended / repeated failures):
    /// clear the badge and say why instead of fake-recording forever.
    private func finish(generation gen: Int, message: String) {
        guard gen == generation, recordingName != nil else { return }
        stopKeepalive()
        task = nil
        session?.invalidateAndCancel()
        session = nil
        timer?.invalidate()
        timer = nil
        recordingName = nil
        started = nil
        lastMessage = message
    }

    private nonisolated func request(_ url: URL, headers: [String: String],
                                     userAgent: String?, range: String? = nil) -> URLRequest {
        var req = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 20)
        for (k, v) in headers { req.setValue(v, forHTTPHeaderField: k) }
        if let userAgent, req.value(forHTTPHeaderField: "User-Agent") == nil {
            req.setValue(userAgent, forHTTPHeaderField: "User-Agent")
        }
        if let range { req.setValue(range, forHTTPHeaderField: "Range") }
        return req
    }

    private nonisolated func get(_ url: URL, headers: [String: String],
                                 userAgent: String?, range: String? = nil,
                                 session: URLSession) async throws -> Data {
        let (data, resp) = try await session.data(
            for: request(url, headers: headers, userAgent: userAgent, range: range))
        if let http = resp as? HTTPURLResponse, http.statusCode >= 400 {
            throw NSError(domain: "LiveRecorder", code: http.statusCode,
                          userInfo: [NSLocalizedDescriptionKey: "站点返回 \(http.statusCode)"])
        }
        return data
    }

    /// Plugin headers cleaned the same way the player cleans them
    /// before registering with the proxy.
    private nonisolated func cleanedHeaders(_ headers: [String: String],
                                            userAgent: String?) -> [String: String] {
        var out: [String: String] = [:]
        for (key, value) in headers {
            let lower = key.lowercased()
            if lower.hasPrefix("sec-fetch-") || lower == "host"
                || lower == "content-length" || lower == "connection" { continue }
            if out.keys.contains(where: { $0.lowercased() == lower }) { continue }
            out[key] = value
        }
        if let userAgent {
            out = out.filter { $0.key.lowercased() != "user-agent" }
            out["User-Agent"] = userAgent
        }
        return out
    }

    private nonisolated func run(name: String, generation gen: Int, url: URL,
                                 headers: [String: String], userAgent: String?,
                                 session: URLSession, download: Bool = false) async {
        let fmt = DateFormatter()
        fmt.dateFormat = "MMdd-HHmmss"
        // Douyin lines are FLV: recording them raw gives an .flv file
        // AVPlayer cannot decode (回放没画面). Prefer the CDN's HLS
        // sibling of the same stream when it answers with a playlist,
        // so the recording is muxed fMP4/TS with picture+sound; fall
        // back to raw FLV (played back via VLC below) otherwise.
        var url = url
        let mergedEarly = cleanedHeaders(headers, userAgent: userAgent)
        if url.pathExtension.lowercased() == "flv",
           let sibling = KSLocalProxy.hlsSibling(for: url),
           let data = try? await get(sibling, headers: mergedEarly,
                                     userAgent: nil, session: session),
           data.prefix(7) == Data("#EXTM3U".utf8) {
            url = sibling
        }
        let lower = url.absoluteString.lowercased()
        let ext = url.pathExtension.lowercased()
        let knownDirect = ["flv", "mp4", "mov", "m4v", "ts"].contains(ext)
        let fileExt = knownDirect && ext != "ts" ? ext : "mp4"
        let file = Self.directory.appendingPathComponent("\(name)-\(fmt.string(from: Date())).\(fileExt)")
        FileManager.default.createFile(atPath: file.path, contents: nil)
        guard let handle = try? FileHandle(forWritingTo: file) else {
            await finish(generation: gen, message: "录像失败，文件建不了")
            return
        }
        var written: Int64 = 0
        func write(_ data: Data) async {
            guard !data.isEmpty else { return }
            var offset = 0
            while offset < data.count {
                let end = min(offset + 524_288, data.count)
                do {
                    try handle.write(contentsOf: data.subdata(in: offset..<end))
                } catch {
                    return
                }
                offset = end
            }
            written += Int64(data.count)
            await addBytes(Int64(data.count), generation: gen)
        }

        // Separate audio rendition (CB llhls: video-only variants +
        // EXT-X-MEDIA audio). Record it alongside and mux on stop;
        // picking only the video variant was why recordings lost
        // sound after CB switched to direct llhls extraction.
        let audioFile = FileManager.default.temporaryDirectory
            .appendingPathComponent("rec-audio-\(UUID().uuidString).mp4")
        var audioHandle: FileHandle? = nil
        var audioWritten: Int64 = 0
        func writeAudio(_ data: Data) async {
            guard !data.isEmpty else { return }
            if audioHandle == nil {
                FileManager.default.createFile(atPath: audioFile.path, contents: nil)
                audioHandle = try? FileHandle(forWritingTo: audioFile)
            }
            guard let audioHandle else { return }
            do { try audioHandle.write(contentsOf: data) } catch { return }
            audioWritten += Int64(data.count)
            await addBytes(Int64(data.count), generation: gen)
        }

        // HLS through the player's loopback proxy (cached single-use
        // master + plugin headers on every segment). Direct files
        // keep the plain path.
        let merged = cleanedHeaders(headers, userAgent: userAgent)
        func proxiedURL() -> URL? {
            guard KSLocalProxy.shouldProxy(url: url, isLive: true) else { return nil }
            return KSLocalProxy.proxyURL(
                token: KSLocalProxy.register(headers: merged), for: url)
        }

        if knownDirect {
            await directStream(url: url, headers: merged, session: session, write: write, download: download, written: { written })
        } else if lower.contains(".m3u8") {
            if let proxied = proxiedURL() {
                await hlsLoop(playlistURL: proxied, initialText: nil,
                              headers: [:], generation: gen, session: session,
                              write: write, audioWrite: writeAudio, written: { written }, download: download)
            } else {
                await hlsLoop(playlistURL: url, initialText: nil,
                              headers: merged, generation: gen, session: session,
                              write: write, audioWrite: writeAudio, written: { written }, download: download)
            }
        } else {
            // No extension: ST 原画 master looks like this, but so do
            // some direct streams. Probe the origin directly (the
            // proxy buffers unknown URLs whole, which would stall an
            // endless direct stream); playlists then switch to the
            // proxy, direct streams keep flowing from the probe.
            // Never auto-stop: probe/stream failures (background
            // suspension, proxy restart, CDN drop) reconnect and
            // keep recording until 主人 stops it manually.
            while !Task.isCancelled {
            do {
                let (stream, resp) = try await session.bytes(
                    for: request(url, headers: merged, userAgent: nil))
                if let http = resp as? HTTPURLResponse, http.statusCode >= 400 {
                    throw NSError(domain: "LiveRecorder", code: http.statusCode, userInfo: nil)
                }
                var iterator = stream.makeAsyncIterator()
                var prefix = Data()
                while prefix.count < 65_536, let byte = try await iterator.next() {
                    prefix.append(byte)
                    if prefix.count == 7, prefix != Data("#EXTM3U".utf8) { break }
                }
                if prefix.starts(with: Data("#EXTM3U".utf8)) {
                    var data = prefix
                    while data.count < 4_194_304, let byte = try await iterator.next() {
                        data.append(byte)
                    }
                    if let proxied = proxiedURL() {
                        await hlsLoop(playlistURL: proxied, initialText: nil,
                                      headers: [:], generation: gen, session: session,
                                      write: write, audioWrite: writeAudio, written: { written }, download: download)
                    } else {
                        await hlsLoop(playlistURL: url,
                                      initialText: String(data: data, encoding: .utf8),
                                      headers: merged, generation: gen, session: session,
                                      write: write, audioWrite: writeAudio, written: { written }, download: download)
                    }
                    // 下载模式 HLS 下完就结束,别循环重探重下。
                    if download { break }
                } else {
                    var buffer = prefix
                    while let byte = try await iterator.next() {
                        if Task.isCancelled { break }
                        buffer.append(byte)
                        if buffer.count >= 262_144 {
                            await write(buffer)
                            buffer = Data()
                        }
                    }
                    await write(buffer)
                    // 下载模式:直链下完(EOF)就结束;录像模式重连继续。
                    if download { break }
                }
            } catch {
                if Task.isCancelled { break }
                // 下载已下了一部分又断:保存已有部分,不重下拼重复数据。
                if download, written > 0 { break }
            }
            if Task.isCancelled { break }
            try? await Task.sleep(nanoseconds: 3_000_000_000)
            }
        }
        try? handle.close()
        try? audioHandle?.close()
        if written == 0 {
            try? FileManager.default.removeItem(at: file)
            try? FileManager.default.removeItem(at: audioFile)
        } else if audioWritten > 0 {
            // Merge separate audio track into the recording.
            if await Self.muxAudio(video: file, audio: audioFile) {
                try? FileManager.default.removeItem(at: audioFile)
            } else {
                // Mux failed: keep the sound as its own file next to
                // the video instead of throwing it away.
                let dest = file.deletingPathExtension()
                    .appendingPathExtension("m4a")
                try? FileManager.default.moveItem(at: audioFile, to: dest)
            }
            Self.renameByContent(file)
        } else {
            try? FileManager.default.removeItem(at: audioFile)
            Self.renameByContent(file)
        }
        // 合并完才报录好,免得主人点开还没合并的无声文件。
        await MainActor.run {
            let doneMessage = written > 0
                ? (download ? "下载好了，在底部「录像」" : "录好了，在底部「录像」")
                : "没录到画面，流可能被拦了"
            if self.lastMessage == "正在合并声音…" || !Task.isCancelled {
                self.lastMessage = doneMessage
            }
            self.finish(generation: gen, message: doneMessage)
        }
    }

    /// Merge a separately recorded audio track into the video file
    /// (passthrough, no re-encode). Returns false if either side has
    /// no readable track or export fails.
    private nonisolated static func muxAudio(video: URL, audio: URL) async -> Bool {
        let videoAsset = AVURLAsset(url: video)
        let audioAsset = AVURLAsset(url: audio)
        guard let videoTrack = try? await videoAsset.loadTracks(withMediaType: .video).first,
              let audioTrack = try? await audioAsset.loadTracks(withMediaType: .audio).first
        else { return false }
        let composition = AVMutableComposition()
        guard let compVideo = composition.addMutableTrack(
                withMediaType: .video, preferredTrackID: kCMPersistentTrackID_Invalid),
              let compAudio = composition.addMutableTrack(
                withMediaType: .audio, preferredTrackID: kCMPersistentTrackID_Invalid)
        else { return false }
        // 拼接fMP4的asset duration经常只有首段时长,按min截断会把
        // 录像剪到几秒。用各轨自己的timeRange全长插入。
        let videoRange = (try? await videoTrack.load(.timeRange)) ?? .zero
        let audioRange = (try? await audioTrack.load(.timeRange)) ?? .zero
        guard videoRange.duration.seconds > 0, audioRange.duration.seconds > 0
        else { return false }
        do {
            try compVideo.insertTimeRange(videoRange, of: videoTrack, at: .zero)
            try compAudio.insertTimeRange(audioRange, of: audioTrack, at: .zero)
        } catch { return false }
        if let transform = try? await videoTrack.load(.preferredTransform) {
            compVideo.preferredTransform = transform
        }
        let out = FileManager.default.temporaryDirectory
            .appendingPathComponent("rec-mux-\(UUID().uuidString).mp4")
        guard let exporter = AVAssetExportSession(
            asset: composition, presetName: AVAssetExportPresetPassthrough)
        else { return false }
        exporter.outputURL = out
        exporter.outputFileType = .mp4
        exporter.shouldOptimizeForNetworkUse = false
        await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
            exporter.exportAsynchronously { cont.resume() }
        }
        guard exporter.status == .completed,
              let size = try? FileManager.default.attributesOfItem(atPath: out.path)[.size] as? Int64,
              size > 0 else {
            try? FileManager.default.removeItem(at: out)
            return false
        }
        do {
            _ = try FileManager.default.replaceItemAt(video, withItemAt: out)
            return true
        } catch {
            try? FileManager.default.removeItem(at: out)
            return false
        }
    }

    /// HLS segments are usually MPEG-TS; concatenating them into a
    /// file named .mp4 makes AVPlayer show no picture (抖音录制没画面).
    /// Rename by sniffed content so playback picks the right engine.
    private nonisolated static func renameByContent(_ file: URL) {
        guard let head = try? FileHandle(forReadingFrom: file).read(upToCount: 564),
              head.count >= 4 else { return }
        let ext: String?
        if head.starts(with: Data("FLV".utf8)) { ext = "flv" }
        else if head[0] == 0x47, head.count > 376, head[188] == 0x47, head[376] == 0x47 { ext = "ts" }
        else { ext = nil }
        guard let ext, file.pathExtension.lowercased() != ext else { return }
        let dest = file.deletingPathExtension().appendingPathExtension(ext)
        try? FileManager.default.moveItem(at: file, to: dest)
    }

    private nonisolated func directStream(
        url: URL, headers: [String: String], session: URLSession,
        write: (Data) async -> Void, download: Bool = false,
        written: () -> Int64 = { 0 }
    ) async {
        // Retry forever until manually stopped (lock-screen drops).
        while !Task.isCancelled {
        do {
            let (stream, resp) = try await session.bytes(
                for: request(url, headers: headers, userAgent: nil))
            if let http = resp as? HTTPURLResponse, http.statusCode >= 400 {
                throw URLError(.badServerResponse)
            }
            var iter = stream.makeAsyncIterator()
            var buffer = Data()
            while let byte = try await iter.next() {
                if Task.isCancelled { break }
                buffer.append(byte)
                if buffer.count >= 262_144 {
                    await write(buffer)
                    buffer = Data()
                }
            }
            await write(buffer)
            // 下载模式:文件下完(EOF)结束。录像模式:流被服务端/
            // 后台网络断开不等于录完,重连续录,只等主人手动停。
            if download || Task.isCancelled { return }
            try? await Task.sleep(nanoseconds: 2_000_000_000)
        } catch {
            if Task.isCancelled { return }
            // 下载已下了一部分又断:保存已有部分,不重下拼重复数据。
            if download, written() > 0 { return }
            try? await Task.sleep(nanoseconds: 3_000_000_000)
        }
        }
    }

    private nonisolated func hlsLoop(
        playlistURL startURL: URL, initialText: String?,
        headers: [String: String], generation gen: Int, session: URLSession,
        write: (Data) async -> Void, audioWrite: (Data) async -> Void,
        written: () -> Int64, download: Bool = false
    ) async {
        var playlistURL = startURL
        var audioPlaylistURL: URL? = nil
        var pendingText = initialText
        var doneSet = Set<String>()
        var doneOrder: [String] = []
        var audioDoneSet = Set<String>()
        var audioDoneOrder: [String] = []
        var failures = 0

        func fetchPlaylist(_ url: URL) async -> String? {
            guard let data = try? await get(url, headers: headers, userAgent: nil, session: session),
                  let decoded = String(data: data, encoding: .utf8),
                  decoded.contains("#EXTM3U") else { return nil }
            return decoded
        }

        // Download new segments of one media playlist; returns
        // (gotAny, endList).
        func downloadSegments(text: String, base: URL,
                              done: inout Set<String>, order: inout [String],
                              sink: (Data) async -> Void) async -> (Bool, Bool, Bool) {
            var segments: [(URL, String?)] = []
            var pendingRange: String? = nil
            for line in text.split(separator: "\n") {
                let l = String(line).trimmingCharacters(in: .whitespaces)
                if l.hasPrefix("#EXT-X-MAP") {
                    if let r = l.range(of: "URI=\""),
                       let end = l[r.upperBound...].firstIndex(of: "\""),
                       let u = URL(string: String(l[r.upperBound..<end]),
                                   relativeTo: base)?.absoluteURL {
                        segments.append((u, Self.byteRange(in: l)))
                    }
                } else if l.hasPrefix("#EXT-X-BYTERANGE:") {
                    pendingRange = Self.byteRangeValue(String(l.dropFirst("#EXT-X-BYTERANGE:".count)))
                } else if !l.isEmpty, !l.hasPrefix("#"),
                          let u = URL(string: l, relativeTo: base)?.absoluteURL {
                    segments.append((u, pendingRange))
                    pendingRange = nil
                }
            }
            var gotAny = false
            for (u, range) in segments {
                if Task.isCancelled { return (gotAny, false, false) }
                let key = u.absoluteString + (range ?? "")
                if done.contains(key) { continue }
                if let seg = try? await get(u, headers: headers, userAgent: nil, range: range, session: session) {
                    done.insert(key)
                    order.append(key)
                    if order.count > 4000 {
                        for old in order.prefix(2000) { done.remove(old) }
                        order.removeFirst(2000)
                    }
                    await sink(seg)
                    gotAny = true
                }
            }
            let complete = segments.allSatisfy { done.contains($0.0.absoluteString + ($0.1 ?? "")) }
            return (gotAny, text.contains("#EXT-X-ENDLIST"), complete)
        }

        while !Task.isCancelled {
            let text: String
            if let pending = pendingText {
                text = pending
                pendingText = nil
            } else if let fetched = await fetchPlaylist(playlistURL) {
                text = fetched
            } else {
                if Task.isCancelled { return }
                // Never auto-stop on fetch failures: lock-screen
                // suspension / proxy restart makes playlists fail
                // for a while, then they recover. Keep retrying
                // with backoff until 主人 stops it manually.
                failures += 1
                let wait = min(2.0 * Double(failures), 10.0)
                try? await Task.sleep(nanoseconds: UInt64(wait * 1_000_000_000))
                continue
            }

            if text.contains("#EXT-X-STREAM-INF") {
                // Master: highest-bandwidth variant, plus its separate
                // audio rendition when the variant itself carries no
                // audio codec (CB llhls). Recording only the variant
                // gave silent recordings; audio is recorded alongside
                // and muxed in on stop.
                var audioRenditions: [String: URL] = [:]
                var variants: [(bw: Int, url: URL, audioGroup: String?, hasAudioCodec: Bool)] = []
                var bw = 0
                var audioGroup: String? = nil
                var hasAudioCodec = false
                for line in text.split(separator: "\n") {
                    let l = String(line).trimmingCharacters(in: .whitespaces)
                    if l.hasPrefix("#EXT-X-MEDIA:") {
                        if l.contains("TYPE=AUDIO"),
                           let group = Self.attribute("GROUP-ID", in: l),
                           let uri = Self.attribute("URI", in: l),
                           let u = URL(string: uri, relativeTo: playlistURL)?.absoluteURL {
                            audioRenditions[group] = u
                        }
                    } else if l.hasPrefix("#EXT-X-STREAM-INF") {
                        bw = 0
                        if let r = l.range(of: "BANDWIDTH=") {
                            bw = Int(l[r.upperBound...].prefix { $0.isNumber }) ?? 0
                        }
                        audioGroup = Self.attribute("AUDIO", in: l)
                        let codecs = Self.attribute("CODECS", in: l) ?? ""
                        hasAudioCodec = codecs.contains("mp4a") || codecs.contains("ac-3")
                            || codecs.contains("ec-3")
                    } else if !l.isEmpty, !l.hasPrefix("#"),
                              let u = URL(string: l, relativeTo: playlistURL)?.absoluteURL {
                        variants.append((bw, u, audioGroup, hasAudioCodec))
                    }
                }
                guard let best = variants.max(by: { $0.bw < $1.bw }) else {
                    failures += 1
                    try? await Task.sleep(nanoseconds: 3_000_000_000)
                    continue
                }
                // CB llhls的CODECS里写着mp4a但音频是单独rendition,
                // 按hasAudioCodec判断就不录音频了(录像没声音)。
                // 只要有EXT-X-MEDIA音频就录,合并时只取画面轨+这条声轨。
                _ = best.hasAudioCodec
                audioPlaylistURL = best.audioGroup.flatMap { audioRenditions[$0] }
                    ?? audioRenditions.values.first
                playlistURL = best.url
                continue
            }

            let (gotVideo, endList, videoComplete) = await downloadSegments(
                text: text, base: playlistURL,
                done: &doneSet, order: &doneOrder, sink: write)
            var gotAny = gotVideo
            var audioComplete = true
            if let audioURL = audioPlaylistURL,
               let audioText = await fetchPlaylist(audioURL) {
                let (gotAudio, _, complete) = await downloadSegments(
                    text: audioText, base: audioURL,
                    done: &audioDoneSet, order: &audioDoneOrder, sink: audioWrite)
                gotAny = gotAny || gotAudio
                audioComplete = complete
            }
            if gotAny { failures = 0 }
            // 下载模式:VOD 列表 ENDLIST 且分片全下完就结束。
            // 录像模式 ENDLIST 也不自动停:有些平台直播列表带
            // ENDLIST,划后台回来就自己停了。只等主人手动停。
            if download, endList, videoComplete, audioComplete { return }
            try? await Task.sleep(nanoseconds: 2_000_000_000)
        }
    }

    /// Quoted attribute value from an HLS tag line, e.g. AUDIO="aac".
    private nonisolated static func attribute(_ name: String, in line: String) -> String? {
        guard let r = line.range(of: name + "=\""),
              let end = line[r.upperBound...].firstIndex(of: "\"") else { return nil }
        return String(line[r.upperBound..<end])
    }

    /// "BYTERANGE=\"length@offset\"" attribute -> Range header value.
    private nonisolated static func byteRange(in line: String) -> String? {
        guard let r = line.range(of: "BYTERANGE=\""),
              let end = line[r.upperBound...].firstIndex(of: "\"") else { return nil }
        return byteRangeValue(String(line[r.upperBound..<end]))
    }

    private nonisolated static func byteRangeValue(_ value: String) -> String? {
        let parts = value.split(separator: "@")
        guard let length = Int(parts[0]), length > 0 else { return nil }
        let offset = parts.count > 1 ? (Int(parts[1]) ?? 0) : 0
        return "bytes=\(offset)-\(offset + length - 1)"
    }
}


/// 播放页录制指示：小号半透明深色胶囊（红点闪烁 + 时长·大小 + 停止键），
/// 可拖到播放区任意位置，位置记住。之前整条大红胶囊太扎眼也挡画面。
struct LiveRecordingBadge: View {
    @ObservedObject private var recorder = LiveRecorder.shared
    @State private var blink = false
    // Normalised centre position inside the player area; default
    // top-leading, clear of the status bar / Dynamic Island.
    @AppStorage("liveRecordingBadgeX") private var storedX = 0.16
    @AppStorage("liveRecordingBadgeY") private var storedY = 0.10
    @State private var dragOffset: CGSize = .zero
    @State private var dragMaxMoved: CGFloat = 0
    @State private var dragStartedAt: Date? = nil

    var body: some View {
        GeometryReader { geometry in
            let size = geometry.size
            Group {
                if recorder.isRecording {
                    // Gesture/contentShape BEFORE .position: position()
                    // expands the view to fill the whole player area,
                    // so a Capsule contentShape after it made the
                    // entire screen the capsule's hit area -- tapping
                    // anywhere blank stopped the recording and the
                    // capsule vanished (主人录屏). Only the capsule
                    // itself may receive this gesture; taps elsewhere
                    // must neither stop recording nor hide it.
                    capsule
                        .contentShape(Capsule())
                        // One gesture decides: a real drag moves the
                        // capsule and must NOT stop recording; only a
                        // near-zero-movement tap stops. Simultaneous
                        // tap+drag fired the tap on drag end, so every
                        // move attempt stopped the recording.
                        .gesture(
                            DragGesture(minimumDistance: 0, coordinateSpace: .global)
                                .onChanged { value in
                                    if dragStartedAt == nil { dragStartedAt = Date() }
                                    dragOffset = value.translation
                                    dragMaxMoved = max(dragMaxMoved, hypot(
                                        value.translation.width,
                                        value.translation.height))
                                }
                                .onEnded { value in
                                    // 明确点按才停:全程位移<14pt且
                                    // 按下<0.4秒。拖出去又拖回来、
                                    // 手指抖动、慢拖都不停(太灵敏)。
                                    let moved = max(dragMaxMoved, hypot(
                                        value.translation.width,
                                        value.translation.height))
                                    let held = dragStartedAt.map {
                                        Date().timeIntervalSince($0)
                                    } ?? 0
                                    dragMaxMoved = 0
                                    dragStartedAt = nil
                                    if moved < 14 && held < 0.4 {
                                        dragOffset = .zero
                                        recorder.stop()
                                    } else {
                                        let centre = clampedCentre(in: size)
                                        storedX = Double(centre.x / max(size.width, 1))
                                        storedY = Double(centre.y / max(size.height, 1))
                                        dragOffset = .zero
                                    }
                                }
                        )
                        .position(clampedCentre(in: size))
                }
            }
            .frame(width: size.width, height: size.height)
            .overlay(alignment: .top) {
                // Recording feedback must be visible: lastMessage was
                // written but displayed nowhere, so tapping 开始录像
                // (or a failed start) looked like no reaction at all.
                if !recorder.isRecording, let message = recorder.lastMessage {
                    Text(message)
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 12).padding(.vertical, 7)
                        .background(Color.black.opacity(0.65), in: Capsule())
                        .padding(.top, 54)
                        .allowsHitTesting(false)
                        .task(id: message) {
                            try? await Task.sleep(nanoseconds: 2_500_000_000)
                            if recorder.lastMessage == message {
                                recorder.lastMessage = nil
                            }
                        }
                }
            }
        }
        .accessibilityLabel(recorder.isRecording ? "录制中 \(recorder.statusText)" : (recorder.lastMessage ?? ""))
    }

    private var capsule: some View {
        // TimelineView drives the clock: relying on the recorder's
        // @Published seconds left the capsule stuck at 00:00 on
        // device (recording itself worked, display never ticked).
        TimelineView(.periodic(from: .now, by: 1)) { context in
            HStack(spacing: 6) {
                Circle().fill(.red).frame(width: 8, height: 8)
                    .opacity(blink ? 0.25 : 1)
                Text("录制中 \(elapsedText(at: context.date))")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(.white)
                    .monospacedDigit()
            }
        }
        .padding(.horizontal, 10).padding(.vertical, 6)
        .background(Color.black.opacity(0.55), in: Capsule())
        .overlay(Capsule().strokeBorder(Color.white.opacity(0.25), lineWidth: 0.5))
        .shadow(color: .black.opacity(0.35), radius: 4, y: 1)
        .onAppear {
            withAnimation(.easeInOut(duration: 0.8).repeatForever(autoreverses: true)) { blink = true }
        }
        .onDisappear { blink = false }
    }

    private func elapsedText(at date: Date) -> String {
        let elapsed = recorder.started.map { max(0, Int(date.timeIntervalSince($0))) }
            ?? recorder.seconds
        return String(format: "%02d:%02d · %.1fMB", elapsed / 60, elapsed % 60,
                      Double(recorder.bytes) / 1_048_576)
    }

    private func clampedCentre(in size: CGSize) -> CGPoint {
        let base = CGPoint(x: storedX * size.width, y: storedY * size.height)
        let moved = CGPoint(x: base.x + dragOffset.width, y: base.y + dragOffset.height)
        // Keep the whole capsule on the player area.
        return CGPoint(
            x: min(max(moved.x, 72), max(size.width - 72, 72)),
            y: min(max(moved.y, 18), max(size.height - 18, 18))
        )
    }
}

private struct LiveRecordingNowRow: View {
    @ObservedObject private var recorder = LiveRecorder.shared
    var onStop: () -> Void
    var body: some View {
        HStack(spacing: 8) {
            Circle().fill(.red).frame(width: 10, height: 10)
            Text("正在录像 \(recorder.recordingName ?? "") · \(recorder.statusText)")
            Spacer()
            Button("停止") { recorder.stop(); onStop() }
                .buttonStyle(.borderedProminent)
                .tint(.red)
        }
    }
}

private struct LiveRecordingStorageBar: View {
    @ObservedObject private var recorder = LiveRecorder.shared
    let items: [LiveRecordingFile]
    var body: some View {
        let base = items.reduce(Int64(0)) { $0 + $1.size }
        let recorded = recorder.isRecording
            ? max(base, base - (items.first?.size ?? 0) + recorder.bytes)
            : base
        HStack(spacing: 6) {
            Image(systemName: "internaldrive")
            Text("录像占用 \(formatBytes(recorded))")
            if recorder.isRecording {
                Text("· 录制中 +\(formatBytes(recorder.bytes))")
                    .foregroundStyle(.red)
            }
            Spacer()
            if let free = freeSpace {
                Text("手机剩余 \(formatBytes(free))")
                    .foregroundStyle(.secondary)
            }
        }
        .font(.footnote)
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
        .background(.bar)
    }
    private func formatBytes(_ bytes: Int64) -> String {
        let mb = Double(bytes) / 1_048_576
        if mb >= 1024 { return String(format: "%.2fGB", mb / 1024) }
        return String(format: "%.1fMB", mb)
    }
    private var freeSpace: Int64? {
        try? LiveRecorder.directory.resourceValues(
            forKeys: [.volumeAvailableCapacityForImportantUsageKey]
        ).volumeAvailableCapacityForImportantUsage
    }
}

/// 录像缩略图：取第1秒画面，取不到（FLV/TS）显示占位图标。
private struct RecordingThumbnail: View {
    let url: URL
    @State private var image: UIImage? = nil
    @State private var durationText: String? = nil
    var body: some View {
        ZStack {
            RoundedRectangle(cornerRadius: 8).fill(Color.black.opacity(0.85))
            if let image {
                Image(uiImage: image).resizable().scaledToFill()
            }
            Image(systemName: "play.circle")
                .font(.system(size: 26)).foregroundStyle(.white)
                .shadow(radius: 3)
            if let durationText {
                Text(durationText)
                    .font(.system(size: 10, weight: .semibold)).foregroundStyle(.white)
                    .padding(.horizontal, 5).padding(.vertical, 2)
                    .background(Color.black.opacity(0.65), in: Capsule())
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottomTrailing)
                    .padding(4)
            }
        }
        .frame(width: 96, height: 54)
        .clipShape(RoundedRectangle(cornerRadius: 8))
        .task(id: url) {
            let asset = AVURLAsset(url: url)
            let gen = AVAssetImageGenerator(asset: asset)
            gen.appliesPreferredTrackTransform = true
            gen.maximumSize = CGSize(width: 320, height: 180)
            if let dur = try? await asset.load(.duration), dur.seconds.isFinite, dur.seconds > 0 {
                let t = Int(dur.seconds)
                durationText = String(format: "%02d:%02d", t / 60, t % 60)
            }
            if let cg = try? await gen.image(
                at: CMTime(seconds: 1, preferredTimescale: 600)).image {
                image = UIImage(cgImage: cg)
            }
        }
    }
}

struct LiveRecordingsView: View {
    // Boolean only; per-segment ticks live in the small subviews below
    // so the list (and its 停止 button) is not rebuilt every segment.
    @State private var isRecording = false
    @State private var items: [LiveRecordingFile] = []
    @State private var playing: LiveRecordingFile? = nil
    @State private var message: String? = nil
    @State private var selecting = false
    @State private var selected: Set<URL> = []
    // 标签:文件名 -> 标签列表,存 Recordings/recording-tags.json
    @State private var tagMap: [String: [String]] = [:]
    @State private var filterTag: String? = nil
    @State private var tagEditingURLs: [URL] = []
    private static let untaggedFilter = "\u{0}untagged"

    private var allTags: [(tag: String, count: Int)] {
        var counts: [String: Int] = [:]
        for item in items {
            for tag in tagMap[item.url.lastPathComponent] ?? [] {
                counts[tag, default: 0] += 1
            }
        }
        return counts.map { (tag: $0.key, count: $0.value) }
            .sorted { $0.count != $1.count ? $0.count > $1.count : $0.tag < $1.tag }
    }

    private var filteredItems: [LiveRecordingFile] {
        guard let filterTag else { return items }
        if filterTag == Self.untaggedFilter {
            return items.filter { (tagMap[$0.url.lastPathComponent] ?? []).isEmpty }
        }
        return items.filter { (tagMap[$0.url.lastPathComponent] ?? []).contains(filterTag) }
    }

    var body: some View {
        List {
            VPSRecordingsSection(onDownloaded: reload)
            if isRecording {
                Section { LiveRecordingNowRow(onStop: reloadSoon) }
            }
            if items.isEmpty {
                Section {
                    Text("还没录像，直播间点「···」选「开始录像」")
                        .foregroundStyle(.secondary)
                }
            } else {
                Section {
                    tagFilterBar
                        .listRowInsets(EdgeInsets(top: 6, leading: 12, bottom: 6, trailing: 12))
                }
                Section("共 \(filteredItems.count) 个 · \(totalSize)") {
                    if filteredItems.isEmpty {
                        Text("这个标签下还没录像")
                            .foregroundStyle(.secondary)
                    }
                    ForEach(filteredItems) { item in
                        HStack(spacing: 12) {
                            if selecting {
                                Image(systemName: selected.contains(item.url)
                                      ? "checkmark.circle.fill" : "circle")
                                    .font(.system(size: 24))
                                    .foregroundStyle(selected.contains(item.url) ? .orange : .secondary)
                            }
                            RecordingThumbnail(url: item.url)
                            VStack(alignment: .leading, spacing: 2) {
                                Text(item.name).lineLimit(1)
                                Text("\(item.date.formatted(date: .abbreviated, time: .shortened)) · \(String(format: "%.1fMB", Double(item.size) / 1_048_576))")
                                    .font(.footnote)
                                    .foregroundStyle(.secondary)
                                let tags = tagMap[item.url.lastPathComponent] ?? []
                                if !tags.isEmpty {
                                    HStack(spacing: 4) {
                                        ForEach(tags, id: \.self) { tag in
                                            Text(tag)
                                                .font(.caption2.weight(.medium))
                                                .foregroundStyle(.orange)
                                                .padding(.horizontal, 7)
                                                .padding(.vertical, 2)
                                                .background(Color.orange.opacity(0.14), in: Capsule())
                                        }
                                    }
                                    .lineLimit(1)
                                }
                            }
                            Spacer()
                            ShareLink(item: item.url) {
                                Image(systemName: "square.and.arrow.up")
                            }
                        }
                        .contentShape(Rectangle())
                        .onTapGesture {
                            if selecting {
                                if selected.contains(item.url) { selected.remove(item.url) }
                                else { selected.insert(item.url) }
                            } else { playing = item }
                        }
                        .contextMenu {
                            Button { tagEditingURLs = [item.url] } label: {
                                Label("打标签", systemImage: "tag")
                            }
                            Button { saveToAlbum(item) } label: {
                                Label("存到相册", systemImage: "square.and.arrow.down")
                            }
                            Button(role: .destructive) {
                                deleteItems([item.url])
                            } label: {
                                Label("删掉", systemImage: "trash")
                            }
                        }
                        .swipeActions(edge: .leading) {
                            Button { tagEditingURLs = [item.url] } label: {
                                Label("标签", systemImage: "tag")
                            }
                            .tint(.orange)
                        }
                        .swipeActions {
                            Button(role: .destructive) {
                                deleteItems([item.url])
                            } label: { Label("删掉", systemImage: "trash") }
                        }
                    }
                }
            }
        }
        .navigationTitle(selecting ? "已选 \(selected.count) 个" : "我的录像")
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                if selecting {
                    Button(selected.count == items.count ? "全不选" : "全选") {
                        selected = selected.count == items.count ? [] : Set(items.map(\.url))
                    }
                }
            }
            ToolbarItem(placement: .topBarTrailing) {
                Button(selecting ? "完成" : "选择") {
                    selecting.toggle()
                    if !selecting { selected = [] }
                }
            }
        }
        .navigationBarTitleDisplayMode(.inline)
        .safeAreaInset(edge: .bottom) {
            HStack(spacing: 10) {
                storageBar
                if selecting {
                    Button {
                        tagEditingURLs = Array(selected)
                    } label: {
                        Label("打标签 (\(selected.count))", systemImage: "tag")
                            .font(.system(size: 15, weight: .bold)).foregroundStyle(.white)
                            .padding(.horizontal, 16).padding(.vertical, 10)
                            .background(Color.orange, in: Capsule())
                    }
                    .disabled(selected.isEmpty)
                    Button(role: .destructive) {
                        deleteItems(Array(selected))
                        selected = []; selecting = false
                    } label: {
                        Label("删除 (\(selected.count))", systemImage: "trash")
                            .font(.system(size: 15, weight: .bold)).foregroundStyle(.white)
                            .padding(.horizontal, 16).padding(.vertical, 10)
                            .background(Color.red, in: Capsule())
                    }
                    .disabled(selected.isEmpty)
                    .padding(.trailing, 12)
                }
            }
            .background(.bar)
        }
        .onAppear { reload() }
        .onReceive(LiveRecorder.shared.isRecordingPublisher) { isRecording = $0 }
        .fullScreenCover(item: $playing) { item in
            LiveRecordingPlayer(file: item)
        }
        .sheet(isPresented: Binding(
            get: { !tagEditingURLs.isEmpty },
            set: { if !$0 { tagEditingURLs = [] } }
        )) {
            RecordingTagEditView(
                urls: tagEditingURLs,
                tagMap: tagMap,
                allTags: allTags.map(\.tag)
            ) { updated in
                tagMap = updated
                saveTags()
                if let filterTag, filterTag != Self.untaggedFilter,
                   !allTags.contains(where: { $0.tag == filterTag }) {
                    self.filterTag = nil
                }
            }
        }
        .alert("录像", isPresented: Binding(get: { message != nil }, set: { if !$0 { message = nil } })) {
            Button("好", role: .cancel) {}
        } message: {
            Text(message ?? "")
        }
    }

    private var totalSize: String {
        String(format: "%.1fMB", Double(items.reduce(0) { $0 + $1.size }) / 1_048_576)
    }

    /// 底部占用显示：录像总占用（含正在录的）+ 手机剩余空间。
    private var storageBar: some View {
        LiveRecordingStorageBar(items: items)
    }

    private static func formatBytes(_ bytes: Int64) -> String {
        let mb = Double(bytes) / 1_048_576
        if mb >= 1024 { return String(format: "%.2fGB", mb / 1024) }
        return String(format: "%.1fMB", mb)
    }

    private static var freeSpace: Int64? {
        let url = LiveRecorder.directory
        let values = try? url.resourceValues(
            forKeys: [.volumeAvailableCapacityForImportantUsageKey])
        return values?.volumeAvailableCapacityForImportantUsage
    }

    private var tagFilterBar: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                filterChip("全部", count: items.count, value: nil)
                filterChip("未打标签",
                           count: items.filter { (tagMap[$0.url.lastPathComponent] ?? []).isEmpty }.count,
                           value: Self.untaggedFilter)
                ForEach(allTags, id: \.tag) { entry in
                    filterChip(entry.tag, count: entry.count, value: entry.tag)
                }
            }
            .padding(.vertical, 2)
        }
    }

    private func filterChip(_ title: String, count: Int, value: String?) -> some View {
        let isSelected = filterTag == value
        return Button {
            filterTag = value
        } label: {
            Text("\(title) \(count)")
                .font(.subheadline.weight(.medium))
                .foregroundStyle(isSelected ? .white : .primary)
                .padding(.horizontal, 12)
                .padding(.vertical, 6)
                .background(isSelected ? Color.orange : Color.secondary.opacity(0.14),
                            in: Capsule())
        }
        .buttonStyle(.plain)
    }

    private static var tagsFileURL: URL {
        LiveRecorder.directory.appendingPathComponent("recording-tags.json")
    }

    private func loadTags() {
        guard let data = try? Data(contentsOf: Self.tagsFileURL),
              let decoded = try? JSONDecoder().decode([String: [String]].self, from: data)
        else { tagMap = [:]; return }
        let existing = Set(items.map { $0.url.lastPathComponent })
        tagMap = decoded.filter { existing.contains($0.key) && !$0.value.isEmpty }
    }

    private func saveTags() {
        guard let data = try? JSONEncoder().encode(tagMap) else { return }
        try? data.write(to: Self.tagsFileURL, options: .atomic)
    }

    private func deleteItems(_ urls: [URL]) {
        for url in urls {
            try? FileManager.default.removeItem(at: url)
            tagMap.removeValue(forKey: url.lastPathComponent)
        }
        saveTags()
        reload()
    }

    private func reloadSoon() {
        DispatchQueue.main.asyncAfter(deadline: .now() + 1) { reload() }
    }

    private func reload() {
        let urls = (try? FileManager.default.contentsOfDirectory(
            at: LiveRecorder.directory,
            includingPropertiesForKeys: [.fileSizeKey, .creationDateKey])) ?? []
        items = urls.filter { ["mp4", "mov", "flv", "ts", "m4a"].contains($0.pathExtension.lowercased()) }
            .compactMap { u in
                let v = try? u.resourceValues(forKeys: [.fileSizeKey, .creationDateKey])
                return LiveRecordingFile(url: u, date: v?.creationDate ?? Date(),
                                         size: Int64(v?.fileSize ?? 0))
            }
            .sorted { $0.date > $1.date }
        loadTags()
        if let filterTag, filterTag != Self.untaggedFilter,
           !allTags.contains(where: { $0.tag == filterTag }) {
            self.filterTag = nil
        }
    }

    private func saveToAlbum(_ item: LiveRecordingFile) {
        PHPhotoLibrary.requestAuthorization(for: .addOnly) { status in
            guard status == .authorized || status == .limited else {
                Task { @MainActor in message = "相册没授权" }
                return
            }
            PHPhotoLibrary.shared().performChanges {
                PHAssetChangeRequest.creationRequestForAssetFromVideo(atFileURL: item.url)
            } completionHandler: { ok, _ in
                Task { @MainActor in message = ok ? "存到相册了" : "存相册失败，这个格式相册可能不支持" }
            }
        }
    }
}

struct LiveRecordingPlayer: View {
    let file: LiveRecordingFile
    @Environment(\.dismiss) private var dismiss
    @State private var player: AVPlayer? = nil
    @State private var vlcPlayer: KSVLCPlayer? = nil
    // 录像回放进度:以前 VLC 路径没有任何控制条,AVPlayer 路径
    // 拼接文件时长不对进度条也不出(主人:没有进度条点击卡顿)。
    // 统一自绘:播放/暂停+进度条+时间,拖动松手才 seek。
    @State private var isPlaying = true
    @State private var current: Double = 0
    @State private var duration: Double = 0
    @State private var scrubbing = false
    @State private var scrubValue: Double = 0
    private var needsVLC: Bool {
        if ["flv", "ts"].contains(file.url.pathExtension.lowercased()) { return true }
        // Old recordings: TS/FLV data saved under .mp4 (抖音) --
        // AVPlayer gives black picture, VLC decodes it.
        guard let head = try? FileHandle(forReadingFrom: file.url).read(upToCount: 564),
              head.count >= 4 else { return false }
        if head.starts(with: Data("FLV".utf8)) { return true }
        return head[0] == 0x47 && head.count > 376 && head[188] == 0x47 && head[376] == 0x47
    }

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()
            VStack(spacing: 0) {
                HStack {
                    Button { dismiss() } label: {
                        Image(systemName: "chevron.down").font(.system(size: 18, weight: .bold))
                    }
                    Text(file.name).lineLimit(1)
                    Spacer()
                    ShareLink(item: file.url) {
                        Image(systemName: "square.and.arrow.up")
                    }
                }
                .foregroundStyle(.white)
                .padding(.horizontal, 16)
                .padding(.vertical, 10)
                if needsVLC {
                    if let vlcPlayer {
                        VLCRecordingView(player: vlcPlayer)
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                    }
                } else if let player {
                    RecordingAVView(player: player)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
                controls
            }
        }
        .task {
            // 每0.5秒刷进度;时长取不到时用文件估算兜底显示。
            while !Task.isCancelled {
                if !scrubbing {
                    if let vlcPlayer {
                        current = vlcPlayer.currentPlaybackTime
                        if vlcPlayer.duration > 0 { duration = vlcPlayer.duration }
                        isPlaying = vlcPlayer.isPlaying
                    } else if let player {
                        current = player.currentTime().seconds
                        if let d = player.currentItem?.duration.seconds,
                           d.isFinite, d > 0 { duration = d }
                        isPlaying = player.timeControlStatus == .playing
                    }
                }
                try? await Task.sleep(nanoseconds: 500_000_000)
            }
        }
        .onAppear {
            if needsVLC {
                // AVPlayer cannot decode FLV/TS recordings (black
                // picture); VLC can.
                let options = KSOptions()
                options.isLive = false
                options.isAutoPlay = true
                let p = KSVLCPlayer(url: file.url, options: options, formatContext: nil)
                vlcPlayer = p
                p.prepareToPlay()
                p.play()
            } else {
                let p = AVPlayer(url: file.url)
                player = p
                p.play()
            }
        }
        .onDisappear {
            player?.pause()
            vlcPlayer?.stop()
            vlcPlayer = nil
        }
    }

    private var controls: some View {
        HStack(spacing: 12) {
            Button {
                if isPlaying {
                    player?.pause(); vlcPlayer?.pause()
                } else {
                    player?.play(); vlcPlayer?.play()
                }
                isPlaying.toggle()
            } label: {
                Image(systemName: isPlaying ? "pause.fill" : "play.fill")
                    .font(.system(size: 20)).frame(width: 36, height: 36)
            }
            Text(timeText(scrubbing ? scrubValue : current))
                .font(.system(size: 12)).monospacedDigit()
            Slider(
                value: Binding(
                    get: { scrubbing ? scrubValue : current },
                    set: { scrubValue = $0 }),
                in: 0...max(duration, 1),
                onEditingChanged: { editing in
                    scrubbing = editing
                    if editing { scrubValue = current }
                    else { seek(to: scrubValue) }
                })
            Text(timeText(duration))
                .font(.system(size: 12)).monospacedDigit()
        }
        .foregroundStyle(.white)
        .padding(.horizontal, 16).padding(.vertical, 10)
        .background(Color.black.opacity(0.85))
    }

    private func seek(to seconds: Double) {
        current = seconds
        if let vlcPlayer {
            vlcPlayer.seek(time: seconds) { _ in }
            if isPlaying { vlcPlayer.play() }
        } else if let player {
            // 容差seek:精确seek拼接fMP4会卡很久(点击卡顿)。
            player.seek(
                to: CMTime(seconds: seconds, preferredTimescale: 600),
                toleranceBefore: CMTime(seconds: 1, preferredTimescale: 600),
                toleranceAfter: CMTime(seconds: 1, preferredTimescale: 600))
            if isPlaying { player.play() }
        }
    }

    private func timeText(_ seconds: Double) -> String {
        guard seconds.isFinite, seconds > 0 else { return "00:00" }
        let t = Int(seconds)
        return t >= 3600
            ? String(format: "%d:%02d:%02d", t / 3600, t % 3600 / 60, t % 60)
            : String(format: "%02d:%02d", t / 60, t % 60)
    }
}

private struct RecordingAVView: UIViewRepresentable {
    let player: AVPlayer
    func makeUIView(context: Context) -> RecordingAVUIView {
        let view = RecordingAVUIView()
        view.backgroundColor = .black
        view.playerLayer.player = player
        view.playerLayer.videoGravity = .resizeAspect
        return view
    }
    func updateUIView(_ view: RecordingAVUIView, context: Context) {
        view.playerLayer.player = player
    }
}

private final class RecordingAVUIView: UIView {
    override class var layerClass: AnyClass { AVPlayerLayer.self }
    var playerLayer: AVPlayerLayer { layer as! AVPlayerLayer }
}


private struct VLCRecordingView: UIViewRepresentable {
    let player: KSVLCPlayer
    func makeUIView(context: Context) -> UIView {
        player.view.backgroundColor = .black
        player.view.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        return player.view
    }
    func updateUIView(_ view: UIView, context: Context) {}
}


/// 搜索页输入框下面的三个橙色按钮(照主人第一版效果图):
/// 链接粘贴进搜索输入框,点播放/录像/下载。m3u8、mp4、flv 等直链。
/// 播放存到「我的直链」走现有播放器;录像手动停;下载 mp4 下完
/// 自动停,VOD m3u8 分片下完自动停,直播流下载到手动停。
/// 文件都进底部「录像」列表。
struct PasteLinkTextButtons: View {
    @Binding var link: String
    @State private var errorMessage: String? = nil
    @State private var notice: String? = nil
    @State private var busy = false
    var onPlay: (LiveModel) -> Void

    private var linkIsEmpty: Bool {
        link.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 12) {
                actionButton("播放", systemImage: "play.fill") { act(.play) }
                actionButton("录像", systemImage: "video.fill") { act(.record) }
                actionButton("下载", systemImage: "arrow.down.to.line") { act(.download) }
            }
            .disabled(busy || linkIsEmpty)
            .opacity(busy || linkIsEmpty ? 0.45 : 1)
            if let errorMessage {
                Text(errorMessage).font(.footnote).foregroundStyle(.red)
            } else if let notice {
                Text(notice).font(.footnote).foregroundStyle(.green)
            }
        }
        .onChange(of: link) { errorMessage = nil; notice = nil }
    }

    private func actionButton(_ title: String, systemImage: String,
                              action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 6) {
                Image(systemName: systemImage)
                    .font(.system(size: 16, weight: .semibold))
                Text(title)
                    .font(.body.weight(.semibold))
            }
            .foregroundStyle(.orange)
            .frame(maxWidth: .infinity)
            .frame(height: 40)
        }
        .buttonStyle(.plain)
    }

    private enum Action { case play, record, download }

    private func act(_ action: Action) {
        guard !busy else { return }
        let text = link.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else {
            errorMessage = "先把链接粘贴到上面输入框"
            return
        }
        busy = true
        errorMessage = nil
        notice = nil
        Task {
            defer { busy = false }
            // 平台链接/分享口令先走已装插件解析:抖音/快手/B站/虎牙/斗鱼/
            // 小红书/YY/网易CC/淘宝/京东直播间/回放/短视频、CB房间链接等,
            // 整段分享文案原样传给插件,不用主人自己抠链接。
            if let room = try? await ApiManager.fetchSearchWithShareCode(shareCode: text) {
                switch action {
                case .play:
                    onPlay(room)
                case .record, .download:
                    guard let platform = LiveParseJSPlatformManager.platform(for: room.liveType),
                          let playArgs = try? await LiveParseJSPlatformManager.getPlayArgs(
                              platform: platform, roomId: room.roomId, userId: room.userId),
                          !playArgs.isEmpty else {
                        errorMessage = "解析到了房间,但没拿到播放流(可能没开播)"
                        return
                    }
                    let sel = RoomPlaybackResolver.initialSelection(
                        in: playArgs, preferredCdnIndex: 0, preference: .highest)
                    guard playArgs.indices.contains(sel.cdnIndex),
                          playArgs[sel.cdnIndex].qualitys.indices.contains(sel.qualityIndex) else {
                        errorMessage = "解析到了房间,但没拿到播放流(可能没开播)"
                        return
                    }
                    let quality = playArgs[sel.cdnIndex].qualitys[sel.qualityIndex]
                    guard let url = URL(string: quality.url) else {
                        errorMessage = "解析到了房间,但流地址无效"
                        return
                    }
                    LiveRecorder.shared.start(
                        name: room.userName.isEmpty ? room.roomId : room.userName,
                        url: url, headers: quality.headers, userAgent: quality.userAgent,
                        download: action == .download)
                    notice = action == .download
                        ? "开始下载了,下完在底部「录像」"
                        : "开始录像了,底部「录像」里能停、能看"
                }
                return
            }
            guard let address = Self.extractURL(from: text) else {
                errorMessage = "解析不了,检查链接,或先装对应平台插件"
                return
            }
            let result = await UnifiedSourceInputClassifier().resolve(address, mode: .directStream)
            guard case .directStream(let urlString, let title) = result,
                  let url = URL(string: urlString) else {
                errorMessage = "解析不了,检查链接,或先装对应平台插件"
                return
            }
            switch action {
            case .play:
                let bookmark = await StreamBookmarkService.shared.addOrUpdate(title: title, url: urlString)
                onPlay(LiveModel.directStream(from: bookmark))
            case .record:
                LiveRecorder.shared.start(name: title, url: url, headers: nil, userAgent: nil)
                notice = "开始录像了,底部「录像」里能停、能看"
            case .download:
                LiveRecorder.shared.start(name: title, url: url, headers: nil, userAgent: nil, download: true)
                notice = "开始下载了,下完在底部「录像」"
            }
        }
    }

    /// 从粘贴的一段文字里抠出第一条链接(分享文案常带多余文字)。
    private static func extractURL(from text: String) -> String? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let range = trimmed.range(
            of: #"(?:https?|rtmps?|rtsps?|srt)://[^\s<>\"']+"#,
            options: .regularExpression) else { return nil }
        var url = String(trimmed[range])
        while let last = url.last, "，。；、)）]】".contains(last) { url.removeLast() }
        return url.isEmpty ? nil : url
    }
}

/// 给一个或多个录像打标签:已有标签点一下加上/去掉,
/// 输入新标签(多个用空格或逗号隔开)点添加,保存生效。
private struct RecordingTagEditView: View {
    @Environment(\.dismiss) private var dismiss
    let urls: [URL]
    let allTags: [String]
    var onSave: ([String: [String]]) -> Void
    @State private var draft: [String: [String]]
    @State private var newTag = ""

    init(urls: [URL], tagMap: [String: [String]], allTags: [String],
         onSave: @escaping ([String: [String]]) -> Void) {
        self.urls = urls
        self.allTags = allTags
        self.onSave = onSave
        _draft = State(initialValue: tagMap)
    }

    /// 这批录像共同已有的标签
    private var commonTags: [String] {
        guard let first = urls.first else { return [] }
        var result = draft[first.lastPathComponent] ?? []
        for url in urls.dropFirst() {
            let tags = draft[url.lastPathComponent] ?? []
            result = result.filter { tags.contains($0) }
        }
        return result
    }

    var body: some View {
        NavigationStack {
            Form {
                Section(urls.count > 1 ? "给 \(urls.count) 个录像打标签" : "这个录像的标签") {
                    if commonTags.isEmpty {
                        Text("还没标签").foregroundStyle(.secondary)
                    } else {
                        FlowChips(tags: commonTags) { tag in
                            HStack(spacing: 4) {
                                Text(tag)
                                Image(systemName: "xmark")
                                    .font(.caption2.weight(.bold))
                            }
                            .font(.subheadline.weight(.medium))
                            .foregroundStyle(.white)
                            .padding(.horizontal, 12)
                            .padding(.vertical, 6)
                            .background(Color.orange, in: Capsule())
                            .onTapGesture { toggle(tag, add: false) }
                        }
                    }
                    HStack {
                        TextField("新标签,多个用空格隔开", text: $newTag)
                            .autocorrectionDisabled()
                            .submitLabel(.done)
                            .onSubmit(addNewTags)
                        Button("添加", action: addNewTags)
                            .disabled(newTag.trimmingCharacters(in: .whitespaces).isEmpty)
                    }
                }
                let suggestions = allTags.filter { !commonTags.contains($0) }
                if !suggestions.isEmpty {
                    Section("已有标签,点一下加上") {
                        FlowChips(tags: suggestions) { tag in
                            Text(tag)
                                .font(.subheadline.weight(.medium))
                                .foregroundStyle(.orange)
                                .padding(.horizontal, 12)
                                .padding(.vertical, 6)
                                .background(Color.orange.opacity(0.14), in: Capsule())
                                .onTapGesture { toggle(tag, add: true) }
                        }
                    }
                }
            }
            .navigationTitle("打标签")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("保存") {
                        onSave(draft.filter { !$0.value.isEmpty })
                        dismiss()
                    }
                    .fontWeight(.semibold)
                }
            }
        }
        .presentationDetents([.medium, .large])
    }

    private func toggle(_ tag: String, add: Bool) {
        for url in urls {
            var tags = draft[url.lastPathComponent] ?? []
            if add {
                if !tags.contains(tag) { tags.append(tag) }
            } else {
                tags.removeAll { $0 == tag }
            }
            draft[url.lastPathComponent] = tags
        }
    }

    private func addNewTags() {
        let parts = newTag
            .components(separatedBy: CharacterSet(charactersIn: " ,，、"))
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
        for tag in parts { toggle(tag, add: true) }
        newTag = ""
    }
}

/// 标签自动换行排布
private struct FlowChips<Chip: View>: View {
    let tags: [String]
    @ViewBuilder var chip: (String) -> Chip

    var body: some View {
        // 简单分行:按每行约 4 个粗分,长标签自动占位由系统截断
        VStack(alignment: .leading, spacing: 8) {
            ForEach(Array(stride(from: 0, to: tags.count, by: 4)), id: \.self) { start in
                HStack(spacing: 8) {
                    ForEach(tags[start..<min(start + 4, tags.count)], id: \.self) { tag in
                        chip(tag)
                    }
                    Spacer(minLength: 0)
                }
            }
        }
        .padding(.vertical, 4)
    }
}
