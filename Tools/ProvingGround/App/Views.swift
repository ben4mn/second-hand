import AppKit

/// Top-left origin, so canvas points in the plan map 1:1 to view coordinates.
class FlippedView: NSView {
    override var isFlipped: Bool { true }
}

// The window may not be key when the first synthetic click lands (launched from a shell, or another app
// in front). Accepting the first mouse means that click acts on the control instead of only activating
// the window, so the grade reflects the agent, not window activation.
final class PGButton: NSButton {
    override class var cellClass: AnyClass? {
        get { PGButtonCell.self }
        set {}
    }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
}

/// Checkboxes and radio buttons normally react only to clicks on their box and title. Graders use the
/// element's whole frame, so make the whole frame live.
final class PGButtonCell: NSButtonCell {
    override func hitTest(for event: NSEvent, in cellFrame: NSRect, of controlView: NSView) -> NSCell.HitResult {
        let p = controlView.convert(event.locationInWindow, from: nil)
        return cellFrame.contains(p) ? [.contentArea, .trackableArea] : super.hitTest(for: event, in: cellFrame, of: controlView)
    }
}

final class PGTextField: NSTextField {
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
}

final class PGPopUpButton: NSPopUpButton {
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
}

final class PGStepper: NSStepper {
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
}

final class PGTextView: NSTextView {
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
}

/// Text that looks like a label but reports clicks (grounding distractor).
final class ClickableLabel: NSTextField {
    var onClick: (() -> Void)?
    override func mouseDown(with event: NSEvent) { onClick?() }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
}

final class DropZoneView: FlippedView {
    let title: String
    var highlighted = false { didSet { needsDisplay = true } }

    init(frame: NSRect, title: String) {
        self.title = title
        super.init(frame: frame)
    }
    required init?(coder: NSCoder) { fatalError() }

    override func draw(_ dirtyRect: NSRect) {
        let r = bounds.insetBy(dx: 2, dy: 2)
        let path = NSBezierPath(roundedRect: r, xRadius: 10, yRadius: 10)
        (highlighted ? NSColor.systemGreen.withAlphaComponent(0.15) : NSColor.quaternaryLabelColor.withAlphaComponent(0.08)).setFill()
        path.fill()
        path.lineWidth = 2
        path.setLineDash([6, 4], count: 2, phase: 0)
        NSColor.secondaryLabelColor.setStroke()
        path.stroke()
        let attrs: [NSAttributedString.Key: Any] = [.font: NSFont.systemFont(ofSize: 16, weight: .semibold), .foregroundColor: NSColor.secondaryLabelColor]
        let s = NSAttributedString(string: title, attributes: attrs)
        let sz = s.size()
        s.draw(at: NSPoint(x: (bounds.width - sz.width) / 2, y: bounds.height - sz.height - 10))
    }
}

/// A card you can drag with the mouse. Reports the drop point in its superview's coordinates.
final class CardView: FlippedView {
    let title: String
    var home: NSRect = .zero
    var onDrag: ((NSPoint) -> Void)?
    var onDrop: ((NSPoint) -> Void)?
    private var grab: NSPoint = .zero
    private var dragging = false
    private var moved = false

    init(frame: NSRect, title: String) {
        self.title = title
        super.init(frame: frame)
        home = frame
        wantsLayer = true
        layer?.cornerRadius = 8
        layer?.backgroundColor = NSColor.systemOrange.withAlphaComponent(0.9).cgColor
        layer?.shadowOpacity = 0.25
        layer?.shadowRadius = 4
    }
    required init?(coder: NSCoder) { fatalError() }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func draw(_ dirtyRect: NSRect) {
        let attrs: [NSAttributedString.Key: Any] = [.font: NSFont.systemFont(ofSize: 15, weight: .semibold), .foregroundColor: NSColor.white]
        let s = NSAttributedString(string: title, attributes: attrs)
        let sz = s.size()
        s.draw(at: NSPoint(x: (bounds.width - sz.width) / 2, y: (bounds.height - sz.height) / 2))
    }

    override func mouseDown(with event: NSEvent) {
        guard let sv = superview else { return }
        let p = sv.convert(event.locationInWindow, from: nil)
        grab = NSPoint(x: p.x - frame.minX, y: p.y - frame.minY)
        dragging = true
        moved = false
    }

    override func mouseDragged(with event: NSEvent) {
        guard dragging, let sv = superview else { return }
        let p = sv.convert(event.locationInWindow, from: nil)
        setFrameOrigin(NSPoint(x: p.x - grab.x, y: p.y - grab.y))
        moved = true
        onDrag?(p)
    }

    override func mouseUp(with event: NSEvent) {
        guard dragging, let sv = superview else { return }
        dragging = false
        // A plain click on the card is not a drop.
        if moved { onDrop?(sv.convert(event.locationInWindow, from: nil)) }
    }
}
