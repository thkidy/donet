import Foundation
import AuraAI
import AuraAgent

extension Session {
    func proposeCodePatch(_ command: CodePatchRequest) {
        guard image == nil else {
            fail("Уберите изображение перед предложением правки.")
            return
        }
        let token = generation
        var settings = config
        settings.mode = .local
        settings.reasoning = false
        settings.temperature = 0.2
        settings.maxOutputTokens = 2048
        model = "Правка кода · локально"
        status = "Проверяю выбранный файл и готовлю одну замену"
        doingTool = true
        task = Task { [weak self] in
            guard let self, generation == token, !Task.isCancelled else { return }
            do {
                // Reads are from the user's direct command only, within the chosen
                // project directory. No history, memory or cloud provider is used.
                let snapshot = try CodePatchService.snapshot(command, folder: folder, level: level.rawValue, privateMode: privateMode)
                var response = ""
                for try await event in await engine.stream(prompt: snapshot.prompt, settings: settings, privateMode: true) {
                    guard generation == token, !Task.isCancelled else { return }
                    if case .text(let delta) = event {
                        response += delta
                        guard response.utf8.count <= 20 * 1024 else { throw CodePatchError.proposal }
                    }
                }
                guard generation == token, !Task.isCancelled else { return }
                let plan = try CodePatchService.plan(snapshot, modelResponse: response)
                busy = false
                doingTool = false
                status = "Требуется подтверждение"
                approval = Approval(title: "Применить одну правку кода?", details: plan.preview, action: "Применить эту правку") { [weak self] in
                    guard let self, self.generation == token else { return }
                    self.applyCodePatch(plan, token: token)
                }
                resize?()
            } catch {
                guard generation == token else { return }
                fail(error.localizedDescription)
            }
        }
    }

    private func applyCodePatch(_ plan: CodePatchPlan, token: UUID) {
        busy = true
        doingTool = true
        approval = nil
        status = "Повторно проверяю файл и разрешения"
        task = Task { [weak self] in
            guard let self, generation == token, !Task.isCancelled else { return }
            do {
                try CodePatchService.apply(plan, folder: folder, level: level.rawValue, privateMode: privateMode, confirmed: true)
                guard generation == token else { return }
                answer = "Одна правка применена к \(plan.request.relativePath). Код не запускался. Проверьте изменения и при необходимости запустите тесты доверенного проекта отдельно."
                status = "Применено · локально"
                busy = false
                doingTool = false
                // Do not persist source, instruction, proposed patch, or file path in history/logs.
                logs = Array(([AuditItem(title: "Правка кода", success: true)] + logs).prefix(100))
                resize?()
            } catch {
                guard generation == token else { return }
                if !privateMode { logs = Array(([AuditItem(title: "Правка кода", success: false)] + logs).prefix(100)) }
                fail(error.localizedDescription)
            }
        }
    }
}
