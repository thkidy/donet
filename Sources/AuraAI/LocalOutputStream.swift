import Foundation
import Darwin
import Synchronization

/// Typed local inference outcomes let callers distinguish a spent thinking
/// budget, a bounded time limit and system memory pressure without reading
/// process diagnostics, prompts or unpublished model thoughts.
public enum AILocalGenerationFailure: LocalizedError, Equatable, Sendable {
    case noFinalAnswer, timedOut, memoryPressure, contextLimit
    case modelContextLimit(Int)
    public var errorDescription: String? {
        switch self {
        case .noFinalAnswer: "Qwen не успела подготовить итоговый ответ. Увеличьте лимит токенов или выключите режим рассуждений."
        case .timedOut: "Локальная модель не успела завершить ответ."
        case .memoryPressure: "Локальная модель остановлена из-за нехватки памяти."
        case .contextLimit: "Лимит контекста MLX — 8192 токена. Сократите запрос или ответ."
        case .modelContextLimit(let limit): "Лимит контекста выбранной MLX-модели — \(limit) токенов. Сократите запрос или ответ."
        }
    }
}

/// Do not display llama.cpp's trailing marker or explicit thinking sections, even across pipe boundaries.
struct OutputFilter {
    private var pending = ""
    private var hidden: Bool
    private var ended = false
    private var awaitingAnswer: Bool
    private static let stops = [" [end of text]", "<|im_end|>", "<|endoftext|>"]
    private static let markers = ["<think>", "</think>"] + stops

    init(reasoning: Bool = false) {
        // Qwen's opening marker is part of the input prefix and never reaches stdout.
        hidden = reasoning
        awaitingAnswer = reasoning
    }

    mutating func consume(_ character: Character) -> String {
        guard !ended else { return "" }
        pending.append(character)
        if pending == "<think>" { hidden = true; pending = ""; return "" }
        if pending == "</think>" { hidden = false; pending = ""; return "" }
        if Self.stops.contains(pending) { ended = true; pending = ""; return "" }
        var text = ""
        while !pending.isEmpty && !Self.markers.contains(where: { $0.hasPrefix(pending) }) {
            let character = pending.removeFirst()
            if hidden || (awaitingAnswer && character.isWhitespace) { continue }
            awaitingAnswer = false
            text.append(character)
        }
        return text
    }

    mutating func consumeChunk(_ text: String) -> String {
        guard !ended, !text.isEmpty else { return "" }
        // All control markers start with '<' or " [". A trailing space
        // could begin the latter across reads, so keep the reference parser
        // for that case and any pending fragment.
        if pending.isEmpty, !text.contains("<"), !text.contains(" ["), !text.hasSuffix(" ") {
            if hidden { return "" }
            if !awaitingAnswer { return text }
        }
        var visible = ""
        for c in text { visible += consume(c) }
        return visible
    }

    func finish() throws -> String {
        guard !awaitingAnswer else { throw AILocalGenerationFailure.noFinalAnswer }
        return hidden || ended ? "" : pending
    }
}

/// Incremental decoder for the local worker's UTF-8 stdout. Keep only an
/// unfinished scalar between reads; never wait for another token to display a
/// complete final scalar. Malformed bytes use Swift's normal replacement rules.
struct WorkerUTF8 {
    private var tail: [UInt8] = []

    mutating func decode(_ bytes: [UInt8], final: Bool = false) -> String {
        let input = tail.isEmpty ? bytes : tail + bytes
        tail.removeAll(keepingCapacity: true)
        var end = input.count
        if !final, !input.isEmpty {
            var start = end - 1
            while start > 0 && end - start < 4 && (input[start] & 0xC0) == 0x80 { start -= 1 }
            let first = input[start]
            let width = (0xC2...0xDF).contains(first) ? 2 : (0xE0...0xEF).contains(first) ? 3 :
                        (0xF0...0xF4).contains(first) ? 4 : 1
            if end - start < width {
                tail.append(contentsOf: input[start...]); end = start
            }
        }
        return String(decoding: input[..<end], as: UTF8.self)
    }
}

/// Foundation may deliver a child's exit before the pipe reader reaches EOF.
/// Register the termination handler before launching and retain its outcome.
/// Never spin a run loop or block a dispatch thread in waitUntilExit; on
/// concurrent short workers that call can hang even after the child is gone.
final class LocalWorkerExit: Sendable {
    struct Outcome: Sendable, Equatable {
        let status: Int32
        let normal: Bool
    }
    private struct State {
        var outcome: Outcome?
        var waiters: [CheckedContinuation<Outcome, Never>] = []
    }
    private let state = Mutex(State())

    init(_ process: Process) {
        process.terminationHandler = { [self] finished in
            complete(Outcome(status: finished.terminationStatus, normal: finished.terminationReason == .exit))
        }
    }

    var finished: Bool { state.withLock { $0.outcome != nil } }

    private func complete(_ outcome: Outcome) {
        let waiters = state.withLock { state -> [CheckedContinuation<Outcome, Never>] in
            guard state.outcome == nil else { return [] }
            state.outcome = outcome
            let result = state.waiters
            state.waiters.removeAll()
            return result
        }
        for waiter in waiters { waiter.resume(returning: outcome) }
    }

    /// Cancellation/timeout belong to the process owner: that code kills the
    /// worker (SIGKILL) and the handler still delivers its real exit. Do not
    /// fabricate an outcome or lose the signal in a race with early EOF.
    func wait() async -> Outcome {
        await withCheckedContinuation { continuation in
            let ready = state.withLock { state -> Outcome? in
                if let outcome = state.outcome { return outcome }
                state.waiters.append(continuation)
                return nil
            }
            if let ready { continuation.resume(returning: ready) }
        }
    }
}

enum LocalOutputStream {
    // A POSIX pipe read returns as soon as ANY bytes arrive. One yielded
    // delta per available chunk, not one Swift task/UI update per character.
    // No debounce timer, background queue backlog or unbounded AsyncStream.
    private static func next(_ fd: Int32) async throws -> [UInt8] {
        try await withCheckedThrowingContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                var buffer = [UInt8](repeating: 0, count: 4096)
                while true {
                    let n = buffer.withUnsafeMutableBytes { raw in Darwin.read(fd, raw.baseAddress, raw.count) }
                    if n >= 0 {
                        buffer.removeLast(buffer.count - n)
                        continuation.resume(returning: buffer); return
                    }
                    if errno != EINTR { continuation.resume(throwing: CocoaError(.fileReadUnknown)); return }
                }
            }
        }
    }

    static func read(_ handle: FileHandle, reasoning: Bool,
                     emit: @Sendable (String) throws -> Void) async throws -> OutputFilter {
        var filter = OutputFilter(reasoning: reasoning), decoder = WorkerUTF8()
        while true {
            try Task.checkCancellation()
            let bytes = try await next(handle.fileDescriptor)
            try Task.checkCancellation()
            let text = decoder.decode(bytes, final: bytes.isEmpty)
            let visible = filter.consumeChunk(text)
            if !visible.isEmpty { try emit(visible) }
            if bytes.isEmpty { return filter }
        }
    }
}
