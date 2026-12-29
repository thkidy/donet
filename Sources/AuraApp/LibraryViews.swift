import SwiftUI
import AuraAgent
import AuraMemory
import AuraTools
import AuraAI

struct ToolBrowser: View {
    @Bindable var state: Session
    @ViewState private var filter = ""
    private var matches: [ToolInfo] {
        let query = filter.trimmingCharacters(in: .whitespacesAndNewlines)
        return ToolKit.catalog.filter { query.isEmpty || ($0.title + " " + $0.description + " " + $0.example).localizedCaseInsensitiveContains(query) }
    }
    var body: some View {
        let results = matches
        Form {
            Section {
                TextField("Поиск команд", text: $filter)
                FolderRow(state: state)
                LabeledContent("Доступ", value: state.level.title)
            }
            Section("Выберите пример, проверьте команду и нажмите Return") {
                if results.isEmpty {
                    HStack {
                        Text("Команд с таким названием не найдено.").foregroundStyle(.secondary)
                        Spacer()
                        Button("Сбросить поиск") { filter = "" }
                    }
                }
                ForEach(results) { info in
                    HStack(spacing: 16) {
                        VStack(alignment: .leading, spacing: 5) {
                            HStack {
                                Text(info.title).fontWeight(.medium)
                                Text(info.risk.title).foregroundStyle(.secondary).font(.caption)
                            }
                            Text(info.description).foregroundStyle(.secondary)
                            Text(verbatim: info.example).font(.system(.callout, design: .monospaced)).textSelection(.enabled)
                        }
                        Spacer()
                        Button("Вставить") {
                            state.request = info.example
                            state.page = .chats
                            state.focus = UUID()
                        }.disabled(state.busy || state.approval != nil)
                    }.padding(.vertical, 4)
                }
            }
        }.formStyle(.grouped)
    }
}

struct Memories: View {
    @Bindable var state: Session
    @ViewState private var draft = Fact("")
    @ViewState private var search = ""
    @ViewState private var visible: [Fact] = []
    @ViewState private var pending: Fact?
    @ViewState private var searchRevision = UUID()
    @ViewState private var completedSearch: FactSearch?
    @ViewState private var searchError: String?

    private struct FactSearch: Equatable { let query: String; let revision: UUID }
    private var lookup: FactSearch {
        .init(query: search.trimmingCharacters(in: .whitespacesAndNewlines), revision: searchRevision)
    }
    private var displayed: [Fact] { lookup.query.isEmpty ? state.facts : (completedSearch == lookup ? visible : []) }
    private var canEdit: Bool { state.archive != nil && !state.privateMode && state.level != .consult }
    var body: some View {
        Form {
            Section("Память на этом Mac") {
                Text("Записывайте предпочтения, решения и проекты. Для этого также подходит команда «Запомни …». Подходящие заметки используются только в локальных ответах.").foregroundStyle(.secondary)
                if state.archive == nil {
                    Label("Локальная база недоступна. Новые записи сохранить нельзя.", systemImage: "exclamationmark.circle")
                } else if state.level == .consult {
                    HStack {
                        Text("В режиме консультаций память доступна для чтения.").foregroundStyle(.secondary)
                        Spacer()
                        Button("Настройки доступа") { state.page = .settings }
                    }
                }
                TextField("Что запомнить?", text: $draft.text, axis: .vertical).lineLimit(2...5).disabled(!canEdit)
                HStack {
                    Text("\(draft.text.count) / 2048").font(.caption).foregroundStyle(.secondary)
                    Spacer()
                    if state.facts.contains(where: { $0.id == draft.id }) { Button("Отменить правку") { draft = Fact("") } }
                    Button("Сохранить") {
                        let fact = draft
                        Task {
                            guard canEdit, let archive = state.archive else { return }
                            do {
                                try await archive.save(fact)
                                if draft == fact { draft = Fact("") }
                                await state.refresh()
                            } catch { if !state.privateMode { state.notices = error.localizedDescription } }
                        }
                    }.buttonStyle(.borderedProminent).disabled(!canEdit || draft.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || draft.text.count > 2048 || draft.text.utf8.count > 8192)
                }
            }
            Section("Записи · \(state.facts.count)") {
                TextField("Найти в памяти", text: $search)
                if state.archive != nil && displayed.isEmpty {
                    if lookup.query.isEmpty { Text("Пока нет записей").foregroundStyle(.secondary) }
                    else if completedSearch != lookup { Text("Ищу в заметках…").foregroundStyle(.secondary) }
                    else if let searchError { Text(verbatim: searchError).foregroundStyle(.secondary) }
                    else {
                        HStack {
                            Text("Совпадений нет").foregroundStyle(.secondary)
                            Spacer()
                            Button("Сбросить поиск") { search = "" }
                        }
                    }
                }
                ForEach(displayed) { fact in
                    HStack {
                        Text(verbatim: fact.text).textSelection(.enabled)
                        Spacer()
                        SymbolButton("pencil", "Редактировать") { draft = fact }.disabled(!canEdit)
                        SymbolButton("trash", "Удалить") { pending = fact }
                    }
                }
            }
        }.formStyle(.grouped)
        .task(id: lookup) { await load(lookup) }
        .onChange(of: state.facts) { if !lookup.query.isEmpty { searchRevision = UUID() } }
        .confirmationDialog("Удалить запись из памяти?", isPresented: Binding(get: { pending != nil }, set: { if !$0 { pending = nil } })) {
            Button("Удалить", role: .destructive) {
                guard let item = pending else { return }
                Task {
                    do {
                        try await state.archive?.removeFact(item.id)
                        if draft.id == item.id { draft = Fact("") }
                        await state.refresh()
                    } catch { state.notices = error.localizedDescription }
                }
            }
        }
    }

    private func load(_ target: FactSearch) async {
        guard !target.query.isEmpty, !state.privateMode, let archive = state.archive else {
            visible = []; completedSearch = nil; searchError = nil
            return
        }
        do {
            try await Task.sleep(for: .milliseconds(140))
            let result = try await archive.facts(matching: target.query)
            guard !Task.isCancelled, !state.privateMode, lookup == target else { return }
            visible = result; searchError = nil; completedSearch = target
        } catch {
            guard !Task.isCancelled, !state.privateMode, lookup == target else { return }
            visible = []; searchError = error.localizedDescription; completedSearch = target
        }
    }
}

struct Statistics: View {
    @Bindable var state: Session
    var body: some View {
        Form {
            Section("Оценка расходов API · UTC") {
                if state.spending.readable {
                    progress("Сегодня", state.spending.today, state.config.dailyLimit)
                    progress("За месяц", state.spending.month, state.config.monthlyLimit)
                    LabeledContent("Токенов за месяц", value: state.spending.tokens.formatted())
                    LabeledContent("В том числе зарезервировано", value: String(format: "$%.5f", state.spending.pending))
                } else { Text("Нет доступа к журналу расходов. Облачная отправка выключена.") }
                Button("Обновить") { Task { await state.refresh() } }
            }
            Section("Инструменты за этот запуск") {
                if state.logs.isEmpty { Text("Выполненных команд пока нет.").foregroundStyle(.secondary) }
                ForEach(state.logs) { log in
                    HStack {
                        Label(log.title, systemImage: log.success ? "checkmark.circle" : "xmark.circle")
                        Spacer()
                        Text(log.time, style: .time).foregroundStyle(.secondary)
                    }
                }
            }
        }.formStyle(.grouped).task { await state.refresh() }
    }
    func progress(_ title: String, _ amount: Double, _ limit: Double) -> some View {
        VStack(alignment: .leading) {
            LabeledContent(title, value: String(format: "$%.5f / $%.2f", amount, limit))
            ProgressView(value: min(1, max(0, amount / max(0.00001, limit))))
        }
    }
}

struct Jobs: View {
    @Bindable var state: Session
    let recurring: Bool
    @ViewState private var prompt = ""
    @ViewState private var kind = AgentKind.ask
    @ViewState private var trigger = AgentTrigger.hourly
    @ViewState private var scheduled = false
    @ViewState private var start = Date.now.addingTimeInterval(300)
    @ViewState private var confirm: Approval?
    @ViewState private var removal: UUID?
    var jobs: [AgentJob] { state.queue.jobs.reversed().filter { ($0.trigger != .once) == recurring } }
    var body: some View {
        Form {
            Section(recurring ? "Новое правило" : "Новая задача") {
                Picker("Сценарий", selection: $kind) {
                    ForEach(AgentKind.allCases.filter { !recurring || $0 != .workflow }) { Text($0.title).tag($0) }
                }.onChange(of: kind) { if kind == .ask && trigger == .onChange { trigger = .hourly } }
                if kind == .ask {
                    TextField("Опишите цель", text: $prompt, axis: .vertical).lineLimit(2...5)
                    Text("Локальная модель составит план, подготовит результат и проверит его. Цель и отчёт сохраняются на Mac. Не указывайте секреты.").foregroundStyle(.secondary)
                } else {
                    FolderRow(state: state)
                    Text("Используются файлы и локальный Git. Для проекта нужен уровень 3. Повторное исполнение кода требует уровня 4.").foregroundStyle(.secondary)
                }
                if kind == .workflow {
                    ProjectWorkflowForm(state: state)
                }
                if recurring {
                    Picker("Запускать", selection: $trigger) {
                        ForEach(AgentTrigger.allCases.filter { $0 != .once && (kind != .ask || $0 != .onChange) }) { Text($0.title).tag($0) }
                    }
                }
                if kind != .workflow && (!recurring || (trigger != .onChange && trigger != .onWake)) {
                    Toggle("Выбрать время старта", isOn: $scheduled)
                    if scheduled { DatePicker("Начало", selection: $start, in: Date.now...) }
                }
                if kind != .workflow {
                    HStack {
                    Text("Выполнение при открытой Donet. Во сне Mac задачи ждут пробуждения.").font(.caption).foregroundStyle(.secondary)
                    Spacer()
                    Button(recurring ? "Создать правило" : "Добавить") { add() }
                        .buttonStyle(.borderedProminent)
                        .disabled(kind == .ask ? prompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty : state.folder == nil)
                }
                }
                if let error = state.queue.errorMessage {
                    HStack {
                        Text(error).foregroundStyle(.orange)
                        Spacer()
                        SymbolButton("xmark", "Закрыть") { state.queue.errorMessage = nil }
                    }
                }
            }
            Section(recurring ? "Правила" : "Очередь и отчёты") {
                if jobs.isEmpty { Text(recurring ? "Нет автоматизаций" : "Очередь пуста").foregroundStyle(.secondary) }
                ForEach(jobs) { job in jobView(job) }
            }
        }.formStyle(.grouped)
        .alert("Подтвердить запуск?", isPresented: Binding(get: { confirm != nil }, set: { if !$0 { confirm = nil } }), presenting: confirm) { value in
            Button("Отмена", role: .cancel) {}
            Button(value.action) { value.run() }
        } message: { value in Text(value.details) }
        .confirmationDialog("Удалить задачу и её отчёт?", isPresented: Binding(get: { removal != nil }, set: { if !$0 { removal = nil } })) {
            Button("Удалить", role: .destructive) { if let removal { state.queue.remove(removal) } }
        }
    }

    func add() {
        let folder = state.folder
        let text = prompt
        let type = kind
        let cadence = recurring ? trigger : .once
        let date = scheduled && cadence != .onWake && cadence != .onChange ? start : .now
        guard type != .ask || !Privacy.sensitive(text) else { state.queue.errorMessage = "Уберите секретные данные."; return }
        authorize(type, folder, cadence) {
            do {
                try state.queue.add(kind: type, prompt: text, folder: folder, trigger: cadence, start: date, allowExecution: type.requiresExecution)
                prompt = ""
                state.queue.errorMessage = nil
            } catch { state.queue.errorMessage = error.localizedDescription }
        }
    }
    func authorize(_ kind: AgentKind, _ folder: URL?, _ trigger: AgentTrigger, workflow: [WorkflowAction]? = nil, _ block: @escaping @MainActor () -> Void) {
        if kind == .workflow, let workflow {
            let code = workflow.contains(where: \.executesCode)
            let ordered = workflow.enumerated().map { "\($0.offset + 1). \($0.element.title)" }.joined(separator: "\n")
            let warning = "\(folder?.path ?? "")\n\n\(ordered)" + (code ? "\nSwiftPM получит права пользователя и доступ к сети. Только для доверенного проекта." : "\nБез запуска кода проекта.")
            confirm = Approval(title: kind.title, details: warning, action: "Выполнить этот план", run: block)
            return
        }
        if !kind.requiresExecution { block(); return }
        let path = folder?.path ?? ""
        let warning = "\(kind.title) · \(trigger.title)\n\(path)\nSwiftPM, плагины и тесты получат права вашего пользователя и доступ к сети. Доверяйте только проверенному проекту." + (trigger == .once ? "" : "\nРазрешение охватывает будущие изменения кода до перезапуска Donet.")
        confirm = Approval(title: kind.title, details: warning, action: "Разрешить запуск", run: block)
    }
    func jobView(_ job: AgentJob) -> some View {
        VStack(alignment: .leading, spacing: 9) {
            HStack {
                Text(verbatim: job.title).fontWeight(.medium)
                Spacer()
                Text(job.state.title).foregroundStyle(.secondary)
            }
            HStack {
                Text("\(job.trigger.title) · запусков \(job.runs)").font(.caption)
                if let next = job.nextRun { Text(next.formatted(date: .abbreviated, time: .shortened)).font(.caption) }
                Spacer()
                if job.state == .running || job.state == .queued {
                    Button("Пауза") { state.queue.pause(job.id) }
                } else if job.state == .paused || job.state == .failed {
                    Button("Продолжить") {
                        authorize(job.kind, job.folder, job.trigger, workflow: job.workflow) { state.queue.resume(job.id, allowExecution: job.requiresReview) }
                    }
                }
                if job.state != .running {
                    Button("Сейчас") {
                        authorize(job.kind, job.folder, job.trigger, workflow: job.workflow) { state.queue.runNow(job.id, allowExecution: job.requiresReview) }
                    }
                }
                if [.running, .queued, .paused].contains(job.state) {
                    Button("Отменить") { state.queue.cancel(job.id) }
                }
                SymbolButton("trash", "Удалить") { removal = job.id }
            }
            DisclosureGroup("Отчёт и действия") {
                VStack(alignment: .leading, spacing: 10) {
                    if let actions = job.workflow {
                        Text(verbatim: actions.map(\.title).joined(separator: " → ")).font(.caption)
                    }
                    if !job.report.isEmpty { Text(verbatim: job.report).textSelection(.enabled) }
                    Text(verbatim: job.steps.joined(separator: "\n")).font(.caption).textSelection(.enabled).foregroundStyle(.secondary)
                }.frame(maxWidth: .infinity, alignment: .leading).padding(.top, 6)
            }
        }.padding(.vertical, 6)
    }
}
