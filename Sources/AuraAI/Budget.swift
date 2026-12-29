import Foundation
import Darwin

/// One atomic JSON record per UTC day. No request text, endpoint, model or credentials.
struct Budget: Sendable {
    struct Reservation: Sendable { let day: String; let cost: Double }
    private struct Day: Codable {
        var cost: Double = 0
        var pending: Double = 0
        var tokens = 0
    }
    let directory: URL
    init(directory: URL = DonetStorage.root) {
        self.directory = directory
    }

    private func access<T>(writing: Bool, _ body: (inout [String: Day]) throws -> T) throws -> T {
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            let target = directory.appending(path: "spending-v1.json")
            let fd = open(target.path + ".lock", O_CREAT | O_RDWR | O_CLOEXEC | O_NOFOLLOW, 0o600)
            guard fd >= 0 else { throw AIError.ledger }
            defer { close(fd) }
            guard flock(fd, LOCK_EX) == 0 else { throw AIError.ledger }
            defer { flock(fd, LOCK_UN) }
            var days: [String: Day] = [:]
            if FileManager.default.fileExists(atPath: target.path) {
                days = try JSONDecoder().decode([String: Day].self, from: Data(contentsOf: target))
                guard days.values.allSatisfy({ $0.cost >= 0 && $0.pending >= 0 && (0...1_000_000_000_000).contains($0.tokens) })
                    else { throw AIError.ledger }
            }
            let value = try body(&days)
            if writing { try JSONEncoder().encode(days).write(to: target, options: .atomic) }
            return value
        } catch let error as AIError { throw error }
        catch { throw AIError.ledger }
    }

    private static func day(_ date: Date) -> String { String(date.ISO8601Format().prefix(10)) }

    private func totals(_ days: [String: Day], day: String) -> AISpending {
        var totals = AISpending()
        for (date, item) in days where date.hasPrefix(day.prefix(7)) {
            if date == day { totals.today = item.cost + item.pending }
            totals.month += item.cost + item.pending
            totals.pending += item.pending
            totals.tokens += item.tokens
        }
        return totals
    }

    func spending(at date: Date = .now) throws -> AISpending {
        try access(writing: false) { totals($0, day: Self.day(date)) }
    }

    func check(_ cost: Double, settings: AISettings, reserve: Bool, at date: Date = .now) throws -> Reservation {
        try access(writing: reserve) { days in
            let day = Self.day(date)
            let spent = totals(days, day: day)
            guard cost.isFinite, cost > 0, spent.today + cost <= settings.dailyLimit,
                  spent.month + cost <= settings.monthlyLimit else { throw AIError.budget }
            if reserve { days[day, default: Day()].pending += cost }
            return Reservation(day: day, cost: cost)
        }
    }

    // Cancelled or interrupted replies without usage keep their reservation through the budget window.
    func settle(_ reservation: Reservation, usage: AIUsage?) throws {
        try access(writing: true) { days in
            guard var item = days[reservation.day], item.pending + 1e-10 >= reservation.cost else { throw AIError.ledger }
            item.pending = max(0, item.pending - reservation.cost)
            if let usage {
                item.cost += usage.cost
                item.tokens += usage.inputTokens + usage.outputTokens
            }
            days[reservation.day] = item
        }
    }
}
