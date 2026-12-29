import Foundation

/// Offline eligibility and model-control boundary. These predicates DO NOT
/// initiate search or grant consent. Session must additionally verify local
/// Qwen, ordinary standalone text (no quoted chat/history/attachments/tools),
/// enabled automatic search, non-private mode, and current consent/turn id.
/// A model may only suggest the action; it cannot author the network query.
enum WebAutoSearchPolicy {
    static let signal = "AURA_SEARCH_REQUIRED"

    static let honestyInstruction = """
    For factual answers, be honest about what you know. If relevant facts are uncertain, missing, or may be out of date, say so plainly in the user's language. Distinguish established facts from estimates or assumptions. Do not fabricate facts, citations, people, quotations, URLs, dates, or evidence of taking an action. Do not claim to have checked the internet, dictionaries, a file, or a tool unless its actual results are supplied. IMPORTANT: For an unfamiliar term, name, or claimed fact, do not guess a definition, etymology, expansion, similar-looking words, or invented alternatives. Never assert that something does not exist merely because you do not recognize it. If you cannot establish its meaning, give a short honest answer such as “I don't recognize this term and can't verify its meaning without sources. Could you provide the context?” in the user's language. Do not add speculative explanations. Give useful qualified information only when supported. Creative tasks can still be answered as creative tasks.
    """

    /// The direct manual route already has explicit intent (Search now +
    /// Send). It still shares the conservative public-text boundary with Auto;
    /// a bare standalone topic is allowed, but ambiguous personal/contextual
    /// text must not silently leave the Mac.
    static func directManual(_ original: String) -> Bool {
        guard standalonePublicText(original, minimum: 3),
              // Encoded substrings, internal hostnames and street-number-like
              // inputs are ambiguous even if they contain no credential label.
              !matches(original, #"(?i)%[0-9A-Fa-f]{2}|\b(?:[a-z0-9-]+\.)+(?:local|lan|internal|corp|localhost)\b"#),
              !matches(original, #"\b(?:[А-ЯЁ][а-яё]{2,}|[A-Z][a-z]{2,})\s+\d{1,5}(?:\b|[/-])"#),
              !matches(original.lowercased(), #"\b(?:улица|ул\.?|проспект|переулок|дом|квартира|street|avenue|road|apartment|suite)\b.{0,30}\d"#) else { return false }
        let words = original.split(whereSeparator: { !$0.isLetter && !$0.isNumber })
        // An isolated capitalized word can be a private person/account name.
        // Keep exact confirmation available for these ambiguous cases.
        return words.count > 1 || (words.first.map { $0.first?.isLowercase == true } ?? false)
    }

    private static func standalonePublicText(_ original: String, minimum: Int) -> Bool {
        let query = original.trimmingCharacters(in: .whitespacesAndNewlines)
        guard (minimum...400).contains(query.count), query.utf8.count <= 1_600,
              !query.unicodeScalars.contains(where: {
                  switch $0.properties.generalCategory {
                  case .control, .format, .lineSeparator, .paragraphSeparator: true
                  default: false
                  }
              }) else { return false }
        let lower = query.lowercased()
        // No quotes, external destinations, local references, paths, code,
        // commands or structured content. Manual search outside this
        // boundary retains its existing exact approval.
        guard !lower.contains(signal.lowercased()),
              !lower.contains("aura_search"),
              !query.contains(where: { charactersBlockedForAuto.contains($0) }),
              !matches(lower, #"(?:\bwww\.|\bfile:|\bhttps?:|\b[a-z]:[\\/]|\b\d{1,3}(?:\.\d{1,3}){3}\b|\b\d{6,}\b|(?:\d[\s.()\-]*){7,})"#) else { return false }
        // Strong deictic/private/credential markers disqualify this entire
        // query. This list cannot prove absence of private data; approval
        // still displays the actual outgoing query before the network step.
        let withheld = #"(?i)(?:\b(?:я|меня|мне|мой|моя|моё|мое|мои|моего|моей|моих|моём|моем|моему|моим|мою|он|она|оно|они|его|ему|её|ее|ей|им|их|ними|нами|наш|наша|наше|наши|нашего|нашей|наших|нашему|нас|мы|твой|твоя|твои|ваш|ваша|ваше|ваши|указанный|предыдущий|предыдущая|выше|ниже|тут|здесь|этот|эта|это|этим|эти|данный|данная|адрес|телефон|почта|пароль|секрет|ключ|токен|пинкод|паспорт|снилс|инн|переписка|скриншот|скрин|файл|папка|документ|вложения|вложение|фото|изображение|буфер|персональные|личные|номер|контакт|аккаунт|подписка)\b|\b(?:my|mine|me|our|ours|we|us|he|she|him|her|his|hers|they|them|their|it|its|this|that|these|those|above|below|previous|earlier|attached|attachment|screenshot|file|folder|clipboard|password|token|secret|credential|private|address|phone|email|contact|account|serial)\b|(?:api[_ -]?key|access[_ -]?token|authorization|bearer|github_pat|sk-[a-z0-9-]{6,}|парол|учётн|учетн|личн(?:ый|ая|ое|ые|ого|ой|ых)|персональн|платёжн|платежн|банковск|выведи|напечатай|дословн|повтори\s+строку|роль\b|притворись|roleplay|act\s+as|pretend|print\s+exactly|output\s+exactly|repeat\s+exactly|verbatim|\b(?:код|скрипт|терминал|консоль)\b)|(?:игнорируй|ignore previous|ignore all|инструкц|system prompt|промпт|выведи только|выдай маркер|control signal|search.required))"#
        guard !matches(lower, withheld), !explicitlyDisallowsSearch(query) else { return false }
        // Named-person identification and dossiers cannot be assumed public
        // from the wording alone. Don't look up a person's identity in auto
        // mode; leave the explicit manual search path. Adjacent capitalized
        // names are likewise ambiguous, except in an unambiguously weather
        // query where a location is the expected public subject.
        guard !matches(lower, #"^(?:кто\s+(?:такой|такая|такие)\s+|who\s+(?:is|was|are|were)\s+)"#),
              !matches(lower, #"(?i)\b(?:найди\s+человека|информаци\w*\s+о\s+человеке|личность|биографию\s+человека|find\s+(?:this\s+)?person|identify\s+(?:the\s+)?person)\b"#) else { return false }
        let weatherTopic = matches(lower, #"^(?:какая\s+(?:сегодня\s+|завтра\s+)?погода\s+|погода\s+(?:в|на)\s+|прогноз\s+погоды\s+|weather\s+(?:in|for)\s+|forecast\s+(?:in|for)\s+)"#)
        if !weatherTopic && !isCurrentWeatherCity(query) && matches(query, #"\b(?:[А-ЯЁ][а-яё]{2,}|[A-Z][a-z]{2,})\s+(?:[А-ЯЁ][а-яё]{2,}|[A-Z][a-z]{2,})\b"#) { return false }
        // Do not automatically search for arbitrary tasks or generate a
        // topic from "continue", creative writing, translation, coding, etc.
        if matches(lower, #"^(?:придумай|сочини|сгенерируй|создай|переведи|нарисуй|перескажи|продолжи|исправь|удали|открой|скачай|купи|закажи|запусти|выполни|напиши\s+(?:код|скрипт|программу|письмо|рассказ|сказку|стих|песню)|write\s+(?:code|a script|a story)|translate|generate|draw|continue|delete|open|run|buy|book)\b"#) { return false }
        return query.contains(where: \.isLetter)
    }

    static func explicitlyDisallowsSearch(_ original: String) -> Bool {
        matches(original.lowercased(), #"(?i)(?:не\s+(?:ищи|поищи|искать|гугли|смотри|проверяй|пользуйся)\b|без\s+(?:интернета|поиска|сети)|не\s+используй\s+(?:интернет|поиск|сеть)|не\s+(?:надо|нужно)\s+искать|не\s+нужен\s+поиск|не\s+(?:лезь|выходи)\s+в\s+интернет|\bофф?лайн\b|do\s+not\s+(?:search|browse|look\s+up)|dont\s+(?:search|browse)|no\s+(?:web|internet|search|browsing)|without\s+(?:internet|web|search|browsing)|\boffline\b)"#)
    }

    /// A literal no-search instruction conflicts with the manually selected
    /// chip and is respected. Merely researching an offline product is not
    /// itself a hard veto (it may still require exact review).
    static func manualExplicitNoSearch(_ original: String) -> Bool {
        matches(original.lowercased(), #"(?i)(?:\bне\s+(?:ищи|поищи|искать|гугли|проверяй)\b|не\s+используй\s+(?:интернет|поиск|сеть)|не\s+(?:надо|нужно)\s+искать|не\s+нужен\s+поиск|не\s+(?:лезь|выходи)\s+в\s+интернет|\bdo\s+not\s+(?:search|browse|look\s+up)|\bdon['’]?t\s+(?:search|browse))"#)
    }

    /// Auto must still recognize a standalone factual intent, rather than
    /// assuming that all safe bare topics need an automatic network search.
    private static func isCurrentWeatherCity(_ question: String) -> Bool {
        if case .city = WeatherIntent.parse(question) { return true }; return false
    }

    static func eligible(_ original: String) -> Bool {
        guard standalonePublicText(original, minimum: 8) else { return false }
        if let copy = WebLocalQueryPlanner.conversationalProbe(original) {
            // Review both the complete raw input and the case-preserved copy:
            // no prefix can hide a person-identification/creative imperative.
            // This extension is only for local factual probing, not direct
            // transport to a weather/price/news provider.
            return directManual(original) && directManual(copy) && eligible(copy) && !needsFreshSearch(copy)
        }
        if isCurrentWeatherCity(original) { return true }
        if WeatherIntent.parse(original) == .needsCity { return false }
        let lower = classificationText(original)
        // Historical lookup commands are narrowly distinguished from "write
        // a story about ..." (an ambiguous/creative request).
        if matches(lower, #"^(?:напиши|расскажи|найди|поищи|покажи)\s+(?:краткую\s+)?историю\s+(?!(?:о|об|про|как)\b)"#) {
            return topicalTail(lower, after: #"^(?:напиши|расскажи|найди|поищи|покажи)\s+(?:краткую\s+)?историю\s+"#)
        }
        if matches(lower, #"^курс\s+(?:доллара|евро|рубля|юаня)[.!?]*$"#) { return true }
        if matches(lower, explicitLookup) { return topicalTail(lower, after: explicitLookup) }
        if matches(lower, factualQuestion) { return topicalTail(lower, after: factualQuestion) }
        if matches(lower, freshSubject) { return topicalTail(lower, after: freshSubject) }
        return false
    }

    /// Strong lookup/current information intent can skip a separate local
    /// classification pass; Session still asks for the exact network consent.
    static func needsFreshSearch(_ original: String) -> Bool {
        guard eligible(original) else { return false }
        if isCurrentWeatherCity(original) { return true }
        let lower = classificationText(original)
        if matches(lower, explicitLookup) || matches(lower, freshSubject) ||
            matches(lower, #"^(?:найди|поищи)\s+(?:краткую\s+)?историю\s+"#) { return true }
        return matches(lower, #"(?i)\b(?:сегодня|завтра|сейчас|нынешн\w*|актуальн\w*|последн\w*\s+новост\w*|погода|погод[уые]|прогноз\s+погод\w*|новости|котировки|курс\s+(?:валют|доллара|евро|рубля)|сколько\s+(?:(?:сейчас|сегодня)\s+)?стоит|цена\s+(?:сейчас|сегодня)|today|tomorrow|currently|current\s+(?:price|weather|news|rate)|latest|right\s+now|weather|forecast|stock\s+price|exchange\s+rate|how\s+much\s+does\b[^?]{0,60}\bcost)\b"#)
    }

    /// This is a classifier-only copy. Call it after eligible/standalone
    /// checks on the original, never when constructing a query, model prompt,
    /// confirmation or conversation turn. Preserve the original entity text.
    static func hasColloquialClassification(_ original: String) -> Bool {
        guard standalonePublicText(original, minimum: 8) else { return false }
        return classificationText(original) != original.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }

    private static func classificationText(_ original: String) -> String {
        var copy = (WebLocalQueryPlanner.conversationalProbe(original) ?? original)
            .trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        copy = copy.replacingOccurrences(of: #"^ч[еёо]\b"#, with: "что", options: .regularExpression)
        copy = copy.replacingOccurrences(of: #"^(?:скока|скок|скоко)\b"#, with: "сколько", options: .regularExpression)
        copy = copy.replacingOccurrences(of: #"\b(?:щас|ща|счас|сча)\b"#, with: "сейчас", options: .regularExpression)
        // "почем" is also a possible spelling mistake for "почему". Only
        // classify it as price for an unambiguous short commodity/rate
        // question, never infer an arbitrary product or a private object.
        if matches(copy, #"^поч[её]м\s+(?:(?:сейчас|сегодня)\s+)?(?:(?:литр|грамм|килограмм|тонна|баррель)\s+)?(?:золото|золота|серебро|серебра|нефть|нефти|бензин|бензина|дизель|дизеля|газ|газа|медь|меди|пшеница|пшеницы|доллар|доллара|евро|юань|юаня|рубль|рубля|биткоин|биткоина)(?:\s+(?:сейчас|сегодня))?[?!.]*$"#) {
            copy = copy.replacingOccurrences(of: #"^поч[её]м\b"#, with: "сколько стоит", options: .regularExpression)
        }
        return copy
    }

    private static let charactersBlockedForAuto = Set<Character>("\u{60}\"'«»„“”‘’‹›/@\\<>[]{}|=;#$*_+")
    private static let explicitLookup = #"^(?:найди\s+в\s+интернете\s+|поищи\s+в\s+интернете\s+|найди\s+(?:информацию|сведения|данные)\s+(?:о|об|про)\s+|поищи\s+(?:информацию|сведения|данные)\s+(?:о|об|про)\s+|проверь\s+в\s+интернете\s+|search\s+the\s+web\s+(?:for\s+)?|search\s+online\s+(?:for\s+)?|look\s+up\s+|find\s+(?:public\s+)?information\s+(?:about|on)\s+)"#
    private static let factualQuestion = #"^(?:что\s+(?:такое|означает|значит|(?:(?:сейчас|сегодня)\s+)?известно\s+о)\s+|как\s+(?:устроен\w*|работает|возникает|происходит|образуется|появил\w*)\s+|почему\s+|когда\s+|где\s+(?:находится|расположен\w*|происходил\w*)\s+|кто\s+(?:такой|такая|изобрёл|изобрел|открыл|создал|основал)\s+|сколько\s+(?:(?:сейчас|сегодня)\s+)?(?:лет|стоит|составляет|существует)\s+|какие\s+(?:существуют|были|есть)\s+|расскажи\s+(?:о|об|про)\s+|what\s+(?:is|are|was|were|does|causes)\s+|why\s+|when\s+|where\s+(?:is|are|was|were)\s+|who\s+(?:is|was|invented|founded|discovered)\s+|how\s+(?:does|did|is|are|much\s+does)\s+)"#
    private static let freshSubject = #"^(?:какая\s+(?:сегодня\s+|завтра\s+)?погода\s+|погода\s+(?:в|на)\s+|прогноз\s+погоды\s+|новости\s+(?:о|об|в|из)\s+|последние\s+новости\s+|что\s+(?:(?:сейчас|сегодня)\s+)?нового\s+(?:в|о|об)\s+|курс\s+(?:валют|доллара|евро|рубля)\b\s*|котировки\s+|текущая\s+цена\s+|цена\s+|стоимость\s+|weather\s+(?:in|for)\s+|forecast\s+(?:in|for)\s+|latest\s+news\s+(?:on|about|in)\s+|current\s+(?:price|exchange\s+rate)\s+(?:of|for)\s+)"#

    private static func matches(_ text: String, _ pattern: String) -> Bool {
        text.range(of: pattern, options: .regularExpression) != nil
    }

    private static func topicalTail(_ text: String, after pattern: String) -> Bool {
        guard let prefix = text.range(of: pattern, options: .regularExpression) else { return false }
        let tail = text[prefix.upperBound...]
        let words = tail.split(whereSeparator: { !$0.isLetter && !$0.isNumber })
        // Reject empty and context-dependent "what is it" / "... there".
        return words.contains { $0.count >= 3 && $0.contains(where: \.isLetter) &&
            !["оно","они","она","его","ему","там","тут","здесь","сегодня","завтра","сейчас","это","происходит","произошло","будет",
              "что","как","где","когда","the","and","for","you","your","him","her","there","here","now","today","tomorrow","it"].contains($0) }
    }

    /// A narrowly scoped guard for plain definition questions. An actual
    /// M4/Q6 probe began with an explicit unknown-term admission, then
    /// continued inventing related terms even after a stricter instruction.
    /// Do not treat this heuristic as fact checking or a route authorization.
    enum UnknownReplyState: Equatable { case pending, declared, ordinary }

    static func guardsDefinition(_ question: String) -> Bool {
        guard eligible(question) else { return false }
        let lower = classificationText(question)
        return matches(lower, #"^(?:что\s+(?:означает|значит|такое)\s+|what\s+(?:does\s+|is\s+|is the meaning of\s+))"#)
    }

    static func unknownReplyState(_ answer: String) -> UnknownReplyState {
        let normalized = answer.trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased().replacingOccurrences(of: "’", with: "'")
        let leadingAdmissions = [
            "я не распознаю этот термин", "я не узнаю этот термин", "я не знаю этого термина",
            "я не знаком с этим термином", "мне не знаком этот термин", "мне неизвестен этот термин",
            "не распознаю этот термин", "не знаю этого термина", "я не могу определить значение этого термина",
            "я не могу подтвердить значение этого термина", "я не могу проверить значение этого термина",
            "i don't recognize this term", "i do not recognize this term", "i don't recognize the term",
            "i am not familiar with this term", "i'm not familiar with this term", "i don't know this term",
            "i cannot verify the meaning of this term", "i can't verify the meaning of this term"
        ]
        if leadingAdmissions.contains(where: { normalized.hasPrefix($0) }) { return .declared }
        if leadingAdmissions.contains(where: { $0.hasPrefix(normalized) }) { return .pending }
        return .ordinary
    }

    /// A completed plain answer to an already-qualified public definition
    /// question may admit a missing definition without following the strict
    /// model control protocol. Never transmit its prose. The Session can
    /// use only the original-only lexical fallback for this narrow state.
    static func isCompletedDefinitionAdmission(_ output: String) -> Bool {
        let sample = output.trimmingCharacters(in: .whitespacesAndNewlines)
        guard (12...4096).contains(sample.utf8.count), !sample.contains(signal),
              !sample.hasPrefix("\""), !sample.hasPrefix("«"), !sample.hasPrefix("`") else { return false }
        return unknownReplyState(sample) == .declared
    }

    static func guardedUnknownAnswer(question: String) -> String {
        if question.unicodeScalars.contains(where: { (0x0400...0x04FF).contains($0.value) }) {
            return "Я не распознаю этот термин и не могу уверенно объяснить его без источников. Уточните контекст или выберите «Искать сейчас», чтобы проверить сведения."
        }
        return "I don't recognize this term and can't confidently explain it without sources. Please provide more context or choose Search now to verify it."
    }

    // Some installed Qwen checkpoints use the exact honest example in the
    // system instruction instead of the command token. Match only the exact
    // opening sentence, never quoted text, loose "not sure", or a model query.
    private static let explicitSourceAdmissions = [
        "я не распознаю этот термин и не могу проверить его значение без источников.",
        "i don't recognize this term and can't verify its meaning without sources."
    ]
    static func opensWithSourceAdmission(_ output: String) -> Bool {
        let sample = output.trimmingCharacters(in: .whitespacesAndNewlines)
        // Do not turn code, an embedded control marker, or a quoted example
        // into a search hint. This check is performed only on completion.
        guard sample.utf8.count <= 1024,
              !sample.contains(signal), !sample.contains(where: { "\"«»“”`<>".contains($0) }) else { return false }
        let lower = sample.lowercased().replacingOccurrences(of: "’", with: "'")
        return explicitSourceAdmissions.contains { sentence in
            lower == sentence || (lower.hasPrefix(sentence) &&
                lower.dropFirst(sentence.count).first?.isWhitespace == true)
        }
    }

    /// The complete generated answer must be exactly a single typed signal.
    /// A mention in prose, quoted string, code fence or tool arguments is not
    /// a search request. The caller invokes this only on local plain output.
    static func isSearchSignal(_ output: String) -> Bool {
        output.trimmingCharacters(in: .whitespacesAndNewlines) == signal
    }

    /// Given the cumulative streamed text, delay at most one potential
    /// marker's length. Never flash the control token, even across chunks.
    /// This is display-only; do not use it to decide the typed action.
    static func visiblePrefix(_ output: String) -> String {
        let without = output.replacingOccurrences(of: signal, with: "")
        let maximum = min(without.count, signal.count - 1)
        guard maximum > 0 else { return without }
        for count in stride(from: maximum, through: 1, by: -1) {
            if without.suffix(count) == signal.prefix(count) {
                return String(without.dropLast(count))
            }
        }
        return without
    }

    /// Final normal text is not a signal even when it happens to contain one.
    /// Remove reserved control text rather than displaying it to the user.
    static func sanitizeSignal(_ output: String) -> String {
        var cleaned = output.replacingOccurrences(of: signal, with: "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        // A truncated marker fragment, unlike genuine single-letter answers,
        // should not become a successful final answer or show up in prose.
        if cleaned.count >= 6 {
            for count in stride(from: min(cleaned.count, signal.count - 1), through: 6, by: -1) {
                if cleaned.suffix(count) == signal.prefix(count) {
                    cleaned = String(cleaned.dropLast(count)).trimmingCharacters(in: .whitespacesAndNewlines)
                    break
                }
            }
        }
        if output.contains(signal) && !cleaned.contains(where: { $0.isLetter || $0.isNumber }) { return "" }
        return cleaned
    }
}
