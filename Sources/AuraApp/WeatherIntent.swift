import Foundation

/// Parse the current typed message only. No fuzzy geocoding until permission;
/// no implicit city from GPS, locale, previous turns or a screenshot.
enum WeatherIntent: Equatable {
    case none, needsCity, city(String)

    // Colloquial Russian expressions of "now" occur in spoken dictation and
    // typed requests. Accept them only in the temporal positions of a complete
    // current-weather question, never by rewriting the city or arbitrary text.
    private static let nowRU = #"(?:сейчас|щас|ща|счас|сча)"#
    private static let ru = try! NSRegularExpression(pattern:
        #"(?i)^(?:(?:(?:сколько|скока|скок|скоко)\s+(?:(?:\#(nowRU)|сегодня)\s+)?градусов(?:\s+(?:тепла|мороза))?)|(?:(?:какая|какова)\s+)?(?:(?:\#(nowRU)|сегодня|текущая)\s+)?(?:погода|температура(?:\s+воздуха)?)|(?:(?:что|чё|че|чо)\s+(?:\#(nowRU)\s+)?(?:с\s+погодой|по\s+погоде)))(?:\s+(?:\#(nowRU)|сегодня|на\s+улице))?(?:\s+(?:в|во)\s+(?:городе\s+)?(.+?))?(?:\s+(?:прямо\s+\#(nowRU)|\#(nowRU)|сегодня))?[?!.\s]*$"#)
    private static let en = try! NSRegularExpression(pattern:
        #"(?i)^(?:(?:what(?:'s|\s+is)\s+(?:the\s+)?)?(?:current\s+)?(?:weather|temperature)|how\s+(?:hot|cold)\s+is\s+it)(?:\s+(?:in|for)\s+(.+?))?(?:\s+(?:right\s+now|now|today))?[?!. ]*$"#)
    private static let place = try! NSRegularExpression(pattern:
        #"^[\p{L}]{2,36}(?:[ -][\p{L}]{1,36}){0,3}(?:, *[\p{L}]{2,36}(?:[ -][\p{L}]{1,36}){0,3}){0,2}$"#)
    private static let notWeather = try! NSRegularExpression(pattern:
        #"(?i)\b(?:градусник\w*|угл\w*|угол|треугольник\w*|окружност\w*|радиан\w*|кип\w*|спирт\w*|вин[оеау]|пив\w*|вод[аеуы]|духовк\w*|сковород\w*|кастрюл\w*|холодильник\w*|печ[ьи]|саун\w*|бан[ея]|марс[еау]?|венер\w*|солнц\w*|лун[аеуы]|юпитер\w*|космос\w*|организм\w*|тел[аеу]|кров\w*|процессор\w*|ноутбук\w*|двигател\w*|компьютер\w*|завтра|послезавтра|вчера|позавчера|год[уа]?|недел\w*|месяц\w*|будет|была?|утром|вечером|ночью|январ\w*|феврал\w*|март[ае]?|апрел\w*|мае|ию[нл]\w*|август\w*|сентябр\w*|октябр\w*|ноябр\w*|декабр\w*|angle|triangle|oven|water|moon|mars|sun|cpu|body|tomorrow|yesterday|tonight|week|month|year)\b"#)
    private static let nonPlace = try! NSRegularExpression(pattern:
        #"(?i)\b(?:городе|город|квартир\w*|офис\w*|дом[аеу]?|комнат\w*|больниц\w*|школ\w*|саду|деревн\w*|улиц\w*|адрес\w*|почт\w*|област[ьи]|район[ае]?|сейчас|щас|ща|счас|сча|сегодня|сети|интернете|воздухе|здесь|там|тут|наш\w*|моём|моем|мой|моё|мое|мою|моя|мои|моей|моего|моему|моих|моим|около|рядом|где|или|и|если|скаж\w*|покаж\w*|напомн\w*|на|по|в|here|there|home|house|office|my|near|and|or|city|street|address|now|today)\b"#)

    static func parse(_ input: String) -> Self {
        let s = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard (3...180).contains(s.count), !s.unicodeScalars.contains(where: {
            CharacterSet.controlCharacters.contains($0) || $0.properties.generalCategory == .format
        }) else { return .none }
        let range = NSRange(s.startIndex..., in: s)
        guard let match = ru.firstMatch(in: s, range: range) ?? en.firstMatch(in: s, range: range),
              notWeather.firstMatch(in: s, range: range) == nil else { return .none }
        guard let loc = Range(match.range(at: 1), in: s) else { return .needsCity }
        let city = String(s[loc]).trimmingCharacters(in: .whitespaces)
        let r = NSRange(city.startIndex..., in: city)
        // Explicit generic weather text without a public toponym can only ask
        // for one. Do not send arbitrary pasted instructions, numbers or paths.
        let name = city.components(separatedBy: ",")[0]
        guard city.count <= 90, place.firstMatch(in: city, range: r) != nil,
              nonPlace.firstMatch(in: name, range: NSRange(name.startIndex..., in: name)) == nil else { return .needsCity }
        return .city(city)
    }
}
