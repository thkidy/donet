import AuraAI
import AuraMemory
import Foundation
import Testing
@testable import AuraApp

@MainActor struct WebDiscoveryResilienceTests {
    private static let raw = "а история глобального железнодорожного транспорта? не только России"
    private static let primary = "история глобального железнодорожного транспорта"
    private static let wiki = "история железнодорожного транспорта"

    @Test func rewriteUsesOnlyTheSelfContainedPublicTopicAndPreservesTheScope() {
        let proposal = WebQueryRefinement.refine(Self.raw, candidates: { _ in nil })
        #expect(proposal.original == Self.raw && proposal.primaryQuery == Self.primary)
        #expect(WebDiscovery.encyclopediaTopic(proposal.primaryQuery, originalQuestion: Self.raw) == Self.wiki)
        // No blanket scope-dropping: a bare phrase is not enough to broaden
        // a second service's search, and "не только" need not mean geography.
        #expect(WebDiscovery.encyclopediaTopic(Self.primary) == Self.primary)
        for input in ["а ещё?", "а её история?", "а история глобального транспорта? не только судов",
                      "а история глобального транспорта? не только в России, но и в Японии",
                      "история «Глобального транспорта»? не только России"] {
            #expect(WebDiscovery.scopedHistory(input) == nil)
        }
        let narrower = WebQueryRefinement.refine("а история железных дорог только России?", candidates: { _ in nil })
        #expect(narrower.primaryQuery == "история железных дорог только России")
        #expect(WebDiscovery.encyclopediaTopic(narrower.primaryQuery, originalQuestion: narrower.original) == narrower.primaryQuery)
        let list = WebQueryRefinement.refine("какие еще есть мировые железные дороги?", candidates: { _ in nil })
        #expect(list.primaryQuery == "мировые железные дороги")
        #expect(WebQueryRefinement.refine("какие ещё есть?", candidates: { _ in nil }).primaryQuery == "какие ещё есть?")
    }

    @Test func noDuplicateReplayAndAnIndependentSourceSurvivesAllTransportFailures() async throws {
        for failure in [WebSearchError.nonJSONResponse, .invalidResponse, .malformedJSON, .httpStatus(503), .httpStatus(403), .offline, .rateLimited, .timedOut] {
            let web = WebSearchMockProvider()
            await web.setFailure(failure)
            let wiki = WikipediaSupplementMock()
            let answer = try await WebDiscovery.gather(query: Self.primary, primary: web, supplemental: wiki, approvedTopic: Self.wiki)
            #expect(answer.sources.count == 1 && answer.sources.first?.provider == wiki.displayName)
            #expect(answer.reports.map(\.outcome) == [.failed(failure), .found(1)])
            #expect(await web.queries == [Self.primary])
            #expect(await wiki.queries == [Self.wiki])
        }
    }

    @Test func degradedAndEmptyAreDistinctAndBothProviderStatusesSurvive() async throws {
        for (webError, wikiError) in [
            (Optional(WebSearchError.nonJSONResponse), Optional(WebSearchError.rateLimited)),
            (.malformedJSON, .timedOut), (.invalidResponse, nil), (nil, .httpStatus(502))
        ] {
            let web = WebSearchMockProvider(), wiki = WikipediaSupplementMock(results: [], failure: wikiError)
            await web.setResults([])
            await web.setFailure(webError)
            do {
                _ = try await WebDiscovery.gather(query: Self.primary, primary: web, supplemental: wiki, approvedTopic: Self.wiki)
                Issue.record("A failed provider is not a successful empty search")
            } catch let error as WebDiscoveryFailure {
                let statuses = error.reports
                #expect(statuses.map(\.name) == [web.displayName, wiki.displayName])
                #expect(statuses.map(\.outcome) == [webError.map(WebProviderReport.Outcome.failed) ?? .empty,
                                                    wikiError.map(WebProviderReport.Outcome.failed) ?? .empty])
                #expect(error.localizedDescription.contains(wiki.displayName) && error.localizedDescription.contains(web.displayName))
                #expect(!error.localizedDescription.contains(Self.primary))
            }
            #expect(await web.queries == [Self.primary])
            #expect(await wiki.queries == [Self.wiki])
        }
        let web = WebSearchMockProvider(), wiki = WikipediaSupplementMock(results: [])
        await web.setResults([])
        do {
            _ = try await WebDiscovery.gather(query: Self.primary, primary: web, supplemental: wiki)
            Issue.record("No invented sources")
        } catch WebSearchFlowError.empty {}
        #expect(await web.queries.count == 1)
        #expect(await wiki.queries.count == 1)
    }

    @Test func sharedDeadlineIsTimeoutNotEmptyAndDoesNotLoseTheOtherProviderStatus() async throws {
        let web = WebSearchMockProvider(), wiki = WikipediaSupplementMock(delay: .seconds(3))
        await web.setResults([])
        do {
            _ = try await WebDiscovery.gather(query: Self.primary, primary: web, supplemental: wiki, deadline: .milliseconds(150))
            Issue.record("Missing deadline was misclassified")
        } catch let failure as WebDiscoveryFailure {
            #expect(failure.reports.map(\.outcome) == [.empty, .failed(.timedOut)])
        }
        #expect(await web.queries.count == 1)
        #expect(await wiki.queries.count == 1)
    }

    @Test func oneWikiHitDoesNotDiscardUnusedSlotsOrAllowDuplicateFragments() async throws {
        func row(_ url: String, _ title: String) -> WebSearchResult {
            .init(title: title, url: URL(string: url)!, snippet: "Публичный фрагмент")
        }
        let shared = "https://ru.wikipedia.org/wiki/Rail"
        let web = WebSearchMockProvider()
        await web.setResults([row(shared + "#history", "Та же статья")] +
            (1...4).map { row("https://example.org/rail/\($0)", "Статья \($0)") })
        let wiki = WikipediaSupplementMock(results: [row(shared, "История железных дорог")])
        let batch = try await WebDiscovery.gather(query: Self.primary, primary: web, supplemental: wiki)
        #expect(batch.sources.count == 5 && batch.notice.isEmpty)
        #expect(batch.sources.map(\.provider) == [wiki.displayName] + Array(repeating: web.displayName, count: 4))
        #expect(batch.sources.first?.result.url.fragment == nil)
        #expect(await web.queries.count == 1)
        #expect(await wiki.queries.count == 1)
    }

    @Test func chatEntryShowsExactQueriesAndErrorKeepsBothStatusesAndRecovery() async throws {
        let dir = URL.temporaryDirectory.appending(path: "DonetScopedSearch-\(UUID())", directoryHint: .isDirectory)
        let domain = "DonetSearch-\(UUID())", defaults = try #require(UserDefaults(suiteName: domain))
        let web = WebSearchMockProvider(), wiki = WikipediaSupplementMock(failure: .rateLimited), pages = WebPageMockProvider()
        await web.setFailure(.nonJSONResponse)
        let s = Session(directory: dir, defaults: defaults, webSearchProvider: web, supplementalSearchProvider: wiki, webPageEvidence: pages)
        defer { s.cancel(); defaults.removePersistentDomain(forName: domain); try? FileManager.default.removeItem(at: dir) }
        s.config = try WebSearchSmokeFixture.settings(directory: dir, from: s.config)
        s.turns = [Turn(thread: s.thread, question: "MOCK_HISTORY_NOT_FOR_NETWORK", answer: "MOCK_PRIVATE_TRAIL", model: "Test")]
        s.request = Self.raw
        s.toggleWebSearch()
        let draft = try #require(s.manualWebDraft)
        let preview = draft.preview
        s.reportManualWebDraftShown(draft)
        func wait(_ condition: () -> Bool) async throws {
            let deadline = ContinuousClock.now.advanced(by: .seconds(8))
            while !condition() && ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(20)) }
            try #require(condition())
        }
        #expect(preview.originalQuestion == Self.raw && preview.primary.query == Self.primary && preview.supplemental?.query == Self.wiki)
        #expect(await web.queries.isEmpty)
        #expect(await wiki.queries.isEmpty)
        s.submit()
        // The scoped follow-up may still take the conservative review path.
        // In either route only the two previewed strings may be transported.
        if !draft.direct {
            try await wait { s.approval != nil }
            #expect(s.approval?.webSearchPreview == preview)
            #expect(await web.queries.isEmpty)
            #expect(await wiki.queries.isEmpty)
            s.confirm()
        }
        try await wait { !s.busy }
        #expect(s.approval == nil)
        #expect(s.issue.contains(web.displayName) && s.issue.contains("JSON") && s.issue.contains(wiki.displayName) && s.issue.contains("лимит"))
        #expect(s.question == Self.raw && s.request == Self.raw && s.webSources.isEmpty && s.answer.isEmpty)
        #expect(s.canEditFailedWebQuery && s.canAnswerFailedSearchLocally)
        #expect(await pages.urls.isEmpty)
        #expect(await web.queries == [Self.primary])
        #expect(await wiki.queries == [Self.wiki])
        s.editFailedWebQuery()
        #expect(s.request == Self.raw && s.webSearchEnabled && s.approval == nil && s.issue.isEmpty)
        #expect(await web.queries.count == 1)
        #expect(await wiki.queries.count == 1)
    }

    /// Off by default. Explicit neutral developer probe: no user query,
    /// personal history, local inference, page reads, log bodies or retries.
    @Test(.enabled(if: ProcessInfo.processInfo.environment["DONET_LIVE_NEUTRAL_DISCOVERY"] == "1"))
    func liveNeutralRailHistoryOncePerApprovedService() async throws {
        let proposal = WebQueryRefinement.refine(Self.raw)
        let primary = proposal.primaryQuery, topic = WebDiscovery.encyclopediaTopic(primary, originalQuestion: Self.raw)
        #expect(primary == Self.primary && topic == Self.wiki)
        let start = ContinuousClock.now
        let batch = try await WebDiscovery.gather(query: primary, primary: PublicWebSearchProvider(),
                                                  supplemental: WikipediaSearchProvider(), approvedTopic: topic)
        let rail = batch.sources.filter { $0.result.title.localizedCaseInsensitiveContains("железнодорож") ||
            $0.result.title.localizedCaseInsensitiveContains("железн") }
        print("Neutral rail discovery:", ContinuousClock.now - start, batch.reports, "related titles:", rail.count,
              "of", batch.sources.count, "exact Wiki overview:", batch.sources.contains { $0.result.title.lowercased() == Self.wiki })
        #expect(!batch.sources.isEmpty)
        #expect(!rail.isEmpty)
    }
}
