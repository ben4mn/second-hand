import Foundation
import Testing
@testable import SecondHandRuntime

private let t0 = Date(timeIntervalSince1970: 10_000)

private func record(_ runs: inout RecentRuns, _ task: String, _ outcome: SessionOutcome, at s: TimeInterval = 0, took: TimeInterval = 12) {
    runs.record(task: task, result: RunResult(outcome), duration: took, finishedAt: t0.addingTimeInterval(s))
}

@Test func recentRunsKeepTheLastTwentyNewestFirst() {
    var runs = RecentRuns()
    #expect(runs.runs.isEmpty && runs.latest().isEmpty && runs.taskHistory.isEmpty)
    for i in 0..<25 { record(&runs, "task \(i)", .done(summary: "ok", verified: true), at: Double(i)) }
    #expect(runs.runs.count == RecentRuns.capacity)
    #expect(RecentRuns.capacity == 20)
    #expect(runs.runs.first?.task == "task 24")
    #expect(runs.runs.last?.task == "task 5", "the oldest fall off")
    #expect(Set(runs.runs.map(\.id)).count == 20, "ids are unique")
}

@Test func aRecentRunKeepsTaskOutcomeSummaryDurationAndTime() throws {
    var runs = RecentRuns()
    record(&runs, "  rename the photos \n", .done(summary: "Renamed 3", verified: true), at: 5, took: 9.6)
    record(&runs, "send the report", .failed("No API key for Anthropic"), at: 6)
    record(&runs, "tidy the desktop", .stopped, at: 7)
    record(&runs, "   ", .stopped, at: 8)
    #expect(runs.runs.count == 3, "a blank task is not kept")
    let r = try #require(runs.runs.last)
    #expect(r.task == "rename the photos")
    #expect(r.outcome == .done && r.summary == "Done: Renamed 3")
    #expect(r.duration == 9.6 && r.finishedAt == t0.addingTimeInterval(5))
    #expect(runs.runs.map(\.outcome) == [.stopped, .failed, .done])
    #expect(runs.runs.map(\.symbol) == ["stop.circle", "xmark.octagon.fill", "checkmark.circle.fill"])
}

@Test func theListShowsEachTaskOnceNewestFirst() {
    var runs = RecentRuns()
    record(&runs, "a", .failed("x"), at: 1)
    record(&runs, "b", .done(summary: "", verified: true), at: 2)
    record(&runs, "a", .done(summary: "", verified: true), at: 3)
    for i in 0..<6 { record(&runs, "n\(i)", .stopped, at: Double(10 + i)) }
    let latest = runs.latest()
    #expect(latest.count == 5, "five at most")
    #expect(latest.map(\.task) == ["n5", "n4", "n3", "n2", "n1"])
    let all = runs.latest(limit: 20)
    #expect(all.map(\.task) == ["n5", "n4", "n3", "n2", "n1", "n0", "a", "b"], "a task run twice shows once")
    #expect(all.first { $0.task == "a" }?.outcome == .done, "with its newest outcome")
    #expect(runs.taskHistory == all.map(\.task))
}

@Test func recentRunLabels() {
    var runs = RecentRuns()
    let long = String(repeating: "word ", count: 30)
    record(&runs, long, .done(summary: "", verified: true), took: 75)
    let r = runs.runs[0]
    #expect(r.menuTitle.count <= 60 && r.menuTitle.hasSuffix("…"))
    #expect(!r.menuTitle.contains("\n"))
    #expect(r.detail(now: t0.addingTimeInterval(20)) == "1 min 15 s · just now")
    #expect(r.durationHelp == "Took 1 minute 15 seconds")
    #expect(r.detail(now: t0.addingTimeInterval(3 * 60 + 5)) == "1 min 15 s · 3 min ago")
    #expect(r.detail(now: t0.addingTimeInterval(2 * 3600 + 100)) == "1 min 15 s · 2 h ago")
    #expect(r.detail(now: t0.addingTimeInterval(3 * 86400)) == "1 min 15 s · 3 d ago")
}

@Test func upAndDownStepThroughEarlierTasksLikeAShell() {
    let history = ["newest", "middle", "oldest"]
    var c = TaskHistoryCursor()
    #expect(c.newer(current: "draft", history: history) == nil, "Down does nothing before Up")
    #expect(c.older(current: "draft", history: history) == "newest")
    #expect(c.older(current: "newest", history: history) == "middle")
    #expect(c.older(current: "middle", history: history) == "oldest")
    #expect(c.older(current: "oldest", history: history) == nil, "stops at the oldest")
    #expect(c.newer(current: "oldest", history: history) == "middle")
    #expect(c.newer(current: "middle", history: history) == "newest")
    #expect(c.newer(current: "newest", history: history) == "draft", "past the newest: the user's own text comes back")
    #expect(c.newer(current: "draft", history: history) == nil)
    #expect(!c.isBrowsing)

    // Editing a recalled task makes it the new draft.
    #expect(c.older(current: "", history: history) == "newest")
    #expect(c.older(current: "newest, edited", history: history) == "newest", "starts again from the newest")
    #expect(c.newer(current: "newest", history: history) == "newest, edited")

    var empty = TaskHistoryCursor()
    #expect(empty.older(current: "x", history: []) == nil)
}

@Test func upAndDownLeaveTextCompositionAlone() {
    let up = HistoryKey.upArrow, down = HistoryKey.downArrow
    #expect(up == 126 && down == 125, "kVK_UpArrow and kVK_DownArrow")
    #expect(HistoryKey.action(keyCode: up, hasModifiers: false, hasMarkedText: false, isOurs: false) == .older)
    #expect(HistoryKey.action(keyCode: down, hasModifiers: false, hasMarkedText: false, isOurs: false) == .newer)
    #expect(HistoryKey.action(keyCode: up, hasModifiers: false, hasMarkedText: true, isOurs: false) == .passThrough,
            "an input method's candidate list gets the arrows while text is being composed")
    #expect(HistoryKey.action(keyCode: up, hasModifiers: true, hasMarkedText: false, isOurs: false) == .passThrough, "Shift-Up selects")
    #expect(HistoryKey.action(keyCode: up, hasModifiers: false, hasMarkedText: false, isOurs: true) == .passThrough,
            "the agent's keys are not the user's history (and the input guard drops them)")
    #expect(HistoryKey.action(keyCode: 0, hasModifiers: false, hasMarkedText: false, isOurs: false) == .passThrough)
}

@Test func theCursorFollowsTheTaskWhenTheListChanges() {
    var c = TaskHistoryCursor()
    #expect(c.older(current: "draft", history: ["a", "b", "c"]) == "a")
    // A run finishes while the bar is open: its task goes to the front.
    #expect(c.older(current: "a", history: ["new", "a", "b", "c"]) == "b", "no repeat of a")
    #expect(c.newer(current: "b", history: ["new", "a", "b", "c"]) == "a")
    #expect(c.newer(current: "a", history: ["new", "a", "b", "c"]) == "new")
    #expect(c.newer(current: "new", history: ["new", "a", "b", "c"]) == "draft")

    // The recalled task ran again and moved to the front.
    var e = TaskHistoryCursor()
    #expect(e.older(current: "", history: ["a", "b", "c"]) == "a")
    #expect(e.older(current: "a", history: ["a", "b", "c"]) == "b")
    #expect(e.older(current: "b", history: ["b", "a", "c"]) == "a", "from where b is now")
    #expect(e.newer(current: "a", history: ["b", "a", "c"]) == "b")

    // The recalled task fell off the list: start again from the newest.
    var f = TaskHistoryCursor()
    #expect(f.older(current: "", history: ["x", "y"]) == "x")
    #expect(f.older(current: "x", history: ["p", "q"]) == "p")
    #expect(f.newer(current: "p", history: ["p", "q"]) == "")
}
