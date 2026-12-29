import Foundation

public enum AIMode: String, Codable, CaseIterable, Sendable { case local, hybrid, cloud }
public enum AIProvider: String, Codable, CaseIterable, Sendable { case openAI, compatible }
public enum AILocalModel: String, Codable, CaseIterable, Sendable { case automatic, apple, llama, mlx }

public struct AISettings: Codable, Equatable, Sendable {
    public var mode: AIMode = .hybrid
    public var provider: AIProvider = .openAI
    public var model = "gpt-5.4-mini"
    public var endpoint = ""
    public var localModel: AILocalModel = .mlx
    public var llamaPath = DonetStorage.root.appending(path: "Runtime/llama-b13665/llama-completion").path
    public var ggufPath = DonetStorage.root.appending(path: "Models/Qwen3.5-9B-Q4_K_M.gguf").path
    public var mlxPythonPath = DonetStorage.root.appending(path: "Runtime/mlx-qwen35/venv/bin/python").path
    public var mlxModelPath = DonetStorage.root.appending(path: "Models/Qwen3.5-9B-MLX-6bit").path
    public var maxOutputTokens = 1024
    public var dailyLimit = 1.0
    public var monthlyLimit = 10.0
    public var inputPrice = 0.75
    public var outputPrice = 4.50
    public var temperature = 0.7
    public var supportsImages = false
    public var reasoning: Bool? = nil
    public init() {}

    private enum CodingKeys: String, CodingKey {
        case mode, provider, model, endpoint, localModel, llamaPath, ggufPath, mlxPythonPath, mlxModelPath
        case maxOutputTokens, dailyLimit, monthlyLimit, inputPrice, outputPrice, temperature, supportsImages, reasoning
    }

    // Settings from the GGUF build must not reset API provider, budget or other choices.
    // The missing MLX keys identify the one-time migration; future explicitly selected legacy choices survive.
    public init(from decoder: Decoder) throws {
        self.init()
        let c = try decoder.container(keyedBy: CodingKeys.self)
        mode = try c.decodeIfPresent(AIMode.self, forKey: .mode) ?? mode
        provider = try c.decodeIfPresent(AIProvider.self, forKey: .provider) ?? provider
        model = try c.decodeIfPresent(String.self, forKey: .model) ?? model
        endpoint = try c.decodeIfPresent(String.self, forKey: .endpoint) ?? endpoint
        let previous = try c.decodeIfPresent(AILocalModel.self, forKey: .localModel) ?? localModel
        let savedRuntime = try c.decodeIfPresent(String.self, forKey: .mlxPythonPath)
        localModel = savedRuntime == nil ? .mlx : previous
        llamaPath = try c.decodeIfPresent(String.self, forKey: .llamaPath) ?? llamaPath
        ggufPath = try c.decodeIfPresent(String.self, forKey: .ggufPath) ?? ggufPath
        mlxPythonPath = savedRuntime ?? mlxPythonPath
        mlxModelPath = try c.decodeIfPresent(String.self, forKey: .mlxModelPath) ?? mlxModelPath
        maxOutputTokens = try c.decodeIfPresent(Int.self, forKey: .maxOutputTokens) ?? maxOutputTokens
        dailyLimit = try c.decodeIfPresent(Double.self, forKey: .dailyLimit) ?? dailyLimit
        monthlyLimit = try c.decodeIfPresent(Double.self, forKey: .monthlyLimit) ?? monthlyLimit
        inputPrice = try c.decodeIfPresent(Double.self, forKey: .inputPrice) ?? inputPrice
        outputPrice = try c.decodeIfPresent(Double.self, forKey: .outputPrice) ?? outputPrice
        temperature = try c.decodeIfPresent(Double.self, forKey: .temperature) ?? temperature
        supportsImages = try c.decodeIfPresent(Bool.self, forKey: .supportsImages) ?? supportsImages
        reasoning = try c.decodeIfPresent(Bool.self, forKey: .reasoning)
    }

    public var cloudURL: URL? {
        if provider == .openAI { return URL(string: "https://api.openai.com/v1/responses") }
        // Bind a BYOK credential to exactly one explicitly selected HTTPS API endpoint.
        // Do not accept embedded auth, local names/IPs, opaque URLs, fragments
        // or query parameters that could conceal another credential.
        guard (1...2048).contains(endpoint.utf8.count),
              !endpoint.unicodeScalars.contains(where: {
                  $0.properties.isWhitespace || CharacterSet.controlCharacters.contains($0) ||
                  $0.properties.generalCategory == .format || $0 == "\\"
              }),
              let schemeEnd = endpoint.range(of: "://"), !Privacy.sensitive(endpoint),
              let parts = URLComponents(string: endpoint), parts.scheme?.lowercased() == "https",
              parts.user == nil, parts.password == nil, parts.query == nil, parts.fragment == nil,
              let host = parts.encodedHost?.lowercased(), host.utf8.count <= 253,
              !host.hasSuffix("."), !host.hasSuffix(".home.arpa") else { return nil }
        let authority = endpoint[schemeEnd.upperBound...].prefix { $0 != "/" && $0 != "?" && $0 != "#" }
        guard !authority.contains("%"), !authority.contains("@") else { return nil }
        let labels = host.split(separator: ".", omittingEmptySubsequences: false)
        guard labels.count >= 2, let last = labels.last,
              last.count >= 2,
              (last.hasPrefix("xn--") || last.utf8.allSatisfy({ (97...122).contains($0) })),
              !["local", "localhost", "internal", "lan", "home", "intranet", "onion"].contains(last),
              labels.allSatisfy({ label in
                  (1...63).contains(label.utf8.count) && label.first != "-" && label.last != "-" &&
                  label.utf8.allSatisfy { (97...122).contains($0) || (48...57).contains($0) || $0 == 45 }
              }) else { return nil }
        // Custom HTTPS ports remain supported when explicitly chosen, but
        // malformed/overflowing/ambiguous ports cannot share credentials.
        if let split = authority.firstIndex(of: ":") {
            let raw = authority[authority.index(after: split)...]
            guard !raw.isEmpty, raw.utf8.allSatisfy({ (48...57).contains($0) }),
                  let port = Int(raw), (1...65535).contains(port), parts.port == port else { return nil }
        }
        let path = parts.percentEncodedPath
        let safePath = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~/")
        guard path.unicodeScalars.allSatisfy(safePath.contains), !path.contains("//"),
              !path.split(separator: "/").contains(where: { $0 == "." || $0 == ".." }) else { return nil }
        // Preserve the existing full-URL key scope instead of silently
        // changing a legacy credential's identity through normalization.
        return parts.url
    }

    var validGeneration: Bool {
        (16...8192).contains(maxOutputTokens) && (0...2).contains(temperature)
    }

    var validCloudSettings: Bool {
        validGeneration && cloudURL != nil && !model.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty &&
        model.utf8.count <= 200 && !Privacy.sensitive(model) && !model.contains(where: { $0.isNewline }) &&
        [dailyLimit, monthlyLimit, inputPrice, outputPrice].allSatisfy { $0.isFinite && $0 > 0 }
    }
}

public struct AIPlan: Sendable, Equatable {
    public let cloud: Bool
    public let model: String
    public let localBackend: AILocalModel?
    public let reason: String
    public let available: Bool
    public let projectedCost: Double
    public let supportsImages: Bool
    public let supportsReasoning: Bool

    init(cloud: Bool, model: String, localBackend: AILocalModel?, reason: String, available: Bool, projectedCost: Double,
         supportsImages: Bool = false, supportsReasoning: Bool = false) {
        self.cloud = cloud; self.model = model; self.localBackend = localBackend
        self.reason = reason; self.available = available; self.projectedCost = projectedCost
        self.supportsImages = supportsImages; self.supportsReasoning = supportsReasoning
    }

    static func unavailable(_ reason: String) -> Self {
        .init(cloud: false, model: "Donet", localBackend: nil, reason: reason, available: false, projectedCost: 0)
    }

    func explained(_ why: String) -> Self {
        .init(cloud: cloud, model: model, localBackend: localBackend, reason: why, available: available,
              projectedCost: projectedCost, supportsImages: supportsImages, supportsReasoning: supportsReasoning)
    }
}

public struct AIUsage: Sendable, Equatable {
    public let inputTokens: Int
    public let outputTokens: Int
    public let cost: Double

    init(input: Int, output: Int, settings: AISettings) {
        inputTokens = input
        outputTokens = output
        cost = (Double(input) * settings.inputPrice + Double(output) * settings.outputPrice) / 1_000_000
    }

    static func reserve(prompt: String, image: Bool, settings: AISettings) -> Self {
        // One token per UTF-8 byte, plus framing, optional image allowance and the full output limit.
        .init(input: prompt.utf8.count + 256 + (image ? 16384 : 0), output: settings.maxOutputTokens, settings: settings)
    }
}

public struct AISpending: Sendable, Equatable {
    public var today: Double = 0
    public var month: Double = 0
    public var tokens = 0
    public var pending: Double = 0
    public var readable = true
    public init() {}
}

public enum AIEvent: Sendable {
    case route(AIPlan)
    case text(String)
    case usage(AIUsage)
}

struct AIError: LocalizedError, Sendable {
    let message: String
    var errorDescription: String? { message }
    init(_ message: String) { self.message = message }

    static let budget = AIError("Запрос превысит дневной или месячный лимит.")
    static let ledger = AIError("Не удалось проверить расходы. Облачный запрос заблокирован.")
    static let key = AIError("Проверьте ключ API и доступ к Связке ключей.")
    static let settings = AIError("Проверьте адрес HTTPS, название модели, тариф и лимиты.")
    static let approval = AIError("Нужно подтвердить отправку этого запроса в облако.")
    static let response = AIError("Поток прерван или провайдер вернул некорректный ответ.")
    static let mlx = AIError("Локальный запуск MLX не удался. Проверьте совместимость выбранной модели, Python и установленного mlx-vlm.")
    static let local = AIError("Локальный запуск не удался. Проверьте llama.cpp и файл GGUF.")
}
