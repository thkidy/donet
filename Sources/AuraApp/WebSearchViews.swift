import AuraAI
import AuraMemory
import SwiftUI

struct WebSearchButton: View {
    @Bindable var state: Session
    @ViewState private var hovered = false
    private var testing: Bool {
        CommandLine.arguments.contains("--ui-test") && CommandLine.arguments.contains("--ui-web-search")
    }
    var body: some View {
        let active = state.webSearchEnabled || state.webAutoSearchEnabled
        let title = state.webSearchEnabled ? "Искать сейчас" : (state.webAutoSearchEnabled ? "Автопоиск" : "Веб-поиск")
        let tint = active ? Color.aura : Color.secondary
        HStack(spacing: 0) {
            Button {
                if state.webAutoSearchEnabled && !state.webSearchEnabled { state.turnWebSearchOff() }
                else { state.toggleWebSearch() }
            } label: {
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 4) {
                        Image(systemName: "globe")
                        Text(title)
                        if active { Image(systemName: "checkmark").font(.caption2.weight(.semibold)) }
                    }.fixedSize(horizontal: true, vertical: false)
                    HStack(spacing: 4) {
                        Image(systemName: "globe")
                        Text(state.webAutoSearchEnabled && !state.webSearchEnabled ? "Авто" : "Поиск")
                        if active { Image(systemName: "checkmark").font(.caption2.weight(.semibold)) }
                    }.fixedSize(horizontal: true, vertical: false)
                    HStack(spacing: 4) {
                        Image(systemName: "globe")
                        if active { Image(systemName: "checkmark").font(.caption2.weight(.semibold)) }
                    }.fixedSize(horizontal: true, vertical: false)
                }
                .font(.callout).foregroundStyle(tint)
                .padding(.leading, 5).padding(.trailing, 3)
                .frame(minWidth: 28, minHeight: 27).contentShape(Rectangle())
            }
            .buttonStyle(.plain).disabled(!state.canToggleWebSearch && !state.webAutoSearchEnabled)
            .accessibilityIdentifier("webSearchToggle")
            .accessibilityLabel(state.webAutoSearchEnabled && !state.webSearchEnabled ? "Выключить автопоиск" : "Искать в интернете один раз")
            .accessibilityValue(state.webSearchEnabled ? "Включён на следующий запрос" : state.webAutoSearchEnabled ? "Автопоиск включён" : "Выключен")
            .accessibilityHint(help).help(help)
            .background { if testing { WebSearchClickAnchor(kind: .toggle) } }
            SearchModeMenuButton(state: state)
                .frame(width: 23, height: 27)
                .accessibilityIdentifier("webSearchModes")
                .background { if testing { WebSearchClickAnchor(kind: .modes) } }
        }
        .background(active ? Color.aura.opacity(0.11) : Color.primary.opacity(hovered ? 0.055 : 0),
                    in: .rect(cornerRadius: 5))
        .onHover { hovered = $0 }
    }
    private var help: String {
        if state.privateMode { return "В приватном режиме интернет-поиск недоступен." }
        if state.webAutoSearchEnabled && !state.webSearchEnabled { return "Автопоиск включён. Нажмите для выключения, стрелка — другие режимы." }
        if state.image != nil { return "Поиск только по тексту — уберите изображение." }
        let supplemental = state.supplementalSearchProvider.map { ", для русскоязычной справочной темы также «\($0.displayName)»" } ?? ""
        return "Разовый поиск через \(state.webSearchProvider.displayName)\(supplemental), затем ответ на Mac. Обычный публичный вопрос ищется сразу после «Отправить»; неоднозначный текст требует отдельного согласия. Поисковики и до двух публичных страниц увидят IP."
    }
}

/// Inline disclosure of the actual one-shot route. A normal public question
/// is approved by selecting Search now and Send, not a second blocking card.
struct ManualWebDraftInfo: View {
    @Bindable var state: Session
    let compact: Bool
    private var testing: Bool {
        CommandLine.arguments.contains("--ui-test") && CommandLine.arguments.contains("--ui-web-search")
    }

    var body: some View {
        let draft = state.manualWebDraft
        let potential = state.webSearchProvider.displayName + (state.supplementalSearchProvider.map { " / \($0.displayName) при RU-теме" } ?? "")
        let weather = draft?.preview.isWeather == true
        let names = draft?.preview.recipients.map(\.name).joined(separator: " / ") ?? potential
        VStack(alignment: .leading, spacing: compact ? 3 : 5) {
            Label(weather ? "Open-Meteo · название города → координаты города → погода" : "Поиск · \(names) · в сеть только вопрос · ответ на Mac", systemImage: weather ? "thermometer.medium" : "globe")
                .font(.caption).foregroundStyle(Color.aura)
                .lineLimit(2).fixedSize(horizontal: false, vertical: true)
                .accessibilityIdentifier("webSearchMode")
                .background { if testing { WebSearchClickAnchor(kind: .draft) } }
            if let draft {
                if draft.direct {
                    ForEach(draft.changedGroups) { group in
                        HStack(alignment: .firstTextBaseline, spacing: 5) {
                            Text(weather ? "Город:" : group.recipients.map(\.name).joined(separator: " / ") + ":")
                                .foregroundStyle(.secondary).fixedSize(horizontal: true, vertical: false)
                            Text(verbatim: group.query)
                                .foregroundStyle(.primary)
                                .fixedSize(horizontal: false, vertical: true)
                                .textSelection(.enabled)
                        }.font(.caption2)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .accessibilityIdentifier("webManualExactQuery")
                            .background { if testing { WebSearchClickAnchor(kind: .draftQuery) } }
                    }
                    if !weather && (!draft.changedGroups.isEmpty || state.webManualKeepOriginal) {
                        Button(state.webManualKeepOriginal ? "Уточнить тему" : "Без уточнения") {
                            state.webManualKeepOriginal.toggle()
                            state.resize?()
                        }
                        .font(.caption2).buttonStyle(.plain).foregroundStyle(Color.aura)
                        .accessibilityIdentifier("webManualOriginal")
                        .background { if testing { WebSearchClickAnchor(kind: .draftOriginal) } }
                    }
                } else {
                    Text("Неоднозначная тема: перед поиском покажем точную строку для подтверждения.")
                        .font(.caption2).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                }
            }
        }
        // NavigationSplitView asks for a zero-width minimum during window
        // negotiation; constrain the compact disclosure's minimum measured
        // width so its wrapped exact text cannot push the editor offscreen.
        .frame(minWidth: compact ? 0 : 320, maxWidth: .infinity, alignment: .leading)
        .padding(.bottom, 3)
        .help(draft?.preview.technicalDetails ?? "Поиск начнётся после отправки публичного вопроса. Поисковики и до двух открытых страниц увидят IP; история, вложения и ответ остаются на Mac.")
        .task(id: draft) { @MainActor in
            // Only record actual mounted view state after a render turn. If
            // the user sends too quickly, the Session uses the original.
            await Task.yield()
            guard !Task.isCancelled else { return }
            if let draft { state.reportManualWebDraftShown(draft) }
            state.resize?()
        }
    }
}

struct WebSourcesView: View {
    let sources: [WebCitation]
    @ViewState private var showAddresses = false
    var body: some View {
        let validated = sources.filter {
            $0.isValid && WebSearchPolicy.validatedSourceURL($0.url.absoluteString) != nil
        }
        if !validated.isEmpty {
            VStack(alignment: .leading, spacing: 7) {
                Divider()
                Text("Источники · \(validated.count)")
                    .font(.subheadline.weight(.semibold)).foregroundStyle(.secondary)
                ForEach(Array(validated.enumerated()), id: \.element.url) { number, source in
                    HStack(alignment: .firstTextBaseline, spacing: 6) {
                        Text("\(number + 1).").monospacedDigit()
                            .font(.caption).foregroundStyle(.secondary).frame(minWidth: 15, alignment: .trailing)
                        VStack(alignment: .leading, spacing: 2) {
                            Link(destination: source.url) {
                                HStack(alignment: .firstTextBaseline, spacing: 4) {
                                    Text(verbatim: source.title).lineLimit(2)
                                    Image(systemName: "arrow.up.right").font(.caption2)
                                }
                            }
                            .help(source.url.absoluteString)
                            .accessibilityLabel("Открыть источник \(number + 1): \(source.title), \(source.url.host ?? "")")
                            Text(verbatim: [source.url.host, source.provider,
                                source.evidence == .weatherData ? "данные погодной модели" : source.evidence == .pageExcerpt ? "фрагмент страницы" : "фрагмент выдачи"]
                                .compactMap { $0 }.joined(separator: " · "))
                                .font(.caption).foregroundStyle(.secondary)
                        }
                    }
                }
                if validated.contains(where: { $0.evidence == .weatherData }) {
                    HStack(spacing: 5) {
                        Link("Open-Meteo", destination: URL(string: "https://open-meteo.com/")!)
                        Text("·")
                        Link("CC BY 4.0", destination: URL(string: "https://creativecommons.org/licenses/by/4.0/")!)
                        Text("· города:")
                        Link("GeoNames", destination: URL(string: "https://www.geonames.org/")!)
                    }.font(.caption2).foregroundStyle(.secondary)
                }
                if validated.contains(where: { $0.provider == "Mwmbl" }) {
                    HStack(spacing: 5) {
                        Text("Веб-индекс:")
                        Link("Mwmbl", destination: URL(string: "https://mwmbl.org/")!)
                        Text("·")
                        Link("CC BY-NC-SA 4.0", destination: URL(string: "https://creativecommons.org/licenses/by-nc-sa/4.0/")!)
                    }.font(.caption2).foregroundStyle(.secondary)
                }
                if validated.contains(where: { $0.provider?.hasPrefix("Википедия") == true }) {
                    HStack(spacing: 5) {
                        Link("Википедия (RU)", destination: URL(string: "https://ru.wikipedia.org/")!)
                        Text("·")
                        Link("CC BY-SA 4.0", destination: URL(string: "https://creativecommons.org/licenses/by-sa/4.0/")!)
                    }.font(.caption2).foregroundStyle(.secondary)
                    Text("Википедия — справочный источник, не подтверждение текущих новостей, цен или событий.")
                        .font(.caption2).foregroundStyle(.secondary)
                }
                DisclosureGroup("Полные адреса", isExpanded: $showAddresses) {
                    ForEach(validated, id: \.url) { source in
                        Text(verbatim: source.url.absoluteString)
                            .textSelection(.enabled)
                            .fixedSize(horizontal: false, vertical: true)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(.vertical, 2)
                    }
                    if !validated.allSatisfy({ $0.evidence == .weatherData }) { Text("Ссылки получены из выдачи. Проверяйте страницу перед тем, как полагаться на сведения.") }
                }
                .font(.caption).foregroundStyle(.secondary)
            }
            .padding(.vertical, 3)
            .frame(maxWidth: .infinity, alignment: .leading)
            .accessibilityIdentifier("webSearchSources")
            .background {
                if CommandLine.arguments.contains("--ui-test") && CommandLine.arguments.contains("--ui-web-search") {
                    WebSearchClickAnchor(kind: .sources)
                }
            }
        }
    }
}

extension WebSearchContext {
    static func browserFallback(_ query: String) -> URL? {
        guard (try? Self.query(query)) == query,
              var parts = URLComponents(string: "https://duckduckgo.com/"),
              let value = query.addingPercentEncoding(withAllowedCharacters:
                  CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~")) else { return nil }
        parts.percentEncodedQuery = "q=" + value
        return parts.url
    }
}

/// A focused, one-time review card. The exact queries always wrap in full.
/// Only technical details, not destinations, query text or the key disclosure,
/// are collapsible. The enclosing chat/panel owns the single scroll surface.
struct WebSearchApprovalCard: View {
    @Bindable var state: Session
    let preview: WebSearchApprovalPreview
    var compact: Bool
    @ViewState private var showDetails = false

    private var testingCard: Bool {
        CommandLine.arguments.contains("--ui-test") && CommandLine.arguments.contains("--ui-web-search")
    }

    var body: some View {
        VStack(alignment: .leading, spacing: compact ? 6 : 8) {
            HStack(alignment: .firstTextBaseline, spacing: 7) {
                Label("Поиск в интернете?", systemImage: "globe")
                    .font(.headline)
                Spacer(minLength: 0)
                Text("Один раз")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            if let note = preview.refinementNote {
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Label(note, systemImage: "text.magnifyingglass")
                        .font(.caption).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 0)
                    Button("Без уточнения") { state.useOriginalWebQuery() }
                        .font(.caption).buttonStyle(.link)
                        .help("Показать новое подтверждение с вашим исходным текстом, без исправления")
                        .accessibilityIdentifier("webApprovalOriginal")
                        .background { if testingCard { WebSearchClickAnchor(kind: .original) } }
                }
            }
            ForEach(preview.groups) { group in
                VStack(alignment: .leading, spacing: 3) {
                    Text(verbatim: group.caption)
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                    Text(verbatim: group.query)
                        .font(.system(size: compact ? 13 : 14, weight: .medium))
                        .textSelection(.enabled)
                        .fixedSize(horizontal: false, vertical: true)
                        .accessibilityLabel("Точный запрос: " + group.query)
                        .accessibilityIdentifier("webApprovalQuery")
                        .background {
                            if testingCard { WebSearchClickAnchor(kind: .query) }
                        }
                }
                .padding(.leading, 9)
                .padding(.vertical, 2)
                .frame(maxWidth: .infinity, alignment: .leading)
                .overlay(alignment: .leading) {
                    Rectangle().fill(Color.donetSeparator).frame(width: 2).allowsHitTesting(false)
                }
            }
            Text(verbatim: preview.compactNotice)
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            DisclosureGroup(isExpanded: $showDetails) {
                Text(verbatim: preview.technicalDetails)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.top, 5)
                    .accessibilityIdentifier("webApprovalTechnical")
                    .background {
                        if testingCard { WebSearchClickAnchor(kind: .technical) }
                    }
            } label: {
                Text("Подробнее").font(.caption.weight(.medium))
            }
            .disclosureGroupStyle(WebApprovalDisclosureStyle(testingCard: testingCard))
            .accessibilityIdentifier("webApprovalDetails")

            HStack(spacing: 8) {
                Button("Отмена") { state.cancel() }
                    .buttonStyle(.bordered)
                    .accessibilityIdentifier("webApprovalCancel")
                    .background {
                        if testingCard { WebSearchClickAnchor(kind: .cancel) }
                    }
                Spacer(minLength: 0)
                Button("Искать") { state.confirm() }
                    .buttonStyle(.borderedProminent)
                    .accessibilityLabel("Искать один раз")
                    .accessibilityHint("Отправить только показанные запросы после этого подтверждения")
                    .accessibilityIdentifier("webApprovalConfirm")
                    .background {
                        if testingCard { WebSearchClickAnchor(kind: .confirm) }
                    }
            }
            .controlSize(.regular)
        }
        .padding(compact ? 5 : 12)
        .frame(maxWidth: compact ? .infinity : 550, alignment: .leading)
        .background {
            if compact {
                GeometryReader { geometry in
                    Color.clear
                        .onAppear { state.reportWebApprovalHeight(geometry.size.height, preview: preview) }
                        .onChange(of: geometry.size.height) { _, height in
                            state.reportWebApprovalHeight(height, preview: preview)
                        }
                }
            }
        }
        .background {
            if !compact {
                RoundedRectangle(cornerRadius: 10).strokeBorder(Color.donetSeparator, lineWidth: 1)
                    .allowsHitTesting(false)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("webApprovalCard")
    }
}


/// Make the entire labelled disclosure row (not just the narrow chevron)
/// interactive on macOS. Native DisclosureGroup semantics and its expanded
/// binding remain; the buttons below still require a separate explicit click.
private struct WebApprovalDisclosureStyle: DisclosureGroupStyle {
    let testingCard: Bool
    func makeBody(configuration: Configuration) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            Button { configuration.isExpanded.toggle() } label: {
                HStack(spacing: 5) {
                    Image(systemName: configuration.isExpanded ? "chevron.down" : "chevron.right")
                        .font(.caption2.weight(.semibold))
                    configuration.label
                    Spacer(minLength: 0)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .foregroundStyle(.secondary)
            .accessibilityLabel("Подробнее")
            .accessibilityValue(configuration.isExpanded ? "Развернуто" : "Свернуто")
            .accessibilityHint("Адреса поисковиков и условия интернет-поиска")
            .background {
                if testingCard { WebSearchClickAnchor(kind: .details) }
            }
            if configuration.isExpanded { configuration.content }
        }
    }
}


/// Actions after a failed search are independent, explicit choices. Editing
/// re-enables search for a draft but requires a fresh consent, while the
/// alternative generation is pinned to Mac and visibly unverified.
struct WebSearchRecoveryActions: View {
    @Bindable var state: Session
    private var testing: Bool {
        CommandLine.arguments.contains("--ui-test") && CommandLine.arguments.contains("--ui-web-search")
    }
    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            if state.canEditFailedWebQuery {
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 8) { editButton; localButton }.fixedSize(horizontal: true, vertical: false)
                    VStack(alignment: .leading, spacing: 6) { editButton; localButton }
                }
                Text("Можно повторить запрос как есть или уточнить его перед поиском.")
                    .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            if let query = state.webAttemptedQuery, let fallback = WebSearchContext.browserFallback(query) {
                Link("Открыть поиск в браузере (DuckDuckGo)", destination: fallback)
                    .font(.caption)
                    .help("Обычный поиск по последней показанной строке. Donet не читает выдачу автоматически.")
            }
        }
    }
    private var editButton: some View {
        Button("Вернуть в черновик") { state.editFailedWebQuery() }
            .buttonStyle(.borderedProminent)
            .accessibilityIdentifier("webSearchEditFailed")
            .help("Отредактируйте свой запрос и отправьте заново")
            .background { if testing { WebSearchClickAnchor(kind: .editFailed) } }
    }
    @ViewBuilder private var localButton: some View {
        if state.webSources.isEmpty {
            Button("Ответить на Mac без поиска") { state.answerFailedSearchLocally() }
                .buttonStyle(.bordered)
                .disabled(!state.canAnswerFailedSearchLocally)
                .accessibilityIdentifier("webSearchOfflineAnswer")
                .help("Знания локальной модели без интернет-проверки. Не выполняет поиск или инструменты.")
                .background { if testing { WebSearchClickAnchor(kind: .offlineAnswer) } }
        }
    }
}


struct WebAutoTransportSummary: View {
    let preview: WebSearchApprovalPreview
    @ViewState private var expanded = false
    var body: some View {
        DisclosureGroup(isExpanded: $expanded) {
            ForEach(preview.groups) { group in
                VStack(alignment: .leading, spacing: 2) {
                    Text(verbatim: group.caption).font(.caption2).foregroundStyle(.secondary)
                    Text(verbatim: group.query).font(.caption).textSelection(.enabled)
                        .fixedSize(horizontal: false, vertical: true)
                }.padding(.vertical, 3)
            }
            if let note = preview.refinementNote {
                Text(note).font(.caption2).foregroundStyle(.secondary)
            }
            Text("Переданные поисковые строки; ответ на Mac.")
                .font(.caption2).foregroundStyle(.secondary)
        } label: {
            Label("Точные поисковые запросы", systemImage: "globe").font(.caption.weight(.medium))
        }.accessibilityIdentifier("webAutoTransport")
    }
}
