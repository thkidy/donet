import AuraAI
import AuraMemory
import Foundation

struct DiscoveredWebSource: Sendable {
    let result: WebSearchResult
    let provider: String
}

/// Only the fixed provider name and a bounded, typed outcome go to the UI.
/// No raw response, exception, search term or response URL is included.
struct WebProviderReport: Equatable, Sendable {
    enum Outcome: Equatable, Sendable {
        case found(Int), empty, failed(WebSearchError)
    }
    let name: String
    let outcome: Outcome

    var notice: String? {
        let reason: String
        switch outcome {
        case .found: return nil
        case .empty: reason = "совпадений нет"
        case .failed(let error):
            switch error {
            case .timedOut: reason = "истёк срок ожидания"
            case .offline: reason = "нет интернета"
            case .rateLimited: reason = "лимит запросов"
            case .unavailable: reason = "не удалось подключиться"
            case .httpStatus(403): reason = "сервис отказал в доступе"
            case .httpStatus(let code) where (500..<600).contains(code): reason = "временный сбой сервиса (HTTP \(code))"
            case .httpStatus(let code): reason = "запрос отклонён (HTTP \(code))"
            case .nonJSONResponse: reason = "ответ не в формате JSON"
            case .malformedJSON: reason = "повреждённый JSON"
            case .invalidResponse: reason = "неизвестный формат выдачи"
            case .serviceError: reason = "ошибка сервиса"
            case .redirect: reason = "перенаправление не разрешено"
            case .tooLarge: reason = "слишком большой ответ"
            case .noUsableSources: reason = "нет пригодных ссылок с описанием"
            case .invalidQuery, .sensitiveQuery: reason = "запрос не разрешён"
            }
        }
        return "\(name): \(reason)"
    }
}

struct WebDiscoveryFailure: LocalizedError, Sendable {
    let reports: [WebProviderReport]
    var errorDescription: String? {
        "Источники не получены. " + reports.compactMap(\.notice).joined(separator: "; ") + "."
    }
}

struct WebDiscoveryBatch: Sendable {
    let sources: [DiscoveredWebSource]
    let reports: [WebProviderReport]
    var notice: String { reports.compactMap(\.notice).joined(separator: "; ") }
    var names: String {
        var seen = Set<String>()
        return sources.map(\.provider).filter { seen.insert($0).inserted }.joined(separator: " + ")
    }
}

enum WebDiscovery {
    struct ScopedHistory {
        let qualified: String
        let scopePrefix: String
    }

    // An explicit worldwide scope followed by "not only [country]" is
    // NOT a request to search for that country. Quoted names, extra clauses
    // ("... but also ..."), and context-dependent questions stay untouched.
    // Only known *country* forms are accepted; "not only stations" is a
    // different subject and must not be dropped. No previous turn is read.
    static func scopedHistory(_ raw: String) -> ScopedHistory? {
        guard raw.count <= 400, raw.utf8.count <= 1_600,
              let match = scopedHistoryPattern.firstMatch(in: raw, range: NSRange(raw.startIndex..., in: raw)),
              let scopeRange = Range(match.range(at: 1), in: raw), let topicRange = Range(match.range(at: 2), in: raw) else { return nil }
        let scope = String(raw[scopeRange]), topic = String(raw[topicRange])
        return .init(qualified: "история " + scope + " " + topic, scopePrefix: "история " + scope + " ")
    }

    private static let scopedHistoryPattern = try! NSRegularExpression(pattern:
        #"(?i)\A(?:а +)?история +(глобального|глобальной|глобальных|мирового|мировой|мировых|всемирного|всемирной|всемирных) +([а-яё-]+(?: +[а-яё-]+){0,12}) *[?,.!] +не +только +(?:в +)?(?:россии|рф|ссср|сша|китая|китае|японии|германии|франции|италии|канады|канаде|австралии|индии|великобритании) *[?!.]?\z"#)

    static func shouldSupplement(_ query: String) -> Bool {
        let lower = query.lowercased()
        guard lower.unicodeScalars.contains(where: { (0x0400...0x04FF).contains($0.value) }) else { return false }
        // General web remains the source for fast-moving facts. Wiki is a
        // separately approved, reference/encyclopedia source only.
        return !["сегодня", "новост", "погода", "курс валют", "котировк", "цена сейчас",
                  "сейчас происходит", "прямо сейчас", "свежие", "последние новости", "текущая цена", "который час", "время сейчас", "сколько времени"]
            .contains(where: { lower.contains($0) })
    }

    /// Strip only an unmistakable leading Russian question phrase for the
    /// encyclopedia lookup. Never translate, invent keywords, strip names or
    /// modify the actual question sent to Mwmbl / Qwen. Preview both strings.
    static func encyclopediaTopic(_ query: String, originalQuestion: String? = nil) -> String {
        // Parallel general encyclopedia topic for an explicitly international
        // comparison. The main index keeps the geographic scope; the original
        // complete question always reaches the local answer model. Extract
        // only visible current terms, never invent another lookup/retry.
        if let originalQuestion, let scope = scopedHistory(originalQuestion),
           query.hasPrefix(scope.scopePrefix) {
            let subject = String(query.dropFirst(scope.scopePrefix.count))
            let overview = "история " + subject
            // Preserve lexicalized single terms (e.g. история мировой войны)
            // and names if the remainder cannot stand alone as a topic.
            if subject.split(separator: " ").count >= 2, subject == subject.lowercased(),
               (try? WebSearchContext.query(overview)) == overview { return overview }
        }
        let prefixes = [
            "найди в интернете информацию о ", "найди в интернете информацию об ",
            "найди в интернете ", "поищи в интернете ", "объясни, что такое ", "объясни что такое ",
            "почему происходит ", "почему происходят ",
            "как происходит ", "как происходят ", "почему возникает ", "почему возникают ",
            "как возникает ", "как возникают ", "как устроена ", "как устроено ", "как устроены ",
            "как устроен ", "что такое ", "что означает ", "что значит ", "расскажи про "
        ]
        for prefix in prefixes {
            guard let range = query.range(of: prefix, options: [.anchored, .caseInsensitive]) else { continue }
            let tail = String(query[range.upperBound...])
            let topic = tail.trimmingCharacters(in: .whitespacesAndNewlines)
                .trimmingCharacters(in: CharacterSet(charactersIn: "?!"))
                .trimmingCharacters(in: .whitespacesAndNewlines)
            // Article names containing punctuation/quotes inside remain intact.
            if !topic.isEmpty, (try? WebSearchContext.query(topic)) == topic { return topic }
        }
        return query
    }

    private struct Reply: Sendable {
        let index: Int
        let results: [WebSearchResult]
        let error: WebSearchError?
    }
    private enum Outcome: Sendable { case reply(Reply), deadline }

    private static func fetch(_ provider: any WebSearchProvider, query: String, index: Int) async -> Outcome {
        do {
            try Task.checkCancellation()
            let received = try await provider.search(query)
            let results = WebSearchContext.allowed(received)
            if !received.isEmpty && results.isEmpty { throw WebSearchError.noUsableSources }
            return .reply(.init(index: index, results: results, error: nil))
        } catch {
            return .reply(.init(index: index, results: [], error: (error as? WebSearchError) ?? .unavailable))
        }
    }

    private static func rank(_ items: [WebSearchResult], query: String) -> [WebSearchResult] {
        let ignored: Set<String> = ["что","как","где","какой","какие","это","для","найди","расскажи","пожалуйста","the","and","what","with"]
        let terms = Set(query.lowercased().split { !$0.isLetter && !$0.isNumber }
            .map(String.init).filter { $0.count >= 3 && !ignored.contains($0) })
        let exact = query.lowercased().trimmingCharacters(in: .whitespacesAndNewlines)
        func relevance(_ item: WebSearchResult) -> Int {
            let title = item.title.lowercased(), snippet = item.snippet.lowercased()
            let topicBoost = title == exact ? 12 : (exact.count >= 3 && title.contains(exact) ? 5 : 0)
            return topicBoost + terms.reduce(0) { $0 + (title.contains($1) ? 2 : 0) + (snippet.contains($1) ? 1 : 0) }
        }
        return items.enumerated().sorted {
            let a = relevance($0.element), b = relevance($1.element)
            return a == b ? $0.offset < $1.offset : a > b
        }.map(\.element)
    }

    /// The supplemental provider is non-nil only when listed in the user's
    /// exact approval preview. Each receives its individually approved query.
    /// The shared deadline is implemented by cancelling outstanding requests,
    /// not by silently sending a third query or waiting for a second LLM.
    static func gather(query: String, primary: any WebSearchProvider,
                       supplemental: (any WebSearchProvider)?, approvedTopic: String? = nil,
                       deadline: Duration = .seconds(7)) async throws -> WebDiscoveryBatch {
        // The optional approvedTopic is captured from the exact confirmation.
        // For direct test/legacy callers, leave the original query untouched.
        let topic = approvedTopic ?? query
        guard (try? WebSearchContext.query(topic)) == topic else { throw WebSearchError.invalidQuery }
        let providerCount = supplemental == nil ? 1 : 2
        let replies = await withTaskGroup(of: Outcome.self, returning: [Reply].self) { group in
            group.addTask { await fetch(primary, query: query, index: 0) }
            if let supplemental {
                group.addTask { await fetch(supplemental, query: topic, index: 1) }
            }
            group.addTask {
                do { try await Task.sleep(for: deadline) } catch {}
                return .deadline
            }
            var seen: [Reply] = []
            while let event = await group.next() {
                switch event {
                case .reply(let item): seen.append(item)
                case .deadline: group.cancelAll(); return seen
                }
                if seen.count == providerCount { group.cancelAll(); return seen }
            }
            return seen
        }
        try Task.checkCancellation()
        let primaryReply = replies.first { $0.index == 0 }
        let wikiReply = replies.first { $0.index == 1 }
        let web = supplemental == nil ? (primaryReply?.results ?? []) : rank(primaryReply?.results ?? [], query: query)
        let wiki = rank(wikiReply?.results ?? [], query: topic)
        func report(_ reply: Reply?, name: String) -> WebProviderReport {
            guard let reply else { return .init(name: name, outcome: .failed(.timedOut)) }
            if let error = reply.error { return .init(name: name, outcome: .failed(error)) }
            return .init(name: name, outcome: reply.results.isEmpty ? .empty : .found(reply.results.count))
        }
        var reports = [report(primaryReply, name: primary.displayName)]
        if let supplemental { reports.append(report(wikiReply, name: supplemental.displayName)) }

        guard !web.isEmpty || !wiki.isEmpty else {
            // Only call the result empty if every authorized provider really
            // completed with zero matches. Don't blame the user's wording
            // for an upstream failure, lost deadline, bad body or HTTP 429.
            if reports.allSatisfy({ $0.outcome == .empty }) { throw WebSearchFlowError.empty }
            throw WebDiscoveryFailure(reports: reports)
        }
        // Reserve space for the encyclopedia on a Russian reference query.
        // A weak general web index cannot occupy all five source slots.
        // Fill unused and duplicate slots with remaining real web results;
        // one Wiki hit + five web hits must not collapse to only three.
        let wikiCap = supplemental.map { provider in
            wiki.prefix(3).map { DiscoveredWebSource(result: $0, provider: provider.displayName) }
        } ?? []
        let webCap = web.map { DiscoveredWebSource(result: $0, provider: primary.displayName) }
        var seenURLs = Set<String>()
        var combined: [DiscoveredWebSource] = []
        for item in wikiCap + webCap {
            var canonical = URLComponents(url: item.result.url, resolvingAgainstBaseURL: false)
            canonical?.fragment = nil
            if canonical?.path.isEmpty == true { canonical?.path = "/" }
            guard seenURLs.insert(canonical?.string ?? item.result.url.absoluteString).inserted else { continue }
            combined.append(item)
            if combined.count == WebSearchPolicy.maxResults { break }
        }
        return .init(sources: combined, reports: reports)
    }
}
