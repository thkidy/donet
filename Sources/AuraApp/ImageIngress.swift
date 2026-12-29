import AppKit
import Foundation
import Darwin
import ImageIO
import UniformTypeIdentifiers

enum ImageIngressError: LocalizedError {
    case unsupported, missing, unsafe, tooLarge, malformed, multiple, pending
    var errorDescription: String? {
        switch self {
        case .unsupported: "Выберите один файл PNG, JPEG, HEIC или TIFF."
        case .missing: "Изображение по этому пути не найдено или недоступно."
        case .unsafe: "Можно открыть только обычный локальный файл изображения без ссылок."
        case .tooLarge: "Изображение слишком большое (до 32 МиБ и 40 млн пикселей)."
        case .malformed: "Не удалось декодировать изображение. Выберите другой файл."
        case .multiple: "За один запрос можно прикрепить только одно изображение. Сначала уберите текущее."
        case .pending: "Дождитесь завершения текущей операции."
        }
    }
}

/// This accepts only explicit input from the compose field, clipboard paste, drop
/// or file picker. Neither model output nor text embedded in a request is scanned.
enum ImageIngress {
    static let maxSourceBytes = 32 * 1024 * 1024
    static let maxVisualBytes = 8 * 1024 * 1024
    static let extensions: Set<String> = ["png","jpg","jpeg","heic","heif","tif","tiff"]
    static let pixelTypes: [UTType] = [.png, .jpeg, .heic, .heif, .tiff]
    static var dropTypes: [UTType] { [.fileURL] + pixelTypes + [.image] }

    /// Recognize only an entire explicit local path, not prose, markdown links,
    /// quoted fragments inside an instruction or model-proposed filenames.
    static func explicitPath(_ input: String) -> URL? {
        var path = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !path.isEmpty, path.utf8.count <= 8192,
              !path.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) ||
                                                      CharacterSet.newlines.contains($0) }) else { return nil }
        if (path.first == "\"" && path.last == "\"") || (path.first == "'" && path.last == "'") {
            guard path.count > 2 else { return nil }
            path = String(path.dropFirst().dropLast())
        }
        if path.hasPrefix("file://") {
            guard let u = URLComponents(string: path), u.scheme == "file", u.user == nil, u.password == nil,
                  u.query == nil, u.fragment == nil, (u.host ?? "").isEmpty || u.host == "localhost",
                  u.path.hasPrefix("/"), extensions.contains((u.path as NSString).pathExtension.lowercased()) else { return nil }
            return URL(fileURLWithPath: u.path)
        }
        // Finder and Terminal sometimes escape spaces. No shell expansion.
        path = path.replacingOccurrences(of: "\\ ", with: " ")
        if path.hasPrefix("~/") { path = NSHomeDirectory() + String(path.dropFirst()) }
        guard path.hasPrefix("/"), extensions.contains((path as NSString).pathExtension.lowercased()) else { return nil }
        return URL(fileURLWithPath: path)
    }

    static func supportedFile(_ url: URL) -> Bool {
        url.isFileURL && extensions.contains(url.pathExtension.lowercased()) &&
        (url.host == nil || url.host == "" || url.host == "localhost")
    }

    static func fileURL(from raw: Data) -> URL? {
        if let url = URL(dataRepresentation: raw, relativeTo: nil), url.isFileURL { return url }
        if let text = String(data: raw, encoding: .utf8) { return explicitPath(text) }
        return nil
    }

    /// Read a single ordinary file using a descriptor walk so a link cannot
    /// substitute another file between a path check and decoding. The only
    /// recognized macOS aliases are /var and /tmp, whose roots map to /private.
    static func readFile(_ url: URL) throws -> Data {
        guard supportedFile(url) else { throw ImageIngressError.unsupported }
        var path = url.path
        if path.hasPrefix("/var/") || path.hasPrefix("/tmp/") { path = "/private" + path }
        let names = path.split(separator: "/", omittingEmptySubsequences: true)
        guard path.hasPrefix("/"), !names.isEmpty, names.count <= 128,
              names.allSatisfy({ $0 != "." && $0 != ".." && !$0.contains("\0") })
        else { throw ImageIngressError.unsafe }
        var directory = Darwin.open("/", O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        guard directory >= 0 else { throw ImageIngressError.missing }
        defer { close(directory) }
        for part in names.dropLast() {
            let next = openat(directory, String(part), O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            guard next >= 0 else { throw errno == ENOENT ? ImageIngressError.missing : ImageIngressError.unsafe }
            var mount = statfs()
            guard fstatfs(next, &mount) == 0, (mount.f_flags & UInt32(MNT_LOCAL)) != 0 else {
                close(next); throw ImageIngressError.unsafe
            }
            close(directory); directory = next
        }
        guard let last = names.last else { throw ImageIngressError.unsafe }
        let fd = openat(directory, String(last), O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else { throw errno == ENOENT || errno == EACCES ? ImageIngressError.missing : ImageIngressError.unsafe }
        defer { close(fd) }
        var info = stat()
        var volume = statfs()
        guard fstat(fd, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG,
              info.st_nlink == 1, fstatfs(fd, &volume) == 0, (volume.f_flags & UInt32(MNT_LOCAL)) != 0
        else { throw ImageIngressError.unsafe }
        guard info.st_size > 0 else { throw ImageIngressError.malformed }
        guard info.st_size <= Int64(maxSourceBytes) else { throw ImageIngressError.tooLarge }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: false)
        guard let data = try handle.read(upToCount: maxSourceBytes + 1), data.count == Int(info.st_size),
              data.count <= maxSourceBytes else { throw ImageIngressError.tooLarge }
        return data
    }

    static func normalize(_ input: Data) throws -> Data {
        guard !input.isEmpty else { throw ImageIngressError.malformed }
        guard input.count <= maxSourceBytes else { throw ImageIngressError.tooLarge }
        guard let source = CGImageSourceCreateWithData(input as CFData, [kCGImageSourceShouldCache: false] as CFDictionary),
              let rawType = CGImageSourceGetType(source) as String?,
              let type = UTType(rawType), pixelTypes.contains(where: { type.conforms(to: $0) }),
              CGImageSourceGetCount(source) == 1,
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = properties[kCGImagePropertyPixelWidth] as? Int,
              let height = properties[kCGImagePropertyPixelHeight] as? Int,
              width > 0, height > 0 else { throw ImageIngressError.malformed }
        guard width <= 16_384, height <= 16_384, width <= 40_000_000 / height else { throw ImageIngressError.tooLarge }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: 1536,
            kCGImageSourceShouldCacheImmediately: true
        ]
        guard let bitmap = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else {
            throw ImageIngressError.malformed
        }
        let jpeg = NSMutableData()
        guard let writer = CGImageDestinationCreateWithData(jpeg, UTType.jpeg.identifier as CFString, 1, nil) else {
            throw ImageIngressError.malformed
        }
        CGImageDestinationAddImage(writer, bitmap, [kCGImageDestinationLossyCompressionQuality: 0.83] as CFDictionary)
        guard CGImageDestinationFinalize(writer), jpeg.length > 0, jpeg.length <= maxVisualBytes else {
            throw ImageIngressError.tooLarge
        }
        return jpeg as Data
    }

    enum Paste { case file(URL), image(Data), invalid(ImageIngressError), ordinary }
    /// Caller must be responding to an explicit paste. File URLs take priority
    /// over preview pixels offered by Finder; no paths are taken from arbitrary text.
    @MainActor static func paste(_ clipboard: NSPasteboard) -> Paste {
        let items = clipboard.pasteboardItems ?? []
        if items.contains(where: { $0.types.contains(.fileURL) }) {
            guard items.count == 1, let value = items.first?.string(forType: .fileURL),
                  let url = URL(string: value), supportedFile(url) else {
                return .invalid(items.count > 1 ? .multiple : .unsupported)
            }
            return .file(url)
        }
        // Prefer compressed PNG/JPEG over TIFF where several representations
        // of one image are offered by the clipboard.
        for type in pixelTypes {
            let flavor = NSPasteboard.PasteboardType(type.identifier)
            if items.contains(where: { $0.types.contains(flavor) }) {
                guard items.count == 1, let bytes = items.first?.data(forType: flavor) else {
                    return .invalid(items.count > 1 ? .multiple : .malformed)
                }
                return bytes.count <= maxSourceBytes ? .image(bytes) : .invalid(.tooLarge)
            }
        }
        if items.count == 1, let text = items.first?.string(forType: .string), let path = explicitPath(text) {
            return .file(path)
        }
        return .ordinary
    }
}
