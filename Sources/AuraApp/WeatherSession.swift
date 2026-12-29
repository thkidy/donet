import Foundation
import AuraAI
import AuraMemory

extension Session {
    static let weatherLabel = "Погода · Open-Meteo"
    var isWeatherTurn: Bool { webSearchTurn && model == Self.weatherLabel }

    func askWeatherCity(_ original: String) {
        let manual = webSearchEnabled
        cancel()
        question = original; request = original; answer = ""; issue = ""
        attachmentIssue = ""; sentImagePreview = nil; permissionGuidance = nil
        model = Self.weatherLabel; webSearchTurn = true; webSources = []
        webAutoTransportPreview = nil; webAttemptedQuery = nil
        status = "Укажите город в вопросе, например «Погода в Праге?». Местоположение Mac не используется."
        if manual { webSearchEnabled = true }
        focus = UUID(); resize?()
    }

    /// Called only for a direct Send gesture in an enabled search mode. No MLX
    /// preflight, other search provider, history, GPS, model or API key.
    func startWeather(_ city: String, original: String, automatic: Bool) {
        guard !privateMode, image == nil, !loadingAttachment, !busy, approval == nil,
              WebAutoSearchPolicy.directManual(original),
              (try? WebSearchContext.query(original)) == original,
              WeatherIntent.parse(original) == .city(city),
              automatic ? webAutoSearchEnabled : webSearchEnabled else { return }
        cancel()
        let token = generation
        question = original; request = ""; answer = ""; issue = ""
        attachmentIssue = ""; sentImagePreview = nil; permissionGuidance = nil
        model = Self.weatherLabel; webSearchTurn = true; webAutoActiveTurn = automatic
        webSources = []; webAttemptedQuery = nil; webAutoTransportPreview = nil
        status = "Запрашиваю погоду: \(city)…"; busy = true; resize?()
        task = Task { [weak self] in
            guard let self, self.generation == token, !self.privateMode,
                  !automatic || self.webAutoSearchEnabled, !Task.isCancelled else { return }
            do {
                let data = try await self.weatherProvider.current(city: city)
                guard self.generation == token, !self.privateMode, !Task.isCancelled else { return }
                guard let source = WebCitation(title: "Открыть текущие данные Open-Meteo",
                    url: data.sourceURL, evidence: .weatherData, provider: "Open-Meteo") else { throw CurrentWeatherError.invalidResponse }
                let response = Self.weatherText(data)
                self.answer = response; self.webSources = [source]
                let turn = Turn(thread: self.thread, question: original, answer: response, model: Self.weatherLabel, webSources: [source])
                if let archive = self.archive {
                    do { try await archive.insert(turn) } catch { self.notices = error.localizedDescription }
                }
                guard self.generation == token, !self.privateMode, !Task.isCancelled else { return }
                self.turns.append(turn); self.turns = Array(self.turns.suffix(80))
                self.status = ""; self.busy = false; self.webAutoActiveTurn = false
                self.resize?(); await self.refresh()
            } catch {
                guard self.generation == token, !self.privateMode, !Task.isCancelled else { return }
                self.request = original; self.answer = ""; self.status = ""; self.webSources = []
                let message: String
                switch error as? CurrentWeatherError {
                case .ambiguous(let names):
                    message = "Есть несколько городов с этим названием. Уточните регион или страну: " + names.prefix(3).joined(separator: "; ") + "."
                case .invalidCity, .cityNotFound: message = "Не удалось однозначно найти город. Укажите его название в именительном падеже, при необходимости добавьте страну через запятую."
                case .stale: message = "Open-Meteo не вернул свежие данные. Текущая температура неизвестна."
                case .rateLimited: message = "Open-Meteo временно ограничил запросы. Попробуйте позже."
                case .timedOut: message = "Open-Meteo не успел ответить. Попробуйте ещё раз."
                case .invalidResponse: message = "Open-Meteo вернул неполные погодные данные. Текущая температура неизвестна."
                default: message = "Не удалось связаться с Open-Meteo. Проверьте интернет и повторите запрос."
                }
                self.fail(message)
                if !automatic { self.webSearchEnabled = true }
            }
        }
    }

    private static func weatherText(_ d: CurrentWeatherReading) -> String {
        func temp(_ value: Double) -> String {
            value.formatted(.number.locale(Locale(identifier: "ru_RU")).precision(.fractionLength(0...1))) + " °C"
        }
        let name = [d.city, d.region, d.country].compactMap { $0 }.filter { !$0.isEmpty }
            .reduce(into: [String]()) { if !$0.contains($1) { $0.append($1) } }.joined(separator: ", ")
        var report = "\(name): \(temp(d.temperatureC))"
        if let feels = d.apparentTemperatureC { report += ", ощущается как \(temp(feels))" }
        if let code = d.weatherCode {
            let condition: String? = switch code {
            case 0: "ясно"; case 1: "преимущественно ясно"; case 2: "переменная облачность"; case 3: "пасмурно"
            case 45, 48: "туман"; case 51, 53, 55: "морось"; case 56, 57: "переохлаждённая морось"
            case 61, 63, 65: "дождь"; case 66, 67: "ледяной дождь"; case 71, 73, 75, 77: "снег"
            case 80...82: "ливневый дождь"; case 85, 86: "снежные заряды"; case 95, 96, 99: "гроза"
            default: nil
            }
            if let condition { report += ". " + condition.prefix(1).uppercased() + condition.dropFirst() }
        }
        let format = DateFormatter()
        format.locale = Locale(identifier: "ru_RU")
        format.timeZone = TimeZone(identifier: d.timeZoneIdentifier) ?? TimeZone(secondsFromGMT: 0)
        format.dateFormat = "d MMMM yyyy, HH:mm"
        return report + ".\nДанные погодной модели на \(format.string(from: d.validAt)) (\(d.timeZoneIdentifier))."
    }
}
