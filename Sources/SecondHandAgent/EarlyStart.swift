import Foundation

// Starting while the user talks (docs/agent-loop.md, "Starting while the user talks"): the
// rules that read the words of an utterance still in progress. Pure; nothing here logs the
// words or any part of them.

/// What the loop may start before an utterance ends.
public enum EarlyStart {
    /// The names to look up for the app the words so far begin with, when that app may be
    /// opened now: the first clause is a complete quick `open-app` request (`QuickRequests`),
    /// and either a joiner ("and", "then", "and then") with at least one more word follows it,
    /// or the words are a stable draft (the user paused). Nil otherwise: no other kind of step
    /// (a key, a scroll, a click, typing) ever runs on a partial sentence.
    public static func openClause(_ words: String, stable: Bool) -> [String]? {
        let tokens = QuickRequests.normalize(words).split(separator: " ").map(String.init)
        guard !tokens.isEmpty else { return nil }
        var clause = tokens
        var more = false
        if let j = tokens.indices.first(where: { $0 > 0 && joiners.contains(bare(tokens[$0])) }) {
            clause = Array(tokens[..<j])
            var rest = j + 1
            if bare(tokens[j]) == "and", rest < tokens.count, bare(tokens[rest]) == "then" { rest += 1 }
            more = tokens[min(rest, tokens.count)...].contains { $0.contains { $0.isLetter || $0.isNumber } }
        }
        guard more || stable else { return nil }
        guard case .openApp(let names)? = QuickRequests.step(QuickRequests.normalize(clause.joined(separator: " "))) else { return nil }
        return names
    }

    /// True when the words so far begin with a verb that opens an app ("open", "switch to",
    /// ...): worth getting a session ready while the user says the name.
    public static func mayOpenApp(_ words: String) -> Bool {
        let s = QuickRequests.normalize(words)
        return QuickRequests.openVerbs.contains { s == $0 || s.hasPrefix($0 + " ") }
    }

    /// Text for comparing a draft with the final words: lower case, single spaces, and no
    /// punctuation except a mark between two letters or digits ("3.5", "e-mail", "Slack's"),
    /// so a comma or a full stop the recognizer added later changes nothing, and a number or a
    /// word that changed does.
    public static func normalized(_ text: String) -> String {
        let chars = Array(text.lowercased())
        var out = ""
        for (i, c) in chars.enumerated() {
            if c.isPunctuation {
                let inside = i > 0 && i + 1 < chars.count && isWordChar(chars[i - 1]) && isWordChar(chars[i + 1])
                out.append(inside ? c : " ")
            } else {
                out.append(c)
            }
        }
        return out.split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }

    /// The model's note when the request it gets began with an app the loop opened while the
    /// user was still speaking. `done`: what that step did ("Opened Slack.", "Slack was already
    /// in front.").
    public static func openedNote(_ done: String) -> String {
        "While the user was still speaking, Second Hand ran the start of this request itself, without asking you: \(done) "
            + "Do not open that app again. Look at the picture and do the rest of the request."
    }

    static let joiners: Set<String> = ["and", "then"]

    private static func bare(_ word: String) -> String { word.trimmingCharacters(in: CharacterSet(charactersIn: ",")) }

    private static func isWordChar(_ c: Character) -> Bool { c.isLetter || c.isNumber }
}
