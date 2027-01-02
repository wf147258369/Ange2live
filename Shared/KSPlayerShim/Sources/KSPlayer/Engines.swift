import Foundation
import AVFoundation
import AVKit
#if canImport(UIKit)
import UIKit
#endif

/// System AVPlayer engine. KSMEPlayer name kept for host compatibility;
/// MPV removed 2027-01-01 (ship first, extend later).
public final class KSMEPlayer: KSAVPlayer {
    public let audioOutput: any AudioOutput = DefaultAudioOutput()
    #if canImport(UIKit)
    public let videoOutput = MetalPlayView(options: KSOptions())
    #endif
    public func replace(item: MEPlayerItem) {
        replace(io: item.io, options: item.options)
    }
    public override func tracks(mediaType: AVFoundation.AVMediaType) -> [any MediaPlayerTrack] {
        guard mediaType == .video else { return [] }
        let track = FFmpegAssetTrack()
        track.mediaType = .video
        track.isEnabled = true
        track.naturalSize = naturalSize
        return [track]
    }
}

/// AVFoundation engine: replaces KSAVPlayer.
open class KSAVPlayer: @unchecked Sendable, MediaPlayerProtocol, ConstantSubtitleDataSource {
    public var io: Either<URL, AVAsset>
    public var shouldSeekTo: TimeInterval?
    public var pipController: (any KSPictureInPictureProtocol)?
    public weak var delegate: (any MediaPlayerDelegate)?
    public var duration: Double = 0
    public var fileSize: Int64 = 0
    public var playableTime: Double { currentPlaybackTime }
    public var chapters: [Chapter] = []
    public var naturalSize: CGSize = .zero
    public private(set) var options: KSOptions
    public var error: (any Error)?
    public var dynamicInfo = DynamicInfo(metadata: { [:] }, bytesRead: { 0 },
                                         audioBitrate: { 0 }, videoBitrate: { 0 })
    public var playbackCoordinator: AVPlaybackCoordinator { player.playbackCoordinator }
    public var bufferingProgress: UInt8 { isReadyToPlay ? 100 : 0 }
    public var playbackRate: Float {
        get { player.rate }
        set { player.rate = newValue }
    }
    public var playbackVolume: Float {
        get { player.volume }
        set { player.volume = newValue }
    }
    public var loadState: MediaLoadState = .idle
    public var playbackState: MediaPlaybackState = .idle
    public var isReadyToPlay: Bool { player.currentItem?.status == .readyToPlay }
    public var allowsExternalPlayback: Bool {
        get { player.allowsExternalPlayback }
        set { player.allowsExternalPlayback = newValue }
    }
    public var usesExternalPlaybackWhileExternalScreenIsActive: Bool {
        get { player.usesExternalPlaybackWhileExternalScreenIsActive }
        set { player.usesExternalPlaybackWhileExternalScreenIsActive = newValue }
    }
    public var isExternalPlaybackActive: Bool { player.isExternalPlaybackActive }
    public let player = AVPlayer()
    public var playerLayer: AVPlayerLayer { avView.playerLayer }
    public let avView = KSAVPlayerView()
    public var view: UIView { avView }
    private var statusObservation: NSKeyValueObservation?
    private var timeObserver: Any?
    private var endObserver: (any NSObjectProtocol)?
    // Bumped on every install/stop so a queued KVO callback from a retired
    // item can never finish (or ready) its replacement.
    private var generation = 0
    // Identity of the item installed by prepareToPlay/replace. prepareToPlay
    // must be idempotent for the same URL+headers: some HLS master URLs are
    // single-use (a second fetch fails 403 session_duplicated), and callers
    // routinely prepare twice (Layer.set -> replace + prepareToPlay).
    private var preparedURL: URL?
    private var preparedHeaders: [String: String] = [:]
    private var readyNotifiedItem: ObjectIdentifier?
    private var stoppedRetryCount = 0

    public required convenience init(url: URL, options: KSOptions,
                                                formatContext: FormatContext?) {
        self.init(io: .left(url), options: options)
    }
    public convenience init(asset: AVAsset, options: KSOptions) {
        self.init(io: .right(asset), options: options)
    }
    public init(io: Either<URL, AVAsset>, options: KSOptions) {
        self.io = io
        self.options = options
        // Live through the loopback proxy has jittery segment delivery;
        // starting at the first bytes plays right at the live edge with
        // almost no cushion and stutters (主人: ST能播放的是卡的).
        // Let AVPlayer build its stall-minimising buffer for live; VOD
        // still starts immediately.
        player.automaticallyWaitsToMinimizeStalling = options.isLive != false
        player.actionAtItemEnd = .pause
        avView.playerLayer.player = player
    }
    deinit {
        statusObservation?.invalidate()
        if let timeObserver { player.removeTimeObserver(timeObserver) }
        if let endObserver { NotificationCenter.default.removeObserver(endObserver) }
    }
    open func createPlayerItem() async throws -> AVPlayerItem {
        makePlayerItem()
    }
    func makePlayerItem() -> AVPlayerItem {
        let item: AVPlayerItem
        switch io {
        case .left(let rawURL):
            // FLV is undecodable by AVPlayer (guaranteed -11850); if a
            // plugin only handed over an FLV line, try the CDN's HLS
            // sibling of the same stream instead.
            let url = KSLocalProxy.hlsSibling(for: rawURL) ?? rawURL
            // Plugins hand over browser-style headers. AVFoundation must
            // not see duplicate fields (host sets both "User-Agent" and
            // "user-agent") nor fetch-metadata headers a browser would
            // generate itself; some CDNs reject those from a native player.
            var headers: [String: String] = [:]
            for (key, value) in options.headers {
                let lower = key.lowercased()
                if lower.hasPrefix("sec-fetch-") || lower == "host"
                    || lower == "content-length" || lower == "connection" { continue }
                if headers.keys.contains(where: { $0.lowercased() == lower }) { continue }
                headers[key] = value
            }
            if let userAgent = options.userAgent {
                headers = headers.filter { $0.key.lowercased() != "user-agent" }
                headers["User-Agent"] = userAgent
            }
            if KSLocalProxy.shouldProxy(url: url, isLive: options.isLive),
               let proxyURL = KSLocalProxy.proxyURL(
                   token: KSLocalProxy.register(headers: headers), for: url) {
                // Live CDNs reject AVFoundation's own HTTP stack even with
                // header fields set (-1008/-1102/-11850 on device while
                // URLSession fetches the same URL fine). AVPlayer talks to
                // a loopback HTTP proxy; it fetches playlists and segments
                // via URLSession. (A custom-scheme resource loader cannot
                // serve segments: CoreMedia -12881.)
                item = AVPlayerItem(asset: AVURLAsset(url: proxyURL))
            } else if headers.isEmpty {
                item = AVPlayerItem(url: url)
            } else {
                let asset = AVURLAsset(url: url, options: ["AVURLAssetHTTPHeaderFieldsKey": headers])
                item = AVPlayerItem(asset: asset)
            }
        case .right(let asset):
            item = AVPlayerItem(asset: asset)
        }
        // Keep a live item loading while paused (prepare-then-play and
        // background/foreground cycles otherwise cancel the load and the
        // item fails with "Operation Stopped").
        item.canUseNetworkResourcesForLiveStreamingWhilePaused = true
        // Live through the loopback proxy: the upstream default 3s
        // forward buffer is less than two segments, so any fetch
        // slower than realtime drains it and high-bitrate renditions
        // stall/fail while low ones play (run #111). Give live items
        // a real cushion; playlists here only carry ~3 segments, so
        // this is a target AVPlayer fills as segments publish.
        item.preferredForwardBufferDuration = options.isLive == false
            ? options.preferredForwardBufferDuration
            : max(options.preferredForwardBufferDuration, 6)
        return item
    }
    private var currentURL: URL? {
        if case .left(let url) = io { return url }
        return (player.currentItem?.asset as? AVURLAsset)?.url
    }
    open func readyToPlay() {
        stoppedRetryCount = 0
        if let item = player.currentItem {
            let seconds = item.duration.seconds
            duration = seconds.isFinite ? seconds : 0
            if item.presentationSize != .zero { naturalSize = item.presentationSize }
            let id = ObjectIdentifier(item)
            if readyNotifiedItem == id {
                loadState = .playable
                error = nil
                if options.isAutoPlay { play() }
                delegate?.changeLoadState(player: self)
                return
            }
            readyNotifiedItem = id
        }
        loadState = .playable
        error = nil
        if options.isAutoPlay { play() }
        delegate?.changeLoadState(player: self)
        delegate?.readyToPlay(player: self)
        scheduleAudioOnlyCheck()
    }
    /// 有声音没画面 (user plugins: HEVC/AV1 in FLV/HLS, separate
    /// audio/video renditions AVPlayer drops): item ready and
    /// playing but no video track / zero presentation size after
    /// a grace period -> report failure so the layer advances to
    /// the VLC fallback engine instead of black-screening forever.
    private func scheduleAudioOnlyCheck() {
        let gen = generation
        DispatchQueue.main.asyncAfter(deadline: .now() + 4) { [weak self] in
            guard let self, gen == self.generation,
                  let item = self.player.currentItem,
                  item.status == .readyToPlay else { return }
            let hasVideo = item.tracks.contains {
                $0.assetTrack?.mediaType == .video && $0.isEnabled
            }
            if !hasVideo && item.presentationSize == .zero {
                self.delegate?.finish(player: self, error: NSError(
                    domain: "KSPlayer", code: -7001,
                    userInfo: [NSLocalizedDescriptionKey: "有声音没画面，切换引擎"]))
            }
        }
    }
    open func seek(time: TimeInterval,
                   completion: @escaping @Sendable (Bool) -> Void) {
        player.seek(to: CMTime(seconds: time, preferredTimescale: 600)) { finished in
            Task { completion(finished) }
        }
    }
    public func seek(time: TimeInterval, isAccurateSeek: Bool,
                     completion: @escaping @Sendable (Bool) -> Void) {
        seek(time: time, completion: completion)
    }
    open func play() {
        if player.currentItem == nil || player.currentItem?.status == .failed {
            prepareToPlay()
        }
        player.play()
        playbackState = .playing
    }
    open func changePlaybackTime(time: TimeInterval) {}
    open func update(loadState: MediaLoadState, oldValue: MediaLoadState) {}
    open func tracks(mediaType: AVFoundation.AVMediaType) -> [any MediaPlayerTrack] { [] }
    open func select(track: some MediaPlayerTrack) {}
    open func process(error: any Error) { self.error = error }
    open var ioContext: AbstractAVIOContext? { nil }
    open func reset() { stop() }
    open func bytesRead() -> Int64 { 0 }
    open func infos() -> [any SubtitleInfo] { [] }
    public var subtitleDataSource: (any ConstantSubtitleDataSource)? { self }
    public var isPlaying: Bool { player.timeControlStatus == .playing }
    public var seekable: Bool { duration > 0 }
    public var currentPlaybackTime: TimeInterval {
        get { player.currentTime().seconds }
        set { seek(time: newValue) { _ in } }
    }
    public var isMuted: Bool {
        get { player.isMuted }
        set { player.isMuted = newValue }
    }
    public var contentMode: UIViewContentMode {
        get { view.contentMode }
        set {
            view.contentMode = newValue
            avView.playerLayer.videoGravity = newValue == .scaleAspectFill ? .resizeAspectFill : .resizeAspect
        }
    }
    public func prepareToPlay() {
        // Idempotent for the same URL+headers while the item is loading or
        // ready: recreating the item refetches the playlist, which breaks
        // single-use HLS master URLs (403 session_duplicated).
        if let item = player.currentItem, item.status != .failed,
           preparedURL == currentURL, preparedHeaders == options.headers {
            if item.status == .readyToPlay { readyToPlay() }
            return
        }
        install(item: makePlayerItem())
    }
    private func install(item: AVPlayerItem) {
        generation &+= 1
        let token = generation
        statusObservation?.invalidate()
        if let timeObserver { player.removeTimeObserver(timeObserver) }
        timeObserver = nil
        if let endObserver { NotificationCenter.default.removeObserver(endObserver) }
        endObserver = nil
        readyNotifiedItem = nil
        error = nil
        loadState = .loading
        preparedURL = currentURL
        preparedHeaders = options.headers
        player.replaceCurrentItem(with: item)
        statusObservation = item.observe(\.status, options: [.initial, .new]) { [weak self] item, _ in
            Task { @MainActor [weak self] in
                guard let self, self.generation == token,
                      self.player.currentItem === item else { return }
                if item.status == .readyToPlay {
                    self.readyToPlay()
                } else if item.status == .failed {
                    let failure = item.error
                    // Our own stop/replace cancels the load; that is not a
                    // playback failure and must not surface as one.
                    if let failure, Self.isCancellation(failure) {
                        self.loadState = .idle
                        return
                    }
                    // -11850 Operation Stopped on the current item (surface
                    // dismantle/remount races): reinstall once or twice
                    // instead of landing on the error page. The resource
                    // cache keeps single-use masters from being refetched.
                    if let failure, Self.isOperationStopped(failure)
                        || Self.isProxyConnectFailure(failure),
                       self.stoppedRetryCount < 3 {
                        // -1004: the loopback proxy listener died and
                        // this item's URL points at its dead port.
                        // Restart the proxy first so the reinstall
                        // mints a live port (cached single-use
                        // masters are re-ported, not refetched).
                        if Self.isProxyConnectFailure(failure) {
                            KSLocalProxy.restart()
                        }
                        self.stoppedRetryCount += 1
                        let retryToken = self.generation
                        let delay = 0.4 * Double(self.stoppedRetryCount)
                        DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
                            guard let self, self.generation == retryToken,
                                  self.player.currentItem === item else { return }
                            self.install(item: self.makePlayerItem())
                        }
                        return
                    }
                    let reported = Self.reportedError(failure, item: item)
                    self.error = reported
                    self.loadState = .stalled
                    self.delegate?.changeLoadState(player: self)
                    self.delegate?.finish(player: self, error: reported)
                }
            }
        }
        endObserver = NotificationCenter.default.addObserver(
            forName: AVPlayerItem.didPlayToEndTimeNotification,
            object: item, queue: .main) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, self.generation == token,
                      self.player.currentItem === item else { return }
                self.playbackState = .finished
                self.delegate?.reachEndOfStream(player: self)
                self.delegate?.finish(player: self, error: nil)
            }
        }
        timeObserver = player.addPeriodicTimeObserver(
            forInterval: CMTime(seconds: options.playbackTimeInterval, preferredTimescale: 600),
            queue: .main) { [weak self] time in
            Task { @MainActor [weak self] in
                guard let self, self.generation == token else { return }
                self.delegate?.changePlaybackTime(player: self, time: time.seconds)
            }
        }
    }
    private static func isCancellation(_ error: any Error) -> Bool {
        if let error = error as? AVError, error.code == .operationCancelled { return true }
        if let error = error as? URLError, error.code == .cancelled { return true }
        return error is CancellationError
    }
    private static func isProxyConnectFailure(_ error: any Error) -> Bool {
        let nsError = error as NSError
        return nsError.domain == NSURLErrorDomain
            && nsError.code == URLError.cannotConnectToHost.rawValue
    }
    private static func isOperationStopped(_ error: any Error) -> Bool {
        // AVError has no operationStopped member; -11850 is the raw code.
        // -1008 (proxy upstream playlist 403) is NOT retried here:
        // reinstalling refetches the same single-use master, which
        // 403s again (session_duplicated) and only delays the host
        // recovery ladder re-minting a fresh master via the plugin.
        let nsError = error as NSError
        return nsError.domain == AVFoundationErrorDomain && nsError.code == -11850
    }
    /// "Operation Stopped" alone is undiagnosable on a phone screenshot;
    /// carry the AVFoundation code and last HTTP status from the error log.
    private static func reportedError(_ error: (any Error)?, item: AVPlayerItem) -> any Error {
        let base = error ?? NSError(domain: AVFoundationErrorDomain, code: AVError.unknown.rawValue)
        let nsError = base as NSError
        var detail = "\(nsError.domain) \(nsError.code)"
        if let event = item.errorLog()?.events.last, (100...599).contains(event.errorStatusCode) {
            detail += ", HTTP \(event.errorStatusCode)"
        }
        // The loopback proxy knows the real upstream failure; the
        // in-app diagnostic report carries no call records, so put it
        // in the error text the screenshot will show.
        if let proxyFailure = KSLocalProxy.lastFailureDescription {
            detail += ", \(proxyFailure)"
        }
        return NSError(domain: nsError.domain, code: nsError.code, userInfo: [
            NSLocalizedDescriptionKey: "\(nsError.localizedDescription) [\(detail)]",
            NSUnderlyingErrorKey: base,
        ])
    }
    public func pause() {
        player.pause()
        playbackState = .paused
    }
    public func stop() {
        generation &+= 1
        statusObservation?.invalidate()
        statusObservation = nil
        if let timeObserver { player.removeTimeObserver(timeObserver) }
        timeObserver = nil
        if let endObserver { NotificationCenter.default.removeObserver(endObserver) }
        endObserver = nil
        preparedURL = nil
        preparedHeaders = [:]
        stoppedRetryCount = 0
        readyNotifiedItem = nil
        player.pause()
        player.replaceCurrentItem(with: nil)
        loadState = .idle
        playbackState = .stopped
    }
    public func replace(playerItem: any PlayerItem, options: KSOptions) {
        if let item = playerItem as? AVPlayerItem {
            self.options = options
            if player.currentItem === item, item.status != .failed {
                if item.status == .readyToPlay { readyToPlay() }
                return
            }
            install(item: item)
        } else if let url = playerItem.url {
            replace(io: Either<URL, AVAsset>.left(url), options: options)
        }
    }
    public func replace(io: Either<URL, AbstractAVIOContext>, options: KSOptions) {
        if case .left(let url) = io { replace(io: Either<URL, AVAsset>.left(url), options: options) }
    }
    public func replace(io: Either<URL, AVAsset>, options: KSOptions) {
        self.io = io
        self.options = options
        // prepareToPlay is idempotent for the same URL+headers, so a
        // replace followed by an explicit prepare fetches only once.
        prepareToPlay()
    }
    public func replaceCurrentItem(playerItem: AVPlayerItem?) {
        if let playerItem {
            if player.currentItem === playerItem, playerItem.status != .failed {
                if playerItem.status == .readyToPlay { readyToPlay() }
                return
            }
            install(item: playerItem)
        } else {
            stop()
        }
    }
    public func updatePlayableDuration(item: AVPlayerItem) {
        let seconds = item.duration.seconds
        duration = seconds.isFinite ? seconds : 0
    }
    public func enterBackground() {
        if !KSOptions.canBackgroundPlay { pause() }
    }
    public func enterForeground() {}
    public func thumbnailImageAtCurrentTime() async -> CGImage? { nil }
    public func startRecord(url: URL) {}
    public func stopRecord() {}
    public func configPIP() {
        guard player.currentItem != nil else { return }
        #if os(iOS)
        // PiP needs an active playback audio session.
        try? AVAudioSession.sharedInstance().setCategory(.playback, mode: .moviePlayback)
        try? AVAudioSession.sharedInstance().setActive(true)
        #endif
        // KSPictureInPictureController is @MainActor; callers are on main.
        let layer = avView.playerLayer
        let autoStart = options.canStartPictureInPictureAutomaticallyFromInline
        pipController = MainActor.assumeIsolated {
            let controller = KSPictureInPictureController(playerLayer: layer)
            controller?.canStartPictureInPictureAutomaticallyFromInline = autoStart
            return controller
        }
    }
}

#if canImport(UIKit)
public final class KSAVPlayerView: UIView {
    public let player = AVPlayer()
    public var playerLayer: AVPlayerLayer { layer as! AVPlayerLayer }
    public override class var layerClass: AnyClass { AVPlayerLayer.self }
    public override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = .black
        playerLayer.videoGravity = .resizeAspect
    }
    public required init?(coder: NSCoder) { fatalError() }
}
#endif
