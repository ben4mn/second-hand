import CoreGraphics
import Foundation
import SecondHandCore
import SecondHandProtocol

// Where input would go, by identity, for the last-moment check of a command that waited
// for the user (docs/agent-loop.md, "Answers and the user's input").

/// An opaque handle on one Accessibility element. Two tokens are equal only for the same
/// element (the runtime wraps the element itself, compared with `CFEqual`), never because
/// two elements have the same text.
public struct TargetToken: Hashable, @unchecked Sendable {
    private let base: AnyHashable
    public init<H: Hashable>(_ base: H) { self.base = AnyHashable(base) }
    /// The wrapped value, if it is a `T` (the runtime gets its elements back).
    public func value<T>(as: T.Type) -> T? { base.base as? T }
}

/// What input at a point, or keyboard input, would reach now.
public struct TargetIdentity: Hashable, Sendable {
    /// The app (process id) the element belongs to.
    public var pid: Int32?
    /// The app in front.
    public var frontmostPID: Int32?
    /// The element under the point, or the one with keyboard focus. Nil: Accessibility gave none.
    public var element: TargetToken?
    /// The element's window.
    public var window: TargetToken?
    /// The element belongs to Second Hand itself (its HUD or a panel). Never a target.
    public var isOwnProcess: Bool
    /// For the model's focus line: the app's name, the element's role description ("text
    /// area") and its title. Never its value.
    public var appName: String?
    public var roleDescription: String?
    public var title: String?
    /// The app's bundle id, the element's AX role (`AXTextArea`), subrole (`AXSearchField`)
    /// and frame (screen points), the text an empty field shows, and the window's title.
    public var bundleID: String?
    public var role: String?
    public var subrole: String?
    public var frame: CGRect?
    public var placeholder: String?
    public var windowTitle: String?
    /// The element's parent element.
    public var parent: TargetToken?
    /// The element takes typed text (a text field, text area, search field, combo box, or an
    /// element with a settable value and a selected-text range). Nil if unknown.
    public var takesText: Bool?

    public init(pid: Int32? = nil, frontmostPID: Int32? = nil, element: TargetToken? = nil, window: TargetToken? = nil,
                isOwnProcess: Bool = false, appName: String? = nil, roleDescription: String? = nil, title: String? = nil,
                bundleID: String? = nil, role: String? = nil, subrole: String? = nil, frame: CGRect? = nil, placeholder: String? = nil,
                windowTitle: String? = nil, parent: TargetToken? = nil, takesText: Bool? = nil) {
        self.pid = pid
        self.frontmostPID = frontmostPID
        self.element = element
        self.window = window
        self.isOwnProcess = isOwnProcess
        self.appName = appName
        self.roleDescription = roleDescription
        self.title = title
        self.bundleID = bundleID
        self.role = role
        self.subrole = subrole
        self.frame = frame
        self.placeholder = placeholder
        self.windowTitle = windowTitle
        self.parent = parent
        self.takesText = takesText
    }

    /// A reading keyboard input may be held to: it names an app and a window, and it is not
    /// Second Hand's own. Anything else is "unknown", which equals nothing.
    public var isUsableFocus: Bool { !isOwnProcess && pid != nil && window != nil }

    /// Rule B of "see before you type": `now` is the same focus as `self` (the expected one).
    /// The same app and the same window, always; when `self` names an element, the same
    /// element, or (some apps rebuild their elements) one with the same parent element, the
    /// same role, a frame within 2 points and an unchanged window title. Anything else is a
    /// different focus. An unknown reading equals nothing, not even another unknown one.
    public func isSameFocus(as now: TargetIdentity?) -> Bool {
        guard let now, isUsableFocus, now.isUsableFocus, pid == now.pid, window == now.window else { return false }
        guard let e = element else { return true }
        if let n = now.element, n == e { return true }
        guard let p = parent, p == now.parent, let r = role, r == now.role, windowTitle == now.windowTitle,
              let f = frame, let g = now.frame else { return false }
        return abs(f.minX - g.minX) <= 2 && abs(f.minY - g.minY) <= 2 && abs(f.width - g.width) <= 2 && abs(f.height - g.height) <= 2
    }
}

/// Looks up `TargetIdentity`s (the runtime wires the Accessibility API).
public protocol TargetIdentifying: Sendable {
    /// The element under `point` (screen points), or with nil the element with keyboard
    /// focus. Nil if nothing is known, not even the frontmost app.
    func identity(at point: CGPoint?) async -> TargetIdentity?
    /// True if one element is the other or one of its ancestors; false if not; nil if that
    /// cannot be read.
    func related(_ a: TargetToken, _ b: TargetToken) async -> Bool?
    /// What the near-miss check of a click reads about the app with process id `pid`
    /// (docs/agent-loop.md, "A click just outside the working window"). Nil if nothing can be
    /// read; then every click runs as before.
    func appFacts(pid: Int32) async -> AppFacts?
}

extension TargetIdentifying {
    public func related(_ a: TargetToken, _ b: TargetToken) async -> Bool? { nil }
    public func appFacts(pid: Int32) async -> AppFacts? { nil }
}

/// One app, as the near-miss check of a click sees it (`TargetIdentifying.appFacts(pid:)`).
/// Every field may be unknown (nil); the check then lets the click run.
public struct AppFacts: Hashable, Sendable {
    /// The app's name, as people see it.
    public var name: String?
    /// A regular app: one with a Dock icon (its activation policy is regular). False for the
    /// Dock, the menu bar, Control Centre and the other system UI processes, and for agents
    /// without a Dock icon.
    public var isRegular: Bool?
    /// The frame of the app's focused window, in screen points (the space of
    /// `TargetIdentity.frame`). Nil: it has no focused window, or that cannot be read.
    public var focusedWindowFrame: CGRect?

    public init(name: String? = nil, isRegular: Bool? = nil, focusedWindowFrame: CGRect? = nil) {
        self.name = name
        self.isRegular = isRegular
        self.focusedWindowFrame = focusedWindowFrame
    }
}

/// What Hands' arbiter decided about an answer (`InterruptLatch.answered`).
public enum LatchAnswer: Hashable, Sendable {
    /// Nothing but the answering gesture around the prompt.
    case clean
    /// The person used the Mac around the prompt (or Hands could not be sure they did not).
    case acted
    /// Refused: given in the app with a press that came right after the previous answer
    /// (the second click of a double-click). The prompt stays up.
    case tooSoon
}

/// What became of an answer (`AgentLoop.confirm(id:approved:source:)`,
/// `AgentLoop.answer(id:text:source:)`). The UI may ignore it.
public enum AnswerResult: Hashable, Sendable {
    /// The loop took the answer.
    case accepted
    /// Not the prompt the loop waits on (answered already, replaced, or the run ended).
    case notPending
    /// Refused because it was given in the app with a press within 500 ms of the previous
    /// answer (`ArbiterConfiguration.repeatedAnswerMs`: the second click of a double-click),
    /// or with the pointer or keyboard sooner than `promptMinVisibleMs` after the prompt
    /// appeared. The prompt stays up and waits for a deliberate answer.
    case tooSoon
}

/// What input would hit when a prompt was raised: check A's reference for the commands it
/// holds (the approved command, later commands of the same turn, held keys pressed again).
struct PromptRecord: Sendable {
    /// The newest frame when the record was taken.
    var frame: FrameID?
    /// Changes near a target count from `frame` up to this frame (set once input runs
    /// after the prompt: as in the turn's own stale check, the agent's own input changes
    /// the screen by design). Nil: up to now.
    var pixelsUntil: FrameID?
    /// False for a record carried into the next turn (its frame is older than that turn's).
    var checksPixels = true
    /// Keyboard commands are held to `focus` until a click, a drag or keyboard input ran
    /// after the prompt (from then on the focus is where the agent put it).
    var guardsFocus = true
    var focus: TargetIdentity?
    /// Without a `TargetIdentifying`: the focus as an `ActionContext` (role and text).
    var focusContext: ActionContext?
    /// The reviewed command's points (a drag's two ends) and what was under them.
    var points: [CGPoint] = []
    var pointTargets: [TargetIdentity?] = []
    var pointContexts: [ActionContext?] = []

    /// The index of the recorded point at `p`, if it was looked up.
    func index(of p: CGPoint) -> Int? { points.firstIndex { hypot($0.x - p.x, $0.y - p.y) < 1 } }
}

/// Where this turn's keyboard input may go ("see before you type", rule A): at most one
/// expected focus at any moment.
enum ExpectedFocus: Sendable {
    /// Keyboard input may go where this reading says (`TargetIdentity.isSameFocus`), within
    /// what `mark` lets through.
    case reading(TargetIdentity, FocusMark)
    /// The agent clicked `target` at `point`: the focus is expected there once it arrives
    /// (within `clickFocusWaitMs` of `at`).
    case afterClick(target: TargetIdentity?, point: CGPoint, at: MonotonicInstant)
    /// A key posted at `at` may have moved the focus from `before` (rules 1 and 2): the next
    /// keyboard command reads it again. If it is not where `effect` allows, there is none,
    /// and that command is held back with `ended`.
    case afterKey(KeyEffect, before: TargetIdentity, mark: FocusMark, at: MonotonicInstant, ended: HeldBack)
    /// `open-app` brought the app with `bundleID` to the front at `at` (rule 3): the next
    /// keyboard command reads its focus (within `shortcutFocusWaitMs` of `at`).
    case afterOpenApp(bundleID: String?, at: MonotonicInstant)
    /// No element identities (tests, the script runner): not checked.
    case unchecked
    /// None: no keyboard input until a new frame.
    case none
}

/// What the model knows about the expected focus (rules 2 and 3 of the keyboard rules).
enum FocusMark: Hashable, Sendable {
    /// The focus in the turn's frame, or where the agent's own click, Tab or Return put it.
    case seen
    /// After a shortcut with Command (rule 2), named as the model wrote it (`key cmd+t`): a
    /// `type` runs only into an element that takes typing; Return, Enter, Space and Escape
    /// only once a command after the shortcut put text in (`textPut`), or in a text field or
    /// text area.
    case afterShortcut(by: String, textPut: Bool)
    /// After `open-app` (rule 3): nobody has seen this focus. Shortcuts run; a `type` only into
    /// an element that takes typing; Return, Enter, Space and Escape are held back.
    case notSeen
}

/// How the next keyboard command reads the focus after a key (rules 1 and 2).
enum KeyEffect: Hashable, Sendable {
    /// Return, Enter, Space or Escape (rule 1): read `keyFocusWaitMs` after the key; it must be
    /// in the same app and the same window (a new sheet or dialog is another window).
    case commit
    /// A shortcut with Command (rule 2): read once it settled (it moved and two reads agree, or
    /// `waitMs` after the key); the same app must still be in front with the focus. When the
    /// next post is typed text and that focus takes no typing, the loop keeps reading until an
    /// element that takes typing has the focus, up to `typingWaitMs` after the key (0: it does
    /// not wait; an edit shortcut outside text).
    case shortcut(waitMs: Int, typingWaitMs: Int)
}

/// What a keyboard step does to the expected focus (rule D).
enum KeyClass: Equatable, Sendable {
    /// Characters (with or without Shift) and bare or Shift arrows: in place everywhere.
    case inPlace
    /// Command or Option arrows, Delete, Forward Delete, Home, End, Page Up, Page Down, and
    /// cmd+a/c/x/v/z/b/i/u, cmd+shift+z: in place only in an element that takes text;
    /// elsewhere they act (go back, select, delete). Then a chord with Command is a shortcut
    /// (rule 2); the others end the keyboard part of the turn.
    case inPlaceInText
    /// A bare Space: in place in an element that takes text; elsewhere it presses (rule 1).
    case space
    /// Tab and Shift+Tab: the focus moves within the window.
    case tab
    /// Return (with Shift: a line break), keypad Enter and line terminators in typed text (rule 1).
    case returnKey(shift: Bool)
    /// A bare Escape (rule 1).
    case escape
    /// Any other chord with Command (rule 2): it may open a tab, a window, a sheet or a field.
    case shortcut
    /// Anything else: function keys, Control and Option shortcuts, and the shortcuts the
    /// system or another app handles (`AgentLoop.endsKeyboard`). The keyboard part of the
    /// turn ends.
    case other
}

/// One post of a keyboard command, checked on its own: a chord of a `key`, or a piece of
/// typed text (a run of characters, a Tab, or a Return).
struct KeyboardStep: Sendable {
    var command: Command
    var kind: KeyClass
}

/// Why a command was held back: not run, and not a failure. In words for the model: its
/// receipt (`not run: ...`, `Receipt.isHeldBack`) and the next turn's line.
struct HeldBack: Hashable, Sendable {
    /// "open-app ended this turn": the receipt's cause, and the next turn's "... because <why>".
    var why: String
    /// What the model sees now and what to do, as the end of the receipt.
    var then: String
    /// The end of the next turn's line, when sending the same command again would not help.
    /// Nil: "Send it again if it still applies."
    var advice: String? = nil

    var receipt: ReceiptOutcome { .failed(reason: "\(Receipt.notRunPrefix)\(why); \(then)") }

    /// A command after which keys and typing wait for a new frame: `open-app` or a shortcut
    /// when the focus after it does not allow them, a key after which the focus left the app or
    /// the window, a shortcut the system handles.
    static func endedBy(_ what: String) -> HeldBack {
        HeldBack(why: "\(what) ended this turn", then: "you now see the screen after it. Send this again if it still applies.")
    }
    static let focusMoved = HeldBack(why: "the keyboard focus moved", then: "you now see where it is. Send this again if it still applies.")
    static let focusNotAtClick = HeldBack(why: "the keyboard focus did not go where you clicked",
                                          then: "you now see the screen after the click. Send this again if it still applies.")
    static let noFocus = HeldBack(why: "nothing that takes typing had keyboard focus", then: "click the field first, then type, in the same turn.")
    static let controlCharacter = HeldBack(why: "the text has a control character that Second Hand does not type",
                                           then: "send the text without it.")
    static func unseenFrame(_ id: FrameID) -> HeldBack {
        HeldBack(why: "frame \(id.rawValue) was never sent to you",
                 then: "frames come only with a new turn, and you now see the newest one. Send this again if it still applies.")
    }
    static func afterStale(_ seq: Int) -> HeldBack {
        HeldBack(why: "#\(seq) was stale, so the rest of the turn did not run", then: "you now see the newest screen. Send this again if it still applies.")
    }

    /// Hands saw the focus move between two pieces of a `type`: some of the text may be typed.
    static let focusMovedWhileTyping = HeldBack(why: "the keyboard focus moved while typing",
                                                then: "you now see where it is. Check what was typed, then send the rest again if it still applies.")

    /// `done` in the same reply as input, without `verifyDone`: the model has not seen what
    /// that input did. `what`: `actions`; with `doneUnseen`, `clicks` or `mouse input`.
    static func doneBeforeSeeing(_ what: String) -> HeldBack {
        HeldBack(why: "you have not seen the result of your \(what) yet",
                 then: "look at the new picture and write done if it shows the task is complete, or correct it.",
                 advice: "Look at the new picture and write done if it shows the task is complete, or correct it.")
    }

    /// A click just outside the working app's focused window, on another app's window
    /// (`AgentSettings.nearMissPoints`). Nil names: not known.
    static func nearMiss(app: String?, other: String?) -> HeldBack {
        let window = app.map { "\($0)'s window" } ?? "the window you are working in"
        return HeldBack(why: "that point is just outside \(window), on \(other ?? "another app")",
                        then: "aim inside the window, or use open-app to switch apps.",
                        advice: "Aim inside the window, or use open-app to switch apps.")
    }

    /// A click on a listed element that was not found again (`ElementMiss`): `e7 is gone`, or
    /// by label `"Save" is disabled`. Ids mean something only in their own list, so the model
    /// picks again from the new one.
    static func elementMissed(_ id: ElementID, _ miss: ElementMiss) -> HeldBack { elementMissed("\(id)", miss) }

    /// `name`: the id (`e7`) or the quoted label (`"Save"`).
    static func elementMissed(_ name: String, _ miss: ElementMiss) -> HeldBack {
        HeldBack(why: "\(name) \(miss.words)", then: "you now see the newest screen. Pick it from the new list.",
                 advice: "Pick it from the new list.")
    }

    /// `click "Label"` where no listed element has the label.
    static func noSuchLabel(_ label: String) -> HeldBack {
        HeldBack(why: "no element is labelled \(ElementListText.quoted(label))", then: "you now see the newest screen. Pick it from the new list.",
                 advice: "Pick it from the new list.")
    }

    /// `click "Label"` where several listed elements have the label (their lines show ids).
    static func sharedLabel(_ label: String, _ ids: [ElementID]) -> HeldBack {
        HeldBack(why: "\(ElementListText.quoted(label)) is the label of \(ids.map(String.init(describing:)).joined(separator: ", "))",
                 then: "click one by id from the new list.", advice: "Click one by id from the new list.")
    }

    /// `click eN` where the list did not show `eN` (its label names it).
    static func idNotShown(_ id: ElementID) -> HeldBack {
        HeldBack(why: "\(id) is not an id in the newest list", then: "click by label.", advice: "Click by label.")
    }

    /// The rest of a turn after a line of the reply that did not parse (`line`).
    static func afterBadLine(_ line: Int) -> HeldBack {
        HeldBack(why: "line \(line) of your reply was not understood, so the rest of the turn did not run",
                 then: "you now see the newest screen. Send this again if it still applies.")
    }

    /// The rest of a turn after a click on a listed element that did not find it (`#3`).
    static func afterMissed(_ seq: Int) -> HeldBack {
        HeldBack(why: "#\(seq) did not find its element, so the rest of the turn did not run",
                 then: "you now see the newest screen. Send this again if it still applies.")
    }

    /// The receipt of a keyboard command that ran in part (its steps before the cause).
    var partly: ReceiptOutcome {
        .failed(reason: "not run in full: \(why); \(then.replacingOccurrences(of: "Send this again", with: "Send the rest again"))")
    }

    /// The next turn's line: which commands ran, and that the held-back ones may be sent again
    /// (or `advice`, when sending them again would not help).
    static func note(_ receipts: [Receipt], _ h: HeldBack) -> String? {
        let partly = receipts.filter { if case .failed(let r) = $0.outcome { r.hasPrefix("not run in full") } else { false } }.map(\.seq)
        let held = receipts.filter { $0.isHeldBack && !partly.contains($0.seq) }.map(\.seq)
        guard !held.isEmpty || !partly.isEmpty else { return nil }
        let ran = receipts.filter { !$0.isHeldBack && $0.outcome != .skippedStale }.map(\.seq)
        var did: [String] = []
        if !ran.isEmpty { did.append("\(list(ran)) ran") }
        if !partly.isEmpty { did.append("\(list(partly)) ran in part") }
        let notRun = (partly.isEmpty ? [] : ["the rest of \(list(partly))"]) + (held.isEmpty ? [] : [list(held)])
        let one = held.count + partly.count == 1
        let advice = h.advice ?? "Send \(one ? "it" : "them") again if \(one ? "it still applies" : "they still apply")."
        return "\(did.isEmpty ? "Nothing ran" : did.joined(separator: " and ")); \(notRun.joined(separator: " and ")) \(one ? "was" : "were") "
            + "not run because \(h.why). \(advice)"
    }

    private static func list(_ seqs: [Int]) -> String {
        let s = seqs.map { "#\($0)" }
        return s.count < 2 ? s.joined() : s.dropLast().joined(separator: ", ") + " and " + s[s.count - 1]
    }
}

/// The target of a command check A refused, to notice the same refusal twice in a row.
struct RefusedTarget: Sendable {
    var verb: String
    var point: CGPoint?

    func matches(_ other: RefusedTarget, radius: Double) -> Bool {
        guard verb == other.verb else { return false }
        switch (point, other.point) {
        case (nil, nil): return true
        case let (a?, b?): return hypot(a.x - b.x, a.y - b.y) <= radius
        default: return false
        }
    }
}

/// An installed app that `open-app` can open.
public struct LaunchableApp: Hashable, Sendable {
    /// The name people see (the display name).
    public var name: String
    public var bundleID: String?
    /// Where it is installed.
    public var path: String?
    public var isRunning: Bool
    /// Second Hand itself, or a helper inside its bundle.
    public var isOwn: Bool
    /// Why it may not be started (nil: it may).
    public var refusal: LaunchRefusal?
    /// The bundle ids of the app bundles it lies inside (a helper of those apps).
    public var enclosingBundleIDs: [String]

    public init(name: String, bundleID: String? = nil, path: String? = nil, isRunning: Bool = false, isOwn: Bool = false,
                refusal: LaunchRefusal? = nil, enclosingBundleIDs: [String] = []) {
        self.name = name
        self.bundleID = bundleID
        self.path = path
        self.isRunning = isRunning
        self.isOwn = isOwn
        self.refusal = refusal
        self.enclosingBundleIDs = enclosingBundleIDs
    }
}

/// Why `open-app` may not start an app. A running app may always be brought to the front.
public enum LaunchRefusal: String, Hashable, Sendable {
    /// Not running, and not in an Applications folder (a download, a disk image).
    case notInApplicationsFolder
    /// Not running, and downloaded but never opened by the person.
    case quarantined
}

/// Starts apps for `open-app` (the runtime wires the workspace).
public protocol AppLauncher: Sendable {
    /// The installed apps whose display name or bundle name is `name` (ignoring case), or
    /// whose bundle id is `name`, best first: running ones, then in the order of the standard
    /// application folders. No near matches, no paths, no URLs.
    func apps(named name: String) async -> [LaunchableApp]
    /// Starts the app, or brings it to the front if it runs. False if that failed at once.
    func open(_ app: LaunchableApp) async -> Bool
    /// True while the app is the frontmost one and has a window on screen, read live (not
    /// from a cache that refreshes only when the main run loop turns).
    func isInFront(_ app: LaunchableApp) async -> Bool
    /// Brings a running app to the front another way, for when the request `open` made was
    /// not honoured (the live app: the Accessibility frontmost attribute). False if it does not
    /// run (yet) or that was refused.
    func activate(_ app: LaunchableApp) async -> Bool
    /// The same lookup as `apps(named:)`, for a check that runs nothing: whether a quick
    /// request names exactly one app (`QuickRequests`). A wrapper that reports `apps(named:)`
    /// as a step does not report this one.
    func candidates(named name: String) async -> [LaunchableApp]
    /// `open-app` with what `candidates(named:)` found for `name` moments before, in the same
    /// quick request: the loop does not look the app up twice. It returns the apps to use; a
    /// wrapper that reports `apps(named:)` as a step reports this one the same way.
    func reuse(_ found: [LaunchableApp], named name: String) async -> [LaunchableApp]
    /// The display names of the installed apps, from the lookup's own list, for the rule that a
    /// pause after "open Safari" opens nothing while "Safari Technology Preview" is installed
    /// (`EarlyStart.isNamePrefixOfLonger`). Nil: not known; then such a pause opens nothing early.
    func installedAppNames() async -> [String]?
}

extension AppLauncher {
    public func activate(_ app: LaunchableApp) async -> Bool { false }
    public func installedAppNames() async -> [String]? { nil }
    public func candidates(named name: String) async -> [LaunchableApp] { await apps(named: name) }
    public func reuse(_ found: [LaunchableApp], named name: String) async -> [LaunchableApp] { found }
}
