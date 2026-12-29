import Foundation

public struct ToolArgument: Sendable, Equatable {
    public enum Kind: Sendable, Equatable {
        case text
        case name
        case document(extensions: [String])
        case integer(range: ClosedRange<Int>)
        case httpsURL
        case localDateTime(format: String)
        case choice([String])
    }
    public let name: String
    public let kind: Kind

    init(_ name: String, _ kind: Kind) {
        self.name = name
        self.kind = kind
    }
}

extension ToolInfo {
    /// All fields are required. Only direct UI input may populate them.
    public var schema: [ToolArgument] {
        let document = ToolArgument("document", .document(extensions: ["txt", "md"]))
        let folder = ToolArgument("folder", .name)
        let text = ToolArgument("text", .text)
        switch operation {
        case .read: return [document]
        case .create, .append: return [document, text]
        case .move: return [document, folder]
        case .rename: return [document, .init("newName", .document(extensions: ["txt", "md"]))]
        case .mkdir: return [folder]
        case .app: return [.init("application", .name)]
        case .find: return [.init("query", .name)]
        case .shortcut: return [.init("shortcut", .name)]
        case .copy, .reminder: return [text]
        case .website: return [.init("url", .httpsURL)]
        case .event, .datedReminder: return [.init("start", .localDateTime(format: "yyyy-MM-dd HH:mm")), .init("title", .text)]
        case .volume: return [.init("volume", .integer(range: 0...100))]
        case .diagnostic: return [.init("command", .choice(ToolRequest.diagnostics.keys.sorted()))]
        case .time, .system, .power, .storage, .volumeStatus, .processes, .active, .clipboard, .pause, .play, .next,
             .list, .selection, .tree, .minimize, .zoom, .windowCenter, .windowLeft, .windowRight, .windowFill, .ocr, .translate, .explain, .describe, .code:
            return []
        }
    }

    public func request(values: [String: String]) throws -> ToolRequest {
        let fields = schema
        let args = fields.compactMap { values[$0.name] }
        guard values.count == fields.count, args.count == fields.count,
              args.dropLast().allSatisfy({ !$0.contains("|") }) else {
            throw ToolError("Неверные параметры для действия «\(title)».")
        }
        let request = ToolRequest(info: self, argument: args.joined(separator: " | "))
        try request.validate()
        return request
    }
}
