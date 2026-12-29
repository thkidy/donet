import SwiftUI
import AppKit

/// A deliberately small presentation layer, not a Markdown/HTML interpreter. The
/// original answer is retained for copying, speech, history and export. No links,
/// images, file references, commands or external resources are ever activated here.
enum AnswerPresentation {
    static let maxBytes = 32 * 1024
    static let maxLines = 400
    private static let inline = try! NSRegularExpression(pattern: #"(?<![\\`])`([^`\r\n]+)`(?!`)|(?<![\\*])\*\*(?![\s*])([^*\r\n]+?)(?<!\s)\*\*(?!\*)"#)

    static func styled(_ raw: String) -> AttributedString? {
        guard raw.utf8.count <= maxBytes,
              raw.contains("**") || raw.contains("`") || raw.contains("# ") || raw.hasPrefix("- ") || raw.contains("\n- ") else { return nil }
        let lines = raw.replacingOccurrences(of: "\r\n", with: "\n").components(separatedBy: "\n")
        guard lines.count <= maxLines else { return nil }
        var output = AttributedString(), changed = false, index = 0, hasLine = false
        var budget = 512
        func separator() {
            if hasLine { output.append(AttributedString("\n")) }; hasLine = true
        }
        while index < lines.count {
            let line = lines[index]
            if fence(line) {
                // Never lose a truncated code block, including its opening delimiter.
                guard let end = lines[(index + 1)...].firstIndex(where: { $0 == "```" }) else { return nil }
                separator()
                var code = AttributedString(lines[(index + 1)..<end].joined(separator: "\n"))
                code.font = .system(size: 14, design: .monospaced)
                output.append(code); changed = true; index = end + 1; continue
            }
            separator()
            let level = line.prefix(while: { $0 == "#" }).count
            let heading = (1...6).contains(level) && line.dropFirst(level).hasPrefix(" ")
            let bullet = line.hasPrefix("- ")
            let content = heading ? String(line.dropFirst(level + 1)) : bullet ? "• " + line.dropFirst(2) : line
            if heading || bullet { changed = true }
            var part = AttributedString()
            let source = content as NSString
            var offset = 0
            // Bound pathological long lines. Unknown markup remains literal.
            if content.utf8.count <= 4096 && (content.contains("**") || content.contains("`")) {
                let matches = inline.matches(in: content, range: NSRange(location: 0, length: source.length))
                guard matches.count <= budget else { return nil }; budget -= matches.count
                for match in matches {
                    let plain = NSRange(location: offset, length: match.range.location - offset)
                    part.append(AttributedString(source.substring(with: plain)))
                    let code = match.range(at: 1).location != NSNotFound
                    var span = AttributedString(source.substring(with: match.range(at: code ? 1 : 2)))
                    if code { span.font = .system(size: 14, design: .monospaced) }
                    else { span.inlinePresentationIntent = .stronglyEmphasized }
                    part.append(span); changed = true; offset = NSMaxRange(match.range)
                }
            }
            part.append(AttributedString(source.substring(from: offset)))
            if heading { part.font = .system(size: level <= 2 ? 18 : 16, weight: .semibold) }
            output.append(part); index += 1
        }
        return changed ? output : nil
    }
    private static func fence(_ line: String) -> Bool {
        guard line.hasPrefix("```"), line.utf8.count <= 43 else { return false }
        return line.utf8.dropFirst(3).allSatisfy { (65...90).contains($0) || (97...122).contains($0) || (48...57).contains($0) || [35, 43, 45, 46, 95].contains($0) }
    }
}

struct AnswerText: View, Equatable {
    let raw: String
    let completed: Bool
    var body: some View {
        Group {
            if completed, let styled = AnswerPresentation.styled(raw) { Text(styled) }
            else { Text(verbatim: raw) }
        }
        .font(.system(size: 15)).lineSpacing(4).textSelection(.enabled)
        .fixedSize(horizontal: false, vertical: true)
    }
}

struct CopyAnswerButton: View {
    let raw: String
    @ViewState private var copied = false
    var body: some View {
        SymbolButton(copied ? "checkmark" : "doc.on.doc", copied ? "Ответ скопирован" : "Копировать ответ") {
            let board = NSPasteboard.general
            board.clearContents()
            copied = board.setString(raw, forType: .string)
        }
        .task(id: copied) {
            guard copied else { return }
            do { try await Task.sleep(for: .seconds(1.4)); copied = false } catch { }
        }
        .onChange(of: raw) { copied = false }
    }
}
