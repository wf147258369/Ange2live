import Foundation
import AVFoundation
import AVKit
import Combine
#if canImport(UIKit)
import UIKit
#endif

public protocol KSPlayerLayerDelegate: AnyObject {
    func player(layer: KSPlayerLayer, state: KSPlayerState)
    func player(layer: KSPlayerLayer, currentTime: TimeInterval, totalTime: TimeInterval)
    func player(layer: KSPlayerLayer, finish error: (any Error)?)
    func player(layer: KSPlayerLayer, bufferedCount: Int, consumeTime: TimeInterval)
    func player(layer: KSPlayerLayer, url: URL)
    func playerDidEOF(layer: KSPlayerLayer)
    func playerDidReplace(layer: KSPlayerLayer)
    func playerDidClear(layer: KSPlayerLayer)
}
extension KSPlayerLayerDelegate {
    public func player(layer: KSPlayerLayer, url: URL) {}
    public func playerDidEOF(layer: KSPlayerLayer) {}
    public func playerDidReplace(layer: KSPlayerLayer) {}
    public func playerDidClear(layer: KSPlayerLayer) {}
}

@MainActor @objc open class KSPlayerLayer: NSObject, ObservableObject, @preconcurrency MediaPlayerDelegate {
    public weak var delegate: (any KSPlayerLayerDelegate)?
    @Published public var bufferingProgress: UInt8 = 0
    @Published public var loopCount: Int = 0
    public private(set) var options: KSOptions
    public let subtitleView = MetalSubtitleView()
    public var player: any MediaPlayerProtocol {
        didSet { player.delegate = self }
    }
    public private(set) var url: URL
    @Published public private(set) var state: KSPlayerState = .initialized
    public let subtitleModel = SubtitleModel()
    public var isAutoReplaceAndConstrainPlayerView: Bool = true
    private var containerView: UIView?

    public required init(url: URL, options: KSOptions,
                         delegate: (any KSPlayerLayerDelegate)? = nil) {
        self.url = url
        self.options = options
        self.delegate = delegate
        let type = options.playerTypes.first ?? KSMEPlayer.self
        self.player = type.init(url: url, options: options, formatContext: nil)
        super.init()
        player.delegate = self
        subtitleModel.url = url
        // Upstream KSPlayerLayer prepares on init when isAutoPlay; the host
        // never calls prepareToPlay/play for the first room (only toggles and
        // foreground-resume), so without this the room sits on the
        // connecting cover forever. prepareToPlay is idempotent for the
        // same URL+headers, so a later set(url:) with the same stream does
        // not refetch a single-use HLS master.
        if options.isAutoPlay { prepareToPlay() }
    }

    open func makeUIView() -> UIView {
        let container = UIView()
        container.backgroundColor = .black
        embed(player.view, in: container)
        embed(subtitleView, in: container)
        containerView = container
        return container
    }
    open func updateUIView(_ view: UIView) {
        containerView = view
        if player.view.superview !== view { embed(player.view, in: view) }
        if subtitleView.superview !== view { embed(subtitleView, in: view) }
    }
    private func embed(_ subview: UIView, in container: UIView) {
        subview.removeFromSuperview()
        subview.translatesAutoresizingMaskIntoConstraints = false
        container.addSubview(subview)
        NSLayoutConstraint.activate([
            subview.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            subview.trailingAnchor.constraint(equalTo: container.trailingAnchor),
            subview.topAnchor.constraint(equalTo: container.topAnchor),
            subview.bottomAnchor.constraint(equalTo: container.bottomAnchor),
        ])
    }

    public func set(url: URL, options: KSOptions? = nil) {
        self.url = url
        if let options { self.options = options }
        subtitleModel.url = url
        player.replace(url: url, options: self.options)
        delegate?.player(layer: self, url: url)
        delegate?.playerDidReplace(layer: self)
        prepareToPlay()
    }
    public func replace(playerItem: any PlayerItem, options: KSOptions) {
        self.options = options
        if let url = playerItem.url { self.url = url; subtitleModel.url = url }
        player.replace(playerItem: playerItem, options: options)
        delegate?.playerDidReplace(layer: self)
    }
    open func change(state: KSPlayerState) {
        self.state = state
        delegate?.player(layer: self, state: state)
    }
    open func changePlaybackTime(player: some MediaPlayerProtocol, time: TimeInterval) {
        delegate?.player(layer: self, currentTime: time, totalTime: player.duration)
    }
    open func play() {
        player.play()
        change(state: .bufferFinished)
    }
    open func pause() {
        player.pause()
        change(state: .paused)
    }
    public func reset() { stop() }
    open func stop() {
        player.stop()
        change(state: .initialized)
    }
    open func seek(time: TimeInterval,
                   completion: (@Sendable (Bool) -> Void)? = nil) {
        player.seek(time: time) { completion?($0) }
    }
    open func seek(time: TimeInterval, autoPlay: Bool,
                   completion: (@Sendable (Bool) -> Void)? = nil) {
        player.seek(time: time) { [weak self] finished in
            if autoPlay { Task { @MainActor in self?.play() } }
            completion?(finished)
        }
    }
    open func preview(time: TimeInterval?) {}
    open func prepareToPlay() {
        change(state: .preparing)
        player.prepareToPlay()
    }
    public func readyToPlay(player: some MediaPlayerProtocol) {
        change(state: .readyToPlay)
    }
    open func changeLoadState(player: some MediaPlayerProtocol) {
        switch player.loadState {
        case .loading, .stalled: change(state: .buffering)
        case .playable, .playthroughOK:
            if state == .buffering || state == .preparing { change(state: .bufferFinished) }
        case .idle: break
        }
    }
    public func changeBuffering(player: some MediaPlayerProtocol, progress: UInt8) {
        bufferingProgress = progress
        delegate?.player(layer: self, bufferedCount: Int(progress), consumeTime: 0)
    }
    public func playBack(player: some MediaPlayerProtocol, loopCount: Int) {
        self.loopCount = loopCount
    }
    open func reachEndOfStream(player: some MediaPlayerProtocol) {
        change(state: .playedToTheEnd)
        delegate?.playerDidEOF(layer: self)
    }
    open func finish(player: some MediaPlayerProtocol, error: (any Error)?) {
        if error != nil { change(state: .error) }
        delegate?.player(layer: self, finish: error)
    }
    public func playerDidClear(player: some MediaPlayerProtocol) {
        delegate?.playerDidClear(layer: self)
    }
    public func select(subtitleInfo: (any SubtitleInfo)?, isSecondary: Bool = false) {
        if isSecondary {
            subtitleModel.secondarySubtitleInfo = subtitleInfo
        } else {
            subtitleModel.selectedSubtitleInfo = subtitleInfo
        }
    }
    public func pipStop(restoreUserInterface: Bool) {
        player.pipController?.stop(restoreUserInterface: restoreUserInterface)
    }
    public var isPictureInPictureActive: Bool {
        player.pipController?.isPictureInPictureActive ?? false
    }
    isolated deinit { options.playerLayerDeinit() }
}

@MainActor open class KSComplexPlayerLayer: KSPlayerLayer, AVPictureInPictureControllerDelegate {
    public private(set) var urls: [URL] = []
    private var currentIndex = 0
    public required init(url: URL, options: KSOptions,
                         delegate: (any KSPlayerLayerDelegate)? = nil) {
        super.init(url: url, options: options, delegate: delegate)
        urls = [url]
    }
    @MainActor public func pipStart() {
        player.configPIP()
        player.pipController?.start(layer: self)
    }
    public func set(urls: [URL]) {
        self.urls = urls
        currentIndex = 0
        if let first = urls.first { set(url: first) }
    }
    open func playNextURL() {
        guard currentIndex + 1 < urls.count else { return }
        currentIndex += 1
        set(url: urls[currentIndex])
    }
    public func playPreviousURL() {
        guard currentIndex > 0 else { return }
        currentIndex -= 1
        set(url: urls[currentIndex])
    }
    public func removeRemoteControllEvent() {}
    public func registerRemoteControllEvent() {}
    nonisolated public func pictureInPictureControllerDidStartPictureInPicture(
        _ controller: AVPictureInPictureController) {}
    nonisolated public func pictureInPictureControllerDidStopPictureInPicture(
        _ controller: AVPictureInPictureController) {}
    nonisolated public func pictureInPictureController(
        _ controller: AVPictureInPictureController,
        restoreUserInterfaceForPictureInPictureStopWithCompletionHandler completionHandler: @escaping (Bool) -> Void
    ) { completionHandler(true) }
    nonisolated public func pictureInPictureController(
        _ controller: AVPictureInPictureController,
        failedToStartPictureInPictureWithError error: any Error) {}
}
