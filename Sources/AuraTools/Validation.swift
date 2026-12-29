import Foundation

extension ToolRequest {
    static func validName(_ value: String) -> Bool {
        !value.isEmpty && value.utf8.count <= 220 && !value.hasPrefix(".")
        && !value.contains("/") && !value.contains("\\") && !value.contains(":") && !value.contains("|")
        && value.trimmingCharacters(in: .whitespacesAndNewlines) == value
    }

    static func validDocument(_ name: String) -> Bool {
        validName(name) && ["txt", "md"].contains((name as NSString).pathExtension.lowercased())
    }

    var fields: (String, String) {
        let parts = argument.split(separator: "|", maxSplits: 1, omittingEmptySubsequences: false)
        let first = parts.first?.trimmingCharacters(in: .whitespaces) ?? ""
        let last = parts.count == 2 ? parts[1].trimmingCharacters(in: .whitespaces) : ""
        return (first, last)
    }

    var date: Date? {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = .current
        formatter.dateFormat = "yyyy-MM-dd HH:mm"
        let value = fields.0
        guard let parsed = formatter.date(from: value), formatter.string(from: parsed) == value else { return nil }
        return parsed
    }

    var webURL: URL? {
        guard let url = URL(string: argument, encodingInvalidCharacters: false),
              url.scheme?.lowercased() == "https", let host = url.host,
              host.contains("."), host.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || ".-".contains($0)) }),
              url.user == nil, url.password == nil, url.port == nil, !argument.contains("@"),
              !argument.contains("\\") else { return nil }
        return url
    }

    static let diagnostics: [String: [String]] = [
        "uptime": ["/usr/bin/uptime"], "sw_vers": ["/usr/bin/sw_vers"], "df -h /": ["/bin/df", "-h", "/"]
    ]

    func validate() throws {
        let invalid = ToolError("Проверьте формат. Например, «\(info.example)».")
        guard !argument.unicodeScalars.contains(where: {
            $0.properties.generalCategory == .format || CharacterSet.controlCharacters.contains($0)
            || CharacterSet.newlines.contains($0)
        }) else { throw invalid }
        guard (info.argumentLabel == nil) == argument.isEmpty && argument.utf8.count <= 2048 else { throw invalid }
        if !argument.isEmpty && Self.containsSecret(argument) {
            throw ToolError("Похоже, здесь есть пароль или ключ. Уберите его из команды.")
        }
        switch info.operation {
        case .app, .find, .mkdir, .shortcut:
            guard Self.validName(argument), !argument.hasPrefix("-") else { throw invalid }
            if info.operation == .mkdir && argument.contains(".") { throw invalid }
        case .website:
            guard webURL != nil else { throw invalid }
        case .read:
            guard Self.validDocument(argument) else { throw invalid }
        case .append, .create, .move, .rename:
            let (name, body) = fields
            guard Self.validDocument(name), !body.isEmpty else { throw invalid }
            if info.operation == .move && (!Self.validName(body) || body.contains(".")) { throw invalid }
            if info.operation == .rename && (!Self.validDocument(body) || name == body) { throw invalid }
        case .volume:
            guard let number = Int(argument), (0...100).contains(number), String(number) == argument else { throw invalid }
        case .event, .datedReminder:
            guard let date, !fields.1.isEmpty else { throw invalid }
            if info.operation == .datedReminder && date <= .now {
                throw ToolError("Укажите будущую дату и время напоминания.")
            }
        case .diagnostic:
            guard Self.diagnostics[argument] != nil else { throw invalid }
        default: break
        }
    }

    static func containsSecret(_ text: String) -> Bool {
        text.range(of: #"(?i)(?:sk-[a-z0-9_-]{10,}|gh[pousr]_[a-z0-9]{12,}|-----BEGIN [A-Z ]*PRIVATE KEY|(?:парол[ья]|password|passwd|token|api[_ -]?key|secret)\s*[:=]|Bearer\s+[a-z0-9._-]{10,})"#,
                   options: .regularExpression) != nil
    }

    static func protect(_ raw: String) throws -> String {
        let value = String(raw.prefix(8_192)).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !value.isEmpty else { throw ToolError("Доступного текста нет.") }
        guard !containsSecret(value) else { throw ToolError("В тексте обнаружены признаки пароля или ключа. Чтение остановлено.") }
        return value
    }
}
