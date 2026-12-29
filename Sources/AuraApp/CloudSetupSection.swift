import SwiftUI
import AuraAI

/// No secret-bearing properties. Status and suggestions use local validation only.
enum CloudSetupGuide {
    @MainActor static func sampleDraft(_ state: Session) -> Bool {
        // Defined on the main actor by the caller; never consume an attachment, existing draft or approval.
        state.config.mode == .cloud && !state.privateMode && !state.busy && state.approval == nil &&
        state.request.isEmpty && state.image == nil && !state.loadingAttachment &&
        !state.webSearchEnabled && !state.webAutoSearchEnabled
    }

    @MainActor @discardableResult
    static func openExample(_ state: Session) -> Bool {
        guard sampleDraft(state) else { return false }
        state.request = "Ответь одним словом: привет."
        state.page = .chats
        state.focus = UUID()
        return true
    }

    static func completionEndpoint(_ settings: AISettings) -> String? {
        guard settings.provider == .compatible, let url = settings.cloudURL,
              ["/v1", "/v1/"].contains(url.path(percentEncoded: true)) else { return nil }
        var result = settings
        result.endpoint = settings.endpoint.trimmingSuffixSlash + "/chat/completions"
        return result.cloudURL?.absoluteString
    }
}

private extension String {
    var trimmingSuffixSlash: String { hasSuffix("/") ? String(dropLast()) : self }
}

struct CloudSetupSection: View {
    @Bindable var state: Session
    @ViewState private var key = ""
    @ViewState private var checked: CredentialAddress?
    @ViewState private var presence: CloudKeyPresence?
    @ViewState private var deleting: AISettings?
    @ViewState private var op = UUID()
    @ViewState private var committing = false
    @ViewState private var result: String?
    private var address: CredentialAddress? { .init(state.config) }
    private var savedHere: Bool { address != nil && checked == address && presence == .saved }
    private var canSave: Bool {
        !key.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && address != nil && !committing
    }
    var body: some View {
        Section("Облачный API") {
            Picker("Провайдер", selection: $state.config.provider) {
                Text("OpenAI · Responses").tag(AIProvider.openAI)
                Text("Совместимый · Chat Completions").tag(AIProvider.compatible)
            }.designAnchor(.cloudSetup)
            .onChange(of: state.config.provider) { clearDraft(); state.config.supportsImages = false }
            if state.config.provider == .compatible {
                TextField("Адрес API", text: $state.config.endpoint, prompt: Text("https://…/v1/chat/completions"))
                    .onChange(of: state.config.endpoint) { clearDraft(); state.config.supportsImages = false }
                if let completed = CloudSetupGuide.completionEndpoint(state.config) {
                    Button("Добавить /chat/completions к базовому адресу") { state.config.endpoint = completed }
                        .font(.caption)
                } else if address == nil {
                    Text("Вставьте полный HTTPS-адрес Chat Completions из документации провайдера, без ключа и параметров.")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
            TextField("ID модели", text: $state.config.model, prompt: Text("Из кабинета провайдера"))
                .onChange(of: state.config.model) { state.config.supportsImages = false }
            HStack {
                SecureField(savedHere ? "Новый ключ взамен сохранённого" : "Вставьте ключ API", text: $key)
                    .accessibilityLabel("Ключ API").usabilityMark(.cloudKey).onSubmit { if canSave { writeKey(delete: false) } }
                Button(savedHere ? "Заменить" : "Сохранить") { writeKey(delete: false) }.disabled(!canSave).cloudTestAnchor(.save)
                if savedHere {
                    Button("Удалить…", role: .destructive) { deleting = state.config }.disabled(committing).cloudTestAnchor(.delete)
                }
            }
            if let result {
                Text(result).font(.callout).accessibilityLabel(result)
            } else if checked == address && address != nil {
                switch presence {
                case .saved: Label("Ключ сохранён для этого адреса", systemImage: "checkmark.circle").font(.callout)
                case .missing: Label("Для этого адреса пока нет сохранённого ключа", systemImage: "key").font(.callout)
                case .inaccessible: Text("Не удалось проверить доступ к Связке ключей macOS.").font(.callout)
                case nil: EmptyView()
                }
            }
            if savedHere && state.config.mode == .cloud {
                if CloudSetupGuide.sampleDraft(state) && !state.config.model.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    Button("Открыть пробный запрос в чате") { CloudSetupGuide.openExample(state) }.cloudTestAnchor(.sample)
                    Text("Откроется черновик. Отправка провайдеру только после вашего подтверждения.")
                        .font(.caption).foregroundStyle(.secondary)
                } else if !state.request.isEmpty {
                    Button("Вернуться к своему черновику") { state.page = .chats; state.focus = UUID() }
                }
            }
            DisclosureGroup("Изображения и расходы") {
                Toggle("Моя облачная модель принимает изображения", isOn: $state.config.supportsImages)
                Text("Сверьте тариф и лимиты ниже. Вызовы API оплачиваются у провайдера отдельно от подписки ChatGPT.")
                    .foregroundStyle(.secondary).font(.caption)
            }
            Text("Ключ хранится в Связке ключей macOS. При сохранении сеть не используется: ключ передаётся выбранному API только после подтверждения запроса. MLX не нужен.")
                .foregroundStyle(.secondary).font(.caption)
        }
        .task(id: address) { await checkPresence() }
        .onDisappear { clearDraft() }
        .alert("Удалить ключ для этого адреса?", isPresented: Binding(get: { deleting != nil },
            set: { if !$0 { deleting = nil } }), presenting: deleting) { target in
                Button("Отмена", role: .cancel) {}
                Button("Удалить ключ", role: .destructive) {
                    if CredentialAddress(target) == address { writeKey(delete: true) }
                }
        } message: { target in Text(verbatim: target.cloudURL?.absoluteString ?? "") }
    }

    private func clearDraft() {
        key = ""; checked = nil; presence = nil; deleting = nil; result = nil; op = UUID(); committing = false
    }

    private func checkPresence() async {
        let settings = state.config
        guard let target = CredentialAddress(settings) else { return }
        do { try await Task.sleep(for: .milliseconds(220)) } catch { return }
        let ticket = op
        guard !committing else { return }
        let status = await state.engine.keyPresence(settings: settings)
        guard !Task.isCancelled, target == address, ticket == op else { return }
        checked = target; presence = status
    }

    private func writeKey(delete: Bool) {
        let settings = state.config
        guard let target = CredentialAddress(settings), !committing, delete ? savedHere : canSave else { return }
        let value = key
        let ticket = UUID(); op = ticket; committing = true; result = nil
        key = ""
        Task {
            do {
                if delete { try await state.engine.removeKey(settings: settings) }
                else { try await state.engine.saveKey(value, settings: settings) }
                guard ticket == op, address == target else { return }
                checked = target; presence = delete ? .missing : .saved; committing = false
                result = delete ? "Ключ удалён из Связки ключей." : "Ключ сохранён для этого адреса."
            } catch {
                guard ticket == op, address == target else { return }
                committing = false; result = error.localizedDescription
            }
        }
    }
}
