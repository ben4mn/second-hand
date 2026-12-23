import CoreGraphics
import Foundation
import SecondHandCore
import SecondHandProtocol
import SecondHandSafety
import Synchronization
import Testing
@testable import SecondHandAgent

// Typing right after a click (docs/agent-loop.md, "See before you type", rule C): on a web page
// the keyboard focus lands on the clicked text area a moment after the click, and until then it
// is on the page (an ancestor of the text area). Typing must wait for it.

private let pid: Int32 = 77
private let messageFrame = CGRect(x: 300, y: 500, width: 400, height: 80)
private let sendFrame = CGRect(x: 720, y: 600, width: 80, height: 30)

/// A web page in a browser: the page has the focus until `delayMs` after a click on the Message
/// text area, then the text area has it (never, with `delayMs` nil).
private final class LatePage: TargetIdentifying, ElementSource, @unchecked Sendable {
    private let state = Mutex<(clickedAt: UInt64?, typedInto: [String])>((nil, []))
    let delayMs: Int?
    let clock: VirtualClock

    init(delayMs: Int?, clock: VirtualClock) {
        self.delayMs = delayMs
        self.clock = clock
    }

    /// Where each typed piece went: "area" (the text area) or "page".
    var typedInto: [String] { state.withLock { $0.typedInto } }

    func clicked() { state.withLock { $0.clickedAt = clock.now().nanoseconds } }

    func typed() {
        let area = focusIsOnArea
        state.withLock { $0.typedInto.append(area ? "area" : "page") }
    }

    private var focusIsOnArea: Bool {
        guard let delayMs, let at = state.withLock({ $0.clickedAt }) else { return false }
        return clock.now().nanoseconds >= at &+ UInt64(delayMs) * 1_000_000
    }

    private var area: TargetIdentity {
        TargetIdentity(pid: pid, frontmostPID: pid, element: TargetToken("area"), window: TargetToken("w"), appName: "Safari",
                       roleDescription: "text area", title: "Message", bundleID: "com.apple.Safari", role: "AXTextArea", frame: messageFrame,
                       takesText: true)
    }

    private var page: TargetIdentity {
        TargetIdentity(pid: pid, frontmostPID: pid, element: TargetToken("page"), window: TargetToken("w"), appName: "Safari",
                       roleDescription: "HTML content", bundleID: "com.apple.Safari", role: "AXWebArea",
                       frame: CGRect(x: 0, y: 0, width: 1440, height: 900), takesText: false)
    }

    func identity(at point: CGPoint?) async -> TargetIdentity? {
        guard let point else { return focusIsOnArea ? area : page }
        return messageFrame.contains(point) ? area : page
    }

    func related(_ a: TargetToken, _ b: TargetToken) async -> Bool? {
        let pair = Set([a, b])
        return pair == Set([TargetToken("area"), TargetToken("page")]) ? true : (a == b)
    }

    func appFacts(pid: Int32) async -> AppFacts? { AppFacts(name: "Safari", isRegular: true, focusedWindowFrame: CGRect(x: 0, y: 0, width: 1440, height: 900)) }

    func snapshot(budgetMs: Int, maxElements: Int) async -> ElementSnapshot? {
        ElementSnapshot(serial: 1, pid: pid, appName: "Safari", windowTitle: "Chat", elements: [
            ScreenElement(id: ElementID(1), role: .field, label: "Message", frame: messageFrame),
            ScreenElement(id: ElementID(2), role: .button, label: "Send", frame: sendFrame),
        ])
    }

    func locate(_ id: ElementID, in snapshot: ElementSnapshot) async -> Result<CGRect, ElementMiss> {
        snapshot.element(id).map { .success($0.frame) } ?? .failure(.notListed)
    }
}

@Suite(.serialized)
struct ClickFocusRaceTests {
    private func wire(_ r: Rig, _ page: LatePage) async {
        await r.hands.setOnExecute { c in
            switch c.command {
            case .click: page.clicked()
            case .type, .typeDelta: if !c.textAlreadyStreamed { page.typed() }
            default: break
            }
        }
    }

    @Test(.timeLimit(.minutes(1)), arguments: [100, 400])
    func aQuickChainWaitsForTheFocusToLandAfterItsClick(_ delayMs: Int) async {
        let (r, page) = makeRig([], delayMs: delayMs, quick: true)
        await wire(r, page)
        let outcome = await r.loop.run(task: "click message and type hello world and click the send button")
        #expect(outcome == .done(summary: "Clicked Message. Typed 11 characters. Clicked Send.", verified: nil), "\(delayMs) ms")
        #expect(await r.actor.sent.isEmpty, "\(delayMs) ms: no model call")
        #expect(page.typedInto == ["area"], "\(delayMs) ms: typed into the text area, once")
    }

    @Test(.timeLimit(.minutes(1)), arguments: [100, 400])
    func theModelsClickThenTypeTypesTheWholeTextOnce(_ delayMs: Int) async throws {
        let (r, page) = makeRig([VM.turn(["click \"Message\"", "type \"hello world\""]), VM.turn(["done \"typed\""])], delayMs: delayMs, quick: false)
        await wire(r, page)
        #expect(await r.loop.run(task: "write hello world in the message box") == .done(summary: "typed", verified: nil))
        #expect(!page.typedInto.isEmpty)
        #expect(page.typedInto.allSatisfy { $0 == "area" }, "\(delayMs) ms: every piece went to the text area: \(page.typedInto)")
        // What was posted: the streamed pieces (a closing `type` for text already streamed posts nothing).
        let typed = await r.hands.records.filter { !$0.command.textAlreadyStreamed }.compactMap { rec -> String? in
            switch rec.command.command {
            case .type(let t), .typeDelta(let t): t
            default: nil
            }
        }.joined()
        #expect(typed == "hello world", "\(delayMs) ms: the whole text, once")
        let next = try #require(await r.actor.sent.last)
        #expect(next.receipts.allSatisfy { $0.outcome == .ok }, "\(next.receipts.map(\.modelText))")
    }

    @Test(.timeLimit(.minutes(1)))
    func aFocusThatNeverArrivesHandsTheQuickChainOver() async {
        let (r, page) = makeRig([VM.turn(["done \"ok\""])], delayMs: nil, quick: true)
        await wire(r, page)
        let start = r.clock.now()
        #expect(await r.loop.run(task: "click message and type hello world") == .done(summary: "ok", verified: nil))
        #expect(page.typedInto.isEmpty, "nothing typed into the page")
        #expect(await r.actor.sent.count == 1, "the model takes it")
        let waited: Double = r.clock.now().seconds(since: start) * 1000
        #expect(waited >= Double(AgentSettings().clickTypingFocusWaitMs), "it waited the whole cap")
    }

    @Test(.timeLimit(.minutes(1)))
    func aFocusThatNeverArrivesLetsTheModelsTypingRunAsBefore() async {
        let (r, page) = makeRig([VM.turn(["click \"Message\"", "type \"hello\""]), VM.turn(["done \"typed\""])], delayMs: nil, quick: false)
        await wire(r, page)
        #expect(await r.loop.run(task: "write hello in the message box") == .done(summary: "typed", verified: nil))
        #expect(page.typedInto.allSatisfy { $0 == "page" }, "after the cap it types where the focus is, as before")
    }
}

/// A rig on the late page, with the page reading the rig's own clock.
private func makeRig(_ turns: [[VirtualModel.Step]], delayMs: Int?, quick: Bool) -> (Rig, LatePage) {
    var s = AgentSettings.testing
    s.quickRequests = quick
    let box = PageBox()
    let r = Rig(turns: turns, settings: s, context: ActionContext(frontmostBundleID: "com.apple.Safari"), targets: box, elements: box,
                configure: { clock, _ in box.page = LatePage(delayMs: delayMs, clock: clock) })
    return (r, box.page!)
}

/// Forwards to the page made once the rig's clock exists.
private final class PageBox: TargetIdentifying, ElementSource, @unchecked Sendable {
    var page: LatePage?
    func identity(at point: CGPoint?) async -> TargetIdentity? { await page?.identity(at: point) }
    func related(_ a: TargetToken, _ b: TargetToken) async -> Bool? { await page?.related(a, b) }
    func appFacts(pid: Int32) async -> AppFacts? { await page?.appFacts(pid: pid) }
    func snapshot(budgetMs: Int, maxElements: Int) async -> ElementSnapshot? { await page?.snapshot(budgetMs: budgetMs, maxElements: maxElements) }
    func locate(_ id: ElementID, in snapshot: ElementSnapshot) async -> Result<CGRect, ElementMiss> {
        await page?.locate(id, in: snapshot) ?? .failure(.notListed)
    }
}
