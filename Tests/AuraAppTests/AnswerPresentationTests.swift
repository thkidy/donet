import Foundation
import SwiftUI
import Testing
import AuraAI
@testable import AuraApp

struct AnswerPresentationTests {
    @Test func completedAnswerStylesProseWithoutChangingSource() throws {
        let raw = "# Заголовок\n\n- **важно** и `print(1)`\n2. Ответ [1]"
        let value = try #require(AnswerPresentation.styled(raw))
        #expect(String(value.characters) == "Заголовок\n\n• важно и print(1)\n2. Ответ [1]")
        #expect(value.runs.contains { $0.inlinePresentationIntent == .stronglyEmphasized })
        #expect(raw.contains("**важно**"))
    }
    @Test func fencedCodePreservesWhitespaceAndTreatsEverythingAsLiteral() throws {
        let value = try #require(AnswerPresentation.styled("**Код**\n```swift\n# not a title\n    let s = \"**literal**\"\n\n    print(s)\n```\nГотово"))
        #expect(String(value.characters) == "Код\n# not a title\n    let s = \"**literal**\"\n\n    print(s)\nГотово")
        #expect(AnswerPresentation.styled("**intro**\n```swift\nunclosed") == nil)
    }
    @Test func neverLoadsOrEnablesModelSuppliedLinksAndHTML() throws {
        let source = "**Внимание**\n[имя](file:///tmp/example) ![изображение](https://example.test/a) <img src='https://example.test/b'> <javascript:void(0)>"
        let value = try #require(AnswerPresentation.styled(source))
        #expect(String(value.characters) == source.replacingOccurrences(of: "**", with: ""))
        #expect(value.runs.allSatisfy { $0.link == nil })
    }
    @Test func unicodePlainOversizeAndExcessiveRunsStaySelectableAsOriginalText() throws {
        #expect(AnswerPresentation.styled("Русский 🦊 👨🏽‍💻, 42 + 1 = 43") == nil)
        #expect(String(try #require(AnswerPresentation.styled("**ёж** и `👨🏽‍💻`")).characters) == "ёж и 👨🏽‍💻")
        #expect(AnswerPresentation.styled("**x**" + String(repeating: "я", count: AnswerPresentation.maxBytes)) == nil)
        #expect(AnswerPresentation.styled(String(repeating: "**x**\n", count: AnswerPresentation.maxLines + 1)) == nil)
        #expect(AnswerPresentation.styled(String(repeating: "**x** ", count: 513)) == nil)
        #expect(AnswerPresentation.styled(#"\**literal**"#) == nil)
    }
    @Test func localAndCredentialChecksHaveIndependentIdentities() throws {
        var settings = AISettings()
        let rev = UUID()
        let baseline = ModelCheckID(files: ReasoningProbeKey(settings), revision: rev)
        let original = try #require(CredentialAddress(settings))
        settings.temperature = 1.4; settings.maxOutputTokens = 3072; settings.dailyLimit = 3
        settings.model = "another-model"; settings.mode = .local
        #expect(baseline == ModelCheckID(files: ReasoningProbeKey(settings), revision: rev))
        #expect(CredentialAddress(settings) == original)
        settings.mlxModelPath = "/synthetic/other"
        #expect(baseline != ModelCheckID(files: ReasoningProbeKey(settings), revision: rev))
        #expect(CredentialAddress(settings) == original)
        settings.provider = .compatible; settings.endpoint = "https://example.test/v1/chat/completions"
        let first = try #require(CredentialAddress(settings))
        #expect(first != original)
        settings.endpoint = "https://example.test/other"
        #expect(CredentialAddress(settings) != first)
        settings.endpoint = "not-https"
        #expect(CredentialAddress(settings) == nil)
    }
}
