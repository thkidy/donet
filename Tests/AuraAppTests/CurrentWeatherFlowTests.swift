import Foundation
import Testing
@testable import AuraAI
import AuraMemory
@testable import AuraApp

struct CurrentWeatherIntentTests {
    @Test func conversationalRussianUsesTheSameFreshWeatherRoute() {
        for word in ["сейчас", "щас", "ща", "счас", "сча", "СЕЙЧАС", "ЩАС"] {
            for input in ["какая \(word) погода в Хельсинки?", "какая погода \(word) в Хельсинки?", "погода в Хельсинки \(word)?",
                          "сколько \(word) градусов в Хельсинки?", "сколько градусов \(word) в Хельсинки?", "какая температура воздуха \(word) в Хельсинки?",
                          "сколько градусов в Хельсинки прямо \(word)?"] {
                #expect(WeatherIntent.parse(input) == .city("Хельсинки"), "Unexpected route: \(input)")
                #expect(WebAutoSearchPolicy.eligible(input) && WebAutoSearchPolicy.needsFreshSearch(input))
            }
        }
        for input in ["какая щас погода в квартире?", "сколько счас градусов на улице?", "погода ща в моём городе?", "сколько градусов сча?"] {
            #expect(WeatherIntent.parse(input) == .needsCity, "Unexpected location: \(input)")
            #expect(!WebAutoSearchPolicy.eligible(input))
        }
        for input in ["сколько щас градусов в треугольнике?", "сколько градусов щас в духовке?", "температура щас на Марсе?",
                      "какая щас погода в Хельсинки завтра?", "какая погода в Хельсинки вчера?", "какая ща погода в Хельсинки в 1990 году?"] {
            #expect(WeatherIntent.parse(input) == .none, "Not current outdoor weather: \(input)")
        }
        #expect(!WebAutoSearchPolicy.eligible("какая щас погода в Хельсинки? Не ищи в интернете."))
        #expect(WeatherIntent.parse("какая щас погода в Счастье?") == .city("Счастье"))
        for raw in ["скок щас градусов в Хельсинки?", "скока градусов в Хельсинки?", "скоко счас градусов в Хельсинки?",
                    "чё щас с погодой в Хельсинки?", "че по погоде в Хельсинки?", "чо ща с погодой в Хельсинки?"] {
            #expect(WeatherIntent.parse(raw) == .city("Хельсинки"))
            #expect(WebAutoSearchPolicy.eligible(raw) && WebAutoSearchPolicy.needsFreshSearch(raw))
        }
    }

    @Test func directIntentIsLimitedToCurrentWeather() {
        for (input, city) in [("сколько градусов в омске?", "омске"), ("Какая температура сейчас в Праге?", "Праге"),
            ("Погода в Нижнем Новгороде сегодня", "Нижнем Новгороде"), ("Сколько сейчас градусов в Нью-Йорке?", "Нью-Йорке"),
            ("Погода в Москве?", "Москве"), ("Погода в Марселе?", "Марселе"), ("Погода в городе Минске?", "Минске"),
            ("Погода в Кировске, Мурманская область?", "Кировске, Мурманская область"), ("weather in Helsinki, Finland now", "Helsinki, Finland")] {
            #expect(WeatherIntent.parse(input) == .city(city))
            #expect(WebAutoSearchPolicy.eligible(input) && WebAutoSearchPolicy.needsFreshSearch(input))
        }
        for input in ["сколько градусов в треугольнике?", "сколько градусов в духовке?", "Погода в Праге завтра?",
                      "Какая температура на Марсе?", "Погода в Праге вчера?", "Температура кипения воды",
                      "сколько градусов в окружности", "Погода в Риме в 1990 году?", "/tool temperature"] {
            #expect(WeatherIntent.parse(input) == .none)
        }
        for input in ["Погода?", "сколько градусов сейчас?", "Какая температура на улице?", "погода в моём городе", "Погода в квартире?"] {
            #expect(WeatherIntent.parse(input) == .needsCity)
        }
    }
}

private actor ControlledWeather: CurrentWeatherProviding {
    var cities: [String] = []
    var failure: CurrentWeatherError?
    var hold = false
    func set(_ error: CurrentWeatherError?) { failure = error }
    func delay() { hold = true }
    func current(city: String) async throws -> CurrentWeatherReading {
        cities.append(city)
        if hold { try await Task.sleep(for: .seconds(10)) }
        if let failure { throw failure }
        return .init(city: "Тестоград", region: "Тестовая область", country: "Тестовая страна",
            temperatureC: -7.3, apparentTemperatureC: -10, weatherCode: 2,
            validAt: Date(timeIntervalSince1970: 1_700_000_000), timeZoneIdentifier: "UTC",
            sourceURL: URL(string: "https://open-meteo.com/")!)
    }
}

@MainActor struct CurrentWeatherFlowTests {
    @MainActor private final class Fixture {
        let dir = URL.temporaryDirectory.appending(path: "weather-test-\(UUID())", directoryHint: .isDirectory)
        let domain = "weather-test-\(UUID())"
        let defaults: UserDefaults
        let weather = ControlledWeather()
        let web = WebSearchMockProvider()
        let state: Session
        init() throws {
            defaults = try #require(UserDefaults(suiteName: domain))
            state = Session(directory: dir, defaults: defaults, webSearchProvider: web, weatherProvider: weather)
            var config = state.config; config.mode = .local; config.localModel = .mlx
            config.mlxPythonPath = dir.appending(path: "missing-python").path
            config.mlxModelPath = dir.appending(path: "missing-model").path
            state.config = config
        }
        func enable() throws {
            state.askToEnableWebAutoSearch()
            let a = try #require(state.approval)
            #expect(a.webAutoConsent && a.details.contains("geocoding-api.open-meteo.com") && a.details.contains("api.open-meteo.com"))
            #expect(a.essentialSummary?.contains("Open-Meteo") == true)
            state.confirm()
        }
        func cleanup() { state.cancel(); defaults.removePersistentDomain(forName: domain); try? FileManager.default.removeItem(at: dir) }
    }
    private func done(_ s: Session) async throws {
        let stop = ContinuousClock.now.advanced(by: .seconds(5))
        while s.busy && ContinuousClock.now < stop { try await Task.sleep(for: .milliseconds(12)) }
        try #require(!s.busy)
    }

    @Test func autoSkipsModelAndWebSearchAndRestoresCitation() async throws {
        let f = try Fixture(); defer { f.cleanup() }
        try f.enable()
        let prompt = "сколько градусов в тестограде?"
        f.state.request = prompt; f.state.submit(); try await done(f.state)
        #expect(await f.weather.cities == ["тестограде"] && f.state.issue.isEmpty)
        #expect(await f.web.queries.isEmpty)
        #expect(f.state.answer.contains("−7,3") || f.state.answer.contains("-7,3"))
        #expect(f.state.answer.contains("°C") && f.state.answer.contains("UTC") && f.state.answer.contains("погодной модели"))
        let row = try #require(f.state.turns.last)
        #expect(row.question == prompt && row.webSources?.first?.evidence == .weatherData)
        await f.state.select(row)
        #expect(f.state.turns.last?.webSources == row.webSources)
    }

    @Test func colloquialAutoPermissionPersistsAcrossThreadsButNotOffOrPrivateMode() async throws {
        let f = try Fixture(); defer { f.cleanup() }
        let forms = ["какая щас погода в Хельсинки?", "какая сейчас погода в Хельсинки?", "сколько градусов в Хельсинки?"]
        try f.enable()
        for prompt in forms {
            f.state.newThread()
            #expect(f.state.webAutoSearchEnabled)
            f.state.request = prompt; f.state.submit(); try await done(f.state)
            #expect(f.state.issue.isEmpty && f.state.turns.last?.question == prompt && f.state.turns.last?.webSources?.first?.evidence == .weatherData)
        }
        #expect(await f.weather.cities == ["Хельсинки", "Хельсинки", "Хельсинки"])
        f.state.turnWebSearchOff()
        f.state.request = forms[0]; f.state.submit(); try await done(f.state)
        try f.enable()
        f.state.privateMode = true
        f.state.request = forms[0]; f.state.submit(); try await done(f.state)
        #expect(await f.weather.cities.count == forms.count)
        #expect(await f.web.queries.isEmpty)
    }

    @Test func noPermissionOrNoCityDoesNotLookUpAnything() async throws {
        let f = try Fixture(); defer { f.cleanup() }
        f.state.request = "сколько градусов в тестограде?"
        f.state.submit(); try await done(f.state)
        f.state.askToEnableWebAutoSearch(); f.state.cancel()
        #expect(!f.state.webAutoSearchEnabled)
        try f.enable()
        f.state.request = "Сколько градусов на улице?"; f.state.submit()
        #expect(!f.state.busy && f.state.status.contains("Укажите город"))
        f.state.privateMode = true
        f.state.request = "сколько градусов в тестограде?"; f.state.submit(); try await done(f.state)
        #expect(!f.state.webAutoSearchEnabled)
        #expect(await f.weather.cities.isEmpty)
        #expect(await f.web.queries.isEmpty)
    }

    @Test func manualShowsRecipientBeforeSendingOnlyTheSelectedCity() async throws {
        let f = try Fixture(); defer { f.cleanup() }
        f.state.request = "Какая температура в Тестограде?"; f.state.chooseManualWebSearch(); f.state.submit()
        #expect(f.state.webSearchEnabled)
        #expect(await f.weather.cities.isEmpty)
        let draft = try #require(f.state.manualWebDraft)
        #expect(draft.preview.isWeather && draft.preview.primary.query == "Тестограде")
        f.state.reportManualWebDraftShown(draft); f.state.submit(); try await done(f.state)
        #expect(await f.weather.cities == ["Тестограде"] && f.state.issue.isEmpty && !f.state.webSearchEnabled)
        #expect(await f.web.queries.isEmpty)
    }

    @Test func errorsNeverGuessOrSilentlyChangeProvider() async throws {
        let f = try Fixture(); defer { f.cleanup() }; try f.enable()
        for error: CurrentWeatherError in [.ambiguous(["Тестоград, восток","Тестоград, запад"]), .stale, .unavailable, .timedOut, .rateLimited, .cityNotFound] {
            await f.weather.set(error)
            f.state.request = "сколько градусов в тестограде?"; f.state.submit(); try await done(f.state)
            #expect(!f.state.issue.isEmpty && f.state.answer.isEmpty && f.state.turns.isEmpty && f.state.webSources.isEmpty)
            if case .ambiguous = error { #expect(f.state.issue.contains("Тестоград, запад")) }
        }
        #expect(await f.web.queries.isEmpty)
    }

    @Test func explicitLocalReselectionRevokesAutoOneShotAndPendingConsent() async throws {
        let f = try Fixture(); defer { f.cleanup() }
        let s = f.state
        let q = "Какая щас погода в Хельсинки?"
        #expect(s.config.mode == .local && s.processingRouteLabel == "Без сети")
        try f.enable()
        #expect(s.processingRouteLabel == "Интернет + Mac")
        s.chooseManualWebSearch()
        s.selectProcessingMode(.local)
        #expect(!s.webAutoSearchEnabled && !s.webSearchEnabled && s.processingRouteLabel == "Без сети")
        s.askToEnableWebAutoSearch()
        #expect(s.approval?.webAutoConsent == true)
        s.selectProcessingMode(.local)
        #expect(s.approval == nil && !s.webAutoSearchEnabled)
        s.request = q; s.submit(); try await done(s)
        #expect(!s.issue.isEmpty && s.approval == nil && s.webSources.isEmpty)
        #expect(await f.weather.cities.isEmpty)
        #expect(await f.web.queries.isEmpty)
        // Positive control through the same Send: separately authorized
        // weather works without Python, model weights, or any cloud key.
        try f.enable()
        s.request = q; s.submit(); try await done(s)
        #expect(s.issue.isEmpty && s.webSources.first?.evidence == .weatherData)
        #expect(await f.weather.cities == ["Хельсинки"])
    }

    @Test func offlineWithConfiguredCloudKeyAndOnlineNetworkCannotSilentlyFallBack() async throws {
        let id = "DonetOfflineGate-" + UUID().uuidString
        let root = URL.temporaryDirectory.appending(path: id)
        let defaults = try #require(UserDefaults(suiteName: id))
        let vault = EphemeralTestVault(), cloud = InProcessProvider()
        let weather = ControlledWeather(), web = WebSearchMockProvider(), pages = WebPageMockProvider()
        let wiki = WikipediaSupplementMock()
        let online = Runtime(device: { Machine() }, online: { true }, appleAvailable: { _ in false })
        let engine = AIEngine(keys: vault, budget: Budget(directory: root), cloud: cloud, runtime: online)
        let s = Session(directory: root, defaults: defaults, engine: engine,
                        webSearchProvider: web, supplementalSearchProvider: wiki,
                        weatherProvider: weather, webPageEvidence: pages)
        defer { s.cancel(); defaults.removePersistentDomain(forName: id); try? FileManager.default.removeItem(at: root) }
        s.config.provider = .compatible
        s.config.endpoint = "https://fixture.example/v1/chat/completions"
        s.config.model = "test-chat"
        s.config.localModel = .mlx
        s.config.mlxPythonPath = root.appending(path: "missing-python").path
        s.config.mlxModelPath = root.appending(path: "missing-model").path
        s.selectProcessingMode(.cloud)
        try await engine.saveKey("fixture-second", settings: s.config)
        s.askToEnableWebAutoSearch(); s.confirm()
        s.selectProcessingMode(.local)
        let q = "Какая щас погода в Хельсинки?"
        s.request = q; s.submit(); try await done(s)
        #expect(!s.issue.isEmpty && s.approval == nil && s.answer.isEmpty)
        #expect(s.webSources.isEmpty && s.processingRouteLabel == "Без сети")
        #expect(cloud.calls.withLock { $0 } == 0 && vault.reads.withLock { $0 } == 0)
        #expect(await weather.cities.isEmpty)
        #expect(await web.queries.isEmpty)
        #expect(await wiki.queries.isEmpty)
        #expect(await pages.urls.isEmpty)
        // Both controls must work in the same process; absence of real
        // connectivity or credentials cannot mask a broken routing guard.
        s.askToEnableWebAutoSearch(); s.confirm()
        s.request = q; s.submit(); try await done(s)
        #expect(await weather.cities == ["Хельсинки"])
        #expect(s.issue.isEmpty && s.webSources.first?.evidence == .weatherData)
        #expect(cloud.calls.withLock { $0 } == 0 && vault.reads.withLock { $0 } == 0)
        s.selectProcessingMode(.cloud); s.newThread()
        s.request = "Ответь одним словом: привет."; s.submit(); try await done(s)
        try #require(s.approval != nil)
        #expect(cloud.calls.withLock { $0 } == 0)
        s.confirm(); try await done(s)
        #expect(s.answer == "Привет!" && cloud.calls.withLock { $0 } == 1)
        #expect(vault.reads.withLock { $0 } == 1)
    }

    @Test func cancelStopsPendingRequest() async throws {
        let f = try Fixture(); defer { f.cleanup() }; try f.enable()
        await f.weather.delay(); f.state.request = "сколько градусов в тестограде?"; f.state.submit()
        let stop = ContinuousClock.now.advanced(by: .seconds(2))
        while (await f.weather.cities).isEmpty && ContinuousClock.now < stop { try await Task.sleep(for: .milliseconds(10)) }
        f.state.selectProcessingMode(.local); try await Task.sleep(for: .milliseconds(40))
        #expect(!f.state.webAutoSearchEnabled && !f.state.busy && f.state.answer.isEmpty && f.state.turns.isEmpty)
        #expect(await f.weather.cities.count == 1)
        #expect(await f.web.queries.isEmpty)
    }
}
