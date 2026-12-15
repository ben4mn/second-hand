import Testing
import SecondHandCore
@testable import SecondHandProtocol

@Test func actionLineKeepsFrame() {
    let line = ActionLine(frame: FrameID(7), raw: "click 10 20")
    #expect(line.frame == FrameID(7))
    #expect(!ActionLanguage.version.isEmpty)
}
