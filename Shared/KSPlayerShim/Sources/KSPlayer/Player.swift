import Foundation
import AVFoundation
import AVKit
import Combine
#if canImport(UIKit)
import UIKit
#endif

public protocol MediaPlayback: AnyObject {
    var duration: TimeInterval { get }
    var fileSize: Int64 { get }
    var naturalSize: CGSize { get }
    var chapters: [Chapter] { get }
    var currentPlaybackTime: TimeInterval { get }
    var playbackRate: Float { get set }
    var dynamicInfo: DynamicInfo { get }
    var ioContext: AbstractAVIOContext? { get }
    func prepareToPlay()
    func seek(time: TimeInterval, completion: @escaping @Sendable (Bool) -> Void)
    func startRecord(url: URL)
    func stopRecord()
    func stop()
}
extension MediaPlayback {
    public func seek(time: TimeInterval) async -> Bool {
        await withCheckedContinuation { cont in
            seek(time: time) { cont.resume(returning: $0) }
        }
    }
}

public protocol MediaPlayerDelegate: AnyObject {
    func readyToPlay(player: some MediaPlayerProtocol)
    func changeLoadState(player: some MediaPlayerProtocol)
    func changeBuffering(player: some MediaPlayerProtocol, progress: UInt8)
    func changePlaybackTime(player: some MediaPlayerProtocol, time: TimeInterval)
    func playBack(player: some MediaPlayerProtocol, loopCount: Int)
    func reachEndOfStream(player: some MediaPlayerProtocol)
    func finish(player: some MediaPlayerProtocol, error: (any Error)?)
    func playerDidClear(player: some MediaPlayerProtocol)
}

// Sendable: DualStreamPlayer (@MainActor) awaits primary.thumbnailImageAtCurrentTime();
// without it, sending `any MediaPlayerProtocol` is a data-race error (run #87).
// Conformers are @MainActor (DualStreamPlayer) or @unchecked Sendable (KSAVPlayer/MediaTransformPlayer).
public protocol MediaPlayerProtocol: MediaPlayback, Sendable {
    var delegate: (any MediaPlayerDelegate)? { get set }
    var view: UIView { get }
    var playableTime: TimeInterval { get }
    var isReadyToPlay: Bool { get }
    var playbackState: MediaPlaybackState { get }
    var loadState: MediaLoadState { get }
    var isPlaying: Bool { get }
    var seekable: Bool { get }
    var isMuted: Bool { get set }
    var allowsExternalPlayback: Bool { get set }
    var usesExternalPlaybackWhileExternalScreenIsActive: Bool { get set }
    var isExternalPlaybackActive: Bool { get }
    var playbackVolume: Float { get set }
    var contentMode: UIViewContentMode { get set }
    var subtitleDataSource: (any ConstantSubtitleDataSource)? { get }
    var playbackCoordinator: AVPlaybackCoordinator { get }
    var pipController: (any KSPictureInPictureProtocol)? { get set }
    init(url: URL, options: KSOptions, formatContext: FormatContext?)
    func replace(playerItem: any PlayerItem, options: KSOptions)
    func replace(io: Either<URL, AbstractAVIOContext>, options: KSOptions)
    func play()
    func pause()
    func reset()
    func enterBackground()
    func enterForeground()
    func thumbnailImageAtCurrentTime() async -> CGImage?
    func select(track: some MediaPlayerTrack)
    func tracks(mediaType: AVFoundation.AVMediaType) -> [any MediaPlayerTrack]
    func configPIP()
}
extension MediaPlayerProtocol {
    public init(url: URL, options: KSOptions) {
        self.init(url: url, options: options, formatContext: nil)
    }
    public var typeName: String { String(describing: type(of: self)) }
    public func replace(url: URL, options: KSOptions) {
        replace(io: .left(url), options: options)
    }
    public var contentMode: UIViewContentMode {
        get { view.contentMode }
        set { view.contentMode = newValue }
    }
    public var isExternalPlaybackActive: Bool { false }
    public var isPlaying: Bool { playbackState == .playing }
    public var nominalFrameRate: Float {
        tracks(mediaType: .video).first?.nominalFrameRate ?? 0
    }
    public var frameRate: Float { nominalFrameRate }
    public var subtitlesTracks: [any SubtitleInfo] {
        tracks(mediaType: .subtitle).compactMap { $0 as? any SubtitleInfo }
    }
    public var audioTracks: [any MediaPlayerTrack] { tracks(mediaType: .audio) }
    public var dynamicRange: DynamicRange? { nil }
    public var audioFormat: String? { nil }
    public var videoFormat: String? { nil }
    public var progress: CGFloat {
        duration > 0 ? CGFloat(currentPlaybackTime / duration) : 0
    }
    public var currentTime: TimeInterval { currentPlaybackTime }
    public var totalTime: TimeInterval { duration }
    public var remainingTime: TimeInterval { max(0, duration - currentPlaybackTime) }
    public func set(audioTrack: some MediaPlayerTrack) { select(track: audioTrack) }
    public func updateProgress(to progress: CGFloat) {
        seek(time: duration * Double(progress)) { _ in }
    }
    public func shutdown() { stop() }
    public func tracks(mediaType: AVFoundation.AVMediaType) -> [any MediaPlayerTrack] { [] }
    public func select(track: some MediaPlayerTrack) {}
    public func configPIP() {}
    public func thumbnailImageAtCurrentTime() async -> CGImage? { nil }
    public var playbackCoordinator: AVPlaybackCoordinator { AVPlayer().playbackCoordinator }
}

@MainActor public protocol KSPictureInPictureProtocol: NSObjectProtocol {
    var isPictureInPictureActive: Bool { get }
    var pictureInPictureViewController: UIViewController? { get }
    init?(playerLayer: AVPlayerLayer)
    init(contentSource: AVPictureInPictureController.ContentSource)
    func invalidatePlaybackState()
    func start(layer: KSComplexPlayerLayer)
    func didStart(layer: KSComplexPlayerLayer)
    func stop(restoreUserInterface: Bool)
    static func play(layer: KSComplexPlayerLayer)
}
extension KSPictureInPictureProtocol {
    public var pictureInPictureViewController: UIViewController? { nil }
    // Host rebinds the PiP delegate via KVC on the existential; NSObjectProtocol
    // alone does not expose setValue(forKey:), so forward to NSObject here.
    public func setValue(_ value: Any?, forKey key: String) {
        (self as? NSObject)?.setValue(value, forKey: key)
    }
}

@MainActor open class KSPictureInPictureController: AVPictureInPictureController, KSPictureInPictureProtocol {
    // init(contentSource:) is the designated initializer; call it
    // properly. The previous self.init() + contentSource assignment
    // left the controller in an invalid state and PiP crashed on
    // device. init?(playerLayer:) is a convenience initializer in
    // the superclass, so it must not be marked override (run #85).
    public required override init(contentSource: AVPictureInPictureController.ContentSource) {
        super.init(contentSource: contentSource)
    }
    public required convenience init?(playerLayer: AVPlayerLayer) {
        guard AVPictureInPictureController.isPictureInPictureSupported() else { return nil }
        self.init(contentSource: AVPictureInPictureController.ContentSource(playerLayer: playerLayer))
    }
    public func start(layer: KSComplexPlayerLayer) { startPictureInPicture() }
    open func didStart(layer: KSComplexPlayerLayer) {}
    public func stop(restoreUserInterface: Bool) { stopPictureInPicture() }
    @MainActor public static func play(layer: KSComplexPlayerLayer) { layer.play() }
}
