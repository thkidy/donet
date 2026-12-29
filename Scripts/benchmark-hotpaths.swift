// Offline microbenchmark on generated data only. Run from the checkout:
// out=$(mktemp -d); swiftc -O -swift-version 6 -parse-as-library Sources/AuraMemory/*.swift Sources/AuraAI/LocalOutputStream.swift Scripts/benchmark-hotpaths.swift -o "$out/hotpaths" && "$out/hotpaths"
// No parameters, model, external services or existing archive are used.
import Foundation
import Synchronization

@main struct HotPathBenchmark {
    static func time<T>(_ work: () async throws -> T) async rethrows -> (Double, T) {
        let start = DispatchTime.now().uptimeNanoseconds
        let result = try await work()
        return (Double(DispatchTime.now().uptimeNanoseconds - start) / 1_000_000, result)
    }
    static func median(_ numbers: [Double]) -> String {
        String(format: "%.3f", numbers.sorted()[numbers.count / 2])
    }

    static func sidebar() async throws {
        let store = try Archive()
        let keys = (0..<30).map { _ in UUID() }
        let answer = String(repeating: "A synthetic local answer. ", count: 1024)
        for i in 0..<180 {
            var turn = Turn(thread: keys[i % keys.count], question: "Test conversation \(i).", answer: answer, model: "fixture")
            turn.date = Date(timeIntervalSince1970: Double(i + 1))
            try await store.insert(turn)
        }
        // Former production query + Swift dedup. Compare on the exact same DB,
        // including any new indexes used by other features: conservative baseline.
        func old() async throws -> ([UUID], Int) {
            let rows = try await store.history()
            var seen = Set<UUID>()
            let chosen = rows.filter { seen.insert($0.thread).inserted }
            return (chosen.map(\.id), rows.reduce(0) { $0 + $1.answer.utf8.count })
        }
        func new() async throws -> ([UUID], Int) {
            let rows = try await store.recentConversations()
            return (rows.map(\.id), rows.reduce(0) { $0 + $1.answer.utf8.count })
        }
        var oldTimes = [Double](), newTimes = [Double](), byteCounts = [Int]()
        for i in 0..<17 {
            let lhs: (Double, ([UUID], Int)), rhs: (Double, ([UUID], Int))
            if i.isMultiple(of: 2) { lhs = try await time(old); rhs = try await time(new) }
            else { rhs = try await time(new); lhs = try await time(old) }
            precondition(lhs.1.0 == rhs.1.0 && rhs.1.0.count == 30)
            byteCounts = [lhs.1.1, rhs.1.1]
            if i >= 2 { oldTimes.append(lhs.0); newTimes.append(rhs.0) }
        }
        print("sidebar: 180 turns / 30 threads; 15 pairs; median ms \(median(oldTimes)) -> \(median(newTimes)); materialized answer bytes \(byteCounts)")
    }

    static func pipe() async throws {
        let expected = Array(repeating: "Синтетический ответ 🌍. ", count: 512).joined() + "Готово."
        let data = Data(("internal</think> " + expected + "<|im_end|>ignored").utf8)
        func read(chunked: Bool, packets: [Data] = [], visible expectedOutput: String = "") async throws -> Int {
            let pipe = Pipe(), output = Mutex(("", 0))
            let writer = Task.detached {
                if packets.isEmpty {
                    try pipe.fileHandleForWriting.write(contentsOf: data)
                } else {
                    for packet in packets {
                        try pipe.fileHandleForWriting.write(contentsOf: packet)
                        try await Task.sleep(for: .milliseconds(20))
                    }
                }
                try pipe.fileHandleForWriting.close()
            }
            defer { try? pipe.fileHandleForReading.close() }
            let receive: @Sendable (String) throws -> Void = { text in
                guard !text.isEmpty else { return }
                output.withLock { $0.0 += text; $0.1 += 1 }
            }
            let filter: OutputFilter
            if chunked { filter = try await LocalOutputStream.read(pipe.fileHandleForReading, reasoning: true, emit: receive) }
            else {
                var original = OutputFilter(reasoning: true)
                for try await char in pipe.fileHandleForReading.bytes.characters { try receive(original.consume(char)) }
                filter = original
            }
            try receive(filter.finish())
            try await writer.value
            return output.withLock {
                precondition($0.0.utf8.elementsEqual((packets.isEmpty ? expected : expectedOutput).utf8))
                return $0.1
            }
        }
        var oldTimes = [Double](), newTimes = [Double](), count = [Int]()
        for i in 0..<17 {
            let lhs: (Double, Int), rhs: (Double, Int)
            if i.isMultiple(of: 2) { lhs = try await time { try await read(chunked: false) }; rhs = try await time { try await read(chunked: true) } }
            else { rhs = try await time { try await read(chunked: true) }; lhs = try await time { try await read(chunked: false) } }
            count = [lhs.1, rhs.1]
            if i >= 2 { oldTimes.append(lhs.0); newTimes.append(rhs.0) }
        }
        print("pipe: \(data.count) bytes in one synthetic burst (not Qwen decode speed); 15 pairs; median ms \(median(oldTimes)) -> \(median(newTimes)); last nonempty callbacks \(count)")
        // Same pipe and reducer, paced flushes closer to how a model streams.
        // Count delivered UI-facing deltas, not frame rate or token latency.
        let fragments = Array(repeating: ["Луна", " идёт", " по", " небу", ". "], count: 6).flatMap { $0 }
        var packets = fragments.map { Data($0.utf8) }
        packets[0] = Data("</think>".utf8) + packets[0]
        let wanted = fragments.joined()
        let oldPaced = try await read(chunked: false, packets: packets, visible: wanted)
        let newPaced = try await read(chunked: true, packets: packets, visible: wanted)
        print("paced pipe: 30 flushed synthetic text fragments at 20ms spacing; visible callbacks \(oldPaced) -> \(newPaced); identical UTF-8")
    }
    static func main() async throws {
        try await sidebar()
        try await pipe()
    }
}
