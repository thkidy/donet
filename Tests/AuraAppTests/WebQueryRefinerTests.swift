import AppKit
import Foundation
import Testing
@testable import AuraApp

@MainActor struct WebQueryRefinerTests {
    @Test func lexicalPreparationPreservesQuestionSubjectAndOriginal() {
        for (raw, search) in [
            ("напиши историю железнодорожной промышленности", "история железнодорожной промышленности"),
            ("Расскажи историю автомобильной промышленности", "история автомобильной промышленности"),
            ("найди историю железных дорог", "история железных дорог"),
            ("найди в интернете историю железных дорог", "история железных дорог"),
            ("найди в интернете информацию о планетах", "планетах"),
            ("Что такое Swift", "Что такое Swift"),
            ("Почему происходит лунное затмение?", "Почему происходит лунное затмение?"),
            ("расскажи про железные дороги", "расскажи про железные дороги"),
            ("найди в интернете «точное название»", "«точное название»"),
        ] {
            let proposal = WebQueryRefinement.refine(raw, candidates: { _ in nil })
            #expect(proposal.original == raw)
            #expect(proposal.searchQuery == search && proposal.primaryQuery == search)
            #expect(proposal.suggestedQuery == nil)
            #expect((proposal.note != nil) == (raw != search))
        }
    }

    @Test func oneEditIsLimitedToInsertionDeletionSwapOrSubstitution() {
        for (a, b) in [
            ("жлезнодорожной","железнодорожной"), ("автомобльной","автомобильной"),
            ("электровзозной","электровозной"), ("abc","acb"), ("abc","axc"),
            ("abcd","abc"), ("abc","abcd")
        ] { #expect(WebQueryRefinement.oneEdit(a, b)) }
        #expect(!WebQueryRefinement.oneEdit("одно", "одно"))
        #expect(!WebQueryRefinement.oneEdit("abc", "cab"))
        #expect(!WebQueryRefinement.oneEdit("абв", "дгв"))
        #expect(!WebQueryRefinement.oneEdit("а", "ввв"))
    }

    @Test func uniqueCorrectionRequiresOneEditAndSameInflectionOnly() {
        let raw = "напиши историю жлезнодорожной промышленности"
        let proposal = WebQueryRefinement.refine(raw) {
            $0 == "жлезнодорожной" ? ["железнодорожный", "железнодорожной", "железнодорожном"] : nil
        }
        #expect(proposal.original == raw)
        #expect(proposal.searchQuery == "история жлезнодорожной промышленности")
        #expect(proposal.suggestedQuery == "история железнодорожной промышленности")
        #expect(proposal.primaryQuery == "история железнодорожной промышленности")
        #expect(proposal.note != nil)
        let ambiguous = WebQueryRefinement.refine("история промышлнности") {
            $0 == "промышлнности" ? ["промышленности", "промышлянности"] : nil
        }
        #expect(ambiguous.suggestedQuery == nil)
        let twice = WebQueryRefinement.refine("история автомобльной промышлнности") {
            switch $0 {
            case "автомобльной": ["автомобильной"]
            case "промышлнности": ["промышленности"]
            default: nil
            }
        }
        #expect(twice.suggestedQuery == nil)
    }

    @Test func quotedNamesCodeUrlsAndProtectedWordsAreNeverSpellEdited() {
        for raw in [
            "история «автомобльной» промышленности", "история \"автомобльной\" промышленности",
            "история Ижевской промышлнности", "история промышленности Swift",
            "история промышленности 2026", "история промышлнности https://example.org/",
            "история промышлнности /Users/example/sample", "история промышлнности C++",
            "история промышлнности `code`", "автомобльной", "история промышленности\nстрока"
        ] {
            var calls = 0
            let proposal = WebQueryRefinement.refine(raw) { _ in calls += 1; return ["промышленности"] }
            #expect(proposal.suggestedQuery == nil)
            #expect(proposal.primaryQuery == proposal.searchQuery)
            #expect(calls == 0)
        }
    }

    @Test func realInstalledRussianDictionaryRefinesNeutralTyposOrFailsQuietly() {
        let supported = NSSpellChecker.shared.availableLanguages.contains { ["ru","ru_RU","ru-RU"].contains($0) }
        for (raw, wanted) in [
            ("напиши историю жлезнодорожной промышленности", "история железнодорожной промышленности"),
            ("расскажи историю автомобльной промышленности", "история автомобильной промышленности")
        ] {
            let proposal = WebQueryRefinement.refine(raw)
            #expect(proposal.original == raw)
            if supported {
                #expect(proposal.primaryQuery == wanted)
                #expect(proposal.suggestedQuery == wanted)
            } else {
                #expect(proposal.suggestedQuery == nil)
            }
        }
        let regular = WebQueryRefinement.refine("найди историю железных дорог")
        #expect(regular.suggestedQuery == nil && regular.primaryQuery == "история железных дорог")
    }
}
