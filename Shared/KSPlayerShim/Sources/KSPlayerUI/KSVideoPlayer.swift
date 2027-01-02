import Foundation
import KSPlayer
import SwiftUI
#if canImport(UIKit)
import UIKit
#endif

public struct KSVideoPlayer {
    @ObservedObject public var coordinator: Coordinator
    public let url: URL
    public let options: KSOptions
    public init(coordinator: Coordinator, url: URL, options: KSOptions) {
        self.coordinator = coordinator
        self.url = url
        self.options = options
    }
    public init(playerLayer: KSPlayerLayer) {
        // Coordinator/KSPlayerLayer are @MainActor; callers construct this
        // on the main thread (SwiftUI body), so assume isolation.
        let parts = MainActor.assumeIsolated {
            (Coordinator(playerLayer: playerLayer), playerLayer.url, playerLayer.options)
        }
        self.init(coordinator: parts.0, url: parts.1, options: parts.2)
    }
    public init?(coordinator: Coordinator) {
        guard let playerLayer = MainActor.assumeIsolated({ coordinator.playerLayer }) else { return nil }
        self.init(playerLayer: playerLayer)
    }
}
extension KSVideoPlayer: Equatable {
    public nonisolated static func == (lhs: KSVideoPlayer, rhs: KSVideoPlayer) -> Bool {
        lhs.url == rhs.url
    }
}
extension KSVideoPlayer {
    public func onBufferChanged(_ handler: @escaping (Int, TimeInterval) -> Void) -> Self {
        MainActor.assumeIsolated { coordinator.onBufferChanged = handler }
        return self
    }
    public func onFinish(_ handler: @escaping (KSPlayerLayer, Error?) -> Void) -> Self {
        MainActor.assumeIsolated { coordinator.onFinish = handler }
        return self
    }
    public func onPlay(_ handler: @escaping (TimeInterval, TimeInterval) -> Void) -> Self {
        MainActor.assumeIsolated { coordinator.onPlay = handler }
        return self
    }
    public func onStateChanged(_ handler: @escaping (KSPlayerLayer, KSPlayerState) -> Void) -> Self {
        MainActor.assumeIsolated { coordinator.onStateChanged = handler }
        return self
    }
}

extension KSVideoPlayer: UIViewRepresentable {
    public func makeCoordinator() -> Coordinator { coordinator }
    public func makeUIView(context: Context) -> UIView {
        context.coordinator.makeView(url: url, options: options)
    }
    public func updateUIView(_ view: UIView, context: Context) {
        let coordinator = context.coordinator
        coordinator.mountedView = view
        if coordinator.playerLayer == nil || coordinator.playerLayer?.url != url {
            // makeView builds its own container; embed the (possibly new)
            // layer into SwiftUI's actual view or the surface stays black
            // with the retired player's view.
            _ = coordinator.makeView(url: url, options: options)
            coordinator.mountedView = view
        }
        coordinator.playerLayer?.updateUIView(view)
    }
    public static func dismantleUIView(_ view: UIView, coordinator: Coordinator) {
        // SwiftUI can mount the replacement surface (same shared
        // coordinator) before dismantling the old one during layout/branch
        // changes. Dismantling the stale view must not stop the player the
        // new surface is already showing — that cancelled the load and the
        // remount then refetched the stream (single-use HLS masters fail
        // that second fetch: "Operation Stopped").
        guard coordinator.mountedView === view || coordinator.mountedView == nil else { return }
        // Deferred: resetting synchronously here publishes state changes
        // from inside SwiftUI's view-teardown pass (back-navigation
        // crash); pause now, tear down next runloop if still unmounted.
        coordinator.scheduleResetPlayer()
    }
}

extension KSVideoPlayer {
    @MainActor public final class Coordinator: ObservableObject {
        @Published public var state: KSPlayerState = .initialized
        @Published public var isMuted: Bool = false {
            didSet { playerLayer?.player.isMuted = isMuted }
        }
        @Published public var playbackVolume: Float = 1.0 {
            didSet { playerLayer?.player.playbackVolume = playbackVolume }
        }
        @Published public var isScaleAspectFill = false {
            didSet {
                playerLayer?.player.contentMode = isScaleAspectFill ? .scaleAspectFill : .scaleAspectFit
                playerLayer?.subtitleView.contentMode = isScaleAspectFill ? .scaleAspectFill : .scaleAspectFit
            }
        }
        @Published public var isRecord = false
        @Published public var playbackRate: Float = 1.0 {
            didSet { playerLayer?.player.playbackRate = playbackRate }
        }
        @Published public var isMaskShow = true {
            didSet { if isMaskShow != oldValue { mask(show: isMaskShow) } }
        }
        public var timemodel = ControllerTimeModel()
        public weak var mountedView: UIView?
        public var playerLayer: KSPlayerLayer? {
            didSet {
                guard let oldValue, oldValue !== playerLayer,
                      !oldValue.isPictureInPictureActive else { return }
                oldValue.delegate = nil
                oldValue.stop()
            }
        }
        private var delayHide: Task<Void, Error>?
        public var onPlay: ((TimeInterval, TimeInterval) -> Void)?
        public var onFinish: ((KSPlayerLayer, Error?) -> Void)?
        public var onStateChanged: ((KSPlayerLayer, KSPlayerState) -> Void)?
        public var onBufferChanged: ((Int, TimeInterval) -> Void)?
        public var onURLChanged: ((KSPlayerLayer, URL) -> Void)?

        public init(playerLayer: KSPlayerLayer) {
            self.playerLayer = playerLayer
            playerLayer.delegate = self
            state = playerLayer.state
        }
        public init() {}

        public func makeView(url: URL, options: KSOptions) -> UIView {
            if let playerLayer {
                playerLayer.delegate = self
                if playerLayer.url != url {
                    playerLayer.set(url: url, options: options)
                } else if options.isAutoPlay, playerLayer.state == .initialized {
                    // Same URL but never prepared (e.g. layer created before
                    // options were applied): kick playback instead of
                    // leaving the connecting cover up. Preparing/buffering/
                    // paused states are left alone: repreparing would
                    // refetch the stream.
                    playerLayer.prepareToPlay()
                }
                state = playerLayer.state
                let view = playerLayer.makeUIView()
                mountedView = view
                return view
            }
            let layer = KSOptions.playerLayerType.init(url: url, options: options, delegate: self)
            playerLayer = layer
            let view = layer.makeUIView()
            mountedView = view
            // Prepare only once mounted and owned by this coordinator
            // (see KSPlayerLayer.init): preparing earlier let a discarded
            // first surface cancel the load and forced a refetch.
            if options.isAutoPlay { layer.prepareToPlay() }
            state = layer.state
            return view
        }
        /// Pause immediately, tear down on the next runloop unless a
        /// surface remounted meanwhile (cancelled swipe-back, room
        /// switch reusing this coordinator with a new layer).
        public func scheduleResetPlayer() {
            // Nothing synchronous here: pause() publishes state through
            // the layer delegate into @Published + host callbacks, and
            // doing that inside SwiftUI dismantle / back-navigation
            // teardown crashed on every exit path (playing, failed,
            // recording). Defer the whole teardown one runloop and
            // retain the layer so it is stopped even if this
            // coordinator is released first.
            let layer = playerLayer
            mountedView = nil
            DispatchQueue.main.async { [weak self] in
                if let self, self.playerLayer === layer, self.mountedView == nil {
                    self.resetPlayer()
                } else if let layer {
                    layer.delegate = nil
                    layer.stop()
                }
            }
        }
        public func resetPlayer() {
            guard playerLayer != nil || state != .initialized else { return }
            onStateChanged = nil
            onPlay = nil
            onFinish = nil
            onBufferChanged = nil
            delayHide?.cancel()
            delayHide = nil
            mountedView = nil
            playerLayer?.delegate = nil
            playerLayer = nil
            if state != .initialized { state = .initialized }
        }
        public func skip(interval: Int) {
            if let playerLayer {
                seek(time: playerLayer.player.currentPlaybackTime + TimeInterval(interval))
            }
        }
        public func seek(time: TimeInterval) {
            playerLayer?.seek(time: time)
        }
        public func mask(show: Bool, autoHide: Bool = true) {
            if isMaskShow != show { isMaskShow = show }
            if show {
                delayHide?.cancel()
                if state == .bufferFinished, autoHide {
                    delayHide = Task { [weak self] in
                        try await Task.sleep(nanoseconds: 3_000_000_000)
                        guard let self, state == .bufferFinished else { return }
                        isMaskShow = false
                    }
                }
            }
        }
    }
}

extension KSVideoPlayer.Coordinator: @preconcurrency KSPlayerLayerDelegate {
    public func player(layer: KSPlayerLayer, state: KSPlayerState) {
        if self.state != state { self.state = state }
        onStateChanged?(layer, state)
        if state == .readyToPlay {
            playbackRate = layer.player.playbackRate
            timemodel.fileSize = layer.player.fileSize
            isMaskShow = false
        } else if state != .preparing, !state.isPlaying, !isMaskShow {
            isMaskShow = true
        }
    }
    public func player(layer: KSPlayerLayer, currentTime: TimeInterval, totalTime: TimeInterval) {
        onPlay?(currentTime, totalTime)
        let current = max(0, Int(ceil(currentTime)))
        let total = max(0, Int(ceil(totalTime)))
        if timemodel.currentTime != current { timemodel.currentTime = current }
        if timemodel.totalTime != total { timemodel.totalTime = total }
        let playable = max(0, Int(ceil(layer.player.playableTime)))
        if timemodel.bufferTime != playable { timemodel.bufferTime = playable }
    }
    public func player(layer: KSPlayerLayer, finish error: Error?) {
        onFinish?(layer, error)
    }
    public func player(layer: KSPlayerLayer, bufferedCount: Int, consumeTime: TimeInterval) {
        onBufferChanged?(bufferedCount, consumeTime)
    }
    public func player(layer: KSPlayerLayer, url: URL) {
        onURLChanged?(layer, url)
    }
}

public final class ControllerTimeModel: ObservableObject {
    @Published public var currentTime = 0
    @Published public var totalTime = 1
    @Published public var bufferTime = 0
    public var fileSize = Int64(1)
    public init() {}
}

