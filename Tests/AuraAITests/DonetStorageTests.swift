import Foundation
import Testing
@testable import AuraAI

struct DonetStorageTests {
    @Test func freshAndUnrelatedLegacyDirectoryChooseDonetWithoutCreatingAnything() throws {
        let base = URL.temporaryDirectory.appending(path: "DonetStorage-\(UUID())", directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: base) }
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        let fresh = base.appending(path: "Donet", directoryHint: .isDirectory)
        #expect(DonetStorage.root(in: base) == fresh)
        #expect(!FileManager.default.fileExists(atPath: fresh.path))
        let unrelated = base.appending(path: "AURA", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: unrelated, withIntermediateDirectories: true)
        try Data("unrelated".utf8).write(to: unrelated.appending(path: "note.txt"))
        #expect(DonetStorage.root(in: base) == fresh)
    }

    @Test func recognizedLegacyWinsWithoutCopyOrMigrationEvenWhenFreshExists() throws {
        let base = URL.temporaryDirectory.appending(path: "DonetLegacy-\(UUID())", directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: base) }
        let legacy = base.appending(path: "AURA", directoryHint: .isDirectory)
        let fresh = base.appending(path: "Donet", directoryHint: .isDirectory)
        let models = legacy.appending(path: "Models", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: models, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: fresh, withIntermediateDirectories: true)
        let stub = models.appending(path: "fixture")
        try Data([6,9]).write(to: stub)
        #expect(DonetStorage.root(in: base) == legacy)
        #expect(try Data(contentsOf: stub) == Data([6,9]))
        #expect(try FileManager.default.contentsOfDirectory(atPath: fresh.path).isEmpty)
    }

    @Test func legacySymlinkDoesNotRedirectToUnrelatedFolder() throws {
        let base = URL.temporaryDirectory.appending(path: "DonetNoLink-\(UUID())", directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: base) }
        let external = base.appending(path: "Other", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: external.appending(path: "Models"), withIntermediateDirectories: true)
        let legacy = base.appending(path: "AURA", directoryHint: .isDirectory)
        try FileManager.default.createSymbolicLink(at: legacy, withDestinationURL: external)
        #expect(DonetStorage.root(in: base).lastPathComponent == "Donet")
    }
}
