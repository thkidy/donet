// Offline, synthetic sandbox subprocess stress. No installed model or network.
// out=$(mktemp -d); swiftc -O -swift-version 6 -parse-as-library Sources/AuraAI/{AITypes,DonetStorage,Privacy,LocalOutputStream,MLXModel,MLX}.swift Scripts/stress-local-stream.swift -o "$out/stress" && CFFIXED_USER_HOME="$out" "$out/stress"
import Foundation
import Synchronization
import Darwin

@main struct LocalStreamStress {
    struct Failed: Error { let check: String }
    static func ensure(_ value: Bool, _ check: String) throws { if !value { throw Failed(check: check) } }

    static func run(_ index: Int, root: URL, model: URL) async throws {
        let fm = FileManager.default
        let dir = root.appending(path: "job-\(index)")
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        let binary = dir.appending(path: "python")
        let cancel = index.isMultiple(of: 3)
        let script = """
            #!/bin/sh
            IFS= read -r payload
            [ "$HF_HUB_OFFLINE" = 1 ] || exit 40
            printf '%s' 'hidden</thi'
            printf 'nk>pid:%s;' "$$"
            """ + (cancel ? "\nkill -STOP $$\n" : """

            i=0; while [ "$i" -lt 30 ]; do printf '%s' 'Слово 🌍. '; i=$((i+1)); done
            printf '%s' '<|im_end|>never shown'
            """)
        try Data(script.utf8).write(to: binary)
        try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: binary.path)
        var config = AISettings()
        config.mlxModelPath = model.path; config.mlxPythonPath = binary.path
        config.reasoning = true; config.maxOutputTokens = 192
        let settings = config, output = Mutex("")
        let job = Task {
            try await MLX.run("synthetic", settings, reasoningBudget: 64, timeoutSeconds: 4) { delta in
                output.withLock { $0 += delta }
            }
        }
        if cancel {
            let end = ContinuousClock.now + .seconds(3)
            while !output.withLock({ $0.contains(";") }) && ContinuousClock.now < end {
                try await Task.sleep(for: .milliseconds(3))
            }
            let observed = output.withLock { $0.contains(";") }
            job.cancel()
            do { try await job.value; throw Failed(check: "cancel not propagated") } catch is CancellationError {}
            try ensure(observed, "did not receive first visible text before SIGSTOP/EOF")
        } else {
            try await job.value
        }
        let text = output.withLock { $0 }
        guard text.hasPrefix("pid:"), let split = text.firstIndex(of: ";"),
              let pid = Int32(text[text.index(text.startIndex, offsetBy: 4)..<split]), pid > 1 else { throw Failed(check: "missing marker") }
        try ensure(text[text.index(after: split)...] == (cancel ? "" : String(repeating: "Слово 🌍. ", count: 30)), "visible text mismatch")
        let end = ContinuousClock.now + .seconds(1)
        while Darwin.kill(pid, 0) == 0 && ContinuousClock.now < end { try await Task.sleep(for: .milliseconds(5)) }
        try ensure(Darwin.kill(pid, 0) == -1 && errno == ESRCH, "fixture child still alive")
    }

    static func main() async throws {
        let fm = FileManager.default, root = URL.temporaryDirectory.appending(path: "Donet-stream-\(UUID())")
        let model = root.appending(path: "model")
        try fm.createDirectory(at: model, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: root) }
        try Data(#"{"model_type":"qwen3_5","text_config":{"hidden_size":8,"num_hidden_layers":1},"vision_config":{"hidden_size":8,"depth":1}}"#.utf8)
            .write(to: model.appending(path: "config.json"))
        for name in ["tokenizer.json", "tokenizer_config.json", "chat_template.jinja", "preprocessor_config.json"] {
            try Data("{}".utf8).write(to: model.appending(path: name))
        }
        try Data([2,0,0,0,0,0,0,0,123,125]).write(to: model.appending(path: "model.safetensors"))
        let started = DispatchTime.now().uptimeNanoseconds
        for wave in 0..<6 {
            try await withThrowingTaskGroup(of: Void.self) { group in
                for j in 0..<4 { group.addTask { try await run(4*wave+j, root: root, model: model) } }
                try await group.waitForAll()
            }
        }
        let ms = Double(DispatchTime.now().uptimeNanoseconds - started) / 1_000_000
        print("24/24 production MLX.run mock workers; 4 concurrent; 16x30 flushed bursts and 8 cancellations of stopped workers; unchanged output, 24 child exits verified; \(String(format: "%.1f", ms)) ms")
    }
}
