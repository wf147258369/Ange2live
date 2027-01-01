import Foundation
import AVFoundation
import Combine
import CoreMedia
#if canImport(UIKit)
import UIKit
#else
import AppKit
public typealias UIView = NSView
public typealias UIViewController = NSViewController
public typealias UIColor = NSColor
public typealias UIFont = NSFont
public typealias UIImage = NSImage
public typealias UITouch = NSTouch
#endif
import SwiftUI

public enum Either<Left, Right> {
    case left(Left)
    case right(Right)
}
extension Either: Sendable where Left: Sendable, Right: Sendable {}

public struct Chapter {
    public let start: TimeInterval
    public let end: TimeInterval
    public let title: String
    public init(start: TimeInterval, end: TimeInterval, title: String) {
        self.start = start; self.end = end; self.title = title
    }
}

public final class DynamicInfo: ObservableObject, @unchecked Sendable {
    @Published public private(set) var displayFPS: Float = 0
    @Published public private(set) var networkSpeed: Float = 0
    private let metadataBlock: () -> [String: String]
    private let bytesBlock: () -> Int64
    private let audioBlock: () -> Int
    private let videoBlock: () -> Int
    public var metadata: [String: String] { metadataBlock() }
    public var bytesRead: Int64 { bytesBlock() }
    public var audioBitrate: Int { audioBlock() }
    public var videoBitrate: Int { videoBlock() }
    public var audioVideoSyncDiff: Float = 0
    public var averageAudioVideoSyncDiff: Float = 0
    public var droppedVideoFrameCount: UInt32 = 0
    public var droppedVideoPacketCount: UInt32 = 0
    public init(metadata: @escaping () -> [String: String], bytesRead: @escaping () -> Int64,
                audioBitrate: @escaping () -> Int, videoBitrate: @escaping () -> Int) {
        metadataBlock = metadata; bytesBlock = bytesRead
        audioBlock = audioBitrate; videoBlock = videoBitrate
    }
    public init(displayFPSBlock: @escaping @Sendable () -> Float,
                accessLogEvent: @escaping () -> [AVPlayerItemAccessLogEvent],
                bytesReadBlock: @escaping () -> Int64) {
        metadataBlock = { [:] }; bytesBlock = bytesReadBlock
        audioBlock = { 0 }; videoBlock = { 0 }
    }
    public func update() {}
}

public enum MediaPlaybackState: Int, Sendable {
    case idle, playing, paused, seeking, finished, stopped
}
public enum MediaLoadState: Int, Sendable {
    case idle, loading, playable, playthroughOK, stalled
}

public enum KSPlayerState: CustomStringConvertible, Sendable, Equatable, Hashable {
    case initialized, preparing, readyToPlay, buffering, bufferFinished, paused, playedToTheEnd, error
    public var description: String { String(describing: type(of: self)) }
    public var isPlaying: Bool { self == .bufferFinished || self == .readyToPlay }
}

public enum KSPlayerErrorCode: String, Sendable {
    case formatOpenInput, avioOpen, readFrame, codecContextCreate, codecContextSetParam, codesContextOpen
    case codecVideoReceiveFrame, codecAudioReceiveFrame, videoTracksUnplayable, noStream
    case unknown
}

public struct KSPlayerError: LocalizedError, CustomNSError, CustomStringConvertible {
    public static let errorDomain = "KSPlayerErrorDomain"
    public let code: Int32
    public let message: String?
    public init(code: Int32) { self.code = code; self.message = nil }
    public init(code: Int32 = 0, description: String) { self.code = code; self.message = description }
    public init(errorCode: KSPlayerErrorCode) { self.code = -1; self.message = errorCode.rawValue }
    public init(errorCode: KSPlayerErrorCode, avErrorCode: Int32) {
        self.code = avErrorCode; self.message = errorCode.rawValue
    }
    public var errorCode: Int { Int(code) }
    public var errorDescription: String? { message ?? "KSPlayerError \(code)" }
    public var localizedDescription: String { errorDescription ?? "" }
    public var description: String { localizedDescription }
    public static let exit = KSPlayerError(code: -1414092869)
    public static let eof = KSPlayerError(code: -541478725)
    public static let httpUnauthorized = KSPlayerError(code: -825242872)
    public static let httpForbidden = KSPlayerError(code: -858797304)
    public static let httpServerError = KSPlayerError(code: -1482175992)
    public static let tryAgain = KSPlayerError(code: -11)
    public static let decoderNotFound = KSPlayerError(code: -1128613112)
    public static let invalidData = KSPlayerError(code: -1094995529)
    public static let demuxerNotFound = KSPlayerError(code: -1296385272)
    public static let streamNotFound = KSPlayerError(code: -1381258232)
}

public enum LogLevel: Int32, CustomStringConvertible, Sendable {
    case panic = -8, fatal, error, warning, info, debug, verbose
    public var description: String { String(describing: type(of: self)) }
}
public protocol LogHandler: Sendable {
    func log(level: LogLevel, message: any CustomStringConvertible, file: String, function: String, line: UInt)
}
public final class OSLog: LogHandler, @unchecked Sendable {
    public let label: String
    public init(lable: String) { label = lable }
    public func log(level: LogLevel, message: any CustomStringConvertible, file: String, function: String, line: UInt) {}
}
public final class FileLog: LogHandler, @unchecked Sendable {
    public init(fileHandle: FileHandle) {}
    public func log(level: LogLevel, message: any CustomStringConvertible, file: String, function: String, line: UInt) {}
}
public func KSLog(_ message: String) {}

public struct KSClock {
    public var lastMediaTime: CFTimeInterval = 0
    public var position: Int64 = 0
    public var rate: Double = 1
    public var time: CMTime = .zero
    public init() {}
}
public enum ClockProcessType { case next, remain, drop, flush }

public enum DynamicRange: Int32, CustomStringConvertible, Sendable {
    case sdr = 0, hdr10, hdr10Plus, dolbyVision, hlg
    public var description: String { String(describing: type(of: self)) }
    public var isHDR: Bool { self != .sdr }
    public static var availableHDRModes: [DynamicRange] { [.sdr] }
}
public enum HDRType: Hashable, Sendable { case sdr, hdr10, dolbyVision, hlg }
public enum VideoDecodeType: String, Sendable { case videotoolbox, software, auto }
public enum TextPosition: Sendable { case bottom, top, center }

public struct LoadingState {
    public var maxLoadedTime: TimeInterval = 0
    public let minLoadedTime: TimeInterval
    public let progress: UInt8
    public let packetCount: UInt
    public let frameCount: UInt
    public let isEndOfFile: Bool
    public let isFirst: Bool
    public let isSeek: Bool
    public var isPlayable: Bool { progress >= 100 || maxLoadedTime > 0 }
    public init(minLoadedTime: TimeInterval = 0, progress: UInt8 = 0, packetCount: UInt = 0,
                frameCount: UInt = 0, isEndOfFile: Bool = false, isFirst: Bool = false, isSeek: Bool = false) {
        self.minLoadedTime = minLoadedTime; self.progress = progress
        self.packetCount = packetCount; self.frameCount = frameCount
        self.isEndOfFile = isEndOfFile; self.isFirst = isFirst; self.isSeek = isSeek
    }
}
public struct VideoAdaptationState {
    public struct BitRateState { public let bitRate: Int64; public init(bitRate: Int64 = 0) { self.bitRate = bitRate } }
    public let bitRates: [Int64] = []
    public let duration: TimeInterval = 0
    public var fps: Float = 0
    public var bitRateStates: [BitRateState] = []
    public var currentPlaybackTime: Double = 0
    public var isPlayable: Bool = false
    public var loadedCount: UInt = 0
    public init() {}
}
public protocol CapacityProtocol: AnyObject {}
public protocol DisplayEnum: AnyObject {
    func touchesMoved(touch: UITouch)
}
extension DisplayEnum {
    public func touchesMoved(touch: UITouch) {}
}
public final class PlaneDisplayModel: DisplayEnum { public init() {} }
public final class VRDisplayModel: DisplayEnum { public init() {} }
public final class VRBoxDisplayModel: DisplayEnum { public init() {} }
public protocol VideoPipeline: AnyObject {}
public protocol VTFramePipeline: AnyObject {}
public protocol PacketPipeline: AnyObject {}
public protocol AudioOutput: AnyObject {
    var renderSource: (any AudioOutputRenderSourceDelegate)? { get set }
    var playbackRate: Float { get set }
    var volume: Float { get set }
    var outputLatency: TimeInterval { get }
    var isMuted: Bool { get set }
    init()
    func prepare(audioFormat: AVAudioFormat)
    func play()
    func pause()
    func flush()
    func stop()
}
extension AudioOutput {
    public var outputLatency: TimeInterval { 0 }
    public func prepare(audioFormat: AVAudioFormat) {}
    public func play() {}
    public func pause() {}
    public func flush() {}
    public func stop() {}
}
public final class DefaultAudioOutput: AudioOutput {
    public weak var renderSource: (any AudioOutputRenderSourceDelegate)?
    public var playbackRate: Float = 1
    public var volume: Float = 1
    public var isMuted: Bool = false
    public init() {}
}
/// Host selects this by type (options.audioOutputType); AVPlayer renders audio
/// itself, so this is an inert AudioOutput like DefaultAudioOutput.
public final class AudioRendererPlayer: AudioOutput {
    public weak var renderSource: (any AudioOutputRenderSourceDelegate)?
    public var playbackRate: Float = 1
    public var volume: Float = 1
    public var isMuted: Bool = false
    public init() {}
}
public protocol AudioRecognize: AnyObject {
    var subtitleID: String { get }
    var name: String { get }
    var delay: TimeInterval { get set }
    var languageCode: String? { get }
    var isSrt: Bool { get }
    var isSelected: Bool { get set }
    func append(frame: AudioFrame)
    func search(with query: KSSubtitleQuery) -> [SubtitlePart]
}
public protocol VideoOutput: AnyObject {}
public protocol KSDrawable: AnyObject {}
public protocol Drawable: AnyObject {
    func draw(frame: VideoVTBFrame, display: any DisplayEnum, pipeline: (any VideoPipeline)?)
    func clear()
}
public final class VideoVTBFrame {
    public init() {}
    public var formatDescription: CMFormatDescription?
    public var isHDR: Bool = false
}
public final class Packet {
    public var assetTrack: FFmpegAssetTrack?
    public var corePacket: UnsafeMutablePointer<AVPacket>?
    public init() {}
}
public protocol ReEncodeTranscodeProtocol: AnyObject {}
public enum FFmpegFieldOrder: UInt8, Sendable, CustomStringConvertible {
    case unknown, progressive, tt, bb, tb, bt
    public var description: String { String(describing: type(of: self)) }
}
public struct DOVIDecoderConfigurationRecord: Sendable {
    public let dv_version_major: UInt8
    public let dv_version_minor: UInt8
    public var dv_profile: UInt8
    public var dv_level: UInt8
    public let rpu_present_flag: UInt8
    public var el_present_flag: UInt8
    public let bl_present_flag: UInt8
    public var dv_bl_signal_compatibility_id: UInt8
    public var dv_md_compression: UInt8
    public init(dv_version_major: UInt8, dv_version_minor: UInt8, dv_profile: UInt8, dv_level: UInt8,
                rpu_present_flag: UInt8, el_present_flag: UInt8, bl_present_flag: UInt8,
                dv_bl_signal_compatibility_id: UInt8, dv_md_compression: UInt8) {
        self.dv_version_major = dv_version_major; self.dv_version_minor = dv_version_minor
        self.dv_profile = dv_profile; self.dv_level = dv_level
        self.rpu_present_flag = rpu_present_flag; self.el_present_flag = el_present_flag
        self.bl_present_flag = bl_present_flag
        self.dv_bl_signal_compatibility_id = dv_bl_signal_compatibility_id
        self.dv_md_compression = dv_md_compression
    }
}
public final class FFmpegAssetTrack: MediaPlayerTrack {
    public var description: String { name.isEmpty ? "track" : name }
    public var mediaType: AVFoundation.AVMediaType = .video
    public var nominalFrameRate: Float = 0
    public var bitRate: Int64 = 0
    public var bitDepth: Int32 = 8
    public var reorderSize: Int32 = 0
    public var rotation: UInt16 = 0
    public var fieldOrder: FFmpegFieldOrder = .unknown
    public var dovi: DOVIDecoderConfigurationRecord?
    public var trackID: Int32 = 0
    public var name: String = ""
    public var languageCode: String?
    public var isEnabled: Bool = true
    public var isImageSubtitle: Bool = false
    public var formatDescription: CMFormatDescription?
    public var naturalSize: CGSize = .zero
    public init() {}
    public func createContext(options: KSOptions) throws -> UnsafeMutablePointer<AVCodecContext> {
        throw KSPlayerError(code: -1, description: "decoder context unavailable in mpv shim")
    }
}
public final class PerformanceProfiler {
    public init() {}
    public func log(_ name: String) {}
}

public typealias UIViewContentMode = UIView.ContentMode
