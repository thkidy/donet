import Foundation
import CoreFoundation

/// Supplemental Russian-language encyclopedia snippets, NOT a general web or news search.
/// Official read-only API: https://www.mediawiki.org/wiki/API:Search
/// Article attribution via the returned article link; Wikipedia text CC BY-SA 4.0.
/// The caller must separately disclose and obtain approval for this destination.
/// There are no automatic retries, page visits, media loads or subsequent API requests.
public struct WikipediaSearchProvider: WebSearchProvider {
    public let displayName = "Википедия (RU)"
    public let previewDestination = "https://ru.wikipedia.org/w/api.php"
    public static let maxResults = 3
    private static let sharedGate = WebSearchGate(spacing: .seconds(2))
    private let configuration: @Sendable () -> URLSessionConfiguration
    private let gate: WebSearchGate

    public init() {
        self.configuration = { .ephemeral }
        self.gate = Self.sharedGate
    }

    init(configuration: @escaping @Sendable () -> URLSessionConfiguration, spacing: Duration = .zero) {
        self.configuration = configuration
        self.gate = WebSearchGate(spacing: spacing)
    }

    func request(for raw: String) throws -> URLRequest {
        let query = try WebSearchPolicy.validatedQuery(raw)
        let unreserved = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~")
        guard var parts = URLComponents(string: previewDestination),
              let escaped = query.addingPercentEncoding(withAllowedCharacters: unreserved) else { throw WebSearchError.invalidQuery }
        // One explicitly approved query; fixed, read-only namespace. No search correction, pagination or interwiki.
        parts.percentEncodedQuery = "action=query&list=search&srnamespace=0&srprop=snippet&srlimit=3&format=json&formatversion=2&srsearch=" + escaped
        guard let url = parts.url else { throw WebSearchError.invalidQuery }
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 12)
        request.httpMethod = "GET"
        request.httpShouldHandleCookies = false
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue("no-store", forHTTPHeaderField: "Cache-Control")
        // Identify the real client, not a spoofed browser. This is interactive, low-volume look-up.
        // No personal operator email is silently transmitted.
        request.setValue("Donet-Encyclopedia/1.0 (interactive user query; macOS)", forHTTPHeaderField: "User-Agent")
        request.setValue("*", forHTTPHeaderField: "Accept-Language")
        return request
    }

    public func search(_ query: String) async throws -> [WebSearchResult] {
        try Task.checkCancellation()
        let request = try self.request(for: query)
        try await gate.reserve()
        do {
            let sources = try await fetch(request)
            try Task.checkCancellation()
            await gate.release()
            return sources
        } catch {
            await gate.release()
            if Task.isCancelled || (error as? URLError)?.code == .cancelled { throw CancellationError() }
            if let known = error as? WebSearchError { throw known }
            switch (error as? URLError)?.code {
            case .notConnectedToInternet, .dataNotAllowed: throw WebSearchError.offline
            case .timedOut: throw WebSearchError.timedOut
            default: throw WebSearchError.unavailable
            }
        }
    }

    private func fetch(_ request: URLRequest) async throws -> [WebSearchResult] {
        try Task.checkCancellation()
        let session = URLSession(configuration: PublicWebSearchProvider.secured(configuration()),
                                 delegate: WebSearchSessionDelegate(), delegateQueue: nil)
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
            let maximum = WebSearchPolicy.maxResponseBytes
            guard http.expectedContentLength <= Int64(maximum) else { throw WebSearchError.tooLarge }
            var data = Data()
            data.reserveCapacity(min(Int(max(0, http.expectedContentLength)), maximum))
            for try await byte in stream {
                if data.count.isMultiple(of: 4096) { try Task.checkCancellation() }
                guard data.count < maximum else { throw WebSearchError.tooLarge }
                data.append(byte)
            }
            try Task.checkCancellation()
            return try Self.results(from: data)
        } onCancel: { task.cancel() }
    }

    static func results(from data: Data) throws -> [WebSearchResult] {
        let root = try WebSearchPolicy.responseObject(data)
        // An Action API error may arrive in an HTTP 200 (legacy error
        // object or modern errors array). Warnings alongside valid hits
        // are not failures. Never display remote descriptions/raw JSON.
        func failure(_ code: String?) -> WebSearchError {
            switch code {
            case "ratelimited": .rateLimited
            case "maxlag", "readonly", "search-error", "search-text-disabled", "search-title-disabled": .serviceError
            default: .serviceError
            }
        }
        if let error = root["error"], !(error is NSNull) {
            throw failure((error as? [String: Any])?["code"] as? String)
        }
        if let errors = root["errors"], !(errors is NSNull) {
            guard let items = errors as? [Any] else { throw WebSearchError.invalidResponse }
            if !items.isEmpty {
                let codes = items.compactMap { ($0 as? [String: Any])?["code"] as? String }
                throw failure(codes.contains("ratelimited") ? "ratelimited" : codes.first)
            }
        }
        guard let result = root["query"] as? [String: Any],
              let hits = result["search"] as? [Any] else { throw WebSearchError.invalidResponse }
        var sources = [WebSearchResult](), seen = Set<UInt64>()
        for case let hit as [String: Any] in hits {
            // The server must return an actual article in main namespace and a positive integer page id.
            // Never trust a URL from response metadata; generate it on the exact encyclopedia host.
            guard let namespace = hit["ns"] as? NSNumber, CFGetTypeID(namespace) != CFBooleanGetTypeID(),
                  namespace == 0,
                  let pageID = hit["pageid"] as? NSNumber, CFGetTypeID(pageID) != CFBooleanGetTypeID(),
                  let number = UInt64(pageID.stringValue), number > 0, number <= UInt64(Int32.max),
                  let heading = hit["title"] as? String, !heading.contains("<"), !heading.contains(">"),
                  let html = hit["snippet"] as? String, let excerpt = Self.snippet(html),
                  let url = articleURL(heading, pageID: number) else { continue }
            let title = WebSearchPolicy.plain(heading, characters: WebSearchPolicy.maxTitleCharacters, bytes: 384)
            guard !title.isEmpty, !excerpt.isEmpty, seen.insert(number).inserted else { continue }
            sources.append(.init(title: title, url: url, snippet: excerpt))
            if sources.count == Self.maxResults { break }
        }
        guard !sources.isEmpty || hits.isEmpty else { throw WebSearchError.noUsableSources }
        return sources
    }

    /// Prefer a normal encyclopedia link for a narrowly validated single article path.
    /// A weird or unusual title is still displayable through its numeric page ID, never as a fetchable path.
    static func articleURL(_ title: String, pageID: UInt64) -> URL? {
        let fallback = WebSearchPolicy.validatedSourceURL("https://ru.wikipedia.org/?curid=\(pageID)")
        guard !title.isEmpty, title.utf8.count <= 480, title == title.trimmingCharacters(in: .whitespacesAndNewlines),
              title != ".", title != ".." else { return fallback }
        let component = title.replacingOccurrences(of: " ", with: "_")
        // Keep a conservative subset of ASCII pchar, use UTF-8 encoding for actual Unicode text.
        // The page reader applies its own (stricter) path allowlist before a separate page read.
        let safeASCII = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~!(),'")
        guard component.unicodeScalars.allSatisfy({ scalar in
            if scalar.isASCII { return safeASCII.contains(scalar) }
            switch scalar.properties.generalCategory {
            case .control, .format, .lineSeparator, .paragraphSeparator, .spaceSeparator: return false
            default: return true
            }
        }), let encoded = component.addingPercentEncoding(withAllowedCharacters: safeASCII),
              encoded.utf8.count <= 1_470, encoded.removingPercentEncoding == component,
              let url = WebSearchPolicy.validatedSourceURL("https://ru.wikipedia.org/wiki/" + encoded),
              let parts = URLComponents(url: url, resolvingAgainstBaseURL: false),
              parts.scheme == "https", parts.host == "ru.wikipedia.org", parts.query == nil, parts.fragment == nil,
              parts.path == "/wiki/" + component, parts.percentEncodedPath == "/wiki/" + encoded else { return fallback }
        return url
    }

    /// MediaWiki only adds search-match spans. No general HTML parsing, execution or remote resources.
    /// Unknown/raw markup invalidates that hit (fail closed); decode the usual text entities once.
    static func snippet(_ raw: String) -> String? {
        guard raw.utf8.count <= 8_192 else { return nil }
        let text = raw.replacingOccurrences(of: #"<span class="searchmatch">"#, with: "").replacingOccurrences(of: "</span>", with: "")
        guard !text.contains("<"), !text.contains(">") else { return nil }
        let named: [String: String] = ["amp": "&", "quot": "\"", "apos": "'", "lt": " ", "gt": " ", "nbsp": " ",
                                       "ndash": "–", "mdash": "—", "hellip": "…", "laquo": "«", "raquo": "»"]
        var decoded = "", i = text.startIndex
        while i < text.endIndex {
            let char = text[i]
            let after = text.index(after: i)
            if char == "&", let semi = text[after...].prefix(16).firstIndex(of: ";") {
                let name = String(text[after..<semi])
                if let entity = named[name] { decoded += entity; i = text.index(after: semi); continue }
                if name.hasPrefix("#") {
                    let code = name.hasPrefix("#x") || name.hasPrefix("#X") ? UInt32(name.dropFirst(2), radix: 16) : UInt32(name.dropFirst())
                    if let code, let scalar = Unicode.Scalar(code), scalar != "<" && scalar != ">" {
                        decoded.unicodeScalars.append(scalar)
                    } else { decoded += " " }
                    i = text.index(after: semi)
                    continue
                }
            }
            decoded.append(char)
            i = after
        }
        return WebSearchPolicy.plain(decoded, characters: WebSearchPolicy.maxSnippetCharacters, bytes: 1_100)
    }
}
