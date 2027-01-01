//
//  LiveRecording.swift
//  AngelLive
//
//  直播录像：下载当前播放流（HLS 分片 / 直链）保存到本地，可回放、分享、存相册。
//

import SwiftUI
import Combine
import AVKit
import Photos
import UIKit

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
    private var started: Date? = nil
    private var timer: Timer? = nil
    private var bgTask: UIBackgroundTaskIdentifier = .invalid

    var isRecording: Bool { recordingName != nil }
    var statusText: String {
        String(format: "%02d:%02d · %.1fMB", seconds / 60, seconds % 60, Double(bytes) / 1_048_576)
    }

    static var directory: URL {
        let d = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Recordings", isDirectory: true)
        try? FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
        return d
    }

    func start(name: String, url: URL, headers: [String: String]?, userAgent: String?) {
        stop(showMessage: false)
        let safe = name.components(separatedBy: CharacterSet(charactersIn: "/\\:?%*|\"<>"))
            .joined(separator: "-")
        recordingName = safe.isEmpty ? "直播" : safe
        bytes = 0
        seconds = 0
        started = Date()
        timer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
            Task { @MainActor in
                guard let self, let s = self.started else { return }
                self.seconds = Int(Date().timeIntervalSince(s))
            }
        }
        // 后台继续录：Info.plist 已有 audio 后台模式，再申请后台任务时间
        try? AVAudioSession.sharedInstance().setCategory(.playback, mode: .moviePlayback, options: [.mixWithOthers])
        try? AVAudioSession.sharedInstance().setActive(true)
        bgTask = UIApplication.shared.beginBackgroundTask(withName: "live-recording") { [weak self] in
            self?.stop()
        }
        let recordName = recordingName ?? "直播"
        task = Task { [weak self] in
            await self?.run(name: recordName, url: url, headers: headers ?? [:], userAgent: userAgent)
        }
        lastMessage = "开始录像"
    }

    func stop(showMessage: Bool = true) {
        if bgTask != .invalid {
            UIApplication.shared.endBackgroundTask(bgTask)
            bgTask = .invalid
        }
        task?.cancel()
        task = nil
        timer?.invalidate()
        timer = nil
        if recordingName != nil, showMessage {
            lastMessage = bytes > 0 ? "录好了，在底部「录像」" : "没录到画面，流可能被拦了"
        }
        recordingName = nil
        started = nil
    }

    private func request(_ url: URL, headers: [String: String], userAgent: String?) -> URLRequest {
        var req = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 20)
        for (k, v) in headers { req.setValue(v, forHTTPHeaderField: k) }
        if let userAgent, req.value(forHTTPHeaderField: "User-Agent") == nil {
            req.setValue(userAgent, forHTTPHeaderField: "User-Agent")
        }
        return req
    }

    private func get(_ url: URL, headers: [String: String], userAgent: String?) async throws -> Data {
        let (data, resp) = try await URLSession.shared.data(for: request(url, headers: headers, userAgent: userAgent))
        if let http = resp as? HTTPURLResponse, http.statusCode >= 400 {
            throw NSError(domain: "LiveRecorder", code: http.statusCode,
                          userInfo: [NSLocalizedDescriptionKey: "站点返回 \(http.statusCode)"])
        }
        return data
    }

    private func run(name: String, url: URL, headers: [String: String], userAgent: String?) async {
        let fmt = DateFormatter()
        fmt.dateFormat = "MMdd-HHmmss"
        let isHLS = url.absoluteString.lowercased().contains(".m3u8")
        let ext = isHLS ? "mp4" : (url.pathExtension.isEmpty ? "mp4" : url.pathExtension)
        let file = Self.directory.appendingPathComponent("\(name)-\(fmt.string(from: Date())).\(ext)")
        FileManager.default.createFile(atPath: file.path, contents: nil)
        guard let handle = try? FileHandle(forWritingTo: file) else { stop(); return }
        defer { try? handle.close() }

        if !isHLS {
            // flv / mp4 直链：边下边写
            do {
                let (stream, resp) = try await URLSession.shared.bytes(for: request(url, headers: headers, userAgent: userAgent))
                if let http = resp as? HTTPURLResponse, http.statusCode >= 400 { throw URLError(.badServerResponse) }
                var buffer = Data()
                for try await byte in stream {
                    if Task.isCancelled { break }
                    buffer.append(byte)
                    if buffer.count >= 262_144 {
                        try? handle.write(contentsOf: buffer)
                        bytes += Int64(buffer.count)
                        buffer = Data()
                    }
                }
                if !buffer.isEmpty {
                    try? handle.write(contentsOf: buffer)
                    bytes += Int64(buffer.count)
                }
            } catch {}
            if bytes == 0 { try? FileManager.default.removeItem(at: file) }
            return
        }

        // HLS：master 先选最高码率子列表，再轮询分片
        var playlistURL = url
        if let data = try? await get(url, headers: headers, userAgent: userAgent),
           let text = String(data: data, encoding: .utf8), text.contains("#EXT-X-STREAM-INF") {
            var variants: [(Int, URL)] = []
            var bw = 0
            for line in text.split(separator: "\n") {
                let l = String(line).trimmingCharacters(in: .whitespaces)
                if l.hasPrefix("#EXT-X-STREAM-INF") {
                    if let r = l.range(of: "BANDWIDTH=") {
                        bw = Int(l[r.upperBound...].prefix { $0.isNumber }) ?? 0
                    }
                } else if !l.isEmpty, !l.hasPrefix("#"),
                          let u = URL(string: l, relativeTo: url)?.absoluteURL {
                    variants.append((bw, u))
                }
            }
            if let best = variants.max(by: { $0.0 < $1.0 }) { playlistURL = best.1 }
        }

        var done = Set<String>()
        while !Task.isCancelled {
            do {
                let data = try await get(playlistURL, headers: headers, userAgent: userAgent)
                guard let text = String(data: data, encoding: .utf8) else { break }
                var urls: [URL] = []
                for line in text.split(separator: "\n") {
                    let l = String(line).trimmingCharacters(in: .whitespaces)
                    if l.hasPrefix("#EXT-X-MAP"), let r = l.range(of: "URI=\""),
                       let end = l[r.upperBound...].firstIndex(of: "\""),
                       let u = URL(string: String(l[r.upperBound..<end]), relativeTo: playlistURL)?.absoluteURL {
                        urls.append(u)
                    } else if !l.isEmpty, !l.hasPrefix("#"),
                              let u = URL(string: l, relativeTo: playlistURL)?.absoluteURL {
                        urls.append(u)
                    }
                }
                for u in urls where !done.contains(u.absoluteString) {
                    if Task.isCancelled { break }
                    done.insert(u.absoluteString)
                    if let seg = try? await get(u, headers: headers, userAgent: userAgent) {
                        try? handle.write(contentsOf: seg)
                        bytes += Int64(seg.count)
                    }
                }
                if text.contains("#EXT-X-ENDLIST") { break }
            } catch {
                if Task.isCancelled { break }
            }
            try? await Task.sleep(nanoseconds: 2_000_000_000)
        }
        if bytes == 0 { try? FileManager.default.removeItem(at: file) }
    }
}


/// 播放页录制中指示：视频左上角小胶囊，红点 + 录制中 mm:ss · MB，实时更新，停录自动消失。
struct LiveRecordingBadge: View {
    @ObservedObject private var recorder = LiveRecorder.shared
    @State private var blink = false
    var body: some View {
        if recorder.isRecording {
            HStack(spacing: 5) {
                Circle().fill(.red).frame(width: 8, height: 8)
                    .opacity(blink ? 0.35 : 1)
                Text("录制中 \(recorder.statusText)")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(.white)
                    .monospacedDigit()
            }
            .padding(.horizontal, 9).padding(.vertical, 5)
            .background(Color.black.opacity(0.55), in: Capsule())
            .allowsHitTesting(false)
            .accessibilityLabel("录制中 \(recorder.statusText)")
            .onAppear {
                withAnimation(.easeInOut(duration: 0.8).repeatForever(autoreverses: true)) { blink = true }
            }
            .onDisappear { blink = false }
        }
    }
}

struct LiveRecordingsView: View {
    @ObservedObject private var recorder = LiveRecorder.shared
    @State private var items: [LiveRecordingFile] = []
    @State private var playing: LiveRecordingFile? = nil
    @State private var message: String? = nil

    var body: some View {
        List {
            if recorder.isRecording {
                Section {
                    HStack(spacing: 8) {
                        Circle().fill(.red).frame(width: 10, height: 10)
                        Text("正在录像 \(recorder.recordingName ?? "") · \(recorder.statusText)")
                        Spacer()
                        Button("停止") { recorder.stop(); reloadSoon() }
                            .buttonStyle(.borderedProminent)
                            .tint(.red)
                    }
                }
            }
            if items.isEmpty {
                Section {
                    Text("还没录像，直播间点「···」选「开始录像」")
                        .foregroundStyle(.secondary)
                }
            } else {
                Section("共 \(items.count) 个 · \(totalSize)") {
                    ForEach(items) { item in
                        HStack(spacing: 12) {
                            Image(systemName: "play.circle.fill")
                                .font(.system(size: 28))
                                .foregroundStyle(.red)
                            VStack(alignment: .leading, spacing: 2) {
                                Text(item.name).lineLimit(1)
                                Text("\(item.date.formatted(date: .abbreviated, time: .shortened)) · \(String(format: "%.1fMB", Double(item.size) / 1_048_576))")
                                    .font(.footnote)
                                    .foregroundStyle(.secondary)
                            }
                            Spacer()
                            ShareLink(item: item.url) {
                                Image(systemName: "square.and.arrow.up")
                            }
                        }
                        .contentShape(Rectangle())
                        .onTapGesture { playing = item }
                        .contextMenu {
                            Button { saveToAlbum(item) } label: {
                                Label("存到相册", systemImage: "square.and.arrow.down")
                            }
                            Button(role: .destructive) {
                                try? FileManager.default.removeItem(at: item.url)
                                reload()
                            } label: {
                                Label("删掉", systemImage: "trash")
                            }
                        }
                        .swipeActions {
                            Button(role: .destructive) {
                                try? FileManager.default.removeItem(at: item.url)
                                reload()
                            } label: { Label("删掉", systemImage: "trash") }
                        }
                    }
                }
            }
        }
        .navigationTitle("我的录像")
        .navigationBarTitleDisplayMode(.inline)
        .onAppear { reload() }
        .fullScreenCover(item: $playing) { item in
            LiveRecordingPlayer(file: item)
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

    private func reloadSoon() {
        DispatchQueue.main.asyncAfter(deadline: .now() + 1) { reload() }
    }

    private func reload() {
        let urls = (try? FileManager.default.contentsOfDirectory(
            at: LiveRecorder.directory,
            includingPropertiesForKeys: [.fileSizeKey, .creationDateKey])) ?? []
        items = urls.filter { ["mp4", "mov", "flv", "ts"].contains($0.pathExtension.lowercased()) }
            .compactMap { u in
                let v = try? u.resourceValues(forKeys: [.fileSizeKey, .creationDateKey])
                return LiveRecordingFile(url: u, date: v?.creationDate ?? Date(),
                                         size: Int64(v?.fileSize ?? 0))
            }
            .sorted { $0.date > $1.date }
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
                if let player {
                    VideoPlayer(player: player)
                }
            }
        }
        .onAppear {
            let p = AVPlayer(url: file.url)
            player = p
            p.play()
        }
        .onDisappear { player?.pause() }
    }
}
