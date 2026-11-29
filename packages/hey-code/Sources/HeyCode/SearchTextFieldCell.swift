import AppKit

final class SearchTextFieldCell: NSTextFieldCell {
    private lazy var editor: NSTextView = {
        let editor = Editor()
        editor.isFieldEditor = true
        return editor
    }()
    override func fieldEditor(for controlView: NSView) -> NSTextView? { editor }
    override func drawInterior(withFrame cellFrame: NSRect, in controlView: NSView) {
        let context = NSGraphicsContext.current?.cgContext
        context?.saveGState(); context?.setShouldSmoothFonts(false)
        defer { context?.restoreGState() }
        super.drawInterior(withFrame: cellFrame, in: controlView)
    }
    private final class Editor: NSTextView {
        override func keyDown(with event: NSEvent) {
            if !hasMarkedText(), event.modifierFlags.intersection([.command, .control, .option, .shift]).isEmpty {
                // T3's search inputs move the caret before passing Home/End to the result list.
                if event.keyCode == 115 {
                    moveToBeginningOfDocument(nil)
                    doCommand(by: #selector(NSResponder.scrollToBeginningOfDocument(_:)))
                    return
                }
                if event.keyCode == 119 {
                    moveToEndOfDocument(nil)
                    doCommand(by: #selector(NSResponder.scrollToEndOfDocument(_:)))
                    return
                }
            }
            super.keyDown(with: event)
        }
        override func draw(_ dirtyRect: NSRect) {
            let context = NSGraphicsContext.current?.cgContext
            context?.saveGState(); context?.setShouldSmoothFonts(false)
            defer { context?.restoreGState() }
            super.draw(dirtyRect)
        }
    }
}
