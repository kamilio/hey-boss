import AppKit

final class MarkdownTextView: NSTextView {
    var finish: (() -> Void)?
    override func cancelOperation(_ sender: Any?) { finish?() }

    private func wrap(_ marker: String) {
        let source = string as NSString
        let selection = selectedRange()
        let width = (marker as NSString).length
        let selected = source.substring(with: selection)
        var range = selection
        let replacement: String
        let caret: NSRange
        if selection.length >= width * 2, selected.hasPrefix(marker), selected.hasSuffix(marker) {
            replacement = (selected as NSString).substring(with: NSRange(location: width, length: selection.length - width * 2))
            caret = NSRange(location: range.location, length: (replacement as NSString).length)
        } else if selection.location >= width, NSMaxRange(selection) + width <= source.length,
                  source.substring(with: NSRange(location: selection.location - width, length: width)) == marker,
                  source.substring(with: NSRange(location: NSMaxRange(selection), length: width)) == marker {
            range = NSRange(location: selection.location - width, length: selection.length + width * 2)
            replacement = selected; caret = NSRange(location: range.location, length: selection.length)
        } else {
            replacement = marker + selected + marker
            caret = NSRange(location: range.location + width, length: selection.length)
        }
        breakUndoCoalescing()
        insertText(replacement, replacementRange: range)
        breakUndoCoalescing()
        setSelectedRange(caret)
    }
    @objc func bold(_ sender: Any?) { wrap("**") }
    @objc func italic(_ sender: Any?) { wrap("_") }
    @objc func strike(_ sender: Any?) { wrap("~~") }
    @objc func code(_ sender: Any?) { wrap("`") }
    @objc func link(_ sender: Any?) {
        let selection = selectedRange()
        let label = (string as NSString).substring(with: selection)
        breakUndoCoalescing()
        insertText("[\(label)](url)", replacementRange: selection)
        breakUndoCoalescing()
        setSelectedRange(NSRange(location: selection.location + selection.length + 3, length: 3))
    }
    private func lines(_ prefix: String, check: Bool = false) {
        let source = string as NSString
        let selection = selectedRange()
        // A selection ending at the next line's start does not include that line.
        let range = source.lineRange(for: NSRange(location: selection.location, length: max(0, selection.length - 1)))
        let text = source.substring(with: range)
        let trailingNewline = text.hasSuffix("\n")
        var rows = text.components(separatedBy: "\n")
        if trailingNewline { rows.removeLast() }
        let pattern = try! NSRegularExpression(pattern: #"^(\s*)(?:[-+*] \[[ xX]\] |[-+*] |\d+\. |#{1,6} |> )?"#)
        let parts = rows.map { row -> (String, String, String) in
            let value = row as NSString
            let match = pattern.firstMatch(in: row, range: NSRange(location: 0, length: value.length))!
            let indent = value.substring(with: match.range(at: 1))
            let marker = value.substring(with: NSRange(location: (indent as NSString).length, length: match.range.length - (indent as NSString).length))
            return (indent, marker, value.substring(from: match.range.length))
        }
        let remove = !check && parts.allSatisfy {
            prefix == "1. " ? $0.1.range(of: #"^\d+\. $"#, options: .regularExpression) != nil : $0.1 == prefix
        }
        let allChecked = parts.allSatisfy { $0.1.range(of: #"^[-+*] \[[xX]\] $"#, options: .regularExpression) != nil }
        let replacement = parts.enumerated().map { index, part in
            let marker = check ? (allChecked ? "- [ ] " : "- [x] ") : (remove ? "" : (prefix == "1. " ? "\(index + 1). " : prefix))
            return part.0 + marker + part.2
        }.joined(separator: "\n") + (trailingNewline ? "\n" : "")
        breakUndoCoalescing()
        insertText(replacement, replacementRange: range)
        breakUndoCoalescing()
        if selection.length > 0 {
            setSelectedRange(NSRange(location: range.location, length: (replacement as NSString).length))
        } else {
            let delta = (replacement as NSString).length - range.length
            setSelectedRange(NSRange(location: max(range.location, min(range.location + (replacement as NSString).length, selection.location + delta)), length: 0))
        }
    }
    @objc func checklist(_ sender: Any?) { lines("- [ ] ") }
    @objc func checkItem(_ sender: Any?) { lines("", check: true) }
    @objc func bullets(_ sender: Any?) { lines("- ") }
    @objc func numbers(_ sender: Any?) { lines("1. ") }
    @objc func heading(_ sender: Any?) { lines("## ") }
    @objc func quote(_ sender: Any?) { lines("> ") }
}

final class NoteEditor: NSScrollView, NSTextViewDelegate {
    let text = MarkdownTextView()
    private var note: Note
    private let saveNote: (Note) throws -> Void
    private var pendingSave: DispatchWorkItem?
    var dirty: Bool { text.string != note.markdown }

    init(note: Note, save: @escaping (Note) throws -> Void, finish: @escaping () -> Void) {
        self.note = note; saveNote = save
        super.init(frame: .zero)
        hasVerticalScroller = true; borderType = .noBorder; drawsBackground = false
        text.minSize = .zero
        text.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        text.isVerticallyResizable = true; text.isHorizontallyResizable = false
        text.autoresizingMask = [.width]; text.textContainer?.widthTracksTextView = true
        text.textContainerInset = NSSize(width: 26, height: 12)
        text.font = .monospacedSystemFont(ofSize: 15, weight: .regular)
        text.isRichText = false; text.allowsUndo = true
        text.isAutomaticQuoteSubstitutionEnabled = false; text.isAutomaticDashSubstitutionEnabled = false
        text.isAutomaticTextReplacementEnabled = false; text.isAutomaticSpellingCorrectionEnabled = false
        text.drawsBackground = false; text.textColor = .labelColor; text.insertionPointColor = .labelColor
        text.setAccessibilityLabel("Note Markdown")
        text.string = note.markdown; text.delegate = self; text.finish = finish
        documentView = text
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
    func update(_ value: Note) {
        note = value; text.string = value.markdown; text.undoManager?.removeAllActions()
    }
    func textDidChange(_ notification: Notification) {
        pendingSave?.cancel()
        let work = DispatchWorkItem { [weak self] in _ = self?.flush() }
        pendingSave = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3, execute: work)
    }
    @discardableResult func flush() -> Bool {
        pendingSave?.cancel(); pendingSave = nil
        guard dirty else { return true }
        do {
            let value = Note(id: note.id, markdown: text.string)
            try saveNote(value); note = value
            return true
        } catch {
            if let window, window.attachedSheet == nil { NSAlert(error: error).beginSheetModal(for: window) }
            return false
        }
    }
}
