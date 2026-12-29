import Foundation
import Synchronization

/// Local MLX inference uses the explicitly selected local Python environment. The
/// worker is deliberately short-lived: no listening socket, no shared conversation
/// state, and weights are returned to the OS after each request.
enum MLX {
    static let sandbox = "/usr/bin/sandbox-exec"
    static let profile = "(version 1)(allow default)(deny network*)(deny file-write*)(deny process-fork)"

    static func inspect(_ settings: AISettings) -> LocalMLXModelInspection { MLXCheckpoint.inspect(settings) }
    static func model(_ settings: AISettings) -> LocalMLXModelInfo? { inspect(settings).info }

    /// The program is constant, and the only user-controlled payload enters stdin.
    /// Do not import Python from a model repo or allow the runtime to fetch files.
    static let worker = #"""
import base64
import contextlib
import io
import json
import sys
from pathlib import Path

def main():
    payload = json.load(sys.stdin)
    prompt = payload["prompt"].replace("<|", "<\u200b|").replace("<think>", "<\u200bthink>").replace("</think>", "<\u200b/think>")
    if len(prompt.encode("utf-8")) > 24576:
        return 3
    model_path = Path(sys.argv[1])
    if not model_path.is_absolute() or not model_path.is_dir():
        return 3

    # Guard against changes to the selected checkpoint metadata after Swift inspected it.
    metadata_path = model_path / "config.json"
    if not metadata_path.is_file() or metadata_path.stat().st_size > 1048576:
        return 6
    with metadata_path.open("r", encoding="utf-8") as handle:
        metadata = json.load(handle)
    if metadata.get("model_type") != payload.get("family") or metadata.get("model_type") not in {
        "llama", "mistral", "qwen2", "qwen3", "qwen3_5_text", "gemma2",
        "qwen2_vl", "qwen2_5_vl", "qwen3_vl", "qwen3_5"
    } or any(metadata.get(name) is not None for name in ("model_file", "auto_map", "custom_pipelines", "adapter_path", "base_model_name_or_path")):
        return 6
    if payload.get("image") and not payload.get("supports_images"):
        return 5

    # Third-party import/loading notifications never belong in the assistant answer.
    with contextlib.redirect_stdout(sys.stderr):
        import mlx.core as mx
        from mlx_vlm import load, stream_generate
        # Register the native NumPy Qwen3.5 processor only for that family.
        # Text-only models use the standard local tokenizer.
        if payload["family"] == "qwen3_5":
            from mlx_vlm.models import qwen3_5
        from mlx_vlm.prompt_utils import apply_chat_template
        from PIL import Image

        image = None
        if payload.get("image"):
            raw = base64.b64decode(payload["image"], validate=True)
            if not raw or len(raw) > 8 * 1024 * 1024:
                return 5
            Image.MAX_IMAGE_PIXELS = 12_000_000
            with Image.open(io.BytesIO(raw)) as source:
                if source.width * source.height > Image.MAX_IMAGE_PIXELS or source.format not in ("JPEG", "PNG"):
                    return 5
                source.thumbnail((768, 768))
                image = source.convert("RGB")

        if hasattr(mx, "set_cache_limit"):
            mx.set_cache_limit(512 * 1024 * 1024)
        model, processor = load(str(model_path), trust_remote_code=False, local_files_only=True)
        formatted = apply_chat_template(
            processor, model.config, prompt, num_images=1 if image is not None else 0,
            enable_thinking=payload["reasoning"], add_generation_prompt=True
        )
        # The shipped checkpoint has a very large theoretical context; the M4/16 GB
        # desktop profile deliberately caps tokens so ordinary Mac apps remain usable.
        tokenizer = getattr(processor, "tokenizer", processor)
        if not isinstance(formatted, str):
            return 6
        prompt_ids = tokenizer.encode(formatted, add_special_tokens=False)
        if not prompt_ids:
            return 6
        if len(prompt_ids) + payload["max_tokens"] + (1024 if image is not None else 0) > min(8192, payload["context_limit"]):
            return 4
        options = {}
        if payload["reasoning"] and payload.get("thinking_budget") is not None:
            options["thinking_budget"] = payload["thinking_budget"]
        for response in stream_generate(
            model, processor, prompt=formatted, image=[image] if image is not None else None,
            max_tokens=payload["max_tokens"], temperature=payload["temperature"],
            enable_thinking=payload["reasoning"], **options
        ):
            if response.text:
                sys.__stdout__.write(response.text)
                sys.__stdout__.flush()
    return 0

try:
    sys.exit(main())
except Exception:
    # No prompt, generated content, path or internals are persisted to logs.
    sys.exit(2)
"""#

    struct Payload: Encodable {
        let prompt: String
        let max_tokens: Int
        let temperature: Double
        let reasoning: Bool
        let thinking_budget: Int?
        let image: Data?
        let family: String?
        let supports_images: Bool?
        let context_limit: Int?
    }

    static func input(_ prompt: String, _ settings: AISettings, image: Data? = nil,
                      reasoningBudget: Int? = nil, modelInfo: LocalMLXModelInfo? = nil) throws -> Data {
        if let image {
            guard image.count <= 8 * 1024 * 1024,
                  image.starts(with: [137, 80, 78, 71, 13, 10, 26, 10]) ||
                  image.starts(with: [255, 216, 255]) else {
                throw AIError("Выберите PNG или JPEG до 8 МБ.")
            }
        }
        let total = min(settings.maxOutputTokens, 4096, max(16, (modelInfo?.contextLimit ?? 8192) - 64))
        let reasoning = settings.reasoning == true && (modelInfo?.supportsReasoning ?? true)
        // An explicit cap is optional; reserve at least some visible generation.
        // This never changes the user's saved settings or ordinary chat behavior.
        let budget = reasoning ? reasoningBudget.map { max(1, min($0, 1_024, max(1, total - 64))) } : nil
        return try JSONEncoder().encode(Payload(prompt: prompt, max_tokens: total,
                                         temperature: settings.temperature, reasoning: reasoning,
                                         thinking_budget: budget, image: image,
                                         family: modelInfo?.family, supports_images: modelInfo?.supportsImages, context_limit: modelInfo?.contextLimit))
    }

    static func arguments(_ settings: AISettings) -> [String] {
        ["-p", profile, settings.mlxPythonPath, "-I", "-B", "-u", "-c", worker, settings.mlxModelPath]
    }

    static func run(_ prompt: String, _ settings: AISettings, image: Data? = nil,
                    reasoningBudget: Int? = nil, timeoutSeconds: Int? = nil,
                    emit: @Sendable (String) throws -> Void) async throws {
        let inspection = inspect(settings)
        guard let model = inspection.info else { throw AIError(inspection.failure ?? AIError.mlx.message) }
        guard image == nil || model.supportsImages else { throw AIError("Выбранная модель MLX не поддерживает изображения.") }
        guard prompt.utf8.count <= 24_576 else {
            throw AIError("Для MLX сократите запрос или начните новый диалог.")
        }
        let payload = try self.input(prompt, settings, image: image, reasoningBudget: reasoningBudget, modelInfo: model)
        let process = Process()
        process.executableURL = URL(fileURLWithPath: sandbox)
        process.arguments = arguments(settings)
        process.environment = [
            "PATH": "/usr/bin:/bin", "LANG": "en_US.UTF-8",
            "HF_HUB_OFFLINE": "1", "TRANSFORMERS_OFFLINE": "1", "HF_HUB_DISABLE_TELEMETRY": "1",
            "TOKENIZERS_PARALLELISM": "false"
        ]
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
        do { try process.run() } catch { throw AIError.mlx }
        let interrupted = Mutex<AILocalGenerationFailure?>(nil)
        let pressure = DispatchSource.makeMemoryPressureSource(eventMask: .critical, queue: .global())
        pressure.setEventHandler {
            if !exit.finished && process.isRunning {
                interrupted.withLock { if $0 == nil { $0 = .memoryPressure } }
                stop()
            }
        }
        pressure.resume()
        let timeout = Task {
            try await Task.sleep(for: .seconds(max(1, min(240, timeoutSeconds ?? 240))))
            if !exit.finished && process.isRunning {
                interrupted.withLock { if $0 == nil { $0 = .timedOut } }
                stop()
            }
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
                // Large attachments must not block an actor while the pipe is draining.
                try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                    DispatchQueue.global(qos: .userInitiated).async {
                        do {
                            try writer.write(contentsOf: payload)
                            try writer.close()
                            continuation.resume()
                        } catch { continuation.resume(throwing: error) }
                    }
                }
                let filter = try await LocalOutputStream.read(output.fileHandleForReading,
                    reasoning: settings.reasoning == true && model.supportsReasoning, emit: emit)
                let outcome = await exit.wait()
                try Task.checkCancellation()
                if let failure = interrupted.withLock({ $0 }) { throw failure }
                if outcome.normal && outcome.status == 4 {
                    if model.contextLimit == 8192 { throw AILocalGenerationFailure.contextLimit }
                    throw AILocalGenerationFailure.modelContextLimit(model.contextLimit)
                }
                if outcome.normal && outcome.status == 5 { throw AIError("Изображение не поддерживается выбранной моделью или слишком большое.") }
                if outcome.normal && outcome.status == 6 { throw AIError("Конфигурация выбранной модели изменилась или не поддерживается.") }
                guard outcome.normal && outcome.status == 0 else { throw AIError.mlx }
                try emit(filter.finish())
            } onCancel: { stop() }
        } catch {
            stop()
            _ = await exit.wait()
            try Task.checkCancellation()
            if let error = error as? AIError { throw error }
            if let error = error as? AILocalGenerationFailure { throw error }
            if let failure = interrupted.withLock({ $0 }) { throw failure }
            throw AIError.mlx
        }
    }
}
