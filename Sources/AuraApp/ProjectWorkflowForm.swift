import SwiftUI
import AuraAgent
import AuraAI
import AuraMemory

/// One-shot plan builder. No tools run in this view or while Qwen drafts a proposal.
struct ProjectWorkflowForm: View {
    @Bindable var state: Session
    @ViewState private var goal = ""
    @ViewState private var offerCode = false
    @ViewState private var manual: Set<WorkflowAction> = [.inventory, .diff]
    @ViewState private var draft: WorkflowDraft?
    @ViewState private var asking = false
    @ViewState private var task: Task<Void, Never>?
    @ViewState private var nonce = UUID()
    @ViewState private var error: String?

    private var canPlan: Bool {
        state.folder != nil && !state.privateMode && state.level.rawValue >= 3 &&
        !state.busy && !state.queue.draftingWorkflow && !goal.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }
    private var allowCode: Bool { offerCode && !state.localOnly }
    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            TextField("Цель, например: посчитай файлы и покажи статистику изменений", text: $goal, axis: .vertical)
                .lineLimit(1...4)
            Text("Qwen3.5 9B MLX видит только эту цель. До подтверждения ни один шаг не выполнится. Цель и отчёт утверждённой задачи останутся в очереди на этом Mac.")
                .font(.caption).foregroundStyle(.secondary)
            if !state.localOnly {
                Toggle("Разрешить предлагать сборку и тесты", isOn: $offerCode)
            } else {
                Text("В режиме «На Mac» запуск кода проекта исключён; доступны чтение статистики и локальное объяснение.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            HStack {
                Button("Предложить шаги локально") { prepare(usingModel: true) }.disabled(!canPlan)
                if task != nil { ProgressView().controlSize(.small); Button("Отменить подготовку") { reset() } }
            }
            DisclosureGroup("Выбрать шаги вручную") {
                VStack(alignment: .leading, spacing: 5) {
                    ForEach(WorkflowAction.allCases.filter { allowCode || !$0.executesCode }) { action in
                        Toggle(action.title, isOn: Binding(get: { manual.contains(action) }, set: { selected in
                            if selected { manual.insert(action) } else { manual.remove(action) }
                            reset()
                        }))
                    }
                    Button("Предпросмотр выбранных шагов") { prepare(usingModel: false) }
                        .disabled(!canPlan || manual.isEmpty)
                }
            }
            if let draft {
                GroupBox("План · пока не выполняется") {
                    VStack(alignment: .leading, spacing: 7) {
                        Text(verbatim: draft.preview).textSelection(.enabled)
                        Button("Подтвердить этот план…") { asking = true }.buttonStyle(.borderedProminent)
                        Text("При первой ошибке выполнение остановится. Изменять файлы или выбирать другие команды план не может.")
                            .font(.caption).foregroundStyle(.secondary)
                    }.frame(maxWidth: .infinity, alignment: .leading).padding(4)
                }
            }
            if let error { Text(verbatim: error).foregroundStyle(.orange) }
        }
        .onChange(of: goal) { reset() }
        .onChange(of: offerCode) {
            if !offerCode { manual = manual.filter { !$0.executesCode } }
            reset()
        }
        .onChange(of: state.folder) { reset() }
        .onChange(of: state.privateMode) { reset() }
        .onChange(of: state.config.mode) { offerCode = false; reset() }
        .onChange(of: state.level) { reset() }
        .onDisappear { reset() }
        .alert("Выполнить ровно этот план один раз?", isPresented: $asking, presenting: draft) { proposed in
            Button("Отмена", role: .cancel) { }
            Button("Выполнить") {
                do {
                    _ = try state.queue.addWorkflow(proposed, confirmed: true)
                    goal = ""; reset()
                } catch { self.error = error.localizedDescription }
            }
        } message: { proposed in Text(verbatim: proposed.preview) }
    }

    private func reset() {
        nonce = UUID()
        task?.cancel()
        task = nil
        asking = false
        draft = nil
        error = nil
    }
    private func prepare(usingModel: Bool) {
        reset()
        guard canPlan, let folder = state.folder else { return }
        let purpose = goal
        guard !Privacy.sensitive(purpose) else { error = "Уберите секретные данные."; return }
        let code = allowCode
        let selected = WorkflowAction.allCases.filter { manual.contains($0) && (code || !$0.executesCode) }
        let identifier = nonce
        if !usingModel {
            do { draft = try state.queue.manualWorkflow(goal: purpose, folder: folder, actions: selected, allowCode: code) }
            catch { self.error = error.localizedDescription }
            return
        }
        task = Task {
            do {
                let result = try await state.queue.proposeWorkflow(goal: purpose, folder: folder, allowCode: code)
                guard !Task.isCancelled, nonce == identifier else { return }
                draft = result
            } catch { if !Task.isCancelled, nonce == identifier { self.error = error.localizedDescription } }
            if nonce == identifier { task = nil }
        }
    }
}
