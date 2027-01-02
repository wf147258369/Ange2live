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

    /// The listener can die under us (network path change, suspension):
    /// every proxy URL minted before that points at a dead port and
    /// AVPlayer fails -1004 cannotConnectToHost. First room plays,
    /// every later room fails -- phone-verified run #138. Callers
    /// hitting -1004 restart the proxy and reinstall the item so a
    /// fresh port is minted; cached playlists are re-ported on serve
    /// (see KSResourceCache) so single-use masters survive the move.
    public static func restart() {
        KSProxyServer.shared.restart()
    }

    /// AVPlayer cannot decode FLV, so an .flv URL is a guaranteed
    /// -11850. Many live CDNs publish the same stream as HLS on a
    /// sibling host/path ("...-flv-..." -> "...-hls-...", ".flv" ->
    /// ".m3u8"); deriving it can only improve on certain failure.
    /// Returns nil for non-FLV URLs.
    public static func hlsSibling(for url: URL) -> URL? {
        guard url.pathExtension.lowercased() == "flv",
              var components = URLComponents(url: url, resolvingAgainstBaseURL: false)
        else { return nil }
        if let host = components.host {
            components.host = host
                .replacingOccurrences(of: "-flv-", with: "-hls-")
                .replacingOccurrences(of: "-flv.", with: "-hls.")
                .replacingOccurrences(of: "flv-", with: "hls-")
        }
        components.path = String(components.path.dropLast(3)) + "m3u8"
        return components.url
    }

    // Last proxy-side failure, surfaced in the player's error text so a
    // phone screenshot shows the real HTTP status instead of a bare
    // AVFoundation code (diagnostic reports carry no call records).
    private static let failureLock = NSLock()
    private static var lastFailure: (text: String, at: Date)?

    static func recordFailure(_ text: String) {
        failureLock.lock()
        lastFailure = (text, Date())
        failureLock.unlock()
    }

    public static var lastFailureDescription: String? {
        failureLock.lock()
        defer { failureLock.unlock() }
        guard let lastFailure, Date().timeIntervalSince(lastFailure.at) < 180 else { return nil }
        return lastFailure.text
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
        lock.lock()
        defer { lock.unlock() }
        // Every install/retry/reopen registers again. Without dedupe a
        // long session evicts tokens still embedded in cached master
        // playlists; their segment fetches then go out headerless and
        // the CDN answers 403 -> -11850, intermittently, room by room.
        if let existing = headersByToken.first(where: { $0.value == headers })?.key {
            tokenOrder.removeAll { $0 == existing }
            tokenOrder.append(existing)
            return existing
        }
        let token = UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased()
        headersByToken[token] = headers
        tokenOrder.append(token)
        // Tokens embedded in cached playlists must stay valid for the
        // cache TTL; only evict well beyond any live session count.
        while tokenOrder.count > 128 {
            headersByToken[tokenOrder.removeFirst()] = nil
        }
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
    func restart() {
        startLock.lock()
        lock.lock()
        let old = listener
        listener = nil
        port = 0
        lock.unlock()
        startLock.unlock()
        old?.cancel()
        _ = ensureStarted()
    }

    private func ensureStarted() -> UInt16? {
        startLock.lock()
        defer { startLock.unlock() }
        lock.lock()
        // A cached port is only good while its listener is ready.
        // The old code returned the port forever, even after the
        // listener failed/was cancelled, so every later room got a
        // dead 127.0.0.1 URL (-1004).
        if port != 0, listener?.state == .ready {
            let ready = port
            lock.unlock()
            return ready
        }
        let dead = listener
        listener = nil
        port = 0
        lock.unlock()
        dead?.cancel()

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
                // Listener died after (or before) ready: forget its
                // port so the next proxyURL mints a fresh listener
                // instead of handing out a dead one forever.
                self.lock.lock()
                if self.listener === newListener {
                    self.listener = nil
                    self.port = 0
                }
                self.lock.unlock()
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
        guard let (token, parsed) = Self.parseTarget(target) else {
            respond(connection, status: 404, contentType: "text/plain", body: Data("not found".utf8))
            return
        }
        let original = Self.forcingDecodableCodec(parsed)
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
    /// AVPlayer's LL-HLS blocking-reload parameters (_HLS_msn/_HLS_part/
    /// _HLS_skip) are dropped, not forwarded: partial segments are
    /// stripped from rewritten playlists, so a blocking reload would
    /// hold the playlist fetch server-side waiting for parts that the
    /// player will never see, until it gives up with -11850.
    static func parseTarget(_ target: String) -> (String, URL)? {
        guard let components = URLComponents(string: "http://127.0.0.1" + target) else { return nil }
        let pathParts = components.path.split(separator: "/")
        guard pathParts.count >= 2, pathParts[0] == "s" else { return nil }
        let token = String(pathParts[1])
        let items = components.queryItems ?? []
        guard let encoded = items.first(where: { $0.name == "u" })?.value,
              var original = URL(string: encoded) else { return nil }
        let extra = items.filter { $0.name != "u" && !$0.name.hasPrefix("_HLS_") }
        if !extra.isEmpty, var originalComponents = URLComponents(url: original, resolvingAgainstBaseURL: false) {
            var query = originalComponents.queryItems ?? []
            query.append(contentsOf: extra)
            originalComponents.queryItems = query
            if let rebuilt = originalComponents.url { original = rebuilt }
        }
        return (token, original)
    }

    /// Some CDNs let the client pick the codec via a query parameter
    /// (preferredVideoCodec=av1). AVFoundation HLS cannot decode AV1/
    /// VP9 renditions on this OS -- the item dies with -11850 or
    /// stutters -- while the same stream is published in H.264.
    /// Force the decodable codec on every proxied fetch.
    static func forcingDecodableCodec(_ url: URL) -> URL {
        guard var components = URLComponents(url: url, resolvingAgainstBaseURL: false),
              var items = components.queryItems else { return url }
        var changed = false
        for index in items.indices {
            let name = items[index].name.lowercased()
            guard name.contains("codec"), let value = items[index].value?.lowercased(),
                  value.contains("av1") || value.contains("vp9") || value.contains("vp09")
            else { continue }
            items[index].value = "h264"
            changed = true
        }
        guard changed else { return url }
        components.queryItems = items
        return components.url ?? url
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
/// playlists are cached (180s) so a host reopen (new engine, same URL)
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
        // Port baked into rewritten playlist URIs. After a proxy
        // restart those URIs point at a dead port; re-port on serve
        // instead of refetching (masters are single-use).
        var port: UInt16 = 0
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
            completion(.success(Self.rePorted(entry, to: port)))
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
            // No 403 retry of the same URL and no playlist-cache
            // eviction: single-use masters answer every refetch with
            // 403 session_duplicated (verified 2027-01-02), so
            // retrying only delays recovery, and evicting the cached
            // master destroys the one copy AVPlayer can still use.
            // A 403 here means this URL is spent/foreign; the host
            // recovery ladder re-mints a fresh master via the plugin.
            let result: Result<Entry, Error>
            if let error {
                KSLocalProxy.recordFailure("proxy playlist fetch failed: \((error as NSError).domain) \((error as NSError).code)")
                result = .failure(error)
            } else if status >= 400 {
                let reason = (response as? HTTPURLResponse)?
                    .value(forHTTPHeaderField: "X-Reason") ?? ""
                KSLocalProxy.recordFailure(
                    "proxy playlist HTTP \(status)\(reason.isEmpty ? "" : " \(reason)")")
                if status == 403, url.absoluteString.contains("chunklist") {
                    // Variant session dead (exit/re-enter with a
                    // cached master): drop the stale master copy so
                    // recovery re-mints instead of looping on it.
                    // Master-fetch 403s must NOT evict (see above).
                    self.evictPlaylists()
                }
                let snippet = data.flatMap { String(data: $0.prefix(80), encoding: .utf8) } ?? ""
                result = .failure(NSError(domain: NSURLErrorDomain,
                                          code: URLError.resourceUnavailable.rawValue,
                                          userInfo: [NSLocalizedDescriptionKey:
                                              "resource unavailable [HTTP \(status) \(snippet)]"]))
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

    private static func rePorted(_ entry: Entry, to port: UInt16) -> Entry {
        guard entry.port != 0, entry.port != port,
              entry.contentType.contains("mpegurl"),
              let text = String(data: entry.data, encoding: .utf8) else { return entry }
        var copy = entry
        copy = Entry(data: Data(text.replacingOccurrences(
                        of: "127.0.0.1:\(entry.port)/",
                        with: "127.0.0.1:\(port)/").utf8),
                     contentType: entry.contentType, storedAt: entry.storedAt,
                     ttl: entry.ttl, port: port)
        return copy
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
                         ttl: isMaster ? 180 : 0, port: port)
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
        // Some rooms publish AV1/VP9 video or Opus audio renditions
        // alongside H.264/HEVC+AAC ones. AVPlayer cannot decode those;
        // when it picks such a variant the item dies with -11850 while
        // other rooms (H.264 only) play -- "some work, some don't".
        // Drop undecodable variants when a decodable one remains.
        func undecodable(_ tagLine: String) -> Bool {
            guard let codecs = attribute("CODECS", in: tagLine)?.lowercased() else { return false }
            return codecs.contains("av01") || codecs.contains("vp09")
                || codecs.contains("vp9") || codecs.contains("opus")
        }
        let rawLines = text.components(separatedBy: "\n")
        let variantTags = rawLines.filter {
            $0.trimmingCharacters(in: .whitespacesAndNewlines).hasPrefix("#EXT-X-STREAM-INF")
        }
        let dropUndecodable = variantTags.contains { !undecodable($0) }
            && variantTags.contains { undecodable($0) }
        var skipNextURI = false
        let droppedTags = ["#EXT-X-SERVER-CONTROL", "#EXT-X-PART-INF", "#EXT-X-PART:",
                           "#EXT-X-PRELOAD-HINT", "#EXT-X-RENDITION-REPORT"]
        var lines: [String] = []
        for rawLine in rawLines {
            let line = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
            if skipNextURI, !line.isEmpty, !line.hasPrefix("#") {
                skipNextURI = false
                continue
            }
            if dropUndecodable, line.hasPrefix("#EXT-X-STREAM-INF"), undecodable(line) {
                skipNextURI = true
                continue
            }
            if dropUndecodable, line.hasPrefix("#EXT-X-I-FRAME-STREAM-INF"), undecodable(line) {
                continue
            }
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

/// Shared session for segment streaming. A fresh URLSession per
/// segment (the previous design) pays a new TLS handshake for every
/// 2-second segment and cannot reuse CDN connections; at high
/// bitrates that alone can starve the player into -11850 while low
/// bitrates survive. One session, delegate callbacks routed by task.
final class KSStreamSession: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    static let shared = KSStreamSession()

    private let lock = NSLock()
    private var forwarders: [Int: KSStreamForwarder] = [:]
    private(set) var session: URLSession!

    private override init() {
        super.init()
        let config = URLSessionConfiguration.ephemeral
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        config.timeoutIntervalForRequest = 30
        config.timeoutIntervalForResource = 180
        config.httpMaximumConnectionsPerHost = 16
        let delegateQueue = OperationQueue()
        delegateQueue.maxConcurrentOperationCount = 1
        delegateQueue.underlyingQueue = DispatchQueue(label: "ksplayer.proxy.stream")
        session = URLSession(configuration: config, delegate: self,
                             delegateQueue: delegateQueue)
    }

    func register(_ forwarder: KSStreamForwarder, task: URLSessionDataTask) {
        lock.lock()
        forwarders[task.taskIdentifier] = forwarder
        lock.unlock()
    }

    func unregister(task: URLSessionTask) {
        lock.lock()
        forwarders[task.taskIdentifier] = nil
        lock.unlock()
    }

    private func lookupForwarder(for task: URLSessionTask) -> KSStreamForwarder? {
        lock.lock()
        defer { lock.unlock() }
        return forwarders[task.taskIdentifier]
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask,
                    didReceive response: URLResponse,
                    completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
        guard let forwarder = lookupForwarder(for: dataTask) else {
            completionHandler(.cancel)
            return
        }
        forwarder.didReceive(response: response, task: dataTask,
                             completionHandler: completionHandler)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        lookupForwarder(for: dataTask)?.didReceive(data: data, task: dataTask)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask,
                    didCompleteWithError error: (any Error)?) {
        let forwarder = lookupForwarder(for: task)
        unregister(task: task)
        forwarder?.didComplete(task: task, error: error)
    }
}

/// Streaming segment forwarder: bytes go to AVPlayer as they arrive
/// from the CDN instead of after the whole segment downloads. When
/// the upstream length is known it is sent as Content-Length (and
/// the body unframed): AVFoundation's HLS loader is happiest with a
/// declared length, especially for fMP4 init/BYTERANGE resources;
/// chunked framing is only the fallback for unknown lengths. Range
/// requests are forwarded upstream; if the CDN ignores Range and
/// answers 200, the requested slice is cut out of the stream here so
/// EXT-X-MAP BYTERANGE inits still get a proper 206.
final class KSStreamForwarder: @unchecked Sendable {
    private let connection: NWConnection
    private let url: URL
    private let headers: [String: String]
    private let rangeHeader: String?
    private let headOnly: Bool
    private var task: URLSessionDataTask?
    private var attempt = 0
    private var sentHeaders = false
    private var chunked = false
    private var finished = false
    // Range slicing when upstream ignored the Range header.
    private var skipBytes = 0
    private var takeBytes = Int.max
    // Backpressure: bytes queued into NWConnection but not yet handed
    // to the kernel. Without it a paused/slow player lets us buffer
    // whole segments in memory while still downloading at full speed,
    // competing with the segments the player actually wants.
    private let stateLock = NSLock()
    private var pendingBytes = 0
    private var suspended = false

    init(connection: NWConnection, url: URL, headers: [String: String],
         rangeHeader: String?, headOnly: Bool) {
        self.connection = connection
        self.url = url
        self.headers = headers
        self.rangeHeader = rangeHeader
        self.headOnly = headOnly
    }

    func start() {
        // If AVPlayer abandons this connection (quality switch, retry,
        // leaving the room), stop downloading the segment it no longer
        // wants instead of competing for bandwidth with its successor.
        connection.stateUpdateHandler = { [weak self] state in
            switch state {
            case .failed, .cancelled:
                self?.clientDisconnected()
            default:
                break
            }
        }
        begin()
    }

    private func clientDisconnected() {
        stateLock.lock()
        let alreadyFinished = finished
        finished = true
        stateLock.unlock()
        guard !alreadyFinished else { return }
        task?.cancel()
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
        let task = KSStreamSession.shared.session.dataTask(with: request)
        self.task = task
        KSStreamSession.shared.register(self, task: task)
        task.resume()
    }

    private func retryOrFail(status: Int) {
        if attempt == 0, !sentHeaders {
            attempt += 1
            task?.cancel()
            begin()
            return
        }
        // Segment 403 must not evict the cached master either (see
        // playlist path): the master copy is single-use and precious.
        KSLocalProxy.recordFailure("proxy segment HTTP \(status)")
        fail(status: status)
    }

    private func fail(status: Int) {
        stateLock.lock()
        guard !finished else { stateLock.unlock(); return }
        finished = true
        stateLock.unlock()
        let body = Data("resource unavailable [HTTP \(status)]".utf8)
        var head = "HTTP/1.1 502 Bad Gateway\r\n"
        head += "Content-Type: text/plain\r\n"
        head += "Content-Length: \(body.count)\r\n"
        head += "Cache-Control: no-store\r\nConnection: close\r\n\r\n"
        var out = Data(head.utf8)
        if !headOnly { out.append(body) }
        connection.send(content: out, completion: .contentProcessed { [weak self] _ in
            self?.connection.cancel()
        })
    }

    func didReceive(response: URLResponse, task dataTask: URLSessionDataTask,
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
        var declaredLength: Int64 = response.expectedContentLength
        if outStatus == 200, let rangeHeader, response.expectedContentLength > 0 {
            let total = Int(response.expectedContentLength)
            if let range = KSProxyServer.parseRange(rangeHeader, total: total) {
                if range.lowerBound >= total {
                    completionHandler(.cancel)
                    KSLocalProxy.recordFailure("proxy segment range beyond end")
                    fail(status: 416)
                    return
                }
                let end = min(range.upperBound, total)
                skipBytes = range.lowerBound
                takeBytes = end - range.lowerBound
                declaredLength = Int64(takeBytes)
                contentRange = "bytes \(range.lowerBound)-\(end - 1)/\(total)"
                outStatus = 206
            }
        }
        let mime = http?.mimeType ?? ""
        var head = "HTTP/1.1 \(outStatus) \(outStatus == 206 ? "Partial Content" : "OK")\r\n"
        head += "Content-Type: \(KSResourceCache.contentType(mime: mime, url: url))\r\n"
        if declaredLength >= 0 {
            head += "Content-Length: \(declaredLength)\r\n"
            chunked = false
        } else {
            head += "Transfer-Encoding: chunked\r\n"
            chunked = true
        }
        head += "Accept-Ranges: bytes\r\n"
        head += "Cache-Control: no-store\r\n"
        if let contentRange { head += "Content-Range: \(contentRange)\r\n" }
        head += "Connection: close\r\n\r\n"
        sentHeaders = true
        sendTracked(Data(head.utf8))
        completionHandler(.allow)
    }

    func didReceive(data: Data, task dataTask: URLSessionDataTask) {
        guard dataTask === task, sentHeaders, !headOnly else { return }
        stateLock.lock()
        let isFinished = finished
        stateLock.unlock()
        guard !isFinished else { return }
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
        if chunked {
            var framed = Data(String(chunk.count, radix: 16).utf8)
            framed.append(Data("\r\n".utf8))
            framed.append(chunk)
            framed.append(Data("\r\n".utf8))
            sendTracked(framed)
        } else {
            sendTracked(chunk)
        }
        if takeBytes <= 0 {
            task?.cancel()
            finishStream()
        }
    }

    func didComplete(task completedTask: URLSessionTask, error: (any Error)?) {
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
            if let error, (error as? URLError)?.code != .cancelled {
                KSLocalProxy.recordFailure(
                    "proxy segment fetch failed: \((error as NSError).domain) \((error as NSError).code)")
            }
            fail(status: 0)
            return
        }
        if let error, (error as? URLError)?.code != .cancelled {
            KSLocalProxy.recordFailure(
                "proxy segment stream broke: \((error as NSError).domain) \((error as NSError).code)")
        }
        finishStream()
    }

    /// Send with pending-byte accounting; suspend the upstream task
    /// when the player is not draining fast enough.
    private func sendTracked(_ data: Data) {
        stateLock.lock()
        pendingBytes += data.count
        let shouldSuspend = pendingBytes > 6 * 1024 * 1024 && !suspended
        if shouldSuspend { suspended = true }
        stateLock.unlock()
        if shouldSuspend { task?.suspend() }
        connection.send(content: data, completion: .contentProcessed { [weak self] error in
            guard let self else { return }
            self.stateLock.lock()
            self.pendingBytes -= data.count
            let shouldResume = self.suspended && self.pendingBytes < 2 * 1024 * 1024
            if shouldResume { self.suspended = false }
            self.stateLock.unlock()
            if error != nil {
                self.task?.cancel()
            } else if shouldResume {
                self.task?.resume()
            }
        })
    }

    private func finishStream() {
        stateLock.lock()
        guard !finished else { stateLock.unlock(); return }
        finished = true
        stateLock.unlock()
        if chunked {
            connection.send(content: Data("0\r\n\r\n".utf8),
                            completion: .contentProcessed { [weak self] _ in
                self?.connection.cancel()
            })
        } else {
            // Content-Length already declared; queued sends flush in
            // order before the cancel takes effect on the wire.
            connection.send(content: nil, isComplete: true,
                            completion: .contentProcessed { [weak self] _ in
                self?.connection.cancel()
            })
        }
    }
}
