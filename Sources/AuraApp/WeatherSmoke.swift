import AuraAI
import Foundation

/// Deterministic, synthetic result for explicitly isolated --ui-test profiles.
struct WeatherSmokeProvider: CurrentWeatherProviding {
    func current(city: String) async throws -> CurrentWeatherReading {
        let label: String
        switch city.lowercased() {
        case "тестограде": label = "Тестоград"
        case "хельсинки": label = "Хельсинки"
        default: throw CurrentWeatherError.cityNotFound
        }
        return .init(city: label, region: nil, country: "Тестовая страна",
                     temperatureC: -7, apparentTemperatureC: -9, weatherCode: 2,
                     validAt: Date(), timeZoneIdentifier: "UTC", sourceURL: URL(string: "https://open-meteo.com/")!)
    }
}
