import AppKit
import SwiftUI

struct PickerSearchField: NSViewRepresentable {
    @Binding var text: String
    let label: String
    let identifier: String
    var focusRequest = 0
    let command: (Selector) -> Bool
    func makeCoordinator() -> Coordinator { Coordinator(self) }
    func makeNSView(context: Context) -> Field {
        let field = Field()
        field.isBordered = false; field.isBezeled = false; field.drawsBackground = false; field.focusRingType = .none
        field.font = .systemFont(ofSize: 14); field.textColor = CodeColor.text
        field.placeholderAttributedString = NSAttributedString(string: label + "…", attributes: [.font: NSFont.systemFont(ofSize: 14), .foregroundColor: CodeColor.mutedText])
        field.usesSingleLineMode = true; field.lineBreakMode = .byClipping
        field.delegate = context.coordinator; field.setAccessibilityLabel(label); field.setAccessibilityIdentifier(identifier)
        return field
    }
    func updateNSView(_ field: Field, context: Context) {
        context.coordinator.owner = self
        if context.coordinator.representedText != text {
            context.coordinator.representedText = text
            if field.stringValue != text { field.stringValue = text }
        }
        if field.focusRequest != focusRequest { field.focusRequest = focusRequest; field.focusWhenReady() }
    }
    final class Field: NSTextField {
        var focusRequest = 0
        override func viewDidMoveToWindow() { super.viewDidMoveToWindow(); focusWhenReady() }
        func focusWhenReady() {
            guard let window, currentEditor() == nil else { return }
            let request = focusRequest
            DispatchQueue.main.async { [weak self, weak window] in
                guard let self, let window, self.window === window, self.focusRequest == request, self.currentEditor() == nil else { return }
                window.makeFirstResponder(self)
            }
        }
    }
    final class Coordinator: NSObject, NSTextFieldDelegate {
        var owner: PickerSearchField
        var representedText: String?
        init(_ owner: PickerSearchField) { self.owner = owner }
        func controlTextDidChange(_ notification: Notification) {
            if let field = notification.object as? NSTextField {
                representedText = field.stringValue
                owner.text = field.stringValue
            }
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
