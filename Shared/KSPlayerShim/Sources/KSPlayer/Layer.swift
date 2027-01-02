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
        didSet {
            guard oldValue !== player else { return }
            // Contract (host reopen/fallback relies on it): replacing the
            // engine stops and unmounts the old one and transfers playback
            // settings. Without the stop, the retired engine keeps loading
            // the same stream and competes with its replacement — fatal for
            // single-use HLS master URLs (session_duplicated 403).
            player.isMuted = oldValue.isMuted
            player.playbackVolume = oldValue.playbackVolume
            player.playbackRate = oldValue.playbackRate
            player.contentMode = oldValue.contentMode
            player.delegate = self
            oldValue.delegate = nil
            oldValue.stop()
            oldValue.view.removeFromSuperview()
            if let containerView {
                embed(player.view, in: containerView)
                embed(subtitleView, in: containerView)
            }
        }
    }
    private var triedEngineTypes: [ObjectIdentifier] = []
    private var loadWatchdogGeneration = 0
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
        let engineType = options.playerTypes.first ?? KSMEPlayer.self
        self.player = engineType.init(url: url, options: options, formatContext: nil)
        super.init()
        triedEngineTypes = [ObjectIdentifier(type(of: player))]
        player.delegate = self
        subtitleModel.url = url
        // Do NOT prepare here. Preparing in init starts loading before the
        // layer is assigned to its coordinator, mounted in a view, bound to
        // the host callbacks or attached to the playback/audio session;
        // a discarded or dismantled first surface then cancels that load
        // and the remount refetches the stream ("Operation Stopped" on
        // every platform, including ones that played before this was
        // added). Coordinator.makeView prepares once mounted instead.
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
        triedEngineTypes = [ObjectIdentifier(type(of: player))]
        change(state: .preparing)
        player.replace(url: url, options: self.options)
        delegate?.player(layer: self, url: url)
        delegate?.playerDidReplace(layer: self)
        prepareToPlay()
    }
    public func replace(playerItem: any PlayerItem, options: KSOptions) {
        self.options = options
        if let url = playerItem.url { self.url = url; subtitleModel.url = url }
        triedEngineTypes = [ObjectIdentifier(type(of: player))]
        change(state: .preparing)
        player.replace(playerItem: playerItem, options: options)
        delegate?.playerDidReplace(layer: self)
        if options.isAutoPlay { prepareToPlay() }
    }
    open func change(state: KSPlayerState) {
        // Redundant publishes during teardown rebuild host trees
        // mid-dismissal; only real transitions notify.
        guard self.state != state else { return }
        self.state = state
        delegate?.player(layer: self, state: state)
    }
    private func isCurrent(_ sender: some MediaPlayerProtocol) -> Bool {
        ObjectIdentifier(sender) == ObjectIdentifier(player)
    }
    open func changePlaybackTime(player: some MediaPlayerProtocol, time: TimeInterval) {
        guard isCurrent(player) else { return }
        delegate?.player(layer: self, currentTime: time, totalTime: player.duration)
    }
    open func play() {
        player.play()
        // Only claim bufferFinished once the item is actually ready;
        // claiming it during prepare lifts the connecting cover and arms
        // stall recovery against a stream that has not started.
        change(state: player.isReadyToPlay ? .bufferFinished : .buffering)
    }
    open func pause() {
        player.pause()
        change(state: .paused)
    }
    public func reset() { stop() }
    /// 回前台黑屏/停住时重装同一条流(代理缓存单次master,不重拉
    /// 官网)。只 play() 救不回已失效的分片和黑掉的画面层。
    open func reload() {
        player.stop()
        change(state: .preparing)
        player.prepareToPlay()
        scheduleLoadWatchdog()
        if options.isAutoPlay { player.play() }
    }
    open func stop() {
        loadWatchdogGeneration += 1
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
        // Repeated prepare must not drag a ready/playing layer back to
        // .preparing: the engine's idempotent prepare does not re-notify
        // readyToPlay for the same item, so the layer would stick there.
        if player.isReadyToPlay {
            if options.isAutoPlay { player.play() }
            change(state: .bufferFinished)
            return
        }
        if state != .buffering { change(state: .preparing) }
        player.prepareToPlay()
        scheduleLoadWatchdog()
    }

    /// 一直加载中 watchdog: some lines (抖音 HLS/HEVC via proxy) never
    /// error and never become ready, so engine fallback never fires.
    /// If nothing is ready in 15s, treat it as failure and advance
    /// to the next engine (VLC) via finish().
    private func scheduleLoadWatchdog() {
        loadWatchdogGeneration += 1
        let gen = loadWatchdogGeneration
        let watchedPlayer = player
        DispatchQueue.main.asyncAfter(deadline: .now() + 15) { [weak self] in
            guard let self, gen == self.loadWatchdogGeneration,
                  ObjectIdentifier(watchedPlayer) == ObjectIdentifier(self.player),
                  !self.player.isReadyToPlay,
                  self.state == .preparing || self.state == .buffering
            else { return }
            self.finish(player: watchedPlayer, error: NSError(
                domain: "KSPlayerLayer", code: -1001,
                userInfo: [NSLocalizedDescriptionKey: "加载超时，切换播放引擎"]))
        }
    }
    public func readyToPlay(player: some MediaPlayerProtocol) {
        guard isCurrent(player) else { return }
        loadWatchdogGeneration += 1
        change(state: .readyToPlay)
    }
    open func changeLoadState(player: some MediaPlayerProtocol) {
        guard isCurrent(player) else { return }
        switch player.loadState {
        case .loading, .stalled: change(state: .buffering)
        case .playable, .playthroughOK:
            if state == .buffering || state == .preparing { change(state: .bufferFinished) }
        case .idle: break
        }
    }
    public func changeBuffering(player: some MediaPlayerProtocol, progress: UInt8) {
        guard isCurrent(player) else { return }
        bufferingProgress = progress
        delegate?.player(layer: self, bufferedCount: Int(progress), consumeTime: 0)
    }
    public func playBack(player: some MediaPlayerProtocol, loopCount: Int) {
        guard isCurrent(player) else { return }
        self.loopCount = loopCount
    }
    open func reachEndOfStream(player: some MediaPlayerProtocol) {
        guard isCurrent(player) else { return }
        change(state: .playedToTheEnd)
        delegate?.playerDidEOF(layer: self)
    }
    open func finish(player: some MediaPlayerProtocol, error: (any Error)?) {
        guard isCurrent(player) else { return }
        if let error {
            if let avError = error as? AVError, avError.code == .operationCancelled { return }
            if let urlError = error as? URLError, urlError.code == .cancelled { return }
            // Upstream contract: on engine failure, advance to the next
            // untried engine type in options.playerTypes. Skip types that
            // share the AVFoundation backend (KSMEPlayer/KSAVPlayer here):
            // retrying them refetches the same URL, which breaks single-use
            // HLS masters and only delays the real error.
            let avBackend: Set<ObjectIdentifier> = [
                ObjectIdentifier(KSAVPlayer.self), ObjectIdentifier(KSMEPlayer.self),
            ]
            let currentIsAV = avBackend.contains(ObjectIdentifier(type(of: player)))
            if let nextType = options.playerTypes.first(where: { type in
                let id = ObjectIdentifier(type)
                return !triedEngineTypes.contains(id) && !(currentIsAV && avBackend.contains(id))
            }) {
                triedEngineTypes.append(ObjectIdentifier(nextType))
                let next = nextType.init(url: url, options: options, formatContext: nil)
                self.player = next
                prepareToPlay()
                return
            }
            change(state: .error)
        }
        delegate?.player(layer: self, finish: error)
    }
    public func playerDidClear(player: some MediaPlayerProtocol) {
        guard isCurrent(player) else { return }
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
    isolated deinit {
        player.delegate = nil
        player.stop()
        options.playerLayerDeinit()
    }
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
        // Starting PiP before the item is ready (or with no item)
        // crashes/fails on device; only start from a ready player.
        guard player.isReadyToPlay else { return }
        player.configPIP()
        (player.pipController as? AVPictureInPictureController)?.delegate = self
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
