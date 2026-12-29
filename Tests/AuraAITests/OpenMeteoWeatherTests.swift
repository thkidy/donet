import Foundation
import Testing
import Synchronization
@testable import AuraAI

private final class WeatherStub: URLProtocol, @unchecked Sendable {
    struct Reply: Sendable {
        var body = "{}"
        var status = 200
        var type = "application/json"
        var offline = false
        var hang = false
        var responseURL: URL?
    }
    struct State: Sendable { var replies: [Reply] = []; var requests: [URLRequest] = [] }
    static let state = Mutex(State())
    static func queue(_ replies: [Reply]) { state.withLock { $0 = State(replies: replies) } }
    static var requests: [URLRequest] { state.withLock { $0.requests } }
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        let reply = Self.state.withLock {
            $0.requests.append(request)
            return $0.replies.isEmpty ? Reply(status: 500) : $0.replies.removeFirst()
        }
        guard let client, let url = request.url, !reply.hang else { return }
        if reply.offline { client.urlProtocol(self, didFailWithError: URLError(.notConnectedToInternet)); return }
        let response = HTTPURLResponse(url: reply.responseURL ?? url, statusCode: reply.status, httpVersion: "HTTP/1.1",
                                       headerFields: ["Content-Type": reply.type])!
        client.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client.urlProtocol(self, didLoad: Data(reply.body.utf8)); client.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}

@Suite(.serialized)
struct OpenMeteoWeatherTests {
    let epoch = 1_800_000_000
    private func provider(deadline: Duration = .seconds(3)) -> OpenMeteoWeatherProvider {
        let stamp = epoch
        return .init(configuration: {
            let c = URLSessionConfiguration.ephemeral; c.protocolClasses = [WeatherStub.self]; return c
        }, now: { Date(timeIntervalSince1970: Double(stamp)) }, deadline: deadline)
    }
    private func place(_ name: String, id: Int = 101, region: String = "Nord", country: String = "Finland") -> String {
        #"{"id":\#(id),"name":"\#(name)","country":"\#(country)","country_code":"FI","admin1":"\#(region)","feature_code":"PPLA","latitude":60.17,"longitude":24.94}"#
    }
    private func geo(_ rows: String...) -> WeatherStub.Reply {
        .init(body: #"{"results":[\#(rows.joined(separator: ","))],"generationtime_ms":0.1}"#)
    }
    private var forecast: String {
        #"{"latitude":60.15,"longitude":24.95,"timezone":"Europe/Helsinki","current_units":{"time":"unixtime","temperature_2m":"°C","weather_code":"wmo code","apparent_temperature":"°C"},"current":{"time":\#(epoch),"temperature_2m":-7.2,"apparent_temperature":-11.0,"weather_code":71}}"#
    }
    private func args(_ request: URLRequest) -> [String: String] {
        let items = URLComponents(url: request.url!, resolvingAgainstBaseURL: false)!.queryItems!
        return Dictionary(uniqueKeysWithValues: items.map { ($0.name, $0.value!) })
    }
    @Test func exactTwoFixedAnonymousEndpointsAndVerifiedReading() async throws {
        WeatherStub.queue([geo(place("Helsinki")), .init(body: forecast)])
        let reading = try await provider().current(city: "Helsinki, Finland")
        #expect(reading.city == "Helsinki" && reading.country == "Finland")
        #expect(reading.temperatureC == -7.2 && reading.apparentTemperatureC == -11 && reading.weatherCode == 71)
        #expect(reading.validAt == Date(timeIntervalSince1970: Double(epoch)))
        #expect(reading.timeZoneIdentifier == "Europe/Helsinki")
        let calls = WeatherStub.requests
        try #require(calls.count == 2)
        #expect(reading.sourceURL == calls[1].url)
        #expect(calls[0].url?.host == "geocoding-api.open-meteo.com" && calls[0].url?.path == "/v1/search")
        #expect(calls[1].url?.host == "api.open-meteo.com" && calls[1].url?.path == "/v1/forecast")
        #expect(args(calls[0]) == ["name":"Helsinki", "count":"5", "language":"en", "format":"json"])
        #expect(args(calls[1]) == ["latitude":"60.17", "longitude":"24.94", "current":"temperature_2m,apparent_temperature,weather_code", "temperature_unit":"celsius", "timeformat":"unixtime", "timezone":"auto"])
        for call in calls {
            #expect(call.url?.scheme == "https" && call.httpMethod == "GET" && call.httpBody == nil && !call.httpShouldHandleCookies)
            for header in ["Cookie", "Authorization", "Referer", "X-API-Key"] { #expect(call.value(forHTTPHeaderField: header) == nil) }
        }
    }

    @Test func inflectionAndBoundedRetryVerifyNameNotFirstFuzzyHit() async throws {
        WeatherStub.queue([geo(place("Минсков", id: 80), place("Минск")), .init(body: forecast)])
        #expect(try await provider().current(city: "минске").city == "Минск")
        #expect(WeatherStub.requests.count == 2 && args(WeatherStub.requests[0])["name"] == "минск")
        WeatherStub.queue([geo(), geo(place("Прагород", id: 25), place("Прага")), .init(body: forecast)])
        #expect(try await provider().current(city: "Праге").city == "Прага")
        #expect(WeatherStub.requests.count == 3)
        #expect(WeatherStub.requests.prefix(2).map { args($0)["name"] } == ["Праге", "праг"])
        WeatherStub.queue([geo(place("Другой")), geo(place("Азбука"))])
        await #expect(throws: CurrentWeatherError.cityNotFound) { try await provider().current(city: "Праге") }
        #expect(WeatherStub.requests.count == 2)
    }

    @Test func homonymsAskBeforeDownloadingWeatherAndQualifiersStayLocal() async throws {
        let a = place("Springfield", id: 1, region: "North"), b = place("Springfield", id: 2, region: "South")
        WeatherStub.queue([geo(a, b)])
        await #expect(throws: CurrentWeatherError.ambiguous(["Springfield, North, Finland", "Springfield, South, Finland"])) {
            try await provider().current(city: "Springfield")
        }
        #expect(WeatherStub.requests.count == 1)
        WeatherStub.queue([geo(a, b), .init(body: forecast)])
        let chosen = try await provider().current(city: "Springfield, South, Finland")
        #expect(chosen.region == "South" && args(WeatherStub.requests[0])["name"] == "Springfield")
    }

    @Test func sparseUnrelatedGeocodingRowsAndEmptyAdminFieldsStillResolveExactCity() async throws {
        let sparse = #"{"name":"Helsinkilä","country_code":"FI","id":12}"#
        let exact = place("Helsinki", region: "").replacingOccurrences(of: #""admin1":"""#, with: #""admin1":"","admin2":"""#)
        WeatherStub.queue([geo(sparse, exact), .init(body: forecast, type: "application/json; charset=utf-8")])
        let result = try await provider().current(city: "Helsinki, Finland")
        #expect(result.city == "Helsinki" && result.region == nil)
        #expect(WeatherStub.requests.count == 2)
        let incomplete = place("Helsinki", id: 102).replacingOccurrences(of: #""country":"Finland","#, with: "")
        WeatherStub.queue([geo(place("Helsinki"), incomplete)])
        await #expect(throws: CurrentWeatherError.invalidResponse) { try await provider().current(city: "Helsinki") }
        #expect(WeatherStub.requests.count == 1)
    }

    @Test func unsafeInputsDoNotStartTransport() async {
        WeatherStub.queue([])
        for value in ["", "a", "Helsinki\nsecret", "https://example.org", "1,2", "../secret", "one?token", "a@b.com", "sk-" + String(repeating: "x", count: 20),
                      "Helsinki, , Finland", "New\u{202E} York", String(repeating:"z", count:200)] {
            await #expect(throws: CurrentWeatherError.invalidCity) { try await provider().current(city: value) }
        }
        #expect(WeatherStub.requests.isEmpty)
    }

    @Test func emptyMalformedUnavailableAndRateLimitedAreDistinct() async {
        let fixtures: [(WeatherStub.Reply, CurrentWeatherError)] = [
            (.init(body: #"{"generationtime_ms":1}"#), .cityNotFound), (.init(body:"{}"), .invalidResponse),
            (.init(body: #"{"error":true,"results":[]}"#), .invalidResponse), (.init(body: "{"), .invalidResponse),
            (.init(body: String(repeating:"a", count:32769)), .invalidResponse), (.init(type: "text/html"), .invalidResponse),
            (.init(responseURL: URL(string:"https://example.com/")), .invalidResponse), (.init(status:302), .invalidResponse),
            (.init(status:429), .rateLimited), (.init(status:504), .timedOut), (.init(status:503), .unavailable), (.init(offline:true), .unavailable)]
        for (fixture, error) in fixtures {
            WeatherStub.queue([fixture])
            await #expect(throws: error) { try await provider().current(city:"Helsinki") }
            #expect(WeatherStub.requests.count == 1)
        }
    }

    @Test func wrongPlaceUnitsTimeZoneTemperaturesAndStaleOrFutureNeverDisplayed() async {
        let initial = geo(place("Helsinki"))
        let cases: [(String, String, CurrentWeatherError)] = [
            ("60.15", "94", .invalidResponse), ("24.95", "125", .invalidResponse), ("°C", "°F", .invalidResponse),
            ("unixtime", "iso8601", .invalidResponse), ("Europe/Helsinki", "Nowhere/Unknown", .invalidResponse),
            ("-7.2", "203", .invalidResponse), (#""weather_code":71"#, #""weather_code":666"#, .invalidResponse),
            (String(epoch), String(epoch - 7200), .stale), (String(epoch), String(epoch + 3600), .stale)]
        for (old, new, expected) in cases {
            WeatherStub.queue([initial, .init(body: forecast.replacingOccurrences(of: old, with: new))])
            await #expect(throws: expected) { try await provider().current(city: "Helsinki") }
            #expect(WeatherStub.requests.count == 2)
        }
    }

    @Test func deniedOrInvalidCoordinatesNeverStartForecast() async {
        WeatherStub.queue([.init(body: geo(place("Helsinki")).body.replacingOccurrences(of:"60.17", with:"120"))])
        await #expect(throws: CurrentWeatherError.invalidResponse) { try await provider().current(city:"Helsinki") }
        #expect(WeatherStub.requests.count == 1)
    }

    @Test func cancellationAndEndToEndDeadlineHaltBeforeForecast() async throws {
        WeatherStub.queue([.init(hang: true)])
        await #expect(throws: CurrentWeatherError.timedOut) { try await provider(deadline:.milliseconds(80)).current(city:"Helsinki") }
        #expect(WeatherStub.requests.count <= 1)
        WeatherStub.queue([.init(hang:true)])
        let p = provider()
        let task = Task { try await p.current(city:"Helsinki") }
        for _ in 0..<30 where WeatherStub.requests.isEmpty { try await Task.sleep(for:.milliseconds(5)) }
        task.cancel()
        await #expect(throws: CancellationError.self) { try await task.value }
        #expect(WeatherStub.requests.count <= 1)
    }
}
