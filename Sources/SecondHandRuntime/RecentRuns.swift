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

    /// "12 s · 3 min ago": how long it took and when it finished.
    public func detail(now: Date = Date()) -> String {
        "\(Self.shortDuration(duration)) · \(Self.age(now.timeIntervalSince(finishedAt)))"
    }

    /// The tooltip for the duration: "Took 12 seconds".
    public var durationHelp: String { "Took \(Self.longDuration(duration))" }

    /// "6 s", "1 min 5 s", "2 min".
    static func shortDuration(_ t: TimeInterval) -> String {
        let s = Int(max(0, t).rounded())
        if s < 60 { return "\(s) s" }
        let (m, r) = (s / 60, s % 60)
        return r == 0 ? "\(m) min" : "\(m) min \(r) s"
    }

    /// "6 seconds", "1 minute 5 seconds".
    static func longDuration(_ t: TimeInterval) -> String {
        let s = Int(max(0, t).rounded())
        func unit(_ n: Int, _ word: String) -> String { "\(n) \(word)\(n == 1 ? "" : "s")" }
        if s < 60 { return unit(s, "second") }
        let (m, r) = (s / 60, s % 60)
        return r == 0 ? unit(m, "minute") : "\(unit(m, "minute")) \(unit(r, "second"))"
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
///
/// The cursor remembers the task it showed, not an index: a run can finish while the
/// bar is open and put its task at the front, and the next step goes on from where the
/// shown task is now.
public struct TaskHistoryCursor: Hashable, Sendable {
    private var draft = ""
    /// The recalled task in the field; nil while on the user's own text.
    public private(set) var shown: String?

    public init() {}

    public var isBrowsing: Bool { shown != nil }

    /// Up: the next older task, or nil at the oldest (or with no history).
    public mutating func older(current: String, history: [String]) -> String? {
        var next = 0
        if let shown, current == shown {
            // Still on a recalled task: one older than where it is now (the newest if it fell off the list).
            if let i = history.firstIndex(of: shown) { next = i + 1 }
        } else {
            draft = current // the user's own text (or an edited recall) comes back past the newest
            shown = nil
        }
        guard next < history.count else { return nil }
        shown = history[next]
        return shown
    }

    /// Down: the next newer task, then the user's own text. Nil when not browsing.
    public mutating func newer(current: String, history: [String]) -> String? {
        guard let shown, current == shown else {
            self.shown = nil
            return nil
        }
        guard let i = history.firstIndex(of: shown), i > 0 else {
            self.shown = nil
            return draft
        }
        self.shown = history[i - 1]
        return self.shown
    }
}
