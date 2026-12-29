import Foundation

/// An isolated, opt-in call name. Neither a substring in a sentence nor a
/// model-generated command is a wake event. The recognized text never leaves
/// the Speech callback on the wake path, even transiently as a UI draft.
enum WakePhrase {
    static func matches(_ transcription: String?) -> Bool {
        guard let transcription, transcription.utf8.count <= 80 else { return false }
        let ignoredAtEdges = CharacterSet.whitespacesAndNewlines.union(.punctuationCharacters)
        let word = transcription.trimmingCharacters(in: ignoredAtEdges).lowercased()
        return word == "донет" || word == "donet"
    }

    enum Decision: Equatable { case ignore, activate, end, fail }

    /// Invalid, failed or superseded recognitions cannot open a panel. A
    /// partial recognition of the isolated name is enough to activate once.
    static func decision(active: Bool, matched: Bool, isFinal: Bool, failed: Bool) -> Decision {
        guard active else { return .ignore }
        if failed { return .fail }
        if matched { return .activate }
        return isFinal ? .end : .ignore
    }
}
