import Foundation

/// Untrusted text for display or a quoted model context, never instructions or link destinations.
public struct WebSearchResult: Codable, Equatable, Sendable {
    public let title: String
    public let url: URL
    public let snippet: String
    public init(title: String, url: URL, snippet: String) {
        self.title = title
        self.url = url
        self.snippet = snippet
    }
}

/// No chat history, credentials, images or local files are accepted by this interface.
public protocol WebSearchProvider: Sendable {
    var displayName: String { get }
    var previewDestination: String { get }
    func search(_ query: String) async throws -> [WebSearchResult]
}

public enum WebSearchError: LocalizedError, Equatable, Sendable {
    case invalidQuery, sensitiveQuery, offline, timedOut, unavailable, rateLimited, redirect
    case invalidResponse, nonJSONResponse, malformedJSON, serviceError, tooLarge, noUsableSources, httpStatus(Int)
    public var errorDescription: String? {
        switch self {
        case .invalidQuery: "Введите короткий поисковый запрос одной строкой (до 400 символов), без управляющих знаков."
        case .sensitiveQuery: "Запрос похож на локальный путь или содержит данные доступа. Уберите их перед поиском."
        case .offline: "Нет подключения к интернету. Поиск не выполнен."
        case .timedOut: "Поисковик не ответил вовремя. Попробуйте позже."
        case .unavailable: "Не удалось связаться с поисковиком. Проверьте подключение и попробуйте позже."
        case .rateLimited: "Достигнут лимит запросов поисковика. Повторите позже."
        case .redirect: "Поисковик предложил перенаправление. Donet не отправил запрос на другой адрес."
        case .nonJSONResponse: "Вместо поисковой выдачи пришла страница или другой неподдерживаемый формат."
        case .malformedJSON: "Пришёл повреждённый ответ поискового сервиса."
        case .invalidResponse: "Не удалось разобрать формат поисковой выдачи."
        case .serviceError: "Поисковый сервис сообщил об ошибке и не вернул выдачу."
        case .tooLarge: "Ответ поисковика слишком большой. Попробуйте более точный запрос."
        case .noUsableSources: "В выдаче не оказалось подходящих веб-ссылок с описанием."
        case .httpStatus(let code) where (500..<600).contains(code): "Сбой поискового сервиса (HTTP \(code))."
        case .httpStatus(let code): "Поисковик отклонил запрос (HTTP \(code))."
        }
    }
}

public enum WebSearchPolicy {
    public static let maxQueryCharacters = 400
    public static let maxQueryBytes = 1_600
    public static let maxResults = 5
    public static let maxTitleCharacters = 140
    public static let maxSnippetCharacters = 450
    static let maxResponseBytes = 256 * 1_024
    static let maxURLBytes = 2_048

    // Only parse explicitly JSON-family media, never an HTML login page,
    // challenge or a redirect. Do not sniff or display third-party bodies.
    static func validateJSONResponse(_ response: HTTPURLResponse) throws {
        guard let type = response.mimeType?.lowercased(),
              type == "application/json" || (type.hasPrefix("application/") && type.hasSuffix("+json")) else {
            throw WebSearchError.nonJSONResponse
        }
    }

    static func responseObject(_ data: Data) throws -> [String: Any] {
        guard data.count <= maxResponseBytes else { throw WebSearchError.tooLarge }
        let object: Any
        do { object = try JSONSerialization.jsonObject(with: data, options: [.fragmentsAllowed]) }
        catch { throw WebSearchError.malformedJSON }
        guard let root = object as? [String: Any] else { throw WebSearchError.invalidResponse }
        return root
    }

    /// The exact value shown in the consent sheet is also the exact value sent to the search engine.
    public static func validatedQuery(_ raw: String) throws -> String {
        guard raw.utf8.count <= 8_192 else { throw WebSearchError.invalidQuery }
        let value = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !value.isEmpty, value.utf8.count <= maxQueryBytes, value.count <= maxQueryCharacters,
              !value.unicodeScalars.contains(where: invisible) else { throw WebSearchError.invalidQuery }
        let localPath = #"(?i)(?:\bfile:/|(?:^|[\s"'«(=:])(?:~[\w.-]*/|/(?:users|home|volumes|private|tmp|var|etc|library|system|applications|opt|mnt)(?:/|\b)|[a-z]:[\\/]|\\\\[\w.-]+[\\/])|\bhttps?://[^/?#@\s]+@)"#
        guard !Privacy.sensitive(value), value.range(of: localPath, options: .regularExpression) == nil else {
            throw WebSearchError.sensitiveQuery
        }
        return value
    }

    private static func invisible(_ scalar: Unicode.Scalar) -> Bool {
        switch scalar.properties.generalCategory {
        case .control, .format, .lineSeparator, .paragraphSeparator: true
        default: false
        }
    }

    /// Use again when opening a user-selected archive entry. Never resolves or loads the URL.
    /// Require ordinary public-style DNS names, not local names, credentials or IP literals.
    public static func validatedSourceURL(_ raw: String) -> URL? {
        guard !raw.isEmpty, raw.utf8.count <= maxURLBytes,
              !raw.unicodeScalars.contains(where: { invisible($0) || $0.properties.isWhitespace || $0 == "\\" }),
              let schemeEnd = raw.range(of: "://"),
              validEscapes(raw),
              var parts = URLComponents(string: raw), let scheme = parts.scheme?.lowercased(),
              ["https", "http"].contains(scheme), parts.user == nil, parts.password == nil,
              let host = parts.encodedHost?.lowercased(), host.utf8.count <= 253,
              !host.hasSuffix("."), !host.hasSuffix(".home.arpa"),
              let tld = host.split(separator: ".").last, tld.count >= 2,
              !["local", "localhost", "internal", "lan", "home", "intranet", "onion"].contains(tld),
              tld.hasPrefix("xn--") || tld.utf8.allSatisfy({ (97...122).contains($0) }) else { return nil }
        let labels = host.split(separator: ".", omittingEmptySubsequences: false)
        guard labels.count >= 2,
              labels.allSatisfy({ label in
                  (1...63).contains(label.utf8.count) && label.first != "-" && label.last != "-" &&
                  label.utf8.allSatisfy { (97...122).contains($0) || (48...57).contains($0) || $0 == 45 }
              }) else { return nil }
        let authority = raw[schemeEnd.upperBound...].prefix { $0 != "/" && $0 != "?" && $0 != "#" }
        guard !authority.contains("%"), !authority.contains("@") else { return nil }
        if let portSeparator = authority.firstIndex(of: ":") {
            let portText = authority[authority.index(after: portSeparator)...]
            guard portText == (scheme == "https" ? "443" : "80") else { return nil }
        }
        parts.scheme = scheme
        parts.encodedHost = host
        parts.port = nil
        guard let url = parts.url, url.absoluteString.utf8.count <= maxURLBytes else { return nil }
        return url
    }

    private static func validEscapes(_ text: String) -> Bool {
        func digit(_ c: UInt8) -> UInt8? {
            switch c {
            case 48...57: c - 48
            case 65...70: c - 55
            case 97...102: c - 87
            default: nil
            }
        }
        var bytes = text.utf8.makeIterator()
        while let b = bytes.next() {
            if b != 37 { continue }
            guard let a = bytes.next(), let c = bytes.next(), let hi = digit(a), let lo = digit(c) else { return false }
            let value = hi * 16 + lo
            if value < 32 || value == 127 || value == 92 { return false }
        }
        return true
    }

    fileprivate static func fingerprint(_ url: URL) -> String {
        var components = URLComponents(url: url, resolvingAgainstBaseURL: false)
        components?.fragment = nil
        if components?.path.isEmpty == true { components?.path = "/" }
        return components?.string ?? url.absoluteString
    }

    /// Bound both visible characters and actual model input; collapse whitespace and control characters, including bidi overrides.
    /// The result is still arbitrary untrusted text: it is NOT a command or a URL.
    static func plain(_ input: String, characters: Int, bytes: Int) -> String {
        var result = "", chars = 0, size = 0, pendingSpace = false
        for ch in input {
            if ch.isWhitespace || ch.unicodeScalars.contains(where: invisible) {
                pendingSpace = !result.isEmpty
                continue
            }
            let n = ch.utf8.count
            let sep = pendingSpace ? 1 : 0
            guard chars + sep + 1 <= characters, size + sep + n <= bytes else { break }
            if pendingSpace { result.append(" "); pendingSpace = false }
            result.append(ch)
            size += sep + n
            chars += sep + 1
        }
        return result
    }
}

/// A fixed anonymous, read-only endpoint of the search engine itself (no aggregator/keys/SDK).
/// https://developer.mwmbl.org/ and https://api.mwmbl.org/api/v2/openapi.json
public struct PublicWebSearchProvider: WebSearchProvider {
    public let displayName = "Mwmbl"
    public let previewDestination = "https://api.mwmbl.org/api/v2/search/"
    private let configuration: @Sendable () -> URLSessionConfiguration
    private let gate: WebSearchGate

    public init() {
        self.configuration = { .ephemeral }
        self.gate = .shared
    }

    /// Test seam: an in-process URLProtocol exercises the real transport without any network traffic.
    init(configuration: @escaping @Sendable () -> URLSessionConfiguration, spacing: Duration = .zero) {
        self.configuration = configuration
        self.gate = WebSearchGate(spacing: spacing)
    }

    func request(for raw: String) throws -> URLRequest {
        let query = try WebSearchPolicy.validatedQuery(raw)
        // '+' must be encoded: many query parsers otherwise silently turn C++ into "C  ".
        let unreserved = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~")
        guard var parts = URLComponents(string: previewDestination),
              let encoded = query.addingPercentEncoding(withAllowedCharacters: unreserved) else {
            throw WebSearchError.invalidQuery
        }
        parts.percentEncodedQuery = "q=" + encoded
        guard let url = parts.url else { throw WebSearchError.invalidQuery }
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 12)
        request.httpMethod = "GET"
        request.httpShouldHandleCookies = false
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue("no-store", forHTTPHeaderField: "Cache-Control")
        request.setValue("Donet-WebSearch/1", forHTTPHeaderField: "User-Agent")
        request.setValue("*", forHTTPHeaderField: "Accept-Language")
        return request
    }

    static func secured(_ config: URLSessionConfiguration) -> URLSessionConfiguration {
        config.urlCache = nil
        config.urlCredentialStorage = nil
        config.httpCookieStorage = nil
        config.httpShouldSetCookies = false
        config.httpCookieAcceptPolicy = .never
        config.httpAdditionalHeaders = nil
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        config.waitsForConnectivity = false
        config.timeoutIntervalForRequest = 12
        config.timeoutIntervalForResource = 20
        return config
    }

    public func search(_ query: String) async throws -> [WebSearchResult] {
        try Task.checkCancellation()
        let request = try self.request(for: query)
        try await gate.reserve()
        do {
            let result = try await fetch(request)
            try Task.checkCancellation()
            await gate.release()
            return result
        } catch {
            await gate.release()
            if Task.isCancelled || (error as? URLError)?.code == .cancelled { throw CancellationError() }
            if let failure = error as? WebSearchError { throw failure }
            switch (error as? URLError)?.code {
            case .notConnectedToInternet, .dataNotAllowed: throw WebSearchError.offline
            case .timedOut: throw WebSearchError.timedOut
            default: throw WebSearchError.unavailable  // Never display a system error containing the request URL.
            }
        }
    }

    private func fetch(_ request: URLRequest) async throws -> [WebSearchResult] {
        try Task.checkCancellation()
        let session = URLSession(configuration: Self.secured(configuration()), delegate: WebSearchSessionDelegate(), delegateQueue: nil)
        defer { session.invalidateAndCancel() }
        let (stream, response) = try await session.bytes(for: request)
        let task = stream.task
        return try await withTaskCancellationHandler {
            try Task.checkCancellation()
            guard let http = response as? HTTPURLResponse else { throw WebSearchError.invalidResponse }
            guard http.url == request.url, !(300..<400).contains(http.statusCode) else { throw WebSearchError.redirect }
            // Only the fixed provider's rate-limit and service-unavailable
            // replies can set a cooldown. Never schedule a retry or retain
            // the query, response body, URL or untrusted header text.
            if http.statusCode == 429 || http.statusCode == 503,
               let delay = WebSearchGate.retryDelay(http.value(forHTTPHeaderField: "Retry-After")) {
                await gate.deferRequests(for: delay)
            }
            switch http.statusCode {
            case 200: break
            case 429: throw WebSearchError.rateLimited
            case 408, 504: throw WebSearchError.timedOut
            default: throw WebSearchError.httpStatus(http.statusCode)
            }
            try WebSearchPolicy.validateJSONResponse(http)
            let cap = WebSearchPolicy.maxResponseBytes
            guard http.expectedContentLength <= Int64(cap) else { throw WebSearchError.tooLarge }
            var data = Data()
            data.reserveCapacity(min(Int(max(0, http.expectedContentLength)), cap))
            for try await byte in stream {
                if data.count.isMultiple(of: 4096) { try Task.checkCancellation() }
                guard data.count < cap else { throw WebSearchError.tooLarge }
                data.append(byte)
            }
            try Task.checkCancellation()
            return try Self.results(from: data)
        } onCancel: { task.cancel() }
    }

    private static func results(from data: Data) throws -> [WebSearchResult] {
        let envelope = try WebSearchPolicy.responseObject(data)
        // The anonymous /api/v2/search/ contract is { results: [...] };
        // quota/usage fields are nullable. Never accept a remote answer,
        // image list, query suggestion or arbitrary array as a source list.
        if let error = envelope["error"], !(error is NSNull) { throw WebSearchError.serviceError }
        guard let rows = envelope["results"] as? [Any] else { throw WebSearchError.invalidResponse }
        var output = [WebSearchResult](), seen = Set<String>()
        // Ignore page fetch suggestions, images, raw content, answer fields and untrusted provider metadata.
        for case let item as [String: Any] in rows {
            guard let raw = item["url"] as? String, let url = WebSearchPolicy.validatedSourceURL(raw),
                  let heading = item["title"] as? String, let extract = item["content"] as? String else { continue }
            let title = WebSearchPolicy.plain(heading, characters: WebSearchPolicy.maxTitleCharacters, bytes: 384)
            let snippet = WebSearchPolicy.plain(extract, characters: WebSearchPolicy.maxSnippetCharacters, bytes: 1_100)
            guard !title.isEmpty, !snippet.isEmpty, seen.insert(WebSearchPolicy.fingerprint(url)).inserted else { continue }
            output.append(.init(title: title, url: url, snippet: snippet))
            if output.count == WebSearchPolicy.maxResults { break }
        }
        guard !output.isEmpty || rows.isEmpty else { throw WebSearchError.noUsableSources }
        return output
    }
}

actor WebSearchGate {
    static let shared = WebSearchGate(spacing: .seconds(2))
    private let spacing: Duration
    private var nextAllowed: ContinuousClock.Instant?
    private var busy = false
    init(spacing: Duration) { self.spacing = spacing }
    func reserve() throws {
        let now = ContinuousClock.now
        guard !busy, nextAllowed.map({ now >= $0 }) ?? true else { throw WebSearchError.rateLimited }
        nextAllowed = now.advanced(by: spacing)
        busy = true
    }
    // A monotonic per-provider deadline prevents duplicate traffic even when
    // another UI submits a different query. The application never sleeps
    // on behalf of a server, automatically resends or stores the query.
    func deferRequests(for duration: Duration) {
        let deadline = ContinuousClock.now.advanced(by: duration)
        if nextAllowed.map({ $0 < deadline }) ?? true { nextAllowed = deadline }
    }
    static func retryDelay(_ raw: String?, now: Date = Date()) -> Duration? {
        guard let raw, raw.utf8.count <= 96 else { return nil }
        let value = raw.trimmingCharacters(in: .whitespaces)
        guard !value.isEmpty else { return nil }
        // Bound a remote value to this process lifetime and at most a day.
        let cap = 86400
        if value.utf8.allSatisfy({ (48...57).contains($0) }) {
            guard let n = Int(value) else { return .seconds(cap) }
            return .seconds(min(n, cap))
        }
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = TimeZone(secondsFromGMT: 0)
        f.dateFormat = "EEE, dd MMM yyyy HH:mm:ss 'GMT'"
        f.isLenient = false
        guard let date = f.date(from: value), f.string(from: date) == value else { return nil }
        return .seconds(Int(min(Double(cap), max(0, date.timeIntervalSince(now).rounded(.up)))))
    }
    func release() { busy = false }
}

final class WebSearchSessionDelegate: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
        completionHandler(nil)  // No redirect, even on the original host.
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didReceive challenge: URLAuthenticationChallenge,
                    completionHandler: @escaping @Sendable (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
        // Ordinary OS TLS verification only; never supply user or proxy credentials from this app.
        if challenge.protectionSpace.authenticationMethod == NSURLAuthenticationMethodServerTrust {
            completionHandler(.performDefaultHandling, nil)
        } else {
            completionHandler(.cancelAuthenticationChallenge, nil)
        }
    }
}
