import Foundation
import Testing
import Synchronization
@testable import AuraAI

private final class WikiStub: URLProtocol, @unchecked Sendable {
    struct Reply: Sendable {
        var status = 200
        var retryAfter: String?
        var data = Data(#"{"query":{"search":[]}}"#.utf8)
        var type = "application/json"
        var responseURL: URL?
        var length: Int?
        var offline = false
        var hang = false
    }
    private struct State: Sendable {
        var reply = Reply()
        var requests = [URLRequest]()
    }
    private static let state = Mutex(State())
    static func set(_ reply: Reply) { state.withLock { $0 = State(reply: reply) } }
    static var requests: [URLRequest] { state.withLock { $0.requests } }
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}
    override func startLoading() {
        let reply = Self.state.withLock { $0.requests.append(request); return $0.reply }
        guard let client, let url = request.url else { return }
        if reply.hang { return }
        if reply.offline { client.urlProtocol(self, didFailWithError: URLError(.notConnectedToInternet)); return }
        var headers = ["Content-Type": reply.type]
        headers["Retry-After"] = reply.retryAfter
        if let length = reply.length { headers["Content-Length"] = String(length) }
        if (300..<400).contains(reply.status) { headers["Location"] = "https://redirect.example.org/" }
        let response = HTTPURLResponse(url: reply.responseURL ?? url, statusCode: reply.status, httpVersion: "HTTP/1.1", headerFields: headers)!
        client.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client.urlProtocol(self, didLoad: reply.data)
        client.urlProtocolDidFinishLoading(self)
    }
}

@Suite(.serialized)
struct WikipediaSearchTests {
    private func provider() -> WikipediaSearchProvider {
        .init(configuration: {
            let c = URLSessionConfiguration.ephemeral
            c.protocolClasses = [WikiStub.self]
            return c
        })
    }
    private func hit(_ id: Any, title: String = "Энциклопедия", snippet: String = "Фрагмент статьи", namespace: Any = 0) -> [String: Any] {
        ["ns": namespace, "pageid": id, "title": title, "snippet": snippet]
    }
    private func json(_ hits: [Any]) throws -> Data {
        try JSONSerialization.data(withJSONObject: ["query": ["search": hits], "continue": ["sroffset": 3]])
    }

    @Test func serverCooldownStopsSubsequentRequestsWithoutRetainingTheQuery() async throws {
        for status in [429, 503] {
            let p = provider()
            WikiStub.set(.init(status: status, retryAfter: "120"))
            let failure: WebSearchError = status == 429 ? .rateLimited : .httpStatus(503)
            await #expect(throws: failure) { try await p.search("first topic") }
            #expect(WikiStub.requests.count == 1)
            WikiStub.set(.init())
            await #expect(throws: WebSearchError.rateLimited) { try await p.search("another topic") }
            #expect(WikiStub.requests.isEmpty)
        }
    }

    @Test func exactConfirmedQueryOnReadOnlyRussianEndpoint() async throws {
        WikiStub.set(.init())
        let p = provider()
        let query = "Swift C++ и язык 100% & код"
        #expect(try await p.search(" " + query + " ").isEmpty)
        #expect(WikiStub.requests.count == 1)
        let request = try #require(WikiStub.requests.first)
        let url = try #require(request.url)
        let params = try #require(URLComponents(url: url, resolvingAgainstBaseURL: false))
        #expect(params.scheme == "https" && params.host == "ru.wikipedia.org" && params.path == "/w/api.php")
        #expect(params.user == nil && params.password == nil && params.port == nil)
        #expect(params.queryItems == [
            .init(name: "action", value: "query"), .init(name: "list", value: "search"),
            .init(name: "srnamespace", value: "0"), .init(name: "srprop", value: "snippet"),
            .init(name: "srlimit", value: "3"), .init(name: "format", value: "json"),
            .init(name: "formatversion", value: "2"), .init(name: "srsearch", value: query)])
        #expect(params.percentEncodedQuery?.contains("C%2B%2B") == true)
        #expect(request.httpMethod == "GET" && request.httpBody == nil && !request.httpShouldHandleCookies)
        #expect(request.value(forHTTPHeaderField: "User-Agent") == "Donet-Encyclopedia/1.0 (interactive user query; macOS)")
        for header in ["Authorization", "X-API-Key", "Cookie", "Referer"] { #expect(request.value(forHTTPHeaderField: header) == nil) }
        #expect(p.displayName == "Википедия (RU)" && p.previewDestination == "https://ru.wikipedia.org/w/api.php")
    }

    @Test func snippetsArePlainLimitedRankedAndLinksGeneratedFromPositivePageIds() async throws {
        let rows: [Any] = [
            hit(12, title: "  Первый\nрезультат  ", snippet: #"Тест <span class="searchmatch">Swift</span> &amp; код &#x0410; &lt;тег&gt;."#),
            hit(12), hit(false), hit(-1), hit(123.75), hit("17"), hit(14, namespace: 2), hit(14, namespace: false),
            hit(15, snippet: #"<script>not text</script>"#),
            ["ns": 0, "pageid": 16, "title": "Second", "snippet": "Фрагмент", "url": "https://bad.example.net/"],
            hit(17, title: String(repeating: "я", count: 180), snippet: String(repeating: "🚀", count: 280)),
            hit(18)
        ]
        WikiStub.set(.init(data: try json(rows)))
        let found = try await provider().search("пример")
        #expect(found.count == 3)
        #expect(found[0] == .init(title: "Первый результат", url: URL(string: "https://ru.wikipedia.org/?curid=12")!, snippet: "Тест Swift & код А тег ."))
        #expect(found[1].url.absoluteString == "https://ru.wikipedia.org/wiki/Second")
        #expect(found[2].title.count == WebSearchPolicy.maxTitleCharacters)
        #expect(found[2].snippet.utf8.count == 1100)
        #expect(WikiStub.requests.count == 1)
    }

    @Test func articleLinksAreSafeSinglePathsOrOpaqueNumericFallback() throws {
        let normal = try #require(WikipediaSearchProvider.articleURL("Swift (язык программирования)", pageID: 23))
        let components = try #require(URLComponents(url: normal, resolvingAgainstBaseURL: false))
        #expect(components.scheme == "https" && components.host == "ru.wikipedia.org")
        #expect(components.path == "/wiki/Swift_(язык_программирования)")
        #expect(components.query == nil && components.fragment == nil)
        for title in ["../data", "//other.example", "User:Test", "..", "a%2Fb", "a?b", "a#b", "a\\b",
                      "line\nfeed", "⚡\u{202E}x", String(repeating: "я", count: 300)] {
            #expect(WikipediaSearchProvider.articleURL(title, pageID: 23)?.absoluteString == "https://ru.wikipedia.org/?curid=23")
        }
    }

    @Test func htmlNeverExecutedAndUnknownMarkupFailsClosed() throws {
        #expect(WikipediaSearchProvider.snippet(#"<span class="searchmatch">Ижевск</span> в России"#) == "Ижевск в России")
        #expect(WikipediaSearchProvider.snippet(#"<span class="searchmatch" id="x">data</span>"#) == nil)
        #expect(WikipediaSearchProvider.snippet(#"Read <img src="https://other.example.net"/> this"#) == nil)
        #expect(WikipediaSearchProvider.snippet("&lt;script&gt;&#x202E;x&#x3C;") == "script x")
        #expect(WikipediaSearchProvider.snippet(String(repeating: "A", count: 8193)) == nil)
        #expect(WikipediaSearchProvider.snippet("a &amp; b &quot;текст&quot; &#x41; &#66;") == "a & b \"текст\" A B")
    }

    @Test func privateQueriesFailBeforeTransportAndNoFakeResults() async throws {
        WikiStub.set(.init())
        let p = provider()
        await #expect(throws: WebSearchError.invalidQuery) { try await p.search("one\ntwo") }
        await #expect(throws: WebSearchError.sensitiveQuery) { try await p.search("найди /Users/example/private.txt") }
        await #expect(throws: WebSearchError.sensitiveQuery) { try await p.search("password=synthetic-key") }
        #expect(WikiStub.requests.isEmpty)
        WikiStub.set(.init(data: try json([hit(0), hit(1, snippet: "<unknown>ignored</unknown>")])))
        await #expect(throws: WebSearchError.noUsableSources) { try await p.search("fixture") }
        WikiStub.set(.init(data: Data(#"{"error":{"code":"maxlag","info":"untrusted external text"},"query":{"search":[]}}"#.utf8)))
        await #expect(throws: WebSearchError.serviceError) { try await p.search("fixture") }
        WikiStub.set(.init(data: Data(#"{"error":{"code":"ratelimited"}}"#.utf8)))
        await #expect(throws: WebSearchError.rateLimited) { try await p.search("fixture") }
        WikiStub.set(.init(data: Data(#"{"query":{"search":"not an array"}}"#.utf8)))
        await #expect(throws: WebSearchError.invalidResponse) { try await p.search("fixture") }
    }

    @Test func mediaWikiModernErrorsAndWarningsAreNotEmptySearches() async throws {
        let p = provider()
        for (payload, expected) in [
            (#"{"errors":[{"code":"ratelimited","text":"PRIVATE_REMOTE_BODY"}]}"#, WebSearchError.rateLimited),
            (#"{"errors":[{"code":"search-error","text":"PRIVATE_REMOTE_BODY"}]}"#, .serviceError),
            (#"{"error":{"code":"not-listed","info":"PRIVATE_REMOTE_BODY"}}"#, .serviceError),
            (#"{"query":{"search":"unexpected shape"}}"#, .invalidResponse),
            (#"{"query":{"search":"#, .malformedJSON)
        ] {
            WikiStub.set(.init(data: Data(payload.utf8)))
            await #expect(throws: expected) { try await p.search("история железных дорог") }
            #expect(WikiStub.requests.count == 1 && !expected.localizedDescription.contains("PRIVATE_REMOTE_BODY"))
        }
        let rows: [Any] = [["ns": 0, "pageid": 5, "title": "Без описания"], "not a row",
                           hit(15, title: "Железные дороги", snippet: "Вводная статья.")]
        let response: [String: Any] = ["warnings": ["search": ["warnings": "ignored"]],
                                       "errors": [], "query": ["search": rows]]
        WikiStub.set(.init(data: try JSONSerialization.data(withJSONObject: response)))
        let found = try await p.search("железные дороги")
        #expect(found.map(\.title) == ["Железные дороги"] && WikiStub.requests.count == 1)
    }

    @Test func transportHandlesRedirectErrorCeilingAndOffline() async throws {
        let p = provider()
        for (status, expected) in [(302, WebSearchError.redirect), (429, .rateLimited), (503, .httpStatus(503)), (504, .timedOut)] {
            WikiStub.set(.init(status: status))
            await #expect(throws: expected) { try await p.search("пример") }
            #expect(WikiStub.requests.count == 1)
        }
        WikiStub.set(.init(type: "text/html"))
        await #expect(throws: WebSearchError.nonJSONResponse) { try await p.search("пример") }
        WikiStub.set(.init(responseURL: URL(string: "https://en.wikipedia.org/w/api.php")))
        await #expect(throws: WebSearchError.redirect) { try await p.search("пример") }
        WikiStub.set(.init(length: WebSearchPolicy.maxResponseBytes + 1))
        await #expect(throws: WebSearchError.tooLarge) { try await p.search("пример") }
        WikiStub.set(.init(data: Data(repeating: 32, count: WebSearchPolicy.maxResponseBytes + 1)))
        await #expect(throws: WebSearchError.tooLarge) { try await p.search("пример") }
        WikiStub.set(.init(offline: true))
        await #expect(throws: WebSearchError.offline) { try await p.search("пример") }
    }

    @Test func cancellationStopsWithoutRetryOrPagination() async throws {
        WikiStub.set(.init(hang: true))
        let p = provider()
        let task = Task { try await p.search("пример") }
        for _ in 0..<200 where WikiStub.requests.isEmpty { try await Task.sleep(for: .milliseconds(5)) }
        try #require(WikiStub.requests.count == 1)
        task.cancel()
        do { _ = try await task.value; Issue.record("Cancelled search succeeded") }
        catch { #expect(error is CancellationError) }
        #expect(WikiStub.requests.count == 1)
    }
}
