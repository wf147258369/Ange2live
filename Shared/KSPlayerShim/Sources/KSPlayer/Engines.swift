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
    public let player = AVQueuePlayer()
    public var playerLayer: AVPlayerLayer { avView.playerLayer }
    public let avView = KSAVPlayerView()
    public var view: UIView { avView }
    private var statusObservation: NSKeyValueObservation?
    private var timeObserver: Any?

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
        avView.playerLayer.player = player
    }
    open func createPlayerItem() async throws -> AVPlayerItem {
        switch io {
        case .left(let url):
            var headers = options.headers
            if headers.isEmpty { return AVPlayerItem(url: url) }
            let asset = AVURLAsset(url: url, options: ["AVURLAssetHTTPHeaderFieldsKey": headers])
            return AVPlayerItem(asset: asset)
        case .right(let asset):
            return AVPlayerItem(asset: asset)
        }
    }
    open func readyToPlay() {
        duration = player.currentItem?.duration.seconds ?? 0
        loadState = .playable
        delegate?.readyToPlay(player: self)
        if options.isAutoPlay { play() }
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
        if player.currentItem == nil { prepareToPlay() }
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
    public var isPlaying: Bool { playbackState == .playing }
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
        Task { [weak self] in
            guard let self else { return }
            loadState = .loading
            let item = try? await createPlayerItem()
            guard let item else { return }
            player.replaceCurrentItem(with: item)
            statusObservation = item.observe(\.status) { [weak self] item, _ in
                Task { [weak self] in
                    guard let self else { return }
                    if item.status == .readyToPlay { readyToPlay() }
                    else if item.status == .failed {
                        delegate?.finish(player: self, error: item.error)
                    }
                }
            }
            timeObserver = player.addPeriodicTimeObserver(
                forInterval: CMTime(seconds: options.playbackTimeInterval, preferredTimescale: 600),
                queue: .main) { [weak self] time in
                Task { [weak self] in
                    guard let self else { return }
                    delegate?.changePlaybackTime(player: self, time: time.seconds)
                }
            }
        }
    }
    public func pause() {
        player.pause()
        playbackState = .paused
    }
    public func stop() {
        Task { [weak self] in
            guard let self else { return }
            player.pause()
            player.replaceCurrentItem(with: nil)
            playbackState = .stopped
        }
    }
    public func replace(playerItem: any PlayerItem, options: KSOptions) {
        if let item = playerItem as? AVPlayerItem {
            self.options = options
            Task { [weak self] in self?.player.replaceCurrentItem(with: item) }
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
        Task { [weak self] in
            self?.player.replaceCurrentItem(with: nil)
            self?.prepareToPlay()
        }
    }
    public func replaceCurrentItem(playerItem: AVPlayerItem?) {
        Task { [weak self] in self?.player.replaceCurrentItem(with: playerItem) }
    }
    public func updatePlayableDuration(item: AVPlayerItem) {
        duration = item.duration.seconds
    }
    public func enterBackground() {
        if !KSOptions.canBackgroundPlay { pause() }
    }
    public func enterForeground() {}
    public func thumbnailImageAtCurrentTime() async -> CGImage? { nil }
    public func startRecord(url: URL) {}
    public func stopRecord() {}
    public func configPIP() {
        // KSPictureInPictureController is @MainActor; callers are on main.
        let layer = avView.playerLayer
        pipController = MainActor.assumeIsolated { KSPictureInPictureController(playerLayer: layer) }
    }
}

#if canImport(UIKit)
public final class KSAVPlayerView: UIView {
    public let player = AVQueuePlayer()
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
