import AuraAI
import AuraMemory
import Foundation
import Testing
@testable import AuraApp

@MainActor struct WebSearchFlowTests {
    private func wait(_ predicate: @escaping @MainActor () async -> Bool) async throws {
        let deadline = ContinuousClock.now.advanced(by: .seconds(8))
        while !(await predicate()) && ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(20)) }
        let reached = await predicate()
        try #require(reached)
    }

    @Test func explicitQueryPreviewAndGenerationStayIsolatedAndPersistOnlyLinks() async throws {
        let folder = URL.temporaryDirectory.appending(path: "WebFlow-\(UUID())", directoryHint: .isDirectory)
        let domain = "WebFlow-\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: domain))
        defer { defaults.removePersistentDomain(forName: domain); try? FileManager.default.removeItem(at: folder) }
        let mock = WebSearchMockProvider(), pages = WebPageMockProvider()
        let session = Session(directory: folder, defaults: defaults, webSearchProvider: mock, webPageEvidence: pages)
        session.config = try WebSearchSmokeFixture.settings(directory: folder, from: session.config)
        let archived = try #require(session.archive)
        session.turns = [Turn(thread: session.thread, question: "HISTORY_ONLY_SENTINEL", answer: "Earlier answer", model: "Test")]
        try await archived.save(Fact("NOTE_ONLY_SENTINEL"))
        #expect(!session.webSearchEnabled)
        let publicQuery = "Что такое фотосинтез?"
        session.request = "  " + publicQuery + "  "
        session.toggleWebSearch()
        let draft = try #require(session.manualWebDraft)
        #expect(draft.direct && draft.preview.primary.query == publicQuery)
        #expect(draft.preview.primary.endpoint == mock.previewDestination)
        #expect(!draft.preview.fullDetails.contains("HISTORY_ONLY_SENTINEL") && !draft.preview.fullDetails.contains("NOTE_ONLY_SENTINEL"))
        session.reportManualWebDraftShown(draft)
        #expect(session.approval == nil && session.webSearchEnabled && session.answer.isEmpty)
        #expect(await mock.queries.isEmpty)
        #expect(await pages.urls.isEmpty)
        session.submit()
        try await wait { !session.busy }
        #expect(session.approval == nil && !session.webSearchEnabled)
        #expect(await mock.queries == [publicQuery])
        #expect(await pages.urls == [[WebSearchMockProvider.fixtures[0].url, WebSearchMockProvider.fixtures[1].url]])
        #expect(session.issue.isEmpty && session.model.contains("MLX") && session.answer == WebSearchSmokeFixture.expected)
        #expect(session.config.mode == .cloud && session.config.localModel == .apple)
        #expect(session.webSources.count == 2)
        #expect(session.webSources.first?.evidence == .pageExcerpt && session.webSources.last?.evidence == .searchSnippet)
        let history = try await archived.history(thread: session.thread)
        let stored = try #require(history.first)
        #expect(stored.webSources == session.webSources)
        let export = try String(decoding: await archived.export(), as: UTF8.self)
        #expect(export.contains("docs.python.org"))
        #expect(!export.contains("PAGE_CONTENT_SENTINEL") && !export.contains("SEARCH_SNIPPET_SENTINEL"))
        // Switching threads restores references but never the web opt-in.
        await session.select(stored)
        #expect(!session.webSearchEnabled && session.webSources.isEmpty && session.turns.first?.webSources == stored.webSources)
        session.request = "который час"
        session.submit()
        try await wait { !session.busy }
        #expect(await mock.queries == [publicQuery])
        #expect(session.issue.isEmpty && !session.answer.isEmpty)
    }

    @Test func privatePathAttachmentAndCancellationNeverSend() async throws {
        let folder = URL.temporaryDirectory.appending(path: "WebBlocked-\(UUID())", directoryHint: .isDirectory)
        let domain = "WebBlocked-\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: domain))
        defer { defaults.removePersistentDomain(forName: domain); try? FileManager.default.removeItem(at: folder) }
        let mock = WebSearchMockProvider()
        let session = Session(directory: folder, defaults: defaults, webSearchProvider: mock, webPageEvidence: WebPageMockProvider())
        session.config = try WebSearchSmokeFixture.settings(directory: folder, from: session.config)
        session.privateMode = true
        session.toggleWebSearch()
        #expect(!session.webSearchEnabled)
        session.webSearchEnabled = true
        session.request = "public question"
        session.submit()
        #expect(!session.issue.isEmpty && !session.webSearchEnabled)
        session.privateMode = false
        for query in ["/Users/example/Desktop/private.png", "explain ~/Documents/note", "password: secret", "public%20/Users/example/x", "line\nsecond", "Не ищи в интернете. Что такое фотосинтез?"] {
            session.request = query
            session.toggleWebSearch()
            session.submit()
            #expect(!session.issue.isEmpty && !session.webSearchEnabled && session.request == query)
        }
        session.request = "public question"
        session.toggleWebSearch()
        session.image = Data([1,2,3])
        session.submit()
        #expect(!session.issue.isEmpty && session.image == Data([1,2,3]) && !session.webSearchEnabled)
        session.image = nil
        session.request = "Что такое фотосинтез?"
        session.toggleWebSearch()
        let draft = try #require(session.manualWebDraft)
        session.reportManualWebDraftShown(draft)
        session.cancel() // Choosing the mode, or seeing it, is not a send.
        #expect(session.approval == nil && session.request == "Что такое фотосинтез?" && !session.webSearchEnabled)
        #expect(await mock.queries.isEmpty)
    }

    @Test func noResultsFailureAndLateCancelledResponseNeverInventAnswer() async throws {
        let folder = URL.temporaryDirectory.appending(path: "WebEmpty-\(UUID())", directoryHint: .isDirectory)
        let domain = "WebEmpty-\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: domain))
        defer { defaults.removePersistentDomain(forName: domain); try? FileManager.default.removeItem(at: folder) }
        let mock = WebSearchMockProvider(), pages = WebPageMockProvider()
        let session = Session(directory: folder, defaults: defaults, webSearchProvider: mock, webPageEvidence: pages)
        session.config = try WebSearchSmokeFixture.settings(directory: folder, from: session.config)
        await mock.setResults([])
        let first = "Что такое диффузия?", second = "Что такое фотосинтез?"
        session.request = first
        session.toggleWebSearch()
        #expect(await mock.queries.isEmpty)
        session.submit()
        try await wait { !session.busy }
        #expect(session.answer.isEmpty && session.webSources.isEmpty && !session.issue.isEmpty && session.turns.isEmpty)
        #expect(await pages.urls.isEmpty)
        #expect(!session.webSearchEnabled && session.approval == nil)
        #expect(await mock.queries == [first])
        await mock.setResults(WebSearchMockProvider.fixtures)
        await mock.hold()
        session.request = second
        session.toggleWebSearch(); session.submit()
        try await wait { await mock.continuation != nil }
        #expect(session.approval == nil)
        session.cancel()
        await mock.resolve()
        try await Task.sleep(for: .milliseconds(100))
        #expect(session.answer.isEmpty && session.webSources.isEmpty && session.turns.isEmpty)
        #expect(session.request == second)
        #expect(await mock.queries == [first, second])
        #expect(await pages.urls.isEmpty)
    }
}

extension WebSearchFlowTests {
    @Test func russianSupplementRequiresBothExplicitRecipientsAndKeepsSourceIdentity() async throws {
        let folder = URL.temporaryDirectory.appending(path: "WebWiki-\(UUID())", directoryHint: .isDirectory)
        let domain = "WebWiki-\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: domain))
        defer { defaults.removePersistentDomain(forName: domain); try? FileManager.default.removeItem(at: folder) }
        let web = WebSearchMockProvider(), wiki = WikipediaSupplementMock()
        let session = Session(directory: folder, defaults: defaults, webSearchProvider: web,
                              supplementalSearchProvider: wiki, webPageEvidence: WebPageMockProvider())
        session.config = try WebSearchSmokeFixture.settings(directory: folder, from: session.config)
        let query = "Что такое Swift"
        session.request = query
        session.toggleWebSearch()
        let draft = try #require(session.manualWebDraft)
        #expect(draft.direct && draft.preview.primary.query == query && draft.preview.supplemental?.query == "Swift")
        #expect(draft.preview.recipients.map(\.endpoint) == [web.previewDestination, wiki.previewDestination])
        session.reportManualWebDraftShown(draft)
        #expect(await web.queries.isEmpty)
        #expect(await wiki.queries.isEmpty)
        session.submit()
        try await wait { !session.busy }
        #expect(session.approval == nil)
        #expect(await web.queries == [query])
        #expect(await wiki.queries == ["Swift"])
        #expect(session.issue.isEmpty && session.answer == WebSearchSmokeFixture.expected)
        #expect(session.webSources.first?.provider == wiki.displayName)
        #expect(session.webSources.contains { $0.provider == web.displayName })
        let archived = try await session.archive?.history(thread: session.thread).first
        #expect(archived?.webSources == session.webSources)
        #expect(!WebDiscovery.shouldSupplement("Сегодня какие новости?"))
        #expect(!WebDiscovery.shouldSupplement("Swift language documentation"))
        #expect(!WebDiscovery.shouldSupplement("Который час"))
    }

    @Test func encyclopediaTopicPreservesEntitiesAndOriginalQuestion() throws {
        #expect(WebDiscovery.encyclopediaTopic("Почему происходит лунное затмение?") == "лунное затмение")
        #expect(WebDiscovery.encyclopediaTopic("Что такое C++?") == "C++")
        #expect(WebDiscovery.encyclopediaTopic("Как устроена «Солнечная система»?") == "«Солнечная система»")
        #expect(WebDiscovery.encyclopediaTopic("Документация Swift") == "Документация Swift")
        #expect(WebDiscovery.encyclopediaTopic("Почему Луна светится ночью?") == "Почему Луна светится ночью?")
        #expect(WebDiscovery.encyclopediaTopic("Что такое?") == "Что такое?")
        #expect(WebDiscovery.encyclopediaTopic("Что такое Swift и Rust?") == "Swift и Rust")
        #expect(WebDiscovery.encyclopediaTopic("Найди в интернете историю железных дорог") == "историю железных дорог")
        #expect(WebDiscovery.encyclopediaTopic("Поищи в интернете C++") == "C++")
    }

    @Test func supplementalQuotaAndQuickFallbackDoNotBlockUsefulSources() async throws {
        let web = WebSearchMockProvider()
        let wikiURLs: [WebSearchResult] = (1...5).map { i in
            .init(title: "Swift справка \(i)", url: URL(string: "https://ru.wikipedia.org/wiki/Swift_\(i)")!, snippet: "Справочное описание Swift")
        }
        let wiki = WikipediaSupplementMock(results: wikiURLs)
        let mixed = try await WebDiscovery.gather(query: "Что такое Swift", primary: web, supplemental: wiki)
        #expect(mixed.sources.count == 5)
        #expect(mixed.sources.prefix(3).allSatisfy { $0.provider == wiki.displayName })
        #expect(mixed.sources.suffix(2).allSatisfy { $0.provider == web.displayName })
        #expect(mixed.notice.isEmpty)

        let unavailable = WikipediaSupplementMock(failure: .rateLimited)
        let webOnly = try await WebDiscovery.gather(query: "Что такое Swift", primary: web, supplemental: unavailable)
        #expect(webOnly.sources.count == 2 && webOnly.sources.allSatisfy { $0.provider == web.displayName })
        #expect(webOnly.notice.contains(unavailable.displayName))

        let delayed = WikipediaSupplementMock(delay: .seconds(5))
        let started = ContinuousClock.now
        let timed = try await WebDiscovery.gather(query: "Что такое Swift", primary: web, supplemental: delayed, deadline: .milliseconds(80))
        #expect(timed.sources.count == 2 && timed.notice.contains("истёк"))
        #expect(ContinuousClock.now - started < .seconds(1))
    }
}

extension WebSearchFlowTests {
    @MainActor private struct ManualFixture {
        let dir = URL.temporaryDirectory.appending(path: "DonetManualSend-\(UUID())", directoryHint: .isDirectory)
        let domain = "DonetManualSend-\(UUID())"
        let web = WebSearchMockProvider(), wiki = WikipediaSupplementMock(results: []), pages = WebPageMockProvider()
        let defaults: UserDefaults
        let session: Session
        init() throws {
            defaults = try #require(UserDefaults(suiteName: domain))
            session = Session(directory: dir, defaults: defaults, webSearchProvider: web,
                              supplementalSearchProvider: wiki, webPageEvidence: pages)
            session.config = try WebSearchSmokeFixture.settings(directory: dir, from: session.config)
        }
        func cleanup() {
            session.cancel()
            defaults.removePersistentDomain(forName: domain)
            try? FileManager.default.removeItem(at: dir)
        }
    }

    @Test func noRenderOrStaleRenderCannotTransmitAnUnseenRefinement() async throws {
        for stale in [false, true] {
            let f = try ManualFixture(); defer { f.cleanup() }
            let original = "Найди историю железных дорог"
            await f.web.setResults([])
            f.session.request = stale ? "Что такое Swift" : original
            f.session.chooseManualWebSearch()
            if stale {
                let previous = try #require(f.session.manualWebDraft)
                f.session.reportManualWebDraftShown(previous)
                f.session.request = original
                // A stale SwiftUI callback after the edit must not authorize a new refinement.
                f.session.reportManualWebDraftShown(previous)
            }
            let current = try #require(f.session.manualWebDraft)
            #expect(current.direct && current.preview.primary.query == "история железных дорог")
            #expect(current.preview.supplemental?.query == "история железных дорог")
            #expect(f.session.approval == nil && !f.session.webAutoSearchEnabled)
            #expect(await f.web.queries.isEmpty)
            #expect(await f.wiki.queries.isEmpty)
            f.session.submit()
            f.session.submit() // No dispatch twice during the preflight or search.
            try await wait { !f.session.busy }
            #expect(f.session.approval == nil && !f.session.webSearchEnabled && !f.session.issue.isEmpty)
            #expect(await f.web.queries == [original])
            #expect(await f.wiki.queries == [original])
            #expect(await f.pages.urls.isEmpty)
        }
    }

    @Test func ambiguousManualQueryStillRequiresAnIndependentDecision() async throws {
        let f = try ManualFixture(); defer { f.cleanup() }
        let original = "Кто такой Николай Примеров?" // synthetic name; mocks only
        await f.web.setResults([])
        f.session.request = original
        f.session.chooseManualWebSearch()
        let draft = try #require(f.session.manualWebDraft)
        #expect(!draft.direct)
        f.session.reportManualWebDraftShown(draft)
        f.session.submit()
        try await wait { f.session.approval?.webSearchPreview != nil }
        #expect(f.session.approval?.webSearchPreview == draft.preview)
        #expect(await f.web.queries.isEmpty)
        #expect(await f.wiki.queries.isEmpty)
        f.session.cancel()
        #expect(f.session.request == original && !f.session.webSearchEnabled && f.session.approval == nil)
        #expect(await f.web.queries.isEmpty)
        f.session.chooseManualWebSearch()
        f.session.submit()
        try await wait { f.session.approval?.webSearchPreview != nil }
        let reviewed = try #require(f.session.approval?.webSearchPreview)
        #expect(await f.web.queries.isEmpty)
        f.session.confirm()
        try await wait { !f.session.busy }
        #expect(await f.web.queries == [reviewed.primary.query])
        let extra = reviewed.supplemental.map { [$0.query] } ?? []
        #expect(await f.wiki.queries == extra)
        #expect(await f.pages.urls.isEmpty)
        #expect(f.session.answer.isEmpty && f.session.webSources.isEmpty && !f.session.webAutoSearchEnabled)
    }

    @Test func preparedManualDraftIsNotPermissionAfterPrivacySwitch() async throws {
        let f = try ManualFixture(); defer { f.cleanup() }
        f.session.request = "Что такое Swift"
        f.session.chooseManualWebSearch()
        let shown = try #require(f.session.manualWebDraft)
        f.session.reportManualWebDraftShown(shown)
        f.session.privateMode = true
        #expect(f.session.manualWebDraft == nil)
        f.session.reportManualWebDraftShown(shown)
        #expect(!f.session.webSearchEnabled && !f.session.webAutoSearchEnabled)
        // Re-asserting the pre-switch draft/flag mimics a stale click in another window.
        f.session.request = "Что такое Swift"
        f.session.webSearchEnabled = true
        f.session.submit()
        #expect(f.session.approval == nil && !f.session.busy && !f.session.issue.isEmpty)
        #expect(await f.web.queries.isEmpty)
        #expect(await f.wiki.queries.isEmpty)
        #expect(await f.pages.urls.isEmpty)
    }
}
