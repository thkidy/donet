import Darwin
import Foundation
import Testing
@testable import AuraAgent

private struct PatchFixture {
    let root: URL
    let source: URL
    let command: CodePatchRequest

    init(text: String = "let answer = 4\nprint(answer)\n") throws {
        root = URL.temporaryDirectory.resolvingSymlinksInPath().appending(path: "AuraPatchTest-\(UUID())", directoryHint: .isDirectory)
        let nested = root.appending(path: "Sources", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: nested, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        source = nested.appending(path: "Demo.swift")
        try Data(text.utf8).write(to: source)
        try FileManager.default.setAttributes([.posixPermissions: 0o640], ofItemAtPath: source.path)
        command = try CodePatchRequest.parse("/patch Sources/Demo.swift | исправь арифметику")
    }
    func clean() { try? FileManager.default.removeItem(at: root) }
    func snapshot() throws -> CodePatchSnapshot {
        try CodePatchService.snapshot(command, folder: root, level: 3, privateMode: false)
    }
    func plan(_ json: String = #"{"find":"let answer = 4","replace":"let answer = 5"}"#) throws -> CodePatchPlan {
        try CodePatchService.plan(snapshot(), modelResponse: json)
    }
    func contents() throws -> String { try String(contentsOf: source, encoding: .utf8) }
    func noTemporaryFiles() throws -> Bool {
        try FileManager.default.contentsOfDirectory(atPath: source.deletingLastPathComponent().path).allSatisfy { !$0.hasPrefix(".aura-patch-") }
    }
}

struct CodePatchTests {
    @Test func directCommandOnlyAndNarrowPath() throws {
        #expect(CodePatchRequest.recognizes("/patch "))
        #expect(CodePatchRequest.recognizes("исправь файл Sources/A.swift | цель"))
        #expect(!CodePatchRequest.recognizes("Расскажи про /patch Sources/A.swift"))
        let command = try CodePatchRequest.parse("Исправь файл Sources/A.swift | change A | B")
        #expect(command.relativePath == "Sources/A.swift" && command.goal == "change A | B")
        for path in ["../outside.swift", "/tmp/outside.swift", "./Demo.swift", "Sources//Demo.swift",
                     "Sources/.hidden.swift", "node_modules/Bad.js", "Package.swift", "script.sh", "secret.py", "foo\\bar.swift"] {
            #expect(throws: CodePatchError.self) { try CodePatchRequest.parse("/patch \(path) | change") }
        }
        #expect(throws: CodePatchError.self) { try CodePatchRequest.parse("/patch Demo.swift") }
    }

    @Test func explicitApprovalAndAtomicReplacementPreserveMetadata() throws {
        let fixture = try PatchFixture()
        defer { fixture.clean() }
        let metadata = Data("fixture metadata".utf8)
        let set = metadata.withUnsafeBytes { setxattr(fixture.source.path, "com.aura.test", $0.baseAddress, $0.count, 0, 0) }
        #expect(set == 0)
        let plan = try fixture.plan()
        #expect(plan.preview.contains("Sources/Demo.swift") && plan.preview.contains("let answer = 4") && plan.preview.contains("let answer = 5"))
        #expect(plan.preview.contains("строка 1"))
        #expect(try fixture.contents() == "let answer = 4\nprint(answer)\n")
        #expect(throws: CodePatchError.self) {
            try CodePatchService.apply(plan, folder: fixture.root, level: 3, privateMode: false, confirmed: false)
        }
        #expect(try fixture.contents() == "let answer = 4\nprint(answer)\n")
        try CodePatchService.apply(plan, folder: fixture.root, level: 3, privateMode: false, confirmed: true)
        #expect(try fixture.contents() == "let answer = 5\nprint(answer)\n")
        let attributes = try FileManager.default.attributesOfItem(atPath: fixture.source.path)
        #expect(attributes[.posixPermissions] as? Int == 0o640)
        var buffer = [UInt8](repeating: 0, count: 128)
        let count = getxattr(fixture.source.path, "com.aura.test", &buffer, buffer.count, 0, 0)
        #expect(count == metadata.count && Data(buffer.prefix(max(count, 0))) == metadata)
        #expect(try fixture.noTemporaryFiles())
        #expect(throws: CodePatchError.self) {
            try CodePatchService.apply(plan, folder: fixture.root, level: 3, privateMode: false, confirmed: true)
        }
    }

    @Test func staleChangesAndRevokedGrantNeverOverwrite() throws {
        let fixture = try PatchFixture()
        defer { fixture.clean() }
        let plan = try fixture.plan()
        for (level, privateMode) in [(1, false), (2, false), (3, true), (5, false)] {
            #expect(throws: CodePatchError.self) {
                try CodePatchService.snapshot(fixture.command, folder: fixture.root, level: level, privateMode: privateMode)
            }
            #expect(throws: CodePatchError.self) {
                try CodePatchService.apply(plan, folder: fixture.root, level: level, privateMode: privateMode, confirmed: true)
            }
        }
        let file = try FileHandle(forWritingTo: fixture.source)
        try file.truncate(atOffset: 0)
        try file.write(contentsOf: Data("let answer = 7\n".utf8))
        try file.close()
        #expect(throws: CodePatchError.self) {
            try CodePatchService.apply(plan, folder: fixture.root, level: 3, privateMode: false, confirmed: true)
        }
        #expect(try fixture.contents() == "let answer = 7\n")
        #expect(try fixture.noTemporaryFiles())
    }

    @Test func staleDirectoryAndSymlinksAndHardlinksAreRejected() throws {
        let fixture = try PatchFixture()
        defer { fixture.clean() }
        let plan = try fixture.plan()
        let originalDir = fixture.source.deletingLastPathComponent()
        let movedDir = fixture.root.appending(path: "Other")
        try FileManager.default.moveItem(at: originalDir, to: movedDir)
        try FileManager.default.createSymbolicLink(at: originalDir, withDestinationURL: movedDir)
        #expect(throws: CodePatchError.self) { try fixture.snapshot() }
        #expect(throws: CodePatchError.self) {
            try CodePatchService.apply(plan, folder: fixture.root, level: 3, privateMode: false, confirmed: true)
        }
        try FileManager.default.removeItem(at: originalDir)
        try FileManager.default.createDirectory(at: originalDir, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        let outside = movedDir.appending(path: fixture.source.lastPathComponent)
        try FileManager.default.createSymbolicLink(at: fixture.source, withDestinationURL: outside)
        #expect(throws: CodePatchError.self) { try fixture.snapshot() }
        try FileManager.default.removeItem(at: fixture.source)
        try FileManager.default.linkItem(at: outside, to: fixture.source)
        #expect(throws: CodePatchError.self) { try fixture.snapshot() }
        #expect(try String(contentsOf: outside, encoding: .utf8) == "let answer = 4\nprint(answer)\n")
    }

    @Test func rejectsAmbiguousModelOutputAndSecrets() throws {
        let fixture = try PatchFixture(text: "let answer = 4\nlet answer = 4\n")
        defer { fixture.clean() }
        let snapshot = try fixture.snapshot()
        for output in [
            #"{"find":"let answer = 4","replace":"let answer = 5"}"#,
            #"{"find":"not present","replace":"replacement"}"#,
            #"{"find":"","replace":"new"}"#,
            #"{"find":"let answer = 4","replace":"let answer = 4"}"#,
            #"{"find":"let answer","replace":"other","file":"outside.swift"}"#,
            #"{"find":"let answer","replace":"password = \"test-secret-value\""}"#
        ] {
            #expect(throws: CodePatchError.self) { try CodePatchService.plan(snapshot, modelResponse: output) }
        }
        #expect(throws: CodePatchError.self) { try CodePatchService.plan(snapshot, modelResponse: "not JSON") }
        #expect(try fixture.contents() == snapshot.text)
        try Data("let password = \"sensitive-value\"\n".utf8).write(to: fixture.source)
        #expect(throws: CodePatchError.self) { try fixture.snapshot() }
    }
}
