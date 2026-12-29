import Foundation
import Testing
import Synchronization
@testable import AuraAI

private struct MLXFixture {
    let directory = URL.temporaryDirectory.appending(path: "AuraMLX-\(UUID())", directoryHint: .isDirectory)
    func remove() { try? FileManager.default.removeItem(at: directory) }

    func settings() throws -> AISettings {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let binary = directory.appending(path: "python")
        let program = #"""
        #!/bin/sh
        [ "$HF_HUB_OFFLINE" = 1 ] && [ "$TRANSFORMERS_OFFLINE" = 1 ] || exit 71
        case "$*" in *CONFIDENTIAL*) exit 72;; esac
        IFS= read -r INPUT
        case "$INPUT" in *CONFIDENTIAL*) ;; *) exit 73;; esac
        printf '<think>private thought</think>Привет MLX'
        """#
        try Data(program.utf8).write(to: binary)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: binary.path)
        let folder = directory.appending(path: "model", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let configuration = #"{"model_type":"qwen3_5","quantization":{"bits":6,"group_size":64},"text_config":{"hidden_size":4096,"num_hidden_layers":32,"max_position_embeddings":8192},"vision_config":{"hidden_size":1152,"depth":27}}"#
        let index = #"{"weight_map":{"test.weight":"test.safetensors"}}"#
        try Data(configuration.utf8).write(to: folder.appending(path: "config.json"))
        try Data(index.utf8).write(to: folder.appending(path: "model.safetensors.index.json"))
        for name in ["tokenizer.json", "tokenizer_config.json", "chat_template.jinja", "processor_config.json", "preprocessor_config.json"] {
            try Data("{}".utf8).write(to: folder.appending(path: name))
        }
        try Data([2, 0, 0, 0, 0, 0, 0, 0, 123, 125]).write(to: folder.appending(path: "test.safetensors"))
        var settings = AISettings()
        settings.mode = .local
        settings.mlxPythonPath = binary.path
        settings.mlxModelPath = folder.path
        return settings
    }
}

struct MLXTests {
    @Test func settingsMigrationPreservesExistingCloudAndLegacyPaths() throws {
        let old = #"{"mode":"cloud","model":"existing-model","provider":"compatible","endpoint":"https://api.example.com/v1/chat/completions","localModel":"llama","llamaPath":"/old/llama-completion","ggufPath":"/old/model.gguf","dailyLimit":0.75,"monthlyLimit":3.0,"temperature":0.25,"reasoning":true,"maxOutputTokens":512}"#
        var current = try JSONDecoder().decode(AISettings.self, from: Data(old.utf8))
        #expect(current.localModel == .mlx)
        #expect(current.mlxModelPath.hasSuffix("Qwen3.5-9B-MLX-6bit"))
        #expect(current.mlxPythonPath.hasSuffix("mlx-qwen35/venv/bin/python"))
        #expect(current.provider == .compatible && current.model == "existing-model")
        #expect(current.mode == .cloud && current.dailyLimit == 0.75 && current.monthlyLimit == 3.0)
        #expect(current.temperature == 0.25 && current.reasoning == true && current.maxOutputTokens == 512)
        #expect(current.ggufPath == "/old/model.gguf" && current.llamaPath == "/old/llama-completion")
        current.localModel = .llama
        #expect(try JSONDecoder().decode(AISettings.self, from: JSONEncoder().encode(current)) == current)
        #expect(AISettings().localModel == .mlx)
    }

    @Test func modelValidationAndNoSilentGGUFFallback() async throws {
        let fixture = MLXFixture()
        defer { fixture.remove() }
        let settings = try fixture.settings()
        let engine = AIEngine()
        let plan = await engine.plan(prompt: "Привет", settings: settings)
        #expect(plan.localBackend == .mlx && !plan.cloud)
        #expect(MLX.model(settings)?.size == 10)
        var hybrid = settings
        hybrid.mode = .hybrid
        let imagePlan = await engine.plan(prompt: "Describe this", settings: hybrid, image: true)
        #expect(imagePlan.localBackend == .mlx && !imagePlan.cloud)
        hybrid.mode = .cloud
        let privateImage = await engine.plan(prompt: "Describe this", settings: hybrid, privateMode: true, image: true)
        #expect(privateImage.localBackend == .mlx && !privateImage.cloud)
        let path = URL(fileURLWithPath: settings.mlxModelPath)
        try Data(#"{"model_type":"qwen3_5","quantization":{"bits":4,"group_size":64}}"#.utf8).write(to: path.appending(path: "config.json"))
        #expect(MLX.model(settings) == nil)
        #expect(await !engine.plan(prompt: "Привет", settings: settings, privateMode: true).available)
    }

    @Test func workerOnlyUsesStdinAndSuppressesPrivateThoughts() async throws {
        let fixture = MLXFixture()
        defer { fixture.remove() }
        let settings = try fixture.settings()
        #expect(MLX.arguments(settings).contains(MLX.profile))
        #expect(MLX.profile.contains("(deny network*)"))
        #expect(MLX.profile.contains("(deny file-write*)"))
        #expect(!MLX.arguments(settings).joined().contains("CONFIDENTIAL"))
        let input = try MLX.input("CONFIDENTIAL", settings)
        let payload = try #require(JSONSerialization.jsonObject(with: input) as? [String: Any])
        #expect(payload["prompt"] as? String == "CONFIDENTIAL")
        let png = Data([137, 80, 78, 71, 13, 10, 26, 10, 1, 2])
        let imagePayload = try #require(JSONSerialization.jsonObject(with: MLX.input("CONFIDENTIAL", settings, image: png)) as? [String: Any])
        #expect(imagePayload["image"] as? String == png.base64EncodedString())
        #expect(throws: AIError.self) { try MLX.input("x", settings, image: Data("invalid".utf8)) }
        let result = Mutex("")
        try await MLX.run("CONFIDENTIAL", settings) { part in result.withLock { $0 += part } }
        #expect(result.withLock { $0 } == "Привет MLX")
    }

    @Test func generationSafetyFlagRemainsOccupiedUntilCancelledWorkerExits() async throws {
        let fixture = MLXFixture()
        defer { fixture.remove() }
        let settings = try fixture.settings()
        let script = """
        #!/bin/sh
        IFS= read -r INPUT
        printf 'streaming'
        kill -STOP $$
        """
        try Data(script.utf8).write(to: URL(fileURLWithPath: settings.mlxPythonPath))
        let engine = AIEngine()
        #expect(!engine.hasActiveGeneration)
        let (ready, signal) = AsyncStream<Void>.makeStream()
        let operation = Task {
            for try await event in await engine.stream(prompt: "TEST", settings: settings) {
                if case .text = event { signal.yield(()) }
            }
        }
        let timeout = Task {
            try await Task.sleep(for: .seconds(3))
            signal.finish()
        }
        var received = false
        for await _ in ready { received = true; break }
        timeout.cancel()
        #expect(received && engine.hasActiveGeneration)
        operation.cancel()
        _ = try? await operation.value
        let deadline = ContinuousClock.now.advanced(by: .seconds(3))
        while engine.hasActiveGeneration && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(20))
        }
        #expect(!engine.hasActiveGeneration)
    }

    @Test func streamingCanBeCancelled() async throws {
        let fixture = MLXFixture()
        defer { fixture.remove() }
        let settings = try fixture.settings()
        let script = """
        #!/bin/sh
        IFS= read -r INPUT
        printf 'streaming'
        kill -STOP $$
        """
        try Data(script.utf8).write(to: URL(fileURLWithPath: settings.mlxPythonPath))
        let (ready, signal) = AsyncStream<Void>.makeStream()
        let operation = Task {
            try await MLX.run("CONFIDENTIAL", settings) { text in
                if !text.isEmpty { signal.yield(()) }
            }
        }
        let timeout = Task {
            try await Task.sleep(for: .seconds(3))
            signal.finish()
        }
        var received = false
        for await _ in ready { received = true; break }
        timeout.cancel()
        operation.cancel()
        #expect(received)
        do {
            try await operation.value
            Issue.record("Cancellation expected")
        } catch { #expect(error is CancellationError) }
    }
}
