import SwiftUI
import AuraAI
import AuraAgent
import AuraMemory
import AuraTools
import AuraVoice
import UserNotifications
import UniformTypeIdentifiers

struct Workspace: View {
    @Bindable var state: Session
    var body: some View {
        Group {
            if !state.onboarded { Welcome(state: state) }
            else {
                NavigationSplitView {
                    List(selection: Binding<Page?>(get: { state.page }, set: { if let value = $0 { state.page = value } })) {
                        Section("Donet") {
                            navigationRows([.chats, .jobs, .facts, .schedules])
                        }
                        Section("Управление") {
                            navigationRows([.models, .tools, .stats, .settings])
                        }
                        if !state.history.isEmpty && !state.privateMode {
                            Section("Недавние") {
                                ForEach(state.history.prefix(30)) { item in
                                    Button {
                                        Task { await state.select(item) }
                                    } label: {
                                        Text(verbatim: item.question).lineLimit(1).frame(maxWidth: .infinity, alignment: .leading)
                                            .foregroundStyle(state.thread == item.thread ? Color.aura : .secondary)
                                            .contentShape(Rectangle())
                                    }.buttonStyle(.plain).contextMenu {
                                        Button("Сводка этого диалога…") { summarySelection = item }
                                            .disabled(state.busy || state.approval != nil)
                                        Button("Удалить диалог", role: .destructive) {
                                            pendingRemoval = item
                                        }
                                    }
                                }
                            }
                        }
                    }
                    .listStyle(.sidebar)
                    .navigationSplitViewColumnWidth(min: 185, ideal: 206, max: 285)
                    .safeAreaInset(edge: .bottom) {
                        HStack(spacing: 6) {
                            Image(systemName: state.privateMode ? "lock.fill" : (state.displaysWebRoute ? "globe" : state.config.mode.icon))
                            Text(state.privateMode ? "Приватно" : state.processingRouteLabel)
                            Spacer(minLength: 3)
                            Text(state.shortcut.rawValue)
                                .help("Открыть быстрый запрос")
                        }
                        .font(.caption).foregroundStyle(.secondary)
                        .padding(.horizontal, 15).padding(.vertical, 12)
                    }
                } detail: {
                    VStack(spacing: 0) {
                        if !state.notices.isEmpty {
                            HStack {
                                Text(state.notices).foregroundStyle(.secondary)
                                Spacer()
                                SymbolButton("xmark", "Закрыть") { state.notices = "" }
                            }.padding(.horizontal, 24)
                        }
                        content
                    }
                    .navigationTitle(state.page.rawValue)
                    .toolbar {
                        if state.page == .chats, !state.privateMode, let current = state.history.first(where: { $0.thread == state.thread }) {
                            ToolbarItem {
                                Button { summarySelection = current } label: { Label("Сводка диалога", systemImage: "text.justify.left") }
                                    .disabled(state.busy || state.approval != nil)
                                    .help("Локальная сводка этого диалога")
                            }
                        }
                        ToolbarItem {
                            Button { state.page = .chats; state.newThread() } label: {
                                Label("Новый диалог", systemImage: "square.and.pencil")
                            }.keyboardShortcut("n").help("Новый диалог")
                        }
                    }
                }
                .confirmationDialog("Удалить диалог с этого Mac?", isPresented: Binding(get: { pendingRemoval != nil }, set: { if !$0 { pendingRemoval = nil } })) {
                    Button("Удалить", role: .destructive) {
                        guard let key = pendingRemoval?.thread else { return }
                        Task {
                            do {
                                if state.thread == key { state.newThread() }
                                try await state.archive?.removeThread(key)
                                await state.refresh()
                            } catch { state.notices = error.localizedDescription }
                        }
                    }
                }
            }
        }.tint(.aura).frame(minWidth: 810, minHeight: 580)
            .task { await state.refresh() }
            .sheet(item: $summarySelection) { item in
                if !state.privateMode { ConversationSummarySheet(state: state, item: item) }
            }
            .onChange(of: state.privateMode) { if state.privateMode { summarySelection = nil } }
    }
    @ViewState private var pendingRemoval: Turn?
    @ViewState private var summarySelection: Turn?
    @ViewBuilder private func navigationRows(_ pages: [Page]) -> some View {
        ForEach(pages) { item in
            Label(item.rawValue, systemImage: item.symbol)
                .symbolRenderingMode(.monochrome)
                .badge(item == .jobs ? state.queue.runningCount : 0)
                .tag(item)
                .padding(.vertical, 2)
                .designAnchor(.navigation(item))
        }
    }
    @ViewBuilder private var content: some View {
        if state.privateMode && [.jobs, .schedules, .facts, .stats].contains(state.page) {
            ContentUnavailableView("Приватный режим", systemImage: "lock", description: Text("Задачи приостановлены. Вернитесь в обычный режим, чтобы открыть этот раздел."))
        } else {
            switch state.page {
            case .chats: Chat(state: state)
            case .models: Models(state: state)
            case .settings: Preferences(state: state)
            case .tools: ToolBrowser(state: state)
            case .facts: Memories(state: state)
            case .jobs, .schedules: Jobs(state: state, recurring: state.page == .schedules).id(state.page)
            case .stats: Statistics(state: state)
            }
        }
    }
}

struct Welcome: View {
    @Bindable var state: Session
    @ViewState private var setup: LocalSetupRoute?
    var body: some View {
        VStack(alignment: .leading, spacing: 15) {
            Text("Donet").font(.caption.weight(.semibold)).foregroundStyle(.secondary)
            Text("Как вы хотите начать?").font(.largeTitle.weight(.semibold)).accessibilityAddTraits(.isHeader)
            Text("Выбор можно изменить в разделе «Модели». Пока вы выбираете, ничего не скачивается.").foregroundStyle(.secondary)
            Divider()
            option("Qwen на Mac", "Рекомендуемая локальная модель · до 8,22 ГБ + среда MLX", "desktopcomputer") { setup = .recommended }.usabilityMark(.recommended)
            option("У меня есть модель", "Выбрать папку MLX Safetensors без скачивания других весов", "folder") { setup = .imported }.usabilityMark(.imported)
            option("Подключить свой API-ключ", "Облачный провайдер · без установки MLX и модели", "key") {
                state.selectProcessingMode(.cloud); finish(.models)
            }.usabilityMark(.cloud)
            Divider()
            HStack {
                Label(state.shortcut.rawValue + " · быстрый запрос",systemImage:"keyboard").foregroundStyle(.secondary)
                Spacer()
                Button("Настроить позже") { finish(.chats) }.usabilityMark(.skip)
            }.font(.callout)
            if !state.shortcutError.isEmpty { Text(state.shortcutError).font(.caption).foregroundStyle(.secondary) }
        }.padding(28).frame(maxWidth:535).frame(maxWidth:.infinity,maxHeight:.infinity)
        .sheet(item:$setup) { route in LocalSetupView(state:state,route:route) { finish(.chats) } }
    }
    private func finish(_ page: Page) { state.page=page;state.onboarded=true }
    private func option(_ title: String, _ detail: String, _ symbol: String, _ action: @escaping () -> Void) -> some View {
        Button(action:action) {
            HStack(spacing:13) {
                Image(systemName:symbol).frame(width:24).foregroundStyle(Color.accentColor)
                VStack(alignment:.leading,spacing:3) { Text(title).font(.headline).foregroundStyle(.primary);Text(detail).font(.callout).foregroundStyle(.secondary) }
                Spacer();Image(systemName:"chevron.right").foregroundStyle(.tertiary)
            }.padding(.horizontal,8).padding(.vertical,6).frame(maxWidth:.infinity,alignment:.leading).contentShape(Rectangle())
        }.buttonStyle(.plain)
        .background(Color(nsColor:.controlBackgroundColor),in:RoundedRectangle(cornerRadius:7))
        .overlay { RoundedRectangle(cornerRadius:7).strokeBorder(Color.donetSeparator,lineWidth:1).allowsHitTesting(false) }
        .accessibilityLabel(title).accessibilityHint(detail)
    }
}

struct Chat: View {
    @Bindable var state: Session
    var body: some View {
        VStack(spacing: 0) {
            if state.turns.isEmpty && (!state.expanded ||
                (state.approval?.webAutoConsent == true && state.question.isEmpty && state.answer.isEmpty && state.issue.isEmpty && !state.busy)) {
                ScrollView {
                    VStack(alignment: .leading, spacing: 0) {
                        Text(state.privateMode ? "Приватный диалог" : "Новый диалог")
                            .font(.largeTitle.weight(.semibold))
                            .accessibilityAddTraits(.isHeader)
                        Text(state.privateMode ? "Только на этом Mac. Диалог не сохранится." :
                            "Напишите вопрос или вставьте команду из списка ниже.")
                            .font(.title3).foregroundStyle(.secondary).padding(.top, 6)
                        Text("Быстрые действия")
                            .font(.subheadline.weight(.semibold)).foregroundStyle(.secondary)
                            .padding(.top, 24).padding(.bottom, 6)
                        Divider().padding(.bottom, 4)
                        suggestion("Сведения о Mac", "laptopcomputer", "о системе")
                        suggestion("Узнать время", "clock", "который час").usabilityMark(.quickTime)
                        if !state.privateMode {
                            suggestion("Предложить правку кода", "chevron.left.forwardslash.chevron.right", "/patch ")
                            suggestion("Запомнить заметку", "bookmark", "Запомни ")
                        }
                    }
                    .frame(maxWidth: 510, alignment: .leading)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 24).padding(.vertical, 22)
                }
                .scrollBounceBehavior(.basedOnSize)
                .defaultScrollAnchor(.center, for: .alignment)
            } else {
                ScrollViewReader { reader in
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 18) {
                            ForEach(state.turns) { turn in
                                Group {
                                    SentQuestion(text: turn.question, preview: turn.imagePreview)
                                    if turn.id == state.turns.last?.id && state.approval == nil && !state.busy && turn.question == state.question && turn.answer == state.answer && state.issue.isEmpty {
                                        Response(state: state)
                                    } else {
                                        VStack(alignment: .leading, spacing: 10) {
                                            HStack {
                                                Text(turn.model).font(.subheadline.weight(.semibold)).foregroundStyle(.secondary)
                                                Spacer()
                                                CopyAnswerButton(raw: turn.answer)
                                            }
                                            AnswerText(raw: turn.answer, completed: true).equatable()
                                                .designAnchor(.completedAnswer)
                                            if let sources = turn.webSources { WebSourcesView(sources: sources) }
                                        }
                                    }
                                }
                            }
                            if state.approval?.webAutoConsent != true && state.expanded && (state.approval != nil || state.busy || state.turns.last?.answer != state.answer || state.turns.last?.question != state.question || !state.issue.isEmpty) {
                                if state.approval?.webSearchPreview == nil && !state.question.isEmpty {
                                    SentQuestion(text: state.question, preview: state.sentImagePreview)
                                }
                                Response(state: state)
                            }
                            Color.clear.frame(height: 1).id("last")
                        }.padding(.horizontal, 24).padding(.vertical, 20)
                    }
                    .defaultScrollAnchor(state.approval == nil ? .top : .bottom, for: .alignment)
                    .onAppear { reader.scrollTo("last", anchor: .bottom) }
                    .onChange(of: state.answer.count) { reader.scrollTo("last", anchor: .bottom) }
                    .onChange(of: state.turns.last?.id) { reader.scrollTo("last", anchor: .bottom) }
                    .onChange(of: state.approval != nil) { reader.scrollTo("last", anchor: .bottom) }
                }
            }
            if let approval = state.approval, approval.webAutoConsent {
                ComposerConsentStrip(state: state, approval: approval)
                    .id(approval.title + approval.details)
                    .padding(.horizontal, 20).padding(.top, 4)
            }
            if state.approval?.webSearchPreview == nil {
                Compose(state: state, compact: false)
                    .padding(.horizontal, 13).padding(.vertical, 10)
                    .background(Color(nsColor: .controlBackgroundColor), in: .rect(cornerRadius: 13))
                    .overlay {
                        RoundedRectangle(cornerRadius: 13)
                            .strokeBorder(Color.donetSeparator, lineWidth: 1)
                            .allowsHitTesting(false)
                    }
                    .padding(.horizontal, 20).padding(.top, 7).padding(.bottom, 17)
            }
        }.frame(maxWidth: 800).frame(maxWidth: .infinity, maxHeight: .infinity)
    }
    private func suggestion(_ title: String, _ symbol: String, _ request: String) -> some View {
        ChatStartAction(title: title, symbol: symbol) { state.request = request; state.focus = UUID() }
            .disabled(state.approval != nil)
    }
}

/// These are suggestions to insert, never commands executed by clicking the row.
private struct ChatStartAction: View {
    let title: String
    let symbol: String
    let action: () -> Void
    @ViewState private var hovered = false
    var body: some View {
        Button(action: action) {
            HStack(spacing: 10) {
                Image(systemName: symbol).foregroundStyle(.secondary).frame(width: 19)
                Text(title)
                Spacer(minLength: 8)
                Image(systemName: "arrow.down.left")
                    .font(.caption2).foregroundStyle(.secondary)
            }
            .padding(.horizontal, 7).frame(minHeight: 31)
            .background(Color.primary.opacity(hovered ? 0.055 : 0), in: .rect(cornerRadius: 5))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain).onHover { hovered = $0 }
        .accessibilityLabel(title)
        .accessibilityHint("Вставить в поле сообщения без отправки")
        .help("Вставить команду")
    }
}

/// Separate dependency keys: changing a generation slider or a provider tariff
/// is not a reason to stat the model checkpoint or query the Keychain.
struct ModelCheckID: Equatable {
    let files: ReasoningProbeKey
    let revision: UUID
}

struct CredentialAddress: Equatable {
    let provider: AIProvider
    let url: String
    init?(_ settings: AISettings) {
        guard let url = settings.cloudURL else { return nil }
        provider = settings.provider
        self.url = url.absoluteString
    }
}

struct Models: View {
    @Bindable var state: Session
    @ViewState private var localStatus = ""
    @ViewState private var appleStatus = ""
    @ViewState private var fileRevision = UUID()
    @ViewState private var checkedFiles: ModelCheckID?
    @ViewState private var localMLX: LocalMLXModelInfo?
    @ViewState private var localSetup: LocalSetupRoute?

    private var fileCheck: ModelCheckID { ModelCheckID(files: ReasoningProbeKey(state.config), revision: fileRevision) }
    private var currentMLX: LocalMLXModelInfo? { checkedFiles == fileCheck ? localMLX : nil }

    private var modeExplanation: String {
        switch state.config.mode {
        case .local: "Модель отвечает на Mac. Для обычного диалога не нужны интернет и ключ API."
        case .hybrid: "Donet выбирает между Mac и облаком. Вы увидите запрос и оценку стоимости до отправки провайдеру."
        case .cloud: "Сначала настройте свой API. Каждый облачный запрос требует подтверждения; приватные данные остаются на Mac."
        }
    }
    var body: some View {
        Form {
            Section {
                Picker("Обработка запросов", selection: Binding(get: { state.config.mode }, set: { state.selectProcessingMode($0) })) {
                    ForEach(AIMode.allCases, id: \.self) { mode in Text(mode.title).tag(mode) }
                }.pickerStyle(.segmented)
                Text(modeExplanation).font(.callout).foregroundStyle(.secondary)
            }
            if state.config.mode == .cloud {
                cloudSection
            } else {
                localSection
                cloudSection
            }
            Section("Генерация") {
                Text("Рассуждения доступны для совместимой локальной Qwen и включаются рядом с полем ввода. Скрытые рассуждения не показываются. Для неподдерживаемых моделей параметр не используется.")
                    .foregroundStyle(.secondary).font(.callout)
                Stepper("Максимум токенов в ответе · \(state.config.maxOutputTokens)", value: $state.config.maxOutputTokens, in: 64...4096, step: 64)
                Slider(value: $state.config.temperature, in: 0...2, step: 0.1) { Text("Температура · \(state.config.temperature, specifier: "%.1f")") }
            }
            Section("Бюджет в долларах США · UTC") {
                amount("Дневной лимит", $state.config.dailyLimit)
                amount("Месячный лимит", $state.config.monthlyLimit)
                amount("Ввод за 1 млн токенов", $state.config.inputPrice)
                amount("Вывод за 1 млн токенов", $state.config.outputPrice)
                Text("Проверьте тариф при смене модели. Фактическое списание определяет провайдер.").foregroundStyle(.secondary)
            }
        }.formStyle(.grouped)
        .task(id: state.config.mode == .cloud ? nil : fileCheck) { if state.config.mode != .cloud { await checkFiles() } }
        .sheet(item:$localSetup) { route in
            LocalSetupView(state:state,route:route) { state.page = .chats }
        }

    }
    private var localSection: some View {
        Section("На этом Mac") {
            Picker("Локальная модель", selection: $state.config.localModel) {
                Text(currentMLX?.name ?? "Своя модель · MLX").tag(AILocalModel.mlx)
                Text("Автоматически · сначала MLX").tag(AILocalModel.automatic)
                Text("Apple Foundation Models").tag(AILocalModel.apple)
                Text("llama.cpp · GGUF").tag(AILocalModel.llama)
            }
            if state.config.localModel == .mlx || state.config.localModel == .automatic {
                fileRow("Python с mlx-vlm", $state.config.mlxPythonPath)
                fileRow("Папка модели MLX", $state.config.mlxModelPath, directory: true)
                if let info = currentMLX {
                    LabeledContent("Модель", value: info.name)
                    LabeledContent("Веса", value: ByteCountFormatter.string(fromByteCount: Int64(clamping: info.size), countStyle: .file))
                    LabeledContent("Контекст на Mac", value: "\(info.contextLimit) токенов")
                    LabeledContent("Изображения", value: info.supportsImages ? "Поддерживаются моделью" : "Только текст")
                    LabeledContent("Рассуждения", value: info.supportsReasoning ? "Поддерживаются" : "Не подтверждены")
                }
                Text("Выберите полную локальную папку чат-модели MLX Safetensors: Qwen2/3/3.5, Qwen-VL, Llama, Mistral или Gemma 2. Стандартные 4/6/8-битные MLX-веса поддерживаются; совместимость зависит от чекпойнта и установленной версии mlx-vlm. Модели не скачиваются автоматически.")
                    .foregroundStyle(.secondary).font(.callout)
                HStack {
                    Button("Настроить Qwen на Mac…") { localSetup = .recommended }
                    Button("Подключить свою модель…") { localSetup = .imported }
                }.disabled(state.busy || state.privateMode)
                Text("Проверка читает только метаданные и файлы. Первый локальный ответ подтверждает фактическую совместимость. Веса загружаются по запросу и выгружаются после ответа, без сети.")
                    .foregroundStyle(.secondary).font(.caption)
            }
            if state.config.localModel == .apple || state.config.localModel == .automatic {
                LabeledContent("Apple", value: checkedFiles == fileCheck ? appleStatus : "Проверяю…")
            }
            if state.config.localModel == .llama {
                fileRow("Движок", $state.config.llamaPath)
                fileRow("Модель GGUF", $state.config.ggufPath)
                Text("Прежний backend доступен только при ручной установке и явном выборе. Автоматическая модель не переключается на GGUF.")
                    .font(.callout).foregroundStyle(.secondary)
            }
            HStack {
                Text(checkedFiles == fileCheck ? localStatus : "Проверяю локальную модель…").foregroundStyle(.secondary)
                Spacer()
                Button("Проверить файлы") { fileRevision = UUID() }.disabled(checkedFiles != fileCheck)
            }
        }
    }

    private var cloudSection: some View { CloudSetupSection(state: state) }
    private func checkFiles() async {
        let check = fileCheck
        var settings = state.config
        // This checks only local readiness, not the user's generation or API parameters.
        settings.mode = .local
        settings.maxOutputTokens = 128
        settings.temperature = 0.7
        let inspection: LocalMLXModelInspection?
        if settings.localModel == .mlx || settings.localModel == .automatic {
            inspection = await state.engine.inspectMLX(settings: settings)
        } else { inspection = nil }
        guard !Task.isCancelled, check == fileCheck else { return }
        let local = await state.engine.plan(prompt: "Привет", settings: settings)
        guard !Task.isCancelled, check == fileCheck else { return }
        localMLX = inspection?.info
        localStatus = local.available ? "Локальный маршрут · " + local.model : local.reason
        appleStatus = AIEngine.appleStatus
        checkedFiles = check
    }
    func fileRow(_ title: String, _ value: Binding<String>, directory: Bool = false) -> some View {
        HStack {
            Text(title)
            Spacer()
            Text(value.wrappedValue.isEmpty ? "Не выбрано" : URL(fileURLWithPath: value.wrappedValue).lastPathComponent).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle).help(value.wrappedValue)
            Button("Выбрать…") {
                let panel = NSOpenPanel()
                panel.canChooseDirectories = directory
                panel.canChooseFiles = !directory
                if panel.runModal() == .OK, let path = panel.url?.path { value.wrappedValue = path }
            }
        }
    }
    func amount(_ title: String, _ value: Binding<Double>) -> some View {
        TextField(title, value: value, format: .number.precision(.fractionLength(0...6))).multilineTextAlignment(.trailing)
    }
}

struct Preferences: View {
    @Bindable var state: Session
    @ViewState private var confirmDelete = false
    var body: some View {
        Form {
            Section("Быстрый доступ") {
                Picker("Окно Donet", selection: $state.shortcut) {
                    ForEach(Shortcut.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                }
                if !state.shortcutError.isEmpty { Text(state.shortcutError).foregroundStyle(.orange) }
                Text("Удерживайте сочетание для диктовки. Отпустите, проверьте текст и нажмите Return.").foregroundStyle(.secondary)
                Toggle("Уведомлять о завершении задач", isOn: Binding(get: { state.notifyOnFinish }, set: { enabled in
                    if enabled {
                        Task {
                            do {
                                state.notifyOnFinish = try await UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound])
                                if !state.notifyOnFinish { state.notices = "Уведомления выключены в macOS." }
                            } catch { state.notices = error.localizedDescription }
                        }
                    } else { state.notifyOnFinish = false }
                }))
            }
            Section("Доступ") {
                Picker("Уровень автономности", selection: $state.level) {
                    ForEach(Autonomy.allCases, id: \.rawValue) { Text("\($0.rawValue) · \($0.title)").tag($0) }
                }
                FolderRow(state: state)
                Text("Уровень 3 открывает подтверждаемые действия с файлами и разовые сборки. На уровне 4 доступны повторные сборки и быстрые команды.").foregroundStyle(.secondary)
                Toggle("Приватный режим", isOn: $state.privateMode)
                Text("История и память отключаются. Обработка только на Mac. При переключении текущий экран очищается, задачи нужно возобновить вручную.").foregroundStyle(.secondary)
            }
            Section("Голос на Mac") {
                Picker("Язык диктовки и чтения", selection: $state.language) {
                    Text("Русский").tag("ru-RU")
                    Text("English").tag("en-US")
                }.onChange(of: state.language) { state.voiceID = "" }
                    .disabled(state.voice.assets.installing)
                WakeCommandSettings(state: state)
                LocalSpeechSettings(state: state)
                Picker("Голос", selection: $state.voiceID) {
                    Text("Системный").tag("")
                    ForEach(Voice.voices(state.language), id: \.identifier) { Text($0.name + " · " + $0.language).tag($0.identifier) }
                }
                Slider(value: $state.rate, in: 0.3...0.65, step: 0.01) { Text("Темп") }
                Button(state.voice.speaking ? "Прервать" : "Послушать голос") {
                    if state.voice.speaking { state.voice.stop() }
                    else { state.voice.read(state.language == "ru-RU" ? "Привет. Я Донет." : "Hello, I'm Donet.", language: state.language, voice: state.voiceID, rate: state.rate) }
                }
            }
            Section("Данные на Mac") {
                HStack {
                    Button("Экспорт в JSON…") { export() }
                    Spacer()
                    Button("Удалить историю и память…", role: .destructive) { confirmDelete = true }
                }.disabled(state.privateMode || state.busy || state.archive == nil)
                Text("Файл экспорта содержит открытый текст и сохранённые миниатюры изображений. Задачи и ключи API удаляются отдельно.").foregroundStyle(.secondary)
            }
        }.formStyle(.grouped)
            .confirmationDialog("Безвозвратно удалить все диалоги и записи памяти?", isPresented: $confirmDelete) {
                Button("Удалить всё", role: .destructive) {
                    state.newThread()
                    Task {
                        do { try await state.archive?.clear(); await state.refresh() }
                        catch { state.notices = error.localizedDescription }
                    }
                }
            }
    }
    func export() {
        let panel = NSSavePanel()
        panel.nameFieldStringValue = "Donet.json"
        panel.allowedContentTypes = [.json]
        panel.allowsOtherFileTypes = false
        panel.message = "Выберите папку вне хранилища Donet. Экспорт не зашифрован."
        guard panel.runModal() == .OK, let url = panel.url, let archive = state.archive else { return }
        Task {
            do {
                try await archive.export(to: url)
                if !state.privateMode { state.notices = "Экспорт сохранён: " + url.lastPathComponent }
            }
            catch { state.notices = error.localizedDescription }
        }
    }
}

struct WakeCommandSettings: View {
    @Bindable var state: Session

    var body: some View {
        VStack(alignment: .leading, spacing: 7) {
            Toggle(WakeControl.title, isOn: Binding(get: { state.wake.enabled },
                                                    set: { state.wake.setEnabled($0) }))
                .toggleStyle(.switch)
                .accessibilityIdentifier("wakeCommandToggle")
                .background {
                    if CommandLine.arguments.contains("--ui-test") && CommandLine.arguments.contains("--ui-wake") {
                        WakeToggleTestAnchor()
                    }
                }
            Text("По умолчанию выключен. Если включить, Donet ждёт имя «Донет» (Donet по-английски) на Mac, пока программа запущена, и продолжает ждать после закрытия панели или следующего запуска приложения. Значок микрофона в строке меню показывает активное слушание; выключите режим здесь или в меню в любой момент.")
                .font(.caption).foregroundStyle(.secondary)
            Text("Микрофон приостанавливается при открытой панели, приватном режиме, работе Donet, сне или блокировке. Речь не сохраняется и не передаётся в облако.")
                .font(.caption).foregroundStyle(.secondary)
            Text(verbatim: state.wake.status.title)
                .foregroundStyle(state.wake.status == .listening ? Color.aura : .secondary)
                .accessibilityIdentifier("wakeCommandStatus")
            if case .failed(let message) = state.wake.status {
                Text(verbatim: message).font(.caption).foregroundStyle(.orange).textSelection(.enabled)
            }
            if let issue = state.wake.permissionIssue {
                Text(verbatim: issue.message).font(.caption).foregroundStyle(.orange)
                Button("Открыть «\(issue.kind.title)»…") { state.openWakePermissionSettings() }
            }
            if state.wake.enabled && state.wake.status.fault {
                Button("Повторить") { state.wake.retry() }
            }
        }
    }
}

/// Only an explicit confirmation starts a system-managed model download.
struct LocalSpeechSettings: View {
    @Bindable var state: Session
    @ViewState private var confirmDownload = false
    @ViewState private var requestedLanguage = "ru-RU"

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Локальная диктовка").font(.subheadline.weight(.medium))
            Text("Русский и английский распознаются на Mac. Выбранная модель отвечает на полученный текст; для распознавания речи используются отдельные ресурсы macOS.")
                .font(.caption).foregroundStyle(.secondary)
            if state.voice.assets.installing {
                if let fraction = state.voice.assets.fraction {
                    ProgressView(value: min(1, max(0, fraction)))
                } else {
                    ProgressView().controlSize(.small)
                }
                Button("Отменить подготовку") { state.voice.assets.cancelInstall() }
            } else {
                HStack {
                    Button("Проверить готовность") {
                        let language = state.language
                        Task { await state.voice.assets.check(language: language) }
                    }.accessibilityIdentifier("checkLocalDictation")
                    Button("Подготовить локальную диктовку…") {
                        requestedLanguage = state.language
                        confirmDownload = true
                    }.accessibilityIdentifier("installLocalDictation")
                }
                .disabled(state.voice.captureActive || state.voice.speaking)
            }
            if state.voice.assets.language == state.language && !state.voice.assets.message.isEmpty {
                Text(verbatim: state.voice.assets.message)
                    .font(.caption).foregroundStyle(.secondary).textSelection(.enabled)
                    .accessibilityIdentifier("localDictationStatus")
            }
        }
        .confirmationDialog("Подготовить локальную диктовку?", isPresented: $confirmDownload) {
            Button("Загрузить ресурсы macOS") {
                state.voice.assets.install(language: requestedLanguage)
            }
            Button("Отмена", role: .cancel) {}
        } message: {
            Text("macOS скачает недостающие ресурсы распознавания речи для выбранного языка. Размер определяет система; может потребоваться интернет и свободное место. Запись микрофона и передача аудио не выполняются.")
        }
    }
}

struct FolderRow: View {
    @Bindable var state: Session
    var body: some View {
        HStack {
            Text("Рабочая папка")
            Spacer()
            Text(state.folder?.lastPathComponent ?? "Не выбрана").lineLimit(1).foregroundStyle(.secondary).help(state.folder?.path ?? "")
            Button("Выбрать…") { state.chooseFolder() }
            if state.folder != nil { Button("Отозвать") { state.folder = nil } }
        }
    }
}
