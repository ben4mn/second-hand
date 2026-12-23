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

/// The prompt a run has by default, for each coordinate space and `done` rule: `before` with
/// the one sentence of `requestCanApprove` (`ActionLanguagePrompt.askedForRule`, 158 bytes) after
/// the `confirm` rule. Both phase 10 additions are in it: that sentence and the one about `done`
/// right after `open-app`.
private let byDefault: [(CoordinateSpace, Bool, String, Int)] = [
    (.pixels, false, "5971963b9d0e086e4af7e5bfd4863db38abd00af192acba44f1fb8c3b475a128", 5283),
    (.pixels, true, "e3da162a39f725e53ecfca30f9497bf1e2978e110c327e21992d848ef6dd5c93", 5263),
    (.norm1000, false, "40df9d013550d4640aaf14f317bc902cf5b3fb1521388fd66d767412e0fc04bd", 5349),
    (.norm1000, true, "180ee269b95635b0ea35e8bf3f35db8a263dffa9d2d8911e3e5f38fa7bcdf385", 5329),
]

@Test func byDefaultThePromptHasBothAdditionsAndNothingElse() throws {
    let sentence = ActionLanguagePrompt.askedForRule
    for (on, off) in zip(byDefault, before) {
        let (space, doneUnseen, hash, count) = on
        let prompt = try ActionLanguagePrompt.render(coordinateSpace: space, doneUnseen: doneUnseen)
        #expect(prompt.utf8.count == count, "\(space) doneUnseen \(doneUnseen)")
        #expect(sha256(prompt) == hash, "\(space) doneUnseen \(doneUnseen)")
        let added: Int = count - off.3
        #expect(added == sentence.utf8.count, "only the one sentence")
        let withoutIt = try ActionLanguagePrompt.render(coordinateSpace: space, doneUnseen: doneUnseen, requestCanApprove: false)
        let removed: String = prompt.replacingOccurrences(of: sentence, with: "")
        #expect(removed == withoutIt, "\(space) doneUnseen \(doneUnseen)")
        let flat = prompt.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        #expect(flat.contains("write `done` right after `open-app`, in the same reply"))
        #expect(flat.contains("Do not write `confirm` for a step the user's request asked for in plain words"))
    }
}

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
