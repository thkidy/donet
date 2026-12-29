import Testing
import Foundation
import SQLite3
@testable import AuraMemory

@Test func memoryIndexAndErase() async throws {
    let db = try Archive()
    var fact = Fact("Проект Аврора")
    try await db.save(fact)
    #expect(try await db.relevant("проек", semantic: false).first?.id == fact.id)
    fact.text = "Стиль — кратко"
    try await db.save(fact)
    #expect(try await db.facts(matching: "Аврора").isEmpty)
    #expect(try await db.facts(matching: "\"* NEAR (кратко)").count == 1)
    try await db.removeFact(fact.id)
    #expect(try await db.facts().isEmpty)
}

@Test func persistenceAndExport() async throws {
    let dir = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: dir) }
    let url = dir.appending(path: "history.sqlite")
    let turn = Turn(thread: UUID(), question: "Привет", answer: "Hello", model: "Test")
    try await Archive(file: url).insert(turn)
    let db = try Archive(file: url)
    #expect(try await db.history(thread: turn.thread).first?.id == turn.id)
    #expect(try await String(decoding: db.export(), as: UTF8.self).contains("Hello"))
    try await db.clear()
    #expect(try await db.history().isEmpty)
}

@Test func secretsNeverPersist() async throws {
    let db = try Archive()
    for sample in ["пароль = test", ("sk-" + String(repeating: "x", count: 24)), "api_key=test", "Bearer abc", "пароль: 123"] {
        await #expect(throws: ArchiveError.self) { try await db.save(Fact(sample)) }
    }
    #expect(try await db.facts().isEmpty)
}

@Test func badArchivePathsNeverFollowLinks() throws {
    let fm = FileManager.default
    let base = fm.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
    try fm.createDirectory(at: base, withIntermediateDirectories: true)
    defer { try? fm.removeItem(at: base) }
    let outside = base.appending(path: "untouched")
    try Data("untouched".utf8).write(to: outside)
    let sym = base.appending(path: "sym.sqlite")
    let hard = base.appending(path: "hard.sqlite")
    try fm.createSymbolicLink(at: sym, withDestinationURL: outside)
    try fm.linkItem(at: outside, to: hard)
    #expect(throws: ArchiveError.self) { _ = try Archive(file: sym) }
    #expect(throws: ArchiveError.self) { _ = try Archive(file: hard) }

    let distant = base.appending(path: "outside-dir", directoryHint: .isDirectory)
    try fm.createDirectory(at: distant, withIntermediateDirectories: false)
    let symlink = base.appending(path: "symlink-dir", directoryHint: .isDirectory)
    try fm.createSymbolicLink(at: symlink, withDestinationURL: distant)
    #expect(throws: ArchiveError.self) { _ = try Archive(file: symlink.appending(path: "nested/db.sqlite")) }
    #expect(!fm.fileExists(atPath: distant.appending(path: "nested").path))

    let newDB = base.appending(path: "new.sqlite")
    try fm.createSymbolicLink(at: base.appending(path: "new.sqlite-journal"), withDestinationURL: outside)
    #expect(throws: ArchiveError.self) { _ = try Archive(file: newDB) }
    #expect(!fm.fileExists(atPath: newDB.path))
    #expect(try String(contentsOf: outside, encoding: .utf8) == "untouched")
}

@Test func securePermissionsAndEditedFactBytes() async throws {
    let fm = FileManager.default
    let dir = fm.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? fm.removeItem(at: dir) }
    let url = dir.appending(path: "history.sqlite")
    var fact = Fact("red marker old memory sentinel")
    let oldText = fact.text
    do {
        let db = try Archive(file: url)
        let permissions = try #require(fm.attributesOfItem(atPath: url.path)[.posixPermissions] as? NSNumber)
        #expect(permissions.intValue == 0o600)
        let parent = try #require(fm.attributesOfItem(atPath: dir.path)[.posixPermissions] as? NSNumber)
        #expect(parent.intValue == 0o700)
        try await db.save(fact)
        #expect(try Data(contentsOf: url).range(of: Data(oldText.utf8)) != nil)
        fact.text = "green marker new memory sentinel"
        try await db.save(fact)
        #expect(try await db.facts().map(\.text) == [fact.text])
        #expect(try Data(contentsOf: url).range(of: Data(oldText.utf8)) == nil)
        try await db.removeFact(fact.id)
        #expect(try await db.facts().isEmpty)
        #expect(try Data(contentsOf: url).range(of: Data(fact.text.utf8)) == nil)
    }
    try fm.setAttributes([.posixPermissions: 0o644], ofItemAtPath: url.path)
    let reopened = try Archive(file: url)
    #expect(try await reopened.facts().isEmpty)
    #expect(try (fm.attributesOfItem(atPath: url.path)[.posixPermissions] as? NSNumber)?.intValue == 0o600)
}

@Test func relevanceIsBoundedAndDoesNotInjectUnrelatedNotes() async throws {
    let db = try Archive()
    let project = Fact("Мой проект Аврора — локальная модель")
    let swift = Fact("Swift development project")
    let notes = [project, swift, Fact("Сегодня купить хлеб"), Fact("Поездка на море"), Fact("Встреча с коллегами"), Fact("Упражнения утром")]
    for fact in notes { try await db.save(fact) }
    #expect(try await db.relevant("привет, а как это?", semantic: false).isEmpty)
    #expect(try await db.relevant("...", semantic: false).isEmpty)
    #expect(try await db.relevant("пароль: secret", semantic: false).isEmpty)
    #expect(try await db.facts(matching: "\"*").isEmpty)
    #expect(try await db.facts(matching: "   ").count == notes.count)
    #expect(try await db.relevant("проект", semantic: false).first?.id == project.id)
    #expect(try await db.relevant("project", semantic: false).first?.id == swift.id)
    #expect(try await db.relevant("проект Swift поездка встреча упражнения", semantic: false).count <= 3)
}

@Test func turnBoundsAndHistoryIsolation() async throws {
    let db = try Archive()
    let same = UUID()
    let first = Turn(thread: same, question: "First?", answer: "Sentence one.", model: "Local")
    var second = Turn(thread: same, question: "Second?", answer: "Sentence two.", model: "Local")
    second.date = first.date.addingTimeInterval(1)
    let unrelated = Turn(thread: UUID(), question: "Other?", answer: "Other answer.", model: "Local")
    try await db.insert(first)
    try await db.insert(second)
    try await db.insert(unrelated)
    #expect(try await db.history(thread: same).map(\.id) == [second.id, first.id])
    #expect(try await db.history(thread: same, limit: 1).map(\.id) == [second.id])
    await #expect(throws: ArchiveError.self) { _ = try await db.history(limit: -2) }
    for invalid in [
        Turn(thread: same, question: "", answer: "A", model: "Local"),
        Turn(thread: same, question: "Q", answer: "  ", model: "Local"),
        Turn(thread: same, question: "Q", answer: "A", model: ""),
        Turn(thread: same, question: String(repeating: "а ", count: 17_000), answer: "A", model: "Local"),
        Turn(thread: same, question: "Q", answer: "API_KEY=secret", model: "Local")
    ] {
        await #expect(throws: ArchiveError.self) { try await db.insert(invalid) }
    }
    try await db.removeThread(same)
    #expect(try await db.history(thread: same).isEmpty)
    #expect(try await db.history().map(\.id) == [unrelated.id])
    let fresh = try Archive()
    #expect(try await fresh.history().isEmpty)
}

@Test func migratesOldArchiveWithoutLosingData() async throws {
    let fm = FileManager.default
    let dir = fm.temporaryDirectory.appending(path: UUID().uuidString)
    try fm.createDirectory(at: dir, withIntermediateDirectories: true)
    defer { try? fm.removeItem(at: dir) }
    let url = dir.appending(path: "v2.sqlite")
    let factID = UUID().uuidString
    let turnID = UUID().uuidString
    let threadID = UUID().uuidString
    do {
        var db: OpaquePointer?
        try #require(sqlite3_open(url.path, &db) == SQLITE_OK)
        defer { sqlite3_close(db) }
        let sql = """
        CREATE TABLE turns(id TEXT PRIMARY KEY, thread TEXT NOT NULL, question TEXT, answer TEXT, model TEXT, time REAL);
        CREATE INDEX conversations ON turns(thread,time);
        CREATE VIRTUAL TABLE facts USING fts5(id UNINDEXED, text, time UNINDEXED, tokenize='unicode61');
        INSERT INTO turns VALUES('\(turnID)','\(threadID)','question','answer','Local',1700000000);
        INSERT INTO facts VALUES('\(factID)','old removed memory sentinel',1700000000);
        DELETE FROM facts WHERE id='\(factID)';
        INSERT INTO facts VALUES('\(factID)','preserved memory sentinel',1700000001);
        PRAGMA user_version=2;
        """
        try #require(sqlite3_exec(db, sql, nil, nil, nil) == SQLITE_OK)
    }
    do {
        let migrated = try Archive(file: url)
        #expect(try await migrated.history().first?.id.uuidString == turnID)
        #expect(try await migrated.facts().first?.id.uuidString == factID)
        #expect(try await migrated.facts(matching: "preserved").count == 1)
        #expect(try await migrated.facts(matching: "removed").isEmpty)
        #expect(try Data(contentsOf: url).range(of: Data("old removed memory sentinel".utf8)) == nil)
    }
    var db: OpaquePointer?
    try #require(sqlite3_open_v2(url.path, &db, SQLITE_OPEN_READONLY, nil) == SQLITE_OK)
    defer { sqlite3_close(db) }
    var stmt: OpaquePointer?
    try #require(sqlite3_prepare_v2(db, "PRAGMA user_version", -1, &stmt, nil) == SQLITE_OK)
    defer { sqlite3_finalize(stmt) }
    try #require(sqlite3_step(stmt) == SQLITE_ROW)
    #expect(sqlite3_column_int(stmt, 0) == 6)
}
