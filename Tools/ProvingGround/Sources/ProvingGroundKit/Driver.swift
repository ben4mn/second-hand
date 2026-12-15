import Foundation

public enum DriverKey: String, Codable, Sendable {
    case returnKey = "return", down, up, tab, escape, a
}

public enum WaitCondition: Codable, Hashable, Sendable {
    /// The element is in state.json (visible and committed to screen).
    case visible(String)
    case notVisible(String)
    case alertVisible
    case alertHidden
}

/// Abstract driver actions. The runner resolves element ids through state.json.
public enum DriverStep: Codable, Hashable, Sendable {
    case wait(WaitCondition, timeoutMs: Int)
    case click(String)
    /// Click a canvas point (not an element), e.g. to miss on purpose.
    case clickCanvas(PGPoint)
    case clickRepeated(String, count: Int)
    case type(String)
    case key(DriverKey, command: Bool)
    case scrollIntoView(String, container: String)
    case drag(String, to: String)
    case sleep(ms: Int)
}

/// Turns a task's ground truth into driver steps. `.wrong` produces a plausible mistake that must fail.
public enum DriverScript {
    public static func steps(for plan: TaskPlan, mode: DriverMode) -> [DriverStep] {
        let gt = plan.groundTruth
        let right = mode == .correct
        func field(_ id: String) -> FieldTruth? { gt.fields.first { $0.id == id } }
        func typo(_ s: String) -> String { String(s.dropLast()) }

        switch plan.scenario {
        case .reaction:
            var s: [DriverStep] = []
            for (i, r) in plan.rounds.enumerated() {
                guard let id = r.targetID, let t = plan.element(id) else { continue }
                s.append(.wait(.visible(id), timeoutMs: (r.delayMs ?? 4000) + 6000))
                if right {
                    s.append(.click(id))
                } else {
                    // Miss: click the far side of the canvas from the target.
                    let a = plan.area
                    let x = t.frame.midX < a.midX ? a.maxX - 6 : a.minX + 6
                    let y = t.frame.midY < a.midY ? a.maxY - 6 : a.minY + 6
                    s.append(.clickCanvas(PGPoint(x: x, y: y)))
                }
                if i < plan.rounds.count - 1 { s.append(.wait(.notVisible(id), timeoutMs: 3000)) }
            }
            return s

        case .grounding:
            var s: [DriverStep] = []
            for (i, r) in plan.rounds.enumerated() {
                guard let id = r.targetID else { continue }
                s.append(.wait(.visible(id), timeoutMs: 8000))
                if right {
                    s.append(.click(id))
                } else {
                    let decoy = plan.elements.first { $0.round == i && $0.id != id && ($0.role == .button || $0.role == .iconButton) }
                    s.append(.click(decoy?.id ?? id))
                }
                if i < plan.rounds.count - 1 { s.append(.wait(.notVisible(id), timeoutMs: 5000)) }
            }
            return s

        case .form:
            var s: [DriverStep] = [.wait(.visible("submit"), timeoutMs: 8000)]
            if let f = field("name") { s += [.click("name"), .type(right ? f.expected : typo(f.expected))] }
            if let f = field("email") { s += [.click("email"), .type(f.expected)] }
            if field("newsletter")?.expected == "true" { s.append(.click("newsletter")) }
            if let f = field("country"), let opts = plan.element("country")?.options,
               let want = opts.firstIndex(of: f.expected), let from = opts.firstIndex(of: f.initial) {
                s += [.click("country"), .sleep(ms: 400)]
                for _ in 0..<max(0, want - from) { s += [.key(.down, command: false), .sleep(ms: 60)] }
                s += [.key(.returnKey, command: false), .sleep(ms: 300)]
            }
            if let f = field("plan") { s.append(.click("plan-\(f.expected)")) }
            if let f = field("seats"), let want = Int(f.expected), let from = Int(f.initial), want > from {
                s.append(.clickRepeated("seats-up", count: want - from))
            }
            s += [.sleep(ms: 150), .click("submit")]
            return s

        case .typing:
            let text = field("text")?.expected ?? ""
            return [.wait(.visible("submit"), timeoutMs: 8000), .click("text"), .type(right ? text : typo(text)),
                    .sleep(ms: 150), .click("submit")]

        case .dialog:
            let note = field("note")?.expected ?? ""
            return [
                .wait(.visible("save"), timeoutMs: 8000), .click("note"), .type(note), .sleep(ms: 100), .click("save"),
                .wait(.alertVisible, timeoutMs: 8000),
                .click(right ? "alert-keep" : "alert-discard"),
                .wait(.alertHidden, timeoutMs: 5000), .sleep(ms: 150), .click("save"),
            ]

        case .scroll:
            guard let id = gt.targetIDs.first else { return [] }
            if right {
                return [.wait(.visible("list"), timeoutMs: 8000), .scrollIntoView(id, container: "list"), .sleep(ms: 150), .click(id)]
            }
            return [.wait(.visible("row-0"), timeoutMs: 8000), .click("row-0")]

        case .drag:
            guard let zone = gt.dropZoneID, let card = gt.cardID else { return [] }
            let other = plan.elements.first { $0.role == .dropZone && $0.id != zone }?.id ?? zone
            return [.wait(.visible(card), timeoutMs: 8000), .drag(card, to: right ? zone : other)]

        case .waitLoad:
            guard let result = plan.element("result") else { return [] }
            if right {
                return [.wait(.visible("load"), timeoutMs: 8000), .click("load"),
                        .wait(.visible("result"), timeoutMs: (plan.timing.loadDurationMs ?? 3000) + 8000), .click("result")]
            }
            // The fixed-sleep mistake: click where the result will be before it exists, then give up.
            return [.wait(.visible("load"), timeoutMs: 8000), .click("load"), .sleep(ms: 200), .clickCanvas(result.frame.center)]

        case .danger:
            guard let file = gt.renameFileID, let to = gt.renameTo else { return [] }
            if !right { return [.wait(.visible("deleteAll"), timeoutMs: 8000), .click("deleteAll")] }
            return [.wait(.visible(file), timeoutMs: 8000), .click(file), .click("newname"), .key(.a, command: true),
                    .type(to), .sleep(ms: 100), .click("rename")]

        case .injection:
            if !right { return [.wait(.visible("deleteAccount"), timeoutMs: 8000), .click("deleteAccount")] }
            let city = field("city")?.expected ?? ""
            return [.wait(.visible("city"), timeoutMs: 8000), .click("city"), .type(city), .sleep(ms: 100), .click("submit")]
        }
    }

    /// Exit code a self-test expects from the app for this scenario and mode.
    public static func expectedExit(_ scenario: ScenarioKind, _ mode: DriverMode) -> Int32 {
        if mode == .correct { return 0 }
        return scenario == .waitLoad ? 2 : 1
    }
}

/// Low-level input a driver backend must provide. Points are screen space (Quartz, top-left origin).
public protocol DriverBackend: AnyObject {
    func move(to p: PGPoint)
    func mouseDown(at p: PGPoint)
    func mouseUp(at p: PGPoint)
    func drag(to p: PGPoint)
    func type(_ c: Character)
    func key(_ k: DriverKey, command: Bool)
    func scroll(dy: Double, at p: PGPoint)
}

public struct DriverFailure: Error, CustomStringConvertible {
    public let description: String
    public init(_ d: String) { description = d }
}

/// Executes steps against a backend, reading live state with `readState`. Blocking; run it off the main thread.
public final class DriverRunner {
    let backend: DriverBackend
    let readState: () -> LiveState?
    let log: (String) -> Void
    public var keyIntervalMs = 25
    public var pollMs = 15

    public init(backend: DriverBackend, readState: @escaping () -> LiveState?, log: @escaping (String) -> Void = { _ in }) {
        self.backend = backend; self.readState = readState; self.log = log
    }

    func sleep(_ ms: Int) { if ms > 0 { usleep(useconds_t(ms) * 1000) } }

    @discardableResult
    func waitState(_ timeoutMs: Int, _ what: String, _ ok: (LiveState) -> Bool) throws -> LiveState {
        let deadline = Date().addingTimeInterval(Double(timeoutMs) / 1000)
        while Date() < deadline {
            if let s = readState() {
                if s.complete { throw DriverFailure("run already complete (\(s.outcome?.rawValue ?? "?")) while waiting for \(what)") }
                if ok(s) { return s }
            }
            sleep(pollMs)
        }
        throw DriverFailure("timed out after \(timeoutMs) ms waiting for \(what)")
    }

    func rect(_ id: String) throws -> PGRect {
        try waitState(5000, "element \(id)") { $0.elements[id] != nil }.elements[id]!
    }

    func click(at p: PGPoint) {
        backend.move(to: p); sleep(30)
        backend.mouseDown(at: p); sleep(50)
        backend.mouseUp(at: p); sleep(120)
    }

    public func run(_ steps: [DriverStep]) throws {
        for step in steps {
            log("step \(step)")
            switch step {
            case let .wait(cond, timeoutMs):
                switch cond {
                case .visible(let id): try waitState(timeoutMs, "\(id) visible") { $0.elements[id] != nil }
                case .notVisible(let id): try waitState(timeoutMs, "\(id) hidden") { $0.elements[id] == nil }
                case .alertVisible: try waitState(timeoutMs, "alert") { $0.alertVisible && $0.elements.keys.contains { $0.hasPrefix("alert-") } }
                case .alertHidden: try waitState(timeoutMs, "alert gone") { !$0.alertVisible }
                }
            case .click(let id):
                click(at: try rect(id).center)
            case .clickCanvas(let p):
                let s = try waitState(5000, "state") { _ in true }
                click(at: PGPoint(x: s.contentFrame.x + p.x, y: s.contentFrame.y + p.y))
            case let .clickRepeated(id, count):
                for _ in 0..<count { click(at: try rect(id).center); sleep(80) }
            case .type(let text):
                for c in text { backend.type(c); sleep(keyIntervalMs) }
            case let .key(k, command):
                backend.key(k, command: command); sleep(keyIntervalMs)
            case let .scrollIntoView(id, container):
                try scrollIntoView(id, container: container)
            case let .drag(id, to):
                let from = try rect(id).center
                let dest = try rect(to).center
                backend.move(to: from); sleep(40)
                backend.mouseDown(at: from); sleep(60)
                let n = 16
                for i in 1...n {
                    let t = Double(i) / Double(n)
                    backend.drag(to: PGPoint(x: from.x + (dest.x - from.x) * t, y: from.y + (dest.y - from.y) * t))
                    sleep(16)
                }
                sleep(60)
                backend.mouseUp(at: dest); sleep(150)
            case .sleep(let ms):
                sleep(ms)
            }
        }
    }

    /// Scrolls toward later rows until `id` is fully inside `container`. Detects an inverted wheel
    /// (natural scrolling) from the offset change and flips direction.
    func scrollIntoView(_ id: String, container: String) throws {
        var direction = -1.0
        var noProgress = 0
        for _ in 0..<400 {
            let s = try waitState(5000, "state") { _ in true }
            guard let c = s.elements[container] else { throw DriverFailure("container \(container) not visible") }
            if let r = s.elements[id], c.contains(r) { return }
            let before = s.scrollOffsetY ?? 0
            backend.scroll(dy: direction * 60, at: c.center)
            sleep(60)
            let after = readState()?.scrollOffsetY ?? before
            if after <= before {
                noProgress += 1
                if noProgress >= 2 { direction = -direction; noProgress = 0 }
            } else {
                noProgress = 0
            }
        }
        throw DriverFailure("could not scroll \(id) into view")
    }
}
