import AppKit
import AuraTools

@MainActor extension Session {
    enum RegionAction {
        case ocr
        case vision

        var title: String {
            switch self {
            case .ocr: "Распознать текст области"
            case .vision: "Прикрепить область к локальному запросу"
            }
        }
    }

    /// The initial button opens a one-time approval. No screen permission,
    /// window-pixel capture or OCR occurs before approval and region selection.
    func chooseRegion(_ action: RegionAction) {
        guard !busy, approval == nil, image == nil, level != .consult,
              let app = target, !app.isTerminated, let bundle = app.bundleIdentifier else {
            fail("Уберите вложение, разрешите безопасные действия и вызовите Donet из нужного документного приложения.")
            return
        }
        voice.stop()
        task?.cancel()
        task = nil
        generation = UUID()
        let appName = app.localizedName ?? "Документное приложение"
        let token = generation
        let pid = app.processIdentifier
        approval = Approval(title: action.title + "?",
                            details: "\(appName) · одно видимое разрешённое окно на основном дисплее.\nПеретащите курсор, затем нажмите Return. Закрытые другими окнами области будут отклонены. Снимок не сохраняется и не передаётся в облако.",
                            action: "Выбрать область") { [weak self] in
            guard let self, self.generation == token, self.level != .consult, !app.isTerminated else { return }
            self.selectRegion(action, pid: pid, bundle: bundle)
        }
        resize?()
    }

    private func selectRegion(_ action: RegionAction, pid: Int32, bundle: String) {
        let token = generation
        busy = true
        doingTool = true
        issue = ""
        closePopup?()
        task = Task { [weak self] in
            guard let self else { return }
            do {
                // Let the invocation panel clear the target window and never
                // capture its own overlays.
                try await Task.sleep(for: .milliseconds(180))
                let window = try await ScreenRegion.target(pid: pid, bundleID: bundle)
                guard generation == token, !Task.isCancelled else { return }
                let picker = RegionPicker()
                guard let area = try await picker.select(window) else {
                    guard generation == token else { return }
                    busy = false
                    doingTool = false
                    if NSApp.isActive { showPopup?() }
                    return
                }
                try await Task.sleep(for: .milliseconds(180))
                guard generation == token, level != .consult, !Task.isCancelled else { return }
                let image = try await ScreenRegion.capture(window, rect: area)
                guard generation == token, !Task.isCancelled else { return }
                switch action {
                case .ocr:
                    let text = try await ScreenRegion.recognize(image)
                    guard generation == token, !Task.isCancelled else { return }
                    question = "Распознать текст выбранной области"
                    answer = text
                    model = "Vision · локальное OCR"
                    status = "Текст не сохранён в истории"
                case .vision:
                    let data = try await ScreenRegion.jpeg(image)
                    guard generation == token, !Task.isCancelled else { return }
                    self.image = data
                    imageMustStayLocal = true
                    if request.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                        request = "Опиши выбранную область."
                    }
                    // Attaching a screen crop is not permission to submit a
                    // model request. The user must review and press Return.
                }
                busy = false
                doingTool = false
                showPopup?()
                resize?()
            } catch {
                guard generation == token, !Task.isCancelled else { return }
                showToolFailure(error)
                if NSApp.isActive { showPopup?() }
            }
        }
    }
}
