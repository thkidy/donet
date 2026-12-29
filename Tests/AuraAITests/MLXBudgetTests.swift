import Foundation
import Testing
import Synchronization
@testable import AuraAI

struct MLXBudgetTests {
    @Test func nativeThinkingCapOnlyEntersExplicitReasoningPayload() throws {
        var settings = AISettings()
        settings.reasoning = true
        settings.maxOutputTokens = 192
        func fields(_ budget: Int?) throws -> [String: Any] {
            try #require(JSONSerialization.jsonObject(with: MLX.input("synthetic", settings, reasoningBudget: budget)) as? [String: Any])
        }
        #expect(try fields(nil)["thinking_budget"] == nil)
        #expect(try fields(64)["thinking_budget"] as? Int == 64)
        #expect(try fields(4_000)["thinking_budget"] as? Int == 128)
        #expect(MLX.worker.contains(#"options["thinking_budget"] = payload["thinking_budget"]"#))
        settings.reasoning = false
        #expect(try fields(64)["thinking_budget"] == nil)
        #expect(try fields(64)["max_tokens"] as? Int == 192)
    }

    @Test func exhaustedHiddenReasoningHasTypedFailureButNoThoughts() throws {
        var filter = OutputFilter(reasoning: true)
        var visible = ""
        for character in "synthetic hidden tokens" { visible += filter.consume(character) }
        #expect(visible.isEmpty)
        #expect(throws: AILocalGenerationFailure.noFinalAnswer) { try filter.finish() }
        for char in "</think>   Короткий ответ [1]." { visible += filter.consume(char) }
        visible += try filter.finish()
        #expect(visible == "Короткий ответ [1].")
    }

    private func settings(at directory: URL, script: String) throws -> AISettings {
        let binary = directory.appending(path: "python")
        let folder = directory.appending(path: "model")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try Data(("#!/bin/sh\nIFS= read -r INPUT\n" + script + "\n").utf8).write(to: binary)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: binary.path)
        try Data(#"{"model_type":"qwen3_5","quantization":{"bits":6,"group_size":64},"text_config":{"hidden_size":4096,"num_hidden_layers":32,"max_position_embeddings":8192},"vision_config":{"hidden_size":1152,"depth":27}}"#.utf8).write(to: folder.appending(path: "config.json"))
        try Data(#"{"weight_map":{"test.weight":"test.safetensors"}}"#.utf8).write(to: folder.appending(path: "model.safetensors.index.json"))
        for name in ["tokenizer.json", "tokenizer_config.json", "chat_template.jinja", "processor_config.json", "preprocessor_config.json"] {
            try Data("{}".utf8).write(to: folder.appending(path: name))
        }
        try Data([2, 0, 0, 0, 0, 0, 0, 0, 123, 125]).write(to: folder.appending(path: "test.safetensors"))
        var config = AISettings()
        config.mode = .local
        config.localModel = .mlx
        config.reasoning = true
        config.maxOutputTokens = 192
        config.mlxModelPath = folder.path
        config.mlxPythonPath = binary.path
        return config
    }

    @Test func workerDeadlineAndContextFailureAreTyped() async throws {
        let folder = URL.temporaryDirectory.appending(path: "MLXBudget-\(UUID())", directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: folder) }
        let config = try settings(at: folder, script: "printf '%s' 'hidden'; kill -STOP $$")
        let visible = Mutex("")
        await #expect(throws: AILocalGenerationFailure.timedOut) {
            try await MLX.run("synthetic", config, reasoningBudget: 64, timeoutSeconds: 1) { delta in
                visible.withLock { $0 += delta }
            }
        }
        #expect(visible.withLock { $0.isEmpty })
        try Data("#!/bin/sh\nIFS= read -r INPUT\nexit 4\n".utf8).write(to: URL(fileURLWithPath: config.mlxPythonPath))
        await #expect(throws: AILocalGenerationFailure.contextLimit) {
            try await MLX.run("synthetic", config, reasoningBudget: 64, timeoutSeconds: 1) { _ in }
        }
    }
}
