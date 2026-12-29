import Foundation
import SQLite3
import Testing
@testable import AuraMemory

@Test func safeSourceLinksRejectCredentialLocalAndNonWebURLs() throws {
    for raw in ["file:///tmp/test", "https://user:pass@example.org/", "javascript:alert(1)",
                "http://127.0.0.1/test", "https://localhost/a", "https://foo.local/a",
                "https://example.org:8080/", "https://example.org/?token=secret"] {
        let url = try #require(URL(string: raw))
        #expect(WebCitation(title: "Untrusted", url: url) == nil)
    }
    let source = try #require(WebCitation(title: "  Title\nwith spaces  ", url: URL(string: "https://docs.python.org/3/tutorial/")!,
                                          evidence: .pageExcerpt, provider: "Mwmbl"))
    #expect(source.title == "Title with spaces" && source.isValid)
}

@Test func webSourceMetadataSurvivesV5MigrationReopenAndCascadesWithThread() async throws {
    let folder = URL.temporaryDirectory.appending(path: "WebCitation-\(UUID())", directoryHint: .isDirectory)
    defer { try? FileManager.default.removeItem(at: folder) }
    let file = folder.appending(path: "archive.sqlite")
    let thread = UUID()
    let old = Turn(thread: thread, question: "Earlier", answer: "Old answer", model: "Local")
    do {
        let initial = try Archive(file: file)
        try await initial.insert(old)
    }
    do {
        var db: OpaquePointer?
        try #require(sqlite3_open(file.path, &db) == SQLITE_OK)
        defer { sqlite3_close(db) }
        try #require(sqlite3_exec(db, "DROP TABLE turn_web_sources; PRAGMA user_version=5;", nil, nil, nil) == SQLITE_OK)
    }
    let source = try #require(WebCitation(title: "Python docs", url: URL(string: "https://docs.python.org/3/")!,
                                          evidence: .searchSnippet, provider: "Mwmbl"))
    do {
        let migrated = try Archive(file: file)
        #expect(try await migrated.history(thread: thread).first?.question == "Earlier")
        #expect(try await migrated.history(thread: thread).first?.webSources == nil)
        try await migrated.insert(Turn(thread: thread, question: "Search question", answer: "Answer", model: "Qwen", webSources: [source]))
        #expect(try await migrated.history(thread: thread).first?.webSources == [source])
        #expect(try await migrated.history().first?.webSources == nil)
        #expect(try await String(decoding: migrated.export(), as: UTF8.self).contains("docs.python.org"))
    }
    do {
        let reopened = try Archive(file: file)
        #expect(try await reopened.history(thread: thread).first?.webSources == [source])
        try await reopened.removeThread(thread)
        #expect(try await reopened.history(thread: thread).isEmpty)
    }
    var db: OpaquePointer?
    try #require(sqlite3_open_v2(file.path, &db, SQLITE_OPEN_READONLY, nil) == SQLITE_OK)
    defer { sqlite3_close(db) }
    var statement: OpaquePointer?
    try #require(sqlite3_prepare_v2(db, "SELECT count(*) FROM turn_web_sources", -1, &statement, nil) == SQLITE_OK)
    defer { sqlite3_finalize(statement) }
    try #require(sqlite3_step(statement) == SQLITE_ROW)
    #expect(sqlite3_column_int(statement, 0) == 0)
}
