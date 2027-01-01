import Foundation
import Network

/// Loopback HTTP proxy for live HLS.
///
/// Why not AVAssetResourceLoaderDelegate: AVFoundation accepts a custom
/// scheme for *playlists* only. Serving media *segments* from a resource
/// loader fails the whole item with CoreMediaErrorDomain -12881
/// ("custom url not redirect") -- phone-verified on run #109, and the
/// documented behaviour. Segments must come from a real URL.
///
/// Why a proxy at all: live CDNs here reject AVFoundation's own HTTP
/// stack even with AVURLAssetHTTPHeaderFieldsKey set (phone-verified
/// NSURLErrorDomain -1008 / -1102, AVFoundationErrorDomain -11850),
/// while the same URLs + headers fetch fine via URLSession. So
/// AVPlayer talks plain HTTP to 127.0.0.1 and this server fetches every
/// playlist/segment from the CDN via URLSession with the plugin
/// headers, rewriting playlist URIs back through itself. Master
/// playlists are cached across engines because some are single-use
/// (a second fetch fails "403 session_duplicated") and a host reopen
/// recreates the engine.
public enum KSLocalProxy {
    /// Only live/HLS-looking HTTP URLs go through the proxy; VOD files
    /// and FLV keep the direct AVPlayer path (full-download proxying a
    /// movie would be wrong, and AVPlayer cannot decode FLV either way).
    public static func shouldProxy(url: URL, isLive: Bool?) -> Bool {
        guard let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https" else {
            return false
        }
        let lower = url.absoluteString.lowercased()
        if lower.contains(".flv") { return false }
        if lower.contains(".m3u8") { return true }
        return isLive == true && !lower.contains(".mp4")
    }

    public static func register(headers: [String: String]) -> String {
        KSProxyServer.shared.register(headers: headers)
    }

    public static func proxyURL(token: String, for url: URL) -> URL? {
        KSProxyServer.shared.proxyURL(token: token, for: url)
    }
}

final class KSProxyServer: @unchecked Sendable {
    static let shared = KSProxyServer()

    private let queue = DispatchQueue(label: "ksplayer.proxy", attributes: .concurrent)
    private let lock = NSLock()
    private let startLock = NSLock()
    private var listener: NWListener?
    private var port: UInt16 = 0
    private var headersByToken: [String: [String: String]] = [:]
    private var tokenOrder: [String] = []
    private let session: URLSession

    private init() {
        let config = URLSessionConfiguration.ephemeral
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        config.timeoutIntervalForRequest = 30
        config.timeoutIntervalForResource = 60
        config.httpMaximumConnectionsPerHost = 16
        session = URLSession(configuration: config)
    }

    func register(headers: [String: String]) -> String {
        let token = UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased()
        lock.lock()
        headersByToken[token] = headers
        tokenOrder.append(token)
        // Tokens embedded in cached playlists must stay valid for the
        // cache TTL; only evict well beyond any live session count.
        while tokenOrder.count > 32 {
            headersByToken[tokenOrder.removeFirst()] = nil
        }
        lock.unlock()
        return token
    }

    func proxyURL(token: String, for url: URL) -> URL? {
        guard let port = ensureStarted() else { return nil }
        return Self.makeProxyURL(port: port, token: token, for: url)
    }

    static func makeProxyURL(port: UInt16, token: String, for url: URL) -> URL? {
        var ext = url.pathExtension.lowercased()
        if ext.isEmpty, url.absoluteString.lowercased().contains(".m3u8") { ext = "m3u8" }
        let name = ext.isEmpty ? "file" : "file.\(ext)"
        var allowed = CharacterSet.alphanumerics
        allowed.insert(charactersIn: "-._~")
        guard let encoded = url.absoluteString.addingPercentEncoding(withAllowedCharacters: allowed) else {
            return nil
        }
        return URL(string: "http://127.0.0.1:\(port)/s/\(token)/\(name)?u=\(encoded)")
    }

    /// Starts the listener once and waits (briefly) for its ephemeral
    /// port. Called from makePlayerItem on the caller's thread; the
    /// listener runs on its own queue so this cannot deadlock.
    private func ensureStarted() -> UInt16? {
        startLock.lock()
        defer { startLock.unlock() }
        lock.lock()
        if port != 0 {
            let ready = port
            lock.unlock()
            return ready
        }
        lock.unlock()

        let semaphore = DispatchSemaphore(value: 0)
        let parameters = NWParameters.tcp
        parameters.allowLocalEndpointReuse = true
        parameters.includePeerToPeer = false
        guard let newListener = try? NWListener(using: parameters, on: .any) else { return nil }
        newListener.newConnectionHandler = { [weak self] connection in
            self?.handle(connection)
        }
        newListener.stateUpdateHandler = { [weak self] state in
            guard let self else { return }
            switch state {
            case .ready:
                self.lock.lock()
                self.port = newListener.port?.rawValue ?? 0
                self.lock.unlock()
                semaphore.signal()
            case .failed, .cancelled:
                semaphore.signal()
            default:
                break
            }
        }
        lock.lock()
        if listener == nil {
            listener = newListener
            lock.unlock()
            newListener.start(queue: queue)
        } else {
            lock.unlock()
            newListener.cancel()
        }
        _ = semaphore.wait(timeout: .now() + 3)
        lock.lock()
        let ready = port
        lock.unlock()
        return ready == 0 ? nil : ready
    }

    // MARK: - HTTP handling

    private func handle(_ connection: NWConnection) {
        connection.start(queue: queue)
        receiveRequest(connection, buffer: Data())
    }

    private func receiveRequest(_ connection: NWConnection, buffer: Data) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 65536) { [weak self] data, _, isComplete, error in
            guard let self else { connection.cancel(); return }
            var buffer = buffer
            if let data { buffer.append(data) }
            if buffer.range(of: Data("\r\n\r\n".utf8)) != nil || isComplete || error != nil {
                self.serve(connection, requestData: buffer)
            } else if buffer.count > 65536 {
                connection.cancel()
            } else {
                self.receiveRequest(connection, buffer: buffer)
            }
        }
    }

    private func serve(_ connection: NWConnection, requestData: Data) {
        guard let text = String(data: requestData, encoding: .utf8) else {
            respond(connection, status: 400, contentType: "text/plain", body: Data("bad request".utf8))
            return
        }
        let lines = text.components(separatedBy: "\r\n")
        let parts = (lines.first ?? "").split(separator: " ")
        guard parts.count >= 2 else {
            respond(connection, status: 400, contentType: "text/plain", body: Data("bad request".utf8))
            return
        }
        let method = String(parts[0]).uppercased()
        let target = String(parts[1])
        var rangeHeader: String?
        for line in lines.dropFirst() {
            if line.lowercased().hasPrefix("range:") {
                rangeHeader = String(line.dropFirst("range:".count)).trimmingCharacters(in: .whitespaces)
            }
        }
        guard let (token, original) = Self.parseTarget(target) else {
            respond(connection, status: 404, contentType: "text/plain", body: Data("not found".utf8))
            return
        }
        lock.lock()
        let headers = headersByToken[token] ?? [:]
        lock.unlock()
        // Segments stream through as bytes arrive. Buffering a whole
        // segment before answering (the old path) adds a full download
        // of store-and-forward delay per segment: invisible at low
        // bitrates, fatal at high ones where one segment takes longer
        // to fetch than the player's forward buffer holds (phone:
        // low quality plays, high quality does not, run #111).
        // Playlists stay buffered -- they need URI rewriting and the
        // master cache.
        if Self.isSegmentLike(original) {
            KSStreamForwarder(connection: connection, url: original,
                              headers: headers, rangeHeader: rangeHeader,
                              headOnly: method == "HEAD").start()
            return
        }
        let currentPort = port
        KSResourceCache.shared.fetch(url: original, token: token, port: currentPort,
                                     headers: headers, session: session) { [weak self] result in
            guard let self else { connection.cancel(); return }
            switch result {
            case .success(let entry):
                self.respond(connection, status: 200, contentType: entry.contentType,
                             body: entry.data, rangeHeader: rangeHeader, headOnly: method == "HEAD")
            case .failure(let error):
                let message = (error as NSError).localizedDescription
                self.respond(connection, status: 502, contentType: "text/plain",
                             body: Data(message.utf8), headOnly: method == "HEAD")
            }
        }
    }

    /// "/s/<token>/file.m3u8?u=<encoded>[&_HLS_msn=...]" -> (token, URL).
    /// Extra query items are AVPlayer's LL-HLS blocking-reload parameters;
    /// forward them to the origin so the fetch blocks server-side.
    static func parseTarget(_ target: String) -> (String, URL)? {
        guard let components = URLComponents(string: "http://127.0.0.1" + target) else { return nil }
        let pathParts = components.path.split(separator: "/")
        guard pathParts.count >= 2, pathParts[0] == "s" else { return nil }
        let token = String(pathParts[1])
        let items = components.queryItems ?? []
        guard let encoded = items.first(where: { $0.name == "u" })?.value,
              var original = URL(string: encoded) else { return nil }
        let extra = items.filter { $0.name != "u" }
        if !extra.isEmpty, var originalComponents = URLComponents(url: original, resolvingAgainstBaseURL: false) {
            var query = originalComponents.queryItems ?? []
            query.append(contentsOf: extra)
            originalComponents.queryItems = query
            if let rebuilt = originalComponents.url { original = rebuilt }
        }
        return (token, original)
    }

    /// Segment/init/key URLs stream; anything playlist-shaped (or
    /// unknown) takes the buffered rewrite+cache path. Restream-style
    /// segment URLs hide the real name in a query value
    /// ("?url=...segment.mp4?..."), so match substrings, not just the
    /// path extension -- but a ".m3u8" anywhere wins, that is a
    /// playlist even when wrapped the same way.
    static func isSegmentLike(_ url: URL) -> Bool {
        let lower = url.absoluteString.lowercased()
        if lower.contains(".m3u8") { return false }
        for ext in [".ts", ".m4s", ".cmfv", ".cmfa", ".mp4", ".m4v",
                    ".aac", ".mp3", ".key", ".vtt"] where lower.contains(ext) {
            return true
        }
        return false
    }

    private func respond(_ connection: NWConnection, status: Int, contentType: String,
                         body: Data, rangeHeader: String? = nil, headOnly: Bool = false) {
        var status = status
        var payload = body
        var contentRange: String?
        if status == 200, !body.isEmpty, let rangeHeader,
           let range = Self.parseRange(rangeHeader, total: body.count) {
            if range.lowerBound >= body.count, body.count > 0 {
                status = 416
                payload = Data()
                contentRange = "bytes */\(body.count)"
            } else {
                let end = min(range.upperBound, body.count)
                payload = body.subdata(in: range.lowerBound..<end)
                contentRange = "bytes \(range.lowerBound)-\(end - 1)/\(body.count)"
                status = 206
            }
        }
        let reason = [200: "OK", 206: "Partial Content", 400: "Bad Request",
                      404: "Not Found", 416: "Range Not Satisfiable",
                      502: "Bad Gateway"][status] ?? "OK"
        var head = "HTTP/1.1 \(status) \(reason)\r\n"
        head += "Content-Type: \(contentType)\r\n"
        head += "Content-Length: \(payload.count)\r\n"
        head += "Accept-Ranges: bytes\r\n"
        head += "Cache-Control: no-store\r\n"
        if let contentRange { head += "Content-Range: \(contentRange)\r\n" }
        head += "Connection: close\r\n\r\n"
        var out = Data(head.utf8)
        if !headOnly { out.append(payload) }
        connection.send(content: out, completion: .contentProcessed { _ in
            connection.cancel()
        })
    }

    static func parseRange(_ header: String, total: Int) -> Range<Int>? {
        let value = header.lowercased().replacingOccurrences(of: "bytes=", with: "")
        let bounds = value.split(separator: "-", omittingEmptySubsequences: false)
        guard bounds.count == 2 else { return nil }
        let startText = bounds[0].trimmingCharacters(in: .whitespaces)
        let endText = bounds[1].trimmingCharacters(in: .whitespaces)
        if startText.isEmpty {
            guard let suffix = Int(endText), suffix > 0 else { return nil }
            return max(0, total - suffix)..<total
        }
        guard let start = Int(startText), start >= 0 else { return nil }
        if endText.isEmpty { return start..<total }
        guard let end = Int(endText), end >= start else { return nil }
        return start..<(end + 1)
    }
}

/// Shared response cache + in-flight dedupe across engines. Master
/// playlists are cached (1h) so a host reopen (new engine, same URL)
/// or a recording started long after entering the room does not
/// refetch a single-use master -- the cached copy is the only one;
/// a 403 evicts it. Media playlists are never cached (live reloads
/// must stay fresh). Buffered segments are cached briefly so range
/// re-requests and retries do not refetch; streamed segments are not.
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

    func fetch(url: URL, token: String, port: UInt16, headers: [String: String],
               session: URLSession, completion: @escaping (Result<Entry, Error>) -> Void) {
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
        perform(url: url, token: token, port: port, headers: headers, session: session, attempt: 0)
    }

    private func perform(url: URL, token: String, port: UInt16, headers: [String: String],
                         session: URLSession, attempt: Int) {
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
                self.perform(url: url, token: token, port: port, headers: headers,
                             session: session, attempt: 1)
                return
            }
            if status >= 500, attempt == 0 {
                self.perform(url: url, token: token, port: port, headers: headers,
                             session: session, attempt: 1)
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
                // Redirects: resolve relative URIs against the final URL.
                let base = response?.url ?? url
                result = .success(Self.makeEntry(data: data, response: response,
                                                 url: url, baseURL: base,
                                                 token: token, port: port))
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

    func evictPlaylists() {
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

    private static func makeEntry(data: Data, response: URLResponse?, url: URL,
                                  baseURL: URL, token: String, port: UInt16) -> Entry {
        let mime = (response as? HTTPURLResponse)?.mimeType ?? ""
        let isPlaylist = mime.contains("mpegurl") || data.prefix(7) == Data("#EXTM3U".utf8)
        if isPlaylist, let text = String(data: data, encoding: .utf8) {
            let rewritten = rewritePlaylist(text, baseURL: baseURL, token: token, port: port)
            let isMaster = text.contains("#EXT-X-STREAM-INF")
            return Entry(data: Data(rewritten.utf8),
                         contentType: "application/vnd.apple.mpegurl",
                         storedAt: Date(),
                         ttl: isMaster ? 3600 : 0)
        }
        return Entry(data: data,
                     contentType: contentType(mime: mime, url: url),
                     storedAt: Date(), ttl: 120)
    }

    /// CDNs often serve segments as application/octet-stream; AVPlayer
    /// keys off Content-Type, so derive it from the extension first.
    static func contentType(mime: String, url: URL) -> String {
        // Restream-wrapped segments ("?url=...segment.mp4?...") have no
        // path extension; the wrapped name decides.
        let lower = url.absoluteString.lowercased()
        if url.pathExtension.isEmpty {
            if lower.contains(".mp4") || lower.contains(".m4v") { return "video/mp4" }
            if lower.contains(".m4s") || lower.contains(".cmfv") || lower.contains(".cmfa") {
                return "video/iso.segment"
            }
            if lower.contains(".ts") { return "video/mp2t" }
        }
        switch url.pathExtension.lowercased() {
        case "ts": return "video/mp2t"
        case "m4s", "cmfv", "cmfa": return "video/iso.segment"
        case "mp4", "m4v": return "video/mp4"
        case "aac": return "audio/aac"
        case "mp3": return "audio/mpeg"
        case "vtt": return "text/vtt"
        case "key": return "application/octet-stream"
        default:
            return mime.isEmpty ? "application/octet-stream" : mime
        }
    }

    /// Point every URI in the playlist back through the proxy so variant
    /// playlists, segments, init maps and keys also fetch via URLSession
    /// with the plugin headers. LL-HLS partial-segment tags are dropped:
    /// parts/preload hints assume incremental delivery, which a
    /// full-download proxy cannot honour; the EXTINF segments remain and
    /// playback falls back to standard HLS latency.
    static func rewritePlaylist(_ text: String, baseURL: URL, token: String, port: UInt16) -> String {
        var variables: [String: String] = [:]
        for rawLine in text.components(separatedBy: "\n") {
            let line = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
            guard line.hasPrefix("#EXT-X-DEFINE:") else { continue }
            if let name = attribute("NAME", in: line), let value = attribute("VALUE", in: line) {
                variables[name] = value
            }
        }
        func substitute(_ uri: String) -> String {
            var result = uri
            for (name, value) in variables {
                result = result.replacingOccurrences(of: "{$" + name + "}", with: value)
            }
            return result
        }
        func proxied(_ uri: String) -> String {
            let trimmed = substitute(uri.trimmingCharacters(in: .whitespaces))
            guard !trimmed.isEmpty,
                  let resolved = URL(string: trimmed, relativeTo: baseURL)?.absoluteURL,
                  let scheme = resolved.scheme?.lowercased(),
                  scheme == "http" || scheme == "https",
                  let proxy = KSProxyServer.makeProxyURL(port: port, token: token, for: resolved)
            else { return uri }
            return proxy.absoluteString
        }
        let droppedTags = ["#EXT-X-SERVER-CONTROL", "#EXT-X-PART-INF", "#EXT-X-PART:",
                           "#EXT-X-PRELOAD-HINT", "#EXT-X-RENDITION-REPORT"]
        var lines: [String] = []
        for rawLine in text.components(separatedBy: "\n") {
            let line = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
            if line.isEmpty {
                lines.append(rawLine)
            } else if droppedTags.contains(where: { line.hasPrefix($0) }) {
                continue
            } else if line.hasPrefix("#") {
                var rewritten = rawLine
                // URI="..." attributes (EXT-X-MEDIA/MAP/KEY/I-FRAME-STREAM-INF/…)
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

    private static func attribute(_ name: String, in line: String) -> String? {
        guard let start = line.range(of: name + "=\""),
              let end = line.range(of: "\"", range: start.upperBound..<line.endIndex)
        else { return nil }
        return String(line[start.upperBound..<end.lowerBound])
    }
}

/// Streaming segment forwarder: bytes go to AVPlayer as they arrive
/// from the CDN (chunked transfer encoding), instead of after the
/// whole segment downloads. Range requests are forwarded upstream;
/// if the CDN ignores Range and answers 200, the requested slice is
/// cut out of the stream here so EXT-X-MAP BYTERANGE inits still get
/// a proper 206.
final class KSStreamForwarder: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    private let connection: NWConnection
    private let url: URL
    private let headers: [String: String]
    private let rangeHeader: String?
    private let headOnly: Bool
    private let queue = DispatchQueue(label: "ksplayer.proxy.stream")
    private var session: URLSession?
    private var task: URLSessionDataTask?
    private var attempt = 0
    private var sentHeaders = false
    private var finished = false
    // Range slicing when upstream ignored the Range header.
    private var skipBytes = 0
    private var takeBytes = Int.max

    init(connection: NWConnection, url: URL, headers: [String: String],
         rangeHeader: String?, headOnly: Bool) {
        self.connection = connection
        self.url = url
        self.headers = headers
        self.rangeHeader = rangeHeader
        self.headOnly = headOnly
    }

    func start() {
        let config = URLSessionConfiguration.ephemeral
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        config.timeoutIntervalForRequest = 30
        config.timeoutIntervalForResource = 180
        let delegateQueue = OperationQueue()
        delegateQueue.maxConcurrentOperationCount = 1
        delegateQueue.underlyingQueue = queue
        let session = URLSession(configuration: config, delegate: self,
                                 delegateQueue: delegateQueue)
        self.session = session
        begin()
    }

    private func begin() {
        var request = URLRequest(url: url)
        request.cachePolicy = .reloadIgnoringLocalCacheData
        request.timeoutInterval = 30
        request.httpMethod = headOnly ? "HEAD" : "GET"
        for (key, value) in headers { request.setValue(value, forHTTPHeaderField: key) }
        if request.value(forHTTPHeaderField: "Accept") == nil {
            request.setValue("*/*", forHTTPHeaderField: "Accept")
        }
        if let rangeHeader { request.setValue(rangeHeader, forHTTPHeaderField: "Range") }
        let task = session?.dataTask(with: request)
        self.task = task
        task?.resume()
    }

    private func retryOrFail(status: Int) {
        if attempt == 0, !sentHeaders {
            attempt += 1
            task?.cancel()
            begin()
            return
        }
        if status == 403 { KSResourceCache.shared.evictPlaylists() }
        fail(status: status)
    }

    private func fail(status: Int) {
        guard !finished else { return }
        finished = true
        let body = Data("resource unavailable [HTTP \(status)]".utf8)
        var head = "HTTP/1.1 502 Bad Gateway\r\n"
        head += "Content-Type: text/plain\r\n"
        head += "Content-Length: \(body.count)\r\n"
        head += "Cache-Control: no-store\r\nConnection: close\r\n\r\n"
        var out = Data(head.utf8)
        if !headOnly { out.append(body) }
        connection.send(content: out, completion: .contentProcessed { [weak self] _ in
            self?.connection.cancel()
            self?.session?.invalidateAndCancel()
        })
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask,
                    didReceive response: URLResponse,
                    completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
        guard dataTask === task else { completionHandler(.cancel); return }
        let http = response as? HTTPURLResponse
        let status = http?.statusCode ?? 0
        if status >= 500, attempt == 0, !sentHeaders {
            completionHandler(.cancel)
            attempt += 1
            begin()
            return
        }
        if status >= 400 {
            completionHandler(.cancel)
            retryOrFail(status: status)
            return
        }
        var outStatus = status == 206 ? 206 : 200
        var contentRange = http?.value(forHTTPHeaderField: "Content-Range")
        skipBytes = 0
        takeBytes = Int.max
        if outStatus == 200, let rangeHeader, response.expectedContentLength > 0 {
            let total = Int(response.expectedContentLength)
            if let range = KSProxyServer.parseRange(rangeHeader, total: total) {
                if range.lowerBound >= total {
                    completionHandler(.cancel)
                    fail(status: 416)
                    return
                }
                let end = min(range.upperBound, total)
                skipBytes = range.lowerBound
                takeBytes = end - range.lowerBound
                contentRange = "bytes \(range.lowerBound)-\(end - 1)/\(total)"
                outStatus = 206
            }
        }
        let mime = http?.mimeType ?? ""
        var head = "HTTP/1.1 \(outStatus) \(outStatus == 206 ? "Partial Content" : "OK")\r\n"
        head += "Content-Type: \(KSResourceCache.contentType(mime: mime, url: url))\r\n"
        head += "Transfer-Encoding: chunked\r\n"
        head += "Accept-Ranges: bytes\r\n"
        head += "Cache-Control: no-store\r\n"
        if let contentRange { head += "Content-Range: \(contentRange)\r\n" }
        head += "Connection: close\r\n\r\n"
        sentHeaders = true
        connection.send(content: Data(head.utf8), completion: .contentProcessed { [weak self] error in
            if error != nil { self?.task?.cancel() }
        })
        completionHandler(.allow)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        guard dataTask === task, sentHeaders, !finished, !headOnly else { return }
        var chunk = data
        if skipBytes > 0 {
            if chunk.count <= skipBytes {
                skipBytes -= chunk.count
                return
            }
            chunk = chunk.subdata(in: skipBytes..<chunk.count)
            skipBytes = 0
        }
        if chunk.count > takeBytes {
            chunk = chunk.subdata(in: 0..<takeBytes)
        }
        takeBytes -= chunk.count
        guard !chunk.isEmpty else { return }
        var framed = Data(String(chunk.count, radix: 16).utf8)
        framed.append(Data("\r\n".utf8))
        framed.append(chunk)
        framed.append(Data("\r\n".utf8))
        connection.send(content: framed, completion: .contentProcessed { [weak self] error in
            if error != nil { self?.task?.cancel() }
        })
        if takeBytes <= 0 {
            task?.cancel()
            finishStream()
        }
    }

    func urlSession(_ session: URLSession, task completedTask: URLSessionTask,
                    didCompleteWithError error: (any Error)?) {
        // A retried attempt's cancelled task must not fail its replacement.
        guard completedTask === task else { return }
        if let error, !sentHeaders, attempt == 0,
           (error as? URLError)?.code != .cancelled {
            attempt += 1
            begin()
            return
        }
        if !sentHeaders {
            // No response at all (network error after retry, or our own
            // cancel before headers): answer 502 unless already done.
            if !finished { fail(status: 0) }
            return
        }
        finishStream()
    }

    private func finishStream() {
        guard !finished else { return }
        finished = true
        connection.send(content: Data("0\r\n\r\n".utf8),
                        completion: .contentProcessed { [weak self] _ in
            self?.connection.cancel()
            self?.session?.finishTasksAndInvalidate()
        })
    }
}
