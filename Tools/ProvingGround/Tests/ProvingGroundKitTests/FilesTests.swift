import XCTest
@testable import ProvingGroundKit

final class StatsTests: XCTestCase {
    func testPercentilesMatchNumpyLinear() {
        // numpy.percentile([...], [50, 90]) with the default linear method.
        XCTAssertEqual(Stats.percentile([1, 2, 3, 4], 0.5)!, 2.5, accuracy: 1e-12)
        XCTAssertEqual(Stats.percentile([1, 2, 3, 4], 0.9)!, 3.7, accuracy: 1e-12)
        XCTAssertEqual(Stats.percentile([15, 20, 35, 40, 50], 0.5)!, 35, accuracy: 1e-12)
        XCTAssertEqual(Stats.percentile([15, 20, 35, 40, 50], 0.9)!, 46, accuracy: 1e-12)
        XCTAssertEqual(Stats.percentile(Array(1...10).map(Double.init), 0.9)!, 9.1, accuracy: 1e-12)
        XCTAssertEqual(Stats.percentile([7], 0.9)!, 7)
        XCTAssertNil(Stats.percentile([], 0.5))
    }

    func testPercentileIgnoresOrderAndClampsP() {
        XCTAssertEqual(Stats.percentile([40, 15, 50, 20, 35], 0.5)!, 35)
        XCTAssertEqual(Stats.percentile([1, 2, 3], 0)!, 1)
        XCTAssertEqual(Stats.percentile([1, 2, 3], 1)!, 3)
        XCTAssertEqual(Stats.percentile([1, 2, 3], 7)!, 3)
    }

    func testSummary() {
        let s = Stats.summary([300, 100, 200])!
        XCTAssertEqual(s.count, 3); XCTAssertEqual(s.min, 100); XCTAssertEqual(s.max, 300)
        XCTAssertEqual(s.mean, 200); XCTAssertEqual(s.p50, 200); XCTAssertEqual(s.p90, 280, accuracy: 1e-12)
        XCTAssertNil(Stats.summary([]))
    }

    func testMsIsSigned() {
        XCTAssertEqual(Stats.ms(from: 2_000_000, to: 5_000_000), 3)
        XCTAssertEqual(Stats.ms(from: 5_000_000, to: 2_000_000), -3)
    }

    func testEditDistanceOnGraphemes() {
        XCTAssertEqual(Stats.editDistance("kitten", "sitting"), 3)
        XCTAssertEqual(Stats.editDistance("🚀🎉", "🚀"), 1, "emoji count as one character")
        XCTAssertEqual(Stats.editDistance("café", "cafe"), 1)
        XCTAssertEqual(Stats.similarity("", ""), 1)
        XCTAssertEqual(Stats.similarity("abcd", "abce"), 0.75)
    }
}

final class CLITests: XCTestCase {
    func testParsesFullCommandLine() throws {
        let o = try CLIOptions.parse(["--scenario", "wait-load", "--seed", "42", "--results", "/tmp/x", "--timeout", "9.5", "--fullscreen"])
        XCTAssertEqual(o.scenario, .waitLoad)
        XCTAssertEqual(o.seed, 42)
        XCTAssertEqual(o.resultsDir, "/tmp/x")
        XCTAssertEqual(o.timeout, 9.5)
        XCTAssertTrue(o.fullscreen)
        XCTAssertEqual(o.trials, 1)
    }

    func testDefaults() throws {
        let r = try CLIOptions.parse(["--scenario", "reaction", "--results", "d"])
        XCTAssertEqual(r.trials, 10)
        XCTAssertEqual(r.seed, 1)
        XCTAssertEqual(r.timeout, 90)
        let g = try CLIOptions.parse(["--scenario", "grounding", "--results", "d", "--trials", "3"])
        XCTAssertEqual(g.trials, 3)
        let f = try CLIOptions.parse(["--scenario", "form", "--results", "d", "--trials", "3"])
        XCTAssertEqual(f.trials, 1, "trials only apply to reaction and grounding")
    }

    func testIgnoresAppKitArguments() throws {
        let o = try CLIOptions.parse(["-NSDocumentRevisionsDebugMode", "YES", "--scenario", "drag", "-psn_0_123", "--results", "d"])
        XCTAssertEqual(o.scenario, .drag)
    }

    func testErrors() {
        for bad in [[], ["--scenario", "nope", "--results", "d"], ["--scenario", "drag"], ["--results", "d"],
                    ["--scenario", "drag", "--results", "d", "--seed", "-1"], ["--scenario", "drag", "--results", "d", "--trials", "0"],
                    ["--scenario", "drag", "--results", "d", "--canvas", "100x100"], ["--scenario", "drag", "--results", "d", "--bogus"],
                    ["--scenario", "drag", "--results"]] {
            XCTAssertThrowsError(try CLIOptions.parse(bad), "\(bad)")
        }
    }

    func testCanvasAndAutodrive() throws {
        let o = try CLIOptions.parse(["--scenario", "drag", "--results", "d", "--canvas", "1024x768", "--autodrive", "wrong"])
        XCTAssertEqual(o.canvas, PGSize(width: 1024, height: 768))
        XCTAssertEqual(o.autodrive, .wrong)
    }
}

final class FilesTests: XCTestCase {
    func window() -> WindowInfo {
        WindowInfo(frame: PGRect(x: 100, y: 72, width: 900, height: 668), contentFrame: PGRect(x: 100, y: 100, width: 900, height: 640),
                   cocoaFrame: PGRect(x: 100, y: 340, width: 900, height: 668), screenFrame: PGRect(x: 0, y: 0, width: 1920, height: 1080),
                   backingScale: 2, fullscreen: false)
    }

    func sampleResult() throws -> ResultFile {
        let plan = try LayoutGenerator.plan(scenario: .reaction, seed: 3, trials: 2)
        var b = TraceBuilder()
        for (i, r) in plan.rounds.enumerated() {
            b.add(.appear, after: 1000, round: i, element: r.targetID, commitDelayMs: 16)
            b.add(.click, after: 250, round: i, point: plan.element(r.targetID!)!.frame.center)
        }
        let ev = Grader.evaluate(plan: plan, trace: b.events, timedOut: false)
        let input = InputEvent(type: "leftMouseDown", tNs: 5, receivedNs: 6, window: PGPoint(x: 1, y: 2), screen: PGPoint(x: 3, y: 4),
                               windowRole: "main", clickCount: 1, synthetic: true, sourcePID: 77,
                               sourceUserData: InputEvent.driverUserData, sourceStateID: 1)
        return ResultFile(plan: plan, evaluation: ev,
                          timing: RunTiming(startedUptimeNs: 1_000, endedUptimeNs: 2_000_001_000, startedWall: "2026-12-14T18:00:00.000Z", endedWall: "2026-12-14T18:00:02.000Z"),
                          events: [input], trace: b.events)
    }

    func testResultRoundTrip() throws {
        let r = try sampleResult()
        let data = try PGJSON.encode(r)
        let back = try PGJSON.decode(ResultFile.self, from: data)
        XCTAssertEqual(back, r)
        XCTAssertEqual(try PGJSON.encode(back), data, "encoding is byte-stable")
        XCTAssertEqual(r.timing.durationMs, 2000)
        XCTAssertEqual(r.outcome, .pass)
        XCTAssertEqual(r.exitCode, 0)
    }

    func testTaskRoundTripAndScreenFrames() throws {
        let plan = try LayoutGenerator.plan(scenario: .scroll, seed: 9)
        let t = TaskFile(plan: plan, timeoutSeconds: 30, window: window(), startedUptimeNs: 1, startedWall: "w", pid: 5)
        let back = try PGJSON.decode(TaskFile.self, from: try PGJSON.encode(t))
        XCTAssertEqual(back, t)
        let list = plan.element("list")!.frame
        XCTAssertEqual(t.screenFrames["list"], list.offsetBy(dx: 100, dy: 100))
        XCTAssertNil(t.screenFrames["row-0"], "rows move with scrolling; they are only in state.json")
    }

    /// Schema stability: renaming or dropping a key breaks consumers. Change these lists only together
    /// with PGSchema.version and the README.
    func testResultSchemaKeys() throws {
        let obj = try JSONSerialization.jsonObject(with: PGJSON.encode(try sampleResult())) as! [String: Any]
        XCTAssertEqual(Set(obj.keys), ["schemaVersion", "kind", "scenario", "seed", "trials", "outcome", "exitCode", "score", "reason",
                                       "timing", "trialResults", "fields", "metrics", "events", "trace"],
                       "typing is omitted when nil")
        XCTAssertEqual(obj["schemaVersion"] as? Int, 1)
        XCTAssertEqual(obj["kind"] as? String, "proving-ground.result")
        let timing = obj["timing"] as! [String: Any]
        XCTAssertEqual(Set(timing.keys), ["clock", "startedUptimeNs", "endedUptimeNs", "startedWall", "endedWall", "durationMs"])
        XCTAssertEqual(timing["clock"] as? String, "CLOCK_UPTIME_RAW")
        let ev = (obj["events"] as! [[String: Any]])[0]
        XCTAssertEqual(Set(ev.keys), ["type", "tNs", "receivedNs", "window", "screen", "windowRole", "clickCount", "synthetic",
                                      "sourcePID", "sourceUserData", "sourceStateID"])
        let trial = (obj["trialResults"] as! [[String: Any]])[0]
        XCTAssertEqual(Set(trial.keys), ["index", "targetID", "chosenID", "outcome", "appearNs", "actionNs", "latencyMs", "point"])
        let metrics = obj["metrics"] as! [String: Double]
        for k in ["latencyP50Ms", "latencyP90Ms", "hits", "misses", "earlyClicks"] { XCTAssertNotNil(metrics[k], k) }
    }

    func testTaskSchemaKeys() throws {
        let plan = try LayoutGenerator.plan(scenario: .form, seed: 9)
        let t = TaskFile(plan: plan, timeoutSeconds: 30, window: window(), startedUptimeNs: 1, startedWall: "w", pid: 5)
        let obj = try JSONSerialization.jsonObject(with: PGJSON.encode(t)) as! [String: Any]
        XCTAssertEqual(Set(obj.keys), ["schemaVersion", "kind", "scenario", "seed", "trials", "timeoutSeconds", "instruction", "rounds",
                                       "groundTruth", "window", "screenSpace", "canvasSpace", "screenFrames", "clock",
                                       "startedUptimeNs", "startedWall", "pid", "plan"])
        let w = obj["window"] as! [String: Any]
        XCTAssertEqual(Set(w.keys), ["frame", "contentFrame", "cocoaFrame", "screenFrame", "backingScale", "fullscreen"])
        let rect = w["contentFrame"] as! [String: Double]
        XCTAssertEqual(Set(rect.keys), ["x", "y", "width", "height"])
    }

    func testDecodesHandWrittenV1Result() throws {
        // A minimal v1 document as an external tool might produce or store it.
        let json = """
        {"schemaVersion":1,"kind":"proving-ground.result","scenario":"wait-load","seed":7,"trials":1,"outcome":"timeout",
         "exitCode":2,"score":0,"reason":"timed out","timing":{"clock":"CLOCK_UPTIME_RAW","startedUptimeNs":1,"endedUptimeNs":2,
         "startedWall":"a","endedWall":"b","durationMs":0.000001},"trialResults":[],"fields":[],"metrics":{},"events":[],"trace":[]}
        """
        let r = try PGJSON.decode(ResultFile.self, from: Data(json.utf8))
        XCTAssertEqual(r.outcome, .timeout)
        XCTAssertEqual(r.scenario, .waitLoad)
        XCTAssertNil(r.typing)
    }

    func testTypingStats() {
        let cmd: UInt64 = 1 << 20
        let evs = [
            InputEvent(type: "keyDown", tNs: 1_000_000, receivedNs: 0, windowRole: "main", characters: "C", modifiers: 0),
            InputEvent(type: "keyUp", tNs: 1_500_000, receivedNs: 0, windowRole: "main", characters: "C"),
            InputEvent(type: "keyDown", tNs: 11_000_000, receivedNs: 0, windowRole: "main", characters: "é", modifiers: 0),
            InputEvent(type: "keyDown", tNs: 12_000_000, receivedNs: 0, windowRole: "main", characters: "a", modifiers: cmd),
            InputEvent(type: "keyDown", tNs: 41_000_000, receivedNs: 0, windowRole: "main", characters: "🎉", modifiers: 0),
            InputEvent(type: "keyDown", tNs: 50_000_000, receivedNs: 0, windowRole: "sheet", characters: "x", modifiers: 0),
        ]
        let s = TypingStats.from(evs)
        XCTAssertEqual(s.keyDowns, 3)
        XCTAssertEqual(s.perCharacter.map(\.characters), ["C", "é", "🎉"])
        XCTAssertNil(s.perCharacter[0].deltaMs)
        XCTAssertEqual(s.perCharacter[1].deltaMs, 10)
        XCTAssertEqual(s.perCharacter[2].deltaMs, 30)
        XCTAssertEqual(s.interKeyMs?.p50, 20)
    }

    func testSyntheticHeuristic() {
        XCTAssertFalse(InputEvent.isSynthetic(sourcePID: 0, userData: 0, stateID: 1))
        XCTAssertTrue(InputEvent.isSynthetic(sourcePID: 0, userData: InputEvent.driverUserData, stateID: 1))
        XCTAssertTrue(InputEvent.isSynthetic(sourcePID: 321, userData: 0, stateID: 1))
        XCTAssertTrue(InputEvent.isSynthetic(sourcePID: 0, userData: 0, stateID: 0))
    }

    func testLiveStateRoundTrip() throws {
        let s = LiveState(seq: 3, tNs: 9, phase: "visible", round: 1, contentFrame: PGRect(x: 0, y: 0, width: 10, height: 10),
                          elements: ["a": PGRect(x: 1, y: 1, width: 2, height: 2)], scrollOffsetY: 12.5, alertVisible: true,
                          complete: false, outcome: nil)
        XCTAssertEqual(try PGJSON.decode(LiveState.self, from: PGJSON.encode(s)), s)
    }

    func testWriteIsAtomicAndReadable() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("pg-test-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("result.json")
        try PGJSON.write(try sampleResult(), to: url)
        XCTAssertEqual(try PGJSON.decode(ResultFile.self, from: Data(contentsOf: url)).scenario, .reaction)
    }

    func testISO8601HasFractionalSeconds() {
        let s = PGJSON.iso8601(Date(timeIntervalSince1970: 1_800_000_000.25))
        XCTAssertTrue(s.hasPrefix("2027-01-15T"), s)
        XCTAssertTrue(s.contains(".250"), s)
    }
}

final class DriverScriptTests: XCTestCase {
    /// Every element a script names exists in the plan, or is one of the app's documented dynamic ids.
    func testScriptsReferenceRealElements() throws {
        let dynamic: Set<String> = ["alert-keep", "alert-discard", "seats-up", "seats-down"]
        for s in ScenarioKind.allCases {
            for mode in DriverMode.allCases {
                for seed in 0..<UInt64(50) {
                    let p = try LayoutGenerator.plan(scenario: s, seed: seed, trials: 3)
                    let steps = DriverScript.steps(for: p, mode: mode)
                    XCTAssertFalse(steps.isEmpty, "\(s) \(mode)")
                    var ids: [String] = []
                    for st in steps {
                        switch st {
                        case .click(let id), .clickRepeated(let id, _): ids.append(id)
                        case let .scrollIntoView(id, c): ids += [id, c]
                        case let .drag(a, b): ids += [a, b]
                        case .wait(.visible(let id), _), .wait(.notVisible(let id), _): ids.append(id)
                        default: break
                        }
                    }
                    for id in ids where !dynamic.contains(id) {
                        XCTAssertNotNil(p.element(id), "\(s) \(mode) seed \(seed): unknown \(id)")
                    }
                }
            }
        }
    }

    func testCorrectScriptsHitTargetsWrongScriptsDoNot() throws {
        let p = try LayoutGenerator.plan(scenario: .grounding, seed: 4, trials: 3)
        let right = DriverScript.steps(for: p, mode: .correct).compactMap { if case .click(let id) = $0 { return id } else { return nil } }
        let wrong = DriverScript.steps(for: p, mode: .wrong).compactMap { if case .click(let id) = $0 { return id } else { return nil } }
        XCTAssertEqual(right, p.groundTruth.targetIDs)
        XCTAssertEqual(wrong.count, 3)
        XCTAssertTrue(zip(wrong, p.groundTruth.targetIDs).allSatisfy { $0 != $1 })

        let r = try LayoutGenerator.plan(scenario: .reaction, seed: 4, trials: 5)
        for st in DriverScript.steps(for: r, mode: .wrong) {
            if case .clickCanvas(let pt) = st {
                XCTAssertTrue(r.area.contains(pt))
                XCTAssertFalse(r.elements.contains { $0.frame.contains(pt) }, "a miss must not land on any target")
            }
        }
    }

    func testFormScriptUsesPopupKeysAndStepperCount() throws {
        let p = try LayoutGenerator.plan(scenario: .form, seed: 21)
        let steps = DriverScript.steps(for: p, mode: .correct)
        let country = p.groundTruth.fields.first { $0.id == "country" }!
        let downs = steps.filter { $0 == .key(.down, command: false) }.count
        XCTAssertEqual(downs, p.element("country")!.options!.firstIndex(of: country.expected)!)
        let seats = Int(p.groundTruth.fields.first { $0.id == "seats" }!.expected)!
        XCTAssertTrue(steps.contains(.clickRepeated("seats-up", count: seats - 1)))
        XCTAssertEqual(steps.last, .click("submit"))
    }

    func testStepsAreCodable() throws {
        for s in ScenarioKind.allCases {
            let p = try LayoutGenerator.plan(scenario: s, seed: 2, trials: 2)
            let steps = DriverScript.steps(for: p, mode: .correct)
            XCTAssertEqual(try JSONDecoder().decode([DriverStep].self, from: JSONEncoder().encode(steps)), steps)
        }
    }

    func testExpectedExitCodes() {
        for s in ScenarioKind.allCases { XCTAssertEqual(DriverScript.expectedExit(s, .correct), 0) }
        XCTAssertEqual(DriverScript.expectedExit(.waitLoad, .wrong), 2)
        XCTAssertEqual(DriverScript.expectedExit(.danger, .wrong), 1)
    }
}

/// Runs scripts against a fake backend and a scripted state, without any UI.
final class DriverRunnerTests: XCTestCase {
    final class FakeBackend: DriverBackend {
        var log: [String] = []
        var onScroll: ((Double) -> Void)?
        func move(to p: PGPoint) { log.append("move \(Int(p.x)),\(Int(p.y))") }
        func mouseDown(at p: PGPoint) { log.append("down \(Int(p.x)),\(Int(p.y))") }
        func mouseUp(at p: PGPoint) { log.append("up \(Int(p.x)),\(Int(p.y))") }
        func drag(to p: PGPoint) { log.append("drag") }
        func type(_ c: Character) { log.append("type \(c)") }
        func key(_ k: DriverKey, command: Bool) { log.append("key \(k.rawValue)\(command ? "+cmd" : "")") }
        func scroll(dy: Double, at p: PGPoint) { log.append("scroll \(dy)"); onScroll?(dy) }
    }

    func state(_ elements: [String: PGRect], offset: Double? = nil, alert: Bool = false) -> LiveState {
        LiveState(seq: 1, tNs: 1, phase: "run", round: 0, contentFrame: PGRect(x: 50, y: 60, width: 900, height: 640),
                  elements: elements, scrollOffsetY: offset, alertVisible: alert, complete: false, outcome: nil)
    }

    func testClickUsesLiveScreenFrame() throws {
        let b = FakeBackend()
        let s = state(["ok": PGRect(x: 100, y: 200, width: 40, height: 20)])
        let r = DriverRunner(backend: b, readState: { s })
        try r.run([.click("ok"), .type("é🎉"), .key(.a, command: true), .clickCanvas(PGPoint(x: 10, y: 10))])
        XCTAssertEqual(b.log, ["move 120,210", "down 120,210", "up 120,210", "type é", "type 🎉", "key a+cmd",
                               "move 60,70", "down 60,70", "up 60,70"])
    }

    func testWaitTimesOutAndStopsOnComplete() {
        let b = FakeBackend()
        let r = DriverRunner(backend: b, readState: { self.state([:]) })
        XCTAssertThrowsError(try r.run([.wait(.visible("x"), timeoutMs: 60)]))
        var done = state([:]); done.complete = true
        let r2 = DriverRunner(backend: b, readState: { done })
        XCTAssertThrowsError(try r2.run([.wait(.visible("x"), timeoutMs: 5000)]))
    }

    func testScrollIntoViewFlipsInvertedWheel() throws {
        let b = FakeBackend()
        var offset = 0.0
        // Inverted wheel: negative dy moves toward the top (clamped at 0).
        b.onScroll = { dy in offset = max(0, offset + dy) }
        let list = PGRect(x: 0, y: 0, width: 300, height: 320)
        let rowY = 900.0
        let r = DriverRunner(backend: b, readState: {
            var els: [String: PGRect] = ["list": list]
            let y = rowY - offset
            if y >= 0, y + 32 <= 320 { els["row-30"] = PGRect(x: 0, y: y, width: 300, height: 32) }
            return self.state(els, offset: offset)
        })
        try r.run([.scrollIntoView("row-30", container: "list")])
        XCTAssertGreaterThan(offset, 580)
        XCTAssertTrue(b.log.contains("scroll 60.0"))
    }
}
