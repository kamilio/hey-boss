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
        override func draw(_ dirtyRect: NSRect) {
            let context = NSGraphicsContext.current?.cgContext
            context?.saveGState(); context?.setShouldSmoothFonts(false)
            defer { context?.restoreGState() }
            super.draw(dirtyRect)
        }
    }
}
