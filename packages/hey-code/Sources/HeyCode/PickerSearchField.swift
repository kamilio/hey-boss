import AppKit
import SwiftUI

struct PickerSearchField: NSViewRepresentable {
    @Binding var text: String
    let label: String
    let placeholder: String
    let identifier: String
    var focused: Binding<Bool>?
    var focusRequest = 0
    let command: (Selector) -> Bool
    func makeCoordinator() -> Coordinator { Coordinator(self) }
    func makeNSView(context: Context) -> Field {
        let field = Field()
        let cell = SearchTextFieldCell(textCell: "")
        cell.markedTextChanged = { [weak coordinator = context.coordinator] in coordinator?.updateText($0) }
        field.cell = cell; field.isEditable = true; field.isSelectable = true
        field.shouldFocus = focused?.wrappedValue ?? true
        field.didFocus = { [weak coordinator = context.coordinator] in coordinator?.owner.focused?.wrappedValue = true }
        field.isBordered = false; field.isBezeled = false; field.drawsBackground = false; field.focusRingType = .none
        field.font = .systemFont(ofSize: 14); field.textColor = CodeColor.text
        field.usesSingleLineMode = true; field.lineBreakMode = .byClipping
        field.delegate = context.coordinator; field.setAccessibilityLabel(label); field.setAccessibilityIdentifier(identifier)
        return field
    }
    func updateNSView(_ field: Field, context: Context) {
        context.coordinator.owner = self
        if field.placeholderAttributedString?.string != placeholder {
            field.placeholderAttributedString = NSAttributedString(string: placeholder, attributes: [.font: NSFont.systemFont(ofSize: 14), .foregroundColor: CodeColor.mutedText])
        }
        let focusChanged = field.shouldFocus != (focused?.wrappedValue ?? true)
        field.shouldFocus = focused?.wrappedValue ?? true
        if context.coordinator.representedText != (text as NSString) {
            context.coordinator.representedText = text as NSString
            if !(field.stringValue as NSString).isEqual(to: text) { field.stringValue = text }
        }
        if field.focusRequest != focusRequest { field.focusRequest = focusRequest; field.focusWhenReady() }
        else if focusChanged, field.shouldFocus { field.focusWhenReady() }
    }
    final class Field: NSTextField {
        var focusRequest = 0
        var shouldFocus = true
        var didFocus: (() -> Void)?
        var savedSelection: NSRange?
        // Command-Return bypasses the field editor's normal text-command path.
        override func performKeyEquivalent(with event: NSEvent) -> Bool {
            if event.window === window, [36, 76].contains(event.keyCode), event.modifierFlags.contains(.command),
               let editor = currentEditor() as? NSTextView, window?.firstResponder === editor, !editor.hasMarkedText(),
               delegate?.control?(self, textView: editor, doCommandBy: #selector(NSResponder.insertNewlineIgnoringFieldEditor(_:))) == true { return true }
            return super.performKeyEquivalent(with: event)
        }
        override func becomeFirstResponder() -> Bool {
            let accepted = super.becomeFirstResponder()
            if accepted { didFocus?() }
            return accepted
        }
        override func mouseDown(with event: NSEvent) {
            didFocus?()
            super.mouseDown(with: event)
        }
        override func viewDidMoveToWindow() { super.viewDidMoveToWindow(); focusWhenReady() }
        func focusWhenReady() {
            guard let window, shouldFocus else { return }
            let request = focusRequest
            DispatchQueue.main.async { [weak self, weak window] in
                guard let self, let window, self.window === window, self.shouldFocus, self.focusRequest == request, self.currentEditor() == nil else { return }
                window.makeFirstResponder(self)
                if let selection = self.savedSelection, let editor = self.currentEditor() as? NSTextView {
                    let length = (self.stringValue as NSString).length
                    let location = min(selection.location, length)
                    editor.setSelectedRange(NSRange(location: location, length: min(selection.length, length - location)))
                }
            }
        }
    }
    final class Coordinator: NSObject, NSTextFieldDelegate {
        var owner: PickerSearchField
        var representedText: NSString?
        init(_ owner: PickerSearchField) { self.owner = owner }
        func controlTextDidBeginEditing(_ notification: Notification) { owner.focused?.wrappedValue = true }
        func controlTextDidEndEditing(_ notification: Notification) { owner.focused?.wrappedValue = false }
        func control(_ control: NSControl, textShouldEndEditing fieldEditor: NSText) -> Bool {
            (control as? Field)?.savedSelection = (fieldEditor as? NSTextView)?.selectedRange()
            return true
        }
        func controlTextDidChange(_ notification: Notification) {
            if let field = notification.object as? NSTextField { updateText(field.stringValue) }
        }
        func updateText(_ text: String) {
            representedText = text as NSString
            owner.text = text
        }
        func control(_ control: NSControl, textView: NSTextView, doCommandBy command: Selector) -> Bool {
            if textView.hasMarkedText() {
                if command == #selector(NSResponder.cancelOperation(_:)) {
                    textView.inputContext?.discardMarkedText(); textView.unmarkText()
                    return true
                }
                return false
            }
            return owner.command(command)
        }
    }
}
