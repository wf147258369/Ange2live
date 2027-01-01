import Foundation
import AVFoundation
import UniformTypeIdentifiers

/// HLS resource proxy: AVPlayer never talks to the CDN directly.
///
/// Why: live CDNs here reject AVFoundation's own HTTP stack even with
/// AVURLAssetHTTPHeaderFieldsKey set (phone-verified failures
/// NSURLErrorDomain -1008 / -1102 and AVFoundationErrorDomain -11850,
/// while the same URLs + headers fetch fine via URLSession/curl), and
/// some master playlists are single-use (a second fetch fails
/// "403 session_duplicated"), so a host reopen that recreates the engine
/// kills the stream. Routing every playlist/segment through URLSession
/// with the plugin headers, rewriting playlist URIs back through this
/// loader, and caching master playlists across engines fixes both.
final class KSResourceLoader: NSObject, AVAssetResourceLoaderDelegate, @unchecked Sendable {
    static let scheme = "ksproxy"
    let queue = DispatchQueue(label: "ksplayer.resource-loader")
    private let headers: [String: String]
    private let session: URLSession

    init(headers: [String: String]) {
        self.headers = headers
        let config = URLSessionConfiguration.ephemeral
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        config.timeoutIntervalForRequest = 30
        config.timeoutIntervalForResource = 60
        session = URLSession(configuration: config)
        super.init()
    }

    deinit { session.invalidateAndCancel() }

    /// Only live/HLS-looking HTTP URLs go through the proxy; VOD files and
    /// FLV keep the direct AVPlayer path (full-download proxying a movie
    /// would be wrong, and AVPlayer cannot decode FLV either way).
    static func shouldProxy(url: URL, isLive: Bool?) -> Bool {
        guard let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https" else {
            return false
        }
        let lower = url.absoluteString.lowercased()
        if lower.contains(".flv") { return false }
        if lower.contains(".m3u8") { return true }
        return isLive == true && !lower.contains(".mp4")
    }

    func proxyURL(for url: URL) -> URL {
        Self.proxyURL(for: url)
    }

    static func proxyURL(for url: URL) -> URL {
        let ext = url.pathExtension.lowercased()
        let name = ext.isEmpty ? "playlist.m3u8" : "file.\(ext)"
        var allowed = CharacterSet.alphanumerics
        allowed.insert(charactersIn: "-._~")
        let encoded = url.absoluteString.addingPercentEncoding(withAllowedCharacters: allowed) ?? ""
        return URL(string: "\(scheme)://stream/\(name)?u=\(encoded)")!
    }

    static func originalURL(from proxyURL: URL) -> URL? {
        guard proxyURL.scheme == scheme,
              let components = URLComponents(url: proxyURL, resolvingAgainstBaseURL: false),
              let decoded = components.queryItems?.first(where: { $0.name == "u" })?.value
        else { return nil }
        return URL(string: decoded)
    }

    // MARK: - AVAssetResourceLoaderDelegate

    func resourceLoader(_ resourceLoader: AVAssetResourceLoader,
                        shouldWaitForLoadingOfRequestedResource loadingRequest: AVAssetResourceLoadingRequest) -> Bool {
        guard let proxyURL = loadingRequest.request.url,
              let original = Self.originalURL(from: proxyURL) else { return false }
        KSResourceCache.shared.fetch(url: original, headers: headers, session: session) { [weak self] result in
            guard let self else { return }
            self.queue.async {
            guard !loadingRequest.isCancelled, !loadingRequest.isFinished else { return }
            switch result {
            case .success(let entry):
                if let info = loadingRequest.contentInformationRequest {
                    info.contentType = entry.contentType
                    info.contentLength = Int64(entry.data.count)
                    info.isByteRangeAccessSupported = true
                }
                if let dataRequest = loadingRequest.dataRequest {
                    let start = max(0, Int(dataRequest.requestedOffset))
                    if start < entry.data.count {
                        let available = entry.data.count - start
                        let length = dataRequest.requestsAllDataToEndOfResource
                            ? available
                            : min(available, dataRequest.requestedLength)
                        if length > 0 {
                            dataRequest.respond(with: entry.data.subdata(in: start..<(start + length)))
                        }
                    }
                }
                loadingRequest.finishLoading()
            case .failure(let error):
                loadingRequest.finishLoading(with: error)
            }
            }
        }
        return true
    }

    func resourceLoader(_ resourceLoader: AVAssetResourceLoader,
                        didCancel loadingRequest: AVAssetResourceLoadingRequest) {
        // Fetches are shared/deduped and short; let them finish into cache.
        _ = loadingRequest
    }
}

/// Shared response cache + in-flight dedupe across engines. Master
/// playlists are cached so a host reopen (new engine, same URL) does not
/// refetch a single-use master; media playlists are never cached (live
/// reloads must stay fresh, LL-HLS blocking reload included).
final class KSResourceCache: @unchecked Sendable {
    static let shared = KSResourceCache()

    struct Entry {
        let data: Data
        let contentType: String
        let storedAt: Date
        let ttl: TimeInterval
    }

    private let lock = NSLock()
    private var entries: [String: Entry] = [:]
    private var waiters: [String: [(Result<Entry, Error>) -> Void]] = [:]
    private var totalBytes = 0

    func fetch(url: URL, headers: [String: String], session: URLSession,
               completion: @escaping (Result<Entry, Error>) -> Void) {
        let key = url.absoluteString
        lock.lock()
        if let entry = entries[key], Date().timeIntervalSince(entry.storedAt) < entry.ttl {
            lock.unlock()
            completion(.success(entry))
            return
        }
        if waiters[key] != nil {
            waiters[key]?.append(completion)
            lock.unlock()
            return
        }
        waiters[key] = [completion]
        lock.unlock()
        perform(url: url, headers: headers, session: session, attempt: 0)
    }

    private func perform(url: URL, headers: [String: String], session: URLSession, attempt: Int) {
        var request = URLRequest(url: url)
        request.cachePolicy = .reloadIgnoringLocalCacheData
        request.timeoutInterval = 30
        for (key, value) in headers { request.setValue(value, forHTTPHeaderField: key) }
        if request.value(forHTTPHeaderField: "Accept") == nil {
            request.setValue("*/*", forHTTPHeaderField: "Accept")
        }
        session.dataTask(with: request) { [weak self] data, response, error in
            guard let self else { return }
            let status = (response as? HTTPURLResponse)?.statusCode ?? 0
            if let error, attempt == 0, (error as? URLError)?.code != .cancelled {
                self.perform(url: url, headers: headers, session: session, attempt: 1)
                return
            }
            if status >= 500, attempt == 0 {
                self.perform(url: url, headers: headers, session: session, attempt: 1)
                return
            }
            let result: Result<Entry, Error>
            if let error {
                result = .failure(error)
            } else if status >= 400 {
                let snippet = data.flatMap { String(data: $0.prefix(80), encoding: .utf8) } ?? ""
                result = .failure(NSError(domain: NSURLErrorDomain,
                                          code: URLError.resourceUnavailable.rawValue,
                                          userInfo: [NSLocalizedDescriptionKey:
                                              "resource unavailable [HTTP \(status) \(snippet)]"]))
                if status == 403 { self.evictPlaylists() }
            } else if let data {
                result = .success(Self.makeEntry(data: data, response: response, url: url))
            } else {
                result = .failure(URLError(.badServerResponse))
            }
            self.finish(url: url, result: result)
        }.resume()
    }

    private func finish(url: URL, result: Result<Entry, Error>) {
        let key = url.absoluteString
        lock.lock()
        let callbacks = waiters[key] ?? []
        waiters[key] = nil
        if case .success(let entry) = result, entry.ttl > 0 {
            if let old = entries[key] { totalBytes -= old.data.count }
            entries[key] = entry
            totalBytes += entry.data.count
            evictLocked()
        }
        lock.unlock()
        for callback in callbacks { callback(result) }
    }

    private func evictPlaylists() {
        lock.lock()
        for (key, entry) in entries where entry.contentType.contains("mpegurl") {
            totalBytes -= entry.data.count
            entries[key] = nil
        }
        lock.unlock()
    }

    private func evictLocked() {
        while totalBytes > 48 * 1024 * 1024 || entries.count > 64 {
            guard let oldest = entries.min(by: { $0.value.storedAt < $1.value.storedAt }) else { break }
            totalBytes -= oldest.value.data.count
            entries[oldest.key] = nil
        }
    }

    private static func makeEntry(data: Data, response: URLResponse?, url: URL) -> Entry {
        let mime = (response as? HTTPURLResponse)?.mimeType ?? ""
        let isPlaylist = mime.contains("mpegurl")
            || data.prefix(7) == Data("#EXTM3U".utf8)
        if isPlaylist, let text = String(data: data, encoding: .utf8) {
            let rewritten = rewritePlaylist(text, baseURL: url)
            let isMaster = text.contains("#EXT-X-STREAM-INF")
            return Entry(data: Data(rewritten.utf8),
                         contentType: UTType(mimeType: "application/vnd.apple.mpegurl")?.identifier
                             ?? "application/vnd.apple.mpegurl",
                         storedAt: Date(),
                         ttl: isMaster ? 120 : 0)
        }
        let contentType = UTType(mimeType: mime)?.identifier
            ?? (mime.isEmpty ? "public.data" : mime)
        return Entry(data: data, contentType: contentType, storedAt: Date(), ttl: 120)
    }

    /// Point every URI in the playlist back through the proxy so segments,
    /// init maps, parts and rendition playlists also fetch via URLSession
    /// with the plugin headers.
    static func rewritePlaylist(_ text: String, baseURL: URL) -> String {
        func proxied(_ uri: String) -> String {
            let trimmed = uri.trimmingCharacters(in: .whitespaces)
            guard !trimmed.isEmpty,
                  let resolved = URL(string: trimmed, relativeTo: baseURL)?.absoluteURL,
                  let scheme = resolved.scheme?.lowercased(),
                  scheme == "http" || scheme == "https" else { return uri }
            return KSResourceLoader.proxyURL(for: resolved).absoluteString
        }
        var lines: [String] = []
        for rawLine in text.components(separatedBy: "\n") {
            let line = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
            if line.isEmpty {
                lines.append(rawLine)
            } else if line.hasPrefix("#") {
                var rewritten = rawLine
                // URI="..." attributes (EXT-X-MEDIA/MAP/PART/KEY/PRELOAD-HINT/…)
                var searchStart = rewritten.startIndex
                while let attrRange = rewritten.range(of: "URI=\"", range: searchStart..<rewritten.endIndex),
                      let close = rewritten.range(of: "\"", range: attrRange.upperBound..<rewritten.endIndex) {
                    let uri = String(rewritten[attrRange.upperBound..<close.lowerBound])
                    let replacement = proxied(uri)
                    rewritten.replaceSubrange(attrRange.upperBound..<close.lowerBound, with: replacement)
                    searchStart = rewritten.index(attrRange.upperBound, offsetBy: replacement.count)
                }
                lines.append(rewritten)
            } else {
                lines.append(proxied(line))
            }
        }
        return lines.joined(separator: "\n")
    }
}
