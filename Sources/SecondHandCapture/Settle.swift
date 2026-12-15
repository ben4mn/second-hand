import SecondHandCore

/// One `waitForSettle` call, in nanoseconds on the capture clock.
struct SettleRequest: Hashable, Sendable {
    let start: MonotonicInstant
    let after: FrameID?
    let minQuietNs: UInt64
    let timeoutNs: UInt64
    /// With `after` set: give up this soon if no change has started yet.
    let changeTimeoutNs: UInt64?
    /// Newest frame when the call started; `changed` for `after == nil` means
    /// "changed since this frame".
    let baseline: FrameID?

    init(start: MonotonicInstant, after: FrameID?, minQuietMs: Int, timeoutMs: Int, changeTimeoutMs: Int? = nil, baseline: FrameID?) {
        self.start = start
        self.after = after
        minQuietNs = UInt64(max(0, minQuietMs)) * 1_000_000
        timeoutNs = UInt64(max(0, timeoutMs)) * 1_000_000
        changeTimeoutNs = changeTimeoutMs.map { UInt64(max(0, $0)) * 1_000_000 }
        self.baseline = baseline
    }

    var deadline: MonotonicInstant { MonotonicInstant(nanoseconds: start.nanoseconds &+ timeoutNs) }
}

/// What the frame source knows about change history at one moment.
struct ChangeSnapshot: Hashable, Sendable {
    /// Newest frame.
    var latest: FrameID?
    /// Newest frame that counted as a change, and when it was captured.
    var lastChanged: FrameID?
    var lastChangeAt: MonotonicInstant?
}

enum SettleOutcome: Hashable, Sendable {
    case finished(SettleResult)
    /// Not done; evaluate again at this instant or when a frame arrives.
    case pending(MonotonicInstant)
}

/// The pure settle rule. `waitForSettle` re-runs it on every frame and at every deadline it returns.
///
/// With `after`: done once a frame newer than `after` counted as a change AND no
/// change has been captured for `minQuiet`; timed out at `timeout` (or at
/// `changeTimeout` if no change has started by then).
/// Without `after`: done once no change has been captured for `minQuiet`
/// (immediately if the screen never changed).
enum SettleEvaluator {
    static func evaluate(_ r: SettleRequest, _ s: ChangeSnapshot, now: MonotonicInstant) -> SettleOutcome {
        let waited = now.nanoseconds >= r.start.nanoseconds ? now.nanoseconds - r.start.nanoseconds : 0
        func result(changed: Bool, timedOut: Bool) -> SettleOutcome {
            .finished(SettleResult(frameID: s.latest, changed: changed, timedOut: timedOut, waitedNanoseconds: waited))
        }
        let deadline = r.deadline

        let changed: Bool
        if let after = r.after {
            changed = s.lastChanged.map { $0 > after } ?? false
            if !changed {
                if now >= deadline { return result(changed: false, timedOut: true) }
                if let ct = r.changeTimeoutNs {
                    let changeDeadline = MonotonicInstant(nanoseconds: r.start.nanoseconds &+ ct)
                    if now >= changeDeadline { return result(changed: false, timedOut: true) }
                    return .pending(min(changeDeadline, deadline))
                }
                return .pending(deadline)
            }
        } else {
            changed = s.lastChanged.map { c in r.baseline.map { c > $0 } ?? true } ?? false
        }

        guard let lastAt = s.lastChangeAt else { return result(changed: changed, timedOut: false) }
        let quietUntil = MonotonicInstant(nanoseconds: lastAt.nanoseconds &+ r.minQuietNs)
        if now >= quietUntil { return result(changed: changed, timedOut: false) }
        if now >= deadline { return result(changed: changed, timedOut: true) }
        return .pending(min(quietUntil, deadline))
    }

    /// The result returned when the waiting task is cancelled.
    static func cancelled(_ r: SettleRequest, _ s: ChangeSnapshot, now: MonotonicInstant) -> SettleResult {
        let waited = now.nanoseconds >= r.start.nanoseconds ? now.nanoseconds - r.start.nanoseconds : 0
        let changed: Bool
        if let after = r.after {
            changed = s.lastChanged.map { $0 > after } ?? false
        } else {
            changed = s.lastChanged.map { c in r.baseline.map { c > $0 } ?? true } ?? false
        }
        return SettleResult(frameID: s.latest, changed: changed, timedOut: true, waitedNanoseconds: waited)
    }
}
