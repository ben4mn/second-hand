// The typed action-language AST. It lives in Core (not Protocol) so that
// SecondHandInput can execute commands without depending on the parser module.
// The parser and serializer live in SecondHandProtocol. See docs/action-language.md.

/// How coordinates in commands are expressed.
public enum CoordinateSpace: String, Hashable, Sendable, Codable, CaseIterable {
    /// Integer pixels of the picture the model was sent, origin top-left. The default.
    case pixels
    /// 0...1000 on both axes of the picture, regardless of its pixel size.
    case norm1000
}

/// A raw point exactly as the model wrote it. Interpret it with a `CoordinateMapper`.
public struct ActionPoint: Hashable, Sendable, Codable, CustomStringConvertible {
    public var x: Int
    public var y: Int

    public init(_ x: Int, _ y: Int) {
        self.x = x
        self.y = y
    }

    /// `x,y`, the wire form.
    public var description: String { "\(x),\(y)" }
}

/// A raw rectangle (top-left corner plus size) in the session's coordinate space.
public struct ActionRect: Hashable, Sendable, Codable, CustomStringConvertible {
    public var x: Int
    public var y: Int
    public var width: Int
    public var height: Int

    public init(x: Int, y: Int, width: Int, height: Int) {
        self.x = x
        self.y = y
        self.width = width
        self.height = height
    }

    public var origin: ActionPoint { ActionPoint(x, y) }

    /// `x,y,w,h`, the wire form.
    public var description: String { "\(x),\(y),\(width),\(height)" }
}

/// A mouse button.
public enum MouseButton: String, Hashable, Sendable, Codable, CaseIterable {
    case left, right, middle
}

/// How the pointer travels for `move`. `nil` in a command means "executor default".
public enum MoveSpeed: String, Hashable, Sendable, Codable, CaseIterable {
    /// Warp straight to the target.
    case instant
    /// A short, quick glide (tens of milliseconds).
    case fast
    /// A visible, human-paced glide, for teaching and demos.
    case smooth
}

/// What a click on a listed element names (`click e7`, `click "Save"`, `click e7 "Save"`).
/// The agent loop picks the element from the list sent with the command's frame
/// (`ElementListText.pick`), then finds it again at click time.
public enum ElementTarget: Hashable, Sendable {
    /// `e7`: the element listed under id 7.
    case id(ElementID)
    /// `"Save"`: the one listed element with this label.
    case label(String)
    /// `e7 "Save"`: element 7 when its label is "Save"; otherwise the one element labelled
    /// "Save", if there is exactly one.
    case idAndLabel(ElementID, String)

    /// The id written, if any.
    public var id: ElementID? {
        switch self {
        case .id(let id), .idAndLabel(let id, _): id
        case .label: nil
        }
    }

    /// The label written, if any.
    public var label: String? {
        switch self {
        case .label(let l), .idAndLabel(_, let l): l
        case .id: nil
        }
    }
}

/// What the agent loop does with a command. Used for routing.
public enum CommandCategory: String, Hashable, Sendable, CaseIterable {
    /// `frame`: changes parser state only, nothing executes.
    case binding
    /// Mouse commands, run by an `ActionExecutor`.
    case pointer
    /// Keyboard commands, run by an `ActionExecutor`.
    case keyboard
    /// `wait`, `wait-change`: run by the agent loop.
    case timing
    /// `say`, `ask`, `confirm`, `done`: handled by the agent loop and the UI.
    case user
    /// `open-app`: run by the agent loop (it starts an app or brings it to the front; no
    /// pointer, no keyboard).
    case app
    /// Drawing commands, run by an `OverlayRenderer`. They never click.
    case overlay
}

/// One action-language command, fully typed.
///
/// Coordinates are raw (as written by the model); map them with `CoordinateMapper`.
/// Every case except `typeDelta` has exactly one canonical text line
/// (`SecondHandProtocol` serializes and parses it losslessly).
public enum Command: Hashable, Sendable {
    /// `frame <id>`: binds the following commands to captured frame `id`.
    case frame(FrameID)

    /// `move x,y [instant|fast|smooth]`.
    case move(to: ActionPoint, speed: MoveSpeed?)
    /// `click [x,y] [left|right|middle] [xN]`. `at == nil` clicks where the pointer is.
    case click(at: ActionPoint?, button: MouseButton, count: Int)
    /// `click eN|"Label"|eN "Label" [left|right|middle] [xN]`: clicks the center of a listed
    /// element of the element list sent with the turn. The agent loop picks the element by
    /// its id or label, finds it again at click time (`ElementSource.locate`) and runs it as
    /// a `click` at that point (`resolved(at:)`).
    case clickElement(ElementTarget, button: MouseButton, count: Int)
    /// `drag x,y -> x,y` with the left button.
    case drag(from: ActionPoint, to: ActionPoint)
    /// `scroll dy[,dx] [at x,y]`, in wheel notches. Positive `dy` reveals content
    /// further down, positive `dx` content further right. `at == nil` scrolls under the pointer.
    case scroll(dy: Int, dx: Int, at: ActionPoint?)

    /// `type "text"`: types the whole text.
    case type(String)
    /// A fragment of a `type` line that is still streaming in. Type it at once.
    /// Emitted only by the streaming parser with instant typing on; the line's final
    /// `.type` command then carries `ParsedCommand.textAlreadyStreamed == true`.
    case typeDelta(String)
    /// `key chord [chord...]`: presses each chord in order.
    case key([KeyChord])
    /// `hold <key|mouse [button]>`: presses and keeps it down.
    case hold(HoldTarget)
    /// `release <key|mouse [button]|all>`.
    case release(ReleaseTarget)

    /// `wait <ms>`: a fixed pause. Prefer `waitChange`.
    case wait(ms: Int)
    /// `wait-change [timeout_ms]`: block until the screen changes and settles, or
    /// until the timeout. `nil` means the agent's default timeout.
    case waitChange(timeoutMs: Int?)

    /// `say "text"`: tell the user something (shown and/or spoken).
    case say(String)
    /// `ask "question"`: pause and wait for the user's answer.
    case ask(String)
    /// `confirm "reason" [x,y]`: the user must approve with a real keypress before
    /// the next command runs. `at` optionally points at what is being approved.
    case confirm(reason: String, at: ActionPoint?)
    /// `done "summary"`: the task is finished.
    case done(String)

    /// `point x,y ["label"]`.
    case point(ActionPoint, label: String?)
    /// `circle x,y,r`.
    case circle(center: ActionPoint, radius: Int)
    /// `arrow x,y -> x,y`.
    case arrow(from: ActionPoint, to: ActionPoint)
    /// `box x,y,w,h`.
    case box(ActionRect)
    /// `label x,y "text"`.
    case label(ActionPoint, text: String)
    /// `clear`: removes every overlay drawing.
    case clear

    /// `open-app "Name"`: starts the named app, or brings it to the front if it runs.
    case openApp(String)

    /// The canonical keyword of this command (`typeDelta` reports `type`).
    public var keyword: String {
        switch self {
        case .frame: "frame"
        case .move: "move"
        case .click, .clickElement: "click"
        case .drag: "drag"
        case .scroll: "scroll"
        case .type, .typeDelta: "type"
        case .key: "key"
        case .hold: "hold"
        case .release: "release"
        case .wait: "wait"
        case .waitChange: "wait-change"
        case .say: "say"
        case .ask: "ask"
        case .confirm: "confirm"
        case .done: "done"
        case .point: "point"
        case .circle: "circle"
        case .arrow: "arrow"
        case .box: "box"
        case .label: "label"
        case .clear: "clear"
        case .openApp: "open-app"
        }
    }

    /// Routing category.
    public var category: CommandCategory {
        switch self {
        case .frame: .binding
        case .move, .click, .clickElement, .drag, .scroll: .pointer
        case .type, .typeDelta, .key: .keyboard
        case .hold(let t): if case .mouse = t { .pointer } else { .keyboard }
        case .release(let t): if case .key = t { .keyboard } else { .pointer }
        case .wait, .waitChange: .timing
        case .say, .ask, .confirm, .done: .user
        case .point, .circle, .arrow, .box, .label, .clear: .overlay
        case .openApp: .app
        }
    }

    /// True for commands that send synthetic input to the Mac.
    public var isInput: Bool { category == .pointer || category == .keyboard }

    /// The listed element this command targets (`click e7`, `click "Save"`), if any. Resolve
    /// it to a point with `resolved(at:)` before review and execution.
    public var elementTarget: ElementTarget? {
        if case .clickElement(let target, _, _) = self { return target }
        return nil
    }

    /// This command with its element target replaced by `point`: `click "Save" right` becomes
    /// `click 412,88 right`. Any other command comes back unchanged.
    public func resolved(at point: ActionPoint) -> Command {
        if case .clickElement(_, let button, let count) = self { return .click(at: point, button: button, count: count) }
        return self
    }

    /// The point where this command acts, if any. Used for the stale-frame check,
    /// accessibility lookups (safety context) and intent previews. Nil for `clickElement`:
    /// its point is known only once the element is found again (`resolved(at:)`).
    public var anchor: ActionPoint? {
        switch self {
        case .move(let p, _): p
        case .click(let p, _, _): p
        case .drag(let p, _): p
        case .scroll(_, _, let p): p
        case .confirm(_, let p): p
        case .point(let p, _), .circle(let p, _), .arrow(let p, _), .label(let p, _): p
        case .box(let r): r.origin
        default: nil
        }
    }
}

/// One command as emitted by the parser, bound to the frame it was issued against.
public struct ParsedCommand: Hashable, Sendable, CustomStringConvertible {
    /// Monotonic per parser, starting at 1. A streamed `type` line's `typeDelta`
    /// fragments and its final `type` command share one sequence number.
    public let seq: Int
    /// The frame bound by the most recent `frame` line (or the parser's initial frame).
    /// For a `frame` command, the frame it binds.
    public let frame: FrameID?
    /// The source line, without its newline. Empty for `typeDelta` fragments.
    public let sourceLine: String
    public let command: Command
    /// True on the final `type` command of a line whose text was already delivered
    /// as `typeDelta` fragments. Executors must not type it again.
    public let textAlreadyStreamed: Bool

    public init(seq: Int, frame: FrameID?, sourceLine: String, command: Command, textAlreadyStreamed: Bool = false) {
        self.seq = seq
        self.frame = frame
        self.sourceLine = sourceLine
        self.command = command
        self.textAlreadyStreamed = textAlreadyStreamed
    }

    public var description: String {
        "#\(seq)@\(frame.map(String.init(describing:)) ?? "-") \(command)"
    }
}
