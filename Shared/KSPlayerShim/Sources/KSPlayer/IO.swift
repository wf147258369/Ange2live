import Foundation
import AVFoundation

public protocol DownloadProtocol: AnyObject {}
public protocol PlayList: AnyObject {}
public protocol MovieStream: AnyObject {}
public protocol PlayFileProtocol: AnyObject {}
public protocol PreLoadProtocol: AnyObject {}
public protocol CacheEntryProtocol: AnyObject {}

open class AbstractAVIOContext: DownloadProtocol, @unchecked Sendable {
    public let bufferSize: Int32
    public init(bufferSize: Int32 = 256 * 1024) { self.bufferSize = bufferSize }
    open func read(buffer: UnsafeMutablePointer<UInt8>?, size: Int32) -> Int32 { -1 }
    open func write(buffer: UnsafePointer<UInt8>?, size: Int32) -> Int32 { -1 }
    open func seek(offset: Int64, whence: Int32) -> Int64 { -1 }
    open func fileSize() -> Int64 { -1 }
    open func close() {}
    open func nextAVOptions() -> UnsafeMutableRawPointer? { nil }
    public func getContext(writable: Bool = false) -> UnsafeMutablePointer<AVIOContext>? { nil }
}

public final class IOInterruptContext: @unchecked Sendable {
    public var flag: Bool = false
    private let block: (@Sendable () -> Bool)?
    public init(_ block: (@Sendable () -> Bool)? = nil) { self.block = block }
    public var interrupt: Bool { flag || (block?() ?? false) }
}

public final class FormatContext: @unchecked Sendable {
    public let interrupt: IOInterruptContext
    public let formatCtx: UnsafeMutablePointer<AVFormatContext>
    public let ioContext: AbstractAVIOContext?
    public let duration: TimeInterval
    public let fileSize: Int64
    public let bitrate: Int64
    public let assetTracks: [FFmpegAssetTrack]
    public let formatName: String
    public let seekByBytes: Bool = false
    public let byteSeek: Bool = false
    public var seekable: Bool { true }
    public var bytesRead: Int64 { 0 }
    private var closed = false

    public init(formatCtx: UnsafeMutablePointer<AVFormatContext>, fileSize: Int64,
                interrupt: IOInterruptContext, ioContext: AbstractAVIOContext? = nil,
                options: KSOptions?) {
        self.formatCtx = formatCtx
        self.fileSize = fileSize
        self.interrupt = interrupt
        self.ioContext = ioContext
        let dur = formatCtx.pointee.duration
        self.duration = dur > 0 ? Double(dur) / Double(AV_TIME_BASE) : 0
        self.bitrate = formatCtx.pointee.bit_rate
        self.formatName = formatCtx.pointee.iformat.flatMap { fmt in fmt.pointee.name.map { String(cString: $0) } } ?? ""
        var tracks: [FFmpegAssetTrack] = []
        let count = Int(formatCtx.pointee.nb_streams)
        if let streams = formatCtx.pointee.streams {
            for i in 0..<count {
                guard let stream = streams[i] else { continue }
                let track = FFmpegAssetTrack()
                track.trackID = stream.pointee.index
                if let par = stream.pointee.codecpar {
                    switch par.pointee.codec_type {
                    case AVMEDIA_TYPE_VIDEO:
                        track.mediaType = .video
                        track.naturalSize = CGSize(width: CGFloat(par.pointee.width),
                                                   height: CGFloat(par.pointee.height))
                    case AVMEDIA_TYPE_AUDIO: track.mediaType = .audio
                    case AVMEDIA_TYPE_SUBTITLE: track.mediaType = .subtitle
                    default: track.mediaType = .video
                    }
                    track.bitRate = par.pointee.bit_rate
                }
                if stream.pointee.avg_frame_rate.den != 0 {
                    track.nominalFrameRate = Float(stream.pointee.avg_frame_rate.num)
                        / Float(stream.pointee.avg_frame_rate.den)
                }
                tracks.append(track)
            }
        }
        self.assetTracks = tracks
    }

    public convenience init(url: URL, options: KSOptions? = nil, inFormat: String? = nil) async throws {
        var ctx: UnsafeMutablePointer<AVFormatContext>?
        let interrupt = IOInterruptContext()
        guard avformat_open_input(&ctx, url.absoluteString, nil, nil) >= 0, let ctx else {
            throw KSPlayerError(code: -1, description: "open failed")
        }
        _ = avformat_find_stream_info(ctx, nil)
        self.init(formatCtx: ctx, fileSize: 0, interrupt: interrupt, options: options)
    }
    public convenience init(string: String, options: KSOptions? = nil, inFormat: String? = nil) async throws {
        try await self.init(url: URL(string: string) ?? URL(fileURLWithPath: string), options: options)
    }
    public convenience init(io: Either<URL, AbstractAVIOContext>, options: KSOptions? = nil,
                            inFormat: String? = nil,
                            interruptBlock: (@Sendable () -> Bool)? = nil) async throws {
        switch io {
        case .left(let url): try await self.init(url: url, options: options)
        case .right: throw KSPlayerError(code: -1, description: "custom IO unsupported")
        }
    }
    public func pause() {}
    public func play() {}
    public func performSeek(time: TimeInterval, flags: Int32 = 1, streamIndex: Int32 = -1) -> Int32 {
        avformat_seek_file(formatCtx, streamIndex, Int64.min,
                           Int64(time * Double(AV_TIME_BASE)), Int64.max, flags)
    }
    public func read() -> Packet? { nil }
    public func time(index: Int32, timestamp: Int64) -> Double? {
        guard index >= 0, Int(index) < Int(formatCtx.pointee.nb_streams),
              let streams = formatCtx.pointee.streams, let stream = streams[Int(index)] else { return nil }
        let tb = stream.pointee.time_base
        guard tb.den != 0 else { return nil }
        return Double(timestamp) * Double(tb.num) / Double(tb.den)
    }
    public func close() {
        guard !closed else { return }
        closed = true
        var ctx: UnsafeMutablePointer<AVFormatContext>? = formatCtx
        avformat_close_input(&ctx)
        ioContext?.close()
    }
    public func chapters() -> [Chapter] { [] }
    public func subtitleAssetTrackMap(options: KSOptions) -> [Int32: FFmpegAssetTrack] { [:] }
    public func loadedTime() -> (UInt64, Either<Double, Double>)? { nil }
    deinit { close() }
}

public struct FormatContextError: Error {
    public let formatContext: FormatContext
    public let underlyingError: any Error
    public init(formatContext: FormatContext, underlyingError: any Error) {
        self.formatContext = formatContext
        self.underlyingError = underlyingError
    }
}

public protocol PlayerItem {
    var url: URL? { get }
}
extension AVPlayerItem: @preconcurrency PlayerItem {
    public var url: URL? {
        (asset as? AVURLAsset)?.url
    }
}

public final class MEPlayerItem: @unchecked Sendable, PlayerItem {
    public enum Event {
        case open, startReading, startDecode, pause, resume
        case seek(to: TimeInterval, useCache: Bool, completion: (@Sendable (Bool) -> Void)?)
        case endOfStream, close, opened
        case trackFinished(AVFoundation.AVMediaType)
        case failed(any Error)
    }
    public let options: KSOptions
    public let io: Either<URL, AbstractAVIOContext>
    public var url: URL? { if case .left(let u) = io { return u }; return nil }
    public var ioContext: AbstractAVIOContext? { if case .right(let c) = io { return c }; return nil }
    public var chapters: [Chapter] { [] }
    public var playbackRate: Float = 1
    public var currentPlaybackTime: TimeInterval = 0
    public var duration: Double = 0
    public var fileSize: Int64 = 0
    public var naturalSize: CGSize?
    public var dynamicInfo = DynamicInfo(metadata: { [:] }, bytesRead: { 0 },
                                         audioBitrate: { 0 }, videoBitrate: { 0 })
    public init(io: Either<URL, AbstractAVIOContext>, options: KSOptions) {
        self.io = io; self.options = options
    }
    public convenience init(url: URL, options: KSOptions, formatContext: FormatContext?) {
        self.init(io: .left(url), options: options)
    }
    public convenience init(url: URL, options: KSOptions) {
        self.init(io: .left(url), options: options)
    }
    public func send(_ event: Event) {}
    public func startRecord(url: URL, mediaType: AVFoundation.AVMediaType? = nil) {}
}

public protocol DecodeProtocol: AnyObject, Sendable {
    func decode()
    func doFlushCodec()
    func shutdown()
}
extension DecodeProtocol {
    public func decode() {}
    public func doFlushCodec() {}
    public func shutdown() {}
}
