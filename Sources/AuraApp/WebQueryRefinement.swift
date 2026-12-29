import AppKit
import Foundation

/// Local, conservative lexical preparation before network approval. No AI,
/// web request, translation, learned-word write or private context is used.
/// The caller must keep the original question for Qwen and explicitly show
/// the exact resulting search text(s) for approval before any network call.
@MainActor enum WebQueryRefinement {
    struct Proposal: Equatable, Sendable {
        let original: String
        /// Only recognized instruction prefixes were removed/normalized.
        let searchQuery: String
        /// A single unambiguous one-edit Russian spelling candidate, if any.
        let suggestedQuery: String?
        let note: String?
        var primaryQuery: String { suggestedQuery ?? searchQuery }
    }

    static func refine(_ original: String) -> Proposal {
        var local: (NSSpellChecker, String, Int)?
        var unavailable = false
        defer { if let (checker, _, tag) = local { checker.closeSpellDocument(withTag: tag) } }
        // Lazily engage the installed OS checker only for eligible Russian
        // words. Most ordinary queries never start a spell service at all.
        return refine(original) { word in
            if unavailable { return nil }
            if local == nil {
                let checker = NSSpellChecker.shared
                guard let language = checker.availableLanguages.first(where: { $0 == "ru" || $0 == "ru_RU" || $0 == "ru-RU" }) else {
                    unavailable = true
                    return nil
                }
                // Never switch the user's system language, teach or ignore words.
                local = (checker, language, NSSpellChecker.uniqueSpellDocumentTag())
            }
            guard let (checker, language, tag) = local else { return nil }
            func spellingRange(_ text: String) -> NSRange {
                var count = 0
                return checker.checkSpelling(of: text, startingAt: 0, language: language,
                                               wrap: false, inSpellDocumentWithTag: tag, wordCount: &count)
            }
            let range = spellingRange(word)
            guard range.location == 0 && range.length == word.utf16.count else { return nil }
            let suggestions = checker.guesses(forWordRange: NSRange(location: 0, length: word.utf16.count),
                                               in: word, language: language, inSpellDocumentWithTag: tag) ?? []
            guard suggestions.count <= 32 else { return [] }
            // A suggestion itself must be accepted by the same dictionary.
            return suggestions.filter { spellingRange($0).length == 0 }
        }
    }

    /// Pure seam for deterministic tests on any Mac, even without a Russian dictionary.
    /// nil means a checked/valid or unchecked word, [] means no usable candidate.
    static func refine(_ original: String, candidates: (String) -> [String]?) -> Proposal {
        let trimmed = original.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.count <= 400, trimmed.utf8.count <= 1_600,
              !trimmed.unicodeScalars.contains(where: {
                  $0.properties.generalCategory == .control || $0.properties.generalCategory == .format ||
                  $0.properties.generalCategory == .lineSeparator || $0.properties.generalCategory == .paragraphSeparator
              }) else {
            return .init(original: original, searchQuery: trimmed, suggestedQuery: nil, note: nil)
        }
        let query = lexicalTopic(trimmed)
        let changedPrefix = query != trimmed
        let corrected = correction(in: query, candidates: candidates)
        let note: String?
        switch (changedPrefix, corrected != nil) {
        case (true, true): note = "Уточнена формулировка и предложено исправление опечатки на Mac."
        case (true, false): note = "Уточнена поисковая формулировка на Mac."
        case (false, true): note = "Предложено исправление опечатки на Mac."
        case (false, false): note = nil
        }
        return .init(original: original, searchQuery: query, suggestedQuery: corrected, note: note)
    }

    private static func lexicalTopic(_ raw: String) -> String {
        if let scoped = WebDiscovery.scopedHistory(raw) { return scoped.qualified }
        // Strip an unmistakable conversational lead only if the CURRENT
        // question names its own subject. Don't resolve "а ещё?" from chat.
        if let rest = tail(raw, removing: "а история ") {
            let cleaned = rest.trimmingCharacters(in: CharacterSet(charactersIn: "?! "))
            if !cleaned.isEmpty { return "история " + cleaned }
        }
        for phrase in ["какие ещё есть ", "какие еще есть "] {
            if let words = tail(raw, removing: phrase) {
                let topic = words.trimmingCharacters(in: CharacterSet(charactersIn: "?! "))
                if topic.split(whereSeparator: { !$0.isLetter }).count >= 2 { return topic }
            }
        }
        // Retain the request's historical qualifier. Removing 'история'
        // would turn a history task into an unrelated definition.
        let historyVerbs = ["напиши мне историю ", "расскажи мне историю ", "найди мне историю ",
                            "напиши историю ", "расскажи историю ", "найди историю ",
                            "поищи историю ", "покажи историю "]
        for prefix in historyVerbs {
            if let rest = tail(raw, removing: prefix) { return "история " + rest }
        }
        // These are explicit lookup instructions, not the actual question.
        // Do not remove generic interrogatives (such as "что такое" or
        // "почему") from the primary web query, or alter quoted phrases.
        let lookup = ["найди в интернете информацию об ", "найди в интернете информацию о ",
                      "поищи в интернете информацию об ", "поищи в интернете информацию о ",
                      "найди в интернете информацию про ", "поищи в интернете информацию про ",
                      "найди в интернете ", "поищи в интернете ",
                      "найди информацию об ", "найди информацию о ", "поищи информацию об ",
                      "поищи информацию о "]
        for prefix in lookup {
            guard let rest = tail(raw, removing: prefix) else { continue }
            if let subject = tail(rest, removing: "историю ") { return "история " + subject }
            return rest
        }
        return raw
    }

    private static func tail(_ raw: String, removing prefix: String) -> String? {
        guard let range = raw.range(of: prefix, options: [.anchored, .caseInsensitive]) else { return nil }
        let rest = String(raw[range.upperBound...]).trimmingCharacters(in: .whitespaces)
        return rest.contains(where: { $0.isLetter || $0.isNumber }) ? rest : nil
    }

    private static let russian = CharacterSet(charactersIn: "абвгдеёжзийклмнопрстуфхцчшщъыьэюя")
    private static let naturalRussian = CharacterSet(charactersIn:
        " абвгдеёжзийклмнопрстуфхцчшщъыьэюяАБВГДЕЁЖЗИЙКЛМНОПРСТУФХЦЧШЩЪЫЬЭЮЯ.,!?")
    private static let wordRegex = try! NSRegularExpression(pattern: #"[А-Яа-яЁё]+"#)

    private static func correction(in query: String, candidates: (String) -> [String]?) -> String? {
        // Conservative: leave query text with quotes, URLs, digits, paths,
        // hyphenated names, Latin/product/code tokens or other scripts alone.
        // Capitalized entities inside the sentence also suppress spell edits.
        guard query.unicodeScalars.allSatisfy(naturalRussian.contains) else { return nil }
        let matches = wordRegex.matches(in: query, range: NSRange(query.startIndex..., in: query))
        let words = matches.compactMap { Range($0.range, in: query) }.map { ($0, String(query[$0])) }
        guard (2...16).contains(words.count),
              !words.dropFirst().contains(where: { item in item.1 != item.1.lowercased() }) else { return nil }
        let options = words.dropFirst().filter { item in
            (9...32).contains(item.1.count) && item.1.unicodeScalars.allSatisfy(russian.contains)
        }
        guard options.count <= 8 else { return nil }
        var possible = [(Range<String.Index>, String)]()
        for (range, word) in options {
            guard let suggestions = candidates(word), suggestions.count <= 32 else { continue }
            // Preserve the ending, not just edit distance; this avoids
            // replacing a term with another inflection, especially in Russian.
            let close = Set(suggestions.filter { candidate in
                (8...33).contains(candidate.count) && candidate.unicodeScalars.allSatisfy(russian.contains) &&
                candidate.suffix(3) == word.suffix(3) && oneEdit(word, candidate)
            })
            guard close.count == 1, let replacement = close.first else { continue }
            possible.append((range, replacement))
            if possible.count > 1 { return nil }
        }
        guard let (range, replacement) = possible.first else { return nil }
        var corrected = query
        corrected.replaceSubrange(range, with: replacement)
        guard corrected != query, corrected.count <= 400, corrected.utf8.count <= 1_600 else { return nil }
        return corrected
    }

    /// Exactly one insertion, deletion, substitution, or adjacent transposition.
    /// No distant fuzzy spelling or synonym substitution is permitted.
    static func oneEdit(_ first: String, _ second: String) -> Bool {
        let a = Array(first), b = Array(second)
        guard a != b, abs(a.count - b.count) <= 1 else { return false }
        if a.count == b.count {
            let changes = a.indices.filter { a[$0] != b[$0] }
            if changes.count == 1 { return true }
            guard changes.count == 2, changes[1] == changes[0] + 1 else { return false }
            return a[changes[0]] == b[changes[1]] && a[changes[1]] == b[changes[0]]
        }
        let shorter = a.count < b.count ? a : b
        let longer = a.count < b.count ? b : a
        var i = 0
        while i < shorter.count && shorter[i] == longer[i] { i += 1 }
        return Array(shorter.dropFirst(i)) == Array(longer.dropFirst(i + 1))
    }
}
