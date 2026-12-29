import Foundation
import Testing
@testable import AuraMemory

struct RecentConversationTests {
    @Test func listContainsOnlyLatestBoundedTitlesAndCanOpenFullAnswer() async throws {
        let store = try Archive(), thread = UUID(), quiet = UUID()
        let start = Date(timeIntervalSince1970: 1_700_000_000)
        let title = String(repeating: "Длинный заголовок ", count: 55)
        let body = String(repeating: "synthetic answer ", count: 75)
        var first = Turn(thread: quiet, question: "Quiet thread", answer: body, model: "Local")
        first.date = start
        try await store.insert(first)
        for index in 1...152 {
            var turn = Turn(thread: thread, question: title, answer: body, model: "Local")
            turn.date = start.addingTimeInterval(Double(index))
            try await store.insert(turn)
        }
        let rows = try await store.recentConversations()
        #expect(rows.map(\.thread) == [thread, quiet])
        #expect(rows.allSatisfy { $0.answer.isEmpty && $0.model.isEmpty && $0.imagePreview == nil && $0.webSources == nil })
        #expect(rows.first?.question == String(title.prefix(160)))
        let full = try #require(try await store.history(thread: thread, limit: 1).first)
        #expect(full.id == rows.first?.id && full.date == rows.first?.date)
        #expect(full.question == title && full.answer == body)
        #expect(try await store.recentConversations(limit: 1).count == 1)
        #expect(try await store.recentConversations(limit: 0).isEmpty)
        await #expect(throws: ArchiveError.self) { _ = try await store.recentConversations(limit: -1) }
        try await store.removeThread(thread)
        #expect(try await store.recentConversations().map(\.id) == [first.id])
    }

    @Test func latestTimestampTiesChooseSameTurnAsOpeningThread() async throws {
        let store = try Archive(), thread = UUID(), time = Date(timeIntervalSince1970: 10_000)
        for text in ["one", "two", "three"] {
            var turn = Turn(thread: thread, question: text, answer: text, model: "local")
            turn.date = time
            try await store.insert(turn)
        }
        let first = try #require(try await store.history(thread: thread, limit: 1).first)
        #expect(try await store.recentConversations().map(\.id) == [first.id])
    }
}
