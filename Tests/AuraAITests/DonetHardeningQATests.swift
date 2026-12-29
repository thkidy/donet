import Foundation
import Testing
@testable import AuraAI

struct DonetHardeningQATests {
    private func withLegacy(_ body: (URL, URL) throws -> Void) throws {
        let base=URL.temporaryDirectory.appending(path: "DonetMigrationQA-\(UUID())", directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: base) }
        let legacy=base.appending(path: "AURA", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: legacy, withIntermediateDirectories: true)
        try body(base,legacy)
    }

    @Test func agentOnlyLegacyInstallationKeepsItsActualQueueWithoutReadingOrMovingIt() throws {
        try withLegacy { base, legacy in
            let marker=legacy.appending(path: "agent-v1.json")
            let sample=Data(#"{"version":1,"jobs":[]}"#.utf8)
            try sample.write(to: marker)
            #expect(DonetStorage.root(in: base)==legacy)
            #expect(try Data(contentsOf: marker)==sample)
            #expect(!FileManager.default.fileExists(atPath: base.appending(path: "Donet").path))
        }
    }

    @Test func incorrectlyTypedLegacyNamesAreNotMigrationMarkers() throws {
        try withLegacy { base, legacy in
            let fresh=base.appending(path: "Donet", directoryHint: .isDirectory)
            try FileManager.default.createDirectory(at: legacy.appending(path: "archive.sqlite"),
                                                    withIntermediateDirectories: true)
            try Data("not a directory".utf8).write(to: legacy.appending(path: "Models"))
            #expect(DonetStorage.root(in: base)==fresh)
            #expect(!FileManager.default.fileExists(atPath: fresh.path))
        }
    }
}
