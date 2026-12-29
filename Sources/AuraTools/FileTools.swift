import Darwin
import Foundation

/// Bind each operation to the directory descriptor. No arbitrary paths or recursion.
enum FileTools {
    /// Pure policy check; re-run on execution and verify the actual object through a file descriptor.
    static func permittedFolderURL(_ folder: URL) -> Bool {
        let path = folder.path
        return folder.isFileURL && (folder.host?.isEmpty != false) && path.hasPrefix("/")
            && folder.pathComponents.count > 1 && !folder.pathComponents.contains("..")
            && !folder.pathComponents.contains(".")
            && !path.localizedCaseInsensitiveContains("/Library/CloudStorage")
            && !path.localizedCaseInsensitiveContains("/Library/Mobile Documents")
    }

    static func run(_ request: ToolRequest, folder: URL) throws -> String {
        try request.validate()
        try Task.checkCancellation()
        let rawPath = folder.path
        guard permittedFolderURL(folder) else { throw ToolError("Выберите отдельную локальную папку.") }
        // Foundation normalizes /private/var to /var, a system symlink. Keep
        // O_NOFOLLOW_ANY enabled even for URLs handed to us in short form.
        let path = rawPath.hasPrefix("/var/") || rawPath.hasPrefix("/tmp/") ? "/private" + rawPath : rawPath
        let root = open(path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW_ANY | O_CLOEXEC)
        guard root >= 0 else { throw ToolError("Рабочая папка недоступна или путь содержит ссылку.") }
        defer { close(root) }
        var volume = statfs()
        guard fstatfs(root, &volume) == 0, volume.f_flags & UInt32(MNT_LOCAL) != 0 else {
            throw ToolError("Доступны только папки на локальном томе.")
        }
        try Task.checkCancellation()
        let name = request.argument
        let (filename, body) = request.fields
        switch request.info.operation {
        case .find: return try enumerate(in: root, matching: name)
        case .list: return try enumerate(in: root, matching: nil)
        case .mkdir:
            guard mkdirat(root, name, 0o700) == 0 else { throw ToolError("Папка уже существует или недоступна.") }
            return "Создана папка «\(name)»."
        case .move:
            let target = openat(root, body, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            guard target >= 0 else { throw ToolError("Вложенная папка недоступна.") }
            defer { close(target) }
            var status = stat()
            guard fstatat(root, filename, &status, AT_SYMLINK_NOFOLLOW) == 0, ordinary(status),
                  renameatx_np(root, filename, target, filename, UInt32(RENAME_EXCL | RENAME_NOFOLLOW_ANY)) == 0 else {
                throw ToolError("Перемещение не удалось. Существующие файлы не заменяются.")
            }
            return "«\(filename)» перемещён в «\(body)»."
        case .rename:
            var stat = stat()
            guard fstatat(root, filename, &stat, AT_SYMLINK_NOFOLLOW) == 0, ordinary(stat),
                  renameatx_np(root, filename, root, body, UInt32(RENAME_EXCL | RENAME_NOFOLLOW_ANY)) == 0 else {
                throw ToolError("Переименование не удалось. Существующие файлы не заменяются.")
            }
            return "«\(filename)» переименован в «\(body)»."
        case .read:
            let fd = try openDocument(in: root, name: name, flags: O_RDONLY)
            defer { close(fd) }
            var bytes = [UInt8](repeating: 0, count: 32_768)
            let count = read(fd, &bytes, bytes.count)
            guard count >= 0 else { throw ToolError("Не удалось прочитать документ.") }
            return try ToolRequest.protect(String(decoding: bytes.prefix(count), as: UTF8.self))
        case .append, .create:
            let isNew = request.info.operation == .create
            let fd = try openDocument(in: root, name: filename, flags: O_WRONLY | (isNew ? O_CREAT | O_EXCL : O_APPEND))
            defer { close(fd) }
            let bytes = Array(((isNew ? "" : "\n") + body).utf8)
            try writeAll(fd, bytes: bytes)
            return isNew ? "Создан документ «\(filename)»." : "Строка добавлена в «\(filename)»."
        default: throw ToolError("Неизвестная файловая операция.")
        }
    }

    private static func ordinary(_ info: stat) -> Bool {
        (info.st_mode & S_IFMT) == S_IFREG && info.st_nlink == 1 && info.st_uid == geteuid()
            && info.st_flags & UInt32(SF_DATALESS) == 0
    }

    private static func openDocument(in root: Int32, name: String, flags: Int32) throws -> Int32 {
        var status = stat()
        if flags & O_CREAT == 0 {
            guard fstatat(root, name, &status, AT_SYMLINK_NOFOLLOW) == 0, ordinary(status) else {
                throw ToolError("Нужен обычный документ без ссылок.")
            }
        }
        try Task.checkCancellation()
        let fd = openat(root, name, flags | O_NONBLOCK | O_NOFOLLOW | O_CLOEXEC, mode_t(0o600))
        guard fd >= 0 else { throw ToolError("Документ недоступен или файл с таким именем уже есть.") }
        guard fstat(fd, &status) == 0, ordinary(status) else {
            close(fd)
            throw ToolError("Файл не прошёл проверку доступа.")
        }
        return fd
    }

    private static func writeAll(_ fd: Int32, bytes: [UInt8]) throws {
        // Retry interrupted and short writes rather than silently reporting a partial write as success.
        try bytes.withUnsafeBytes { buffer in
            guard let base = buffer.baseAddress else { return }
            var offset = 0
            while offset < buffer.count {
                let count = write(fd, base.advanced(by: offset), buffer.count - offset)
                if count < 0 && errno == EINTR { continue }
                guard count > 0 else {
                    throw ToolError("Документ записан не полностью. Проверьте свободное место.")
                }
                offset += count
            }
        }
    }

    /// nil means list visible files and directories; otherwise search names of regular files.
    private static func enumerate(in root: Int32, matching text: String?) throws -> String {
        let fd = dup(root)
        guard fd >= 0 else { throw ToolError("Не удалось открыть папку.") }
        guard let directory = fdopendir(fd) else {
            close(fd)
            throw ToolError("Список файлов недоступен.")
        }
        defer { closedir(directory) }
        var results: [String] = []
        var limited = true
        for _ in 0..<4096 {
            try Task.checkCancellation()
            guard let entry = readdir(directory) else { limited = false; break }
            let name = withUnsafeBytes(of: entry.pointee.d_name) {
                String(decoding: $0.prefix(Int(entry.pointee.d_namlen)), as: UTF8.self)
            }
            guard !name.hasPrefix("."), !name.unicodeScalars.contains(where: {
                $0.properties.generalCategory == .format || CharacterSet.controlCharacters.contains($0)
            }) else { continue }
            var status = stat()
            guard fstatat(root, name, &status, AT_SYMLINK_NOFOLLOW) == 0 else { continue }
            if let text {
                guard ordinary(status), name.localizedCaseInsensitiveContains(text) else { continue }
                results.append(name)
            } else if ordinary(status) {
                results.append(name)
            } else if status.st_mode & S_IFMT == S_IFDIR && status.st_uid == geteuid()
                        && status.st_flags & UInt32(SF_DATALESS) == 0 {
                results.append(name + "/")
            }
            if results.count >= 50 { break }
        }
        let result = results.isEmpty ? (text == nil ? "Папка пуста." : "Совпадений нет.") : results.sorted().joined(separator: "\n")
        return try ToolRequest.protect(result + (limited ? "\nДостигнут предел поиска." : ""))
    }
}
