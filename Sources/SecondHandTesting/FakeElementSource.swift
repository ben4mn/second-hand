import CoreGraphics
import SecondHandCore
import Synchronization

/// A scripted `ElementSource` for tests. It returns the snapshot it is given (nil: none) and
/// finds elements where that snapshot listed them, unless a test scripts another answer.
public final class FakeElementSource: ElementSource {
    private struct State {
        var snapshot: ElementSnapshot?
        var locations: [ElementID: Result<CGRect, ElementMiss>] = [:]
        var snapshotCalls: [(budgetMs: Int, maxElements: Int)] = []
        var locateCalls: [ElementID] = []
    }

    private let state: Mutex<State>

    public init(snapshot: ElementSnapshot? = nil) {
        state = Mutex(State(snapshot: snapshot))
    }

    /// Builds a snapshot of `elements` (ids 1...n in order) for `appName`.
    public static func makeSnapshot(_ elements: [(ElementRole, String, CGRect)], appName: String = "Calculator", serial: UInt64 = 1,
                                    truncated: Bool = false) -> ElementSnapshot {
        ElementSnapshot(serial: serial, pid: 42, appName: appName, windowTitle: appName,
                        elements: elements.enumerated().map { ScreenElement(id: ElementID($0 + 1), role: $1.0, label: $1.1, frame: $1.2) },
                        truncated: truncated)
    }

    // MARK: Scripting

    /// What the next `snapshot` calls return.
    public func setSnapshot(_ snapshot: ElementSnapshot?) {
        state.withLock { $0.snapshot = snapshot }
    }

    /// What `locate` answers for `id` from now on, whatever the snapshot says.
    public func setLocation(_ id: ElementID, _ result: Result<CGRect, ElementMiss>) {
        state.withLock { $0.locations[id] = result }
    }

    public var snapshotCalls: [(budgetMs: Int, maxElements: Int)] { state.withLock { $0.snapshotCalls } }
    public var locateCalls: [ElementID] { state.withLock { $0.locateCalls } }

    // MARK: ElementSource

    public func snapshot(budgetMs: Int, maxElements: Int) async -> ElementSnapshot? {
        state.withLock { s in
            s.snapshotCalls.append((budgetMs, maxElements))
            guard var snap = s.snapshot else { return nil }
            if snap.elements.count > maxElements {
                snap.dropped += snap.elements.count - max(0, maxElements)
                snap.elements = Array(snap.elements.prefix(max(0, maxElements)))
                snap.truncated = true
            }
            return snap
        }
    }

    public func locate(_ id: ElementID, in snapshot: ElementSnapshot) async -> Result<CGRect, ElementMiss> {
        state.withLock { s in
            s.locateCalls.append(id)
            if let scripted = s.locations[id] { return scripted }
            guard let e = snapshot.element(id) else { return .failure(.notListed) }
            return e.enabled ? .success(e.frame) : .failure(.disabled)
        }
    }
}
