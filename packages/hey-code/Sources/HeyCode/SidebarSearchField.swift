import AppKit
import SwiftUI

struct SidebarSearchField: NSViewRepresentable {
    @Binding var text: String
    @Binding var focused: Bool
    let command: (Selector) -> Bool
    func makeCoordinator() -> Coordinator { Coordinator(self) }
    func makeNSView(context: Context) -> NSTextField {
        let field = Field()
        let cell = SearchTextFieldCell(textCell: "")
        cell.markedTextChanged = { [weak coordinator = context.coordinator] in coordinator?.updateText($0) }
        field.cell = cell; field.isEditable = true; field.isSelectable = true
        field.didFocus = { [weak coordinator = context.coordinator] in coordinator?.owner.focused = true }
        field.isBordered = false; field.isBezeled = false; field.drawsBackground = false; field.focusRingType = .none
        field.font = .systemFont(ofSize: 14, weight: .medium); field.textColor = CodeColor.sidebarText
        field.placeholderAttributedString = NSAttributedString(string: "Search", attributes: [.font: field.font!, .foregroundColor: CodeColor.mutedText])
        field.usesSingleLineMode = true; field.lineBreakMode = .byClipping
        field.delegate = context.coordinator; field.setAccessibilityLabel("Search threads"); field.setAccessibilityIdentifier("sidebar-search")
        return field
    }
    func updateNSView(_ field: NSTextField, context: Context) {
        context.coordinator.owner = self
        if context.coordinator.representedText != text {
            context.coordinator.representedText = text
            if field.stringValue != text { field.stringValue = text }
        }
        if focused, field.currentEditor() == nil {
            DispatchQueue.main.async { [weak field, weak coordinator = context.coordinator] in
                guard let field, coordinator?.owner.focused == true, field.currentEditor() == nil else { return }
                field.window?.makeFirstResponder(field)
            }
        }
    }
    final class Field: NSTextField {
        var didFocus: (() -> Void)?
        func handleNavigation(_ event: NSEvent) -> Bool {
            guard event.type == .keyDown, event.window === window,
                  let editor = currentEditor() as? NSTextView, window?.firstResponder === editor, !editor.hasMarkedText() else { return false }
            let command: Selector
            switch event.keyCode {
            case 125: command = #selector(NSResponder.moveDown(_:))
            case 126: command = #selector(NSResponder.moveUp(_:))
            case 36, 76: command = #selector(NSResponder.insertNewline(_:))
            default: return false
            }
            return delegate?.control?(self, textView: editor, doCommandBy: command) == true
        }
        override func performKeyEquivalent(with event: NSEvent) -> Bool {
            handleNavigation(event) || super.performKeyEquivalent(with: event)
        }
        override func becomeFirstResponder() -> Bool {
            let accepted = super.becomeFirstResponder()
            if accepted { didFocus?() }
            return accepted
        }
    }
    final class Coordinator: NSObject, NSTextFieldDelegate {
        var owner: SidebarSearchField
        var representedText: String?
        init(_ owner: SidebarSearchField) { self.owner = owner }
        func controlTextDidChange(_ notification: Notification) {
            if let field = notification.object as? NSTextField { updateText(field.stringValue) }
        }
        func updateText(_ text: String) {
            representedText = text
            owner.text = text
        }
        func controlTextDidBeginEditing(_ notification: Notification) { owner.focused = true }
        func controlTextDidEndEditing(_ notification: Notification) { owner.focused = false }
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
