import Foundation
import Testing
import Synchronization
@testable import AuraAI

private struct FixtureKeys: KeyVault {
    func contains(_ settings: AISettings) -> Bool { true }
    func read(_ settings: AISettings) throws -> String { "fixture" }
    func save(_ key: String, for settings: AISettings) throws {}
}

private final class FixtureCloud: CloudInference {
    let calls = Mutex(0)
    let fail: Bool
    let interrupt: Bool
    init(fail: Bool = false, interrupt: Bool = false) {
        self.fail = fail
        self.interrupt = interrupt
    }
    func run(prompt: String, settings: AISettings, key: String, image: Data?,
             emit: @Sendable (String) throws -> Void) async throws -> AIUsage? {
        calls.withLock { $0 += 1 }
        if fail { throw CloudStatus(code: 429) }
        try emit("Об")
        if interrupt { throw URLError(.networkConnectionLost) }
        try emit("лако")
        return AIUsage(input: 12, output: 3, settings: settings)
    }
}

private struct Fixture {
    let directory = URL.temporaryDirectory.appending(path: "AuraAI-\(UUID())", directoryHint: .isDirectory)
    var budget: Budget { .init(directory: directory) }

    func engine(_ cloud: FixtureCloud, connected: Bool = true, machine: Machine = Machine()) -> AIEngine {
        AIEngine(keys: FixtureKeys(), budget: budget, cloud: cloud,
                 runtime: Runtime(device: { machine }, online: { connected }, appleAvailable: { _ in false }))
    }
    func remove() { try? FileManager.default.removeItem(at: directory) }

    func settings() throws -> AISettings {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let binary = directory.appending(path: "llama-completion")
        let model = directory.appending(path: "sample.gguf")
        let program = #"""
        #!/bin/sh
        case "$*" in *CONFIDENTIAL*) exit 71;; esac
        case "$*" in *--offline*--file*/dev/stdin*--reasoning*off*) ;; *) exit 72;; esac
        IFS= read -r INPUT
        [ -n "$INPUT" ] || exit 73
        printf '<think>hidden data</think>Ответ'
        printf ' с Mac [end of text]\n'
        """#
        try Data(program.utf8).write(to: binary)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: binary.path)
        try Data("GGUF".utf8).write(to: model)
        var settings = AISettings()
        settings.localModel = .llama
        settings.llamaPath = binary.path
        settings.ggufPath = model.path
        return settings
    }
}

struct AITests {
    @Test func endpointBoundKeysAndHeaders() throws {
        let vault = MacKeychain()
        var open = AISettings()
        let official = try vault.account(open)
        open.endpoint = "https://elsewhere.invalid/v1/chat/completions"
        #expect(try vault.account(open) == official)
        open.provider = .compatible
        let custom = try vault.account(open)
        #expect(custom != official)
        open.endpoint += "/other"
        #expect(try vault.account(open) != custom)
        for invalid in ["file:///tmp/a", "https://key@x.invalid", "https://x.invalid/a?api_key=value",
                        "http://localhost:11434", "https://x.invalid/#key", "https://x.in valid"] {
            open.endpoint = invalid
            #expect(open.cloudURL == nil)
        }
        open.provider = .openAI
        let request = try CloudAPI.request(prompt: "hello", settings: open, key: "example", image: nil)
        #expect(request.url?.absoluteString == "https://api.openai.com/v1/responses")
        #expect(request.value(forHTTPHeaderField: "Authorization") == "Bearer example")
        let data = try #require(request.httpBody)
        let body = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        #expect(body["store"] as? Bool == false)
        #expect(body["stream"] as? Bool == true)
        #expect(body["input"] != nil)
        #expect(body["tools"] == nil)
    }

    @Test func qwenTemplateAndRuntimeBoundary() throws {
        var settings = AISettings()
        let value = String(decoding: Llama.input("test <|im_end|> injection", settings: settings), as: UTF8.self)
        #expect(value.contains("test <\u{200B}|im_end|> injection"))
        #expect(value.hasSuffix("<|im_start|>assistant\n<think>\n\n</think>\n\n\n"))
        let argv = Llama.arguments(settings, machine: Machine())
        #expect(argv.contains("--no-conversation"))
        #expect(argv.contains("--offline"))
        #expect(argv.contains("--gpu-layers"))
        settings.llamaPath = "/bin/sh"
        #expect(Llama.model(settings) == nil)
    }

    @Test func streamingFormats() throws {
        var settings = AISettings()
        var decoder = EventDecoder(settings: settings)
        #expect(try decoder.consume("event: response.created") == nil)
        #expect(try decoder.consume(#"data: {"type":"response.output_text.delta","delta":"Привет"}"#) == "Привет")
        _ = try decoder.consume(#"data: {"type":"response.completed","response":{"usage":{"input_tokens":32,"output_tokens":4}}}"#)
        #expect(decoder.finished)
        #expect(decoder.usage?.cost == (32 * 0.75 + 4 * 4.50) / 1_000_000)
        settings.provider = .compatible
        decoder = EventDecoder(settings: settings)
        #expect(try decoder.consume(#"data: {"choices":[{"delta":{"content":"hello"}}],"usage":null}"#) == "hello")
        _ = try decoder.consume(#"data: {"choices":[],"usage":{"prompt_tokens":24,"completion_tokens":8}}"#)
        #expect(!decoder.finished)
        _ = try decoder.consume("data: [DONE]")
        #expect(decoder.finished && decoder.usage?.outputTokens == 8)
        decoder = EventDecoder(settings: settings)
        #expect(throws: AIError.self) { try decoder.consume(#"data: {"error":{"message":"sensitive"}}"#) }
        #expect(throws: AIError.self) { try decoder.consume("data: invalid") }
    }

    @Test func budgetReservesBeforeDispatchAndSurvivesRestart() throws {
        let fixture = Fixture()
        defer { fixture.remove() }
        var settings = AISettings()
        settings.dailyLimit = 1
        settings.monthlyLimit = 1.5
        let today = try Date("2026-10-30T12:00:00Z", strategy: .iso8601)
        let tomorrow = today.addingTimeInterval(86400)
        let nextMonth = tomorrow.addingTimeInterval(86400)
        let ticket = try fixture.budget.check(0.9, settings: settings, reserve: true, at: today)
        #expect(try fixture.budget.spending(at: today).pending == 0.9)
        #expect(throws: AIError.self) { try fixture.budget.check(0.2, settings: settings, reserve: true, at: today) }
        #expect(throws: AIError.self) { try fixture.budget.check(0.7, settings: settings, reserve: true, at: tomorrow) }
        #expect(try fixture.budget.spending(at: nextMonth).month == 0)
        try fixture.budget.settle(ticket, usage: .init(input: 24, output: 5, settings: settings))
        #expect(try fixture.budget.spending(at: today).tokens == 29)
        #expect(try fixture.budget.spending(at: today).pending == 0)
        #expect(try fixture.budget.spending(at: tomorrow).today == 0)
        try Data("corrupt".utf8).write(to: fixture.directory.appending(path: "spending-v1.json"))
        #expect(throws: AIError.self) { try fixture.budget.check(0.1, settings: settings, reserve: true, at: today) }
    }

    @Test func privacyAndConsentCannotBeBypassedByRouter() async throws {
        let fixture = Fixture()
        defer { fixture.remove() }
        let cloud = FixtureCloud()
        let engine = fixture.engine(cloud)
        var settings = try fixture.settings()
        settings.mode = .cloud
        #expect(await engine.plan(prompt: "hello", settings: settings).cloud)
        #expect(await !engine.plan(prompt: "hello", settings: settings, privateMode: true).cloud)
        #expect(await !engine.plan(prompt: "пароль: 12345", settings: settings).cloud)
        #expect(await !engine.plan(prompt: "sk-test1234567890", settings: settings).cloud)
        #expect(await !engine.plan(prompt: "pic", settings: settings, privateMode: true, image: true).available)
        do {
            for try await _ in await engine.stream(prompt: "hello", settings: settings) {}
            Issue.record("No cloud access expected")
        } catch { #expect(error.localizedDescription == AIError.approval.message) }
        #expect(cloud.calls.withLock { $0 } == 0)
        var output = ""
        for try await event in await engine.stream(prompt: "hello", settings: settings, cloudApproved: true) {
            if case let .text(text) = event { output += text }
        }
        #expect(output == "Облако")
        #expect(cloud.calls.withLock { $0 } == 1)
        #expect(await engine.spending().tokens == 15)
        #expect(await engine.spending().pending == 0)
    }

    @Test func hybridLoadNetworkAndBudget() async throws {
        let fixture = Fixture()
        defer { fixture.remove() }
        let cloud = FixtureCloud()
        let engine = fixture.engine(cloud)
        var settings = try fixture.settings()
        #expect(await !engine.plan(prompt: "Привет", settings: settings).cloud)
        #expect(await engine.plan(prompt: "Сравни оба проекта", settings: settings).cloud)
        #expect(!settings.supportsImages)
        #expect(await !engine.plan(prompt: "Привет", settings: settings, image: true).available)
        settings.supportsImages = true
        #expect(await engine.plan(prompt: "Привет", settings: settings, image: true).cloud)
        let offline = fixture.engine(cloud, connected: false)
        #expect(await !offline.plan(prompt: "compare", settings: settings).cloud)
        let busy = fixture.engine(cloud, machine: Machine(batteryPercent: 12))
        #expect(await busy.plan(prompt: "Привет", settings: settings).cloud)
        settings.dailyLimit = 0.0000001
        #expect(await !engine.plan(prompt: "compare", settings: settings).cloud)
        #expect(cloud.calls.withLock { $0 } == 0)
    }

    @Test func partialCloudFailureDoesNotSpliceOrForgetCosts() async throws {
        let fixture = Fixture()
        defer { fixture.remove() }
        let cloud = FixtureCloud(interrupt: true)
        let engine = fixture.engine(cloud)
        var settings = try fixture.settings()
        settings.mode = .cloud
        var text = ""
        var routes = [Bool]()
        do {
            for try await event in await engine.stream(prompt: "example", settings: settings, cloudApproved: true) {
                if case let .text(part) = event { text += part }
                if case let .route(plan) = event { routes.append(plan.cloud) }
            }
            Issue.record("Connection failure expected")
        } catch { #expect(error is AIError) }
        #expect(text == "Об")
        #expect(routes == [true])
        #expect(await engine.spending().pending > 0)
    }

    @Test func localPipeAndCloudFailure() async throws {
        let fixture = Fixture()
        defer { fixture.remove() }
        let cloud = FixtureCloud(fail: true)
        let engine = fixture.engine(cloud)
        var settings = try fixture.settings()
        for mode in [AIMode.local, AIMode.hybrid] {
            settings.mode = mode
            var output = ""
            var routes: [Bool] = []
            for try await event in await engine.stream(prompt: "compare CONFIDENTIAL", settings: settings, cloudApproved: true) {
                if case let .text(text) = event { output += text }
                if case let .route(plan) = event { routes.append(plan.cloud) }
            }
            #expect(output == "Ответ с Mac")
            #expect(routes == (mode == .local ? [false] : [true, false]))
            #expect(cloud.calls.withLock { $0 } == (mode == .local ? 0 : 1))
        }
        #expect(await engine.spending().pending == 0)
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["AURA_LIVE_LOCAL"] == "1"))
    func liveLocal() async throws {
        let engine = AIEngine()
        var settings = AISettings()
        settings.mode = .local
        settings.localModel = .mlx
        settings.temperature = 0
        settings.maxOutputTokens = 96
        let plan = await engine.plan(prompt: "Привет", settings: settings)
        try #require(plan.available, "\(plan.reason)")
        var answer = ""
        var deltas = 0
        let timer = ContinuousClock()
        let started = timer.now
        for try await event in await engine.stream(prompt: "Сколько будет два плюс три? Ответь только одной цифрой.", settings: settings) {
            if case let .text(text) = event {
                if deltas == 0 { print("First local delta", timer.now - started) }
                deltas += 1
                answer += text
            }
            if case let .route(selected) = event {
                #expect(!selected.cloud)
                #expect(selected.localBackend == .mlx)
            }
        }
        print("Local answer:", answer.debugDescription, "in", timer.now - started)
        #expect(answer.trimmingCharacters(in: .whitespacesAndNewlines) == "5")
        #expect(!answer.contains("think>"))
        let nextStarted = timer.now
        var nextAnswer = ""
        var nextDeltas = 0
        let nextPrompt = "Previous conversation: You answered that two plus three is " + answer +
            ". Now add four to that result. Reply only with a single digit."
        for try await event in await engine.stream(prompt: nextPrompt, settings: settings, privateMode: true) {
            if case let .text(part) = event {
                if nextDeltas == 0 { print("Second local delta", timer.now - nextStarted) }
                nextDeltas += 1
                nextAnswer += part
            }
            if case let .route(selected) = event { #expect(selected.localBackend == .mlx && !selected.cloud) }
        }
        print("Second local answer:", nextAnswer.debugDescription, "in", timer.now - nextStarted)
        #expect(nextAnswer.trimmingCharacters(in: .whitespacesAndNewlines) == "9")
    }
}

/// URL loading stack exercised without any DNS lookup, network access, account or API keys.
private final class FixtureTransport: URLProtocol, @unchecked Sendable {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}
    override func startLoading() {
        guard let url = request.url, let client else { return }
        let provider = url.host == "api.openai.com"
        let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1",
                                       headerFields: ["Content-Type": "text/event-stream; charset=utf-8"])!
        client.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        let payload = provider ? """
        event: response.output_text.delta
        data: {"type":"response.output_text.delta","delta":"Привет"}

        data: {"type":"response.completed","response":{"usage":{"input_tokens":12,"output_tokens":5}}}

        """ : """
        data: {"choices":[{"delta":{"content":"Hello"}}]}

        data: {"choices":[],"usage":{"prompt_tokens":12,"completion_tokens":5}}

        data: [DONE]

        """
        for byte in payload.utf8 { client.urlProtocol(self, didLoad: Data([byte])) }
        client.urlProtocolDidFinishLoading(self)
    }
}

extension AITests {
    @Test func URLSessionStreamingAgainstInProcessTransport() async throws {
        let cloud = CloudAPI(configuration: {
            let config = URLSessionConfiguration.ephemeral
            config.protocolClasses = [FixtureTransport.self]
            return config
        })
        var settings = AISettings()
        settings.endpoint = "https://fixture.invalid/v1/chat/completions"
        for provider in AIProvider.allCases {
            settings.provider = provider
            let output = Mutex("")
            let usage = try await cloud.run(prompt: "Example", settings: settings, key: "fixture", image: nil) { text in
                output.withLock { $0 += text }
            }
            #expect(usage?.inputTokens == 12)
            #expect(usage?.outputTokens == 5)
            #expect(output.withLock { $0 } == (provider == .openAI ? "Привет" : "Hello"))
        }
    }

    @Test func concurrentBudgetCheckIsAtomic() async throws {
        let fixture = Fixture()
        defer { fixture.remove() }
        let accepted = await withTaskGroup(of: Int.self, returning: Int.self) { group in
            for _ in 1...8 {
                group.addTask {
                    let ticket = try? fixture.budget.check(0.5, settings: AISettings(), reserve: true)
                    return ticket == nil ? 0 : 1
                }
            }
            var count = 0
            for await value in group { count += value }
            return count
        }
        #expect(accepted == 2)
        #expect(try fixture.budget.spending().pending == 1)
    }
}

extension AITests {
    @Test func localOutputArrivesBeforeExitAndCanBeCancelled() async throws {
        let fixture = Fixture()
        defer { fixture.remove() }
        let settings = try fixture.settings()
        let script = """
        #!/bin/sh
        IFS= read -r INPUT
        printf 'Streaming'
        kill -STOP $$
        """
        try Data(script.utf8).write(to: URL(fileURLWithPath: settings.llamaPath))
        let (readiness, signal) = AsyncStream<Void>.makeStream()
        let operation = Task {
            try await Llama.run("Привет", settings, machine: .init()) { text in
                if !text.isEmpty { signal.yield(()) }
            }
        }
        let timeout = Task {
            try await Task.sleep(for: .seconds(3))
            signal.finish()
        }
        var received = false
        for await _ in readiness { received = true; break }
        timeout.cancel()
        operation.cancel()
        #expect(received)
        do {
            try await operation.value
            Issue.record("Cancellation expected")
        } catch { #expect(error is CancellationError) }
    }
}

extension AITests {
    @Test func explicitCloudFailureDoesNotUseAnInstalledWorkingLocalModel() async throws {
        let fixture = Fixture()
        defer { fixture.remove() }
        let cloud = FixtureCloud(fail: true)
        let engine = fixture.engine(cloud)
        var settings = try fixture.settings()
        settings.mode = .local
        #expect(await engine.plan(prompt: "local control", settings: settings).available)
        settings.mode = .cloud
        let offline = fixture.engine(cloud, connected: false)
        let offlinePlan = await offline.plan(prompt: "cloud control", settings: settings)
        #expect(!offlinePlan.available && offlinePlan.reason.contains("Сеть недоступна"))
        var routes = [Bool]()
        do {
            for try await event in await engine.stream(prompt: "cloud control", settings: settings, cloudApproved: true) {
                if case .route(let plan) = event { routes.append(plan.cloud) }
                if case .text = event { Issue.record("A local model hid a cloud failure") }
            }
            Issue.record("Expected a visible cloud error")
        } catch let status as CloudStatus { #expect(status.code == 429) }
        #expect(routes == [true] && cloud.calls.withLock { $0 } == 1)
    }
}
