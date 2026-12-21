import AppKit

/// A one-line text field for a key command: it takes typing and pasting, and refuses
/// every drag and drop. A drop is not an input event, so `AgentInputGuard` never sees
/// it: another app (or the agent, dragging) could otherwise put a command in the field.
/// The field, and the field editor it edits with, register no drag types and turn down
/// any drag that reaches them.
@MainActor
public final class DropRefusingTextField: NSTextField {
    public override init(frame: NSRect) {
        super.init(frame: frame)
        setUp()
    }

    public required init?(coder: NSCoder) {
        super.init(coder: coder)
        setUp()
    }

    private func setUp() {
        let old = cell as? NSTextFieldCell
        let c = DropRefusingTextFieldCell(textCell: "")
        c.isEditable = true
        c.isSelectable = true
        c.isBezeled = true
        c.bezelStyle = .roundedBezel
        c.usesSingleLineMode = true
        c.wraps = false
        c.isScrollable = true
        c.lineBreakMode = .byClipping
        c.font = old?.font
        cell = c
        unregisterDraggedTypes()
    }

    public override func draggingEntered(_ sender: any NSDraggingInfo) -> NSDragOperation { [] }
    public override func draggingUpdated(_ sender: any NSDraggingInfo) -> NSDragOperation { [] }
    public override func prepareForDragOperation(_ sender: any NSDraggingInfo) -> Bool { false }
    public override func performDragOperation(_ sender: any NSDraggingInfo) -> Bool { false }

    /// The editor typing goes through while the field has focus.
    public var dropRefusingEditor: NSTextView? { (cell as? DropRefusingTextFieldCell)?.editor }
}

/// Gives its field its own field editor (the window's shared one accepts drops).
@MainActor
final class DropRefusingTextFieldCell: NSTextFieldCell {
    lazy var editor: NSTextView = {
        let e = DropRefusingFieldEditor(frame: .zero)
        e.isFieldEditor = true
        return e
    }()

    override func fieldEditor(for controlView: NSView) -> NSTextView? { editor }
}

/// A field editor that accepts no drag types.
@MainActor
public final class DropRefusingFieldEditor: NSTextView {
    public override init(frame: NSRect, textContainer: NSTextContainer?) {
        super.init(frame: frame, textContainer: textContainer)
        unregisterDraggedTypes()
    }

    public override init(frame: NSRect) {
        super.init(frame: frame)
        unregisterDraggedTypes()
    }

    public required init?(coder: NSCoder) {
        super.init(coder: coder)
        unregisterDraggedTypes()
    }

    public override var acceptableDragTypes: [NSPasteboard.PasteboardType] { [] }
    public override func updateDragTypeRegistration() { unregisterDraggedTypes() }
    public override func draggingEntered(_ sender: any NSDraggingInfo) -> NSDragOperation { [] }
    public override func draggingUpdated(_ sender: any NSDraggingInfo) -> NSDragOperation { [] }
    public override func prepareForDragOperation(_ sender: any NSDraggingInfo) -> Bool { false }
    public override func performDragOperation(_ sender: any NSDraggingInfo) -> Bool { false }
}
