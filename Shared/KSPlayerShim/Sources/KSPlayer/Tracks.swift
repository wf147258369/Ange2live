import Foundation
import AVFoundation
import Combine
import CoreMedia
#if canImport(UIKit)
import UIKit
#endif
import SwiftUI

public protocol MediaPlayerTrack: AnyObject, CustomStringConvertible {
    var mediaType: AVFoundation.AVMediaType { get }
    var nominalFrameRate: Float { get }
    var bitRate: Int64 { get }
    var bitDepth: Int32 { get }
    var reorderSize: Int32 { get }
    var rotation: UInt16 { get }
    var fieldOrder: FFmpegFieldOrder { get }
    var dovi: DOVIDecoderConfigurationRecord? { get }
    var trackID: Int32 { get }
    var name: String { get }
    var languageCode: String? { get }
    var isEnabled: Bool { get set }
    var isImageSubtitle: Bool { get }
    var formatDescription: CMFormatDescription? { get }
    var naturalSize: CGSize { get }
}
extension MediaPlayerTrack {
    public var mediaType: AVFoundation.AVMediaType { .video }
    public var nominalFrameRate: Float { 0 }
    public var bitRate: Int64 { 0 }
    public var bitDepth: Int32 { 8 }
    public var reorderSize: Int32 { 0 }
    public var rotation: UInt16 { 0 }
    public var fieldOrder: FFmpegFieldOrder { .unknown }
    public var dovi: DOVIDecoderConfigurationRecord? { nil }
    public var naturalSize: CGSize { .zero }
    public var codecType: FourCharCode { 0 }
    public var dynamicRange: DynamicRange? { nil }
    public var isDovi: Bool { false }
}

public struct SubtitlePart {
    public var start: TimeInterval
    public var end: TimeInterval
    public var text: String?
    public init(start: TimeInterval = 0, end: TimeInterval = 0, text: String? = nil) {
        self.start = start; self.end = end; self.text = text
    }
}
public struct KSSubtitleQuery {
    public var time: TimeInterval
    public init(time: TimeInterval = 0) { self.time = time }
}

public protocol SubtitleInfo: AnyObject {
    var subtitleID: String { get }
    var name: String { get }
    var languageCode: String? { get }
    var isSelected: Bool { get set }
    var delay: TimeInterval { get set }
    func search(with query: KSSubtitleQuery) -> [SubtitlePart]
}
extension SubtitleInfo {
    public func search(with query: KSSubtitleQuery) -> [SubtitlePart] { [] }
}

public protocol SubtitleDataSource: AnyObject {
    var infos: [any SubtitleInfo] { get }
}
public protocol ConstantSubtitleDataSource: SubtitleDataSource {
    func infos() -> [any SubtitleInfo]
}
extension ConstantSubtitleDataSource {
    public var infos: [any SubtitleInfo] { infos() }
}

public final class URLSubtitleInfo: SubtitleInfo {
    public let subtitleID: String
    public let name: String
    public let downloadURL: URL
    public let url: URL
    public let userAgent: String?
    public let languageCode: String?
    public var isSelected: Bool = false
    public var delay: TimeInterval = 0
    public init(url: URL) {
        self.subtitleID = url.absoluteString
        self.name = url.lastPathComponent
        self.downloadURL = url
        self.url = url
        self.userAgent = nil
        self.languageCode = nil
    }
    public init(subtitleID: String, name: String, url: URL, userAgent: String? = nil, languageCode: String? = nil) {
        self.subtitleID = subtitleID
        self.name = name
        self.downloadURL = url
        self.url = url
        self.userAgent = userAgent
        self.languageCode = languageCode
    }
    public func search(with query: KSSubtitleQuery) -> [SubtitlePart] { [] }
}

public final class SubtitleModel: ObservableObject {
    @Published public var subtitleInfos: [any SubtitleInfo] = []
    @Published public var selectedSubtitleInfo: (any SubtitleInfo)? {
        didSet { oldValue?.isSelected = false; selectedSubtitleInfo?.isSelected = true }
    }
    @Published public var secondarySubtitleInfo: (any SubtitleInfo)?
    @Published public var subtitleDelay: TimeInterval = 0
    public var url: URL? {
        didSet { if url != oldValue { subtitleInfos = []; selectedSubtitleInfo = nil } }
    }
    public var playRatio: CGFloat = 1
    public var screenSize: CGSize = .zero
    public init() {}
    public func subtitle(currentTime: TimeInterval, playRatio: CGFloat, screenSize: CGSize) {}
    public func cleanParts() {}
    public func addSubtitle(info: any SubtitleInfo) {
        if !subtitleInfos.contains(where: { $0.subtitleID == info.subtitleID }) {
            subtitleInfos.append(info)
        }
    }
    public func addSubtitle(dataSource: SubtitleDataSource) {
        for info in dataSource.infos { addSubtitle(info: info) }
    }
    public func addSubtitle(dataSource: any ConstantSubtitleDataSource) {
        for info in dataSource.infos() { addSubtitle(info: info) }
    }
}

#if canImport(UIKit)
public final class MetalSubtitleView: UIView {
    public override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = .clear
        isUserInteractionEnabled = false
    }
    public required init?(coder: NSCoder) { super.init(coder: coder) }
}
#else
public final class MetalSubtitleView: NSView {}
#endif

public final class AVMediaSelectionTrack: MediaPlayerTrack, SubtitleInfo {
    public var description: String { name }
    public var trackID: Int32 = 0
    public var name: String = ""
    public var languageCode: String?
    public var isEnabled: Bool = true
    public var isImageSubtitle: Bool = false
    public var formatDescription: CMFormatDescription?
    public var isSelected: Bool = false
    public var subtitleID: String { String(trackID) }
    public var delay: TimeInterval = 0
    public init() {}
    public func search(with query: KSSubtitleQuery) -> [SubtitlePart] { [] }
}
