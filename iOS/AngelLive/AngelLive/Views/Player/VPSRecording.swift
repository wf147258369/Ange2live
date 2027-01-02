//
//  VPSRecording.swift
//  AngelLive
//
//  VPS 录制:服务器后台录 CB/ST,手机关了也录。录像页顶部卡片
//  (效果图:已连接/剩余空间条/列表下载删除),直播间菜单开始/停止,
//  设置里填服务器地址和密钥。接口见 vps-recorder/api.py。
//

import SwiftUI
import AVKit
import UIKit

enum VPSRecorderSettings {
    static var serverURL: String {
        get { UserDefaults.standard.string(forKey: "vpsRecorderServerURL") ?? "" }
        set { UserDefaults.standard.set(newValue, forKey: "vpsRecorderServerURL") }
    }
    static var token: String {
        get { UserDefaults.standard.string(forKey: "vpsRecorderToken") ?? "" }
        set { UserDefaults.standard.set(newValue, forKey: "vpsRecorderToken") }
    }
    /// 录制上限:0=不限。时长秒,单文件/总占用 GB。
    static var durationLimit: Int {
        get { UserDefaults.standard.integer(forKey: "vpsRecorderDurationLimit") }
        set { UserDefaults.standard.set(newValue, forKey: "vpsRecorderDurationLimit") }
    }
    static var maxFileGB: Double {
        get { UserDefaults.standard.double(forKey: "vpsRecorderMaxFileGB") }
        set { UserDefaults.standard.set(newValue, forKey: "vpsRecorderMaxFileGB") }
    }
    static var maxTotalGB: Double {
        get { UserDefaults.standard.double(forKey: "vpsRecorderMaxTotalGB") }
        set { UserDefaults.standard.set(newValue, forKey: "vpsRecorderMaxTotalGB") }
    }
    static var isConfigured: Bool {
        !serverURL.trimmingCharacters(in: .whitespaces).isEmpty
            && !token.trimmingCharacters(in: .whitespaces).isEmpty
    }
    static var baseURL: URL? {
        var raw = serverURL.trimmingCharacters(in: .whitespacesAndNewlines)
        while raw.hasSuffix("/") { raw.removeLast() }
        if !raw.isEmpty, !raw.contains("://") { raw = "https://" + raw }
        return URL(string: raw)
    }
}

struct VPSStorage: Decodable {
    let total: Int64
    var used: Int64
    var free: Int64
    var recordingsBytes: Int64
    var recordingsCount: Int
    enum CodingKeys: String, CodingKey {
        case total, used, free
        case recordingsBytes = "recordings_bytes"
        case recordingsCount = "recordings_count"
    }
}

struct VPSRunning: Decodable, Identifiable {
    let key: String
    let platform: String
    let name: String
    let elapsed: Int
    let file: String
    let fileSize: Int64
    var id: String { key }
    enum CodingKeys: String, CodingKey {
        case key, platform, name, elapsed, file
        case fileSize = "file_size"
    }
}

struct VPSRecordingItem: Decodable, Identifiable {
    let name: String
    let size: Int64
    let mtime: Int
    var id: String { name }
    var date: Date { Date(timeIntervalSince1970: TimeInterval(mtime)) }
}

private struct VPSListResponse: Decodable {
    let ok: Bool
    let recordings: [VPSRecordingItem]
    let running: [VPSRunning]
    let storage: VPSStorage
}

private struct VPSMessageResponse: Decodable {
    let ok: Bool
    let error: String?
    let key: String?
}

enum VPSClient {
    static func request(_ path: String, method: String = "GET",
                        body: [String: Any]? = nil) async throws -> Data {
        guard let base = VPSRecorderSettings.baseURL else {
            throw NSError(domain: "VPS", code: -1,
                          userInfo: [NSLocalizedDescriptionKey: "先在设置里填 VPS 服务器地址和密钥"])
        }
        var req = URLRequest(url: base.appendingPathComponent(path))
        req.httpMethod = method
        req.timeoutInterval = 60
        req.setValue("Bearer \(VPSRecorderSettings.token)",
                     forHTTPHeaderField: "Authorization")
        if let body {
            req.httpBody = try JSONSerialization.data(withJSONObject: body)
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        }
        let (data, response) = try await URLSession.shared.data(for: req)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        if status == 401 {
            throw NSError(domain: "VPS", code: 401,
                          userInfo: [NSLocalizedDescriptionKey: "密钥不对，检查设置里的密钥"])
        }
        guard (200..<300).contains(status) else {
            let msg = (try? JSONDecoder().decode(VPSMessageResponse.self, from: data))?.error
            throw NSError(domain: "VPS", code: status,
                          userInfo: [NSLocalizedDescriptionKey: msg ?? "服务器返回 \(status)"])
        }
        return data
    }

    static func fetchList() async throws -> (recordings: [VPSRecordingItem],
                                             running: [VPSRunning],
                                             storage: VPSStorage) {
        let data = try await request("api/recordings")
        let decoded = try JSONDecoder().decode(VPSListResponse.self, from: data)
        return (decoded.recordings, decoded.running, decoded.storage)
    }

    static func start(target: String, platform: String) async throws {
        var body: [String: Any] = ["target": target, "platform": platform]
        if VPSRecorderSettings.durationLimit > 0 {
            body["duration"] = VPSRecorderSettings.durationLimit
        }
        if VPSRecorderSettings.maxFileGB > 0 {
            body["max_file_gb"] = VPSRecorderSettings.maxFileGB
        }
        if VPSRecorderSettings.maxTotalGB > 0 {
            body["max_total_gb"] = VPSRecorderSettings.maxTotalGB
        }
        _ = try await request("api/record", method: "POST", body: body)
    }

    static func stop(key: String) async throws {
        _ = try await request("api/stop", method: "POST", body: ["key": key])
    }

    static func delete(name: String) async throws {
        _ = try await request("api/delete", method: "POST", body: ["name": name])
    }

    static func downloadURL(name: String) -> URL? {
        guard let base = VPSRecorderSettings.baseURL else { return nil }
        var components = URLComponents(
            url: base.appendingPathComponent("api/download"),
            resolvingAgainstBaseURL: false)
        components?.queryItems = [
            URLQueryItem(name: "name", value: name),
            URLQueryItem(name: "token", value: VPSRecorderSettings.token),
        ]
        return components?.url
    }

    /// 直播间菜单:VPS 录制。只支持 CB/ST(服务器提取器只认这两个)。
    static func startFromRoom(liveType: String, name: String) {
        let platform: String
        let target: String
        switch liveType {
        case "custom_chaturbate_live":
            platform = "cb"; target = "https://chaturbate.com/\(name)/"
        case "custom_stripchat_live":
            platform = "st"; target = "https://stripchat.com/\(name)"
        default:
            if liveType.contains("douyu") {
                platform = "douyu"; target = "https://www.douyu.com/\(name)"
            } else if liveType.contains("douyin") {
                platform = "douyin"; target = "https://live.douyin.com/\(name)"
            } else {
                LiveRecorder.shared.lastMessage = "VPS 录制只支持 CB/ST/斗鱼/抖音房间"
                return
            }
        }
        guard VPSRecorderSettings.isConfigured else {
            LiveRecorder.shared.lastMessage = "先在设置里填 VPS 服务器地址和密钥"
            return
        }
        LiveRecorder.shared.lastMessage = "VPS 开始录 \(name)…"
        Task { @MainActor in
            do {
                try await start(target: target, platform: platform)
                LiveRecorder.shared.lastMessage = "VPS 录制中 \(name)，手机关了也录"
            } catch {
                LiveRecorder.shared.lastMessage = "VPS 录制失败：\(error.localizedDescription)"
            }
        }
    }

    static func stopFromRoom(liveType: String, name: String) {
        let prefix: String
        switch liveType {
        case "custom_chaturbate_live": prefix = "cb"
        case "custom_stripchat_live": prefix = "st"
        default:
            if liveType.contains("douyu") { prefix = "douyu" }
            else if liveType.contains("douyin") { prefix = "douyin" }
            else {
                LiveRecorder.shared.lastMessage = "VPS 录制只支持 CB/ST/斗鱼/抖音房间"
                return
            }
        }
        Task { @MainActor in
            do {
                try await stop(key: "\(prefix)_\(name)")
                LiveRecorder.shared.lastMessage = "VPS 已停止 \(name)"
            } catch {
                LiveRecorder.shared.lastMessage = "VPS 停止失败：\(error.localizedDescription)"
            }
        }
    }
}

private func vpsFormatBytes(_ bytes: Int64) -> String {
    let gb = Double(bytes) / 1_073_741_824
    if gb >= 1 { return String(format: "%.2fGB", gb) }
    return String(format: "%.1fMB", Double(bytes) / 1_048_576)
}

/// 录像页顶部 VPS 卡片 + VPS 录像列表(效果图)。
struct VPSRecordingsSection: View {
    var onDownloaded: () -> Void = {}

    @State private var recordings: [VPSRecordingItem] = []
    @State private var running: [VPSRunning] = []
    @State private var storage: VPSStorage? = nil
    @State private var connected = false
    @State private var loading = false
    @State private var message: String? = nil
    @State private var showSettings = false
    @State private var playing: VPSRecordingItem? = nil
    @State private var downloading: String? = nil
    /// 正在后台删除的文件名:刷新时别把它们又带回来。
    @State private var pendingDeletes: Set<String> = []

    var body: some View {
        Section {
            card
                .listRowInsets(EdgeInsets(top: 8, leading: 12, bottom: 8, trailing: 12))
            ForEach(recordings) { item in
                HStack(spacing: 12) {
                    ZStack {
                        RoundedRectangle(cornerRadius: 8).fill(Color.black.opacity(0.85))
                        Image(systemName: "play.circle")
                            .font(.system(size: 26)).foregroundStyle(.white)
                    }
                    .frame(width: 96, height: 54)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(item.name).lineLimit(1)
                        Text("\(item.date.formatted(date: .abbreviated, time: .shortened)) · \(vpsFormatBytes(item.size))")
                            .font(.footnote).foregroundStyle(.secondary)
                    }
                    Spacer()
                    Button {
                        download(item)
                    } label: {
                        if downloading == item.name {
                            ProgressView().controlSize(.small)
                        } else {
                            Image(systemName: "arrow.down.circle")
                                .font(.system(size: 22)).foregroundStyle(.orange)
                        }
                    }
                    .buttonStyle(.plain)
                    .disabled(downloading != nil)
                    Button(role: .destructive) {
                        delete(item)
                    } label: {
                        Image(systemName: "trash.circle")
                            .font(.system(size: 22)).foregroundStyle(.red)
                    }
                    .buttonStyle(.plain)
                }
                .contentShape(Rectangle())
                .onTapGesture { playing = item }
            }
        } header: {
            Text("VPS 录制")
        }
        .task { await refresh() }
        .sheet(isPresented: $showSettings) {
            NavigationStack { VPSSettingsView() }
                .onDisappear { Task { await refresh() } }
        }
        .fullScreenCover(item: $playing) { item in
            if let url = VPSClient.downloadURL(name: item.name) {
                VPSRemotePlayer(url: url, title: item.name)
            }
        }
        .alert("VPS 录制", isPresented: Binding(
            get: { message != nil }, set: { if !$0 { message = nil } })) {
            Button("好", role: .cancel) {}
        } message: { Text(message ?? "") }
    }

    private var card: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 10) {
                Image(systemName: "server.rack")
                    .font(.system(size: 20, weight: .semibold))
                    .foregroundStyle(.white)
                    .frame(width: 40, height: 40)
                    .background(Color.orange.gradient, in: RoundedRectangle(cornerRadius: 10))
                Text("VPS 录制").font(.headline)
                Text(connected ? "● 已连接" : "● 未连接")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(connected ? .green : .secondary)
                    .padding(.horizontal, 8).padding(.vertical, 3)
                    .background((connected ? Color.green : Color.secondary).opacity(0.14),
                                in: Capsule())
                Spacer()
                Button("管理 >") { showSettings = true }
                    .font(.subheadline).foregroundStyle(.orange)
                if loading { ProgressView().controlSize(.small) }
            }
            if !VPSRecorderSettings.isConfigured {
                Text("还没填服务器，点管理填地址和密钥")
                    .font(.footnote).foregroundStyle(.secondary)
            } else {
                Text("服务器：\(VPSRecorderSettings.baseURL?.host() ?? VPSRecorderSettings.serverURL)"
                     + (running.isEmpty ? "" : " · 正在录制 ●"))
                    .font(.footnote).foregroundStyle(.secondary)
                    .lineLimit(1)
                ForEach(running) { run in
                    HStack(spacing: 8) {
                        Circle().fill(.red).frame(width: 9, height: 9)
                        Text("\(run.platform.uppercased()) \(run.name) · \(run.elapsed / 60)分钟 · \(vpsFormatBytes(run.fileSize))")
                            .font(.footnote)
                        Spacer()
                        Button("停止") { stop(run) }
                            .font(.footnote.weight(.semibold))
                            .buttonStyle(.borderedProminent).tint(.red)
                            .controlSize(.small)
                    }
                }
                if let storage {
                    HStack {
                        Text("VPS 剩余空间").font(.footnote).foregroundStyle(.secondary)
                        Spacer()
                        Text("\(vpsFormatBytes(storage.free)) / \(vpsFormatBytes(storage.total))")
                            .font(.subheadline.weight(.semibold))
                    }
                    ProgressView(value: storage.total > 0
                                 ? Double(storage.used) / Double(storage.total) : 0)
                        .tint(.orange)
                    HStack {
                        Text("录像占用 \(vpsFormatBytes(storage.recordingsBytes)) · 共 \(storage.recordingsCount) 个")
                            .font(.caption).foregroundStyle(.secondary)
                        Spacer()
                        if storage.total > 0 {
                            Text("剩余 \(Int(Double(storage.free) / Double(storage.total) * 100))%")
                                .font(.caption).foregroundStyle(.orange)
                        }
                    }
                }
            }
        }
        .padding(12)
        .background(Color(.secondarySystemGroupedBackground),
                    in: RoundedRectangle(cornerRadius: 14))
    }

    private func refresh() async {
        guard VPSRecorderSettings.isConfigured else {
            connected = false
            return
        }
        loading = true
        do {
            let result = try await VPSClient.fetchList()
            recordings = result.recordings.filter {
                !pendingDeletes.contains($0.name)
            }
            running = result.running
            storage = result.storage
            connected = true
        } catch {
            connected = false
        }
        loading = false
    }

    private func stop(_ run: VPSRunning) {
        Task { @MainActor in
            do {
                try await VPSClient.stop(key: run.key)
                message = "已停止 \(run.name)"
            } catch {
                message = "停止失败：\(error.localizedDescription)"
            }
            await refresh()
        }
    }

    private func delete(_ item: VPSRecordingItem) {
        // 乐观更新:点删除立刻从列表消失并扣掉占用,后台真删;
        // 隧道一趟约 1 秒,不再等删除+全量刷新两趟才消失。
        guard let index = recordings.firstIndex(where: { $0.name == item.name }),
              !pendingDeletes.contains(item.name) else { return }
        pendingDeletes.insert(item.name)
        withAnimation(.easeOut(duration: 0.2)) {
            _ = recordings.remove(at: index)
            if var current = storage {
                current.recordingsBytes = max(0, current.recordingsBytes - item.size)
                current.recordingsCount = max(0, current.recordingsCount - 1)
                current.free += item.size
                current.used = max(0, current.used - item.size)
                storage = current
            }
        }
        Task { @MainActor in
            do {
                try await VPSClient.delete(name: item.name)
                pendingDeletes.remove(item.name)
                // 成功不全量刷新:列表和占用上面已本地更新。
            } catch {
                pendingDeletes.remove(item.name)
                // 失败恢复原位和占用,再提示。
                if !recordings.contains(where: { $0.name == item.name }) {
                    withAnimation(.easeOut(duration: 0.2)) {
                        recordings.insert(item, at: min(index, recordings.count))
                        if var current = storage {
                            current.recordingsBytes += item.size
                            current.recordingsCount += 1
                            current.free = max(0, current.free - item.size)
                            current.used += item.size
                            storage = current
                        }
                    }
                }
                message = "删除失败：\(error.localizedDescription)"
            }
        }
    }

    private func download(_ item: VPSRecordingItem) {
        guard let url = VPSClient.downloadURL(name: item.name) else { return }
        downloading = item.name
        Task { @MainActor in
            do {
                let (tmp, _) = try await URLSession.shared.download(from: url)
                let dest = LiveRecorder.directory.appendingPathComponent(item.name)
                try? FileManager.default.removeItem(at: dest)
                try FileManager.default.moveItem(at: tmp, to: dest)
                message = "下载好了，在下面本地录像里"
                onDownloaded()
            } catch {
                message = "下载失败：\(error.localizedDescription)"
            }
            downloading = nil
        }
    }
}

private struct VPSRemotePlayer: UIViewControllerRepresentable {
    let url: URL
    let title: String
    @Environment(\.dismiss) private var dismiss

    func makeUIViewController(context: Context) -> AVPlayerViewController {
        let controller = AVPlayerViewController()
        controller.player = AVPlayer(url: url)
        controller.player?.play()
        return controller
    }
    func updateUIViewController(_ controller: AVPlayerViewController, context: Context) {}
}

/// 设置:VPS 服务器地址 + 密钥 + 测试连接。
struct VPSSettingsView: View {
    @Environment(\.dismiss) private var dismiss
    @State private var server = VPSRecorderSettings.serverURL
    @State private var token = VPSRecorderSettings.token
    @State private var durationLimit = VPSRecorderSettings.durationLimit
    @State private var maxFileGB = VPSRecorderSettings.maxFileGB
    @State private var maxTotalGB = VPSRecorderSettings.maxTotalGB
    @State private var testing = false
    @State private var result: String? = nil

    var body: some View {
        Form {
            Section {
                TextField("服务器地址，如 https://xxx.lhr.life", text: $server)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .keyboardType(.URL)
                SecureField("密钥", text: $token)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
            } header: {
                Text("VPS 录制服务器")
            } footer: {
                Text("填服务器地址和密钥，保存后直播间菜单点「VPS 录制」，服务器后台录，手机关了也录。录好的在录像页 VPS 栏播放/下载/删除。")
            }
            Section {
                Picker("录制时长上限", selection: $durationLimit) {
                    Text("不限").tag(0)
                    Text("30分钟").tag(1800)
                    Text("1小时").tag(3600)
                    Text("2小时").tag(7200)
                    Text("4小时").tag(14400)
                    Text("8小时").tag(28800)
                }
                Picker("单文件上限", selection: $maxFileGB) {
                    Text("不限").tag(0.0)
                    Text("1GB").tag(1.0)
                    Text("2GB").tag(2.0)
                    Text("5GB").tag(5.0)
                    Text("10GB").tag(10.0)
                }
                Picker("录像总占用上限", selection: $maxTotalGB) {
                    Text("不限").tag(0.0)
                    Text("10GB").tag(10.0)
                    Text("20GB").tag(20.0)
                    Text("50GB").tag(50.0)
                    Text("100GB").tag(100.0)
                }
            } header: {
                Text("自动停止")
            } footer: {
                Text("到时长或大小上限自动停录。总占用到上限时新录制不会开始，先删旧录像。")
            }
            Section {
                Button {
                    save()
                    test()
                } label: {
                    HStack {
                        Text("保存并测试连接")
                        Spacer()
                        if testing { ProgressView().controlSize(.small) }
                    }
                }
                .disabled(testing)
                if let result {
                    Text(result)
                        .font(.footnote)
                        .foregroundStyle(result.hasPrefix("✅") ? .green : .red)
                }
            }
        }
        .navigationTitle("VPS 录制")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarLeading) {
                Button("关闭") { save(); dismiss() }
            }
        }
        .onDisappear { save() }
    }

    private func save() {
        VPSRecorderSettings.serverURL = server.trimmingCharacters(in: .whitespacesAndNewlines)
        VPSRecorderSettings.token = token.trimmingCharacters(in: .whitespacesAndNewlines)
        VPSRecorderSettings.durationLimit = durationLimit
        VPSRecorderSettings.maxFileGB = maxFileGB
        VPSRecorderSettings.maxTotalGB = maxTotalGB
    }

    private func test() {
        testing = true
        result = nil
        Task { @MainActor in
            do {
                let list = try await VPSClient.fetchList()
                result = "✅ 连上了，剩余 \(vpsFormatBytes(list.storage.free))，录像 \(list.recordings.count) 个"
            } catch {
                result = "连不上：\(error.localizedDescription)"
            }
            testing = false
        }
    }
}
