import Foundation
import FoundationModels

enum AppleInference {
    static func run(_ prompt: String, _ settings: AISettings, emit: @Sendable (String) throws -> Void) async throws {
        let options = GenerationOptions(temperature: settings.temperature, maximumResponseTokens: settings.maxOutputTokens)
        let session = LanguageModelSession(model: SystemLanguageModel.default)
        var previous = ""
        do {
            for try await snapshot in session.streamResponse(to: prompt, options: options) {
                try Task.checkCancellation()
                guard snapshot.content.hasPrefix(previous) else { throw AIError.response }
                try emit(String(snapshot.content.dropFirst(previous.count)))
                previous = snapshot.content
            }
        } catch {
            try Task.checkCancellation()
            throw AIError("Системная модель не смогла ответить. Проверьте язык и длину запроса.")
        }
    }
}

enum Llama {
    static let sandbox = "/usr/bin/sandbox-exec"
    static let profile = "(version 1)(allow default)(deny network*)(deny file-write*)(deny process-fork)"

    static func model(_ settings: AISettings) -> (name: String, size: UInt64)? {
        let file = URL(fileURLWithPath: settings.ggufPath)
        let tool = URL(fileURLWithPath: settings.llamaPath)
        guard settings.ggufPath.hasPrefix("/"), settings.llamaPath.hasPrefix("/"),
              file.pathExtension.lowercased() == "gguf", tool.lastPathComponent == "llama-completion",
              FileManager.default.isExecutableFile(atPath: sandbox), FileManager.default.isExecutableFile(atPath: tool.path),
              let exe = try? tool.resolvingSymlinksInPath().resourceValues(forKeys: [.volumeIsLocalKey, .isRegularFileKey]),
              exe.isRegularFile == true, exe.volumeIsLocal == true,
              let values = try? file.resolvingSymlinksInPath().resourceValues(forKeys: [.volumeIsLocalKey, .isRegularFileKey, .fileSizeKey]),
              values.isRegularFile == true, values.volumeIsLocal == true,
              let size = values.fileSize, size >= 4, let handle = try? FileHandle(forReadingFrom: file) else { return nil }
        defer { try? handle.close() }
        guard (try? handle.read(upToCount: 4)) == Data("GGUF".utf8) else { return nil }
        return (file.deletingPathExtension().lastPathComponent, UInt64(size))
    }

    static func isQwen35(_ settings: AISettings) -> Bool {
        URL(fileURLWithPath: settings.ggufPath).lastPathComponent.lowercased().contains("qwen3.5")
    }

    static func usesReasoning(_ settings: AISettings) -> Bool {
        settings.reasoning == true && isQwen35(settings)
    }

    /// b13665 does not forward template kwargs through llama-completion's conversation path.
    /// --file strips one trailing newline. Keep an extra LF for the exact Qwen3.5 prefix.
    static func input(_ prompt: String, settings: AISettings) -> Data {
        let safe = prompt.replacingOccurrences(of: "<|", with: "<\u{200B}|")
        if isQwen35(settings) {
            let user = safe.replacingOccurrences(of: "<think>", with: "<\u{200B}think>")
                .replacingOccurrences(of: "</think>", with: "<\u{200B}/think>")
            let prefix = usesReasoning(settings) ? "<think>\n" : "<think>\n\n</think>\n\n"
            return Data("<|im_start|>user\n\(user)<|im_end|>\n<|im_start|>assistant\n\(prefix)\n".utf8)
        }
        return Data(safe.utf8)
    }

    static func arguments(_ settings: AISettings, machine: Machine) -> [String] {
        let threads = machine.conserve || machine.batteryPercent != nil ? 2 : 4
        let reasoning = usesReasoning(settings)
        let limit = min(settings.maxOutputTokens, 4096)
        var args = ["-p", profile, settings.llamaPath, "--offline", "--file", "/dev/stdin", "--model", settings.ggufPath,
                "--single-turn", isQwen35(settings) ? "--no-conversation" : "--jinja", "--reasoning", reasoning ? "on" : "off", "--no-display-prompt", "--no-escape",
                "--color", "off", "--simple-io", "--no-warmup", "--no-perf", "--poll", "0",
                "--gpu-layers", "99", "--threads", String(threads), "--ctx-size", "8192",
                "--temp", String(settings.temperature), "--predict", String(limit)]
        if reasoning {
            // This target is advisory in completion builds without reasoning token metadata.
            // --predict is the hard cap for the entire generation including private tokens.
            args += ["--special", "--reasoning-budget", String(min(1024, limit * 3 / 4))]
        }
        return args
    }

    static func run(_ prompt: String, _ settings: AISettings, machine: Machine,
                    emit: @Sendable (String) throws -> Void) async throws {
        guard model(settings) != nil else { throw AIError.local }
        guard prompt.utf8.count <= 24576 else {
            throw AIError("Для локального контекста сократите запрос или начните новый диалог.")
        }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: sandbox)
        process.arguments = arguments(settings, machine: machine)
        process.environment = ["PATH": "/usr/bin:/bin", "LANG": "en_US.UTF-8"]
        process.currentDirectoryURL = URL(fileURLWithPath: "/")
        let input = Pipe(), output = Pipe()
        process.standardInput = input
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        let writer = input.fileHandleForWriting
        _ = fcntl(writer.fileDescriptor, F_SETNOSIGPIPE, 1)
        let exit = LocalWorkerExit(process)
        let stop: @Sendable () -> Void = {
            if !exit.finished && process.isRunning { kill(process.processIdentifier, SIGKILL) }
        }
        try Task.checkCancellation()
        do { try process.run() } catch { throw AIError.local }
        let pressure = DispatchSource.makeMemoryPressureSource(eventMask: .critical, queue: .global())
        pressure.setEventHandler(handler: stop)
        pressure.resume()
        let timeout = Task {
            try await Task.sleep(for: .seconds(240))
            stop()
        }
        defer {
            pressure.cancel()
            timeout.cancel()
            stop()
            try? writer.close()
            try? output.fileHandleForReading.close()
        }
        do {
            try await withTaskCancellationHandler {
                try Task.checkCancellation()
                try writer.write(contentsOf: self.input(prompt, settings: settings))
                try writer.close()
                let filter = try await LocalOutputStream.read(output.fileHandleForReading, reasoning: usesReasoning(settings), emit: emit)
                let outcome = await exit.wait()
                try Task.checkCancellation()
                guard outcome.normal && outcome.status == 0 else { throw AIError.local }
                try emit(filter.finish())
            } onCancel: { stop() }
        } catch {
            stop()
            _ = await exit.wait()
            try Task.checkCancellation()
            if let error = error as? AIError { throw error }
            if let error = error as? AILocalGenerationFailure { throw error }
            throw AIError.local
        }
    }
}
