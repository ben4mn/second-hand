import CoreGraphics
import Foundation
import SecondHandCore
import SecondHandProtocol
import Synchronization
import Testing
@testable import SecondHandAgent

// Review 22 Dec: after `open-app "X"` the working app became X only at the next keyboard
// command, so a click later in the same turn was judged by the near-miss guard against the
// app in front before. Now the opened app is the working app for that click too.

private let calculatorPID: Int32 = 30
private let textEditPID: Int32 = 41
/// Side by side, in screen points: TextEdit on the left, Calculator just right of it.
private let textEditWindow = CGRect(x: 100, y: 100, width: 300, height: 400)
private let calculatorWindow = CGRect(x: 402, y: 100, width: 300, height: 400)

/// Calculator in front until `open-app "TextEdit"` brings TextEdit forward with its document focused.
private final class TwoApps: TargetIdentifying, AppLauncher, @unchecked Sendable {
    private let front = Mutex<Int32>(calculatorPID)
    let textEdit = LaunchableApp(name: "TextEdit", bundleID: "com.apple.TextEdit", path: "/System/Applications/TextEdit.app", isRunning: true)

    private func app(_ pid: Int32) -> (name: String, bundle: String) {
        pid == textEditPID ? ("TextEdit", "com.apple.TextEdit") : ("Calculator", "com.apple.calculator")
    }

    func identity(at point: CGPoint?) async -> TargetIdentity? {
        let f = front.withLock { $0 }
        let owner: Int32
        if let point {
            if textEditWindow.contains(point) { owner = textEditPID } else if calculatorWindow.contains(point) { owner = calculatorPID } else { return nil }
        } else {
            owner = f
        }
        let a = app(owner)
        return TargetIdentity(pid: owner, frontmostPID: f, element: TargetToken("\(owner)-\(point == nil ? "focus" : "under")"),
                              window: TargetToken("\(owner)-window"), appName: a.name, roleDescription: owner == textEditPID ? "text area" : "group",
                              bundleID: a.bundle, role: owner == textEditPID ? "AXTextArea" : "AXGroup", takesText: owner == textEditPID)
    }

    func appFacts(pid: Int32) async -> AppFacts? {
        switch pid {
        case calculatorPID: AppFacts(name: "Calculator", isRegular: true, focusedWindowFrame: calculatorWindow)
        case textEditPID: AppFacts(name: "TextEdit", isRegular: true, focusedWindowFrame: textEditWindow)
        default: nil
        }
    }

    func apps(named name: String) async -> [LaunchableApp] { name.caseInsensitiveCompare("TextEdit") == .orderedSame ? [textEdit] : [] }
    func open(_ app: LaunchableApp) async -> Bool {
        front.withLock { $0 = textEditPID }
        return true
    }
    func isInFront(_ app: LaunchableApp) async -> Bool { front.withLock { $0 } == textEditPID && app.bundleID == "com.apple.TextEdit" }
}

@Suite(.serialized)
struct OpenAppClickTests {
    /// A click inside the opened app, a few points from the old app's window, runs.
    @Test(.timeLimit(.minutes(1)))
    func aClickInsideTheOpenedAppRuns() async throws {
        let desk = TwoApps()
        let rig = Rig(turns: [VM.turn(["open-app \"TextEdit\"", "click 395,300"]), VM.turn(["done \"ok\""])], targets: desk, launcher: desk)
        #expect(await rig.loop.run(task: "x") == .done(summary: "ok", verified: nil))
        #expect(await rig.hands.records.map(\.command.command) == [.click(at: ActionPoint(395, 300), button: .left, count: 1)])
        #expect(await rig.actor.sent[1].receipts.map(\.outcome) == [.ok, .ok])
    }

    /// A click just outside the opened app's window, on the old app, is a near miss.
    @Test(.timeLimit(.minutes(1)))
    func aClickJustOutsideTheOpenedAppOnTheOldAppIsHeldBack() async throws {
        let desk = TwoApps()
        let rig = Rig(turns: [VM.turn(["open-app \"TextEdit\"", "click 405,300"]), VM.turn(["done \"ok\""])], targets: desk, launcher: desk)
        #expect(await rig.loop.run(task: "x") == .done(summary: "ok", verified: nil))
        #expect(await rig.hands.records.isEmpty)
        #expect(await rig.actor.sent[1].receipts.map(\.modelText)
            == ["#1 ok", "#2 not run: that point is just outside TextEdit's window, on Calculator; aim inside the window, or use open-app to switch apps."])
    }
}
