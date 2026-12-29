import Foundation
import CoreFoundation

/// Description of a locally selected checkpoint. Structural inspection is
/// intentionally not a claim that the weights/tokenizer will load on every
/// runtime: the offline worker performs the actual compatibility check.
public struct LocalMLXModelInfo: Equatable, Sendable {
    public let name: String
    public let family: String
    public let size: UInt64
    public let quantizationBits: Int?
    public let contextLimit: Int
    public let supportsImages: Bool
    public let supportsReasoning: Bool
}

public enum LocalMLXModelInspection: Equatable, Sendable {
    case ready(LocalMLXModelInfo)
    case unavailable(String)

    public var info: LocalMLXModelInfo? {
        if case .ready(let result) = self { return result }
        return nil
    }
    public var failure: String? {
        if case .unavailable(let why) = self { return why }
        return nil
    }
}

enum MLXCheckpoint {
    /// Families present in the pinned native mlx-vlm runtime. We deliberately
    /// do not accept arbitrary Hugging Face Python modules or every model type.
    /// Text-only wrappers use the existing runtime, with no second engine.
    static let textFamilies: Set<String> = ["llama", "mistral", "qwen2", "qwen3", "qwen3_5_text", "gemma2"]
    static let visionFamilies: Set<String> = ["qwen2_vl", "qwen2_5_vl", "qwen3_vl", "qwen3_5"]
    static let reasoningFamilies: Set<String> = ["qwen3_5"]
    static let families = textFamilies.union(visionFamilies)
    static let familyLabels: [String: String] = [
        "llama": "Llama", "mistral": "Mistral", "qwen2": "Qwen2",
        "qwen3": "Qwen3", "qwen3_5": "Qwen3.5", "qwen3_5_text": "Qwen3.5 Text",
        "gemma2": "Gemma 2", "qwen2_vl": "Qwen2-VL", "qwen2_5_vl": "Qwen2.5-VL", "qwen3_vl": "Qwen3-VL"
    ]

    private static func integer(_ value: Any?) -> Int? {
        guard let value = value as? NSNumber, CFGetTypeID(value) != CFBooleanGetTypeID(),
              let n = Int(value.stringValue) else { return nil }
        return n
    }

    static func inspect(_ settings: AISettings) -> LocalMLXModelInspection {
        let fm = FileManager.default
        guard settings.mlxPythonPath.hasPrefix("/"),
              fm.isExecutableFile(atPath: MLX.sandbox),
              fm.isExecutableFile(atPath: settings.mlxPythonPath) else {
            return .unavailable("Выберите установленный локальный Python из окружения с mlx-vlm.")
        }
        let exe = URL(fileURLWithPath: settings.mlxPythonPath).resolvingSymlinksInPath()
        guard let executable = try? exe.resourceValues(forKeys: [.volumeIsLocalKey, .isRegularFileKey]),
              executable.isRegularFile == true, executable.volumeIsLocal == true,
              exe.lastPathComponent.hasPrefix("python") else {
            return .unavailable("Выбранный Python должен быть исполняемым локальным файлом.")
        }
        guard settings.mlxModelPath.hasPrefix("/") else {
            return .unavailable("Выберите локальную папку модели MLX.")
        }
        let folder = URL(fileURLWithPath: settings.mlxModelPath, isDirectory: true).resolvingSymlinksInPath()
        guard let dir = try? folder.resourceValues(forKeys: [.isDirectoryKey, .volumeIsLocalKey]),
              dir.isDirectory == true, dir.volumeIsLocal == true else {
            return .unavailable("Выберите существующую локальную папку модели MLX.")
        }

        // Every recognized input must be an ordinary local file inside that
        // folder. A model cache with escaping symlinks needs a complete local
        // copy first. Network shares and custom Python files are unsupported.
        func file(_ name: String) -> (URL, UInt64)? {
            guard !name.isEmpty, name.utf8.count <= 255, !name.contains("/"), !name.contains("\\"),
                  name != ".", name != ".." else { return nil }
            let raw = folder.appending(path: name)
            let child = raw.resolvingSymlinksInPath()
            guard child.deletingLastPathComponent().path == folder.path, child.path == raw.path,
                  let values = try? child.resourceValues(forKeys: [.isRegularFileKey, .volumeIsLocalKey, .fileSizeKey]),
                  values.isRegularFile == true, values.volumeIsLocal == true,
                  let bytes = values.fileSize, bytes > 0 else { return nil }
            return (child, UInt64(bytes))
        }
        func object(_ name: String, maximum: UInt64) -> [String: Any]? {
            guard let (url, size) = file(name), size <= maximum,
                  let data = try? Data(contentsOf: url), data.count <= maximum,
                  let result = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
            return result
        }
        func ordinaryConfig(_ value: [String: Any]) -> Bool {
            // Never enable trust_remote_code; reject declared custom loaders
            // before starting the selected runtime as an additional barrier.
            !["auto_map", "model_file", "custom_pipelines", "speculators_model_type", "adapter_path",
               "base_model_name_or_path"].contains { key in
                if let field = value[key] { return !(field is NSNull) }
                return false
            }
        }

        guard let config = object("config.json", maximum: 1_048_576) else {
            return .unavailable("Не найден читаемый config.json. Выберите полную локальную папку чекпойнта MLX.")
        }
        guard ordinaryConfig(config), let family = config["model_type"] as? String, families.contains(family) else {
            return .unavailable("Архитектура не поддерживается встроенным MLX: нужны Qwen2/3/3.5, Qwen-VL, Llama, Mistral или Gemma 2 в формате MLX Safetensors без собственного кода.")
        }
        if let architectures = config["architectures"] {
            guard let names = architectures as? [String], !names.isEmpty, names.count <= 8,
                  names.allSatisfy({ $0.hasSuffix("ForCausalLM") || $0.hasSuffix("ForConditionalGeneration") }) else {
                return .unavailable("Выбранная модель не является поддерживаемым генеративным MLX-чатом.")
            }
        }
        let isVisionFamily = visionFamilies.contains(family)
        let text = isVisionFamily ? (config["text_config"] as? [String: Any] ?? config) : config
        guard ordinaryConfig(text),
              let width = integer(text["hidden_size"]), (1...32_768).contains(width),
              let layers = integer(text["num_hidden_layers"]), (1...256).contains(layers) else {
            return .unavailable("Конфигурация слоёв модели неполная или за безопасными пределами.")
        }
        for (name, cap) in [("vocab_size", 1_048_576), ("intermediate_size", 262_144),
                            ("num_attention_heads", 512), ("num_key_value_heads", 512), ("head_dim", 2_048)] {
            if let field = text[name], !(field is NSNull) {
                guard let size = integer(field), (1...cap).contains(size) else {
                    return .unavailable("Некорректные размеры модели.")
                }
            }
        }
        let declaredContext = text["max_position_embeddings"] ?? config["max_position_embeddings"]
        if let declaredContext, !(declaredContext is NSNull), integer(declaredContext) == nil {
            return .unavailable("Некорректные метаданные контекста модели.")
        }
        let modelContext = integer(declaredContext) ?? 4_096
        guard modelContext > 0 else { return .unavailable("Некорректный размер контекста модели.") }
        let context = min(8_192, modelContext)
        guard context >= 128 else { return .unavailable("Контекст модели слишком мал для чата.") }

        // This profile supports standard affine MLX quantization only, or an
        // unquantized Safetensors checkpoint. Reject a GPTQ/AWQ/custom format.
        var bits: Int?
        let quant = config["quantization"] as? [String: Any] ?? text["quantization"] as? [String: Any]
        if let quant {
            guard let selectedBits = integer(quant["bits"]), [4, 6, 8].contains(selectedBits),
                  let group = integer(quant["group_size"]), [32, 64, 128].contains(group),
                  (quant["mode"] as? String ?? "affine") == "affine" else {
                return .unavailable("Нужна стандартная квантовка MLX affine 4, 6 или 8 бит, либо обычные веса.")
            }
            bits = selectedBits
        } else if (config["quantization"] != nil && !(config["quantization"] is NSNull)) ||
                    (text["quantization"] != nil && !(text["quantization"] is NSNull)) {
            return .unavailable("Нераспознанная конфигурация квантовки.")
        }
        for metadata in [config["quantization_config"], text["quantization_config"]] {
            if let metadata, !(metadata is NSNull) {
                guard let q = metadata as? [String: Any], let bits,
                      integer(q["bits"]) == bits,
                      integer(q["group_size"]) == integer(quant?["group_size"]),
                      (q["mode"] as? String ?? "affine") == "affine",
                      (q["quant_method"] as? String ?? "mlx") == "mlx" else {
                    return .unavailable("Неподдерживаемая схема квантовки. Выберите MLX affine, не GPTQ/AWQ.")
                }
            }
        }

        guard let tokenizer = object("tokenizer_config.json", maximum: 4_194_304), ordinaryConfig(tokenizer),
              file("tokenizer.json") != nil || file("tokenizer.model") != nil else {
            return .unavailable("Нет локального токенизатора модели без пользовательского кода.")
        }
        let embeddedTemplate = (tokenizer["chat_template"] as? String).map { !$0.isEmpty && $0.utf8.count <= 262_144 } ?? false
        guard embeddedTemplate || file("chat_template.jinja").map({ $0.1 <= 262_144 }) == true else {
            return .unavailable("Нет локального шаблона чата. Выберите instruct/chat-версию модели.")
        }
        // Known vision family is not enough: require actual vision metadata
        // and both processor config files, without custom Python mappings.
        var images = false
        if isVisionFamily {
            guard let prep = object("preprocessor_config.json", maximum: 1_048_576), ordinaryConfig(prep) else {
                return .unavailable("У выбранной визуальной модели нет локальных настроек процессора.")
            }
            if let processor = file("processor_config.json"),
               processor.1 > 1_048_576 || object("processor_config.json", maximum: 1_048_576).map(ordinaryConfig) != true {
                return .unavailable("Некорректные настройки визуального процессора.")
            }
            if let vision = config["vision_config"] as? [String: Any], !ordinaryConfig(vision) {
                return .unavailable("Визуальная модель требует неподдерживаемый пользовательский код.")
            }
            if let vision = config["vision_config"] as? [String: Any], ordinaryConfig(vision),
               let width = integer(vision["hidden_size"]) ?? integer(vision["embed_dim"]), (1...16_384).contains(width),
               let depth = integer(vision["depth"]) ?? integer(vision["num_hidden_layers"]), (1...128).contains(depth) {
                images = true
            }
            // A known conditional-generation family with absent vision
            // metadata may still be text-only, but never claims image support.
        }

        let files: [String]
        do { files = try fm.contentsOfDirectory(atPath: folder.path) }
        catch { return .unavailable("Не удалось прочитать папку модели.") }
        guard files.count <= 512 else { return .unavailable("Выберите папку одного локального чекпойнта MLX.") }
        let present = Set(files.filter { $0.hasSuffix(".safetensors") })
        let shards: Set<String>
        if files.contains("model.safetensors.index.json") {
            guard let index = object("model.safetensors.index.json", maximum: 4_194_304),
                  let map = index["weight_map"] as? [String: String], !map.isEmpty else {
                return .unavailable("Повреждён индекс весов MLX.")
            }
            shards = Set(map.values)
        } else {
            shards = ["model.safetensors"]
        }
        guard !shards.isEmpty, shards.count <= 64, shards == present else {
            return .unavailable("Набор файлов Safetensors неполон или содержит лишние веса.")
        }
        var total: UInt64 = 0
        for shard in shards {
            guard shard.hasSuffix(".safetensors"), let (url, size) = file(shard), size > 8,
                  let handle = try? FileHandle(forReadingFrom: url) else {
                return .unavailable("Файл весов отсутствует, неполный или выходит за выбранную папку.")
            }
            defer { try? handle.close() }
            guard let data = try? handle.read(upToCount: 8), data.count == 8 else {
                return .unavailable("Повреждён заголовок файла Safetensors.")
            }
            let header = data.withUnsafeBytes { UInt64(littleEndian: $0.loadUnaligned(as: UInt64.self)) }
            guard header > 0, header <= size - 8, header <= 100_000_000,
                  !total.addingReportingOverflow(size).overflow else {
                return .unavailable("Повреждён заголовок или размер весов Safetensors.")
            }
            total += size
        }

        let originalName = URL(fileURLWithPath: settings.mlxModelPath).lastPathComponent
        // Folder label is human-readable; never use a config's _name_or_path
        // (it can contain a private path or arbitrary unsafe text).
        var label = originalName.unicodeScalars.filter {
            switch $0.properties.generalCategory {
            case .control, .format, .lineSeparator, .paragraphSeparator: false
            default: true
            }
        }.map(String.init).joined()
        label = String(label.trimmingCharacters(in: .whitespacesAndNewlines).prefix(80))
        let fallbackName = familyLabels[family] ?? "MLX"
        if label.isEmpty || label == "model" { label = fallbackName }
        if label == "Qwen3.5-9B-MLX-6bit" && family == "qwen3_5" && bits == 6 {
            label = "Qwen3.5-9B"
        }
        let named = label + " · MLX" + (bits.map { " \($0)-bit" } ?? " · без квантовки")
        return .ready(.init(name: named, family: family, size: total, quantizationBits: bits,
                            contextLimit: context, supportsImages: images, supportsReasoning: reasoningFamilies.contains(family)))
    }
}
