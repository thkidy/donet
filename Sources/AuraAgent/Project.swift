import Darwin
import Foundation

/// A subprocess is always one of the fixed commands below. Never pass model text,
/// file contents or shell fragments to an interpreter.
private struct Command {
    let binary: String
    let arguments: [String]
    let directory: URL
    var extraEnvironment: [String: String] = [:]

    struct Output {
        let success: Bool
        let text: String
        let truncated: Bool
    }

    /// Create a dedicated process group so cancellation reaches compilers and
    /// test processes too. No inherited terminal, environment secrets or app FDs.
    func run() async throws -> Output {
        try Task.checkCancellation()
        var fds = [Int32](repeating: -1, count: 2)
        guard pipe(&fds) == 0 else { throw AgentError.run }
        defer { for fd in fds where fd >= 0 { close(fd) } }
        let readFD = fds[0]
        let writeFD = fds[1]
        var actions: posix_spawn_file_actions_t?
        var attributes: posix_spawnattr_t?
        guard fcntl(readFD, F_SETFL, O_NONBLOCK) != -1,
              posix_spawn_file_actions_init(&actions) == 0 else { throw AgentError.run }
        defer { posix_spawn_file_actions_destroy(&actions) }
        guard posix_spawnattr_init(&attributes) == 0 else { throw AgentError.run }
        defer { posix_spawnattr_destroy(&attributes) }
        guard posix_spawn_file_actions_addchdir(&actions, directory.path) == 0,
              posix_spawn_file_actions_addopen(&actions, STDIN_FILENO, "/dev/null", O_RDONLY, 0) == 0,
              posix_spawn_file_actions_adddup2(&actions, writeFD, STDOUT_FILENO) == 0,
              posix_spawn_file_actions_adddup2(&actions, writeFD, STDERR_FILENO) == 0,
              posix_spawnattr_setflags(&attributes, Int16(POSIX_SPAWN_SETPGROUP | POSIX_SPAWN_CLOEXEC_DEFAULT)) == 0,
              posix_spawnattr_setpgroup(&attributes, 0) == 0 else { throw AgentError.run }

        var environment = [
            "PATH": "/usr/bin:/bin:/usr/sbin:/sbin",
            "HOME": NSHomeDirectory(), "TMPDIR": NSTemporaryDirectory(),
            "LANG": "en_US.UTF-8", "TERM": "dumb", "GIT_TERMINAL_PROMPT": "0"
        ]
        environment.merge(extraEnvironment) { _, value in value }
        var argv = ([binary] + arguments).map { strdup($0) } + [nil]
        var envp = environment.map { strdup($0.key + "=" + $0.value) } + [nil]
        defer { for pointer in argv + envp { free(pointer) } }
        var pid: pid_t = 0
        guard !argv.dropLast().contains(nil), !envp.dropLast().contains(nil),
              posix_spawn(&pid, binary, &actions, &attributes, &argv, &envp) == 0 else {
            throw AgentError.run
        }
        close(writeFD)
        fds[1] = -1

        var output = Data()
        var bytes = [UInt8](repeating: 0, count: 16_384)
        var truncated = false
        func drain() {
            // Bound time per turn even if a child continuously emits output.
            for _ in 0..<32 {
                let readCount = read(readFD, &bytes, bytes.count)
                guard readCount > 0 else { break }
                output.append(contentsOf: bytes.prefix(readCount))
                if output.count > 262_144 {
                    output = output.suffix(196_608)
                    truncated = true
                }
            }
        }
        var status: Int32 = 0
        while true {
            drain()
            let result = waitpid(pid, &status, WNOHANG)
            if result == pid { break }
            if result < 0 {
                if errno == EINTR { continue }
                throw AgentError.run
            }
            do { try await Task.sleep(for: .milliseconds(50)) }
            catch {
                // pid is still our unreaped child and cannot yet be recycled.
                kill(-pid, SIGKILL)
                while waitpid(pid, &status, 0) == -1 && errno == EINTR {}
                throw CancellationError()
            }
        }
        drain()
        try Task.checkCancellation()
        return Output(success: status == 0, text: String(decoding: output, as: UTF8.self), truncated: truncated)
    }
}

enum ProjectCheck {
    /// Count only visible regular files. Neither their names nor their contents
    /// are used in the model, notifications or task database.
    static func inventory(_ root: URL) throws -> String {
        let keys: Set<URLResourceKey> = [.isSymbolicLinkKey, .isRegularFileKey]
        var incomplete = false
        guard let listing = FileManager.default.enumerator(
            at: root, includingPropertiesForKeys: Array(keys),
            options: [.skipsHiddenFiles, .skipsPackageDescendants],
            errorHandler: { _, _ in incomplete = true; return false }
        ) else { throw AgentError.folder }
        var count = 0
        var visited = 0
        for case let item as URL in listing {
            try Task.checkCancellation()
            visited += 1
            if visited > 3000 { incomplete = true; break }
            if !ProjectEvents.shouldWatch(item.lastPathComponent) {
                listing.skipDescendants()
                continue
            }
            guard let info = try? item.resourceValues(forKeys: keys) else { incomplete = true; continue }
            if info.isSymbolicLink != true && info.isRegularFile == true { count += 1 }
        }
        return "Файлов в проекте — \(count)" + (incomplete ? " (неполный обход)." : ".")
    }

    static func git(_ root: URL) async throws -> String {
        let git = root.appendingPathComponent(".git")
        let index = git.appendingPathComponent("index")
        let objects = git.appendingPathComponent("objects")
        let fm = FileManager.default
        guard fm.fileExists(atPath: git.path) else { return "В корне проекта нет Git." }
        guard try safe(git, type: .typeDirectory), try safe(index, type: .typeRegular),
              try safe(objects, type: .typeDirectory),
              !fm.fileExists(atPath: objects.appendingPathComponent("info/alternates").path)
        else { return "Git diff недоступен для этой структуры репозитория." }

        // The project's .git/config can execute filters. Use an isolated Git
        // directory and read only its index/object store, never the config.
        let scratch = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try fm.createDirectory(at: scratch, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? fm.removeItem(at: scratch) }
        for name in ["refs", "objects"] {
            try fm.createDirectory(at: scratch.appendingPathComponent(name), withIntermediateDirectories: false)
        }
        try Data("ref: refs/heads/main\n".utf8).write(to: scratch.appendingPathComponent("HEAD"))
        let env = [
            "GIT_DIR": scratch.path, "GIT_WORK_TREE": root.path, "GIT_INDEX_FILE": index.path,
            "GIT_OBJECT_DIRECTORY": objects.path, "GIT_CONFIG_NOSYSTEM": "1",
            "GIT_CONFIG_GLOBAL": "/dev/null", "GIT_ATTR_NOSYSTEM": "1",
            "GIT_OPTIONAL_LOCKS": "0", "GIT_NO_LAZY_FETCH": "1", "GIT_ALLOW_PROTOCOL": ""
        ]
        let options = [
            "--no-pager", "-c", "core.fsmonitor=false", "-c", "core.hooksPath=/dev/null",
            "diff", "--no-ext-diff", "--no-textconv", "--no-renames", "--ignore-submodules=all",
            "--numstat", "-z"
        ]
        var summaries: [String] = []
        var comparisons: [(String, [String])] = [("Рабочее дерево", [])]
        if let revision = try? readHead(git) {
            comparisons.append(("Индекс", ["--cached", revision]))
        } else { summaries.append("Нет доступного HEAD для сравнения индекса.") }
        for (name, args) in comparisons {
            let output = try await Command(binary: "/usr/bin/git", arguments: options + args + ["--"],
                                           directory: root, extraEnvironment: env).run()
            guard output.success, !output.truncated else {
                summaries.append("\(name) — статистика недоступна.")
                continue
            }
            let changes = output.text.split(separator: "\0")
            var inserted = 0
            var removed = 0
            for change in changes {
                let fields = change.split(separator: "\t", maxSplits: 2)
                guard fields.count == 3 else { continue }
                inserted += Int(fields[0]) ?? 0
                removed += Int(fields[1]) ?? 0
            }
            summaries.append("\(name) — файлов с изменениями \(changes.count), +\(inserted) −\(removed).")
        }
        return summaries.joined(separator: "\n")
    }

    static func safe(_ url: URL, type: FileAttributeType) throws -> Bool {
        guard url.resolvingSymlinksInPath().path == url.path,
              let attrs = try? FileManager.default.attributesOfItem(atPath: url.path) else { return false }
        return attrs[.type] as? FileAttributeType == type
    }

    private static func readHead(_ git: URL) throws -> String? {
        func line(_ file: URL) throws -> String {
            guard try safe(file, type: .typeRegular) else { throw AgentError.run }
            let handle = try FileHandle(forReadingFrom: file)
            defer { try? handle.close() }
            let data = try handle.read(upToCount: 1024) ?? Data()
            return String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        var revision = try line(git.appendingPathComponent("HEAD"))
        if revision.hasPrefix("ref: refs/heads/") {
            let name = revision.dropFirst(5)
            guard !name.contains(".."), !name.contains("\0") else { return nil }
            revision = try line(git.appendingPathComponent(String(name)))
        }
        guard revision.utf8.count == 40 && revision.allSatisfy(\.isHexDigit) else { return nil }
        return revision
    }

    /// Only normalized categories leave the process boundary. Terminal output
    /// may contain secrets or instructions and must never become a chat prompt.
    static func diagnosis(_ text: String) -> (category: String, advice: String) {
        let lower = text.lowercased()
        let patterns: [([String], String, String)] = [
            (["no such module", "missing required module", "unable to find module dependency", "unable to resolve module dependency"], "Модуль",
             "Сверьте import с именем модуля и зависимостями target в Package.swift."),
            (["cannot find", "use of unresolved identifier"], "Область видимости",
             "Проверьте имя символа, его видимость и принадлежность файла к target."),
            (["cannot convert", "type of expression", "does not conform"], "Типы",
             "Сверьте тип переданного значения и сигнатуру функции или протокола."),
            (["actor-isolated", "sendable", "data races"], "Конкурентность",
             "Проверьте границы акторов и передачу изменяемых значений между задачами."),
            (["failed to clone", "could not resolve", "package.resolved"], "Зависимости",
             "Проверьте версии и доступность зависимостей SwiftPM."),
            (["no tests found"], "Тестовая цель",
             "Проверьте testTarget и каталог Tests."),
            (["expectation failed", "xctassert", "test case", "issues recorded"], "Тесты",
             "Изолируйте упавший тест и сопоставьте ожидаемое и фактическое значения.")
        ]
        for (markers, category, advice) in patterns where markers.contains(where: lower.contains) {
            return (category, advice)
        }
        return ("SwiftPM", "Проверьте первую ошибку в журнале сборки IDE.")
    }

    static func execute(_ job: AgentJob) async throws -> AgentResult {
        guard let root = job.folder, try FolderIdentity(root) == job.identity else { throw AgentError.folder }
        var steps = ["Папка проверена"]
        var report = try inventory(root)
        steps.append("Файлы подсчитаны")
        do {
            report += "\n" + (try await git(root))
            steps.append("Проверен статус Git")
        } catch is CancellationError { throw CancellationError() }
        catch { report += "\nНе удалось получить Git diff." }
        guard job.kind.requiresExecution else { return AgentResult(report: report, steps: steps) }

        guard let identity = job.identity else { throw AgentError.folder }
        let checked = try await swiftCommand(job.kind, root: root, identity: identity)
        return AgentResult(report: report + "\n" + checked.report, steps: steps + checked.steps, failure: checked.failure)
    }

    static func swiftCommand(_ kind: AgentKind, root: URL, identity: FolderIdentity) async throws -> AgentResult {
        try Task.checkCancellation()
        guard kind == .build || kind == .test, try FolderIdentity(root) == identity,
              try safe(root.appendingPathComponent("Package.swift"), type: .typeRegular)
        else { throw AgentError.package }
        let verb = kind == .test ? "test" : "build"
        let arguments = [verb, "--force-resolved-versions", "--jobs", "2"]
        let output = try await Command(binary: "/usr/bin/swift", arguments: arguments, directory: root).run()
        let steps = ["swift \(verb) · " + (output.success ? "успешно" : "ошибка")]
        if output.success {
            return AgentResult(report: "Команда swift \(verb) завершилась успешно.", steps: steps)
        }
        let diagnosis = diagnosis(output.text)
        let report = "Ошибка swift \(verb). \(diagnosis.category). \(diagnosis.advice)"
        return AgentResult(report: report, steps: steps, failure: diagnosis.category)
    }
}
