import AppKit
import AuraAI
import SwiftUI

struct LocalSetupView: View {
    @Bindable var state: Session
    let route: LocalSetupRoute
    let finish: () -> Void
    @Environment(\.dismiss) private var dismiss
    @ViewState private var job = LocalSetupJob()
    @ViewState private var folder = ""
    @ViewState private var selectedPython = ""
    @ViewState private var needsFreshRuntime = false
    @ViewState private var problem = ""
    @ViewState private var validatedFolder = ""
    @ViewState private var inspectionName = ""
    @ViewState private var validatingFolder = false
    @ViewState private var advanced = false
    @ViewState private var attempt: Task<Void,Never>?
    private let catalog: LocalSetupCatalog

    init(state: Session, route: LocalSetupRoute, finish: @escaping () -> Void) {
        self.state=state;self.route=route;self.finish=finish
        // Never browse the production installation in an isolated UI smoke.
        if state.defaults !== UserDefaults.standard {
            catalog=LocalSetupCatalog(root: FileManager.default.temporaryDirectory.appending(path:"Donet-isolated-setup-\(ProcessInfo.processInfo.processIdentifier)"))
        } else { catalog=LocalSetupCatalog() }
    }
    private var imported: Bool { route == .imported }
    private var python: String? {
        if needsFreshRuntime { return nil }
        if !selectedPython.isEmpty { return LocalSetupCatalog.usablePython(selectedPython) ? selectedPython : nil }
        return catalog.existingPython(configured:state.config.mlxPythonPath)
    }
    private var modelPath: String? { imported ? (folder.isEmpty ? nil : folder) : catalog.existingRecommended(configured:state.config.mlxModelPath) }
    private var needsModel: Bool { !imported && modelPath == nil }
    private var requiresDownload: Bool { python == nil || needsModel }
    private var downloadedText: String {
        let remaining=max(0, LocalSetupCatalog.modelBytes - catalog.stagedBytes)
        let number=ByteCountFormatter.string(fromByteCount:remaining,countStyle:.file)
        if needsModel { return "Модель: до \(number) с Hugging Face. " + (python == nil ? "Для среды Python/MLX оставьте ещё не менее 4 ГБ свободного места." : "Используется выбранный Python, без установки новой среды.") }
        if python == nil { return "Скачаются только Python и библиотеки MLX. Для установки оставьте не менее 4 ГБ свободного места. Веса модели не загружаются." }
        return "Ничего скачивать не нужно. Проверка файлов проходит на Mac."
    }
    var body: some View {
        VStack(alignment:.leading, spacing:15) {
            Label(imported ? "Своя локальная модель" : "Qwen3.5 · 9B · 6 бит",systemImage:imported ? "folder" : "desktopcomputer")
                .font(.title2.weight(.semibold)).accessibilityAddTraits(.isHeader).usabilityMark(imported ? .importedHeading : .recommendedHeading)
            Text(imported ? "Выберите папку чат-модели в формате MLX Safetensors, а не отдельный файл весов." : "Модель для текста и изображений на Apple Silicon. После установки отвечает без интернета и API-ключа.")
                .foregroundStyle(.secondary).fixedSize(horizontal:false,vertical:true)
            Divider()
            if imported {
                HStack {
                    Text("Модель").fontWeight(.medium); Spacer()
                    Button(folder.isEmpty ? "Выбрать папку…" : URL(fileURLWithPath:folder).lastPathComponent) { pick(directory:true) }
                        .accessibilityLabel("Выбрать папку модели").disabled(job.active)
                }
                if !inspectionName.isEmpty { Label(inspectionName,systemImage:"checkmark.circle").foregroundStyle(.secondary) }
            } else if catalog.existingRecommended(configured:state.config.mlxModelPath) != nil {
                Label("Установленная Qwen найдена на Mac",systemImage:"checkmark.circle")
            }
            HStack {
                Text("Среда MLX").fontWeight(.medium); Spacer()
                Text(python == nil ? "Нужно установить" : "Python выбран").foregroundStyle(.secondary)
            }
            DisclosureGroup("Настройки Python",isExpanded:$advanced) {
                HStack {
                    if let python { Text(python).font(.caption).lineLimit(2).truncationMode(.middle) }
                    Spacer()
                    Button("Выбрать Python…") { pick(directory:false) }
                    if python != nil { Button("Установить отдельно") { needsFreshRuntime=true; selectedPython=""; problem="" } }
                }.disabled(job.active).padding(.top,6)
            }
            if !job.active && job.stage != .finished {
                Text(downloadedText).font(.callout).foregroundStyle(.secondary).fixedSize(horizontal:false,vertical:true)
                if python == nil { Text("Источники среды: GitHub (Astral и Python) и PyPI. Без sudo и изменений системного Python.").font(.caption).foregroundStyle(.secondary) }
            }
            if validatingFolder { Text("Проверяю выбранную папку…").foregroundStyle(.secondary) }
            if !problem.isEmpty { Text(problem).foregroundStyle(.orange).fixedSize(horizontal:false,vertical:true) }
            if case .failed(let message)=job.stage { Text(message).foregroundStyle(.orange).fixedSize(horizontal:false,vertical:true) }
            if !job.detail.isEmpty {
                HStack {
                    if job.active { if let f=job.fraction { ProgressView(value:f).frame(width:95) } else { ProgressView().controlSize(.small) } }
                    Text(job.detail).font(.callout).foregroundStyle(.secondary)
                }
            }
            Divider()
            HStack {
                if job.active {
                    Button("Остановить") { job.cancel() }.keyboardShortcut(.cancelAction)
                } else if job.stage != .finished {
                    Button("Назад") { dismiss() }.keyboardShortcut(.cancelAction).usabilityMark(.back)
                }
                Spacer()
                if job.stage == .finished {
                    Button("Перейти в чат") { dismiss(); finish() }.keyboardShortcut(.defaultAction).buttonStyle(.borderedProminent)
                } else {
                    Button(buttonTitle) { start() }.keyboardShortcut(.defaultAction).buttonStyle(.borderedProminent)
                        .disabled(job.active || validatingFolder || (imported && (folder.isEmpty || validatedFolder != folder)) || state.privateMode || state.busy)
                }
            }
        }
        .padding(24).frame(width:490)
        .interactiveDismissDisabled(job.active)
        .onDisappear { attempt?.cancel();job.cancel() }
        .onReceive(NotificationCenter.default.publisher(for:NSApplication.willTerminateNotification)) { _ in job.cancel() }
        .onChange(of:state.privateMode) { if state.privateMode { job.cancel();dismiss() } }
        .task(id:folder) { await inspectFolder() }
    }
    private var buttonTitle: String {
        if job.active { return "Подготовка…" }
        let retry: Bool = if case .failed=job.stage { true } else { job.stage == .cancelled }
        if retry && requiresDownload { return "Продолжить загрузку" }
        if !imported && needsModel { return "Скачать и настроить" }
        if python == nil { return "Установить среду MLX" }
        return "Использовать на Mac"
    }
    private func pick(directory: Bool) {
        guard !job.active else { return }
        let panel=NSOpenPanel()
        panel.canChooseDirectories=directory;panel.canChooseFiles = !directory;panel.allowsMultipleSelection=false
        panel.prompt = "Выбрать"
        if panel.runModal() == .OK, let url=panel.url {
            problem=""
            if directory { folder=url.path }
            else if LocalSetupCatalog.usablePython(url.path) { selectedPython=url.path;needsFreshRuntime=false }
            else { problem="Выберите исполняемый файл python из локальной среды с mlx-vlm." }
        }
    }
    private func inspectFolder() async {
        guard imported,!folder.isEmpty else { return }
        let path=folder
        validatedFolder="";inspectionName="";problem="";validatingFolder=true
        // Structural inspection only; no interpreter is launched. This
        // rejects bad imports *before* an otherwise unnecessary download.
        var cfg=state.config; cfg.mlxPythonPath=python ?? "/usr/bin/python3";cfg.mlxModelPath=path
        let result=await state.engine.inspectMLX(settings:cfg)
        guard !Task.isCancelled,folder==path else { return }
        validatingFolder=false
        if let info=result.info { validatedFolder=path;inspectionName=info.name }
        else { problem=result.failure ?? "Не удалось прочитать модель." }
    }
    private func start() {
        guard attempt == nil,!job.active,!state.privateMode,!state.busy,(!imported || (!folder.isEmpty && validatedFolder==folder)) else { return }
        problem=""
        let runtime=python == nil, model=needsModel
        let resolvedPython=python ?? catalog.at(LocalSetupCatalog.managedPython)
        let resolvedModel=modelPath ?? catalog.at(LocalSetupCatalog.managedModel)
        let initial=state.config
        var proposed = initial
        proposed.mode = .local; proposed.localModel = .mlx; proposed.mlxPythonPath=resolvedPython;proposed.mlxModelPath=resolvedModel
        let script=Bundle.main.resourceURL?.appending(path:"LocalMLXSetup/gui-setup-mlx.sh")
        attempt=Task {
            defer { attempt=nil }
            guard !Task.isCancelled else { return }
            await job.run(catalog:catalog,runtime:runtime,model:model,script:script,preflight:{ try await job.probe(python:resolvedPython) },validate:{
                guard !state.privateMode,!state.busy,state.config==initial else { throw CancellationError() }
                let result=await state.engine.inspectMLX(settings:proposed)
                guard result.info != nil else { throw NSError(domain:"DonetSetup",code:1,userInfo:[NSLocalizedDescriptionKey:result.failure ?? "Модель не прошла проверку."]) }
                guard !state.privateMode,!state.busy,state.config==initial else { throw CancellationError() }
            },apply:{ state.selectProcessingMode(.local);state.config=proposed })
        }
    }
}
