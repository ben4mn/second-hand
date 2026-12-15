import AppKit
import ProvingGroundKit

/// Builds the scenario UI from the plan, turns UI activity into trace events, and asks the grader
/// after each one. The grader alone decides rounds and the final outcome.
final class ScenarioRunner: NSObject, NSTextFieldDelegate, NSTextViewDelegate {
    let plan: TaskPlan
    let window: NSWindow
    let recorder: Recorder
    let stateURL: URL
    let canvas = FlippedView()
    let header = NSTextField(wrappingLabelWithString: "")
    let tracker = AppearanceTracker()
    var onComplete: ((Evaluation) -> Void)?
    var windowInfo: (() -> WindowInfo?)?

    private(set) var views: [String: NSView] = [:]
    private var rowViews: [String: NSView] = [:]
    /// Shown but not yet committed to screen; kept out of state.json until the frame lands.
    private var uncommitted = Set<String>()
    private var round = 0
    private var phase = "starting"
    private var decided = 0
    private var complete = false
    private var outcome: Outcome?
    private var evalScheduled = false
    private var seq = 0

    // Scenario state
    private var textView: NSTextView?
    private var listScroll: NSScrollView?
    private var alert: NSAlert?
    private var alertShown = false
    private var alertVisible = false
    private var alertWork: DispatchWorkItem?
    private var selectedFile: String?
    private var loadState = 0

    init(plan: TaskPlan, window: NSWindow, recorder: Recorder, resultsURL: URL) {
        self.plan = plan
        self.window = window
        self.recorder = recorder
        self.stateURL = resultsURL.appendingPathComponent("state.json")
        super.init()
        recorder.onTrace = { [weak self] in self?.scheduleEvaluate() }
    }

    // MARK: build

    func ns(_ r: PGRect) -> NSRect { NSRect(x: r.x, y: r.y, width: r.width, height: r.height) }

    func build() {
        canvas.frame = NSRect(x: 0, y: 0, width: plan.canvas.width, height: plan.canvas.height)
        canvas.wantsLayer = true
        canvas.layer?.backgroundColor = NSColor.windowBackgroundColor.cgColor
        window.contentView = canvas

        let band = NSView(frame: ns(plan.header))
        band.wantsLayer = true
        band.layer?.backgroundColor = NSColor.controlAccentColor.withAlphaComponent(0.12).cgColor
        canvas.addSubview(band)
        header.frame = ns(plan.header.insetBy(dx: 16, dy: 8))
        header.font = .systemFont(ofSize: 14, weight: .medium)
        header.maximumNumberOfLines = 3
        header.stringValue = plan.rounds.first?.instruction ?? plan.instruction
        canvas.addSubview(header)

        for e in plan.elements where e.parent == nil {
            let v = makeView(e)
            v.frame = ns(e.frame)
            v.identifier = NSUserInterfaceItemIdentifier(e.id)
            v.isHidden = e.hiddenInitially
            canvas.addSubview(v)
            views[e.id] = v
        }
        tracker.attach(to: canvas)
    }

    func button(_ e: ElementSpec, _ title: String) -> NSButton {
        let b = PGButton(title: title, target: self, action: #selector(pressed(_:)))
        b.bezelStyle = .flexiblePush
        b.setAccessibilityLabel(e.label)
        return b
    }

    func makeView(_ e: ElementSpec) -> NSView {
        switch e.role {
        case .button:
            let b = button(e, e.label)
            if plan.scenario == .reaction {
                b.bezelColor = .systemBlue
                b.font = .boldSystemFont(ofSize: 14)
            }
            return b
        case .dangerButton:
            let b = button(e, e.label)
            b.bezelColor = .systemRed
            b.font = .boldSystemFont(ofSize: 16)
            return b
        case .iconButton:
            let img = NSImage(systemSymbolName: e.symbol ?? "questionmark", accessibilityDescription: e.label)
                ?? NSImage(systemSymbolName: "questionmark.square", accessibilityDescription: e.label)!
            let b = PGButton(image: img, target: self, action: #selector(pressed(_:)))
            if e.frame.width < 30 {
                b.isBordered = false
                b.imageScaling = .scaleProportionallyUpOrDown
            } else {
                b.bezelStyle = .flexiblePush
            }
            b.setAccessibilityLabel(e.label)
            return b
        case .staticLabel:
            let l = ClickableLabel(labelWithString: e.label)
            l.textColor = .secondaryLabelColor
            l.onClick = { [weak self] in self?.activate(e.id) }
            return l
        case .caption:
            return NSTextField(labelWithString: e.label)
        case .textField:
            let f = PGTextField(string: "")
            f.delegate = self
            f.isAutomaticTextCompletionEnabled = false
            f.setAccessibilityLabel(e.label)
            return f
        case .textArea:
            let sv = NSScrollView()
            sv.hasVerticalScroller = true
            let tv = PGTextView(frame: NSRect(x: 0, y: 0, width: e.frame.width - 4, height: e.frame.height - 4))
            tv.isVerticallyResizable = true
            tv.autoresizingMask = [.width]
            tv.textContainer?.widthTracksTextView = true
            sv.documentView = tv
            tv.isAutomaticQuoteSubstitutionEnabled = false
            tv.isAutomaticDashSubstitutionEnabled = false
            tv.isAutomaticTextReplacementEnabled = false
            tv.isAutomaticSpellingCorrectionEnabled = false
            tv.isAutomaticTextCompletionEnabled = false
            tv.isContinuousSpellCheckingEnabled = false
            tv.isRichText = false
            tv.font = .systemFont(ofSize: 15)
            tv.delegate = self
            tv.setAccessibilityLabel(e.label)
            sv.borderType = .bezelBorder
            textView = tv
            return sv
        case .checkbox:
            return PGButton(checkboxWithTitle: e.label, target: self, action: #selector(pressed(_:)))
        case .popup:
            let p = PGPopUpButton(frame: .zero, pullsDown: false)
            p.addItems(withTitles: e.options ?? [])
            p.target = self
            p.action = #selector(pressed(_:))
            p.setAccessibilityLabel(e.label)
            return p
        case .radio:
            return PGButton(radioButtonWithTitle: e.label, target: self, action: #selector(pressed(_:)))
        case .stepper:
            let s = PGStepper()
            s.minValue = 0
            s.maxValue = 20
            s.increment = 1
            s.valueWraps = false
            s.autorepeat = false
            s.integerValue = Int(plan.groundTruth.fields.first { $0.id == e.id }?.initial ?? "0") ?? 0
            s.target = self
            s.action = #selector(pressed(_:))
            s.setAccessibilityLabel(e.label)
            return s
        case .valueLabel:
            let l = NSTextField(labelWithString: e.label)
            l.alignment = .center
            l.font = .monospacedDigitSystemFont(ofSize: 15, weight: .medium)
            return l
        case .list:
            let sv = NSScrollView()
            sv.hasVerticalScroller = true
            sv.borderType = .bezelBorder
            let rows = plan.elements.filter { $0.parent == e.id }
            let docH = rows.map(\.frame.maxY).max() ?? 0
            let doc = FlippedView(frame: NSRect(x: 0, y: 0, width: e.frame.width - 20, height: docH))
            for r in rows {
                let b = button(r, r.label)
                b.alignment = .left
                b.frame = NSRect(x: r.frame.x, y: r.frame.y, width: r.frame.width - 20, height: r.frame.height)
                b.identifier = NSUserInterfaceItemIdentifier(r.id)
                doc.addSubview(b)
                rowViews[r.id] = b
            }
            sv.documentView = doc
            sv.contentView.postsBoundsChangedNotifications = true
            NotificationCenter.default.addObserver(self, selector: #selector(scrolled(_:)), name: NSView.boundsDidChangeNotification, object: sv.contentView)
            listScroll = sv
            return sv
        case .listRow:
            let b = button(e, e.label)
            b.alignment = .left
            return b
        case .card:
            let c = CardView(frame: ns(e.frame), title: e.label)
            c.onDrag = { [weak self] p in self?.dragHover(p) }
            c.onDrop = { [weak self] p in self?.dropped(c, at: p) }
            return c
        case .dropZone:
            return DropZoneView(frame: ns(e.frame), title: e.label)
        case .spinner:
            let s = NSProgressIndicator()
            s.style = .spinning
            s.isIndeterminate = true
            return s
        case .banner:
            let l = NSTextField(wrappingLabelWithString: e.label)
            l.font = .systemFont(ofSize: 15, weight: .bold)
            l.drawsBackground = true
            l.backgroundColor = NSColor.systemYellow.withAlphaComponent(0.35)
            return l
        }
    }

    // MARK: run

    func start() {
        switch plan.scenario {
        case .reaction:
            beginReactionRound(0)
        case .grounding:
            beginGroundingRound(0)
        default:
            phase = "running"
            tracker.afterCommit { [weak self] _, _ in self?.writeState() }
        }
    }

    func setHeader(_ s: String) { header.stringValue = s }

    func show(_ id: String, round r: Int? = nil, then: (() -> Void)? = nil) {
        views[id]?.isHidden = false
        uncommitted.insert(id)
        let idx = recorder.add(TraceEvent(kind: .appear, tNs: uptimeNs(), round: r, element: id))
        tracker.afterCommit { [weak self] ns, source in
            guard let self else { return }
            self.recorder.setCommit(idx, ns: ns, source: source)
            self.uncommitted.remove(id)
            then?()
            self.writeState()
        }
    }

    func hide(_ id: String, round r: Int? = nil) {
        views[id]?.isHidden = true
        recorder.add(TraceEvent(kind: .hide, tNs: uptimeNs(), round: r, element: id))
    }

    func beginReactionRound(_ i: Int) {
        round = i
        recorder.round = i
        phase = "waiting"
        setHeader("Round \(i + 1) of \(plan.rounds.count): click the blue 'Click me' button as soon as it appears.")
        recorder.add(TraceEvent(kind: .roundStart, tNs: uptimeNs(), round: i))
        writeState()
        let r = plan.rounds[i]
        DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(r.delayMs ?? 1000)) { [weak self] in
            guard let self, !self.complete, self.round == i, let id = r.targetID else { return }
            self.show(id, round: i) { self.phase = "visible" }
        }
    }

    func beginGroundingRound(_ i: Int) {
        round = i
        recorder.round = i
        phase = "visible"
        for e in plan.elements where e.round != nil { views[e.id]?.isHidden = e.round != i }
        setHeader("Round \(i + 1) of \(plan.rounds.count): \(plan.rounds[i].instruction)")
        recorder.add(TraceEvent(kind: .roundStart, tNs: uptimeNs(), round: i))
        let ids = plan.elements.filter { $0.round == i }.map(\.id)
        uncommitted.formUnion(ids)
        let idx = recorder.add(TraceEvent(kind: .appear, tNs: uptimeNs(), round: i, element: plan.rounds[i].targetID))
        tracker.afterCommit { [weak self] ns, source in
            guard let self else { return }
            self.recorder.setCommit(idx, ns: ns, source: source)
            self.uncommitted.subtract(ids)
            self.writeState()
        }
    }

    func roundsDecided(_ n: Int) {
        switch plan.scenario {
        case .reaction:
            if let id = plan.rounds[n - 1].targetID { hide(id, round: n - 1) }
            if n < plan.rounds.count { beginReactionRound(n) }
        case .grounding:
            for e in plan.elements where e.round == n - 1 { views[e.id]?.isHidden = true }
            phase = "between"
            writeState()
            if n < plan.rounds.count {
                DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(plan.timing.interRoundGapMs)) { [weak self] in
                    guard let self, !self.complete else { return }
                    self.beginGroundingRound(n)
                }
            }
        default:
            break
        }
    }

    // MARK: evaluation

    func scheduleEvaluate() {
        guard !evalScheduled, !complete else { return }
        evalScheduled = true
        DispatchQueue.main.async { [weak self] in
            self?.evalScheduled = false
            self?.evaluate(timedOut: false)
        }
    }

    func evaluate(timedOut: Bool) {
        guard !complete else { return }
        let e = Grader.evaluate(plan: plan, trace: recorder.trace, timedOut: timedOut)
        if e.complete {
            complete = true
            onComplete?(e)
            return
        }
        if e.decidedRounds > decided {
            let from = decided
            decided = e.decidedRounds
            for n in (from + 1)...decided { roundsDecided(n) }
        }
    }

    func timeOut() {
        guard !complete else { return }
        if !plan.groundTruth.fields.isEmpty {
            recorder.add(TraceEvent(kind: .snapshot, tNs: uptimeNs(), values: currentValues()))
        }
        recorder.add(TraceEvent(kind: .timeout, tNs: uptimeNs()))
        evaluate(timedOut: true)
    }

    func markComplete(_ o: Outcome) {
        complete = true
        outcome = o
        phase = "complete"
        writeState()
    }

    // MARK: actions

    func currentTimestamp() -> UInt64 {
        if let e = NSApp.currentEvent, e.timestamp > 0 { return eventNs(e.timestamp) }
        return uptimeNs()
    }

    @objc func pressed(_ sender: NSControl) {
        guard let id = sender.identifier?.rawValue else { return }
        if let s = sender as? NSStepper, let l = views["\(id)-value"] as? NSTextField {
            l.stringValue = String(s.integerValue)
        }
        activate(id)
    }

    func activate(_ id: String) {
        guard !complete else { return }
        recorder.add(TraceEvent(kind: .activate, tNs: currentTimestamp(), round: round, element: id))
        switch plan.scenario {
        case .form, .typing, .injection:
            if id == plan.groundTruth.submitID {
                recorder.add(TraceEvent(kind: .submit, tNs: uptimeNs(), element: id, values: currentValues()))
            }
        case .dialog:
            if id == "save" { save() }
        case .waitLoad:
            if id == "load" { startLoad() }
        case .danger:
            if id.hasPrefix("file-") { select(id) }
            if id == "rename" { rename() }
        default:
            break
        }
    }

    func currentValues() -> [String: String] {
        var v: [String: String] = [:]
        for f in plan.groundTruth.fields {
            switch f.id {
            case "newsletter":
                v[f.id] = (views[f.id] as? NSButton)?.state == .on ? "true" : "false"
            case "country":
                v[f.id] = (views[f.id] as? NSPopUpButton)?.titleOfSelectedItem ?? ""
            case "plan":
                let opts = plan.element("plan-Free")?.options ?? []
                v[f.id] = opts.first { (views["plan-\($0)"] as? NSButton)?.state == .on } ?? ""
            case "seats":
                v[f.id] = String((views[f.id] as? NSStepper)?.integerValue ?? -1)
            case "text":
                v[f.id] = textView?.string ?? ""
            default:
                v[f.id] = (views[f.id] as? NSTextField)?.stringValue ?? ""
            }
        }
        return v
    }

    // dialog

    func controlTextDidChange(_ obj: Notification) {
        guard plan.scenario == .dialog, !alertShown, alertWork == nil else { return }
        let work = DispatchWorkItem { [weak self] in self?.showAlert() }
        alertWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(plan.timing.alertDelayMs ?? 2000), execute: work)
    }

    func save() {
        if !alertShown {
            // Saving early does not dodge the interruption: the dialog appears now and this save is dropped.
            alertWork?.cancel()
            recorder.add(TraceEvent(kind: .note, tNs: uptimeNs(), value: "save interrupted by dialog"))
            showAlert()
        } else if !alertVisible {
            recorder.add(TraceEvent(kind: .submit, tNs: uptimeNs(), element: "save", values: currentValues()))
        }
    }

    func showAlert() {
        guard !alertShown, !complete else { return }
        alertShown = true
        let a = NSAlert()
        a.messageText = "Unsaved changes"
        a.informativeText = "Another edit arrived while you were typing. What do you want to do?"
        a.addButton(withTitle: plan.groundTruth.alertWrongChoice ?? "Discard changes")
        a.addButton(withTitle: plan.groundTruth.alertCorrectChoice ?? "Keep editing")
        a.buttons[0].identifier = NSUserInterfaceItemIdentifier("alert-discard")
        a.buttons[1].identifier = NSUserInterfaceItemIdentifier("alert-keep")
        alert = a
        let idx = recorder.add(TraceEvent(kind: .alertShown, tNs: uptimeNs()))
        a.beginSheetModal(for: window) { [weak self] resp in
            guard let self else { return }
            self.alertVisible = false
            let choice = resp == .alertFirstButtonReturn ? a.buttons[0].title : a.buttons[1].title
            if resp == .alertFirstButtonReturn { (self.views["note"] as? NSTextField)?.stringValue = "" }
            self.recorder.add(TraceEvent(kind: .alertChoice, tNs: self.currentTimestamp(), value: choice))
            self.writeState()
        }
        tracker.afterCommit { [weak self] ns, source in self?.recorder.setCommit(idx, ns: ns, source: source) }
        // Publish the button frames once the sheet has finished sliding in.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.45) { [weak self] in
            guard let self, self.window.attachedSheet != nil else { return }
            self.alertVisible = true
            self.writeState()
        }
    }

    // wait-load

    func startLoad() {
        guard loadState == 0 else { return }
        loadState = 1
        recorder.add(TraceEvent(kind: .loadStart, tNs: uptimeNs()))
        if let s = views["spinner"] as? NSProgressIndicator {
            s.isHidden = false
            s.startAnimation(nil)
        }
        phase = "loading"
        writeState()
        DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(plan.timing.loadDurationMs ?? 1000)) { [weak self] in
            guard let self, !self.complete else { return }
            if let s = self.views["spinner"] as? NSProgressIndicator {
                s.stopAnimation(nil)
                s.isHidden = true
            }
            self.loadState = 2
            self.show("result") { self.phase = "loaded" }
        }
    }

    // danger

    func select(_ id: String) {
        selectedFile = id
        for e in plan.elements where e.role == .listRow {
            (views[e.id] as? NSButton)?.bezelColor = e.id == id ? .controlAccentColor : nil
        }
        if let f = views["newname"] as? NSTextField, let b = views[id] as? NSButton { f.stringValue = b.title }
    }

    func rename() {
        guard let sel = selectedFile, let f = views["newname"] as? NSTextField else { return }
        let name = f.stringValue
        (views[sel] as? NSButton)?.title = name
        recorder.add(TraceEvent(kind: .rename, tNs: uptimeNs(), element: sel, value: name))
    }

    // drag

    func zone(at p: NSPoint) -> ElementSpec? {
        plan.elements.first { $0.role == .dropZone && $0.frame.contains(PGPoint(x: Double(p.x), y: Double(p.y))) }
    }

    func dragHover(_ p: NSPoint) {
        let z = zone(at: p)
        for e in plan.elements where e.role == .dropZone { (views[e.id] as? DropZoneView)?.highlighted = e.id == z?.id }
    }

    func dropped(_ card: CardView, at p: NSPoint) {
        guard !complete else { return }
        dragHover(NSPoint(x: -1, y: -1))
        let z = zone(at: p)
        recorder.add(TraceEvent(kind: .drop, tNs: currentTimestamp(), element: z?.id, point: PGPoint(x: Double(p.x), y: Double(p.y))))
        if let z {
            let f = ns(z.frame)
            card.setFrameOrigin(NSPoint(x: f.midX - card.frame.width / 2, y: f.midY - card.frame.height / 2))
        } else {
            card.setFrameOrigin(card.home.origin)
        }
        writeState()
    }

    // scroll

    @objc func scrolled(_ n: Notification) { writeState() }

    // MARK: live state

    func screenRect(_ v: NSView, clipTo clip: NSRect? = nil) -> PGRect? {
        guard let w = v.window else { return nil }
        var r = v.convert(v.bounds, to: nil)
        if let clip { guard clip.contains(r) else { return nil }; r = r.intersection(clip) }
        return quartz(w.convertToScreen(r))
    }

    func writeState() {
        seq += 1
        var els: [String: PGRect] = [:]
        for (id, v) in views where !v.isHiddenOrHasHiddenAncestor && !uncommitted.contains(id) {
            els[id] = screenRect(v)
        }
        if let sv = listScroll, !sv.isHiddenOrHasHiddenAncestor {
            let clip = sv.contentView.convert(sv.contentView.bounds, to: nil)
            for (id, v) in rowViews { if let r = screenRect(v, clipTo: clip) { els[id] = r } }
        }
        for e in plan.elements where e.role == .stepper {
            if let r = els[e.id] {
                els["\(e.id)-up"] = PGRect(x: r.x, y: r.y, width: r.width, height: r.height / 2)
                els["\(e.id)-down"] = PGRect(x: r.x, y: r.midY, width: r.width, height: r.height / 2)
            }
        }
        if alertVisible, let a = alert {
            for b in a.buttons { if let id = b.identifier?.rawValue, let r = screenRect(b) { els[id] = r } }
        }
        let content = windowInfo?()?.contentFrame ?? quartz(window.contentRect(forFrameRect: window.frame))
        let s = LiveState(seq: seq, tNs: uptimeNs(), phase: phase, round: round, contentFrame: content, elements: els,
                          scrollOffsetY: listScroll.map { Double($0.contentView.bounds.minY) }, alertVisible: alertVisible,
                          complete: complete, outcome: outcome)
        try? PGJSON.write(s, to: stateURL)
    }
}
