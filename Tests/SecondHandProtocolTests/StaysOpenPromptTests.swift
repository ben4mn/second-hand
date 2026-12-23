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

/// The prompt's bytes with the option off, for each coordinate space and `done` rule: as
/// before the option existed, plus (22 Dec) the one sentence that `done` may follow
/// `open-app` in the same reply (152 bytes in each).
private let before: [(CoordinateSpace, Bool, String, Int)] = [
    (.pixels, false, "3463bb8749b10509196aef6bb713b56566a19806194af696e049bcfcaad665f4", 5125),
    (.pixels, true, "df343aeceaa6dbe80a4d1bc164ba353f0a9bfef6a3378b1f0aad72947d43e70a", 5105),
    (.norm1000, false, "154e6022d7acb6288cc0392923a715e9c8758a975f9e64385fff3eca0855fb34", 5191),
    (.norm1000, true, "50e3aac8ef704aa3f76b0fd0660f15063431d400f571f880e8d9310513cfb6e4", 5171),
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
