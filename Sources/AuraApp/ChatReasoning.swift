import SwiftUI
import AuraAI

/// The model identity and installation paths are sufficient for the cheap
/// capability probe. Changing temperature, prompt, reasoning or cloud settings
/// must not continuously recheck model files.
struct ReasoningProbeKey: Equatable {
    let model: AILocalModel
    let python: String
    let mlx: String
    let llama: String
    let gguf: String

    init(_ settings: AISettings) {
        model = settings.localModel
        python = settings.mlxPythonPath
        mlx = settings.mlxModelPath
        llama = settings.llamaPath
        gguf = settings.ggufPath
    }
}

enum ChatReasoningAvailability: Equatable {
    case available, checking, unsupported, cloud, busy

    var canEdit: Bool { self == .available }

    var explanation: String {
        switch self {
        case .available:
            "Только для локальной Qwen. В гибридном режиме применяется, если запрос обрабатывает Qwen на Mac. Маршрут запроса не меняется. Ответ может занять больше времени; скрытые рассуждения не отображаются."
        case .checking:
            "Проверка установленной Qwen на Mac."
        case .unsupported:
            "Для выбранной модели режим рассуждений Qwen недоступен. В разделе «Модели» можно проверить локальную Qwen; сохранённая настройка не меняется."
        case .cloud:
            "Основной маршрут — облако. Параметр применяется только при локальном ответе Qwen. Сохранённая настройка не меняется."
        case .busy:
            "Изменить рассуждения можно после завершения или отмены текущего запроса."
        }
    }
}

extension Session {
    func reasoningAvailability(qwenSupported: Bool?) -> ChatReasoningAvailability {
        if busy || approval != nil { return .busy }
        // Private mode and region/image-only requests are forced local by the
        // existing submit route, regardless of the configured cloud mode.
        let autoImage = image != nil && request.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        if !webSearchEnabled && config.mode == .cloud && !privateMode && !imageMustStayLocal && !autoImage { return .cloud }
        if !webSearchEnabled && config.localModel == .apple { return .unsupported }
        guard let qwenSupported else { return .checking }
        return qwenSupported ? .available : .unsupported
    }

    /// Same persistent setting used by previous builds. Do not switch the
    /// model, route, provider or input, or alter fixed planner/summary options.
    @discardableResult
    func toggleChatReasoning(qwenSupported: Bool) -> Bool {
        guard reasoningAvailability(qwenSupported: qwenSupported).canEdit else { return false }
        config.reasoning = !(config.reasoning == true)
        return true
    }
}

/// The same compact toggle is used in both Compose views. A text+icon label
/// collapses to brain + status glyph only on a narrow toolbar; accessibility
/// and the tooltip always expose the complete label and saved state.
struct ChatReasoningButton: View {
    @Bindable var state: Session
    @ViewState private var checkedKey: ReasoningProbeKey?
    @ViewState private var qwenSupported: Bool?
    @ViewState private var hovered = false

    private var effectiveSettings: AISettings { state.webSearchEnabled ? state.webSearchSettings : state.config }
    private var key: ReasoningProbeKey { ReasoningProbeKey(effectiveSettings) }
    private var support: Bool? { checkedKey == key ? qwenSupported : nil }

    var body: some View {
        let availability = state.reasoningAvailability(qwenSupported: support)
        let enabled = availability.canEdit
        let on = state.config.reasoning == true
        let stateText = on ? "Включены" : "Выключены"
        let tint = on && enabled ? Color.aura : Color.secondary
        Button {
            _ = state.toggleChatReasoning(qwenSupported: support == true)
        } label: {
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 4) {
                    Image(systemName: "brain")
                    Text("Рассуждения")
                    if on { Image(systemName: "checkmark").font(.caption2.weight(.semibold)) }
                }.fixedSize()
                HStack(spacing: 3) {
                    Image(systemName: "brain")
                    if on { Image(systemName: "checkmark").font(.caption2.weight(.semibold)) }
                }.fixedSize()
            }
            .font(.callout)
            .foregroundStyle(tint)
            .padding(.horizontal, 5)
            .frame(minWidth: 28, minHeight: 27)
            .background(on && enabled ? Color.aura.opacity(0.11) : Color.primary.opacity(hovered ? 0.055 : 0),
                        in: .rect(cornerRadius: 5))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain).onHover { hovered = $0 }
        .disabled(!enabled)
        .background {
            if CommandLine.arguments.contains("--ui-test") && CommandLine.arguments.contains("--ui-reasoning") {
                ReasoningClickAnchor()
            }
        }
        .help("Сложные рассуждения · \(stateText.lowercased()). \(availability.explanation)")
        .accessibilityIdentifier("chatReasoning")
        .accessibilityLabel("Сложные рассуждения Qwen")
        .accessibilityValue(enabled ? stateText : "\(stateText), сохранённая настройка; недоступно")
        .accessibilityHint(availability.explanation)
        .task(id: key) {
            let currentKey = key
            let supported = await state.engine.supportsQwenReasoning(settings: effectiveSettings)
            guard !Task.isCancelled, key == currentKey else { return }
            checkedKey = currentKey
            qwenSupported = supported
        }
    }
}
