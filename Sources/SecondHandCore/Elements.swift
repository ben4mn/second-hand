import CoreGraphics

// The element list: what the model can click by name (`click e7`) instead of by pixel.
// Value types and the contract live here so the agent loop and the providers see them;
// SecondHandInput reads them from the Accessibility API (`AXElementSource`).
// See docs/hands.md, "The element list".

/// An element of one `ElementSnapshot`, as the model writes it: `e7`. 1-based. Stable
/// inside one snapshot only: the same id in the next snapshot may be another element.
public struct ElementID: Hashable, Comparable, Sendable, Codable, CustomStringConvertible {
    public let rawValue: Int

    /// `rawValue` is 1 or more (the parser rejects `e0`).
    public init(_ rawValue: Int) {
        self.rawValue = rawValue
    }

    public static func < (lhs: ElementID, rhs: ElementID) -> Bool { lhs.rawValue < rhs.rawValue }

    /// `e7`, the wire form.
    public var description: String { "e\(rawValue)" }
}

/// What kind of control an element is, as one short word for the model.
public enum ElementRole: String, Hashable, Sendable, Codable, CaseIterable {
    /// Buttons and disclosure triangles.
    case button
    case link
    /// Text fields and areas, combo boxes, password fields.
    case field
    /// A search field (a text field or combo box with the search subrole).
    case search
    case checkbox
    case radio
    case tab
    /// A pop-up button (its current choice is usually the label).
    case popup
    /// A menu button.
    case menu
    /// A menu item of an open menu.
    case item
    case slider
    /// A row of a list or table.
    case row
}

/// One element the model can click by id.
public struct ScreenElement: Hashable, Sendable {
    public let id: ElementID
    public var role: ElementRole
    /// At most `ScreenElement.maxLabelLength` characters, one line. A password field's
    /// value is never read.
    public var label: String
    /// The element's frame when it was read, in global screen points (top-left origin).
    public var frame: CGRect
    public var enabled: Bool

    /// Longest label, in characters.
    public static let maxLabelLength = 40

    public init(id: ElementID, role: ElementRole, label: String, frame: CGRect, enabled: Bool = true) {
        self.id = id
        self.role = role
        self.label = label
        self.frame = frame
        self.enabled = enabled
    }

    /// The point a click by id aims at, in screen points.
    public var center: CGPoint { CGPoint(x: frame.midX, y: frame.midY) }
}

/// The clickable elements of the frontmost app's focused window (plus an open menu, sheet,
/// popover or dialog of that app) at one moment.
public struct ElementSnapshot: Hashable, Sendable {
    /// Tells snapshots apart, so `ElementSource.locate` finds the element this snapshot
    /// listed under an id. Unique per source.
    public let serial: UInt64
    public var pid: Int32
    public var appName: String
    /// Nil when the window has no title.
    public var windowTitle: String?
    /// In reading order: top to bottom, then left to right. Ids are 1...count in this order.
    public var elements: [ScreenElement]
    /// More elements exist than are listed: the cut left some out (`dropped`), or the walk
    /// stopped before it read the whole window (the time budget, the depth limit).
    public var truncated: Bool
    /// Elements the walk found that the list could show (visible, with a label), but the cut
    /// left out: the element cap, or the row cap.
    public var dropped: Int
    /// How long the read took, in milliseconds.
    public var elapsedMs: Double

    public init(serial: UInt64, pid: Int32, appName: String, windowTitle: String? = nil, elements: [ScreenElement],
                truncated: Bool = false, elapsedMs: Double = 0, dropped: Int = 0) {
        self.serial = serial
        self.pid = pid
        self.appName = appName
        self.windowTitle = windowTitle
        self.elements = elements
        self.truncated = truncated
        self.elapsedMs = elapsedMs
        self.dropped = dropped
    }

    /// Elements the walk found that the list could show: the listed ones and the dropped ones.
    public var seen: Int { elements.count + dropped }

    /// The element listed under `id`, if any.
    public func element(_ id: ElementID) -> ScreenElement? {
        if id.rawValue >= 1, id.rawValue <= elements.count, elements[id.rawValue - 1].id == id { return elements[id.rawValue - 1] }
        return elements.first { $0.id == id }
    }
}

/// Why a click by id cannot go to its element now.
public enum ElementMiss: String, Error, Hashable, Sendable, CaseIterable {
    /// The id is not in the snapshot.
    case notListed
    /// The element no longer exists (or can no longer be read).
    case gone
    case disabled
    /// Something else is on top at the element's center: another element, a window, a menu.
    case covered
    /// The element's center is on no screen, or it became too small to click.
    case offScreen

    /// In words, for a receipt: `e7 is gone`.
    public var words: String {
        switch self {
        case .notListed: "is not in the element list"
        case .gone: "is gone"
        case .disabled: "is disabled"
        case .covered: "is covered by something else"
        case .offScreen: "is off screen"
        }
    }
}

/// Reads the element list and finds its elements again at click time. The live one
/// (`AXElementSource`, SecondHandInput) reads the Accessibility API off the main thread;
/// tests use `FakeElementSource` (SecondHandTesting).
public protocol ElementSource: Sendable {
    /// The elements of the frontmost app's focused window, plus any open menu, sheet,
    /// popover or dialog of that app. Returns within about `budgetMs` (plus one
    /// Accessibility call) with at most `maxElements`; when either runs out the snapshot
    /// is `truncated`. A cut keeps the focused element, places to type and the window's
    /// controls before rows and the content of long lists (docs/hands.md, "When the list is
    /// cut"). Nil when there is no usable front window (or it is Second Hand's own) or
    /// Accessibility is not granted.
    func snapshot(budgetMs: Int, maxElements: Int) async -> ElementSnapshot?

    /// Where `id` of `snapshot` is now, in screen points: when it still exists, is
    /// enabled, its center is on a screen, and a hit test there finds it or a relative
    /// (an ancestor or a descendant). Otherwise why not.
    func locate(_ id: ElementID, in snapshot: ElementSnapshot) async -> Result<CGRect, ElementMiss>
}

extension ElementSource {
    /// Default budget (80 ms) and cap (150 elements).
    public func snapshot() async -> ElementSnapshot? {
        await snapshot(budgetMs: ElementSnapshotDefaults.budgetMs, maxElements: ElementSnapshotDefaults.maxElements)
    }
}

/// Defaults for `ElementSource.snapshot`.
public enum ElementSnapshotDefaults {
    public static let budgetMs = 80
    public static let maxElements = 150
    /// Rows of lists and tables kept at most, per snapshot.
    public static let maxRows = 30
}
