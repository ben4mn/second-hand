import Foundation

/// One finished run of this app session. Kept in memory only: task text never goes
/// to disk.
public struct RecentRun: Hashable, Sendable, Identifiable {
    public let id: Int
    public var task: String
    public var result: RunResult
    public var duration: TimeInterval
    public var finishedAt: Date

    public var outcome: RunResult.Kind { result.kind }
    /// One line: "Done: Renamed 3 photos", "Failed: No API key for Anthropic".
    public var summary: String { result.oneLine }

    /// SF Symbol for the outcome.
    public var symbol: String {
        switch outcome {
        case .done: "checkmark.circle.fill"
        case .failed: "xmark.octagon.fill"
        case .stopped: "stop.circle"
        }
    }

    /// The task on one line, at most 60 characters, for a menu item.
    public var menuTitle: String {
        let line = task.split(whereSeparator: \.isNewline).joined(separator: " ")
        return line.count > 60 ? String(line.prefix(59)) + "…" : line
    }

    /// "0:12 · 3 min ago": how long it took and when it finished.
    public func detail(now: Date = Date()) -> String {
        "\(HUDState.formatElapsed(duration)) · \(Self.age(now.timeIntervalSince(finishedAt)))"
    }

    static func age(_ seconds: TimeInterval) -> String {
        let s = Int(max(0, seconds))
        if s < 60 { return "just now" }
        if s < 3600 { return "\(s / 60) min ago" }
        if s < 86_400 { return "\(s / 3600) h ago" }
        return "\(s / 86_400) d ago"
    }
}

/// The last runs of this app session, newest first, in memory only.
public struct RecentRuns: Hashable, Sendable {
    public static let capacity = 20

    public private(set) var runs: [RecentRun] = []
    private var nextID = 0

    public init() {}

    /// Keeps a finished run. A blank task is not kept.
    public mutating func record(task: String, result: RunResult, duration: TimeInterval, finishedAt: Date = Date()) {
        let text = task.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        runs.insert(RecentRun(id: nextID, task: text, result: result, duration: max(0, duration), finishedAt: finishedAt), at: 0)
        nextID += 1
        if runs.count > Self.capacity { runs.removeLast(runs.count - Self.capacity) }
    }

    /// The newest run of each distinct task, newest first: the command bar's list and
    /// the menu's Recent submenu.
    public func latest(limit: Int = 5) -> [RecentRun] {
        var seen: Set<String> = []
        var out: [RecentRun] = []
        for r in runs where out.count < limit && seen.insert(r.task).inserted {
            out.append(r)
        }
        return out
    }

    /// Distinct task texts, newest first (Up and Down in the command bar).
    public var taskHistory: [String] { latest(limit: Self.capacity).map(\.task) }
}

/// Which key presses in the command bar step through earlier tasks.
public enum HistoryKey {
    public enum Action: Hashable, Sendable { case older, newer, passThrough }

    /// `kVK_UpArrow`, `kVK_DownArrow`.
    public static let upArrow: UInt16 = 126
    public static let downArrow: UInt16 = 125

    /// Plain Up and Down only. They pass through while the field has marked text (an
    /// input method is composing, and its candidate list needs the arrows), with a
    /// modifier (Shift-Up selects), and for the agent's own keys. `hasModifiers` leaves
    /// out the function and numeric-pad flags that arrow keys always carry.
    public static func action(keyCode: UInt16, hasModifiers: Bool, hasMarkedText: Bool, isOurs: Bool) -> Action {
        guard !hasModifiers, !hasMarkedText, !isOurs else { return .passThrough }
        switch keyCode {
        case upArrow: return .older
        case downArrow: return .newer
        default: return .passThrough
        }
    }
}

/// Up and Down in the command bar step through earlier tasks, like a shell history:
/// Up from the user's own text recalls the newest task, Down past the newest brings
/// the user's text back. Editing a recalled task makes it the user's text.
public struct TaskHistoryCursor: Hashable, Sendable {
    /// Index into the history while browsing; nil while on the user's own text.
    public private(set) var position: Int?
    private var draft = ""
    private var shown: String?

    public init() {}

    /// Up: the next older task, or nil at the oldest (or with no history).
    public mutating func older(current: String, history: [String]) -> String? {
        if position != nil, current != shown { position = nil } // edited: browse from the newest again
        let next = position.map { $0 + 1 } ?? 0
        guard next < history.count else { return nil }
        if position == nil { draft = current }
        position = next
        shown = history[next]
        return shown
    }

    /// Down: the next newer task, then the user's own text. Nil when not browsing.
    public mutating func newer(current: String, history: [String]) -> String? {
        guard let p = position, current == shown else {
            position = nil
            return nil
        }
        guard p > 0, p - 1 < history.count else {
            position = nil
            shown = nil
            return draft
        }
        position = p - 1
        shown = history[p - 1]
        return shown
    }
}
