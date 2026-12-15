import AppKit
import ProvingGroundKit

final class PGWindow: NSWindow {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { true }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    let options: CLIOptions
    let recorder = Recorder()
    let resultsURL: URL
    var plan: TaskPlan!
    var window: PGWindow!
    var runner: ScenarioRunner!
    var startNs: UInt64 = 0
    var startWall = Date()
    var finished = false
    var timeoutTimer: Timer?
    var autodriver: AutoDriver?

    init(options: CLIOptions) {
        self.options = options
        resultsURL = URL(fileURLWithPath: options.resultsDir, isDirectory: true)
        super.init()
    }

    func fatal(_ msg: String) -> Never {
        FileHandle.standardError.write(Data("error: \(msg)\n".utf8))
        exit(3)
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        do {
            try FileManager.default.createDirectory(at: resultsURL, withIntermediateDirectories: true)
            for f in ["task.json", "result.json", "state.json"] {
                try? FileManager.default.removeItem(at: resultsURL.appendingPathComponent(f))
            }
        } catch {
            fatal("cannot create results dir: \(error)")
        }
        buildMenu()
        guard let screen = NSScreen.main ?? NSScreen.screens.first else { fatal("no screen (is there a GUI session?)") }
        let canvas: PGSize
        if let c = options.canvas {
            canvas = c
        } else if options.fullscreen {
            canvas = PGSize(width: Double(screen.visibleFrame.width), height: Double(screen.visibleFrame.height))
        } else {
            canvas = CLIOptions.defaultCanvas
        }
        do {
            plan = try LayoutGenerator.plan(scenario: options.scenario, seed: options.seed, trials: options.trials, canvas: canvas)
        } catch {
            fatal("\(error)")
        }

        let size = NSSize(width: canvas.width, height: canvas.height)
        if options.fullscreen {
            window = PGWindow(contentRect: NSRect(origin: screen.visibleFrame.origin, size: size), styleMask: [.borderless],
                              backing: .buffered, defer: false)
        } else {
            window = PGWindow(contentRect: NSRect(origin: .zero, size: size), styleMask: [.titled, .closable, .miniaturizable],
                              backing: .buffered, defer: false)
            window.center()
        }
        window.title = "Proving Ground — \(options.scenario.rawValue) (seed \(options.seed))"
        window.isReleasedWhenClosed = false
        window.level = .floating
        window.acceptsMouseMovedEvents = true
        window.collectionBehavior = [.moveToActiveSpace]

        recorder.mainWindow = window
        runner = ScenarioRunner(plan: plan, window: window, recorder: recorder, resultsURL: resultsURL)
        runner.onComplete = { [weak self] e in self?.finish(e) }
        runner.build()
        recorder.canvas = runner.canvas

        window.makeKeyAndOrderFront(nil)
        window.orderFrontRegardless()
        NSApp.activate()
        DispatchQueue.main.async { self.start() }
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        // Closing the window or quitting counts as giving up: grade it like a timeout, so result.json exists.
        // The graded exit code is delivered by finish(), so cancel AppKit's own exit(0).
        if !finished { timedOut() }
        return finished ? .terminateCancel : .terminateNow
    }

    func windowInfo() -> WindowInfo {
        let content = window.contentRect(forFrameRect: window.frame)
        let f = window.frame
        return WindowInfo(frame: quartz(f), contentFrame: quartz(content),
                          cocoaFrame: PGRect(x: Double(f.minX), y: Double(f.minY), width: Double(f.width), height: Double(f.height)),
                          screenFrame: quartz((window.screen ?? NSScreen.screens[0]).frame),
                          backingScale: Double(window.backingScaleFactor), fullscreen: options.fullscreen)
    }

    func start() {
        startNs = uptimeNs()
        startWall = Date()
        let task = TaskFile(plan: plan, timeoutSeconds: options.timeout, window: windowInfo(), startedUptimeNs: startNs,
                            startedWall: PGJSON.iso8601(startWall), pid: getpid())
        do {
            try PGJSON.write(task, to: resultsURL.appendingPathComponent("task.json"))
        } catch {
            fatal("cannot write task.json: \(error)")
        }
        recorder.add(TraceEvent(kind: .start, tNs: startNs))
        runner.windowInfo = { [weak self] in self?.windowInfo() }
        runner.start()
        timeoutTimer = Timer.scheduledTimer(withTimeInterval: options.timeout, repeats: false) { [weak self] _ in self?.timedOut() }
        if let mode = options.autodrive {
            autodriver = AutoDriver(plan: plan, mode: mode, recorder: recorder, stateURL: resultsURL.appendingPathComponent("state.json"))
            autodriver?.start()
        }
    }

    func timedOut() {
        guard !finished else { return }
        runner.timeOut()
    }

    func finish(_ e: Evaluation) {
        guard !finished else { return }
        finished = true
        timeoutTimer?.invalidate()
        let endNs = uptimeNs()
        let timing = RunTiming(startedUptimeNs: startNs, endedUptimeNs: endNs, startedWall: PGJSON.iso8601(startWall),
                               endedWall: PGJSON.iso8601(Date()))
        let result = ResultFile(plan: plan, evaluation: e, timing: timing, events: recorder.inputs, trace: recorder.trace)
        do {
            try PGJSON.write(result, to: resultsURL.appendingPathComponent("result.json"))
        } catch {
            fatal("cannot write result.json: \(error)")
        }
        runner.markComplete(result.outcome)
        print("proving-ground \(plan.scenario.rawValue) seed=\(plan.seed): \(result.outcome.rawValue) (score \(String(format: "%.2f", result.score))) — \(result.reason)")
        let code = result.exitCode
        // Let the final frame and state.json land, then quit with the graded exit code.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) { exit(code) }
    }

    func buildMenu() {
        let main = NSMenu()
        let appItem = NSMenuItem()
        let appMenu = NSMenu()
        appMenu.addItem(withTitle: "Quit Proving Ground", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        appItem.submenu = appMenu
        main.addItem(appItem)
        let editItem = NSMenuItem()
        let edit = NSMenu(title: "Edit")
        edit.addItem(withTitle: "Undo", action: Selector(("undo:")), keyEquivalent: "z")
        edit.addItem(withTitle: "Redo", action: Selector(("redo:")), keyEquivalent: "Z")
        edit.addItem(.separator())
        edit.addItem(withTitle: "Cut", action: #selector(NSText.cut(_:)), keyEquivalent: "x")
        edit.addItem(withTitle: "Copy", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        edit.addItem(withTitle: "Paste", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        edit.addItem(withTitle: "Select All", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
        editItem.submenu = edit
        main.addItem(editItem)
        NSApp.mainMenu = main
    }
}
