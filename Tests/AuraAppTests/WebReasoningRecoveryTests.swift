import AuraAI
import Foundation
import Testing
@testable import AuraApp

@MainActor struct WebReasoningRecoveryTests {
    private func wait(_ session: Session, _ predicate: @escaping @MainActor () -> Bool) async throws {
        let deadline = ContinuousClock.now.advanced(by: .seconds(8))
        while !predicate() && ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(20)) }
        try #require(predicate(), "Mock web flow did not settle: phase=\(session.phase) active=\(session.engine.hasActiveGeneration), status=\(session.status), error=\(session.issue)")
    }

    @MainActor private struct Fixture {
        let folder = URL.temporaryDirectory.appending(path: "WebReasoning-\(UUID())", directoryHint: .isDirectory)
        let domain = "WebReasoning-\(UUID())"
        let web = WebSearchMockProvider()
        let pages = WebPageMockProvider()
        let defaults: UserDefaults
        let session: Session
        init(reasoning: Bool, on: String, off: String) throws {
            defaults = try #require(UserDefaults(suiteName: domain))
            session = Session(directory: folder, defaults: defaults, webSearchProvider: web, webPageEvidence: pages)
            var config = try WebSearchSmokeFixture.settings(directory: folder, from: session.config)
            config.reasoning = reasoning
            config.maxOutputTokens = 32
            session.config = config
            // Sandbox forbids writes/network: validate the precise payload without
            // external counters. Only synthetic fixtures can reach this process.
            let script = #"""
            #!/bin/sh
            [ "$HF_HUB_OFFLINE" = 1 ] && [ "$TRANSFORMERS_OFFLINE" = 1 ] || exit 70
            IFS= read -r INPUT
            case "$INPUT" in *PAGE_CONTENT_SENTINEL*SECOND_SNIPPET_SENTINEL*) ;; *) exit 71;; esac
            case "$INPUT" in *OUTSIDE_SENTINEL*|*UNSAFE_DATA_SENTINEL*) exit 72;; esac
            case "$INPUT" in
                *'"reasoning":true'*)
                    case "$INPUT" in *'"thinking_budget":64'*) ;; *) exit 73;; esac
                    case "$INPUT" in *'"max_tokens":192'*) ;; *) exit 74;; esac
            """# + "\n" + on + "\n;;\n" + #"""
                *'"reasoning":false'*)
                    case "$INPUT" in *'"thinking_budget"'*) exit 75;; esac
            """# + "\n" + off + "\n;;\n*) exit 76;;\nesac\n"
            try Data(script.utf8).write(to: URL(fileURLWithPath: config.mlxPythonPath))
        }
        func cleanup() { session.cancel(); defaults.removePersistentDomain(forName: domain); try? FileManager.default.removeItem(at: folder) }
    }

    private func start(_ f: Fixture, question: String = "Что такое фотосинтез?") async throws {
        f.session.request = question
        f.session.toggleWebSearch()
        let draft = try #require(f.session.manualWebDraft)
        #expect(draft.direct && f.session.approval == nil)
        f.session.reportManualWebDraftShown(draft)
        #expect(await f.web.queries.isEmpty)
        f.session.submit()
    }

    @Test func reasoningExhaustionRetriesLocallyOnceUsingSameSearchAndPreservesPreference() async throws {
        let f = try Fixture(reasoning: true,
            on: "printf '%s' '<think>hidden work without final output'",
            off: "printf '%s' 'Справочных данных недостаточно для полного ответа [1].'")
        defer { f.cleanup() }
        let previous = f.session.config
        try await start(f)
        try await wait(f.session) { !f.session.busy }
        #expect(f.session.issue.isEmpty)
        #expect(f.session.answer == "Справочных данных недостаточно для полного ответа [1].")
        #expect(f.session.status.contains("без рассуждений (повтор)"))
        #expect(f.session.model.contains("повтор без рассуждений"))
        #expect(f.session.config == previous && Session.settings(f.defaults) == previous)
        #expect(await f.web.queries == ["Что такое фотосинтез?"])
        #expect(await f.pages.urls.count == 1)
        #expect(f.session.webSources.count == 2)
        let turn = try #require(f.session.turns.last)
        #expect(turn.model.contains("повтор без рассуждений"))
        #expect(turn.webSources == f.session.webSources)
    }

    @Test func successfulBoundedReasoningOrOrdinaryModeNeverNeedsRetry() async throws {
        for enabled in [true, false] {
            let f = try Fixture(reasoning: enabled,
                on: "printf '%s' '</think>Ответ по источнику [1].'",
                off: "printf '%s' 'Краткий ответ [2].'")
            defer { f.cleanup() }
            try await start(f)
            try await wait(f.session) { !f.session.busy }
            #expect(f.session.answer == (enabled ? "Ответ по источнику [1]." : "Краткий ответ [2]."))
            #expect(f.session.issue.isEmpty && !f.session.model.contains("повтор"))
            #expect(f.session.config.reasoning == enabled)
            #expect(await f.web.queries.count == 1)
            #expect(await f.pages.urls.count == 1)
        }
    }

    @Test func failedRetryAndUnrelatedContextErrorKeepLinksWithoutInventingAnswer() async throws {
        for contextFailure in [false, true] {
            let f = try Fixture(reasoning: true,
                on: contextFailure ? "exit 4" : "printf '%s' 'hidden unfinished reasoning'",
                off: contextFailure ? "printf '%s' 'unexpected retry [1].'" : "exit 2")
            defer { f.cleanup() }
            try await start(f)
            try await wait(f.session) { !f.session.busy }
            #expect(f.session.answer.isEmpty && !f.session.issue.isEmpty)
            #expect(f.session.webSources.count == 2 && f.session.turns.isEmpty)
            #expect(await f.web.queries.count == 1)
            #expect(await f.pages.urls.count == 1)
            if contextFailure {
                #expect(f.session.issue.contains("8192") && !f.session.model.contains("повтор"))
            } else {
                #expect(f.session.model.contains("повтор без рассуждений"))
            }
        }
    }

    @Test func cancellationDuringHiddenReasoningCannotStartFallback() async throws {
        let f = try Fixture(reasoning: true, on: "printf '%s' 'hidden'; kill -STOP $$",
                            off: "printf '%s' 'unexpected retry [1].'")
        defer { f.cleanup() }
        try await start(f)
        try await wait(f.session) { f.session.engine.hasActiveGeneration && f.session.status.contains("рассуждает") }
        f.session.cancel()
        try await wait(f.session) { !f.session.engine.hasActiveGeneration }
        #expect(f.session.answer.isEmpty && f.session.webSources.isEmpty && f.session.turns.isEmpty)
        #expect(f.session.config.reasoning == true)
        #expect(await f.web.queries.count == 1)
        #expect(await f.pages.urls.count == 1)
    }
}
