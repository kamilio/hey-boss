import AppKit

final class SearchTextFieldCell: NSTextFieldCell {
    var markedTextChanged: ((String) -> Void)?
    private lazy var editor: Editor = {
        let editor = Editor()
        editor.isFieldEditor = true
        return editor
    }()
    override func fieldEditor(for controlView: NSView) -> NSTextView? {
        editor.optionArrowsNavigateResults = controlView is PickerSearchField.Field
        editor.sidebarSearch = controlView as? SidebarSearchField.Field
        editor.markedTextChanged = markedTextChanged
        return editor
    }
    override func drawInterior(withFrame cellFrame: NSRect, in controlView: NSView) {
        let context = NSGraphicsContext.current?.cgContext
        context?.saveGState(); context?.setShouldSmoothFonts(false)
        defer { context?.restoreGState() }
        super.drawInterior(withFrame: cellFrame, in: controlView)
    }
    private final class Editor: NSTextView {
        var optionArrowsNavigateResults = false
        weak var sidebarSearch: SidebarSearchField.Field?
        var markedTextChanged: ((String) -> Void)?
        private var unmarkingText = false
        override func unmarkText() {
            // AppKit removes and reinserts the candidate while committing it.
            let wasUnmarking = unmarkingText
            unmarkingText = true
            defer { unmarkingText = wasUnmarking }
            super.unmarkText()
        }
        override func setMarkedText(_ string: Any, selectedRange: NSRange, replacementRange: NSRange) {
            let previous = NSString(string: self.string)
            super.setMarkedText(string, selectedRange: selectedRange, replacementRange: replacementRange)
            // AppKit suppresses composition notifications; publish a copy of its mutable text.
            if !unmarkingText && !previous.isEqual(to: self.string) { markedTextChanged?(NSString(string: self.string) as String) }
        }
        override func keyDown(with event: NSEvent) {
            if sidebarSearch?.handleNavigation(event) == true { return }
            // AppKit otherwise commits marked text before traversing to the previous key view.
            if hasMarkedText(), event.keyCode == 48,
               event.modifierFlags.intersection([.command, .control, .option, .shift]) == [.shift] { return }
            if !hasMarkedText(), optionArrowsNavigateResults,
               event.modifierFlags.intersection([.command, .control, .option, .shift]) == .option,
               event.keyCode == 125 || event.keyCode == 126 {
                doCommand(by: event.keyCode == 125 ? #selector(NSResponder.moveDown(_:)) : #selector(NSResponder.moveUp(_:)))
                return
            }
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
