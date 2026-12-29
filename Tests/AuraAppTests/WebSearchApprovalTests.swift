import Foundation
import Testing
@testable import AuraApp

struct WebSearchApprovalTests {
    @Test func oneOrTwoExactQueriesWithoutHidingEndpoints() {
        let primary = WebSearchApprovalPreview.Recipient(name: "Mwmbl", endpoint: "https://api.mwmbl.org/api/v2/search/", query: "Лунное затмение")
        let backup = WebSearchApprovalPreview.Recipient(name: "Википедия (RU)", endpoint: "https://ru.wikipedia.org/w/api.php", query: "Лунное затмение")
        let single = WebSearchApprovalPreview(primary: primary, supplemental: nil)
        #expect(single.groups.count == 1)
        #expect(single.groups.first?.query == primary.query)
        #expect(single.groups.first?.caption.contains("api.mwmbl.org") == true)

        let shared = WebSearchApprovalPreview(primary: primary, supplemental: backup)
        #expect(shared.groups.count == 1)
        #expect(shared.groups.first?.query == primary.query)
        #expect(shared.groups.first?.recipients == [primary, backup])
        #expect(shared.groups.first?.caption.contains("ru.wikipedia.org") == true)
        #expect(shared.technicalDetails.contains(primary.endpoint) && shared.technicalDetails.contains(backup.endpoint))
        #expect(shared.compactNotice.contains("IP") && shared.compactNotice.contains("2 открытых страниц") &&
                shared.compactNotice.contains("MLX на Mac"))
        #expect(shared.technicalDetails.contains("robots.txt") && shared.technicalDetails.contains("cookies") &&
                shared.technicalDetails.contains("Нет аккаунта, ключа или платежей"))

        let question = WebSearchApprovalPreview.Recipient(name: primary.name, endpoint: primary.endpoint, query: "Почему происходит лунное затмение?")
        let split = WebSearchApprovalPreview(primary: question, supplemental: backup)
        #expect(split.groups.count == 2)
        #expect(split.groups.map(\.query) == [question.query, backup.query])
        #expect(split.groups.first?.caption.contains("Mwmbl") == true && split.groups.last?.caption.contains("Википедия") == true)
        #expect(split.fullDetails.contains(question.query) && split.fullDetails.contains(backup.query))
    }

    @Test func maximumLengthTextRemainsCompleteAndRequestsLargerPanel() throws {
        let long = String(("Почему происходит " + String(repeating: "исследование железных дорог и транспорта ", count: 12)).prefix(399))
            .trimmingCharacters(in: .whitespaces)
        let topic = WebDiscovery.encyclopediaTopic(long)
        let primary = WebSearchApprovalPreview.Recipient(name: "Mwmbl", endpoint: "https://api.mwmbl.org/api/v2/search/", query: long)
        let wiki = WebSearchApprovalPreview.Recipient(name: "Википедия (RU)", endpoint: "https://ru.wikipedia.org/w/api.php", query: topic)
        let preview = WebSearchApprovalPreview(primary: primary, supplemental: wiki)
        #expect(preview.groups.map(\.query) == [long,topic])
        #expect(preview.groups[0].query.utf8.count == long.utf8.count)
        #expect(preview.fullDetails.contains(long) && preview.fullDetails.contains(topic))
        let short = WebSearchApprovalPreview(primary: .init(name: primary.name, endpoint: primary.endpoint, query: "Поезда"), supplemental: nil)
        #expect(preview.estimatedPanelHeight > short.estimatedPanelHeight)
    }
}
