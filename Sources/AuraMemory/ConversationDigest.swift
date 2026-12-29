import Foundation

/// Only the explicitly chosen thread is eligible. Raw excerpts are never stored in the digest table.
public struct DigestSource: Sendable, Equatable {
    public struct Exchange: Codable, Sendable, Equatable {
        public let question: String
        public let answer: String
    }
    public let thread: UUID
    public let latest: UUID
    public let total: Int
    public let excerpts: [Exchange] // chronological
    public let truncated: Bool

    public func jsonReference() throws -> String { try Self.quotedJSON(excerpts) }

    static func quotedJSON<T: Encodable>(_ value: T) throws -> String {
        String(decoding: try JSONEncoder().encode(value), as: UTF8.self)
            .replacingOccurrences(of: "<", with: "\\u003c")
            .replacingOccurrences(of: ">", with: "\\u003e")
    }
}

public struct ConversationDigest: Codable, Sendable, Equatable {
    public let thread: UUID
    public let latest: UUID
    public let total: Int
    public let included: Int
    public let truncated: Bool
    public let date: Date
    public let text: String
}

public enum DigestError: LocalizedError {
    case absent, changed
    public var errorDescription: String? {
        switch self {
        case .absent: "В этом диалоге нет сохранённых сообщений."
        case .changed: "Диалог или его сводка изменились. Откройте сводку заново."
        }
    }
}
