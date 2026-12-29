import Foundation
import Testing
@testable import AuraAgent

struct AgentFixture {
    let directory: URL
    let project: URL
    init() throws {
        let target = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: target, withIntermediateDirectories: true)
        directory = target.resolvingSymlinksInPath()
        project = directory.appending(path: "проект с пробелами", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: project, withIntermediateDirectories: true)
    }
    func remove() { try? FileManager.default.removeItem(at: directory) }
    func write(_ file: String, _ text: String) throws {
        let location = project.appending(path: file)
        try FileManager.default.createDirectory(at: location.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(text.utf8).write(to: location)
    }
    func git(_ arguments: String...) throws {
        let process = Process()
        process.currentDirectoryURL = project
        process.executableURL = URL(fileURLWithPath: "/usr/bin/git")
        process.arguments = ["-c", "user.name=AURA", "-c", "user.email=test@example.invalid"] + arguments
        process.environment = ["PATH": "/usr/bin:/bin", "HOME": directory.path,
                               "GIT_CONFIG_NOSYSTEM": "1", "GIT_CONFIG_GLOBAL": "/dev/null"]
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = FileHandle.nullDevice
        try process.run()
        process.waitUntilExit()
        try #require(process.terminationStatus == 0)
    }

    @MainActor func queue(level: Int = 2, local: Bool = true,
                          infer: @escaping @Sendable (String) async throws -> String = { _ in "Ответ" }) -> AgentQueue {
        let queue = AgentQueue(directory: directory, infer: infer)
        queue.setAccess(level: level, folder: project, localOnly: local)
        return queue
    }
}

@MainActor func eventually(_ timeout: Duration = .seconds(5), _ predicate: () -> Bool) async throws {
    let deadline = ContinuousClock.now.advanced(by: timeout)
    while !predicate(), ContinuousClock.now < deadline {
        try await Task.sleep(for: .milliseconds(25))
    }
    try #require(predicate())
}

actor AgentProbe {
    private(set) var calls = 0
    private(set) var maximum = 0
    private var running = 0
    private let duration: Duration
    init(duration: Duration = .milliseconds(20)) { self.duration = duration }

    func infer(_ input: String) async throws -> String {
        calls += 1
        running += 1
        maximum = max(maximum, running)
        defer { running -= 1 }
        try await Task.sleep(for: duration)
        return "Ответ номер \(calls)"
    }
}
