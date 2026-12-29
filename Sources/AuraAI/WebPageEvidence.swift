import Foundation
import SystemConfiguration
import AuraPublicHTTP

/// An untrusted, attributed fragment for the one local answer. This type intentionally
/// has no actions, markup, API key, chat-history fields, or archive representation.
public struct WebPageExcerpt: Equatable, Sendable {
    public let url: URL
    public let text: String
    public init(url: URL, text: String) { self.url = url; self.text = text }
}

public protocol WebPageEvidenceProvider: Sendable {
    func excerpts(for results: [WebSearchResult], query: String) async throws -> [WebPageExcerpt]
}

public struct PublicWebPageEvidence: WebPageEvidenceProvider {
    private let transport: any PageEvidenceTransport
    public init() { transport = NativePageEvidenceTransport() }
    init(transport: any PageEvidenceTransport) { self.transport = transport }

    /// Only call after the user approved a search including page reads. No arbitrary URL
    /// from the question / model / fetched text is accepted. Missing excerpts mean: use snippets.
    public func excerpts(for results: [WebSearchResult], query: String) async throws -> [WebPageExcerpt] {
        try Task.checkCancellation()
        guard let query = try? WebSearchPolicy.validatedQuery(query), !EvidenceLocation.musicWork(query) else { return [] }
        var candidates = [EvidenceLocation](), hosts = Set<String>()
        for result in results.prefix(WebSearchPolicy.maxResults) {
            guard !EvidenceLocation.musicWork(result.title), let item = EvidenceLocation(result.url),
                  hosts.insert(item.host).inserted else { continue }
            candidates.append(item)
            if candidates.count == 2 { break }
        }
        let deadline = ContinuousClock.now.advanced(by: .seconds(4))
        return try await withThrowingTaskGroup(of: (Int, WebPageExcerpt?).self) { group in
            for (index, item) in candidates.enumerated() {
                group.addTask {
                    try Task.checkCancellation()
                    do {
                        let policy = try await transport.read(host: item.host, path: "/robots.txt", kind: .robots, until: deadline)
                        try Task.checkCancellation()
                        switch policy.status {
                        case 200:
                            guard EvidenceRobots.permits(policy.body, path: item.path) else { return (index, nil) }
                        case 404, 410: break  // Definitive absence only; not denial, challenge, timeout, or redirect.
                        default: return (index, nil)
                        }
                        guard ContinuousClock.now < deadline else { return (index, nil) }
                        let page = try await transport.read(host: item.host, path: item.path, kind: .html, until: deadline)
                        try Task.checkCancellation()
                        guard page.status == 200, ContinuousClock.now < deadline,
                              let text = EvidenceHTML.excerpt(page.body, query: query, until: deadline),
                              ContinuousClock.now < deadline else { return (index, nil) }
                        return (index, .init(url: item.original, text: text))
                    } catch {
                        try Task.checkCancellation()
                        return (index, nil)  // No untrusted errors/URLs in logs or chat.
                    }
                }
            }
            var ordered = [(Int, WebPageExcerpt)]()
            for try await (index, excerpt) in group { if let excerpt { ordered.append((index, excerpt)) } }
            try Task.checkCancellation()
            return ordered.sorted { $0.0 < $1.0 }.map(\.1)
        }
    }
}

struct EvidenceLocation: Sendable {
    let host: String, path: String
    let original: URL

    static func musicWork(_ s: String) -> Bool {
        let value = s.lowercased()
        return ["lyrics", "songtext", "sheet music", "sheet_music", "tablature", "guitar tab", "music score",
                "текст песни", "слова песни", "ноты", "партитур", "табы для", "аккорды песни"].contains { value.contains($0) }
    }

    init?(_ original: URL) {
        guard let safe = WebSearchPolicy.validatedSourceURL(original.absoluteString),
              let u = URLComponents(url: safe, resolvingAgainstBaseURL: false),
              u.scheme == "https", let host = u.host, u.query == nil, u.user == nil, u.password == nil,
              u.port == nil else { return nil }
        let path = u.percentEncodedPath
        guard path.utf8.count <= 1500, path.first == "/", !path.contains("//"),
              let decoded = path.removingPercentEncoding,
              !decoded.unicodeScalars.contains(where: { $0.properties.generalCategory == .control ||
                  $0.properties.generalCategory == .format || "\\@;?#=%:".unicodeScalars.contains($0) }),
              !decoded.split(separator: "/").contains(where: { $0 == "." || $0 == ".." }),
              !Self.musicWork(decoded.replacingOccurrences(of: "_", with: " ")) else { return nil }
        // Don't let encoded ASCII change routing, except a space within a public article name.
        var it = path.utf8.makeIterator()
        while let c = it.next() {
            if c != 37 { continue }
            guard let a = it.next(), let b = it.next(), let v = UInt8(String(decoding: [a,b], as: UTF8.self), radix: 16),
                  v >= 128 || v == 32 else { return nil }
        }
        let tail = decoded.split(separator: "/").last.map(String.init) ?? ""
        if !path.hasSuffix("/"), let dot = tail.lastIndex(of: "."),
           !["html","htm"].contains(tail[tail.index(after: dot)...].lowercased()) { return nil }
        let parts = decoded.lowercased().split(separator: "/")
        switch host {
        case "en.wikipedia.org", "ru.wikipedia.org":
            guard parts.count == 2, parts.first == "wiki" else { return nil }
        case "developer.mozilla.org":
            guard parts.count >= 3, parts[1] == "docs" else { return nil }
        case "docs.python.org":
            func version(_ s: Substring) -> Bool {
                let numbers = s.split(separator: ".", omittingEmptySubsequences: false)
                return (1...3).contains(numbers.count) && numbers.first == "3" &&
                    numbers.dropFirst().allSatisfy { n in (1...2).contains(n.count) && n.utf8.allSatisfy { (48...57).contains($0) } }
            }
            guard let first = parts.first, version(first) ||
                    (parts.count > 1 && ["ru","en","fr","de","ja","pt-br","es","ko","zh-cn","zh-tw"].contains(first) &&
                     version(parts[1])) else { return nil }
        case "docs.swift.org":
            guard let first = parts.first, ["swift-book","documentation","compiler"].contains(first) else { return nil }
        case "www.swift.org":
            guard let first = parts.first, ["documentation","blog"].contains(first) else { return nil }
        case "docs.rust-lang.org":
            guard let first = parts.first, ["book","std","reference","rust-by-example","cargo","edition-guide"].contains(first) else { return nil }
        case "support.apple.com":
            guard parts.count >= 2, let first = parts.first, ["en-us","en-gb","ru-ru","guide"].contains(first) else { return nil }
        case "science.nasa.gov":
            guard let first = parts.first, ["earth","solar-system","universe","mission","missions","exoplanets","astrophysics"].contains(first) else { return nil }
        default: return nil
        }
        self.host = host; self.path = path; self.original = original
    }
}

enum EvidenceResource: Sendable {
    case robots, html
    var maximum: Int { self == .robots ? 48 * 1024 : 192 * 1024 }
}
struct EvidenceReply: Sendable { let status: Int; let body: Data }
protocol PageEvidenceTransport: Sendable {
    func read(host: String, path: String, kind: EvidenceResource, until: ContinuousClock.Instant) async throws -> EvidenceReply
}

private final class EvidenceStop: @unchecked Sendable {
    let ptr: OpaquePointer
    init?() { guard let ptr = aura_fetch_stop_new() else { return nil }; self.ptr = ptr }
    deinit { aura_fetch_stop_free(ptr) }
    func cancel() { aura_fetch_stop_cancel(ptr) }
}

private struct NativePageEvidenceTransport: PageEvidenceTransport {
    /// Never silently go around a proxy/PAC the person configured. The fixed search
    /// engine (URLSession) can still supply snippets. An OS-level VPN retains its route.
    static func directAllowed() -> Bool {
        for name in ["https_proxy", "HTTPS_PROXY", "all_proxy", "ALL_PROXY", "http_proxy", "HTTP_PROXY"] {
            if let p = getenv(name), p.pointee != 0 { return false }
        }
        guard let settings = SCDynamicStoreCopyProxies(nil) as? [String: Any] else { return false }
        func proxy(_ dict: [String: Any], depth: Int) -> Bool {
            if ["HTTPEnable","HTTPSEnable","SOCKSEnable","ProxyAutoConfigEnable","ProxyAutoDiscoveryEnable"].contains(where: {
                (dict[$0] as? NSNumber)?.boolValue == true
            }) { return true }
            guard depth < 3 else { return false }
            for (_, object) in dict {
                if let sub = object as? [String: Any], proxy(sub, depth: depth + 1) { return true }
                if let arr = object as? [[String: Any]], arr.contains(where: { proxy($0, depth: depth + 1) }) { return true }
            }
            return false
        }
        return !proxy(settings, depth: 0)
    }

    func read(host: String, path: String, kind: EvidenceResource, until: ContinuousClock.Instant) async throws -> EvidenceReply {
        try Task.checkCancellation()
        guard let stop = EvidenceStop() else { throw URLError(.cannotLoadFromNetwork) }
        let value: EvidenceReply = try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                DispatchQueue.global(qos: .utility).async {
                    guard Self.directAllowed() else { continuation.resume(throwing: URLError(.cannotLoadFromNetwork)); return }
                    let d = ContinuousClock.now.duration(to: until).components
                    let milliseconds = d.seconds * 1000 + d.attoseconds / 1_000_000_000_000_000
                    guard milliseconds > 0 else { continuation.resume(throwing: URLError(.timedOut)); return }
                    var content = Data(count: kind.maximum), used = 0
                    let status: Int32 = content.withUnsafeMutableBytes { bytes in
                        aura_evidence_get(host, path, kind == .robots, UInt32(min(4000, milliseconds)),
                                          bytes.bindMemory(to: UInt8.self).baseAddress, kind.maximum, &used, stop.ptr)
                    }
                    if status == 0 || used < 0 || used > kind.maximum {
                        continuation.resume(throwing: URLError(.cannotLoadFromNetwork))
                    } else {
                        content.count = used
                        continuation.resume(returning: .init(status: Int(status), body: content))
                    }
                }
            }
        } onCancel: { stop.cancel() }
        try Task.checkCancellation()
        return value
    }
}

enum EvidenceRobots {
    /// Deliberately conservative RFC 9309 subset. Never overrule a matching
    /// Disallow with an Allow. Ambiguous wildcards restrict more, not less.
    static func permits(_ data: Data, path: String) -> Bool {
        guard data.count <= EvidenceResource.robots.maximum,
              var policy = String(data: data, encoding: .utf8), let decodedPath = path.removingPercentEncoding else { return false }
        if policy.first == "\u{feff}" { policy.removeFirst() }
        guard !policy.contains("\0"), !policy.trimmingCharacters(in: .whitespacesAndNewlines).hasPrefix("<") else { return false }
        guard !policy.unicodeScalars.contains(where: { s in
            (s.properties.generalCategory == .control && ![9,10,13].contains(s.value)) || s.properties.generalCategory == .format
        }) else { return false }
        var sawAgent = false, applies = false, hasRule = false
        let client = "aura-websearch"
        for rawLine in policy.split(whereSeparator: \.isNewline) {
            if Task.isCancelled { return false }
            let plain = rawLine.split(separator: "#", maxSplits: 1, omittingEmptySubsequences: false)[0]
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if plain.isEmpty { continue }
            guard let separator = plain.firstIndex(of: ":") else { return false }
            let key = plain[..<separator].trimmingCharacters(in: .whitespaces).lowercased()
            let value = plain[plain.index(after: separator)...].trimmingCharacters(in: .whitespaces)
            if key == "user-agent" {
                if hasRule { sawAgent = false; applies = false; hasRule = false }
                guard !value.isEmpty else { return false }
                sawAgent = true; applies = applies || value == "*" || client.contains(value.lowercased()); continue
            }
            if key == "sitemap" || key == "host" { continue }
            hasRule = true
            if !applies && sawAgent { continue }
            switch key {
            case "disallow", "noindex", "noarchive":
                guard !value.isEmpty else { continue }
                guard let decoded = value.removingPercentEncoding else { return false }
                let fixed = decoded.prefix { $0 != "*" && $0 != "$" }
                if fixed.isEmpty || fixed.first != "/" || decodedPath.hasPrefix(fixed) { return false }
            case "crawl-delay": if Double(value) != 0 { return false }
            case "request-rate", "visit-time": return false
            case "content-signal", "content-usage", "usage":
                let s = value.lowercased().filter { !$0.isWhitespace }
                if ["ai-input=no","search=no","ai=n","ai-input=deny","search=deny"].contains(where: s.contains) { return false }
            default: continue
            }
        }
        return true
    }
}
