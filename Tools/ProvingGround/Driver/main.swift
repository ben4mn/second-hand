// pg-driver: drives a running Proving Ground scenario with synthetic CGEvents.
// Reads <results>/task.json, then follows DriverScript for the chosen mode, finding elements
// through <results>/state.json. Needs permission to post events (Accessibility for the process
// that runs it: Terminal, sshd-keygen-wrapper, a CI agent...). `pg-driver --check` tells you.
import ApplicationServices
import CoreGraphics
import Foundation
import ProvingGroundKit

func fail(_ msg: String, _ code: Int32) -> Never {
    FileHandle.standardError.write(Data("pg-driver: \(msg)\n".utf8))
    exit(code)
}

let usage = """
usage: pg-driver --results <dir> [--mode correct|wrong] [--dry-run] [--key-interval <ms>] [--quiet]
       pg-driver --check [--prompt]
exit codes: 0 script ran, 1 no event-post permission (--check), 3 usage, 4 script failed
"""

var results: String?
var mode = DriverMode.correct
var dryRun = false
var check = false
var prompt = false
var quiet = false
var keyInterval = 25
var args = Array(CommandLine.arguments.dropFirst())
while !args.isEmpty {
    let a = args.removeFirst()
    switch a {
    case "--results": results = args.isEmpty ? nil : args.removeFirst()
    case "--mode":
        guard !args.isEmpty, let m = DriverMode(rawValue: args.removeFirst()) else { fail("bad --mode\n\(usage)", 3) }
        mode = m
    case "--dry-run": dryRun = true
    case "--check": check = true
    case "--prompt": prompt = true
    case "--quiet": quiet = true
    case "--key-interval":
        guard !args.isEmpty, let v = Int(args.removeFirst()) else { fail("bad --key-interval", 3) }
        keyInterval = v
    case "-h", "--help": print(usage); exit(0)
    default: fail("unknown argument \(a)\n\(usage)", 3)
    }
}

if check {
    if prompt { _ = CGRequestPostEventAccess() }
    let post = CGPreflightPostEventAccess()
    print("postEventAccess=\(post) accessibilityTrusted=\(AXIsProcessTrusted())")
    exit(post ? 0 : 1)
}

guard let results else { fail("--results is required\n\(usage)", 3) }
let dir = URL(fileURLWithPath: results, isDirectory: true)
let taskURL = dir.appendingPathComponent("task.json")
let stateURL = dir.appendingPathComponent("state.json")

// Wait for the app to write task.json.
var task: TaskFile?
let deadline = Date().addingTimeInterval(20)
while task == nil && Date() < deadline {
    if let d = try? Data(contentsOf: taskURL) { task = try? PGJSON.decode(TaskFile.self, from: d) }
    if task == nil { usleep(50_000) }
}
guard let task else { fail("no task.json in \(dir.path) after 20 s", 4) }

let steps = DriverScript.steps(for: task.plan, mode: mode)
if dryRun {
    let enc = JSONEncoder()
    enc.outputFormatting = [.prettyPrinted, .sortedKeys]
    print(String(data: try enc.encode(steps), encoding: .utf8)!)
    exit(0)
}
if !CGPreflightPostEventAccess() {
    FileHandle.standardError.write(Data("pg-driver: warning: this process may not post events (no Accessibility grant); events may be dropped\n".utf8))
}

final class CGBackend: DriverBackend {
    let src = CGEventSource(stateID: .hidSystemState)

    func post(_ e: CGEvent?) {
        guard let e else { return }
        e.setIntegerValueField(.eventSourceUserData, value: InputEvent.driverUserData)
        e.post(tap: .cghidEventTap)
    }

    func pt(_ p: PGPoint) -> CGPoint { CGPoint(x: p.x, y: p.y) }

    func mouse(_ t: CGEventType, _ p: PGPoint) {
        let e = CGEvent(mouseEventSource: src, mouseType: t, mouseCursorPosition: pt(p), mouseButton: .left)
        if t == .leftMouseDown || t == .leftMouseUp { e?.setIntegerValueField(.mouseEventClickState, value: 1) }
        post(e)
    }

    func move(to p: PGPoint) { mouse(.mouseMoved, p) }
    func mouseDown(at p: PGPoint) { mouse(.leftMouseDown, p) }
    func mouseUp(at p: PGPoint) { mouse(.leftMouseUp, p) }
    func drag(to p: PGPoint) { mouse(.leftMouseDragged, p) }

    func type(_ c: Character) {
        if c == "\n" { key(.returnKey, command: false); return }
        let u = Array(String(c).utf16)
        for down in [true, false] {
            let e = CGEvent(keyboardEventSource: src, virtualKey: 0, keyDown: down)
            e?.flags = []
            e?.keyboardSetUnicodeString(stringLength: u.count, unicodeString: u)
            post(e)
        }
    }

    func key(_ k: DriverKey, command: Bool) {
        let code: CGKeyCode
        switch k {
        case .returnKey: code = 36
        case .down: code = 125
        case .up: code = 126
        case .tab: code = 48
        case .escape: code = 53
        case .a: code = 0
        }
        for down in [true, false] {
            let e = CGEvent(keyboardEventSource: src, virtualKey: code, keyDown: down)
            e?.flags = command ? .maskCommand : []
            post(e)
        }
    }

    func scroll(dy: Double, at p: PGPoint) {
        let e = CGEvent(scrollWheelEvent2Source: src, units: .pixel, wheelCount: 1, wheel1: Int32(dy), wheel2: 0, wheel3: 0)
        e?.location = pt(p)
        post(e)
    }
}

let runner = DriverRunner(backend: CGBackend(), readState: {
    guard let d = try? Data(contentsOf: stateURL) else { return nil }
    return try? PGJSON.decode(LiveState.self, from: d)
}, log: { if !quiet { print("pg-driver: \($0)") } })
runner.keyIntervalMs = keyInterval
do {
    try runner.run(steps)
    if !quiet { print("pg-driver: script finished (\(task.scenario.rawValue), \(mode.rawValue))") }
} catch {
    fail("script failed: \(error)", 4)
}
