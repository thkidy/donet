import Darwin
import Foundation
import NaturalLanguage
import SQLite3

public enum Privacy {
    public static func sensitive(_ value: String) -> Bool {
        let pattern = #"(?i)(?:парол[ьяею]|код\s+(?:из\s+)?смс|секретн\w*\s+ключ|password|passwd|bearer\s|api[_ -]?key|токен\s*[:=]|access[_ -]?token|secret\s*[:=]|-----BEGIN [A-Z ]*PRIVATE KEY|sk-[\w-]{12,}|gh[pousr]_[\w]{16,}|AKIA[A-Z0-9]{16}|(?:\d[ -]?){13,19}|(?:[a-z0-9+/=_-]{40,}))"#
        return value.range(of: pattern, options: .regularExpression) != nil || value.contains("\0")
    }
}

public struct Turn: Identifiable, Sendable, Codable, Equatable {
    public var id = UUID()
    public var thread: UUID
    public var question: String
    public var answer: String
    public var model: String
    public var imagePreview: Data?
    public var webSources: [WebCitation]?
    public var date = Date()
    public init(thread: UUID, question: String, answer: String, model: String, imagePreview: Data? = nil, webSources: [WebCitation]? = nil) {
        self.thread = thread
        self.question = question
        self.answer = answer
        self.model = model
        self.imagePreview = imagePreview
        self.webSources = webSources
    }
}

public struct Fact: Identifiable, Sendable, Codable, Equatable {
    public var id = UUID()
    public var text: String
    public var date = Date()
    public init(_ text: String) { self.text = text }
}

public enum ArchiveError: LocalizedError {
    case storage, sensitive, invalid, version, exportDestination
    public var errorDescription: String? {
        switch self {
        case .storage: "Не удалось прочитать или записать локальную базу Donet."
        case .sensitive: "Похоже, здесь есть секретные данные. Запись заблокирована."
        case .invalid: "Запись пуста или слишком длинная."
        case .exportDestination: "Выберите файл JSON вне папки данных Donet, например в «Документах». Исходные данные не изменены."
        case .version: "Формат базы новее этой версии Donet."
        }
    }
}

// One connection, isolated by the owning actor. Statements never escape a call.
private final class Connection {
    let db: OpaquePointer
    let secureFTSDeletion = sqlite3_libversion_number() >= 3_042_000
    init(path: String, create: Bool) throws {
        var ptr: OpaquePointer?
        let flags = SQLITE_OPEN_READWRITE | SQLITE_OPEN_NOFOLLOW | (create ? SQLITE_OPEN_CREATE : 0)
        guard sqlite3_open_v2(path, &ptr, flags, nil) == SQLITE_OK, let ptr else {
            sqlite3_close(ptr)
            throw ArchiveError.storage
        }
        db = ptr
        sqlite3_busy_timeout(db, 2000)
    }

    deinit { sqlite3_close(db) }

    @discardableResult func query(_ sql: String, _ args: [String] = []) throws -> [[String]] {
        var result: [[String]] = []
        try rows(sql, args) { result.append($0) }
        return result
    }

    /// Iterate SQLite values with explicit byte counts; neither the complete
    /// result set nor a truncated NUL-terminated prefix is required.
    func rows(_ sql: String, _ args: [String] = [], visit: ([String]) throws -> Void) throws {
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else { throw ArchiveError.storage }
        defer { sqlite3_finalize(stmt) }
        for (i, value) in args.enumerated() {
            guard let size = Int32(exactly: value.utf8.count),
                  sqlite3_bind_text(stmt, Int32(i + 1), value, size, unsafeBitCast(-1, to: sqlite3_destructor_type.self)) == SQLITE_OK
            else { throw ArchiveError.storage }
        }
        while true {
            switch sqlite3_step(stmt) {
            case SQLITE_ROW:
                let row = try (0..<sqlite3_column_count(stmt)).map { col -> String in
                    guard let bytes = sqlite3_column_text(stmt, col) else {
                        guard sqlite3_column_type(stmt, col) == SQLITE_NULL else { throw ArchiveError.storage }
                        return ""
                    }
                    let buffer = UnsafeBufferPointer(start: bytes, count: Int(sqlite3_column_bytes(stmt, col)))
                    guard let value = String(validating: buffer, as: UTF8.self) else { throw ArchiveError.storage }
                    return value
                }
                try visit(row)
            case SQLITE_DONE: return
            default: throw ArchiveError.storage
            }
        }
    }

    func insertPreview(_ data: Data, turn: UUID) throws {
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, "INSERT INTO turn_previews(turn_id,jpeg) VALUES(?,?)", -1, &stmt, nil) == SQLITE_OK,
              let stmt else { throw ArchiveError.storage }
        defer { sqlite3_finalize(stmt) }
        let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
        guard sqlite3_bind_text(stmt, 1, turn.uuidString, -1, transient) == SQLITE_OK else { throw ArchiveError.storage }
        let bound = data.withUnsafeBytes { bytes in
            sqlite3_bind_blob(stmt, 2, bytes.baseAddress, Int32(bytes.count), transient)
        }
        guard bound == SQLITE_OK, sqlite3_step(stmt) == SQLITE_DONE else { throw ArchiveError.storage }
    }

    func preview(turn: UUID) throws -> Data? {
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, "SELECT jpeg FROM turn_previews WHERE turn_id=? AND length(jpeg)<=262144", -1, &stmt, nil) == SQLITE_OK,
              let stmt else { throw ArchiveError.storage }
        defer { sqlite3_finalize(stmt) }
        guard sqlite3_bind_text(stmt, 1, turn.uuidString, -1, unsafeBitCast(-1, to: sqlite3_destructor_type.self)) == SQLITE_OK
        else { throw ArchiveError.storage }
        switch sqlite3_step(stmt) {
        case SQLITE_DONE: return nil
        case SQLITE_ROW:
            let size = Int(sqlite3_column_bytes(stmt, 0))
            guard size > 0, size <= AttachmentPreview.maxBytes,
                  let address = sqlite3_column_blob(stmt, 0) else { return nil }
            let data = Data(bytes: address, count: size)
            return AttachmentPreview.valid(data) ? data : nil
        default: throw ArchiveError.storage
        }
    }

    func atomic(_ block: () throws -> Void) throws {
        try query("BEGIN IMMEDIATE")
        do { try block(); try query("COMMIT") }
        catch { _ = try? query("ROLLBACK"); throw error }
    }

    func migrate() throws {
        func schemaVersion() throws -> Int {
            let version = try query("PRAGMA user_version").first?.first.flatMap(Int.init) ?? -1
            guard (0...6).contains(version) else { throw ArchiveError.version }
            return version
        }
        // Decline newer schemas without even changing their journaling mode.
        try query("PRAGMA trusted_schema=OFF")
        _ = try schemaVersion()
        try query("PRAGMA secure_delete=ON")
        try query("PRAGMA journal_mode=DELETE")
        try query("PRAGMA foreign_keys=ON")
        var compactBeforeV3 = false
        try atomic {
            // A second process can have advanced the version while we waited
            // for BEGIN IMMEDIATE. Never apply a stale CREATE or downgrade it.
            let version = try schemaVersion()
            if version < 1 {
                try query("CREATE TABLE turns(id TEXT PRIMARY KEY, thread TEXT NOT NULL, question TEXT, answer TEXT, model TEXT, time REAL)")
                try query("CREATE INDEX conversations ON turns(thread,time)")
                try query("PRAGMA user_version=1")
            }
            if version < 2 {
                try query("CREATE VIRTUAL TABLE facts USING fts5(id UNINDEXED, text, time UNINDEXED, tokenize='unicode61')")
                try query("PRAGMA user_version=2")
            }
            if version < 3 {
                try query("INSERT INTO facts(facts) VALUES('rebuild')")
                compactBeforeV3 = true
            }
            if secureFTSDeletion {
                try query("INSERT INTO facts(facts,rank) VALUES('secure-delete',1)")
            }
        }
        // VACUUM is not allowed inside a transaction. On failure the marker
        // stays at v2; another opener may safely complete the same migration.
        if compactBeforeV3 { try query("VACUUM") }
        try atomic {
            let version = try schemaVersion()
            if version < 3 { try query("PRAGMA user_version=3") }
            if version < 4 {
                try query("CREATE TABLE thread_digests(thread TEXT PRIMARY KEY, latest TEXT NOT NULL, total INTEGER NOT NULL, included INTEGER NOT NULL, truncated INTEGER NOT NULL, time REAL NOT NULL, text TEXT NOT NULL)")
                try query("PRAGMA user_version=4")
            }
            if version < 5 {
                try query("CREATE TABLE turn_previews(turn_id TEXT PRIMARY KEY REFERENCES turns(id) ON DELETE CASCADE, jpeg BLOB NOT NULL CHECK(length(jpeg) BETWEEN 1 AND 262144))")
                try query("PRAGMA user_version=5")
            }
            if version < 6 {
                try query("CREATE TABLE turn_web_sources(turn_id TEXT PRIMARY KEY REFERENCES turns(id) ON DELETE CASCADE, sources TEXT NOT NULL CHECK(length(CAST(sources AS BLOB)) BETWEEN 1 AND 16384))")
                try query("PRAGMA user_version=6")
            }
        }
        // Optional, backward-compatible index, not a new file format: keep v6
        // readable by the previous signed build. Sorting long answer bodies
        // into a temporary SQLite B-tree would defeat streamed export.
        try query("CREATE INDEX IF NOT EXISTS turns_export_order ON turns(time DESC,id ASC)")
    }
}

public actor Archive {
    private let conn: Connection
    private var embeddings: [String: NLEmbedding] = [:]
    private var removedThreads = Set<UUID>()
    public init(file: URL? = nil) throws {
        if let file {
            let destination = try ArchivePath.prepare(file)
            conn = try Connection(path: destination.path, create: false)
            guard destination.matchesCurrentPath() else { throw ArchiveError.storage }
        } else {
            conn = try Connection(path: ":memory:", create: true)
        }
        try conn.migrate()
    }

    public func insert(_ turn: Turn) throws {
        try Task.checkCancellation()
        guard !removedThreads.contains(turn.thread) else { throw ArchiveError.invalid }
        guard !turn.question.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              !turn.answer.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              !turn.model.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              turn.question.utf8.count <= 32_768, turn.answer.utf8.count <= 1_048_576,
              turn.model.utf8.count <= 1024, turn.date.timeIntervalSince1970.isFinite else {
            throw ArchiveError.invalid
        }
        guard !Privacy.sensitive(turn.question), !Privacy.sensitive(turn.answer), !Privacy.sensitive(turn.model) else { throw ArchiveError.sensitive }
        if let preview = turn.imagePreview, !AttachmentPreview.valid(preview) { throw ArchiveError.invalid }
        let sources = try turn.webSources.map(WebCitation.encoded)
        guard sources == nil || turn.imagePreview == nil else { throw ArchiveError.invalid }
        try conn.atomic {
            try conn.query("INSERT INTO turns VALUES(?,?,?,?,?,?)",
                           [turn.id.uuidString, turn.thread.uuidString, turn.question, turn.answer, turn.model, String(turn.date.timeIntervalSince1970)])
            if let preview = turn.imagePreview { try conn.insertPreview(preview, turn: turn.id) }
            if let sources { try conn.query("INSERT INTO turn_web_sources VALUES(?,?)", [turn.id.uuidString, sources]) }
            try Task.checkCancellation()
        }
    }

    /// A lossy display projection for sidebar selection only. Never use this as
    /// chat context/export: the complete turn including attachments is loaded
    /// on opening the thread. The covering (thread,time) index finds each
    /// thread's latest date without reading its potentially megabyte answers.
    public func recentConversations(limit: Int = 150) throws -> [Turn] {
        guard (0...150).contains(limit) else { throw ArchiveError.invalid }
        let rows = try conn.query("""
            WITH latest AS (
              SELECT thread, MAX(time) AS last_time FROM turns GROUP BY thread
              ORDER BY last_time DESC, thread ASC LIMIT ?
            )
            SELECT t.id, t.thread, substr(t.question,1,160), latest.last_time
            FROM latest JOIN turns AS t ON t.rowid=(
              SELECT candidate.rowid FROM turns AS candidate
              WHERE candidate.thread=latest.thread AND candidate.time=latest.last_time
              ORDER BY candidate.id ASC LIMIT 1
            )
            ORDER BY latest.last_time DESC, latest.thread ASC
            """, [String(limit)])
        return try rows.map { row in
            guard row.count == 4, let id = UUID(uuidString: row[0]), let thread = UUID(uuidString: row[1]),
                  let time = Double(row[3]), time.isFinite else { throw ArchiveError.storage }
            var summary = Turn(thread: thread, question: row[2], answer: "", model: "")
            summary.id = id
            summary.date = Date(timeIntervalSince1970: time)
            return summary
        }
    }

    /// Full turns for chat/export. Thumbnails are loaded only for an explicit
    /// thread (or when requested by the local export).
    public func history(thread: UUID? = nil, limit: Int = 150, includePreviews: Bool? = nil) throws -> [Turn] {
        guard limit >= -1 else { throw ArchiveError.invalid }
        let clause = thread == nil ? "ORDER BY time DESC,id" : "WHERE thread=? ORDER BY time DESC,id"
        return try conn.query("SELECT * FROM turns \(clause) LIMIT ?", (thread.map { [$0.uuidString] } ?? []) + [String(limit)]).map {
            try decodeTurn($0, includePreviews: includePreviews ?? (thread != nil))
        }
    }

    private func decodeTurn(_ row: [String], includePreviews: Bool) throws -> Turn {
        guard row.count == 6, let id = UUID(uuidString: row[0]), let key = UUID(uuidString: row[1]),
              let time = Double(row[5]), time.isFinite else { throw ArchiveError.storage }
        var item = Turn(thread: key, question: row[2], answer: row[3], model: row[4])
        item.id = id
        item.date = Date(timeIntervalSince1970: time)
        if includePreviews {
            item.imagePreview = try conn.preview(turn: id)
            if let json = try conn.query("SELECT sources FROM turn_web_sources WHERE turn_id=? AND length(CAST(sources AS BLOB))<=16384", [id.uuidString]).first?.first {
                // Invalid links in externally edited databases are not clickable.
                item.webSources = try? WebCitation.decoded(json)
            }
        }
        return item
    }

    public func removeThread(_ thread: UUID) throws {
        try conn.atomic {
            try conn.query("DELETE FROM thread_digests WHERE thread=?", [thread.uuidString])
            try conn.query("DELETE FROM turns WHERE thread=?", [thread.uuidString])
        }
        // A canceled late result must not resurrect a conversation just deleted
        // in the active session.
        removedThreads.insert(thread)
    }

    /// Bounded slices in SQL: never allocate 12 full, potentially megabyte-long responses just to create a preview.
    public func digestSource(thread: UUID) throws -> DigestSource {
        let rows = try conn.query("""
            SELECT id, substr(question,1,220), substr(answer,1,360),
                   length(question)>220 OR length(answer)>360,
                   (SELECT count(*) FROM turns WHERE thread=?1)
            FROM turns WHERE thread=?1 ORDER BY time DESC,id LIMIT 12
            """, [thread.uuidString])
        guard let first = rows.first else { throw DigestError.absent }
        guard first.count == 5, let latest = UUID(uuidString: first[0]), let total = Int(first[4]), total > 0 else { throw ArchiveError.storage }
        var included: [DigestSource.Exchange] = []
        var bytes = 2, truncated = false
        for row in rows {
            guard row.count == 5 else { throw ArchiveError.storage }
            let item = DigestSource.Exchange(question: row[1], answer: row[2])
            guard !Privacy.sensitive(item.question), !Privacy.sensitive(item.answer) else { throw ArchiveError.sensitive }
            let size = try DigestSource.quotedJSON(item).utf8.count + 1
            guard bytes + size <= 6_144 else { break }
            bytes += size
            included.append(item)
            truncated = truncated || row[3] != "0"
        }
        guard !included.isEmpty else { throw ArchiveError.invalid }
        return .init(thread: thread, latest: latest, total: total,
                     excerpts: included.reversed(), truncated: truncated || included.count < total)
    }

    public func digest(thread: UUID) throws -> ConversationDigest? {
        try decodeDigests(conn.query("SELECT * FROM thread_digests WHERE thread=?", [thread.uuidString])).first
    }

    /// Explicit preview acceptance only. Reject a deleted/replaced source or concurrent digest edit.
    public func saveDigest(_ text: String, source: DigestSource, replacing: ConversationDigest?) throws {
        let clean = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clean.isEmpty, clean.count <= 1600, clean.utf8.count <= 4096 else { throw ArchiveError.invalid }
        guard !Privacy.sensitive(clean) else { throw ArchiveError.sensitive }
        try Task.checkCancellation()
        try conn.atomic {
            guard try digest(thread: source.thread) == replacing else { throw DigestError.changed }
            let current: DigestSource
            do { current = try digestSource(thread: source.thread) }
            catch DigestError.absent { throw DigestError.changed }
            guard current == source else { throw DigestError.changed }
            try conn.query("INSERT OR REPLACE INTO thread_digests VALUES(?,?,?,?,?,?,?)",
                [source.thread.uuidString, source.latest.uuidString, String(source.total), String(source.excerpts.count),
                 source.truncated ? "1" : "0", String(Date().timeIntervalSince1970), clean])
        }
    }

    public func removeDigest(_ expected: ConversationDigest) throws {
        try conn.atomic {
            guard try digest(thread: expected.thread) == expected else { throw DigestError.changed }
            try conn.query("DELETE FROM thread_digests WHERE thread=?", [expected.thread.uuidString])
        }
    }

    private func decodeDigests(_ rows: [[String]]) throws -> [ConversationDigest] {
        try rows.map { row in
            guard row.count == 7, let thread = UUID(uuidString: row[0]), let latest = UUID(uuidString: row[1]),
                  let total = Int(row[2]), let included = Int(row[3]), (1...12).contains(included), total >= included,
                  ["0", "1"].contains(row[4]), let time = Double(row[5]), time.isFinite,
                  !row[6].isEmpty, row[6].count <= 1600, row[6].utf8.count <= 4096, !Privacy.sensitive(row[6])
            else { throw ArchiveError.storage }
            return ConversationDigest(thread: thread, latest: latest, total: total, included: included,
                                      truncated: row[4] == "1", date: Date(timeIntervalSince1970: time), text: row[6])
        }
    }
    public func save(_ fact: Fact) throws {
        guard !fact.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              fact.text.count <= 2048, fact.text.utf8.count <= 8192 else { throw ArchiveError.invalid }
        guard !Privacy.sensitive(fact.text) else { throw ArchiveError.sensitive }
        let replaced = !(try conn.query("SELECT id FROM facts WHERE id=? LIMIT 1", [fact.id.uuidString])).isEmpty
        try conn.atomic {
            try conn.query("DELETE FROM facts WHERE id=?", [fact.id.uuidString])
            try conn.query("INSERT INTO facts VALUES(?,?,?)",[fact.id.uuidString, fact.text, String(Date().timeIntervalSince1970)])
        }
        if replaced && !conn.secureFTSDeletion { try compact() }
    }
    public func removeFact(_ id: UUID) throws { try conn.query("DELETE FROM facts WHERE id=?", [id.uuidString]); try compact() }

    private static let commonWords: Set<String> = [
        "а", "и", "в", "на", "с", "к", "у", "я", "мы", "ты", "он", "она", "не", "по", "о",
        "из", "за", "от", "до", "для", "это", "как", "что", "где", "когда", "мне", "мой", "можно",
        "про", "ли", "или", "пожалуйста", "привет", "спасибо",
        "a", "an", "the", "to", "of", "for", "in", "on", "at", "is", "be", "it", "i", "me",
        "my", "you", "your", "this", "that", "what", "where", "how", "please", "and", "or", "hello"
    ]

    private static func queryTerms(_ text: String, relevance: Bool) -> [String] {
        var terms: [String] = []
        var seen = Set<String>()
        // Bound the work even for an unusually long externally supplied search string.
        for word in text.prefix(8192).split(whereSeparator: { !$0.isLetter && !$0.isNumber }) {
            let value = String(word.prefix(64)).lowercased()
            if relevance && (value.count < 2 || commonWords.contains(value)) { continue }
            if seen.insert(value).inserted { terms.append(value) }
            if terms.count >= 15 { break }
        }
        return terms
    }

    private func decodeFacts(_ rows: [[String]]) throws -> [Fact] {
        try rows.map { row in
            guard row.count == 3, let id = UUID(uuidString: row[0]),
                  let date = Double(row[2]), date.isFinite else { throw ArchiveError.storage }
            var item = Fact(row[1])
            item.id = id
            item.date = Date(timeIntervalSince1970: date)
            return item
        }
    }

    private func lexicalFacts(terms: [String], limit: Int) throws -> [Fact] {
        guard !terms.isEmpty else { return [] }
        // Terms contain only letters/numbers; the FTS expression is not derived from raw operators.
        let expression = terms.map { "\"\($0)\"*" }.joined(separator: " OR ")
        return try decodeFacts(conn.query(
            "SELECT * FROM facts WHERE facts MATCH ? ORDER BY rank, CAST(time AS REAL) DESC, id LIMIT ?",
            [expression, String(limit)]))
    }

    public func facts(matching text: String = "") throws -> [Fact] {
        if text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return try decodeFacts(conn.query("SELECT * FROM facts ORDER BY CAST(time AS REAL) DESC,id"))
        }
        return try lexicalFacts(terms: Self.queryTerms(text, relevance: false), limit: 100)
    }

    public func relevant(_ text: String, semantic: Bool = true) throws -> [Fact] {
        guard text.utf8.count <= 32_768 else { return [] }
        let terms = Self.queryTerms(text, relevance: true)
        guard !terms.isEmpty, !Privacy.sensitive(text) else { return [] }
        var hits = try lexicalFacts(terms: terms, limit: 3)
        if semantic && hits.count < 3 {
            // Do not load every note or keep model resources unnecessarily.
            let recent = try decodeFacts(conn.query("SELECT * FROM facts ORDER BY CAST(time AS REAL) DESC,id LIMIT 100"))
            guard !recent.isEmpty else { return hits }
            let lang: NLLanguage = text.range(of: "[А-Яа-яЁё]", options: .regularExpression) != nil ? .russian : .english
            // Existing system embeddings are optional; no downloadable/custom models are installed.
            if embeddings[lang.rawValue] == nil, !NLEmbedding.supportedSentenceEmbeddingRevisions(for: lang).isEmpty {
                embeddings[lang.rawValue] = NLEmbedding.sentenceEmbedding(for: lang)
            }
            if let embed = embeddings[lang.rawValue] {
                let query = String(text.prefix(256))
                let scored = recent.map { ($0, embed.distance(between: String($0.text.prefix(256)), and: query)) }
                for (fact, distance) in scored.sorted(by: { $0.1 < $1.1 })
                    where distance.isFinite && distance >= 0 && distance < 0.65 && !hits.contains(fact) && hits.count < 3 {
                    hits.append(fact)
                }
            }
        }
        return hits
    }

    private func compact() throws {
        try conn.query("INSERT INTO facts(facts) VALUES('rebuild')")
        try conn.query("VACUUM")
    }
    public func clear() throws {
        try conn.atomic {
            try conn.query("DELETE FROM thread_digests")
            try conn.query("DELETE FROM turns")
            try conn.query("DELETE FROM facts")
        }
        try compact()
    }
    // One read snapshot. Collect only one record (including any thumbnail) at a time;
    // external writers cannot mix revisions from different moments in the JSON.
    private func writeBackup(emit: (Data) throws -> Void) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        func bytes(_ string: String) throws { try emit(Data(string.utf8)) }
        func array<T: Encodable>(_ sql: String, decode: ([String]) throws -> T) throws {
            var first = true
            try conn.rows(sql) { row in
                try Task.checkCancellation()
                if !first { try bytes(",") }
                first = false
                try emit(encoder.encode(decode(row)))
            }
        }
        try conn.query("BEGIN DEFERRED")
        do {
            try Task.checkCancellation()
            try bytes("{\"facts\":[")
            try array("SELECT * FROM facts ORDER BY CAST(time AS REAL) DESC,id") { try decodeFacts([$0])[0] }
            try bytes("],\"turns\":[")
            try array("SELECT * FROM turns ORDER BY time DESC,id") { try decodeTurn($0, includePreviews: true) }
            try bytes("],\"digests\":[")
            try array("SELECT * FROM thread_digests ORDER BY thread") { try decodeDigests([$0])[0] }
            try bytes("]}\n")
            try Task.checkCancellation()
            try conn.query("COMMIT")
        } catch { _ = try? conn.query("ROLLBACK"); throw error }
    }

    public func export() throws -> Data {
        var data = Data()
        try writeBackup { data.append($0) }
        return data
    }

    /// Explicit save-panel destination. Stage beside it, mode 0600, and
    /// atomically replace only after the entire export has succeeded.
    public func export(to url: URL) throws {
        guard url.isFileURL, url.host?.isEmpty != false, !url.path.utf8.contains(0),
              url.pathExtension.lowercased() == "json" else { throw ArchiveError.exportDestination }
        let target = url.standardizedFileURL
        let parent = target.deletingLastPathComponent().resolvingSymlinksInPath().standardizedFileURL
        if let dbPath = sqlite3_db_filename(conn.db, "main"), dbPath.pointee != 0 {
            let dataDir = URL(fileURLWithPath: String(cString: dbPath)).deletingLastPathComponent().resolvingSymlinksInPath().standardizedFileURL
            // A differently cased spelling on the default macOS volume must
            // not turn the live data directory into an apparently new target.
            var protected = stat()
            guard stat(dataDir.path, &protected) == 0 else { throw ArchiveError.exportDestination }
            var ancestor = parent
            while true {
                var entry = stat()
                guard stat(ancestor.path, &entry) == 0,
                      protected.st_dev != entry.st_dev || protected.st_ino != entry.st_ino else {
                    throw ArchiveError.exportDestination
                }
                let next = ancestor.deletingLastPathComponent()
                if next.path == ancestor.path || ancestor.path == "/" { break }
                ancestor = next
            }
        }
        // Reject directories, symlinks and hard-linked originals. A rename
        // below replaces the entry itself and never follows a later symlink.
        var attrs = stat()
        if lstat(target.path, &attrs) == 0 {
            guard attrs.st_mode & S_IFMT == S_IFREG && attrs.st_nlink == 1 else { throw ArchiveError.exportDestination }
        } else if errno != ENOENT { throw ArchiveError.exportDestination }
        try Task.checkCancellation()
        let staged = parent.appendingPathComponent(".donet-export-\(UUID().uuidString).tmp")
        let fd = open(staged.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw ArchiveError.exportDestination }
        let writer = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        var installed = false
        defer {
            try? writer.close()
            if !installed { unlink(staged.path) }
        }
        try writeBackup { try writer.write(contentsOf: $0) }
        try writer.synchronize()
        try writer.close()
        try Task.checkCancellation()
        guard rename(staged.path, target.path) == 0 else { throw ArchiveError.exportDestination }
        installed = true
    }
    public func releaseModels() { embeddings.removeAll() }
}
