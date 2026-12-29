import Foundation
import Testing
import Synchronization
@testable import AuraAI

struct MLXModelSelectionTests {
    struct Fixture {
        let directory = URL.temporaryDirectory.appending(path: "DonetModel-\(UUID())", directoryHint: .isDirectory)
        let folder: URL
        let python: URL
        init(name: String = "Selected-Model", config: String, sharded: Bool = false) throws {
            folder = directory.appending(path: name)
            python = directory.appending(path: "python")
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            let program = #"""
            #!/bin/sh
            IFS= read -r INPUT
            [ "$HF_HUB_OFFLINE" = 1 ] && [ "$TRANSFORMERS_OFFLINE" = 1 ] || exit 71
            case "$INPUT" in *'"reasoning":false'*) ;; *) exit 72;; esac
            case "$INPUT" in *'"family":"llama"'*) ;; *) exit 73;; esac
            case "$INPUT" in *'"context_limit":2048'*) ;; *) exit 74;; esac
            case "$INPUT" in *'"thinking_budget"'*) exit 75;; esac
            printf '%s' 'LOCAL_SELECTED_MODEL'
            """#
            try Data(program.utf8).write(to: python)
            try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: python.path)
            try write("config.json", config)
            try write("tokenizer_config.json", "{}")
            try write("tokenizer.json", "{}")
            try write("chat_template.jinja", "synthetic")
            if sharded {
                try write("model.safetensors.index.json", #"{"weight_map":{"one":"model-00001.safetensors","two":"model-00002.safetensors"}}"#)
                try weights("model-00001.safetensors"); try weights("model-00002.safetensors")
            } else { try weights("model.safetensors") }
        }
        func write(_ name: String, _ contents: String) throws { try Data(contents.utf8).write(to: folder.appending(path: name)) }
        func weights(_ name: String) throws {
            try Data([2,0,0,0,0,0,0,0,123,125]).write(to: folder.appending(path: name))
        }
        var settings: AISettings {
            var s = AISettings()
            s.mode = .local; s.localModel = .mlx; s.reasoning = true
            s.mlxPythonPath = python.path; s.mlxModelPath = folder.path
            return s
        }
        func cleanup() { try? FileManager.default.removeItem(at: directory) }
    }

    static let text = #"{"model_type":"llama","architectures":["LlamaForCausalLM"],"hidden_size":128,"num_hidden_layers":4,"max_position_embeddings":2048,"vocab_size":1024,"quantization":{"bits":4,"group_size":64}}"#
    static let vision = #"{"model_type":"qwen3_5","architectures":["Qwen3_5ForConditionalGeneration"],"quantization":{"bits":6,"group_size":64},"text_config":{"hidden_size":4096,"num_hidden_layers":32,"max_position_embeddings":262144},"vision_config":{"hidden_size":1152,"depth":27}}"#

    @Test func otherMLXTextModelSelectionActuallyRoutesAndDisablesUnsupportedThinking() async throws {
        let f = try Fixture(name: "My-Llama-4bit", config: Self.text)
        defer { f.cleanup() }
        let engine = AIEngine(directory: f.directory, usesSystemKeychain: false)
        let info = try #require(await engine.inspectMLX(settings: f.settings).info)
        #expect(info.name == "My-Llama-4bit · MLX 4-bit" && info.family == "llama")
        #expect(info.size == 10 && info.contextLimit == 2048 && info.quantizationBits == 4)
        #expect(!info.supportsImages && !info.supportsReasoning)
        #expect(await !engine.supportsQwenReasoning(settings: f.settings))
        let plan = await engine.plan(prompt: "synthetic", settings: f.settings, privateMode: true)
        #expect(plan.available && plan.localBackend == .mlx && !plan.supportsImages && !plan.supportsReasoning)
        let imagePlan = await engine.plan(prompt: "image", settings: f.settings, privateMode: true, image: true)
        #expect(!imagePlan.available && imagePlan.reason.contains("только текст"))
        var answer = ""
        for try await event in await engine.stream(prompt: "synthetic", settings: f.settings, privateMode: true, reasoningBudget: 64) {
            if case .text(let text) = event { answer += text }
            if case .route(let route) = event { #expect(route.model == info.name && !route.cloud) }
        }
        #expect(answer == "LOCAL_SELECTED_MODEL")
        #expect(f.settings.reasoning == true)
    }

    @Test func oldQ6OrVisionFamilyRetainsExplicitCapabilitiesAndShardedWeights() async throws {
        let f = try Fixture(name: "Qwen3.5-9B-MLX-6bit", config: Self.vision, sharded: true)
        defer { f.cleanup() }
        try f.write("processor_config.json", "{}")
        try f.write("preprocessor_config.json", "{}")
        let model = try #require(MLX.model(f.settings))
        #expect(model.name == "Qwen3.5-9B · MLX 6-bit")
        #expect(model.size == 20 && model.quantizationBits == 6 && model.contextLimit == 8192)
        #expect(model.supportsImages && model.supportsReasoning)
        let engine = AIEngine(directory: f.directory, usesSystemKeychain: false)
        let route = await engine.plan(prompt: "synthetic", settings: f.settings, privateMode: true, image: true)
        #expect(route.available && route.supportsImages && route.supportsReasoning && !route.cloud)
        #expect(await engine.supportsQwenReasoning(settings: f.settings))
        // Unknown/missing vision metadata never claims vision support.
        try f.write("config.json", #"{"model_type":"qwen3_5","text_config":{"hidden_size":4096,"num_hidden_layers":32},"quantization":{"bits":6,"group_size":64}}"#)
        #expect(MLX.model(f.settings)?.supportsImages == false)
        #expect(await !engine.plan(prompt: "synthetic", settings: f.settings, privateMode: true, image: true).available)
    }

    @Test func unsupportedArchitectureCustomCodeQuantizationOrMissingFilesFailClosed() throws {
        let f = try Fixture(config: Self.text)
        defer { f.cleanup() }
        for config in [
            #"{"model_type":"unknown","hidden_size":128,"num_hidden_layers":4}"#,
            #"{"model_type":"llama","hidden_size":128,"num_hidden_layers":4,"model_file":"module.py"}"#,
            #"{"model_type":"llama","hidden_size":128,"num_hidden_layers":4,"auto_map":{"AutoModel":"custom.Model"}}"#,
            #"{"model_type":"llama","hidden_size":128,"num_hidden_layers":4,"architectures":["LlamaForSequenceClassification"]}"#,
            #"{"model_type":"llama","hidden_size":128,"num_hidden_layers":4,"quantization_config":{"quant_method":"gptq","bits":4}}"#,
            #"{"model_type":"llama","hidden_size":128,"num_hidden_layers":4,"quantization":{"bits":3,"group_size":64}}"#,
            #"{"model_type":"llama","hidden_size":1000000000,"num_hidden_layers":4}"#,
            #"{"model_type":"llama","hidden_size":128,"num_hidden_layers":true}"#,
            #"{"model_type":"llama","hidden_size":128,"num_hidden_layers":4,"max_position_embeddings":64}"#
        ] {
            try f.write("config.json", config)
            #expect(MLX.model(f.settings) == nil)
            #expect(MLX.inspect(f.settings).failure != nil)
        }
        try f.write("config.json", Self.text)
        try f.weights("extra.safetensors")
        #expect(MLX.model(f.settings) == nil)
        try FileManager.default.removeItem(at: f.folder.appending(path: "extra.safetensors"))
        try FileManager.default.removeItem(at: f.folder.appending(path: "chat_template.jinja"))
        #expect(MLX.model(f.settings) == nil)
        try f.write("chat_template.jinja", "synthetic")
        try f.write("model.safetensors.index.json", #"{"weight_map":{"test":"../other.safetensors"}}"#)
        #expect(MLX.model(f.settings) == nil)
        try FileManager.default.removeItem(at: f.folder.appending(path: "model.safetensors.index.json"))
        let original = f.folder.appending(path: "model.safetensors")
        let external = f.directory.appending(path: "other.safetensors")
        try FileManager.default.moveItem(at: original, to: external)
        try FileManager.default.createSymbolicLink(at: original, withDestinationURL: external)
        #expect(MLX.model(f.settings) == nil)
    }

    @Test func independentCloudEndpointBoundKeyScopeAndSyntheticProfileNoRealKeychain() async throws {
        let f = try Fixture(config: Self.text)
        defer { f.cleanup() }
        var settings = f.settings
        settings.provider = .compatible
        settings.endpoint = "https://api.example.org/v1/chat/completions"
        settings.model = "my-provider-model"
        #expect(!settings.supportsImages)
        let original = try MacKeychain().account(settings)
        let request = try CloudAPI.request(prompt: "synthetic", settings: settings, key: "synthetic-key", image: nil)
        #expect(request.url?.absoluteString == settings.endpoint)
        #expect(!request.httpShouldHandleCookies)
        #expect(request.value(forHTTPHeaderField: "Authorization") == "Bearer synthetic-key")
        #expect(throws: AIError.self) { try CloudAPI.request(prompt: "synthetic", settings: settings, key: "bad\nheader", image: nil) }
        settings.endpoint = "https://other.example.org/v1/chat/completions"
        #expect(try MacKeychain().account(settings) != original)
        for invalid in ["http://example.org", "https://localhost/v1/chat/completions",
                        "https://127.1/v1/chat/completions", "https://host.local/v1/chat/completions",
                        "https://api.example.org:99999/x", "https://api.example.org:/x",
                        "https://api.example.org/%2F../private", "https://api.example.org/a/../x",
                        "https://name:secret@api.example.org/x", "https://api.example.org/x?token=key",
                        "https://api.example.org/x#token", "https://%61pi.example.org/x"] {
            settings.endpoint = invalid
            #expect(settings.cloudURL == nil)
        }
        settings.endpoint = "https://api.example.org:8443/v1/chat/completions"
        #expect(settings.cloudURL?.port == 8443)
        let engine = AIEngine(directory: f.directory, usesSystemKeychain: false)
        #expect(await !engine.hasKey(settings: settings))
        await #expect(throws: AIError.self) { try await engine.saveKey("synthetic-key", settings: settings) }
    }
}
