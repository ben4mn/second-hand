import AppKit
import QuartzCore
import SecondHandCore

/// The drawings for one display, as a tree of Core Animation layers in local
/// top-left-origin coordinates. Static shapes have no animations or timers, so an
/// idle overlay costs no CPU; the click pulse is one finite animation that removes
/// its layer when done.
@MainActor
public final class OverlayCanvas {
    public let display: OverlayDisplay
    public let root: CALayer
    public let style: OverlayStyle
    private let marks = CALayer()
    private let effects = CALayer()
    private var cursor: CAShapeLayer?

    public init(display: OverlayDisplay, style: OverlayStyle) {
        self.display = display
        self.style = style
        root = CALayer()
        root.isGeometryFlipped = true
        root.frame = CGRect(origin: .zero, size: display.frame.size)
        root.contentsScale = display.scale
        for l in [marks, effects] {
            l.frame = root.bounds
            root.addSublayer(l)
        }
    }

    /// Number of persistent drawings.
    public var markCount: Int { marks.sublayers?.count ?? 0 }
    /// Number of running effects (pulses).
    public var effectCount: Int { effects.sublayers?.count ?? 0 }
    public var cursorPosition: CGPoint? { cursor.map { _ in cursorTip } }
    private var cursorTip: CGPoint = .zero

    /// True when nothing is visible (the window can be hidden).
    public var isEmpty: Bool { markCount == 0 && effectCount == 0 && cursor == nil }

    /// The layers drawn for marks (for inspection).
    public var markLayers: [CALayer] { marks.sublayers ?? [] }

    public func add(_ mark: OverlayMark) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        for l in layers(for: mark) { marks.addSublayer(l) }
        CATransaction.commit()
    }

    public func clear() {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        marks.sublayers = nil
        effects.sublayers = nil
        cursor?.removeFromSuperlayer()
        cursor = nil
        CATransaction.commit()
    }

    /// Shows (or moves) the drawn agent cursor with its tip at the global point.
    public func moveCursor(to global: CGPoint) {
        let tip = display.local(global)
        cursorTip = tip
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        let c = cursor ?? {
            let l = CAShapeLayer()
            l.fillColor = style.cursorFill.cgColor
            l.strokeColor = CGColor(gray: 1, alpha: 1)
            l.lineWidth = 1.5
            l.contentsScale = display.scale
            root.addSublayer(l)
            cursor = l
            return l
        }()
        c.path = OverlayGeometry.cursorPath(tip: tip)
        CATransaction.commit()
    }

    public func hideCursor() {
        cursor?.removeFromSuperlayer()
        cursor = nil
    }

    /// A ring that expands and fades at the global point, then removes itself.
    public func pulse(at global: CGPoint, completion: (@MainActor () -> Void)? = nil) {
        let p = display.local(global)
        let r = style.pulseRadius
        let ring = CAShapeLayer()
        ring.frame = CGRect(x: p.x - r, y: p.y - r, width: 2 * r, height: 2 * r)
        ring.path = CGPath(ellipseIn: CGRect(x: 0, y: 0, width: 2 * r, height: 2 * r), transform: nil)
        ring.fillColor = nil
        ring.strokeColor = style.stroke.cgColor
        ring.lineWidth = style.lineWidth
        ring.contentsScale = display.scale
        effects.addSublayer(ring)

        CATransaction.begin()
        CATransaction.setCompletionBlock { [weak ring] in
            MainActor.assumeIsolated {
                ring?.removeFromSuperlayer()
                completion?()
            }
        }
        let scale = CABasicAnimation(keyPath: "transform.scale")
        scale.fromValue = 0.3
        scale.toValue = 1.0
        let fade = CABasicAnimation(keyPath: "opacity")
        fade.fromValue = 1.0
        fade.toValue = 0.0
        let group = CAAnimationGroup()
        group.animations = [scale, fade]
        group.duration = style.pulseDuration
        group.timingFunction = CAMediaTimingFunction(name: .easeOut)
        group.fillMode = .forwards
        group.isRemovedOnCompletion = false
        ring.add(group, forKey: "pulse")
        CATransaction.commit()
    }

    /// Builds the layers for one mark (local coordinates).
    public func layers(for mark: OverlayMark) -> [CALayer] {
        switch mark {
        case let .point(p, label):
            let lp = display.local(p)
            let r = style.pointRadius
            let dot = shape(CGPath(ellipseIn: CGRect(x: lp.x - r, y: lp.y - r, width: 2 * r, height: 2 * r), transform: nil), filled: true)
            guard let label else { return [dot] }
            return [dot, text(label, at: CGPoint(x: lp.x + r + 6, y: lp.y - style.fontSize))]
        case let .circle(c, radius):
            let lc = display.local(c)
            return [shape(CGPath(ellipseIn: CGRect(x: lc.x - radius, y: lc.y - radius, width: 2 * radius, height: 2 * radius), transform: nil), filled: false)]
        case let .arrow(a, b):
            return [shape(OverlayGeometry.arrowPath(from: display.local(a), to: display.local(b),
                                                    headLength: style.arrowHeadLength, headAngle: style.arrowHeadAngle), filled: false)]
        case let .box(r):
            return [shape(CGPath(rect: display.local(r), transform: nil), filled: false)]
        case let .label(p, s):
            return [text(s, at: display.local(p))]
        }
    }

    private func shape(_ path: CGPath, filled: Bool) -> CAShapeLayer {
        let l = CAShapeLayer()
        l.path = path
        l.lineWidth = style.lineWidth
        l.lineCap = .round
        l.lineJoin = .round
        l.strokeColor = style.stroke.cgColor
        l.fillColor = filled ? style.stroke.cgColor : nil
        l.contentsScale = display.scale
        return l
    }

    private func text(_ s: String, at p: CGPoint) -> CALayer {
        let font = NSFont.systemFont(ofSize: style.fontSize, weight: .semibold)
        let size = (s as NSString).size(withAttributes: [.font: font])
        let pad: CGFloat = 6
        let bg = CALayer()
        bg.frame = CGRect(x: p.x, y: p.y, width: ceil(size.width) + 2 * pad, height: ceil(size.height) + pad)
        bg.backgroundColor = style.labelBackground.cgColor
        bg.cornerRadius = 6
        bg.contentsScale = display.scale
        let t = CATextLayer()
        t.string = s
        t.font = font
        t.fontSize = style.fontSize
        t.foregroundColor = style.labelText.cgColor
        t.contentsScale = display.scale
        t.frame = CGRect(x: pad, y: pad / 2, width: ceil(size.width), height: ceil(size.height))
        bg.addSublayer(t)
        return bg
    }
}

/// Routes marks to per-display canvases and (when windows are enabled) shows each
/// canvas in a click-through panel.
@MainActor
public final class OverlayController {
    public let style: OverlayStyle
    public let showsAgentCursor: Bool
    private let windowsEnabled: Bool
    private let displaysProvider: @MainActor () -> [OverlayDisplay]
    public private(set) var canvases: [UInt32: OverlayCanvas] = [:]
    private var panels: [UInt32: NSPanel] = [:]
    private var screenObserver: NSObjectProtocol?

    /// - Parameters:
    ///   - windowsEnabled: false builds layers only (tests, headless).
    ///   - displays: the displays to cover; defaults to every `NSScreen`.
    public init(style: OverlayStyle = OverlayStyle(), showsAgentCursor: Bool = true, windowsEnabled: Bool = true,
                displays: (@MainActor () -> [OverlayDisplay])? = nil) {
        self.style = style
        self.showsAgentCursor = showsAgentCursor
        self.windowsEnabled = windowsEnabled
        displaysProvider = displays ?? { OverlayController.systemDisplays() }
        rebuild()
        if windowsEnabled {
            screenObserver = NotificationCenter.default.addObserver(
                forName: NSApplication.didChangeScreenParametersNotification, object: nil, queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated { self?.rebuild() }
            }
        }
    }

    /// Every screen, with its frame from `CGDisplayBounds` (global, top-left origin).
    public static func systemDisplays() -> [OverlayDisplay] {
        NSScreen.screens.compactMap { screen in
            guard let n = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber else { return nil }
            let id = n.uint32Value
            return OverlayDisplay(id: id, frame: CGDisplayBounds(id), scale: screen.backingScaleFactor)
        }
    }

    /// Re-reads the displays and drops all drawings (display layout changed).
    public func rebuild() {
        for p in panels.values { p.orderOut(nil) }
        panels.removeAll()
        canvases.removeAll()
        for d in displaysProvider() {
            canvases[d.id] = OverlayCanvas(display: d, style: style)
        }
    }

    /// The canvases whose display intersects `rect`.
    public func canvases(intersecting rect: CGRect) -> [OverlayCanvas] {
        canvases.values.filter { $0.display.frame.intersects(rect) }.sorted { $0.display.id < $1.display.id }
    }

    /// The canvas whose display contains `p` (nearest display if none does).
    public func canvas(containing p: CGPoint) -> OverlayCanvas? {
        if let c = canvases.values.first(where: { $0.display.frame.contains(p) }) { return c }
        return canvases.values.min {
            distance($0.display.frame, p) < distance($1.display.frame, p)
        }
    }

    private func distance(_ r: CGRect, _ p: CGPoint) -> CGFloat {
        let dx = max(r.minX - p.x, 0, p.x - r.maxX), dy = max(r.minY - p.y, 0, p.y - r.maxY)
        return hypot(dx, dy)
    }

    public func draw(_ mark: OverlayMark) {
        for c in canvases(intersecting: mark.bounds) {
            c.add(mark)
            show(c)
        }
    }

    public func clear() {
        for c in canvases.values {
            c.clear()
            hideIfEmpty(c)
        }
    }

    /// Intent preview: moves the agent cursor and, for clicks, pulses a ring.
    public func intent(at p: CGPoint, pulse: Bool) {
        if showsAgentCursor {
            for c in canvases.values where !c.display.frame.contains(p) { c.hideCursor(); hideIfEmpty(c) }
        }
        guard let c = canvas(containing: p) else { return }
        if showsAgentCursor { c.moveCursor(to: p) }
        if pulse {
            c.pulse(at: p) { [weak self, weak c] in
                guard let self, let c else { return }
                self.hideIfEmpty(c)
            }
        }
        show(c)
    }

    /// The panel for a display, if one was created.
    public func panel(for id: UInt32) -> NSPanel? { panels[id] }

    private func show(_ c: OverlayCanvas) {
        guard windowsEnabled, !c.isEmpty else { return }
        let panel = panels[c.display.id] ?? makePanel(for: c)
        panels[c.display.id] = panel
        if !panel.isVisible { panel.orderFrontRegardless() }
    }

    private func hideIfEmpty(_ c: OverlayCanvas) {
        guard c.isEmpty, let p = panels[c.display.id], p.isVisible else { return }
        p.orderOut(nil)
    }

    private func makePanel(for c: OverlayCanvas) -> NSPanel {
        let screen = NSScreen.screens.first {
            ($0.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value == c.display.id
        }
        let frame = screen?.frame ?? NSRect(origin: .zero, size: c.display.frame.size)
        let panel = OverlayController.makeOverlayPanel(frame: frame)
        let view = NSView(frame: NSRect(origin: .zero, size: frame.size))
        view.wantsLayer = true
        view.layer?.addSublayer(c.root)
        c.root.frame = view.bounds
        panel.contentView = view
        return panel
    }

    /// A borderless, click-through, non-activating panel on every Space, above
    /// full-screen apps, excluded from window sharing and from the AX tree.
    public static func makeOverlayPanel(frame: NSRect) -> NSPanel {
        let panel = NSPanel(contentRect: frame, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: true)
        panel.level = .screenSaver
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
        panel.ignoresMouseEvents = true
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false
        panel.hidesOnDeactivate = false
        panel.isReleasedWhenClosed = false
        panel.becomesKeyOnlyIfNeeded = true
        panel.sharingType = .none
        panel.setAccessibilityElement(false)
        panel.animationBehavior = .none
        return panel
    }
}

/// `OverlayRenderer` on screen: one click-through panel per display.
public final class ScreenOverlay: OverlayRenderer, @unchecked Sendable {
    private let controller: OverlayController

    /// Create on the main actor.
    @MainActor
    public init(controller: OverlayController) {
        self.controller = controller
    }

    @MainActor
    public convenience init(style: OverlayStyle = OverlayStyle(), showsAgentCursor: Bool = true) {
        self.init(controller: OverlayController(style: style, showsAgentCursor: showsAgentCursor))
    }

    public func draw(_ command: ParsedCommand, mapper: CoordinateMapper) async -> Receipt {
        let start = MonotonicInstant.now()
        let outcome: ReceiptOutcome
        if case .clear = command.command {
            await clear()
            outcome = .ok
        } else if let mark = OverlayMark.from(command.command, mapper: mapper) {
            let c = controller
            await MainActor.run { c.draw(mark) }
            outcome = .ok
        } else {
            outcome = .failed(reason: "unsupported: not an overlay command")
        }
        return Receipt(seq: command.seq, outcome: outcome, startedAt: start, finishedAt: .now())
    }

    /// Fire-and-forget so it never delays execution.
    public func showIntent(_ command: ParsedCommand, mapper: CoordinateMapper) async {
        guard let (point, pulse) = Self.intent(for: command.command, mapper: mapper) else { return }
        let c = controller
        Task { @MainActor in c.intent(at: point, pulse: pulse) }
    }

    public func clear() async {
        let c = controller
        await MainActor.run { c.clear() }
    }

    /// Where an input command acts and whether it deserves a click pulse.
    public static func intent(for command: Command, mapper: CoordinateMapper) -> (CGPoint, Bool)? {
        switch command {
        case let .click(at?, _, _): (mapper.screenPoint(at), true)
        case let .move(to, _): (mapper.screenPoint(to), false)
        case let .drag(from, _): (mapper.screenPoint(from), true)
        case let .scroll(_, _, at?): (mapper.screenPoint(at), false)
        default: nil
        }
    }
}
