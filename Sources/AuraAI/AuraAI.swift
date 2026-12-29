import Foundation
import FoundationModels
import Synchronization

public actor AIEngine {
    public static var appleAvailable: Bool { SystemLanguageModel.default.availability == .available }
    public static var appleRussian: Bool {
        SystemLanguageModel.default.supportsLocale(Locale(identifier: "ru-RU"))
    }
    public static var appleStatus: String {
        switch SystemLanguageModel.default.availability {
        case .available: appleRussian ? "Доступна • RU, EN" : "Доступна • EN, без русского"
        case .unavailable(.modelNotReady): "Системная модель ещё не готова"
        case .unavailable(.appleIntelligenceNotEnabled): "Apple Intelligence выключен"
        case .unavailable(.deviceNotEligible): "Mac не поддерживает Apple Intelligence"
        default: "Системная модель недоступна"
        }
    }

    private let keys: any KeyVault
    private let budget: Budget
    private let cloud: any CloudInference
    private let runtime: Runtime
    private var activeLocal = false
    private nonisolated let generationCount = Mutex(0)
    /// Nonblocking safety check for wake listening, including the interval
    /// between cancellation and the actual inference process returning.
    public nonisolated var hasActiveGeneration: Bool { generationCount.withLock { $0 > 0 } }

    public init() {
        self.init(directory: DonetStorage.root)
    }

    public init(directory: URL, usesSystemKeychain: Bool = true) {
        self.init(keys: usesSystemKeychain ? MacKeychain() : DisabledKeyVault(), budget: Budget(directory: directory),
                  cloud: CloudAPI(), runtime: Runtime())
    }

    init(keys: any KeyVault, budget: Budget, cloud: any CloudInference, runtime: Runtime) {
        self.keys = keys
        self.budget = budget
        self.cloud = cloud
        self.runtime = runtime
    }

    public func saveKey(_ key: String, settings: AISettings) throws {
        let normalized = key.trimmingCharacters(in: .whitespacesAndNewlines)
        guard MacKeychain.valid(normalized) else { throw AIError("Введите ключ без пробелов внутри. Сохранённый ключ не изменён.") }
        try keys.save(normalized, for: settings)
    }

    public func removeKey(settings: AISettings) throws {
        try keys.save("", for: settings)
    }

    public func hasKey(settings: AISettings) -> Bool { keys.contains(settings) }

    public func keyPresence(settings: AISettings) -> CloudKeyPresence { keys.presence(settings) }

    public func spending() -> AISpending {
        do { return try budget.spending() }
        catch {
            var result = AISpending()
            result.readable = false
            return result
        }
    }

    /// A local-only capability check for the composer. Inspect the configured
    /// model and runtime, without loading weights, checking cloud keys or
    /// probing the network. The normal router still decides each request.
    public func inspectMLX(settings: AISettings) -> LocalMLXModelInspection { MLX.inspect(settings) }

    public func supportsQwenReasoning(settings: AISettings) -> Bool {
        switch settings.localModel {
        case .mlx, .automatic: MLX.model(settings)?.supportsReasoning == true
        case .llama: Llama.model(settings) != nil && Llama.isQwen35(settings)
        case .apple: false
        }
    }

    private static let appleName = "Apple Foundation Models"

    private func local(_ prompt: String, _ settings: AISettings, _ machine: Machine, _ image: Bool) -> AIPlan {
        let russian = prompt.unicodeScalars.contains { (0x0400...0x04FF).contains($0.value) }
        if settings.localModel == .mlx || settings.localModel == .automatic {
            let inspected = MLX.inspect(settings)
            if let model = inspected.info {
                if image && !model.supportsImages {
                    if settings.localModel == .mlx {
                        return .unavailable("Выбранная модель MLX принимает только текст. Для фото нужна поддерживаемая визуальная модель.")
                    }
                } else if machine.availableBytes < model.size / 2 ||
                            model.size > machine.physicalBytes - machine.physicalBytes / 5 {
                    if settings.localModel == .mlx {
                        return .unavailable("Недостаточно памяти Mac для выбранных весов MLX. Выберите меньшую модель/квантовку или закройте тяжёлые приложения.")
                    }
                } else {
                    let format = model.quantizationBits.map { " · \($0)-bit" } ?? ""
                    return AIPlan(cloud: false, model: model.name, localBackend: .mlx,
                                  reason: "На Mac через MLX" + format, available: true, projectedCost: 0,
                                  supportsImages: model.supportsImages, supportsReasoning: model.supportsReasoning)
                }
            }
            if settings.localModel == .mlx {
                return .unavailable(inspected.failure ?? "Локальная модель MLX недоступна.")
            }
        }
        if image {
            return .unavailable("Для анализа изображения на Mac выберите поддерживаемую визуальную модель MLX. OCR работает отдельно.")
        }
        if (settings.localModel == .apple || settings.localModel == .automatic) && runtime.appleAvailable(russian) {
            return AIPlan(cloud: false, model: Self.appleName, localBackend: .apple, reason: "Системная модель на Mac", available: true, projectedCost: 0)
        }
        if settings.localModel == .apple {
            return .unavailable(russian && !Self.appleRussian ? "Системная модель не поддерживает русский язык." : Self.appleStatus)
        }
        if settings.localModel == .llama, let model = Llama.model(settings) {
            if machine.availableBytes < model.size / 2 {
                return .unavailable("Недостаточно доступной памяти для GGUF. Закройте тяжёлые приложения.")
            }
            return AIPlan(cloud: false, model: model.name, localBackend: .llama, reason: "На Mac через llama.cpp", available: true, projectedCost: 0, supportsReasoning: Llama.isQwen35(settings))
        }
        return .unavailable(settings.localModel == .llama ?
            "Укажите llama-completion и файл GGUF в разделе «Модели»." :
            "Модель MLX недоступна. Проверьте выбранную папку, Python и доступную память.")
    }

    public func plan(prompt: String, settings: AISettings, privateMode: Bool = false, image: Bool = false) async -> AIPlan {
        guard settings.validGeneration, !prompt.isEmpty, prompt.utf8.count <= 131072 else {
            return .unavailable("Проверьте запрос (до 128 КиБ), температуру и лимит ответа (16–8192 токена).")
        }
        let machine = runtime.device()
        // Explicit Cloud needs no local model, including on a clean install. Privacy still takes precedence.
        let requiresLocal = settings.mode != .cloud || privateMode || Privacy.sensitive(prompt)
        let local = requiresLocal ? local(prompt, settings, machine, image) : .unavailable("")
        if settings.mode == .local || privateMode || Privacy.sensitive(prompt) {
            return local.available ? local.explained(settings.mode == .local ? local.reason : "Приватные данные остаются на Mac") : local
        }
        let complex = image || prompt.count > 450 || prompt.contains("```") ||
            ["проанализируй", "сравни", "архитектур", "отлад", "analyze", "compare", "debug", "refactor"].contains {
                prompt.localizedCaseInsensitiveContains($0)
            }
        let constrained = machine.conserve || machine.availableBytes < 4_000_000_000
        // An explicitly added image stays on the Mac when local VLM is available, even in Hybrid.
        if settings.mode == .hybrid && local.available && image { return local.explained("Изображение остаётся на Mac · MLX") }
        if settings.mode == .hybrid && local.available && !complex && !constrained { return local }
        func fallback(_ reason: String) -> AIPlan {
            guard settings.mode != .cloud else { return .unavailable(reason) }
            return local.available ? local.explained(reason + " Выбрана локальная модель.") : .unavailable(reason + " " + local.reason)
        }
        guard settings.validCloudSettings else { return fallback(AIError.settings.message) }
        guard !image || settings.supportsImages else { return fallback("Облачная модель не поддерживает изображения.") }
        switch keys.presence(settings) {
        case .missing: return fallback("Добавьте ключ API в разделе «Модели».")
        case .inaccessible: return fallback("Не удалось проверить доступ к Связке ключей macOS.")
        case .saved: break
        }
        let cost = AIUsage.reserve(prompt: prompt, image: image, settings: settings).cost
        do { _ = try budget.check(cost, settings: settings, reserve: false) }
        catch { return fallback(error.localizedDescription) }
        guard await runtime.online() else { return fallback("Сеть недоступна.") }
        let why = settings.mode == .cloud ? "Выбран облачный режим" : !local.available ? "Локальная модель недоступна" :
            constrained ? "Экономия ресурсов Mac" : "Сложный запрос"
        return AIPlan(cloud: true, model: settings.model, localBackend: nil, reason: why, available: true,
                      projectedCost: cost, supportsImages: settings.supportsImages)
    }

    public func stream(prompt: String, settings: AISettings, privateMode: Bool = false,
                       cloudApproved: Bool = false, image: Data? = nil,
                       reasoningBudget: Int? = nil, timeoutSeconds: Int? = nil) -> AsyncThrowingStream<AIEvent, Error> {
        let (events, sink) = AsyncThrowingStream<AIEvent, Error>.makeStream()
        generationCount.withLock { $0 += 1 }
        let task = Task {
            defer { generationCount.withLock { $0 -= 1 } }
            do {
                try await run(prompt, settings, privateMode, cloudApproved, image, reasoningBudget, timeoutSeconds, sink)
                sink.finish()
            } catch { sink.finish(throwing: error) }
        }
        sink.onTermination = { _ in task.cancel() }
        return events
    }

    private func run(_ prompt: String, _ settings: AISettings, _ privateMode: Bool, _ approved: Bool,
                     _ image: Data?, _ reasoningBudget: Int?, _ timeoutSeconds: Int?,
                     _ sink: AsyncThrowingStream<AIEvent, Error>.Continuation) async throws {
        try Task.checkCancellation()
        let selected = await plan(prompt: prompt, settings: settings, privateMode: privateMode, image: image != nil)
        guard selected.available else { throw AIError(selected.reason) }
        let bytes = Mutex(0)
        let emit: @Sendable (String) throws -> Void = { delta in
            try Task.checkCancellation()
            if delta.isEmpty { return }
            try bytes.withLock { total in
                total += delta.utf8.count
                if total > 1_048_576 { throw AIError.response }
            }
            sink.yield(.text(delta))
        }
        var route = selected
        if selected.cloud {
            guard approved, !privateMode, settings.mode != .local else { throw AIError.approval }
            try Task.checkCancellation()
            sink.yield(.route(selected))
            do {
                let key = try keys.read(settings)
                if let image {
                    _ = try CloudAPI.mime(image, settings: settings)
                }
                try Task.checkCancellation()
                let reserve = try budget.check(selected.projectedCost, settings: settings, reserve: true)
                let usage: AIUsage?
                do {
                    usage = try await cloud.run(prompt: prompt, settings: settings, key: key, image: image, emit: emit)
                } catch {
                    if let status = error as? CloudStatus, (300...499).contains(status.code) {
                        try budget.settle(reserve, usage: nil)
                    }
                    throw error
                }
                if let usage {
                    try budget.settle(reserve, usage: usage)
                    sink.yield(.usage(usage))
                }
                guard bytes.withLock({ $0 }) > 0 else { throw AIError.response }
                return
            } catch {
                try Task.checkCancellation()
                // Cloud mode must not hide an invalid key/quota behind a successful local answer.
                let backup = settings.mode == .hybrid && bytes.withLock({ $0 }) == 0
                    ? local(prompt, settings, runtime.device(), image != nil) : .unavailable("")
                guard backup.available else {
                    if error is AIError || error is CloudStatus { throw error }
                    throw AIError("Не удалось связаться с провайдером.")
                }
                let why = (error as? CloudStatus)?.errorDescription ?? (error as? AIError)?.message ?? "Не удалось связаться с провайдером."
                route = backup.explained(why + " Ответ сформирован на Mac.")
            }
        }
        try Task.checkCancellation()
        guard !activeLocal else { throw AIError("Локальная модель уже отвечает.") }
        activeLocal = true
        defer { activeLocal = false }
        sink.yield(.route(route))
        if route.localBackend == .apple {
            try await AppleInference.run(prompt, settings, emit: emit)
        } else if route.localBackend == .mlx {
            try await MLX.run(prompt, settings, image: image, reasoningBudget: reasoningBudget, timeoutSeconds: timeoutSeconds, emit: emit)
        } else {
            try await Llama.run(prompt, settings, machine: runtime.device(), emit: emit)
        }
        guard bytes.withLock({ $0 }) > 0 else {
            if route.localBackend == .mlx, route.supportsReasoning, settings.reasoning == true { throw AILocalGenerationFailure.noFinalAnswer }
            throw AIError.response
        }
    }
}
