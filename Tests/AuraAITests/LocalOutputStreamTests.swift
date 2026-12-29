import Foundation
import Synchronization
import Testing
@testable import AuraAI

struct LocalOutputStreamTests {
    @Test func everyByteBoundaryPreservesUnicodeAndControlMarkers() throws {
        let samples = [
            (false, "Привет 🌍 e\u{301} <think>not visible</think> ещё<|im_end|>tail", "Привет 🌍 e\u{301}  ещё"),
            (true, "hidden before marker</think> \n\tГотово 👩🏽‍💻!", "Готово 👩🏽‍💻!"),
            (false, "normal <no> [end of text]ignored", "normal <no>"),
            (false, "x<|endoftext|>ignored", "x"),
            (false, "текст <partial", "текст <partial"),
        ]
        for (reasoning, wire, expected) in samples {
            let bytes = Array(wire.utf8)
            for split in 0...bytes.count {
                var decoder = WorkerUTF8(), filter = OutputFilter(reasoning: reasoning)
                var visible = filter.consumeChunk(decoder.decode(Array(bytes[..<split])))
                visible += filter.consumeChunk(decoder.decode(Array(bytes[split...])))
                visible += filter.consumeChunk(decoder.decode([], final: true))
                visible += try filter.finish()
                #expect(Array(visible.utf8) == Array(expected.utf8))
            }
        }
    }

    @Test func incompleteTailIsBoundedAndRepairedAtEOF() {
        let bytes: [UInt8] = [0x61, 0x80, 0xc0, 0xff, 0xe2, 0x82, 0x7a, 0xf0, 0x9f]
        var decoder = WorkerUTF8()
        var text = ""
        for byte in bytes { text += decoder.decode([byte]) }
        text += decoder.decode([], final: true)
        #expect(text == String(decoding: bytes, as: UTF8.self))
    }

    @Test func completeFirstFragmentIsDeliveredBeforeNextTokenOrEOF() async throws {
        let pipe = Pipe(), chunks = Mutex([String]())
        let reader = Task {
            let filter = try await LocalOutputStream.read(pipe.fileHandleForReading, reasoning: true) { delta in
                chunks.withLock { $0.append(delta) }
            }
            return try filter.finish()
        }
        try pipe.fileHandleForWriting.write(contentsOf: Data("private</think> Привет🌍".utf8))
        let deadline = ContinuousClock.now + .seconds(2)
        while chunks.withLock({ $0.isEmpty }), ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(3)) }
        let first = chunks.withLock { $0.joined() }
        try pipe.fileHandleForWriting.write(contentsOf: Data(" ещё<|im_end|>hidden tail".utf8))
        try pipe.fileHandleForWriting.close()
        let tail = try await reader.value
        #expect(first == "Привет🌍")
        #expect(chunks.withLock { $0.joined() } + tail == "Привет🌍 ещё")
    }
    @Test func terminationBeforeOrAfterWaitAndConcurrentShortProcesses() async throws {
        struct Failure: Error {}
        // First demonstrate the lost-wakeup case deterministically: the
        // actual Process exit callback happens before any waiter registers.
        let early = Process()
        early.executableURL = URL(fileURLWithPath: "/bin/sh")
        early.arguments = ["-c", "exit 7"]
        early.standardOutput = FileHandle.nullDevice
        early.standardError = FileHandle.nullDevice
        let latch = LocalWorkerExit(early)
        try early.run()
        let deadline = ContinuousClock.now + .seconds(4)
        while !latch.finished && ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(5)) }
        try #require(latch.finished)
        let completed = await latch.wait()
        #expect(completed == .init(status: 7, normal: true))
        #expect(await latch.wait() == completed)

        // In the opposite order, closing stdout is intentionally not the
        // end of a process. Waiters must get the real later exit.
        let late = Process(), input = Pipe()
        late.executableURL = early.executableURL
        late.arguments = ["-c", "exec 1>&-; IFS= read -r x; exit 8"]
        late.standardInput = input
        late.standardOutput = FileHandle.nullDevice
        late.standardError = FileHandle.nullDevice
        let delayed = LocalWorkerExit(late)
        try late.run()
        let waiter = Task { await delayed.wait() }
        #expect(!delayed.finished)
        try input.fileHandleForWriting.close()
        #expect(await waiter.value == .init(status: 8, normal: true))

        for _ in 0..<3 {
            try await withThrowingTaskGroup(of: Bool.self) { group in
                for code in 0..<8 {
                    group.addTask {
                        let process = Process()
                        process.executableURL = URL(fileURLWithPath: "/bin/sh")
                        process.arguments = ["-c", "exit \(code)"]
                        process.standardOutput = FileHandle.nullDevice
                        process.standardError = FileHandle.nullDevice
                        let exit = LocalWorkerExit(process)
                        try process.run()
                        // No call to Process.isRunning/waitUntilExit after
                        // launching or assumption about the callback order.
                        return await exit.wait() == .init(status: Int32(code), normal: true)
                    }
                }
                for try await matches in group {
                    if !matches { throw Failure() }
                }
            }
        }
    }

}
