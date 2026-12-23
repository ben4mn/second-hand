import Foundation
import SecondHandCore
import Testing
@testable import SecondHandProtocol

// The actor's prompt and a request that asked in plain words (`requestCanApprove`).

@Test(arguments: [CoordinateSpace.pixels, .norm1000])
func thePromptTellsTheModelNotToConfirmWhatTheRequestAskedFor(_ space: CoordinateSpace) throws {
    let flat = { (s: String) in s.split(whereSeparator: \.isWhitespace).joined(separator: " ") }
    let on = try ActionLanguagePrompt.render(coordinateSpace: space)
    let off = try ActionLanguagePrompt.render(coordinateSpace: space, requestCanApprove: false)
    let sentence = flat(ActionLanguagePrompt.askedForRule)
    #expect(flat(on).contains(sentence), "on by default")
    #expect(!flat(off).contains("Do not write `confirm`"))
    #expect(try ActionLanguagePrompt.render(coordinateSpace: space, requestCanApprove: true) == on)
    // One sentence, right after the rule it qualifies.
    #expect(sentence.filter { $0 == "." }.count == 1, "\(sentence)")
    let afterTheRule: String = "or account settings. " + sentence
    #expect(flat(on).contains(afterTheRule))
    #expect(!on.contains("{{") && !off.contains("{{"))
}
