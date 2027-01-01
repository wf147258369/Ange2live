import Foundation

// Minimal FFmpeg C-API stubs so host code that referenced Libav* keeps
// compiling after MPV/VLC removal. All operations fail gracefully;
// playback itself is system AVPlayer.
public let AV_TIME_BASE: Int32 = 1_000_000
public let AVMEDIA_TYPE_VIDEO: Int32 = 0
public let AVMEDIA_TYPE_AUDIO: Int32 = 1
public let AVMEDIA_TYPE_SUBTITLE: Int32 = 3
public let AVIO_FLAG_WRITE: Int32 = 2
public let AVIO_SEEKABLE_NORMAL: Int32 = 1
public let AVSEEK_FORCE: Int32 = 0x20000
public let AVSEEK_SIZE: Int32 = 0x10000
public let AV_OPT_SEARCH_CHILDREN: Int32 = 1

public struct AVIOInterruptCB {
    public var callback: (@convention(c) (UnsafeMutableRawPointer?) -> Int32)?
    public var opaque: UnsafeMutableRawPointer?
    public init(callback: (@convention(c) (UnsafeMutableRawPointer?) -> Int32)? = nil,
                opaque: UnsafeMutableRawPointer? = nil) {
        self.callback = callback; self.opaque = opaque
    }
}
public struct AVIOContext {
    public var buffer: UnsafeMutablePointer<UInt8>?
    public var eof_reached: Int32 = 0
    public var seekable: Int32 = 0
    public init() {}
}
public struct AVInputFormat { public var name: UnsafePointer<CChar>?; public init() {} }
public struct AVRational { public var num: Int32 = 0; public var den: Int32 = 1; public init() {} }
public struct AVCodecParameters {
    public var codec_type: Int32 = 0
    public var width: Int32 = 0
    public var height: Int32 = 0
    public var bit_rate: Int64 = 0
    public init() {}
}
public struct AVStream {
    public var index: Int32 = 0
    public var codecpar: UnsafeMutablePointer<AVCodecParameters>?
    public var avg_frame_rate = AVRational()
    public var time_base = AVRational()
    public init() {}
}
public struct AVFormatContext {
    public var duration: Int64 = 0
    public var bit_rate: Int64 = 0
    public var iformat: UnsafeMutablePointer<AVInputFormat>?
    public var nb_streams: UInt32 = 0
    public var streams: UnsafeMutablePointer<UnsafeMutablePointer<AVStream>?>?
    public var pb: UnsafeMutablePointer<AVIOContext>?
    public var opaque: UnsafeMutableRawPointer?
    public var interrupt_callback = AVIOInterruptCB()
    public var io_open: ((UnsafeMutablePointer<AVFormatContext>?,
                           UnsafeMutablePointer<UnsafeMutablePointer<AVIOContext>?>?,
                           UnsafePointer<CChar>?, Int32,
                           UnsafeMutablePointer<OpaquePointer?>?) -> Int32)?
    public var io_close2: ((UnsafeMutablePointer<AVFormatContext>?,
                             UnsafeMutablePointer<AVIOContext>?) -> Int32)?
    public init() {}
}
public struct AVCodecContext { public init() {} }
public struct AVPacket { public init() {} }
public struct AVFrame {
    public var best_effort_timestamp: Int64 = 0
    public var width: Int32 = 0
    public var height: Int32 = 0
    public var format: Int32 = 0
    public var data: (UnsafeMutablePointer<UInt8>?, UnsafeMutablePointer<UInt8>?) = (nil, nil)
    public var linesize: (Int32, Int32) = (0, 0)
    public init() {}
}
public struct SwsContext { public init() {} }
public enum AVPixelFormat: Int32 { case rgba = 26 }
public let AV_PIX_FMT_RGBA = AVPixelFormat.rgba

public func av_dict_set(_ dict: UnsafeMutablePointer<OpaquePointer?>?,
                        _ key: String, _ value: String, _ flags: Int32) -> Int32 { 0 }
public func av_dict_free(_ dict: UnsafeMutablePointer<OpaquePointer?>?) {}
public func avformat_alloc_context() -> UnsafeMutablePointer<AVFormatContext>? {
    let p = UnsafeMutablePointer<AVFormatContext>.allocate(capacity: 1)
    p.initialize(to: AVFormatContext()); return p
}
public func avformat_open_input(_ ps: UnsafeMutablePointer<UnsafeMutablePointer<AVFormatContext>?>,
                                _ url: String,
                                _ fmt: UnsafeMutablePointer<AVInputFormat>?,
                                _ options: UnsafeMutablePointer<OpaquePointer?>?) -> Int32 { -1 }
public func avformat_find_stream_info(_ ic: UnsafeMutablePointer<AVFormatContext>,
                                      _ options: UnsafeMutablePointer<OpaquePointer?>?) -> Int32 { -1 }
public func avformat_close_input(_ s: UnsafeMutablePointer<UnsafeMutablePointer<AVFormatContext>?>) {
    if let p = s.pointee { p.deinitialize(count: 1); p.deallocate(); s.pointee = nil }
}
public func avformat_seek_file(_ s: UnsafeMutablePointer<AVFormatContext>, _ stream: Int32,
                               _ min: Int64, _ ts: Int64, _ max: Int64, _ flags: Int32) -> Int32 { -1 }
public func av_find_input_format(_ name: String) -> UnsafeMutablePointer<AVInputFormat>? { nil }
public func avio_open2(_ s: UnsafeMutablePointer<UnsafeMutablePointer<AVIOContext>?>,
                       _ url: String, _ flags: Int32,
                       _ intCb: UnsafeMutablePointer<AVIOInterruptCB>?,
                       _ options: UnsafeMutablePointer<OpaquePointer?>?) -> Int32 { -1 }
public func avio_closep(_ s: UnsafeMutablePointer<UnsafeMutablePointer<AVIOContext>?>) { s.pointee = nil }
public func avio_read(_ s: UnsafeMutablePointer<AVIOContext>,
                      _ buf: UnsafeMutablePointer<UInt8>, _ size: Int32) -> Int32 { -1 }
public func avio_seek(_ s: UnsafeMutablePointer<AVIOContext>, _ offset: Int64, _ whence: Int32) -> Int64 { -1 }
public func avio_size(_ s: UnsafeMutablePointer<AVIOContext>) -> Int64 { -1 }
public func avio_context_free(_ s: UnsafeMutablePointer<UnsafeMutablePointer<AVIOContext>?>) { s.pointee = nil }
public func av_freep(_ p: UnsafeMutablePointer<UnsafeMutablePointer<UInt8>?>) { p.pointee = nil }
public func av_free(_ p: UnsafeMutablePointer<UInt8>?) {}
public func av_opt_get(_ obj: UnsafeMutablePointer<AVIOContext>, _ name: String,
                       _ search: Int32,
                       _ out: UnsafeMutablePointer<UnsafeMutablePointer<UInt8>?>) -> Int32 { -1 }
public func avcodec_send_packet(_ ctx: UnsafeMutablePointer<AVCodecContext>,
                                _ pkt: UnsafeMutablePointer<AVPacket>?) -> Int32 { -1 }
public func avcodec_receive_frame(_ ctx: UnsafeMutablePointer<AVCodecContext>,
                                  _ frame: UnsafeMutablePointer<AVFrame>) -> Int32 { -1 }
public func avcodec_flush_buffers(_ ctx: UnsafeMutablePointer<AVCodecContext>) {}
public func avcodec_free_context(_ ctx: UnsafeMutablePointer<UnsafeMutablePointer<AVCodecContext>?>) { ctx.pointee = nil }
public func av_frame_alloc() -> UnsafeMutablePointer<AVFrame>? {
    let p = UnsafeMutablePointer<AVFrame>.allocate(capacity: 1)
    p.initialize(to: AVFrame()); return p
}
public func av_frame_free(_ f: UnsafeMutablePointer<UnsafeMutablePointer<AVFrame>?>) {
    if let p = f.pointee { p.deinitialize(count: 1); p.deallocate(); f.pointee = nil }
}
public func av_frame_unref(_ f: UnsafeMutablePointer<AVFrame>) {}
public func sws_alloc_context() -> UnsafeMutablePointer<SwsContext>? {
    let p = UnsafeMutablePointer<SwsContext>.allocate(capacity: 1)
    p.initialize(to: SwsContext()); return p
}
public func sws_free_context(_ c: UnsafeMutablePointer<UnsafeMutablePointer<SwsContext>?>) {
    if let p = c.pointee { p.deinitialize(count: 1); p.deallocate(); c.pointee = nil }
}
public func sws_scale_frame(_ c: UnsafeMutablePointer<SwsContext>,
                            _ dst: UnsafeMutablePointer<AVFrame>,
                            _ src: UnsafeMutablePointer<AVFrame>) -> Int32 { -1 }
public func av_image_copy_plane(_ dst: UnsafeMutablePointer<UInt8>, _ dstLinesize: Int32,
                                _ src: UnsafePointer<UInt8>, _ srcLinesize: Int32,
                                _ bytewidth: Int32, _ height: Int32) {}

extension URL {
    public var ffmpegString: String { absoluteString }
    public var isSubtitle: Bool {
        ["srt", "ass", "ssa", "vtt", "sub", "ttml", "dfxp", "sbv", "smi", "sami", "mpl", "tmp"]
            .contains(pathExtension.lowercased())
    }
}
extension Dictionary where Key == String, Value == Any {
    public var avOptions: OpaquePointer? { nil }
}
extension CGSize {
    public var isHorizonal: Bool { width > height }
}
