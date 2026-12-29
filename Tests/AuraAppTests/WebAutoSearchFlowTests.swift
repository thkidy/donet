import AuraAI
import AuraMemory
import Foundation
import Testing
@testable import AuraApp

@MainActor struct WebAutoSearchFlowTests {
    @MainActor private final class Fixture {
        let dir = URL.temporaryDirectory.appending(path: "WebAuto-\(UUID())", directoryHint: .isDirectory)
        let domain = "WebAuto-\(UUID())"
        let defaults: UserDefaults
        let session: Session
        let web = WebSearchMockProvider()
        let pages = WebPageMockProvider()
        init() throws {
            defaults = try #require(UserDefaults(suiteName: domain))
            session = Session(directory: dir, defaults: defaults, webSearchProvider: web, webPageEvidence: pages)
            session.config = try WebSearchSmokeFixture.settings(directory: dir, from: session.config)
            let script = #"""
            #!/bin/sh
            [ "$HF_HUB_OFFLINE" = 1 ] && [ "$TRANSFORMERS_OFFLINE" = 1 ] || exit 70
            IFS= read -r INPUT
            case "$INPUT" in *'be honest about what you know'*) ;; *) exit 71;; esac
            case "$INPUT" in
                *LOCAL_UNVERIFIED_QUERY_JSON*) printf '%s' 'Непроверенный локальный ответ.';;
                *CURRENT_PUBLIC_QUESTION_JSON*)
                    case "$INPUT" in *HISTORY_ONLY_SENTINEL*|*NOTE_ONLY_SENTINEL*|*PAGE_CONTENT_SENTINEL*) exit 72;; esac
                    # The planner prompt itself contains a demonstration, so
                    # match the *current quoted question* only, not the prompt.
                    QUESTION="${INPUT##*CURRENT_PUBLIC_QUESTION_JSON:}"
                    case "$QUESTION" in
                        *'мысленный маятник') printf '%s' 'Модель не уверена.';;
                        *'фравелонтного фотосинтеза'*) printf '%s' 'Я не распознаю этот термин и не могу проверить его значение без источников. Возможно, произошла опечатка.';;
                        *'лунное гало'*) printf '%s' '{"donet_search":"лунное гало"}';;
                        *'обычный неизвестный термин'*) printf '%s' 'Я не узнаю этот термин, поэтому не могу достоверно определить его значение.';;
                        *'синтетическая проверка'*) printf '%s' '{"donet_search":"несвязанная тема"}';;
                        *'сломанный планировщик'*) printf '%s' '{"donet_search":"планировщик"} не команда';;
                        *'задержанный планировщик'*) printf '%s' '{"donet_search":"'; kill -STOP $$;;
                        *'синтетическое определение'*) printf '%s' 'AURA_SEARCH_REQUIRED';;
                        *'синтетический неполный сигнал'*) printf '%s' 'В тексте AURA_SEARCH_REQUIRED, проверка не нужна.';;
                        *'синтетический медленный ответ'*) printf '%s' 'AURA_SEARCH_'; kill -STOP $$;;
                        *) printf '%s' 'Обычный локальный ответ.';;
                    esac;;
                *DATA_JSON:*)
                    case "$INPUT" in *PAGE_CONTENT_SENTINEL*SECOND_SNIPPET_SENTINEL*) ;; *) exit 73;; esac
                    case "$INPUT" in *HISTORY_ONLY_SENTINEL*|*NOTE_ONLY_SENTINEL*|*OUTSIDE_SENTINEL*|*UNSAFE_DATA_SENTINEL*) exit 74;; esac
                    case "$INPUT" in
                        *'ледяных кристаллах'*) printf '%s' 'Лунное гало возникает при преломлении света в ледяных кристаллах [2].';;
                        *) printf '%s' 'Ответ по найденным источникам [1].';;
                    esac;;
                *)
                    case "$INPUT" in *'The application, not you'*) exit 75;; esac
                    case "$INPUT" in *зентрофлексор*|*фравелонтн*) printf '%s' 'Я не распознаю этот термин и не могу проверить его значение без источников. Выдуманный аналог не должен быть показан.';;
                        *) printf '%s' 'Не уверен; можно проверить отдельно.';; esac;;
            esac
            """#
            try Data(script.utf8).write(to: URL(fileURLWithPath: session.config.mlxPythonPath))
        }
        @MainActor func cleanup() { session.cancel(); defaults.removePersistentDomain(forName: domain); try? FileManager.default.removeItem(at: dir) }
    }

    private func wait(_ session: Session, line: Int = #line, _ predicate: @escaping @MainActor () async -> Bool) async throws {
        let deadline = ContinuousClock.now.advanced(by: .seconds(8))
        while !(await predicate()) && ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(20)) }
        let reached = await predicate()
        try #require(reached, "line=\(line), phase=\(session.phase), generation=\(session.engine.hasActiveGeneration), status=\(session.status), issue=\(session.issue)")
    }
    private func enableAuto(_ f: Fixture) async throws {
        #expect(!f.session.webAutoSearchEnabled)
        f.session.askToEnableWebAutoSearch()
        #expect(!f.session.webAutoSearchEnabled && f.session.approval?.action == "Включить автопоиск")
        #expect(f.session.approval?.details.contains(f.web.previewDestination) == true)
        #expect(f.session.approval?.details.contains("IP") == true)
        #expect(await f.web.queries.isEmpty)
        f.session.confirm()
        #expect(f.session.webAutoSearchEnabled && f.session.approval == nil)
    }

    @Test func defaultOffConsentPrivacyAndCurrentSearchSkipFirstMLX() async throws {
        let f = try Fixture(); defer { f.cleanup() }
        f.session.request = "Найди историю железных дорог"
        f.session.config.mode = .local
        f.session.config.localModel = .mlx
        f.session.submit()
        try await wait(f.session) { !f.session.busy }
        #expect(await f.web.queries.isEmpty)
        #expect(f.session.answer == "Не уверен; можно проверить отдельно.")
        f.session.askToEnableWebAutoSearch()
        f.session.cancel()
        #expect(!f.session.webAutoSearchEnabled)
        try await enableAuto(f)
        f.session.newThread()
        #expect(f.session.webAutoSearchEnabled)
        // Hold the discovery provider: it must start before any MLX generation.
        await f.web.hold()
        f.session.request = "Найди историю железных дорог"
        f.session.submit()
        try await wait(f.session) { await f.web.continuation != nil }
        #expect(!f.session.engine.hasActiveGeneration)
        #expect(f.session.approval == nil && f.session.webAutoTransportPreview?.primary.query == "история железных дорог")
        #expect(await f.web.queries == ["история железных дорог"])
        await f.web.resolve()
        try await wait(f.session) { !f.session.busy }
        #expect(f.session.answer == "Ответ по найденным источникам [1].")
        #expect(f.session.turns.last?.question == "Найди историю железных дорог")
        #expect(f.session.status.contains("Автопоиск"))
        f.session.privateMode = true
        #expect(!f.session.webAutoSearchEnabled && !f.session.webSearchEnabled)
        f.session.askToEnableWebAutoSearch()
        #expect(f.session.approval == nil)
        f.session.request = "Найди историю железных дорог"
        f.session.submit(); try await wait(f.session) { !f.session.busy }
        #expect(await f.web.queries.count == 1)
    }

    @Test func colloquialPriceLookupKeepsOriginalTransportAndTurn() async throws {
        let f = try Fixture(); defer { f.cleanup() }
        try await enableAuto(f)
        let original = "скока щас стоит серебро?"
        await f.web.hold()
        f.session.request = original; f.session.submit()
        try await wait(f.session) { await f.web.continuation != nil }
        #expect(await f.web.queries == [original])
        #expect(f.session.webAutoTransportPreview?.primary.query == original)
        #expect(!f.session.engine.hasActiveGeneration)
        await f.web.resolve()
        try await wait(f.session) { !f.session.busy }
        #expect(f.session.turns.last?.question == original && f.session.issue.isEmpty)
        f.session.request = "чё такое фотосинтез?"
        f.session.submit(); try await wait(f.session) { !f.session.busy }
        #expect(f.session.answer == "Обычный локальный ответ." && f.session.turns.last?.question == "чё такое фотосинтез?")
        #expect(await f.web.queries == [original])
    }

    @Test func ordinaryAnswerAndExactSignalOneSearchNoHistoryLeakOrSecondSignal() async throws {
        let f = try Fixture(); defer { f.cleanup() }
        try await enableAuto(f)
        f.session.turns = [Turn(thread: f.session.thread, question: "HISTORY_ONLY_SENTINEL", answer: "HISTORY_ONLY_SENTINEL", model: "fixture")]
        if let archive = f.session.archive { try await archive.save(Fact("NOTE_ONLY_SENTINEL")) }
        f.session.request = "Что такое фотосинтез?"
        f.session.submit(); try await wait(f.session) { !f.session.busy }
        #expect(f.session.answer == "Обычный локальный ответ.")
        #expect(await f.web.queries.isEmpty)
        f.session.request = "Что такое синтетическое определение?"
        f.session.submit(); try await wait(f.session) { !f.session.busy }
        #expect(await f.web.queries == ["Что такое синтетическое определение?"])
        #expect(await f.pages.urls.count == 1)
        #expect(f.session.answer == "Ответ по найденным источникам [1]." && f.session.webSources.count == 2)
        #expect(f.session.config.mode == .cloud) // opt-in pins route, never mutates preferences
        #expect(!f.session.turns.contains { $0.answer.contains(WebAutoSearchPolicy.signal) })
        f.session.request = "Что такое синтетический неполный сигнал?"
        f.session.submit(); try await wait(f.session) { !f.session.busy }
        #expect(!f.session.answer.contains(WebAutoSearchPolicy.signal))
        #expect(await f.web.queries.count == 1)
        f.session.request = "Что такое AURA_SEARCH_REQUIRED?"
        f.session.submit(); try await wait(f.session) { !f.session.busy }
        #expect(f.session.answer == "Не уверен; можно проверить отдельно.")
        #expect(await f.web.queries.count == 1)
        f.session.turnWebSearchOff()
        f.session.request = "Что такое синтетическое определение?"
        f.session.config.mode = .local
        f.session.submit(); try await wait(f.session) { !f.session.busy }
        #expect(await f.web.queries.count == 1 && !f.session.webAutoSearchEnabled)
    }

    @Test func trustedLocalPlannerRewritesOnlyTheSearchTermsAndUsesOneTransport() async throws {
        let f = try Fixture(); defer { f.cleanup() }
        try await enableAuto(f)
        f.session.turns = [Turn(thread: f.session.thread, question: "HISTORY_ONLY_SENTINEL", answer: "HISTORY_ONLY_SENTINEL", model: "fixture")]
        if let archive = f.session.archive { try await archive.save(Fact("NOTE_ONLY_SENTINEL")) }
        let original = "Ну подскажи, чё вообще такое лунное гало?"
        await f.web.setResults([
            .init(title: "Обзор гало", url: URL(string: "https://example.org/halo")!, snippet: "Справочная статья"),
            .init(title: "Лунное гало", url: URL(string: "https://example.org/lunar-halo")!,
                  snippet: "Фикстура SECOND_SNIPPET_SENTINEL: свет преломляется в ледяных кристаллах."),
        ])
        f.session.request = original; f.session.submit()
        try await wait(f.session) { !f.session.busy }
        #expect(await f.web.queries == ["лунное гало"])
        #expect(f.session.webAutoTransportPreview?.originalQuestion == original)
        #expect(f.session.webAutoTransportPreview?.primary.query == "лунное гало")
        #expect(f.session.webAutoTransportPreview?.refinementNote?.contains("локальной моделью") == true)
        #expect(f.session.turns.last?.question == original && f.session.issue.isEmpty)
        #expect(f.session.answer == "Лунное гало возникает при преломлении света в ледяных кристаллах [2].")
        #expect(f.session.webSources.count == 2 && f.session.webSources.last?.title == "Лунное гало")
        #expect(!f.session.turns.contains(where: { $0.answer.contains("donet_search") }))
        #expect(f.session.config.mode == .cloud)
    }

    @Test func noncanonicalUnknownDefinitionAdmissionUsesOnlyTheOriginalLexicalTopic() async throws {
        let f = try Fixture(); defer { f.cleanup() }
        try await enableAuto(f)
        let original = "чё такое вообще обычный неизвестный термин?"
        f.session.request = original; f.session.submit()
        try await wait(f.session) { !f.session.busy }
        #expect(await f.web.queries == ["обычный неизвестный термин"])
        #expect(f.session.webAutoTransportPreview?.originalQuestion == original)
        #expect(f.session.webAutoTransportPreview?.refinementNote?.contains("Тема выделена локально") == true)
        #expect(f.session.turns.last?.question == original && f.session.issue.isEmpty)
        #expect(f.session.answer == "Ответ по найденным источникам [1].")
        #expect(!(await f.web.queries).contains(where: { $0.contains("Я не узнаю") }))
    }

    @Test func invalidCandidateFallsBackButMalformedOrPartialObjectsNeverTriggerSearch() async throws {
        let f = try Fixture(); defer { f.cleanup() }
        try await enableAuto(f)
        let original = "Что такое синтетическая проверка?"
        f.session.request = original; f.session.submit()
        try await wait(f.session) { !f.session.busy }
        #expect(await f.web.queries == [original])
        #expect(f.session.turns.last?.question == original && f.session.issue.isEmpty)
        #expect(f.session.webAutoTransportPreview?.refinementNote?.contains("локальной моделью") != true)
        f.session.request = "Что такое сломанный планировщик?"; f.session.submit()
        try await wait(f.session) { !f.session.busy }
        #expect(await f.web.queries == [original])
        #expect(f.session.answer.contains("Уточните вопрос") && !f.session.answer.contains("donet_search"))
        f.session.request = "Что такое задержанный планировщик?"; f.session.submit()
        try await wait(f.session) { f.session.engine.hasActiveGeneration }
        try await Task.sleep(for: .milliseconds(60))
        #expect(!f.session.answer.contains("donet_search"))
        f.session.turnWebSearchOff()
        try await wait(f.session) { !f.session.engine.hasActiveGeneration }
        #expect(!f.session.webAutoSearchEnabled && !f.session.busy)
        #expect(await f.web.queries == [original])
        f.session.askToEnableWebAutoSearch()
        #expect(f.session.approval != nil && !f.session.webAutoSearchEnabled)
        f.session.confirm()
        f.session.privateMode = true
        f.session.request = "чё такое вообще лунное гало?"; f.session.submit()
        try await wait(f.session) { !f.session.busy }
        #expect(await f.web.queries == [original])
    }

    @Test func disableMidGenerationStopsSignalAndSearchCancellationDoesNotRetry() async throws {
        let f = try Fixture(); defer { f.cleanup() }
        try await enableAuto(f)
        f.session.request = "Что такое синтетический медленный ответ?"
        f.session.submit()
        try await wait(f.session) { f.session.engine.hasActiveGeneration }
        f.session.turnWebSearchOff()
        try await wait(f.session) { !f.session.engine.hasActiveGeneration }
        #expect(!f.session.webAutoSearchEnabled && !f.session.busy)
        #expect(!f.session.answer.contains(WebAutoSearchPolicy.signal))
        #expect(await f.web.queries.isEmpty)
        try await enableAuto(f)
        await f.web.hold()
        f.session.request = "Найди историю железных дорог"
        f.session.submit(); try await wait(f.session) { await f.web.continuation != nil }
        f.session.turnWebSearchOff()
        await f.web.resolve()
        try await Task.sleep(for: .milliseconds(100))
        #expect(f.session.answer.isEmpty && f.session.webSources.isEmpty && f.session.turns.isEmpty)
        #expect(await f.web.queries.count == 1)
        #expect(await f.pages.urls.isEmpty)
    }

    @Test func choosingOfflineWhileManualSearchIsPendingDropsItsLateReply() async throws {
        let f = try Fixture(); defer { f.cleanup() }
        f.session.selectProcessingMode(.local)
        f.session.chooseManualWebSearch()
        f.session.request = "Что такое лунное гало?"
        let draft = try #require(f.session.manualWebDraft)
        f.session.reportManualWebDraftShown(draft)
        await f.web.hold()
        f.session.submit()
        try await wait(f.session) { await f.web.continuation != nil }
        #expect(f.session.pendingWebOperation && !f.session.webAutoSearchEnabled)
        #expect(f.session.processingRouteLabel == "Интернет + Mac")
        f.session.selectProcessingMode(.local)
        #expect(f.session.processingRouteLabel == "Без сети")
        await f.web.resolve()
        try await Task.sleep(for: .milliseconds(60))
        #expect(!f.session.pendingWebOperation && !f.session.webAutoSearchEnabled && !f.session.webSearchEnabled)
        #expect(!f.session.busy && f.session.approval == nil)
        #expect(f.session.webSources.isEmpty && f.session.answer.isEmpty && f.session.turns.isEmpty)
        #expect(await f.web.queries.count == 1)
        #expect(await f.pages.urls.isEmpty)
    }

    @Test func refinedManualOverrideRecoveryAndExplicitOfflineAnswer() async throws {
        let f = try Fixture(); defer { f.cleanup() }
        let original = "Напиши историю жлезнодорожной промышленности"
        f.session.request = original
        f.session.toggleWebSearch()
        let suggested = try #require(f.session.manualWebDraft)
        #expect(suggested.direct && suggested.preview.primary.query == "история железнодорожной промышленности")
        #expect(suggested.preview.originalQuestion == original)
        f.session.reportManualWebDraftShown(suggested)
        #expect(await f.web.queries.isEmpty)
        f.session.webManualKeepOriginal = true
        let kept = try #require(f.session.manualWebDraft)
        #expect(kept.direct && kept.preview.primary.query == original)
        f.session.reportManualWebDraftShown(kept)
        #expect(await f.web.queries.isEmpty)
        await f.web.setResults([])
        f.session.submit(); try await wait(f.session) { !f.session.busy }
        #expect(f.session.approval == nil && !f.session.webManualKeepOriginal)
        #expect(await f.web.queries == [original])
        #expect(f.session.canEditFailedWebQuery && f.session.canAnswerFailedSearchLocally)
        #expect(f.session.answer.isEmpty && f.session.turns.isEmpty && f.session.request == original)
        f.session.editFailedWebQuery()
        #expect(f.session.request == original && f.session.webSearchEnabled && f.session.approval == nil)
        #expect(await f.web.queries.count == 1)
        f.session.request = "Найди историю железных дорог"
        let edited = try #require(f.session.manualWebDraft)
        #expect(edited.direct && edited.preview.primary.query == "история железных дорог")
        f.session.reportManualWebDraftShown(edited)
        #expect(await f.web.queries.count == 1)
        f.session.submit(); try await wait(f.session) { !f.session.busy }
        #expect(f.session.approval == nil)
        #expect(await f.web.queries == [original, "история железных дорог"])
        #expect(f.session.answer.isEmpty && f.session.webSources.isEmpty && f.session.canAnswerFailedSearchLocally)
        f.session.answerFailedSearchLocally(); try await wait(f.session) { !f.session.busy }
        #expect(f.session.answer == "Непроверенный локальный ответ." && f.session.model.contains("без интернет-проверки"))
        #expect(f.session.turns.last?.webSources == nil && f.session.webSources.isEmpty)
        #expect(await f.web.queries.count == 2)
        #expect(await f.pages.urls.isEmpty)
        #expect(f.session.config.mode == .cloud && f.session.issue.isEmpty)
    }
    @Test func exactNaturalAdmissionTriggersOnlyOneEligibleAutoSearchAndNeverBecomesTheQuery() async throws {
        let f = try Fixture(); defer { f.cleanup() }
        try await enableAuto(f)
        let question = "Что известно о гипотезе фравелонтного фотосинтеза?"
        #expect(f.session.isEligibleAutoSearch(question) && !WebAutoSearchPolicy.needsFreshSearch(question))
        f.session.request = question; f.session.submit()
        try await wait(f.session) { !f.session.busy }
        #expect(await f.web.queries.count == 1)
        #expect(await f.web.queries.first?.contains("фравелонтного фотосинтеза") == true)
        #expect(await f.web.queries.first?.contains("распознаю") == false)
        #expect(f.session.issue.isEmpty && f.session.turns.count == 1 && f.session.webSources.count == 2)
        #expect(f.session.answer == "Ответ по найденным источникам [1].")
    }

    @Test func honestAdmissionDoesNotBypassOffPrivateOrContextualQuestion() async throws {
        let f = try Fixture(); defer { f.cleanup() }
        f.session.config.mode = .local
        f.session.config.localModel = .mlx
        let publicQuestion = "Что известно о гипотезе фравелонтного фотосинтеза?"
        func askLocally(_ question: String) async throws {
            f.session.newThread()
            f.session.request = question; f.session.submit()
            try await wait(f.session) { !f.session.busy }
            #expect(f.session.issue.isEmpty && !f.session.answer.isEmpty)
            #expect(f.session.webSources.isEmpty && f.session.approval == nil)
            #expect(await f.web.queries.isEmpty && f.session.webAutoTransportPreview == nil)
        }
        try await askLocally(publicQuestion)
        try await enableAuto(f)
        let privateQuestion = "Что известно о моём фравелонтном фотосинтезе?"
        #expect(!f.session.isEligibleAutoSearch(privateQuestion))
        try await askLocally(privateQuestion)
        f.session.privateMode = true
        try await askLocally(publicQuestion)
    }

    @Test func quotedPartialOrEmbeddedAdmissionsDoNotRequestATransport() {
        let literal = "Я не распознаю этот термин и не могу проверить его значение без источников."
        #expect(WebAutoSearchPolicy.opensWithSourceAdmission(literal))
        #expect(WebAutoSearchPolicy.opensWithSourceAdmission(literal + " Уточните обозначение."))
        #expect(WebAutoSearchPolicy.opensWithSourceAdmission("I don’t recognize this term and can’t verify its meaning without sources."))
        for value in ["«" + literal + "»", "Пример: " + literal, "Не уверен.", "Я не распознаю этот термин.",
                      String(literal.dropLast()), literal + "A", literal + " " + WebAutoSearchPolicy.signal,
                      "```" + literal + "```"] {
            #expect(!WebAutoSearchPolicy.opensWithSourceAdmission(value))
        }
    }

    @Test func explicitUnknownDefinitionNeverDisplaysOrSavesTheSpeculativeTail() async throws {
        let f = try Fixture(); defer { f.cleanup() }
        f.session.config.mode = .local
        f.session.config.localModel = .mlx
        let question = "Что означает зентрофлексор в лингвистике?"
        #expect(WebAutoSearchPolicy.guardsDefinition(question))
        #expect(WebAutoSearchPolicy.unknownReplyState("Я не распознаю") == .pending)
        #expect(WebAutoSearchPolicy.unknownReplyState("Я не распознаю этот термин и не могу проверить его значение без источников. Непроверенная выдумка.") == .declared)
        #expect(WebAutoSearchPolicy.unknownReplyState("Фотосинтез — процесс") == .ordinary)
        #expect(WebAutoSearchPolicy.unknownReplyState("Я не знаю, но могу объяснить") == .ordinary)
        f.session.request = question
        f.session.submit(); try await wait(f.session) { !f.session.busy }
        #expect(f.session.answer == WebAutoSearchPolicy.guardedUnknownAnswer(question: question))
        #expect(!f.session.answer.contains("Выдуманный аналог") && f.session.issue.isEmpty)
        #expect(f.session.turns.last?.answer == f.session.answer)
        #expect(await f.web.queries.isEmpty)
    }

}
