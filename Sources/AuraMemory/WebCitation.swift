import Foundation

/// A display-only URL returned by a public search. No excerpt, document body,
/// external instructions, or provider credentials are stored with the turn.
public struct WebCitation: Codable, Equatable, Sendable {
    public static let maxCount = 5
    public static let maxJSONBytes = 16_384
    public let title: String
    public let url: URL
    public enum Evidence: String, Codable, Equatable, Sendable { case searchSnippet, pageExcerpt, weatherData }
    public let evidence: Evidence?
    public let provider: String?

    public init?(title: String, url: URL, evidence: Evidence? = nil, provider: String? = nil) {
        guard Self.isPublicWebURL(url) else { return nil }
        let cleaned = title.unicodeScalars.map { scalar in
            CharacterSet.controlCharacters.contains(scalar) || scalar.properties.generalCategory == .format
                ? " " : String(scalar)
        }.joined().split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
        var shortened = ""
        for char in cleaned {
            if shortened.utf8.count + String(char).utf8.count > 384 || shortened.count >= 140 { break }
            shortened.append(char)
        }
        self.title = shortened.isEmpty ? (url.host ?? "Источник") : shortened
        self.url = url
        self.evidence = evidence
        if let provider {
            guard !provider.isEmpty, provider.utf8.count <= 64,
                  !provider.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) || $0.properties.generalCategory == .format }) else { return nil }
        }
        self.provider = provider
    }

    /// Reject local/intranet addresses, userinfo, alternate protocols or
    /// tracking credentials. Clicking a validated public domain is still an
    /// external browser navigation, never automatic or a claim of trust.
    public static func isPublicWebURL(_ url: URL) -> Bool {
        let raw = url.absoluteString
        guard raw.utf8.count <= 2048, !raw.isEmpty,
              !raw.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) || $0.properties.generalCategory == .format }),
              let parts = URLComponents(url: url, resolvingAgainstBaseURL: false),
              let scheme = parts.scheme?.lowercased(), ["https", "http"].contains(scheme),
              parts.user == nil, parts.password == nil,
              parts.port == nil || parts.port == (scheme == "https" ? 443 : 80),
              let host = parts.host?.lowercased(), !host.hasSuffix("."),
              host.utf8.count <= 253 else { return false }

        // Host must be a domain, not an IP literal or ambiguous numeric
        // hostname. DNS is not resolved on receipt (no hidden network probes).
        let labels = host.split(separator: ".", omittingEmptySubsequences: false)
        guard labels.count >= 2, let ending = labels.last,
              ending.range(of: #"^(?:[a-z]{2,63}|xn--[a-z0-9-]{2,59})$"#, options: .regularExpression) != nil,
              labels.allSatisfy({ $0.range(of: #"^[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?$"#, options: .regularExpression) != nil }),
              !["local", "localhost", "internal", "home", "lan", "test", "invalid", "onion", "corp"].contains(String(ending)) else { return false }

        // Do not preserve explicit credential query fields in source URLs.
        if let items = parts.queryItems, items.contains(where: {
            ["password","passwd","token","access_token","auth","api_key","apikey","secret","authorization","key"].contains($0.name.lowercased())
        }) { return false }
        return true
    }

    public var isValid: Bool {
        guard let checked = Self(title: title, url: url, evidence: evidence, provider: provider) else { return false }
        return checked == self
    }

    static func encoded(_ sources: [WebCitation]) throws -> String {
        guard !sources.isEmpty, sources.count <= maxCount,
              sources.allSatisfy(\.isValid), Set(sources.map(\.url)).count == sources.count else { throw ArchiveError.invalid }
        let data = try JSONEncoder().encode(sources)
        guard data.count <= maxJSONBytes else { throw ArchiveError.invalid }
        return String(decoding: data, as: UTF8.self)
    }

    static func decoded(_ json: String) throws -> [WebCitation] {
        guard json.utf8.count <= maxJSONBytes,
              let sources = try? JSONDecoder().decode([WebCitation].self, from: Data(json.utf8)),
              !sources.isEmpty, sources.count <= maxCount,
              sources.allSatisfy(\.isValid), Set(sources.map(\.url)).count == sources.count else {
            throw ArchiveError.storage
        }
        return sources
    }
}
