import AppKit
import AuraAI
import Darwin
import Foundation
import Observation

enum LocalSetupRoute: String, Identifiable {
    case recommended, imported
    var id: Self { self }
}

struct LocalSetupCatalog {
    static let modelBytes: Int64 = 8_215_257_082
    static let managedModel = "Models/Donet-Qwen35-Q6-76fe4065"
    static let oldModel = "Models/Qwen3.5-9B-MLX-6bit"
    static let managedPython = "Runtime/donet-mlx-086/venv/bin/python"
    static let oldPython = "Runtime/mlx-qwen35/venv/bin/python"
    let root: URL
    init(root: URL = DonetStorage.root) { self.root = root }
    func at(_ component: String) -> String { root.appending(path: component).path }
    static func usablePython(_ path: String) -> Bool {
        guard path.hasPrefix("/") else { return false }
        let u = URL(fileURLWithPath: path).resolvingSymlinksInPath()
        guard u.lastPathComponent.hasPrefix("python"), FileManager.default.isExecutableFile(atPath: u.path),
              let v = try? u.resourceValues(forKeys: [.isRegularFileKey,.volumeIsLocalKey]) else { return false }
        return v.isRegularFile == true && v.volumeIsLocal == true
    }
    func existingPython(configured: String) -> String? {
        ([configured, at(Self.oldPython)] + (FileManager.default.fileExists(atPath: at("Runtime/donet-mlx-086/.donet-ready")) ? [at(Self.managedPython)] : [])).first(where: Self.usablePython)
    }
    // Discovery is local, cheap and non-mutating. Imported models never count
    // as a recommended download; readiness of either is checked before adoption.
    func existingRecommended(configured: String) -> String? {
        var candidates = [at(Self.oldModel), at(Self.managedModel)]
        if configured.hasPrefix("/") { candidates.insert(configured, at: 0) }
        for path in candidates {
            let folder = URL(fileURLWithPath:path,isDirectory:true)
            guard let d = try? folder.resourceValues(forKeys: [.isDirectoryKey,.isSymbolicLinkKey,.volumeIsLocalKey]),
                  d.isDirectory == true, d.isSymbolicLink != true, d.volumeIsLocal == true else { continue }
            let keys = ["model-00001-of-00002.safetensors":5_348_887_423, "model-00002-of-00002.safetensors":2_839_518_998, "config.json":3331]
            if keys.allSatisfy({ name, size in
                guard let v = try? folder.appending(path:name).resourceValues(forKeys:[.fileSizeKey,.isRegularFileKey,.isSymbolicLinkKey]) else { return false }
                return v.fileSize == size && v.isRegularFile == true && v.isSymbolicLink != true
            }) { return folder.path }
        }
        return nil
    }
    // Only sum fixed catalog members, never user-selected folders or links.
    var stagedBytes: Int64 {
        let dir = root.appending(path: "Setup/model-76fe4065")
        guard let entries = try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: [.fileSizeKey,.isRegularFileKey,.isSymbolicLinkKey]),entries.count <= 26 else { return 0 }
        let names = Set(["README.md","chat_template.jinja","config.json","model-00001-of-00002.safetensors","model-00002-of-00002.safetensors","model.safetensors.index.json","preprocessor_config.json","processor_config.json","tokenizer.json","tokenizer_config.json","video_preprocessor_config.json","vocab.json"])
        var sizes: [String:Int64] = [:]
        for item in entries {
            let name = item.lastPathComponent
            let stem = name.hasSuffix(".part") ? String(name.dropLast(5)) : name
            guard names.contains(stem),let v = try? item.resourceValues(forKeys:[.isRegularFileKey,.isSymbolicLinkKey,.fileSizeKey]),v.isRegularFile == true,v.isSymbolicLink != true else { continue }
            sizes[stem] = max(sizes[stem] ?? 0, Int64(v.fileSize ?? 0))
        }
        return min(Self.modelBytes,sizes.values.reduce(0,+))
    }
    func enoughDisk(runtime: Bool, model: Bool) -> Bool {
        var base=root
        while !FileManager.default.fileExists(atPath:base.path), base.path != "/" { base=base.deletingLastPathComponent() }
        let free = try? base.resourceValues(forKeys:[.volumeAvailableCapacityForImportantUsageKey]).volumeAvailableCapacityForImportantUsage
        let required = (runtime ? Int64(4_000_000_000) : 0) + (model ? Self.modelBytes-stagedBytes+150_000_000 : 0)
        return free.map { $0 >= required } ?? true
    }
}

@MainActor @Observable final class LocalSetupJob {
    enum Stage: Equatable { case idle, working, failed(String), cancelled, finished }
    var stage: Stage = .idle
    var detail = ""
    var fraction: Double?
    @ObservationIgnored private var group: pid_t = 0
    @ObservationIgnored private var transaction: UUID?
    private(set) var active = false
    func cancel() {
        guard active else { return }
        transaction = nil
        if group > 0 { _ = Darwin.kill(-group, SIGTERM) }
        detail = "Останавливаю…"
    }
    static func message(_ status: String, kind: String) -> String {
        switch status {
        case "rate-limited": "Сервис временно ограничил загрузки. Подождите и продолжите позже. Уже скачанные части сохранены."
        case "busy": "Установка уже идёт в другом окне Donet."
        case "integrity": "Файл не прошёл проверку. Повторите загрузку."
        case "occupied","unsafe": "Папка установки занята или содержит ссылку. Выберите свою модель или Python. Существующие файлы не заменены."
        case "python-failed","libraries-failed": "Не удалось подготовить Python и библиотеки. Проверьте подключение и место на диске или выберите готовый Python."
        default: kind == "--runtime" ? "Не удалось установить среду MLX. Проверьте подключение и свободное место." : "Не удалось скачать модель. Проверьте подключение и свободное место. Загрузка продолжится при повторе."
        }
    }
    // An isolated process group lets Cancel stop not just the shell but curl,
    // the pip resolver, or a checksum already in progress. No shell strings,
    // inherited credentials, package-manager overrides, user rc or raw logs.
    static func launch(_ executable: String, _ args: [String]) throws -> pid_t {
        var attr: posix_spawnattr_t?
        var actions: posix_spawn_file_actions_t?
        guard posix_spawnattr_init(&attr)==0, posix_spawn_file_actions_init(&actions)==0 else { throw CocoaError(.executableLoad) }
        defer { posix_spawnattr_destroy(&attr);posix_spawn_file_actions_destroy(&actions) }
        guard posix_spawnattr_setflags(&attr,Int16(POSIX_SPAWN_SETPGROUP | POSIX_SPAWN_CLOEXEC_DEFAULT))==0,
              posix_spawnattr_setpgroup(&attr,0)==0 else { throw CocoaError(.executableLoad) }
        for fd: Int32 in 0...2 {
            guard posix_spawn_file_actions_addopen(&actions,fd,"/dev/null",fd == 0 ? O_RDONLY : O_WRONLY,0)==0 else { throw CocoaError(.executableLoad) }
        }
        let env = ["HOME="+FileManager.default.homeDirectoryForCurrentUser.path,"PATH=/usr/bin:/bin:/usr/sbin:/sbin","LC_ALL=C","TMPDIR="+FileManager.default.temporaryDirectory.path]
        var argv = args.map { strdup($0) } + [nil], envp = env.map { strdup($0) } + [nil]
        defer { argv.forEach { free($0) }; envp.forEach { free($0) } }
        var pid: pid_t = 0
        let rc = posix_spawn(&pid,executable,&actions,&attr,&argv,&envp)
        guard rc == 0 else { throw CocoaError(.executableLoad) }
        return pid
    }
    func install(kind: String, catalog: LocalSetupCatalog, script: URL, id: UUID) async throws {
        guard transaction == id else { throw CancellationError() }
        let fm=FileManager.default, temp=fm.temporaryDirectory.appending(path:UUID().uuidString,directoryHint:.isDirectory)
        try fm.createDirectory(at:temp,withIntermediateDirectories:false,attributes:[.posixPermissions:0o700])
        defer { try? fm.removeItem(at:temp) }
        let flag=temp.appending(path:"stage")
        try Data().write(to:flag,options:.withoutOverwriting)
        let pid = try Self.launch("/bin/zsh",["zsh","-f",script.path,kind,"--confirmed",catalog.root.path,flag.path])
        group=pid; defer { group=0 }
        var result: Int32=0, cancelledTicks=0
        while true {
            let rc=waitpid(pid,&result,WNOHANG)
            if rc == pid { if transaction != id { _ = Darwin.kill(-pid,SIGKILL) }; break }
            if rc < 0 && errno != EINTR { throw CocoaError(.executableRuntimeMismatch) }
            if transaction != id {
                cancelledTicks += 1
                if cancelledTicks == 5 { _ = Darwin.kill(-pid,SIGKILL) }
            } else {
                let tag=(try? String(contentsOf:flag,encoding:.utf8))?.trimmingCharacters(in:.whitespacesAndNewlines) ?? ""
                if kind=="--model" {
                    let bytes=catalog.stagedBytes
                    fraction=Double(bytes)/Double(LocalSetupCatalog.modelBytes)
                    detail = tag=="verify" ? "Проверяю файлы модели…" : "Модель: \(ByteCountFormatter.string(fromByteCount:bytes,countStyle:.file)) из 8,22 ГБ"
                } else {
                    fraction=nil
                    detail = switch tag { case "python":"Подготавливаю Python 3.12…"; case "libraries":"Устанавливаю библиотеки MLX…"; default:"Подготавливаю установщик среды…" }
                }
            }
            try? await Task.sleep(for:.milliseconds(200))
        }
        guard transaction == id else { throw CancellationError() }
        guard result==0 else {
            let tag=(try? String(contentsOf:flag,encoding:.utf8))?.trimmingCharacters(in:.whitespacesAndNewlines) ?? ""
            throw NSError(domain:"DonetSetup",code:1,userInfo:[NSLocalizedDescriptionKey:Self.message(tag,kind:kind)])
        }
    }
    /// Run only after the person confirms the selected interpreter. No model,
    /// network, writes, child processes or user-site imports. Validate package
    /// metadata without importing the large multimodal pipeline.
    func probe(python: String) async throws {
        guard transaction != nil, LocalSetupCatalog.usablePython(python) else { throw CancellationError() }
        detail = "Проверяю Python и MLX на Mac…"
        let check = "from importlib.metadata import version; import importlib.util as u; import mlx.core; assert u.find_spec('mlx_vlm') and version('mlx-vlm')"
        let pid = try Self.launch("/usr/bin/sandbox-exec",["sandbox-exec","-p","(version 1)(allow default)(deny network*)(deny file-write*)(deny process-fork)",python,"-I","-B","-c",check])
        group=pid;defer { group=0 }
        var status: Int32=0
        var ticks=0
        while true {
            let done=waitpid(pid,&status,WNOHANG)
            if done==pid { break }
            if done<0 && errno != EINTR { throw CocoaError(.executableRuntimeMismatch) }
            ticks += 1
            if transaction==nil || ticks >= 100 { _ = Darwin.kill(-pid,SIGKILL) }
            try? await Task.sleep(for:.milliseconds(100))
        }
        guard transaction != nil else { throw CancellationError() }
        guard status==0 else { throw NSError(domain:"DonetSetup",code:2,userInfo:[NSLocalizedDescriptionKey:"В выбранном Python не удалось запустить MLX и найти mlx-vlm. Откройте «Настройки Python» и выберите другую среду или «Установить отдельно»."]) }
    }
    /// The only activation point is after both steps and local inspection.
    /// No early mutation: cancel, failed downloads and a stale sheet preserve
    /// the previously selected, working configuration.
    func run(catalog: LocalSetupCatalog, runtime: Bool, model: Bool, script: URL?,
             preflight: @escaping @MainActor () async throws -> Void = {},
             validate: @escaping @MainActor () async throws -> Void,
             apply: @escaping @MainActor () -> Void) async {
        guard !active else { return }
        let id=UUID(); transaction=id; active=true; stage = .working; detail="Проверяю выбранные файлы…"; fraction=nil
        defer { transaction=nil; active=false; fraction=nil }
        do {
            if runtime || model {
                guard catalog.enoughDisk(runtime:runtime,model:model) else { throw NSError(domain:"DonetSetup",code:1,userInfo:[NSLocalizedDescriptionKey:"Недостаточно места на диске. Освободите место или выберите уже установленную модель."]) }
                guard let script,FileManager.default.isExecutableFile(atPath:script.path) else { throw NSError(domain:"DonetSetup",code:1,userInfo:[NSLocalizedDescriptionKey:"В этой копии Donet отсутствует установщик. Откройте приложение из полного DMG или выберите готовые файлы."]) }
                if runtime { try await install(kind:"--runtime",catalog:catalog,script:script,id:id) }
            }
            guard transaction == id else { throw CancellationError() }
            try await preflight()
            guard transaction == id else { throw CancellationError() }
            if model, let script { try await install(kind:"--model",catalog:catalog,script:script,id:id) }
            guard transaction == id else { throw CancellationError() }
            detail="Проверяю совместимость файлов…"; fraction=nil; try await validate()
            guard transaction == id else { throw CancellationError() }
            apply();stage = .finished;detail="Файлы готовы. Проверьте первый ответ в чате."
        } catch is CancellationError { stage = .cancelled; detail="Остановлено. Выбор модели не изменён." }
          catch { if transaction != id { stage = .cancelled;detail="Остановлено. Выбор модели не изменён." } else { stage = .failed(error.localizedDescription);detail="" } }
    }
}
