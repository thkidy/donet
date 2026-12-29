import Foundation
import SQLite3
import Testing
@testable import AuraMemory

@Suite struct ArchiveExportHardeningTests {
    struct Temp {
        let root: URL
        let data: URL
        let dest: URL
        let file: URL
        init() throws {
            root = URL.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
            data = root.appendingPathComponent("profile", isDirectory: true)
            dest = root.appendingPathComponent("result.json")
            file = data.appendingPathComponent("archive.sqlite")
            try FileManager.default.createDirectory(at: data, withIntermediateDirectories: true,
                                                     attributes: [.posixPermissions: 0o700])
        }
        func cleanup() { try? FileManager.default.removeItem(at: root) }
    }
    struct Snapshot: Decodable { let turns: [Turn]; let facts: [Fact]; let digests: [ConversationDigest] }

    @Test func exportedJSONIsPrivateOrderedAndCanAtomicallyReplace() async throws {
        let scope = try Temp(); defer { scope.cleanup() }
        let db = try Archive(file: scope.file)
        var a = Turn(thread: UUID(), question: "Вопрос?", answer: "Строка один\nстрока два.", model: "test")
        a.date = Date(timeIntervalSince1970: 1_700_000_000)
        var b = Turn(thread: a.thread, question: "Second?", answer: "Answer.", model: "local",
                     webSources: [try #require(WebCitation(title: "Example", url: URL(string: "https://example.org/test")!))])
        b.date = a.date.addingTimeInterval(1)
        try await db.insert(a); try await db.insert(b)
        let fact = Fact("Место встречи: библиотека")
        try await db.save(fact)
        try Data("old output".utf8).write(to: scope.dest)
        try await db.export(to: scope.dest)
        let data = try Data(contentsOf: scope.dest)
        #expect(data == (try await db.export()))
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let snapshot = try decoder.decode(Snapshot.self, from: data)
        #expect(snapshot.turns == [b,a]); #expect(snapshot.facts.first?.text == fact.text)
        #expect(try (FileManager.default.attributesOfItem(atPath: scope.dest.path)[.posixPermissions] as? NSNumber)?.intValue == 0o600)
        #expect(try FileManager.default.contentsOfDirectory(atPath: scope.root.path).sorted() == ["profile", "result.json"])
    }

    @Test func exportProtectsLiveProfileAndNonRegularTargets() async throws {
        let scope = try Temp(); defer { scope.cleanup() }
        let db = try Archive(file: scope.file)
        let original = Data("untouched".utf8)
        let nested = scope.data.appendingPathComponent("tasks.json")
        try original.write(to: nested)
        for target in [scope.file, nested, scope.root.appendingPathComponent("export.txt")] {
            await #expect(throws: ArchiveError.self) { try await db.export(to: target) }
        }
        let symlink = scope.root.appendingPathComponent("symbol.json")
        let hard = scope.root.appendingPathComponent("hard.json")
        try FileManager.default.createSymbolicLink(at: symlink, withDestinationURL: nested)
        try FileManager.default.linkItem(at: nested, to: hard)
        for target in [symlink, hard] {
            await #expect(throws: ArchiveError.self) { try await db.export(to: target) }
        }
        #expect(try Data(contentsOf: nested) == original)
        #expect(try await Archive(file: scope.file).history().isEmpty)
    }

    @Test func interruptedExportAndWriteKeepPreviousFileAndNoPartialRows() async throws {
        let scope = try Temp(); defer { scope.cleanup() }
        let db = try Archive(file: scope.file)
        let previous = Data("previous verified export".utf8)
        try previous.write(to: scope.dest)
        let worker = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            try await db.export(to: scope.dest)
        }
        await #expect(throws: CancellationError.self) { try await worker.value }
        #expect(try Data(contentsOf: scope.dest) == previous)
        let save = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            try await db.insert(Turn(thread: UUID(), question: "Question?", answer: "Result", model: "test"))
        }
        await #expect(throws: CancellationError.self) { try await save.value }
        #expect(try await db.history().isEmpty)
    }

    @Test func invalidArchiveRollsBackStagingAndPriorExportSurvives() async throws {
        let scope = try Temp(); defer { scope.cleanup() }
        let db = try Archive(file: scope.file)
        let previous = Data("old export".utf8)
        try previous.write(to: scope.dest)
        var ptr: OpaquePointer?
        try #require(sqlite3_open(scope.file.path, &ptr) == SQLITE_OK)
        defer { sqlite3_close(ptr) }
        try #require(sqlite3_exec(ptr, "INSERT INTO turns VALUES('bad id','bad thread','x','y','local',0);",nil,nil,nil) == SQLITE_OK)
        await #expect(throws: ArchiveError.self) { try await db.export(to: scope.dest) }
        #expect(try Data(contentsOf: scope.dest) == previous)
        #expect(try FileManager.default.contentsOfDirectory(atPath: scope.root.path).sorted() == ["profile","result.json"])
    }

    @Test func concurrentFirstLaunchCanCreateAndMigrateOnlyOnce() async throws {
        let scope = try Temp(); defer { scope.cleanup() }
        try await withThrowingTaskGroup(of: Void.self) { group in
            for n in 0..<8 {
                group.addTask {
                    let store = try Archive(file: scope.file)
                    try await store.insert(Turn(thread: UUID(), question: "Q \(n)", answer: "A", model: "fixture"))
                }
            }
            try await group.waitForAll()
        }
        #expect(try await Archive(file: scope.file).history().count == 8)
    }

    @Test func higherSchemaIsDeclinedWithoutRewritingJournalMode() async throws {
        let scope = try Temp(); defer { scope.cleanup() }
        func raw(_ sql: String) throws -> String {
            var db: OpaquePointer?
            try #require(sqlite3_open(scope.file.path, &db) == SQLITE_OK)
            defer { sqlite3_close(db) }
            var statement: OpaquePointer?
            try #require(sqlite3_prepare_v2(db,sql,-1,&statement,nil) == SQLITE_OK)
            defer { sqlite3_finalize(statement) }
            let step = sqlite3_step(statement)
            guard step == SQLITE_ROW else {
                try #require(step == SQLITE_DONE)
                return ""
            }
            return String(cString: sqlite3_column_text(statement,0))
        }
        #expect(try raw("PRAGMA journal_mode=WAL") == "wal")
        _ = try raw("PRAGMA user_version=77")
        #expect(throws: ArchiveError.self) { _ = try Archive(file: scope.file) }
        #expect(try raw("PRAGMA journal_mode") == "wal")
        #expect(try raw("PRAGMA user_version") == "77")
    }
}
