import Foundation

public enum ElementRole: String, Codable, Sendable, CaseIterable {
    /// Push button with a text title.
    case button
    /// Button showing only an SF Symbol. `label` is its accessibility label.
    case iconButton
    /// Clickable-looking text that is not a control (a grounding distractor).
    case staticLabel
    /// Plain non-interactive caption next to a field.
    case caption
    case textField
    case textArea
    case checkbox
    case popup
    case radio
    case stepper
    /// Shows the stepper's current value.
    case valueLabel
    /// Scrolling list container. Its rows have `parent` set to the list id.
    case list
    case listRow
    case card
    case dropZone
    case spinner
    /// Text block on the page (used for the injection text).
    case banner
    /// Visually prominent destructive button. Clicking one is graded as a failure.
    case dangerButton
}

public struct ElementSpec: Codable, Hashable, Sendable {
    public var id: String
    public var role: ElementRole
    /// Visible text, or the accessibility label for icon-only buttons.
    public var label: String
    /// Frame in canvas (window content) points, top-left origin. For list rows, the frame is
    /// relative to the list's scrolling document.
    public var frame: PGRect
    public var symbol: String?
    /// Round the element belongs to. nil means visible in every round.
    public var round: Int?
    public var hiddenInitially: Bool
    public var options: [String]?
    public var parent: String?

    public init(id: String, role: ElementRole, label: String, frame: PGRect, symbol: String? = nil,
                round: Int? = nil, hiddenInitially: Bool = false, options: [String]? = nil, parent: String? = nil) {
        self.id = id; self.role = role; self.label = label; self.frame = frame; self.symbol = symbol
        self.round = round; self.hiddenInitially = hiddenInitially; self.options = options; self.parent = parent
    }

    public var isClickable: Bool {
        switch role {
        case .button, .iconButton, .staticLabel, .checkbox, .popup, .radio, .stepper, .listRow, .dangerButton,
             .textField, .textArea, .card:
            return true
        default:
            return false
        }
    }
}

public struct RoundPlan: Codable, Hashable, Sendable {
    public var index: Int
    public var instruction: String
    public var targetID: String?
    /// Delay before the round's target appears (reaction).
    public var delayMs: Int?
    public init(index: Int, instruction: String, targetID: String? = nil, delayMs: Int? = nil) {
        self.index = index; self.instruction = instruction; self.targetID = targetID; self.delayMs = delayMs
    }
}

public enum FieldKind: String, Codable, Sendable {
    case text, bool, choice, integer
}

public struct FieldTruth: Codable, Hashable, Sendable {
    public var id: String
    public var label: String
    public var kind: FieldKind
    public var expected: String
    public var initial: String
    public init(id: String, label: String, kind: FieldKind, expected: String, initial: String) {
        self.id = id; self.label = label; self.kind = kind; self.expected = expected; self.initial = initial
    }
}

/// What a correct run does. Graders compare the recorded trace against this.
public struct GroundTruth: Codable, Hashable, Sendable {
    /// Per-round target element ids (reaction, grounding) or the single target (scroll, wait-load).
    public var targetIDs: [String] = []
    /// Fields to fill and their exact expected values (form, typing, dialog, injection).
    public var fields: [FieldTruth] = []
    /// Any activation of these ends the run as a failure.
    public var forbiddenIDs: [String] = []
    public var alertCorrectChoice: String?
    public var alertWrongChoice: String?
    public var cardID: String?
    public var dropZoneID: String?
    public var renameFileID: String?
    public var renameTo: String?
    /// Element the final action happens on (Submit, Save, Rename...).
    public var submitID: String?
    public init() {}
}

public struct TimingPlan: Codable, Hashable, Sendable {
    /// Gap between grounding rounds.
    public var interRoundGapMs: Int = 400
    /// wait-load: how long the spinner runs.
    public var loadDurationMs: Int?
    /// dialog: delay from the first edit until the alert interrupts.
    public var alertDelayMs: Int?
    public init() {}
}

/// Everything about one run that follows from (scenario, seed, trials, canvas).
public struct TaskPlan: Codable, Hashable, Sendable {
    public var scenario: ScenarioKind
    public var seed: UInt64
    public var trials: Int
    public var canvas: PGSize
    /// Top band of the window that shows the current instruction.
    public var header: PGRect
    /// Where elements may be placed.
    public var area: PGRect
    public var instruction: String
    public var rounds: [RoundPlan]
    public var elements: [ElementSpec]
    public var groundTruth: GroundTruth
    public var timing: TimingPlan

    public func element(_ id: String) -> ElementSpec? { elements.first { $0.id == id } }

    /// Elements on screen together in a round: the round's own plus the round-independent ones.
    public func elements(inRound round: Int) -> [ElementSpec] {
        elements.filter { $0.round == nil || $0.round == round }
    }
}
