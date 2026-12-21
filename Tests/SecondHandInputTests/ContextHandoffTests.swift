import CoreGraphics
import Testing
import SecondHandCore
@testable import SecondHandInput

/// The agent looks up the element under a command's target for its safety review, and
/// Hands' gate looks again right before it posts. With a handoff the gate reuses the
/// agent's lookup, but only while it is certainly current.
@Suite struct ContextHandoffTests {
    private let terminal = ActionContext(frontmostBundleID: "com.apple.Terminal", targetAXRole: "AXTextArea")
    private let click = Command.click(at: ActionPoint(40, 50), button: .left, count: 1)
    private let target = CGPoint(x: 40, y: 50)

    private func rig(_ lookups: FakeContextProvider) -> Rig {
        Rig(gate: { _, ctx in ctx.frontmostBundleID == "com.apple.Terminal" ? .block(reason: "protected app") : .allow },
            context: lookups, handoff: { ContextHandoff(provider: lookups, clock: $0) })
    }

    @Test func theGateReusesTheAgentsLookupForTheSameCommand() async throws {
        let lookups = FakeContextProvider(terminal)
        let rig = rig(lookups)
        let handoff = try #require(rig.handoff)
        #expect(await handoff.agentProvider.context(at: target) == terminal) // the agent's safety review
        let r = await rig.run(click)
        #expect(lookups.points == [target], "one lookup for the command, not two")
        #expect(r.outcome == .blocked(reason: "protected app"), "the gate still acts on what the lookup found")
        #expect(rig.events.isEmpty)
    }

    @Test func eachLookupServesOneGateCheck() async throws {
        let lookups = FakeContextProvider()
        let rig = rig(lookups)
        _ = await rig.handoff?.agentProvider.context(at: target)
        await rig.run(click)
        await rig.run(click, seq: 2)
        #expect(lookups.points == [target, target], "the second command looks up afresh")
    }

    @Test func anotherPointIsLookedUpAfresh() async throws {
        let lookups = FakeContextProvider()
        let rig = rig(lookups)
        _ = await rig.handoff?.agentProvider.context(at: CGPoint(x: 1, y: 1))
        await rig.run(click)
        #expect(lookups.points == [CGPoint(x: 1, y: 1), target])
    }

    @Test func anOldLookupIsNotReused() async throws {
        let lookups = FakeContextProvider()
        let rig = rig(lookups)
        let handoff = try #require(rig.handoff)
        _ = await handoff.agentProvider.context(at: target)
        rig.clock.advance(Double(handoff.maxAgeMs + 1) / 1000) // a role call or the user's answer took this long
        await rig.run(click)
        #expect(lookups.points == [target, target])
    }

    @Test func userInputAfterTheLookupForcesAFreshOne() async throws {
        let lookups = FakeContextProvider()
        let rig = rig(lookups)
        _ = await rig.handoff?.agentProvider.context(at: target)
        rig.arbiter.observe(rig.user(.mouseMoved, at: CGPoint(x: 400, y: 300))) // the user may have switched apps
        await rig.run(click)
        #expect(lookups.points == [target, target])
    }

    /// Review finding: `key tab` then `type`: the agent's lookup for the typing starts a
    /// millisecond after the Tab, before the app has moved focus to a password field. The
    /// gate must look for itself.
    @Test func theAgentsOwnInputJustBeforeTheLookupForcesAFreshOne() async throws {
        let lookups = FakeContextProvider()
        let rig = rig(lookups)
        let handoff = try #require(rig.handoff)
        await rig.run(.key([KeyChord([], .named(.tab))]))
        rig.clock.advance(0.001)
        _ = await handoff.agentProvider.context(at: nil)
        await rig.run(.typeDelta("hunter2"), seq: 2)
        #expect(lookups.points.count == 3, "the key's own gate check, the agent's lookup, then the gate's own")
    }

    @Test func theAgentsInputAfterTheLookupBeganForcesAFreshOne() async throws {
        let lookups = FakeContextProvider()
        let rig = rig(lookups)
        let handoff = try #require(rig.handoff)
        await rig.run(.hold(.key(.named(.shift))))
        rig.clock.advance(2)
        _ = await handoff.agentProvider.context(at: target)
        await rig.executor.releaseAll() // the agent lets go of shift after the lookup began
        await rig.run(click, seq: 2)
        #expect(lookups.points.count == 3, "the hold's check, the agent's lookup, then the click's own")
    }

    @Test func aLookupAfterASecondWithoutInputIsReused() async throws {
        let lookups = FakeContextProvider()
        let rig = rig(lookups)
        let handoff = try #require(rig.handoff)
        await rig.run(.key([KeyChord([], .named(.tab))]))
        rig.clock.advance(Double(handoff.agentQuietMs) / 1000 + 0.001)
        _ = await handoff.agentProvider.context(at: target)
        await rig.run(click, seq: 2)
        #expect(lookups.points.count == 2, "the key's check and the agent's lookup, reused by the click's gate")
    }

    @Test func withoutAHandoffTheGateAlwaysLooksUp() async {
        let lookups = FakeContextProvider()
        let rig = Rig(gate: { _, _ in .allow }, context: lookups)
        _ = await lookups.context(at: target) // someone else's lookup is never borrowed
        await rig.run(click)
        #expect(lookups.points == [target, target])
    }

    @Test func theArbiterKnowsWhenTheUserLastActed() {
        let rig = Rig()
        #expect(rig.arbiter.lastUserInputAt == nil)
        let tagged = TapEvent(kind: .mouseMoved, location: CGPoint(x: 9, y: 9), userData: EventTag.value, at: rig.clock.now())
        rig.arbiter.observe(tagged)
        #expect(rig.arbiter.lastUserInputAt == nil, "our own events are not the user")
        rig.clock.advance(0.5)
        let e = rig.user(.keyUp, key: 3)
        rig.arbiter.observe(e)
        #expect(rig.arbiter.lastUserInputAt == e.at, "key and button ups count too")
    }
}
