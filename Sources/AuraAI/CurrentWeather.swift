import Foundation

/// Accepts an explicitly named place, never conversation history, device location, a URL or credentials.
public protocol CurrentWeatherProviding: Sendable {
    func current(city: String) async throws -> CurrentWeatherReading
}

/// A current *modeled* condition, not a thermometer reading.
public struct CurrentWeatherReading: Equatable, Sendable {
    public let city: String
    public let region: String?
    public let country: String
    public let temperatureC: Double
    public let apparentTemperatureC: Double?
    public let weatherCode: Int?
    public let validAt: Date
    public let timeZoneIdentifier: String
    public let sourceURL: URL

    public init(city: String, region: String?, country: String, temperatureC: Double, apparentTemperatureC: Double?,
                weatherCode: Int?, validAt: Date, timeZoneIdentifier: String, sourceURL: URL) {
        self.city = city; self.region = region; self.country = country; self.temperatureC = temperatureC
        self.apparentTemperatureC = apparentTemperatureC; self.weatherCode = weatherCode; self.validAt = validAt
        self.timeZoneIdentifier = timeZoneIdentifier; self.sourceURL = sourceURL
    }
}

public enum CurrentWeatherError: Error, Equatable, Sendable {
    case invalidCity, cityNotFound, ambiguous([String]), invalidResponse, stale, rateLimited, unavailable, timedOut
}

/// https://open-meteo.com/en/docs and /en/docs/geocoding-api. Free hosted API: noncommercial use only.
/// Geocoding by GeoNames via Open-Meteo. Data attributed in the UI. No API key or third-party SDK.
public struct OpenMeteoWeatherProvider: CurrentWeatherProviding {
    private static let geocoder = URL(string: "https://geocoding-api.open-meteo.com/v1/search")!
    private static let forecast = URL(string: "https://api.open-meteo.com/v1/forecast")!
    private static let sharedGate = WebSearchGate(spacing: .seconds(1))
    private let configuration: @Sendable () -> URLSessionConfiguration
    private let now: @Sendable () -> Date
    private let deadline: Duration
    private let gate: WebSearchGate

    public init() {
        configuration = { .ephemeral }; now = { Date() }; deadline = .seconds(9); gate = Self.sharedGate
    }
    init(configuration: @escaping @Sendable () -> URLSessionConfiguration,
         now: @escaping @Sendable () -> Date, deadline: Duration = .seconds(9)) {
        self.configuration = configuration; self.now = now; self.deadline = deadline; gate = WebSearchGate(spacing: .zero)
    }

    public func current(city: String) async throws -> CurrentWeatherReading {
        try Task.checkCancellation()
        let input = try PlaceInput(city)
        let diagnostics = WeatherDiagnostics.enabled(for: city)
        do { try await gate.reserve() } catch { throw CurrentWeatherError.rateLimited }
        let result: CurrentWeatherReading
        do {
            result = try await withThrowingTaskGroup(of: CurrentWeatherReading.self) { group in
                group.addTask { try await lookup(input, diagnostics: diagnostics) }
                group.addTask { try await Task.sleep(for: deadline); throw CurrentWeatherError.timedOut }
                defer { group.cancelAll() }
                guard let first = try await group.next() else { throw CancellationError() }
                return first
            }
        } catch {
            await gate.release()
            if error is CancellationError || Task.isCancelled || (error as? URLError)?.code == .cancelled { throw CancellationError() }
            if let e = error as? CurrentWeatherError { throw e }
            if (error as? URLError)?.code == .timedOut { throw CurrentWeatherError.timedOut }
            if let error = error as? DecodingError {
                WeatherDiagnostics.decoding(error, enabled: diagnostics)
                throw CurrentWeatherError.invalidResponse
            }
            throw CurrentWeatherError.unavailable
        }
        await gate.release()
        try Task.checkCancellation()
        return result
    }

    private func lookup(_ input: PlaceInput, diagnostics: Bool) async throws -> CurrentWeatherReading {
        let config = PublicWebSearchProvider.secured(configuration())
        config.timeoutIntervalForRequest = 6; config.timeoutIntervalForResource = 8
        let session = URLSession(configuration: config, delegate: WebSearchSessionDelegate(), delegateQueue: nil)
        defer { session.invalidateAndCancel() }
        let decoder = JSONDecoder()
        for candidate in input.terms {
            let (_, data) = try await fetch(session, Self.geocoder, [
                .init(name: "name", value: candidate), .init(name: "count", value: "5"),
                .init(name: "language", value: input.language), .init(name: "format", value: "json")], diagnostics: diagnostics)
            WeatherDiagnostics.schema(data, stage: "geocoder", enabled: diagnostics)
            let response = try decoder.decode(GeoEnvelope.self, from: data)
            guard response.error != true, response.results != nil || response.generationtime_ms != nil else {
                WeatherDiagnostics.log("geocoder invalid envelope", enabled: diagnostics)
                throw CurrentWeatherError.invalidResponse
            }
            let rows = response.results ?? []
            guard rows.count <= 5 else { throw CurrentWeatherError.invalidResponse }
            var found: [GeoPlace] = []
            for raw in rows {
                guard let name = raw.name, input.matches(name: name) else { continue }
                guard let feature = raw.feature_code, !feature.isEmpty else {
                    WeatherDiagnostics.log("geocoder missing candidate feature", enabled: diagnostics)
                    throw CurrentWeatherError.invalidResponse
                }
                guard feature.hasPrefix("PPL"), !["PPLH","PPLQ","PPLW"].contains(feature) else { continue }
                // GeoNames may omit empty fields in one of the returned records.
                // Do not reject a whole sound response for an unrelated sparse record;
                // a matching city still requires its identity, country and coordinates.
                guard let row = raw.place else {
                    WeatherDiagnostics.log("geocoder invalid matching candidate fields", enabled: diagnostics)
                    throw CurrentWeatherError.invalidResponse
                }
                let qualifiers = Set([row.country, row.country_code, row.admin1, row.admin2].compactMap { $0 }.map(placeKey))
                guard input.qualifiers.allSatisfy(qualifiers.contains) else { continue }
                if !found.contains(where: { $0.id == row.id }) { found.append(row) }
            }
            WeatherDiagnostics.log("geocoder matching candidate count: \(found.count)", enabled: diagnostics)
            guard let row = found.first else { continue }
            guard found.count == 1 else { throw CurrentWeatherError.ambiguous(found.map { $0.label(in: found) }) }
            let (forecastURL, forecastData) = try await fetch(session, Self.forecast, [
                .init(name: "latitude", value: String(row.latitude)), .init(name: "longitude", value: String(row.longitude)),
                .init(name: "current", value: "temperature_2m,apparent_temperature,weather_code"),
                .init(name: "temperature_unit", value: "celsius"), .init(name: "timeformat", value: "unixtime"),
                .init(name: "timezone", value: "auto")], diagnostics: diagnostics)
            WeatherDiagnostics.schema(forecastData, stage: "forecast", enabled: diagnostics)
            let payload = try decoder.decode(WeatherPayload.self, from: forecastData)
            return try payload.reading(place: row, now: now(), sourceURL: forecastURL, diagnostics: diagnostics)
        }
        throw CurrentWeatherError.cityNotFound
    }

    private func fetch(_ session: URLSession, _ endpoint: URL, _ items: [URLQueryItem], diagnostics: Bool) async throws -> (URL, Data) {
        try Task.checkCancellation()
        var parts = URLComponents(url: endpoint, resolvingAgainstBaseURL: false)!
        parts.queryItems = items
        guard let url = parts.url else { throw CurrentWeatherError.invalidCity }
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 6)
        request.httpMethod = "GET"; request.httpShouldHandleCookies = false
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue("no-store", forHTTPHeaderField: "Cache-Control")
        request.setValue("*", forHTTPHeaderField: "Accept-Language")
        request.setValue("Donet-Weather/1", forHTTPHeaderField: "User-Agent")
        let stage = endpoint == Self.geocoder ? "geocoder" : "forecast"
        WeatherDiagnostics.log(stage + " start", enabled: diagnostics)
        let (bytes, response) = try await session.bytes(for: request)
        let task = bytes.task
        return try await withTaskCancellationHandler {
            try Task.checkCancellation()
            guard let response = response as? HTTPURLResponse else {
                WeatherDiagnostics.log(stage + " invalid HTTP response", enabled: diagnostics)
                throw CurrentWeatherError.invalidResponse
            }
            let mimeOK = (try? WebSearchPolicy.validateJSONResponse(response)) != nil
            if diagnostics {
                let mime = response.mimeType?.lowercased()
                let kind = mime == "application/json" ? "application/json" : mimeOK ? "json-family" :
                    mime == "text/html" ? "text/html" : mime == "text/plain" ? "text/plain" : "other/unknown"
                WeatherDiagnostics.log(stage + " HTTP \(response.statusCode) MIME \(kind)", enabled: true)
            }
            guard response.url == url else {
                WeatherDiagnostics.log(stage + " URL mismatch", enabled: diagnostics)
                throw CurrentWeatherError.invalidResponse
            }
            switch response.statusCode {
            case 200: break
            case 429: throw CurrentWeatherError.rateLimited
            case 408, 504: throw CurrentWeatherError.timedOut
            case 300..<400: throw CurrentWeatherError.invalidResponse
            default: throw CurrentWeatherError.unavailable
            }
            guard mimeOK else {
                WeatherDiagnostics.log(stage + " invalid MIME", enabled: diagnostics)
                throw CurrentWeatherError.invalidResponse
            }
            let cap = 32 * 1024
            guard response.expectedContentLength <= Int64(cap) else { throw CurrentWeatherError.invalidResponse }
            var data = Data(); data.reserveCapacity(min(cap, max(0, Int(response.expectedContentLength))))
            for try await byte in bytes {
                if data.count.isMultiple(of: 1024) { try Task.checkCancellation() }
                guard data.count < cap else { throw CurrentWeatherError.invalidResponse }
                data.append(byte)
            }
            try Task.checkCancellation()
            WeatherDiagnostics.log(stage + " received \(data.count) bytes", enabled: diagnostics)
            return (url, data)
        } onCancel: { task.cancel() }
    }
}

private func placeKey(_ s: String) -> String {
    let s = s.lowercased().replacingOccurrences(of: "’", with: "'")
    if s.range(of: #"\p{Cyrillic}"#, options: .regularExpression) != nil { return s.replacingOccurrences(of: "ё", with: "е") }
    return s.folding(options: .diacriticInsensitive, locale: Locale(identifier: "en_US_POSIX"))
}
private struct PlaceInput {
    let language: String
    let name: String
    let qualifiers: [String]
    let terms: [String]
    init(_ input: String) throws {
        guard (2...160).contains(input.utf8.count), !Privacy.sensitive(input) else { throw CurrentWeatherError.invalidCity }
        let parts = input.precomposedStringWithCanonicalMapping.components(separatedBy: ",").map { $0.trimmingCharacters(in: CharacterSet(charactersIn: " ")) }
        guard (1...3).contains(parts.count), let name = parts.first, parts.allSatisfy({
            (2...72).contains($0.count) && $0.range(of: #"\A[\p{L}][\p{L}\p{M}]*(?:[ '’\-][\p{L}][\p{L}\p{M}]*){0,5}\z"#, options: .regularExpression) != nil
        }) else { throw CurrentWeatherError.invalidCity }
        self.name = name
        qualifiers = Array(parts.dropFirst()).map(placeKey)
        language = name.range(of: #"\p{Cyrillic}"#, options: .regularExpression) != nil ? "ru" : "en"
        let folded = name.lowercased()
        // Geocoding permits fuzzy search with >=3 characters. Up to one alternative literal,
        // and every returned name must match the input or a supported forward inflection.
        if language == "ru", let last = folded.last, "еи".contains(last), folded.count >= 4 {
            let stem = folded.dropLast().split(separator: " ").map { w -> String in
                if w.hasSuffix("нем") { return w.dropLast(3) + "ний" }
                if w.hasSuffix("ном") { return w.dropLast(3) + "ный" }
                return String(w)
            }.joined(separator: " ")
            let obviousLocative = ["ске","бурге","граде"].contains(where: folded.hasSuffix)
            terms = obviousLocative ? [stem, name] : [name, stem]
        } else { terms = [name] }
    }
    func matches(name returned: String) -> Bool {
        let target = placeKey(name), base = placeKey(returned)
        if base == target { return true }
        guard language == "ru" else { return false }
        let lhs = target.split(separator: " "), rhs = base.split(separator: " ")
        guard lhs.count == rhs.count, !lhs.isEmpty else { return false }
        for (i, pair) in zip(lhs, rhs).enumerated() {
            let (typed, canonical) = (String(pair.0), String(pair.1))
            if typed == canonical { continue }
            if i < lhs.count - 1 {
                let adjectives = [("ний", "нем"), ("ный", "ном"), ("ый", "ом"), ("ая", "ой"), ("ий", "ом")]
                guard adjectives.contains(where: { canonical.hasSuffix($0.0) && typed == canonical.dropLast($0.0.count) + $0.1 }) else { return false }
            } else {
                var forms = [String]()
                if canonical.hasSuffix("ия") { forms.append(canonical.dropLast(1) + "и") }
                if let last = canonical.last {
                    if "аяьй".contains(last) { forms.append(canonical.dropLast() + "е") }
                    if last == "ь" { forms.append(canonical.dropLast() + "и") }
                    if "бвгджзклмнпрстфхцчшщ".contains(last) { forms.append(canonical + "е") }
                }
                guard forms.contains(typed) else { return false }
            }
        }
        return true
    }
}
private struct GeoEnvelope: Decodable {
    let results: [GeoRow]?
    let generationtime_ms: Double?
    let error: Bool?
}
private struct GeoRow: Decodable {
    let id: Int?
    let name: String?
    let latitude, longitude: Double?
    let feature_code: String?
    let country, country_code: String?
    let admin1, admin2: String?

    var place: GeoPlace? {
        // Missing or explicitly empty administrative labels mean "no value".
        func nonempty(_ s: String?) -> String? { s?.isEmpty == false ? s : nil }
        guard let id, id > 0, let name, let latitude, let longitude,
              (-90...90).contains(latitude), (-180...180).contains(longitude),
              let country = nonempty(country), let country_code,
              country_code.range(of: #"\A[A-Z]{2}\z"#, options: .regularExpression) != nil else { return nil }
        let region = nonempty(admin1), district = nonempty(admin2)
        guard [name, country, region, district].compactMap({ $0 }).allSatisfy({
            (1...100).contains($0.count) && $0.range(of: #"\A[\p{L}\p{M}0-9 '’.,()\-]+\z"#, options: .regularExpression) != nil
        }) else { return nil }
        return .init(id: id, name: name, latitude: latitude, longitude: longitude,
                     country: country, country_code: country_code, admin1: region, admin2: district)
    }
}

private struct GeoPlace {
    let id: Int
    let name: String
    let latitude, longitude: Double
    let country, country_code: String
    let admin1, admin2: String?
    func label(in places: [GeoPlace]) -> String {
        let sameRegion = places.contains { $0.id != id && $0.country_code == country_code && $0.admin1 == admin1 }
        return [name, sameRegion ? admin2 ?? admin1 : admin1, country].compactMap { $0 }.joined(separator: ", ")
    }
}
private struct WeatherPayload: Decodable {
    struct Conditions: Decodable {
        let time: Int
        let temperature_2m: Double
        let apparent_temperature: Double?
        let weather_code: Int?
    }
    struct Units: Decodable {
        let time, temperature_2m: String
        let apparent_temperature, weather_code: String?
    }
    let latitude, longitude: Double
    let timezone: String
    let current: Conditions
    let current_units: Units
    func reading(place: GeoPlace, now: Date, sourceURL: URL, diagnostics: Bool) throws -> CurrentWeatherReading {
        let longitudeDelta = abs(longitude - place.longitude)
        guard (-90...90).contains(latitude), (-180...180).contains(longitude), abs(latitude - place.latitude) <= 1,
              min(longitudeDelta, 360 - longitudeDelta) <= 1 else {
            WeatherDiagnostics.log("forecast invalid grid", enabled: diagnostics)
            throw CurrentWeatherError.invalidResponse
        }
        guard TimeZone(identifier: timezone) != nil else {
            WeatherDiagnostics.log("forecast invalid timezone", enabled: diagnostics)
            throw CurrentWeatherError.invalidResponse
        }
        guard current_units.time == "unixtime", current_units.temperature_2m == "°C" else {
            WeatherDiagnostics.log("forecast unexpected time or temperature unit", enabled: diagnostics)
            throw CurrentWeatherError.invalidResponse
        }
        guard (-100...70).contains(current.temperature_2m) else {
            WeatherDiagnostics.log("forecast temperature out of range", enabled: diagnostics)
            throw CurrentWeatherError.invalidResponse
        }
        if let apparent = current.apparent_temperature {
            guard current_units.apparent_temperature == "°C", (-150...100).contains(apparent) else {
                WeatherDiagnostics.log("forecast invalid apparent temperature or unit", enabled: diagnostics)
                throw CurrentWeatherError.invalidResponse
            }
        }
        if let code = current.weather_code {
            let codes = [0,1,2,3,45,48,51,53,55,56,57,61,63,65,66,67,71,73,75,77,80,81,82,85,86,95,96,99]
            guard current_units.weather_code == "wmo code", codes.contains(code) else {
                WeatherDiagnostics.log("forecast invalid weather code or unit", enabled: diagnostics)
                throw CurrentWeatherError.invalidResponse
            }
        }
        let validAt = Date(timeIntervalSince1970: Double(current.time))
        let age = now.timeIntervalSince(validAt)
        guard (-900.0...5400.0).contains(age) else {
            WeatherDiagnostics.log("forecast stale or future", enabled: diagnostics)
            throw CurrentWeatherError.stale
        }
        WeatherDiagnostics.log("forecast validated", enabled: diagnostics)
        return .init(city: place.name, region: place.admin1, country: place.country, temperatureC: current.temperature_2m,
                     apparentTemperatureC: current.apparent_temperature, weatherCode: current.weather_code, validAt: validAt,
                     timeZoneIdentifier: timezone, sourceURL: sourceURL)
    }
}

/// No body, query, URL, coordinates, names or external text are logged. This
/// test-only trace is gated to the isolated UI fixture and exact neutral city.
private enum WeatherDiagnostics {
    static func enabled(for city: String) -> Bool {
        let arguments = ProcessInfo.processInfo.arguments
        return city == "Helsinki, Finland" && arguments.contains("--ui-test") && arguments.contains("--ui-weather-live")
    }

    private static let allowed: Set<String> = ["results", "generationtime_ms", "error", "reason",
        "name", "id", "latitude", "longitude", "feature_code", "country", "country_code", "admin1", "admin2",
        "timezone", "timezone_abbreviation", "utc_offset_seconds", "current", "current_units",
        "time", "interval", "temperature_2m", "apparent_temperature", "weather_code"]

    static func log(_ fixed: String, enabled: Bool) {
        guard enabled else { return }
        FileHandle.standardError.write(Data(("[weather-ui-fixture] " + fixed + "\n").utf8))
    }

    static func decoding(_ error: DecodingError, enabled: Bool) {
        guard enabled else { return }
        let kind: String
        let field: String?
        switch error {
        case .keyNotFound(let key, _): kind = "missing key"; field = key.stringValue
        case .typeMismatch(_, let c): kind = "type mismatch"; field = c.codingPath.last?.stringValue
        case .valueNotFound(_, let c): kind = "missing value"; field = c.codingPath.last?.stringValue
        case .dataCorrupted(let c): kind = "corrupt value"; field = c.codingPath.last?.stringValue
        @unknown default: kind = "decode failure"; field = nil
        }
        log(kind + " [" + (field.flatMap { allowed.contains($0) ? $0 : nil } ?? "other") + "]", enabled: true)
    }

    static func schema(_ data: Data, stage: String, enabled: Bool) {
        guard enabled, let root = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { return }
        func keys(_ rows: [String: Any]) -> String { rows.keys.filter { allowed.contains($0) }.sorted().joined(separator: ",") }
        log(stage + " keys: " + keys(root), enabled: true)
        if let rows = root["results"] as? [[String: Any]] {
            for (idx, row) in rows.prefix(5).enumerated() {
                log(stage + " row \(idx) keys: " + keys(row), enabled: true)
            }
        }
        for key in ["current", "current_units"] {
            if let row = root[key] as? [String: Any] { log(stage + " " + key + " keys: " + keys(row), enabled: true) }
        }
    }
}
