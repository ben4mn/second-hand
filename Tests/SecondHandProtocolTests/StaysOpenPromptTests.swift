import CryptoKit
import Foundation
import SecondHandCore
import Testing
@testable import SecondHandProtocol

// The actor's prompt for a session that stays open after `done` (`staysOpen`). Off, the
// prompt is byte for byte the one every run had before the option existed, so a cached
// prefix stays valid.

private func sha256(_ s: String) -> String {
    SHA256.hash(data: Data(s.utf8)).map { String(format: "%02x", $0) }.joined()
}

/// The prompt's bytes before the option existed, for each coordinate space and `done` rule.
private let before: [(CoordinateSpace, Bool, String, Int)] = [
    (.pixels, false, "b6323ac581f62da79bb8e4c078fb58cc3ac83e40305c65e0b916d0dd80148444", 4973),
    (.pixels, true, "58e12812647e217573331275cbca529499a50b1378f33c24021cc9c255210cfb", 4953),
    (.norm1000, false, "ccfba371375919455e733a3cdfc2305111999ac47e803e389738b670c06e385d", 5039),
    (.norm1000, true, "bdc14d29b0c63f088857be99f8f90f030c900732d8cb5c551889b124cf8e381e", 5019),
]

@Test func withTheOptionOffThePromptIsByteIdentical() throws {
    for (space, doneUnseen, hash, count) in before {
        // `requestCanApprove` off too: the prompt as it was before either option existed.
        let prompt = try ActionLanguagePrompt.render(coordinateSpace: space, doneUnseen: doneUnseen, requestCanApprove: false)
        #expect(prompt.utf8.count == count, "\(space) doneUnseen \(doneUnseen)")
        #expect(sha256(prompt) == hash, "\(space) doneUnseen \(doneUnseen)")
        #expect(!prompt.contains("{{"), "no placeholder is left")
        #expect(try ActionLanguagePrompt.render(coordinateSpace: space, doneUnseen: doneUnseen, staysOpen: false, requestCanApprove: false) == prompt)
    }
}

@Test func withTheOptionOnThePromptSaysTheSessionStaysOpen() throws {
    for (space, doneUnseen, _, _) in before {
        let off = try ActionLanguagePrompt.render(coordinateSpace: space, doneUnseen: doneUnseen)
        let on = try ActionLanguagePrompt.render(coordinateSpace: space, doneUnseen: doneUnseen, staysOpen: true)
        #expect(!on.contains("{{"))
        // Only added at the end: everything before it, the cached prefix, is the same.
        #expect(on.hasPrefix(String(off.dropLast())), "\(space)")
        let flat = on.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        #expect(flat.contains("The session stays open after `done`"))
        #expect(flat.contains("a new `User:` line with a new picture"))
        #expect(flat.contains("Earlier requests are finished unless the user says otherwise"))
        #expect(flat.contains("the microphone can also hear other people or a video"))
        #expect(flat.contains("write `done \"Nothing to do.\"` and nothing else"))
        #expect(flat.contains("Keep the `done` summary to one short sentence."))
        #expect(on.hasSuffix(".\n"), "the file's last line ends as before")
    }
}
