import SwiftUI
import AuraAI
import AuraVoice
import UniformTypeIdentifiers

// Swift 6.4 CLT ships the State wrapper but omits the new SwiftUIMacros plugin.
typealias ViewState<Value> = SwiftUI.State<Value>

extension Color {
    // Dynamic AppKit colors follow the system accent, contrast and appearance.
    static let aura = Color(nsColor: .controlAccentColor)
    static let donetSeparator = Color(nsColor: .separatorColor)
}

/// A small, static status mark. No idle timeline, animation or GPU canvas.
private struct PanelMark: View {
    let phase: Phase
    private var symbol: String {
        switch phase {
        case .idle: "text.cursor"
        case .listening: "waveform"
        case .thinking: "ellipsis"
        case .speaking: "speaker.wave.2"
        case .acting: "gearshape"
        case .approval: "hand.raised"
        case .failed: "exclamationmark.circle"
        }
    }
    var body: some View {
        Image(systemName: symbol)
            .font(.system(size: 18, weight: .medium))
            .foregroundStyle(phase == .failed || phase == .approval ? Color.orange : .secondary)
            .frame(width: 26, height: 32)
            .accessibilityHidden(true)
    }
}

struct SymbolButton: View {
    let symbol: String
    let help: String
    var prominent = false
    var action: () -> Void
    @ViewState private var hover = false
    init(_ symbol: String, _ help: String, prominent: Bool = false, action: @escaping () -> Void) {
        self.symbol = symbol; self.help = help; self.prominent = prominent; self.action = action
    }
    var body: some View {
        Group {
            if prominent {
                Button(action: action) {
                    Image(systemName: symbol).font(.system(size: 13, weight: .semibold))
                        .frame(minWidth: 14, minHeight: 17)
                }
                .buttonStyle(.borderedProminent)
                .buttonBorderShape(.roundedRectangle(radius: 7))
            } else {
                Button(action: action) {
                    Image(systemName: symbol).font(.system(size: 14, weight: .regular))
                        .foregroundStyle(.secondary)
                        .frame(width: 28, height: 28)
                        .background(Color.primary.opacity(hover ? 0.075 : 0), in: .rect(cornerRadius: 6))
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain).onHover { hover = $0 }
            }
        }
        .help(help).accessibilityLabel(help)
    }
}

extension AIMode {
    var title: String { switch self { case .local: "На Mac"; case .hybrid: "Гибрид"; case .cloud: "Облако" } }
    var icon: String { switch self { case .local: "laptopcomputer"; case .hybrid: "circle.lefthalf.filled"; case .cloud: "cloud" } }
}

struct Compose: View {
    @Bindable var state: Session
    var compact: Bool
    @FocusState private var focused: Bool
    @ViewState private var dropTargeted = false

    private func recordFocus(_ active: Bool) {
        if compact { state.compactComposerFocused = active }
        else { state.mainComposerFocused = active }
    }

    var body: some View {
        VStack(spacing: compact ? 0 : 8) {
            if state.draftImageVisible, let data = state.image, let image = NSImage(data: data) {
                HStack {
                    Image(nsImage: image).resizable().scaledToFit().frame(maxWidth: 120, maxHeight: 64).clipShape(.rect(cornerRadius: 6))
                    Text(state.imageMustStayLocal ? "Снимок области · только на Mac, без истории" :
                            state.privateMode ? "Изображение · только в этом сеансе" :
                            state.localOnly ? "Изображение · миниатюра сохранится на Mac" : "Изображение · миниатюра на Mac, облако только с подтверждением")
                        .font(.caption).foregroundStyle(.secondary)
                    Spacer()
                    SymbolButton("xmark", "Убрать изображение") { state.removeAttachment() }.disabled(state.approval != nil || state.busy)
                }.padding(.bottom, 8)
            }
            if state.loadingAttachment {
                HStack {
                    ProgressView().controlSize(.small)
                    Text("Загружаю изображение…").font(.caption).foregroundStyle(.secondary)
                    Spacer()
                    SymbolButton("xmark", "Отменить загрузку изображения") { state.removeAttachment() }
                }.padding(.bottom, 5)
            } else if !state.attachmentIssue.isEmpty {
                HStack {
                    Text(verbatim: state.attachmentIssue).font(.caption).foregroundStyle(.orange).lineLimit(2)
                    Spacer()
                    SymbolButton("xmark", "Закрыть предупреждение") { state.attachmentIssue = ""; state.resize?() }
                }.padding(.bottom, 5)
            }
            if let pending = state.voice.pendingPermission {
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text("macOS запрашивает «\(pending.title)». Если окно не появилось, откройте настройки.")
                        .font(.caption).foregroundStyle(.secondary).lineLimit(2)
                    Spacer(minLength: 0)
                    Button("Открыть «\(pending.title)»") { state.openCurrentPermissionSettings() }
                        .font(.caption).accessibilityIdentifier("permissionPendingSettings")
                }.padding(.bottom, 6)
            }
            if state.webSearchEnabled {
                ManualWebDraftInfo(state: state, compact: compact)
            } else if state.webAutoSearchEnabled {
                Label("Автопоиск · ответ на Mac", systemImage: "globe")
                    .font(.caption).foregroundStyle(Color.aura)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .lineLimit(1).padding(.bottom, 4)
                    .accessibilityIdentifier("webSearchMode")
            }
            HStack(spacing: 9) {
                if compact { PanelMark(phase: state.phase) }
                TextField(state.voice.starting ? "Подготовка микрофона…" :
                            state.voice.listening ? "Слушаю…" :
                            state.voice.finishing ? "Завершаю диктовку…" : "Сообщение или команда",
                          text: $state.request, axis: .vertical)
                    .font(.system(size: compact ? 18 : 16)).textFieldStyle(.plain).lineLimit(1...(compact ? 1 : 5))
                    .focused($focused).accessibilityIdentifier("prompt")
                    // A native text field can otherwise consume a Finder drop
                    // itself. The outer drop area also accepts the same types.
                    .onDrop(of: ImageIngress.dropTypes, isTargeted: nil) { providers in
                        state.receiveImageProviders(providers)
                    }
                    .onSubmit { state.submit() }
                    .onKeyPress(.return, phases: .down) { press in
                        if !press.modifiers.isEmpty { return .ignored }
                        state.submit()
                        return .handled
                    }
                    .disabled(state.approval != nil)
                if state.busy {
                    SymbolButton("stop.fill", "Прервать", prominent: true) { state.cancel() }
                } else if state.approval == nil {
                    SymbolButton(state.voice.finishing ? "hourglass" : state.voice.captureActive ? "stop.circle" : "mic",
                                 state.voice.finishing ? "Завершение диктовки" :
                                    state.voice.starting ? "Отменить запуск микрофона" :
                                    state.voice.listening ? "Завершить диктовку" : "Диктовка на Mac") { state.dictate() }
                        .disabled(state.voice.finishing)
                    if state.image != nil || !state.request.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                        SymbolButton("arrow.up", "Отправить", prominent: true) { state.submit() }
                            .disabled(state.voice.captureActive || state.loadingAttachment)
                            .background {
                                if CommandLine.arguments.contains("--ui-test") && CommandLine.arguments.contains("--ui-web-search") {
                                    WebSearchClickAnchor(kind: .send)
                                }
                            }
                    }
                }
            }
            .frame(minHeight: compact ? 52 : 35)
            HStack(spacing: compact ? 4 : 6) {
                Menu {
                    ForEach(AIMode.allCases, id: \.self) { mode in
                        Button { state.selectProcessingMode(mode) } label: {
                            Label(mode == .local ? "На Mac без сети" : mode.title, systemImage: mode.icon)
                        }
                        .disabled((state.busy || state.approval != nil) && mode != .local)
                    }
                    Divider()
                    Button("Настроить модели…") { state.openMain?(.models) }
                } label: {
                    let web = state.displaysWebRoute
                    Label(state.processingRouteLabel,
                          systemImage: web ? "globe" : (state.privateMode ? AIMode.local.icon : state.config.mode.icon)).font(.callout)
                }.menuStyle(.borderlessButton).tint(.primary).fixedSize()
                    .help("Где обрабатывать запросы").accessibilityLabel("Режим обработки запросов")
                    .accessibilityValue(state.processingRouteLabel).usabilityMark(.processing)
                    .disabled((state.busy || state.approval != nil) && !state.pendingWebOperation)
                ChatReasoningButton(state: state)
                WebSearchButton(state: state)
                SymbolButton("paperclip", "Прикрепить изображение (или перетащите / вставьте ⌘V)") { state.chooseImage(); state.resize?() }
                    .disabled(state.approval != nil || state.busy || state.loadingAttachment)
                if compact {
                    Menu {
                        Button("Распознать текст области") { state.chooseRegion(.ocr) }
                        Button("Прикрепить область к локальной модели") { state.chooseRegion(.vision) }
                    } label: { Image(systemName: "viewfinder") }
                        .menuStyle(.borderlessButton).fixedSize()
                        .help("Выбрать область открытого документного окна, только локально")
                        .accessibilityLabel("Выбрать область экрана")
                        .disabled(state.busy || state.approval != nil || state.image != nil || state.level == .consult)
                }
                Spacer()
                if state.queue.runningCount > 0 {
                    Button { state.openMain?(.jobs) } label: {
                        Label("\(state.queue.runningCount)", systemImage: "checklist")
                    }.buttonStyle(.plain).font(.caption)
                        .help("Открыть работающие задачи").accessibilityLabel("Задач в работе: \(state.queue.runningCount)")
                }
                Button { state.privateMode.toggle() } label: {
                    ViewThatFits(in: .horizontal) {
                        if !compact {
                            Label(state.privateMode ? "Приватно" : "Приватный режим", systemImage: state.privateMode ? "lock.fill" : "lock.open")
                                .fixedSize()
                        }
                        Image(systemName: state.privateMode ? "lock.fill" : "lock.open")
                            .frame(minWidth: 24, minHeight: 26)
                    }
                    .foregroundStyle(state.privateMode ? Color.aura : .secondary)
                    .contentShape(Rectangle())
                }.buttonStyle(.plain).font(.callout)
                    .accessibilityLabel("Приватный режим")
                    .accessibilityValue(state.privateMode ? "Включён" : "Выключен")
                    .help("Приватный режим. Переключение очищает текущий экран и приостанавливает задачи.")
                if compact {
                    Divider().frame(height: 13)
                    SymbolButton("square.and.pencil", "Новый диалог") { state.newThread() }
                    SymbolButton("arrow.up.left.and.arrow.down.right", "Открыть Donet") { state.openMain?(.chats) }
                }
            }.foregroundStyle(.secondary)
        }
        .onDrop(of: ImageIngress.dropTypes, isTargeted: $dropTargeted) { providers in
            state.receiveImageProviders(providers)
        }
        .onPasteCommand(of: ImageIngress.dropTypes) { providers in
            _ = state.receiveImageProviders(providers)
        }
        .overlay {
            if dropTargeted {
                RoundedRectangle(cornerRadius: 14).strokeBorder(Color.aura, style: StrokeStyle(lineWidth: 2, dash: [6,4]))
                    .allowsHitTesting(false)
            }
        }
        .onAppear { focused = true; recordFocus(focused) }
        .onChange(of: focused) { recordFocus(focused) }
        .onDisappear { recordFocus(false) }
        .designAnchor(.editor)
        .onChange(of: state.focus) { focused = true }
        .onChange(of: state.approval == nil) { if $1 { focused = true } }
        .onChange(of: state.voice.pendingPermission) { state.resize?() }
    }
}

/// NavigationSplitView asks its detail for a zero-width minimum size while
/// negotiating the window frame. A long wrapped consent must not make that
/// minimum taller than the screen. Measure it at the editor's *actual* width
/// in a scrollable strip, with a bounded fallback for accessibility sizing.
struct ComposerConsentStrip: View {
    @Bindable var state: Session
    let approval: Approval
    @ViewState private var contentHeight: CGFloat = 148
    var body: some View {
        ScrollView {
            InlineApprovalCard(state: state, approval: approval, compact: false)
                .onGeometryChange(for: CGFloat.self) { ceil($0.size.height) } action: { height in
                    if height.isFinite && height > 0 && abs(contentHeight - height) >= 1 { contentHeight = height }
                }
        }
        .frame(height: min(contentHeight, 316))
        .scrollBounceBehavior(.basedOnSize)
    }
}

/// A confirmation belongs to the action that needs it. Only an explicitly
/// authored, complete consent summary may collapse supporting details; an
/// unstructured command, cloud payload or file scope remains visible as-is.
struct InlineApprovalCard: View {
    @Bindable var state: Session
    let approval: Approval
    let compact: Bool
    @ViewState private var detailsOpen = false

    private var hasSummary: Bool { approval.essentialSummary?.isEmpty == false }

    var body: some View {
        VStack(alignment: .leading, spacing: 7) {
            Label(approval.title, systemImage: approval.webAutoConsent ? "globe" : "hand.raised")
                .font(.headline).accessibilityAddTraits(.isHeader)
            if hasSummary, let summary = approval.essentialSummary {
                Text(verbatim: summary)
                    .font(.callout).textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("approvalEssentialSummary")
                    .designAnchor(.summary, when: approval.webAutoConsent)
                if detailsOpen {
                    ApprovalScopeText(text: approval.details, limit: compact ? 110 : 134)
                        .designAnchor(.expandedDetails, when: approval.webAutoConsent)
                        .padding(.vertical, 2)
                }
            } else {
                ApprovalScopeText(text: approval.details, limit: compact ? 145 : 178)
            }
            HStack(spacing: 7) {
                if hasSummary {
                    Button {
                        detailsOpen.toggle()
                    } label: {
                        HStack(spacing: 4) {
                            Image(systemName: detailsOpen ? "chevron.down" : "chevron.right").font(.caption2)
                            Text("Подробнее")
                        }
                        .font(.caption).foregroundStyle(.secondary)
                        .padding(.vertical, 3).contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Подробнее")
                    .accessibilityValue(detailsOpen ? "Развернуто" : "Свернуто")
                    .accessibilityIdentifier("approvalFullDisclosure")
                    .designAnchor(.details, when: approval.webAutoConsent)
                }
                Spacer(minLength: 4)
                Button("Отмена") { state.cancel() }
                    .designAnchor(.cancel, when: approval.webAutoConsent)
                Button(approval.action) { state.confirm() }
                    .buttonStyle(.borderedProminent)
                    .accessibilityIdentifier(approval.webAutoConsent ? "webAutoConsentConfirm" : "genericApprovalConfirm")
                    .background {
                        if approval.webAutoConsent && CommandLine.arguments.contains("--ui-test") && CommandLine.arguments.contains("--ui-web-search") {
                            WebSearchClickAnchor(kind: .autoConsentConfirm)
                        }
                    }
            }.padding(.top, 2)
        }
        .padding(compact ? 5 : 12)
        .frame(minWidth: compact ? 0 : 335, maxWidth: compact ? .infinity : 520, alignment: .leading)
        .designAnchor(.consent, when: approval.webAutoConsent)
        .background {
            if !compact {
                RoundedRectangle(cornerRadius: 10).strokeBorder(Color.donetSeparator, lineWidth: 1)
                    .allowsHitTesting(false)
            }
        }
        .onGeometryChange(for: CGFloat.self) { ceil($0.size.height) } action: { height in
            if compact, approval.webAutoConsent, let summary = approval.essentialSummary {
                state.reportAutoApprovalHeight(height, summary: summary)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .contain)
    }
}

/// Short text naturally takes one or two rows. Long exact scopes can be read
/// in full without pushing the decision buttons out of the small panel.
private struct ApprovalScopeText: View {
    let text: String
    let limit: CGFloat
    @ViewState private var naturalHeight: CGFloat = 56
    var body: some View {
        ScrollView {
            Text(verbatim: text)
                .font(.callout).textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
                .onGeometryChange(for: CGFloat.self) { ceil($0.size.height) } action: { height in
                    if height.isFinite && height > 0 { naturalHeight = height }
                }
        }
        .frame(height: min(naturalHeight, limit))
        .scrollBounceBehavior(.basedOnSize)
        .accessibilityIdentifier("approvalExactDetails")
    }
}

struct Response: View {
    @Bindable var state: Session
    var compact = false
    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            if let approval = state.approval {
                if let preview = approval.webSearchPreview {
                    WebSearchApprovalCard(state: state, preview: preview, compact: compact).id(preview)
                } else {
                    InlineApprovalCard(state: state, approval: approval, compact: compact)
                        .id(approval.title + approval.details)
                }
            } else {
                HStack {
                    Text(state.model.isEmpty ? "Donet" : state.model)
                        .font(.subheadline.weight(.semibold)).foregroundStyle(.secondary).lineLimit(1)
                        .help(state.model.isEmpty ? "Donet" : state.model)
                    if state.busy { ProgressView().controlSize(.small) }
                    Spacer()
                    if !state.busy && !state.answer.isEmpty {
                        SymbolButton(state.voice.speaking ? "speaker.slash" : "speaker.wave.2", state.voice.speaking ? "Остановить чтение" : "Прочитать вслух") { state.speak() }
                        CopyAnswerButton(raw: state.answer)
                    }
                }.font(.callout)
                if !state.answer.isEmpty {
                    // During streaming, or for raw tool output, never reparse or reinterpret the text.
                    AnswerText(raw: state.answer, completed: !state.busy && state.issue.isEmpty &&
                        (state.webSearchTurn || (state.turns.last?.question == state.question && state.turns.last?.answer == state.answer))).equatable()
                }
                if let preview = state.webAutoTransportPreview {
                    WebAutoTransportSummary(preview: preview)
                }
                if !state.issue.isEmpty {
                    HStack(alignment: .firstTextBaseline, spacing: 7) {
                        Image(systemName: "exclamationmark.circle").foregroundStyle(.orange).accessibilityHidden(true)
                        Text(verbatim: state.issue).foregroundStyle(.primary).textSelection(.enabled)
                    }
                    if let permission = state.permissionGuidance {
                        Button("Открыть «\(permission.pane.title)»") { state.openCurrentPermissionSettings() }
                            .buttonStyle(.borderedProminent)
                            .accessibilityIdentifier("permissionSettings")
                    } else if state.isWeatherTurn {
                        Text("Отредактируйте вопрос или повторите отправку.").font(.caption).foregroundStyle(.secondary)
                    } else if state.webSearchTurn, state.webAttemptedQuery != nil {
                        WebSearchRecoveryActions(state: state)
                    } else {
                        HStack {
                            Button("Модели") { state.openMain?(.models) }
                            Button("Настройки") { state.openMain?(.settings) }
                        }
                    }
                } else if !state.status.isEmpty {
                    Text(state.status).foregroundStyle(.secondary).font(.caption)
                }
                if !state.webSources.isEmpty {
                    WebSourcesView(sources: state.webSources)
                }
                if state.webSearchTurn && !state.busy && state.issue.isEmpty, let query = state.webAttemptedQuery,
                   let fallback = WebSearchContext.browserFallback(query) {
                    Text("Если сведений недостаточно, уточните запрос или попробуйте английскую формулировку.")
                        .font(.caption).foregroundStyle(.secondary)
                    Link("Открыть обычный поиск в браузере", destination: fallback).font(.caption)
                        .help("Откроется DuckDuckGo с этим запросом. Donet не читает выдачу автоматически.")
                }
            }
        }.frame(maxWidth: .infinity, alignment: .leading)
    }
}

struct QuickPanel: View {
    @Bindable var state: Session
    var body: some View {
        VStack(spacing: 8) {
            if let approval = state.approval, approval.webAutoConsent {
                ScrollView {
                    InlineApprovalCard(state: state, approval: approval, compact: true)
                }
                .scrollBounceBehavior(.basedOnSize)
            } else if state.approval?.webSearchPreview != nil {
                // The review card already shows the full request. No duplicate
                // sent bubble or disabled editor taking up the small panel.
                ScrollView {
                    Response(state: state, compact: true)
                }
                .scrollIndicators(.visible)
                .scrollBounceBehavior(.basedOnSize)
            } else {
            Compose(state: state, compact: true)
            if state.expanded {
                Divider()
                ScrollViewReader { reader in
                    ScrollView {
                        VStack(alignment: .leading, spacing: 10) {
                            SentQuestion(text: state.question, preview: state.sentImagePreview, compact: true)
                            Response(state: state, compact: true)
                            Color.clear.frame(height: 1).id("end")
                        }.padding(.horizontal, 10).padding(.top, 5)
                    }.onChange(of: state.answer.count) { reader.scrollTo("end", anchor: .bottom) }
                }
            }
            }
        }.padding(.horizontal, 16).padding(.vertical, 12)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
            .background(Color(nsColor: .windowBackgroundColor), in: .rect(cornerRadius: 16))
            .overlay { RoundedRectangle(cornerRadius: 16).strokeBorder(Color.donetSeparator, lineWidth: 1).allowsHitTesting(false) }
            .padding(4)
    }
}
