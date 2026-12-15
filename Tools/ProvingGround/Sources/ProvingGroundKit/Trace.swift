import Foundation

/// Semantic events the app records while a scenario runs. Graders read only these.
/// All times are CLOCK_UPTIME_RAW nanoseconds.
public enum TraceKind: String, Codable, Sendable, CaseIterable {
    case start
    case roundStart
    /// An element became visible. `commitNs` is when it was committed to screen.
    case appear
    case hide
    /// A left mouse-down inside the main window's canvas. `point` is in canvas points.
    case click
    /// A control was activated (button action fired, label clicked, row picked...).
    case activate
    /// The scenario's final action. `values` holds the field values at that moment.
    case submit
    /// Field values captured at timeout, for partial grading.
    case snapshot
    case alertShown
    case alertChoice
    case drop
    case rename
    case loadStart
    case timeout
    case note
}

public struct TraceEvent: Codable, Hashable, Sendable {
    public var kind: TraceKind
    public var tNs: UInt64
    public var round: Int?
    public var element: String?
    public var value: String?
    public var point: PGPoint?
    public var values: [String: String]?
    /// For `appear`: presentation time of the first frame that contains the change.
    public var commitNs: UInt64?
    /// For `appear`: "displaylink" or "fallback-timer".
    public var commitSource: String?

    public init(kind: TraceKind, tNs: UInt64, round: Int? = nil, element: String? = nil, value: String? = nil,
                point: PGPoint? = nil, values: [String: String]? = nil, commitNs: UInt64? = nil, commitSource: String? = nil) {
        self.kind = kind; self.tNs = tNs; self.round = round; self.element = element; self.value = value
        self.point = point; self.values = values; self.commitNs = commitNs; self.commitSource = commitSource
    }

    /// Best estimate of when the user could first see the element.
    public var visibleNs: UInt64 { commitNs ?? tNs }
}

/// One raw input event as the app received it.
public struct InputEvent: Codable, Hashable, Sendable {
    /// leftMouseDown, leftMouseUp, leftMouseDragged, rightMouseDown, mouseMoved, keyDown, keyUp, flagsChanged, scrollWheel...
    public var type: String
    /// Event timestamp (NSEvent.timestamp) as CLOCK_UPTIME_RAW ns.
    public var tNs: UInt64
    /// When the app dequeued it, CLOCK_UPTIME_RAW ns.
    public var receivedNs: UInt64
    /// Position in the main window's canvas, top-left origin, points.
    public var window: PGPoint?
    /// Position in global display points, origin top-left of the main display (Quartz / CGEvent space).
    public var screen: PGPoint?
    /// "main", "sheet", "other" or "none".
    public var windowRole: String?
    public var keyCode: Int?
    public var characters: String?
    public var modifiers: UInt64?
    public var clickCount: Int?
    public var scrollDX: Double?
    public var scrollDY: Double?
    /// Heuristic: true when the event carries a nonzero source user data or source PID, or does not come
    /// from the HID system event source state. The raw fields follow.
    public var synthetic: Bool
    public var sourcePID: Int64?
    public var sourceUserData: Int64?
    public var sourceStateID: Int64?

    public init(type: String, tNs: UInt64, receivedNs: UInt64, window: PGPoint? = nil, screen: PGPoint? = nil,
                windowRole: String? = nil, keyCode: Int? = nil, characters: String? = nil, modifiers: UInt64? = nil,
                clickCount: Int? = nil, scrollDX: Double? = nil, scrollDY: Double? = nil, synthetic: Bool = false,
                sourcePID: Int64? = nil, sourceUserData: Int64? = nil, sourceStateID: Int64? = nil) {
        self.type = type; self.tNs = tNs; self.receivedNs = receivedNs; self.window = window; self.screen = screen
        self.windowRole = windowRole; self.keyCode = keyCode; self.characters = characters; self.modifiers = modifiers
        self.clickCount = clickCount; self.scrollDX = scrollDX; self.scrollDY = scrollDY; self.synthetic = synthetic
        self.sourcePID = sourcePID; self.sourceUserData = sourceUserData; self.sourceStateID = sourceStateID
    }

    /// Value Proving Ground's driver writes into kCGEventSourceUserData. Agents may use it too.
    public static let driverUserData: Int64 = 0x5EC0_4D44

    /// The synthetic heuristic, shared by the app and tests.
    public static func isSynthetic(sourcePID: Int64, userData: Int64, stateID: Int64) -> Bool {
        userData != 0 || sourcePID != 0 || stateID != 1 // 1 = kCGEventSourceStateHIDSystemState
    }
}
