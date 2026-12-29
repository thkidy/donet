import Foundation

/// Immutable display metadata for the same one-time approval closure that
/// dispatches the search. These are the actual destination(s) and exact
/// validated queries; the view never summarizes, truncates, or guesses them.
struct WebSearchApprovalPreview: Equatable, Hashable {
    struct Recipient: Equatable, Hashable {
        let name: String
        let endpoint: String
        let query: String

        var shortDestination: String {
            guard let host = URLComponents(string: endpoint)?.host, !host.isEmpty else { return endpoint }
            return host
        }

        var caption: String { name + " · " + shortDestination }
    }

    struct QueryGroup: Identifiable, Equatable {
        let recipients: [Recipient]
        let query: String
        var id: String { recipients.map(\.endpoint).joined(separator: "|") }
        var caption: String { recipients.map(\.caption).joined(separator: " + ") }
    }

    let primary: Recipient
    let supplemental: Recipient?
    var originalQuestion: String? = nil
    var refinementNote: String? = nil

    var isWeather: Bool { primary.endpoint == "https://geocoding-api.open-meteo.com/v1/search" }
    var recipients: [Recipient] { [primary] + (supplemental.map { [$0] } ?? []) }

    /// With a shared input show the full text once, next to both destinations.
    /// If the encyclopedia topic differs from the web query, show both.
    var groups: [QueryGroup] {
        if let supplemental, supplemental.query.utf8.elementsEqual(primary.query.utf8) {
            return [.init(recipients: [primary, supplemental], query: primary.query)]
        }
        return recipients.map { .init(recipients: [$0], query: $0.query) }
    }

    var compactNotice: String {
        let disclosure = groups.count == 1 ? "В сеть уйдёт только показанный запрос." : "В сеть уйдут только показанные запросы."
        return disclosure + " До 2 открытых страниц; поисковики и сайты увидят IP. Ответ — MLX на Mac."
    }

    var technicalDetails: String {
        if isWeather { return "Open-Meteo: название города → geocoding-api.open-meteo.com, координаты этого города → api.open-meteo.com. Уточнения региона и страны проверяются на Mac. Без геолокации устройства, истории и файлов." }
        let addresses = recipients.map { "\($0.name): \($0.endpoint)" }.joined(separator: "\n")
        let additional = supplemental == nil ? "" : "\nВикипедия — справочный источник, не источник текущих новостей. Тема выделяется на Mac без отдельного запроса к модели; поисковые запросы выполняются параллельно."
        let original = originalQuestion.map { "\nИсходный вопрос для локальной модели (не отправляется вместо показанных поисковых строк): \($0)" } ?? ""
        return """
        \(addresses)\(additional)\(original)

        В сеть передаются только показанные запросы и технические данные соединения (например, IP). Donet может открыть до двух разрешённых публичных HTTPS-страниц из выдачи, с проверкой robots.txt. Сайты не получат запрос, историю, память, файлы или cookies. При недоступности страницы используются фрагменты выдачи.

        Нет аккаунта, ключа или платежей. Возможны лимиты и региональные ограничения. Не больше одного запроса к каждому указанному поисковику; нет автоматических повторов или переключения на другой сервис. Индексы ограничены.

        Ответ формируется выбранной локальной MLX на Mac, не в облаке. Если рассуждения исчерпаны, возможен один локальный повтор без них по тем же источникам — без повторного интернет-поиска и изменения настроек.
        """
    }

    /// The full legacy details remain available to tests and other generic
    /// approval consumers. The dedicated card uses groups + technicalDetails.
    var fullDetails: String {
        let main = "Поисковик: \(primary.name)\nАдрес: \(primary.endpoint)\nТочный запрос для \(primary.name):\n\(primary.query)"
        let extra = supplemental.map {
            "\nДополнительный энциклопедический источник: \($0.name) · \($0.endpoint)\nТочный запрос для Википедии: \($0.query)"
        } ?? ""
        return main + extra + "\n\n" + technicalDetails
    }

    /// A fallback until the real wrapped SwiftUI card is measured. Avoid
    /// briefly forcing the old 393-point panel for a short confirmation.
    var estimatedPanelHeight: CGFloat {
        let estimatedLines = groups.reduce(0) { sum, group in
            sum + max(1, (group.query.count + 64) / 65)
        }
        return CGFloat(max(225, 172 + groups.count * 22 + estimatedLines * 18 + (refinementNote == nil ? 0 : 34)))
    }
}


/// A draft shown inline before Send. The immutable transport is captured at
/// the user gesture, not generated from model output or prior conversation.
struct ManualWebDraft: Equatable {
    let original: String
    let preview: WebSearchApprovalPreview
    let direct: Bool

    var changedGroups: [WebSearchApprovalPreview.QueryGroup] {
        preview.groups.filter { !$0.query.utf8.elementsEqual(original.utf8) }
    }

    func sameTransport(as other: ManualWebDraft) -> Bool {
        guard direct == other.direct, original.utf8.elementsEqual(other.original.utf8),
              preview.recipients.count == other.preview.recipients.count else { return false }
        return zip(preview.recipients, other.preview.recipients).allSatisfy { left, right in
            left.name == right.name && left.endpoint == right.endpoint && left.query.utf8.elementsEqual(right.query.utf8)
        }
    }
}

struct ManualWebDraftCache {
    let raw: String
    let keepOriginal: Bool
    let draft: ManualWebDraft?
}
