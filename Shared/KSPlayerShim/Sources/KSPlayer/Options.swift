import Foundation
import AVFoundation
import Combine
import CoreMedia
#if canImport(UIKit)
import UIKit
#endif
import SwiftUI

open class KSOptions: ObservableObject, @unchecked Sendable {
    public var context: String = ""
    public required init() {}
    open func reset() {}
    open func playerLayerDeinit() {}
    public var avOptions: [String: Any] = [:]
    public var isLive: Bool?
    nonisolated(unsafe) public static var isHDRScreen: Bool?
    nonisolated(unsafe) public static var canBackgroundPlay: Bool = false
    #if canImport(UIKit)
    nonisolated(unsafe) public static var supportedInterfaceOrientations: UIInterfaceOrientationMask?
    #endif
    public var startPlayTime: Double = 0
    public var startPlayTimePercentage: Double = 0
    public var startPlayRate: Float = 1
    public var registerRemoteControll: Bool = true
    nonisolated(unsafe) public static var playerTypes: [any MediaPlayerProtocol.Type] = [KSMEPlayer.self, KSAVPlayer.self]
    public static var firstPlayerType: any MediaPlayerProtocol.Type {
        get { playerTypes.first ?? KSMEPlayer.self }
        set { if playerTypes.isEmpty { playerTypes = [newValue] } else { playerTypes[0] = newValue } }
    }
    public static var secondPlayerType: (any MediaPlayerProtocol.Type)? {
        get { playerTypes.count > 1 ? playerTypes[1] : nil }
        set {
            if let newValue {
                if playerTypes.count > 1 { playerTypes[1] = newValue } else { playerTypes.append(newValue) }
            } else if playerTypes.count > 1 { playerTypes.remove(at: 1) }
        }
    }
    nonisolated(unsafe) public static var playerLayerType: KSPlayerLayer.Type = KSComplexPlayerLayer.self
    nonisolated(unsafe) public static var isSecondOpen: Bool = false
    nonisolated(unsafe) public static var isLoopPlay: Bool = false
    nonisolated(unsafe) public static var isAutoPlay: Bool = true
    public var isAutoPlay: Bool = true
    nonisolated(unsafe) public static var isSeekedAutoPlay: Bool = true
    public var isSecondOpen: Bool = false
    public var playbackTimeInterval: Double = 0.5
    public var playerTypes: [any MediaPlayerProtocol.Type] = KSOptions.playerTypes
    public var isLoopPlay: Bool = false
    public var loopRange: ClosedRange<TimeInterval>?
    open func adaptable(state: VideoAdaptationState) -> (Int64, Int64)? { nil }
    open func liveAdaptivePlaybackRate(loadingState: LoadingState) -> Float? { nil }
    nonisolated(unsafe) public static var isAccurateSeek: Bool = false
    public var isAccurateSeek: Bool = false
    public var isSeekedAutoPlay: Bool = true
    public var seekFlags: Int32 = 0
    public var seekInterruptIO: Bool = false
    public var outputURL: URL?
    public var outputMediaType: AVFoundation.AVMediaType?
    nonisolated(unsafe) public static var recordDir: URL?
    public var formatName: String { "" }
    public var formatContextOptions: [String: Any] = [:]
    public var outputFormatContextOptions: [String: Any] = [:]
    open func resolveIO(for url: URL, interrupt: IOInterruptContext) async -> Either<URL, AbstractAVIOContext> {
        .left(url)
    }
    public var decoderOptions: [String: Any] = [:]
    public var lowres: UInt8 = 0
    open func process(assetTrack: some MediaPlayerTrack) {}
    open func makeDecode(packet: Packet) -> any DecodeProtocol { DefaultDecode() }
    open func deinterlace(assetTrack: FFmpegAssetTrack) {}
    open func makeReEncodeTranscode(assetTrack: FFmpegAssetTrack) -> (any ReEncodeTranscodeProtocol)? { nil }
    nonisolated(unsafe) public static var useSystemHTTPProxy: Bool = false
    public let useSystemHTTPProxy: Bool = false
    public var referer: String? {
        get { headers["Referer"] }
        set { headers["Referer"] = newValue }
    }
    public var userAgent: String? {
        get { headers["User-Agent"] }
        set { headers["User-Agent"] = newValue }
    }
    public private(set) var headers: [String: String] = [:]
    public func appendHeader(_ header: [String: String]) {
        for (k, v) in header { headers[k] = v }
    }
    public func setCookie(_ cookies: [HTTPCookie]) {
        headers["Cookie"] = cookies.map { "\($0.name)=\($0.value)" }.joined(separator: "; ")
    }
    nonisolated(unsafe) public static var preferredForwardBufferDuration: Double = 3
    nonisolated(unsafe) public static var maxBufferDuration: Double = 30
    public var seekUsePacketCache: Bool = false
    @Published public var preferredForwardBufferDuration: Double = 3
    public var maxBufferDuration: Double = 30
    open func playable(capacitys: [any CapacityProtocol], isFirst: Bool, isSeek: Bool) -> LoadingState {
        LoadingState(progress: 100, isFirst: isFirst, isSeek: isSeek)
    }
    nonisolated(unsafe) public static var audioPlayerType: any AudioOutput.Type = DefaultAudioOutput.self
    public var audioOutputType: any AudioOutput.Type = DefaultAudioOutput.self
    public var audioFilters: [String] = []
    public var syncDecodeAudio: Bool = false
    open func wantedAudio(tracks: [any MediaPlayerTrack]) -> (any MediaPlayerTrack)? { tracks.first }
    open func audioFrameMaxCount(fps: Float, channelCount: Int) -> UInt16 { 0 }
    open func isAudioRateByFilter() -> Bool { false }
    public var subtitleDisable: Bool = false
    public var subtitleStride: Double = 0
    nonisolated(unsafe) public static var defaultFont: URL?
    nonisolated(unsafe) public static var enableHDRSubtitle: Bool = false
    nonisolated(unsafe) public static var subtitleExposure: Float = 1
    nonisolated(unsafe) public static var isASSUseImageRender: Bool = false
    nonisolated(unsafe) public static var isSRTUseImageRender: Bool = false
    nonisolated(unsafe) public static var isResizeImageSubtitle: Bool = false
    nonisolated(unsafe) public static var stripSubtitleStyle: Bool = false
    nonisolated(unsafe) public static var useMACaptionAppearance: Bool = false
    #if canImport(UIKit)
    nonisolated(unsafe) public static var textColor: UIColor = .white
    nonisolated(unsafe) public static var textStrokeColor: UIColor = .black
    nonisolated(unsafe) public static var textShadowColor: UIColor = .black
    nonisolated(unsafe) public static var textBackgroundColor: UIColor = .clear
    nonisolated(unsafe) public static var textWindowColor: UIColor = .clear
    public static func textFont(size: CGSize) -> UIFont { .systemFont(ofSize: 16) }
    public static func textFont(name: String = textFontName, size: CGFloat) -> UIFont { .systemFont(ofSize: size) }
    #endif
    nonisolated(unsafe) public static var textStrokeWidth: CGFloat = 0
    nonisolated(unsafe) public static var textShadowBlurRadius: CGFloat = 0
    nonisolated(unsafe) public static var textShadowOffset: CGSize = .zero
    nonisolated(unsafe) public static var textWindowCorner: CGFloat = 0
    nonisolated(unsafe) public static var secondarySubtitleMarginV: Int32?
    nonisolated(unsafe) public static var imageSubtitleMargin: CGFloat?
    nonisolated(unsafe) public static var showTranslateSourceText: Bool = false
    nonisolated(unsafe) public static var textFontName: String = ""
    nonisolated(unsafe) public static var subtitleFontSize: Double = 16
    nonisolated(unsafe) public static var textBold: Bool = false
    nonisolated(unsafe) public static var textItalic: Bool = false
    nonisolated(unsafe) public static var textPosition: TextPosition = .bottom
    nonisolated(unsafe) public static var subtitleImageScale: Double = 1
    nonisolated(unsafe) public static var subtitleImageOffset: CGSize = .zero
    nonisolated(unsafe) public static var subtitleDynamicRange: Image.DynamicRange = .standard
    nonisolated(unsafe) public static var isUseNewSubtitleRender: Bool = false
    public var audioRecognizes: [any AudioRecognize] = []
    public var autoSelectEmbedSubtitle: Bool = true
    public var isSeekImageSubtitle: Bool = false
    open func wantedSubtitle(tracks: [any SubtitleInfo]) -> (any SubtitleInfo)? { tracks.first }
    nonisolated(unsafe) public static var enableSensor: Bool = false
    nonisolated(unsafe) public static var isClearVideoWhereReplace: Bool = false
    nonisolated(unsafe) public static var yadifMode: Int = 0
    nonisolated(unsafe) public static var deInterlaceAddIdet: Bool = false
    public let yadifMode: UInt8 = 0
    public let deInterlaceAddIdet: Bool = false
    nonisolated(unsafe) public static var canStartPictureInPictureAutomaticallyFromInline: Bool = false
    nonisolated(unsafe) public static var preferredFrame: Bool = false
    nonisolated(unsafe) public static let displayEnumPlane = PlaneDisplayModel()
    public static let displayEnumVR = VRDisplayModel()
    public static let displayEnumVRBox = VRBoxDisplayModel()
    nonisolated(unsafe) public static var videoSoftDecodeThreadCount: Int = 0
    public var changeDV7ToDV81: Bool = false
    nonisolated(unsafe) public static var audioVideoClockSync: Bool = true
    public var dynamicRange: DynamicRange = .sdr
    public var colorspace: CGColorSpace?
    public var display: any DisplayEnum = PlaneDisplayModel()
    public var videoPipeline: (any VideoPipeline)?
    public var vtFramePipeline: (any VTFramePipeline)?
    public var videoDelay: Double = 0
    public var isRotateByFilter: Bool = false
    public var destinationDynamicRange: DynamicRange?
    public var videoAdaptable: Bool = false
    public var videoFilters: [String] = []
    public var syncDecodeVideo: Bool = false
    public var videoDecodeType: VideoDecodeType = .videotoolbox
    public var hardwareDecode: Bool {
        get { videoDecodeType == .videotoolbox }
        set { videoDecodeType = newValue ? .videotoolbox : .software }
    }
    public var asynchronousDecompression: Bool = true
    public var videoDisable: Bool = false
    public var canStartPictureInPictureAutomaticallyFromInline: Bool = false
    public var automaticWindowResize: Bool = false
    public var videoSoftDecodeThreadCount: Int = 0
    public var isDoubleRefreshRate: Bool = false
    public var renderUseDispatchSourceTimer: Bool = false
    public var brightness: Float = 0
    public var contrast: Float = 1
    public var saturation: Float = 1
    open func preferredFrame(fps: Float) -> Bool { true }
    open func decodeSize(width: Int32, height: Int32) -> CGSize {
        CGSize(width: CGFloat(width), height: CGFloat(height))
    }
    open func recreateContext(hasDecodeSuccess: Bool, isKeyFrame: Bool) -> Bool { false }
    open func wantedVideo(tracks: [any MediaPlayerTrack]) -> (any MediaPlayerTrack)? {
        tracks.first(where: { $0.isEnabled }) ?? tracks.first
    }
    open func videoFrameMaxCount(fps: Float, naturalSize: CGSize, isLive: Bool, reorderSize: Int32) -> UInt8 { 0 }
    open func customizeDar(sar: CGSize, par: CGSize) -> CGSize? { nil }
    open func isUseDisplayLayer(frame: VideoVTBFrame, isHDRScreen: Bool) -> Bool { false }
    open func availableDynamicRange() -> DynamicRange? { nil }
    open func updateVideo(refreshRate: Float, isDovi: Bool, formatDescription: CMFormatDescription) {}
    open func videoClockSync(main: KSClock, nextVideoTime: TimeInterval, fps: Double, frameCount: UInt) -> ClockProcessType { .next }
    nonisolated(unsafe) public static var lockAspectRatio: Bool = false
    nonisolated(unsafe) public static var hudLog: Bool = false
    nonisolated(unsafe) public static var logLevel: LogLevel = .info
    nonisolated(unsafe) public static var logger: any LogHandler = OSLog(lable: "KSPlayer")
    public var timeLog: PerformanceProfiler { PerformanceProfiler() }
    open func urlIO(log: String) {}
    open func filter(log: String) {}
    open func sei(string: String, time: CMTime) {}
}

final class DefaultDecode: DecodeProtocol {}
