import Foundation
import AVFoundation
#if canImport(UIKit)
import UIKit
#endif

#if canImport(VLCKit)
import VLCKit

/// Real VLC engine (VLCKit / libvlc, official SPM binary). Unlike AVPlayer it decodes FLV,
/// RTMP-style live containers and AV1/Opus renditions, so plugin lines
/// that are FLV-only play here. HLS still goes through the loopback
/// proxy so plugin request headers are honoured (libvlc only accepts
/// a user-agent/referrer, not arbitrary headers); FLV goes direct
/// with user-agent/referrer options. No PiP (no AVPlayerLayer).
public final class KSVLCPlayer: NSObject, @unchecked Sendable, MediaPlayerProtocol {
    public weak var delegate: (any MediaPlayerDelegate)?
    public var pipController: (any KSPictureInPictureProtocol)?
    public private(set) var options: KSOptions
    public var duration: Double = 0
    public var fileSize: Int64 = 0
    public var naturalSize: CGSize = .zero
    public var chapters: [Chapter] = []
    public var loadState: MediaLoadState = .idle
    public var playbackState: MediaPlaybackState = .idle
    public var playableTime: Double { currentPlaybackTime }
    public var isReadyToPlay: Bool { readyNotified }
    public var seekable: Bool { duration > 0 }
    public var subtitleDataSource: (any ConstantSubtitleDataSource)? { nil }
    public var dynamicInfo = DynamicInfo(metadata: { [:] }, bytesRead: { 0 },
                                         audioBitrate: { 0 }, videoBitrate: { 0 })
    public var ioContext: AbstractAVIOContext? { nil }
    public var allowsExternalPlayback: Bool = false
    public var usesExternalPlaybackWhileExternalScreenIsActive: Bool = false

    public let view: UIView = {
        let view = UIView()
        view.backgroundColor = .black
        return view
    }()

    private let player = VLCMediaPlayer()
    private var url: URL
    private var readyNotified = false
    private var generation = 0
    private var preparedKey: String?
    private var intentionalStop = false
    private var audioOnlyRetried = false

    public var playbackRate: Float {
        get { player.rate }
        set { player.rate = newValue }
    }
    public var playbackVolume: Float {
        get { Float(player.audio?.volume ?? 100) / 100 }
        set { player.audio?.volume = Int32(max(0, min(1, newValue)) * 100) }
    }
    public var isMuted: Bool {
        get { player.audio?.isMuted ?? false }
        set { player.audio?.isMuted = newValue }
    }
    public var isPlaying: Bool { player.isPlaying }
    public var currentPlaybackTime: TimeInterval {
        get { Double(player.time.intValue) / 1000 }
        set { seek(time: newValue) { _ in } }
    }

    public required init(url: URL, options: KSOptions, formatContext: FormatContext?) {
        self.url = url
        self.options = options
        super.init()
        player.delegate = self
        player.drawable = view
    }

    deinit {
        // libvlc stop is asynchronous; releasing the player (and its
        // drawable) mid-stop crashes on room exit. Detach callbacks
        // and keep the player alive briefly past deinit.
        player.delegate = nil
        player.drawable = nil
        player.stop()
        Self.retire(player)
    }

    private static let retireLock = NSLock()
    private static var retiring: [VLCMediaPlayer] = []
    private static func retire(_ player: VLCMediaPlayer) {
        retireLock.lock()
        retiring.append(player)
        retireLock.unlock()
        DispatchQueue.main.asyncAfter(deadline: .now() + 3) {
            retireLock.lock()
            retiring.removeAll { $0 === player }
            retireLock.unlock()
        }
    }

    public func prepareToPlay() {
        // stop() detaches these; restore for reuse.
        player.delegate = self
        player.drawable = view
        let key = url.absoluteString + "|" + options.headers.description
        if preparedKey == key, playbackState != .stopped { return }
        preparedKey = key
        intentionalStop = false
        audioOnlyRetried = false
        generation &+= 1
        readyNotified = false
        loadState = .loading
        delegate?.changeLoadState(player: self)

        var playURL = url
        var headers: [String: String] = [:]
        for (name, value) in options.headers {
            let lower = name.lowercased()
            if lower.hasPrefix("sec-fetch-") || lower == "host" { continue }
            if headers.keys.contains(where: { $0.lowercased() == lower }) { continue }
            headers[name] = value
        }
        if KSLocalProxy.shouldProxy(url: url, isLive: options.isLive),
           let proxyURL = KSLocalProxy.proxyURL(
               token: KSLocalProxy.register(headers: headers), for: url) {
            playURL = proxyURL
        }
        guard let media = VLCMedia(url: playURL) else { return }
        if let userAgent = options.userAgent {
            media.addOption(":http-user-agent=\(userAgent)")
        }
        if let referer = headers.first(where: { $0.key.lowercased() == "referer" })?.value {
            media.addOption(":http-referrer=\(referer)")
        }
        // Live jitter cushion; libvlc default network caching is 1s.
        media.addOption(":network-caching=\(options.isLive == false ? 1000 : 3000)")
        player.media = media
        if options.isAutoPlay { player.play() }
    }

    public func play() {
        if player.media == nil || playbackState == .stopped {
            preparedKey = nil
            prepareToPlay()
        }
        player.play()
        playbackState = .playing
    }

    public func pause() {
        player.pause()
        playbackState = .paused
    }

    public func stop() {
        intentionalStop = true
        generation &+= 1
        preparedKey = nil
        readyNotified = false
        player.delegate = nil
        player.drawable = nil
        // libvlc stop is synchronous and can block/crash on the main
        // thread during room exit, especially with the drawable
        // already detached. Stop on a background queue and keep the
        // player alive past the async stop.
        let retiringPlayer = player
        Self.retire(retiringPlayer)
        DispatchQueue.global(qos: .utility).async {
            retiringPlayer.stop()
        }
        loadState = .idle
        playbackState = .stopped
    }

    public func reset() { stop() }

    public func seek(time: TimeInterval, completion: @escaping @Sendable (Bool) -> Void) {
        player.time = VLCTime(int: Int32(time * 1000))
        completion(true)
    }

    public func replace(playerItem: any PlayerItem, options: KSOptions) {
        if let url = playerItem.url {
            replace(url: url, options: options)
        }
    }

    public func replace(io: Either<URL, AbstractAVIOContext>, options: KSOptions) {
        if case .left(let url) = io {
            replace(url: url, options: options)
        }
    }

    private func replace(url: URL, options: KSOptions) {
        let sameStream = url == self.url && options.headers == self.options.headers
        self.url = url
        self.options = options
        if !sameStream { preparedKey = nil }
        prepareToPlay()
    }

    /// 有声音没画面自检:播了6秒videoSize还是0,先重挂drawable
    /// 重启一次,还不行就报失败切系统引擎,不黑屏干等。
    private func scheduleAudioOnlyCheck() {
        let gen = generation
        DispatchQueue.main.asyncAfter(deadline: .now() + 6) { [weak self] in
            guard let self, gen == self.generation, self.player.isPlaying,
                  self.player.videoSize == .zero else { return }
            if !self.audioOnlyRetried {
                self.audioOnlyRetried = true
                self.player.drawable = nil
                self.player.drawable = self.view
                self.preparedKey = nil
                self.prepareToPlay()
                self.player.play()
                self.scheduleAudioOnlyCheck()
            } else {
                self.delegate?.finish(player: self, error: NSError(
                    domain: "VLCKit", code: -7002,
                    userInfo: [NSLocalizedDescriptionKey: "有声音没画面，切换引擎"]))
            }
        }
    }

    public func enterBackground() {
        if !KSOptions.canBackgroundPlay { pause() }
    }

    public func enterForeground() {}
    public func startRecord(url: URL) {}
    public func stopRecord() {}
}

extension KSVLCPlayer: VLCMediaPlayerDelegate {
    public func mediaPlayerStateChanged(_ aNotification: Notification) {
        let token = generation
        DispatchQueue.main.async { [weak self] in
            guard let self, self.generation == token else { return }
            switch self.player.state {
            case .playing:
                if self.player.videoSize != .zero {
                    self.naturalSize = self.player.videoSize
                }
                if let length = self.player.media?.length.intValue, length > 0 {
                    self.duration = Double(length) / 1000
                }
                self.scheduleAudioOnlyCheck()
                if !self.readyNotified, self.player.state == .playing {
                    self.readyNotified = true
                    self.loadState = .playable
                    self.playbackState = .playing
                    self.delegate?.changeLoadState(player: self)
                    self.delegate?.readyToPlay(player: self)
                }
            case .paused:
                self.playbackState = .paused
            case .error:
                self.loadState = .stalled
                self.playbackState = .stopped
                self.preparedKey = nil
                let error = NSError(domain: "VLCKit", code: -1, userInfo: [
                    NSLocalizedDescriptionKey: "VLC playback failed",
                ])
                self.delegate?.changeLoadState(player: self)
                self.delegate?.finish(player: self, error: error)
            case .stopped:
                // VLCKit 4 has no .ended state; an unrequested stop
                // after playback started is end-of-stream.
                if !self.intentionalStop, self.readyNotified {
                    self.playbackState = .finished
                    self.delegate?.reachEndOfStream(player: self)
                    self.delegate?.finish(player: self, error: nil)
                } else {
                    self.playbackState = .stopped
                }
            default:
                break
            }
        }
    }

    public func mediaPlayerTimeChanged(_ aNotification: Notification) {
        let token = generation
        DispatchQueue.main.async { [weak self] in
            guard let self, self.generation == token else { return }
            self.delegate?.changePlaybackTime(player: self, time: self.currentPlaybackTime)
        }
    }
}

#else
// VLCKit not linked (e.g. macOS-only build): VLC choice maps to the
// system engine so the switch UI never dead-ends.
public typealias KSVLCPlayer = KSMEPlayer
#endif
