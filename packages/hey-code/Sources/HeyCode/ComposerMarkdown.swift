import AppKit

/// Markdown remains the text system's source, including its UTF-16 selection and undo offsets.
final class ComposerMarkdown: NSObject, NSTextStorageDelegate, NSLayoutManagerDelegate {
    // CSS tab-size uses the block's space advance, including its .01px word spacing.
    static let plainTabInterval = (" " as NSString).size(withAttributes: [.font: NSFont.systemFont(ofSize: 14)]).width * 4 + 0.04
    private static let codeTabInterval = (" " as NSString).size(withAttributes: [.font: NSFont.monospacedSystemFont(ofSize: 13, weight: .regular)]).width * 4 + 0.04
    private static let headingFonts = [CGFloat(20), 18, 16, 14].map { NSFont.systemFont(ofSize: $0, weight: .semibold) }
    private static let headingTabIntervals = headingFonts.map { (" " as NSString).size(withAttributes: [.font: $0]).width * 4 + 0.04 }
    private static let listZeroWidth = ("0" as NSString).size(withAttributes: [.font: NSFont.systemFont(ofSize: 14)]).width
    private static let listNumberFont = NSFont.monospacedDigitSystemFont(ofSize: 14, weight: .regular)
    // AppKit's default interval starts at x=0; code tabs start inside the 13pt padding.
    // These stops cover the composer's fixed 736pt maximum width before text wraps.
    private static let codeTabStops = stride(from: 13 + codeTabInterval, through: 736, by: codeTabInterval)
        .map { NSTextTab(textAlignment: .left, location: $0, options: [:]) }
    enum Mark: String { case bold, italic, code, strike
        var delimiter: String { switch self { case .bold: "**"; case .italic: "*"; case .code: "`"; case .strike: "~~" } }
    }
    struct Span: Hashable {
        var mark: Mark
        var opening: NSRange
        var closing: NSRange
        var body: NSRange { NSRange(location: NSMaxRange(opening), length: closing.location - NSMaxRange(opening)) }
        var range: NSRange { NSUnionRange(opening, closing) }
        func touches(_ selection: NSRange) -> Bool {
            selection.length == 0 ? selection.location >= range.location && selection.location <= NSMaxRange(range) : NSIntersectionRange(range, selection).length > 0
        }
    }
    struct Heading: Hashable {
        var prefix: NSRange
        var body: NSRange
        let level: Int
        var range: NSRange { NSUnionRange(prefix, body) }
        var font: NSFont { ComposerMarkdown.headingFonts[min(level - 1, 3)] }
        var size: CGFloat { font.pointSize }
        var lineHeight: CGFloat { size * 1.3 }
        var tabInterval: CGFloat { ComposerMarkdown.headingTabIntervals[min(level - 1, 3)] }
    }
    private struct Token { var range: NSRange; var character: unichar; let lineBreak: Bool }
    private static let tokenPattern = try! NSRegularExpression(pattern: #"\\[\s\S]?|`+|\*+|_+|~+|#+|\n"#)
    private var tokens: [Token] = []
    private var lineBreaks: [Int] = []
    private(set) var spans: [Span] = []
    private(set) var codeBlocks: [ComposerCodeBlock.Block] = []
    private(set) var headings: [Heading] = []
    private(set) var lists = ComposerList.Presentation(items: [], groups: [])
    private struct ListLayout {
        var bodyIndent: CGFloat
        var depth: Int
        var taskAncestor: Bool
        var tabStops: [NSTextTab]
    }
    private var listLayouts: [ListLayout] = []
    private var listSeparators: [NSRange] = []
    var typedHeadingLine: Int?
    struct InputState: Equatable {
        var literalLines = Set<Int>()
        var whitespaceLines = Set<Int>()
        var prefixes: [Int: Int] = [:]
        var literalLists: [Int: Int] = [:]
        var pendingLists = Set<Int>()
        var list = ComposerList.Input()
    }
    private(set) var inputState = InputState()
    private var inputUndoStart: InputState?
    private var inputUndoPending: InputState?
    private(set) var inputBeforeTyping: InputState?
    private var listInputChanged = false
    private struct ListInputRule {
        let range: NSRange
        let literal: String
        let wasList: Bool
        let previous: InputState
    }
    private var typedListRule: ListInputRule?
    private var preparedListRule: ListInputRule?
    private var listComposition: (line: Int, wasList: Bool)?
    private var markers: [NSRange] = []
    private var revealed = Set<NSRange>()
    private var prefixEnd: [Int] = []
    private var selection = NSRange(location: 0, length: 0)
    private var composing = false
    private var styling = false
    private var pendingStyle: NSRange?
    private var pendingFenceGlyphs: NSRange?
    // Keep the typed line's identity across Return/undo. It is deferred only at EOF;
    // a following LF commits it, and restored source starts without this transient state.
    var typedClosingLine: Int?
    weak var editor: NSTextView?
    private(set) var codeHighlighting: ComposerCodeHighlighting?

    struct Edit { let range: NSRange; let text: String; let selection: NSRange }
    func toggle(_ mark: Mark, in source: NSString, selection: NSRange) -> Edit? {
        guard selection.location <= source.length, NSMaxRange(selection) <= source.length else { return nil }
        let delimiter = mark.delimiter, count = delimiter.utf16.count
        if mark == .code, source.substring(with: selection).contains("\n") { return nil }
        if let span = spans.first(where: { $0.mark == mark && $0.range == selection }) {
            return Edit(range: span.range, text: source.substring(with: span.body), selection: NSRange(location: span.range.location, length: span.body.length))
        }
        if selection.location >= count, NSMaxRange(selection) + count <= source.length,
           source.substring(with: NSRange(location: selection.location - count, length: count)) == delimiter,
           source.substring(with: NSRange(location: NSMaxRange(selection), length: count)) == delimiter {
            return Edit(range: NSRange(location: selection.location - count, length: selection.length + 2 * count), text: source.substring(with: selection), selection: NSRange(location: selection.location - count, length: selection.length))
        }
        if let span = spans.first(where: { $0.mark == mark && selection.location >= $0.body.location && NSMaxRange(selection) <= NSMaxRange($0.body) }) {
            // Underscore emphasis cannot reopen inside a word after a partial toggle.
            let marker = mark.delimiter
            let before = source.substring(with: NSRange(location: span.body.location, length: selection.location - span.body.location))
            let after = source.substring(with: NSRange(location: NSMaxRange(selection), length: NSMaxRange(span.body) - NSMaxRange(selection)))
            let prefix = before.isEmpty ? "" : marker + before + marker
            let suffix = after.isEmpty ? "" : marker + after + marker
            return Edit(range: span.range, text: prefix + source.substring(with: selection) + suffix, selection: NSRange(location: span.range.location + prefix.utf16.count, length: selection.length))
        }
        var body = selection
        // The reference inline editor recognizes single-backtick spans. Never rewrite a literal
        // backtick selection into a different Markdown meaning using an ambiguous wrapper.
        if mark == .code, source.substring(with: selection).contains("`") { return nil }
        if mark != .code, body.length > 0 {
            let selected = source.substring(with: body) as NSString
            let trimmed = (selected as String).trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { return nil }
            let range = selected.range(of: trimmed)
            body = NSRange(location: selection.location + range.location, length: range.length)
        }
        return Edit(range: body, text: delimiter + source.substring(with: body) + delimiter, selection: NSRange(location: body.location + count, length: body.length))
    }

    func copy(_ source: NSString, selection: NSRange) -> String {
        var prefix = "", suffix = ""
        if let heading = headings(intersecting: selection).first,
           selection.location >= heading.body.location, selection.location <= NSMaxRange(heading.body),
           NSMaxRange(selection) > NSMaxRange(heading.body) {
            prefix = source.substring(with: heading.prefix)
        }
        if let item = listItems(intersecting: selection).first,
           selection.location >= item.body.location, selection.location <= NSMaxRange(item.body),
           NSMaxRange(selection) > NSMaxRange(item.body) {
            prefix = source.substring(with: item.prefix)
        }
        for span in spans {
            if selection.location >= span.body.location, selection.location < NSMaxRange(span.body) { prefix += source.substring(with: span.opening) }
            if NSMaxRange(selection) > span.body.location, NSMaxRange(selection) <= NSMaxRange(span.body) { suffix = source.substring(with: span.closing) + suffix }
        }
        return prefix + source.substring(with: selection) + suffix
    }

    func resetInputState() {
        typedHeadingLine = nil; inputState = InputState(); typedListRule = nil; preparedListRule = nil; inputBeforeTyping = nil; listInputChanged = false; listComposition = nil
    }

    func cancelListInputRule() { typedListRule = nil }

    func prepareListInput(_ source: NSString, selection: NSRange, text: String) -> Edit? {
        preparedListRule = nil
        guard selection.length == 0, selection.location <= source.length, !text.isEmpty,
              !text.contains("\n"), !text.contains("\r"),
              !blocks(intersecting: selection).contains(where: { NSLocationInRange(selection.location, $0.range) }) else { return nil }
        let line = cachedLineRange(selection, length: source.length), start = line.location
        let item = listItems(intersecting: selection).first { $0.prefix.location == start && selection.location >= $0.body.location }
        let previous = inputState
        var next = inputState, converted = false, inputRule = false, normalized: String?
        let literal: String
        if let item {
            guard case .bullet = lists.groups[item.group].kind, selection.location - item.body.location <= 4 else { return nil }
            let body = source.substring(with: NSRange(location: item.body.location, length: selection.location - item.body.location)) + text
            guard ["[ ] ", "[x] ", "[X] "].contains(body) else { return nil }
            literal = source.substring(with: NSRange(location: start, length: selection.location - start)) + text
            let prefix = NSMutableString(string: literal)
            prefix.replaceCharacters(in: NSRange(location: item.marker.location - start, length: 1), with: "-")
            if body == "[X] " { prefix.replaceCharacters(in: NSRange(location: item.body.location - start + 1, length: 1), with: "x") }
            normalized = prefix as String; converted = true; inputRule = true
            next.list.literalTaskLines.remove(start)
        } else {
            if let end = inputState.literalLists[start], selection.location > start + end, !inputState.pendingLists.contains(start) { return nil }
            let first = start < source.length ? source.character(at: start) : text.utf16.first!
            guard [42, 43, 45].contains(first) || (48...57).contains(first) else { return nil }
            if selection.location > start + 2, [42, 43, 45].contains(first), start + 1 < source.length,
               !CodeLanguage.whitespace.contains(UnicodeScalar(source.character(at: start + 1)) ?? " ") { return nil }
            literal = source.substring(with: NSRange(location: start, length: selection.location - start)) + text
            let prefix = literal as NSString
            func whitespace(_ index: Int) -> Bool {
                index < prefix.length && UnicodeScalar(prefix.character(at: index)).map { CodeLanguage.whitespace.contains($0) && $0.value != 10 && $0.value != 13 } == true
            }
            if [42, 43].contains(first), prefix.length == 2, whitespace(1) {
                converted = true; inputRule = true
                if ![32, 9].contains(prefix.character(at: 1)) { next.list.whitespaceLines.insert(start) }
            } else if (48...57).contains(first) {
                var end = 0
                while end < prefix.length, (48...57).contains(prefix.character(at: end)) { end += 1 }
                if end + 2 == prefix.length, [46, 41].contains(prefix.character(at: end)), whitespace(end + 1) {
                    converted = true; inputRule = true
                    if ![32, 9].contains(prefix.character(at: end + 1)) { next.list.whitespaceLines.insert(start) }
                }
            } else if first == 45 {
                if ["- [ ] ", "- [x] ", "- [X] "].contains(literal) {
                    converted = true; inputRule = true
                    if literal == "- [X] " { normalized = "- [x] " }
                } else {
                    var body = 1
                    while body < prefix.length, [32, 9].contains(prefix.character(at: body)) { body += 1 }
                    if body > 1, body < prefix.length {
                        let value = prefix.substring(from: body)
                        if value.count == 1, value != "[", value.unicodeScalars.allSatisfy({ !CodeLanguage.whitespace.contains($0) }) { converted = true; inputRule = true }
                    }
                }
            }
            if !converted {
                let parsed = ComposerList.parse(prefix, range: NSRange(location: 0, length: prefix.length))
                let candidate = parsed.items.first
                let body = candidate.map { prefix.substring(with: $0.body) } ?? ""
                let taskProgress = ["[", "[ ", "[x", "[X", "[ ]", "[x]", "[X]"].contains(body)
                    || candidate?.checked != nil && candidate?.body.length == 0 && candidate?.prefix.length == candidate?.marker.length
                let dashPending = first == 45 && candidate != nil && (body.unicodeScalars.allSatisfy { CodeLanguage.whitespace.contains($0) } || taskProgress)
                if let candidate, candidate.prefix.length > candidate.marker.length, !dashPending {
                    converted = true
                } else {
                    var boundary = candidate?.prefix.length ?? prefix.length
                    if [42, 43, 45].contains(first), prefix.length > 1, !whitespace(1) { boundary = 1 }
                    if candidate == nil, (48...57).contains(first) {
                        var digits = 0
                        while digits < prefix.length, (48...57).contains(prefix.character(at: digits)) { digits += 1 }
                        boundary = digits + (digits < prefix.length && [46, 41].contains(prefix.character(at: digits)) ? 1 : 0)
                    }
                    next.literalLists[start] = boundary
                    if dashPending { next.pendingLists.insert(start) } else { next.pendingLists.remove(start) }
                }
            }
        }
        if converted {
            next.literalLists.removeValue(forKey: start); next.pendingLists.remove(start)
            next.list.prefixes.removeValue(forKey: start)
        }
        if next != inputState { inputBeforeTyping = inputState; inputState = next; listInputChanged = true }
        if inputRule {
            preparedListRule = ListInputRule(range: NSRange(location: start, length: literal.utf16.count), literal: literal, wasList: item != nil, previous: previous)
            listInputChanged = true
        }
        guard let normalized, normalized != literal else { return nil }
        return Edit(range: NSRange(location: start, length: selection.location - start), text: normalized,
                    selection: NSRange(location: start + normalized.utf16.count, length: 0))
    }

    func finishListInput() { typedListRule = preparedListRule; preparedListRule = nil; inputBeforeTyping = nil }

    func beginListComposition(_ range: NSRange) {
        guard listComposition == nil, let source = editor?.string as NSString?, range.location <= source.length else { return }
        let item = listItems(intersecting: range).first { range.location >= $0.body.location && NSMaxRange(range) <= NSMaxRange($0.body) }
        listComposition = (cachedLineRange(range, length: source.length).location, item != nil)
    }

    func finishListComposition() {
        defer { listComposition = nil }
        guard let composition = listComposition, !composition.wasList, let source = editor?.string as NSString?, composition.line <= source.length else { return }
        let parsed = ComposerList.parse(source, range: NSRange(location: composition.line, length: 0), input: inputState.list)
        guard let item = parsed.items.first, item.body.length == 0 else { return }
        let bare = item.prefix.length == item.marker.length
        let dash = source.character(at: item.marker.location) == 45
        guard bare || dash else { return }
        var next = inputState
        next.literalLists[composition.line] = item.prefix.length
        if dash && !bare { next.pendingLists.insert(composition.line) }
        registerInputUndo(inputState); applyInputState(next)
    }

    func undoListInputRule(_ selection: NSRange) -> (edit: Edit?, input: InputState)? {
        guard selection.length == 0, let rule = typedListRule, selection.location == NSMaxRange(rule.range), let storage = editor?.textStorage else { return nil }
        typedListRule = nil
        var input = rule.previous
        if rule.wasList { input.list.literalTaskLines.insert(rule.range.location) }
        else {
            input.literalLists[rule.range.location] = listItems(intersecting: rule.range).first?.prefix.length ?? rule.range.length
            input.pendingLists.remove(rule.range.location)
        }
        let edit = (storage.string as NSString).substring(with: rule.range) == rule.literal ? nil : Edit(range: rule.range, text: rule.literal, selection: selection)
        return (edit, input)
    }

    private func resolvePendingLists(_ selection: NSRange) {
        guard !inputState.pendingLists.isEmpty, !composing, inputBeforeTyping == nil,
              editor?.undoManager?.isUndoing != true, editor?.undoManager?.isRedoing != true,
              let source = editor?.string as NSString? else { return }
        var next = inputState
        for line in inputState.pendingLists where line <= source.length {
            let newline = source.range(of: "\n", range: NSRange(location: line, length: source.length - line))
            let end = newline.location == NSNotFound ? source.length : newline.location
            guard selection.location < line || selection.location > end else { continue }
            next.pendingLists.remove(line)
            let parsed = ComposerList.parse(source, range: NSRange(location: line, length: end - line), input: next.list)
            if let item = parsed.items.first, item.checked != nil || item.prefix.length > item.marker.length { next.literalLists.removeValue(forKey: line) }
        }
        if next != inputState { registerInputUndo(inputState); applyInputState(next) }
    }

    @objc private func beginInputUndo(_ notification: Notification) { inputUndoStart = inputState; typedListRule = nil; preparedListRule = nil }
    @objc private func finishInputUndo(_ notification: Notification) {
        defer { inputUndoStart = nil; inputUndoPending = nil }
        if let pending = inputUndoPending { applyInputState(pending) }
    }
    func applyInputState(_ input: InputState) {
        guard input != inputState, let storage = editor?.textStorage else { return }
        inputState = input
        spans = parse(storage.string as NSString)
        let range = NSRange(location: 0, length: storage.length)
        lists = parseLists(storage.string as NSString, range: range)
        rebuildListLayouts(replacing: listLayouts.indices, count: lists.groups.count)
        refreshListSeparators(storage.string as NSString)
        queueStyle(range); pendingFenceGlyphs = range; finishEditing()
        editor?.enclosingScrollView?.invalidateIntrinsicContentSize()
    }
    func preserveHeadingPrefix(_ prefix: NSRange) {
        if headings(intersecting: prefix).contains(where: { $0.prefix == prefix }) { return }
        var input = inputState; input.prefixes[prefix.location] = prefix.length
        applyInputState(input)
    }
    private func restoreInputState(_ input: InputState) {
        registerInputUndo(inputUndoStart ?? inputState)
        inputUndoPending = input
    }
    private func registerInputUndo(_ input: InputState) {
        editor?.undoManager?.registerUndo(withTarget: self) { $0.restoreInputState(input) }
    }

    func prepareHeadingInput(_ source: NSString, selection: NSRange, text: String) -> Int? {
        guard selection.length == 0, selection.location <= source.length, text.utf16.count == 1,
              let scalar = text.unicodeScalars.first, CodeLanguage.whitespace.contains(scalar),
              scalar.value != 10, scalar.value != 13 else { return nil }
        var start = selection.location
        while start > 0, selection.location - start < 7, source.character(at: start - 1) == 35 { start -= 1 }
        guard (1...6).contains(selection.location - start), start == 0 || source.character(at: start - 1) == 10,
              !blocks(intersecting: NSRange(location: start, length: 0)).contains(where: { NSLocationInRange(start, $0.range) }) else { return nil }
        inputState.literalLines.remove(start)
        if scalar.value != 32 && scalar.value != 9 { inputState.whitespaceLines.insert(start) }
        return start
    }

    func setHeadingLiteral(at line: Int, _ literal: Bool) {
        guard let storage = editor?.textStorage else { return }
        if literal { inputState.literalLines.insert(line) } else { inputState.literalLines.remove(line) }
        typedHeadingLine = literal ? nil : line
        let old = headings(intersecting: NSRange(location: line, length: 0)).first?.range
        spans = parse(storage.string as NSString)
        refreshListSeparators(storage.string as NSString)
        if let range = old ?? headings(intersecting: NSRange(location: line, length: 0)).first?.range {
            queueStyle(range); pendingFenceGlyphs = pendingFenceGlyphs.map { NSUnionRange($0, range) } ?? range
            if line > 0 {
                let previous = NSRange(location: line - 1, length: 0)
                if let heading = headings(intersecting: previous).first, NSMaxRange(heading.range) == line - 1 { queueStyle(heading.range) }
                if let item = listItems(intersecting: previous).first, NSMaxRange(item.range) == line - 1 { queueStyle(item.range) }
                if let closing = blocks(intersecting: previous).first?.closing, NSMaxRange(closing) == line - 1 {
                    pendingFenceGlyphs = pendingFenceGlyphs.map { NSUnionRange($0, closing) } ?? closing
                }
            }
            finishEditing(); editor?.enclosingScrollView?.invalidateIntrinsicContentSize()
        }
    }

    func headingNewline(_ source: NSString, selection: NSRange) -> Edit? {
        guard let heading = headings(intersecting: selection).first,
              selection.location >= heading.body.location, NSMaxRange(selection) <= NSMaxRange(heading.body) else { return nil }
        if NSMaxRange(selection) == NSMaxRange(heading.body) {
            return Edit(range: selection, text: "\n", selection: NSRange(location: selection.location + 1, length: 0))
        }
        let prefix = source.substring(with: heading.prefix)
        if selection.location == heading.body.location {
            return Edit(range: NSRange(location: heading.prefix.location, length: heading.prefix.length + selection.length), text: "\n" + prefix,
                        selection: NSRange(location: heading.body.location + 1, length: 0))
        }
        return Edit(range: selection, text: "\n" + prefix,
                    selection: NSRange(location: selection.location + 1 + heading.prefix.length, length: 0))
    }

    func headingBoundary(_ source: NSString, selection: NSRange, keyCode: UInt16) -> Edit? {
        guard selection.length == 0 else { return nil }
        if keyCode == 51, let heading = headings(intersecting: selection).first, selection.location == heading.body.location {
            if heading.prefix.location == 0 {
                return heading.body.length == 0 ? Edit(range: heading.prefix, text: "", selection: NSRange(location: 0, length: 0))
                    : Edit(range: selection, text: "", selection: selection)
            }
            let previousEnd = heading.prefix.location - 1
            if let block = blocks(intersecting: NSRange(location: previousEnd, length: 0)).first,
               let closing = block.closing, NSMaxRange(closing) == previousEnd {
                if block.body.length == 0 {
                    return Edit(range: NSRange(location: block.opening.location, length: heading.prefix.location - block.opening.location), text: "",
                                selection: NSRange(location: block.opening.location + heading.prefix.length, length: 0))
                }
                let marks = intersecting(heading.body).flatMap { [$0.opening, $0.closing] }.filter { NSIntersectionRange($0, heading.body) == $0 }
                var text = "", position = heading.body.location
                for marker in marks.sorted(by: { $0.location < $1.location }) {
                    if marker.location > position { text += source.substring(with: NSRange(location: position, length: marker.location - position)) }
                    position = max(position, NSMaxRange(marker))
                }
                text += source.substring(with: NSRange(location: position, length: NSMaxRange(heading.body) - position))
                let end = NSMaxRange(block.body)
                return Edit(range: NSRange(location: end, length: NSMaxRange(heading.range) - end),
                            text: text + source.substring(with: NSRange(location: end, length: NSMaxRange(closing) - end)),
                            selection: NSRange(location: end, length: 0))
            }
            if previousEnd == 0 || source.character(at: previousEnd - 1) == 10 {
                return Edit(range: NSRange(location: previousEnd, length: 1), text: "", selection: NSRange(location: heading.body.location - 1, length: 0))
            }
            return Edit(range: NSRange(location: previousEnd, length: 1 + heading.prefix.length), text: "", selection: NSRange(location: previousEnd, length: 0))
        }
        if keyCode == 117, headings(intersecting: selection).contains(where: { NSMaxRange($0.body) == selection.location }),
           blocks(intersecting: NSRange(location: selection.location + 1, length: 0)).contains(where: { $0.opening.location == selection.location + 1 }) {
            return Edit(range: selection, text: "", selection: selection)
        }
        if keyCode == 117, selection.location < source.length, source.character(at: selection.location) == 10,
           let next = headings(intersecting: NSRange(location: selection.location + 1, length: 0)).first,
           next.prefix.location == selection.location + 1 {
            let empty = selection.location == 0 || source.character(at: selection.location - 1) == 10
            return Edit(range: NSRange(location: selection.location, length: 1 + (empty ? 0 : next.prefix.length)), text: "",
                        selection: NSRange(location: empty ? next.body.location - 1 : selection.location, length: 0))
        }
        return nil
    }

    func attach(to editor: NSTextView) {
        codeHighlighting?.reset()
        self.editor = editor
        let layout = Layout()
        editor.textContainer?.replaceLayoutManager(layout)
        layout.allowsNonContiguousLayout = true
        layout.delegate = self
        editor.textStorage?.delegate = self
        codeHighlighting = ComposerCodeHighlighting(editor: editor)
        if let undo = editor.undoManager {
            for name in [Notification.Name.NSUndoManagerWillUndoChange, .NSUndoManagerWillRedoChange] {
                NotificationCenter.default.addObserver(self, selector: #selector(beginInputUndo(_:)), name: name, object: undo)
            }
            for name in [Notification.Name.NSUndoManagerDidUndoChange, .NSUndoManagerDidRedoChange] {
                NotificationCenter.default.addObserver(self, selector: #selector(finishInputUndo(_:)), name: name, object: undo)
            }
        }
    }

    func textStorage(_ storage: NSTextStorage, willProcessEditing editedMask: NSTextStorageEditActions, range editedRange: NSRange, changeInLength delta: Int) {
        guard editedMask.contains(.editedCharacters), !styling else { return }
        let source = storage.string as NSString
        let previousLength = storage.length - delta
        let replaced = NSRange(location: editedRange.location, length: editedRange.length - delta)
        let firstListLine = cachedLineRange(NSRange(location: replaced.location, length: 0), length: previousLength)
        let removesLine = NSMaxRange(replaced) > NSMaxRange(firstListLine)
        let oldListLine = removesLine ? cachedLineRange(replaced, length: previousLength) : firstListLine
        var listFenceDirty: NSRange?
        var listStructureChanged = listInputChanged; listInputChanged = false
        let oldInput = inputBeforeTyping ?? inputState; inputBeforeTyping = nil
        defer {
            if oldInput != inputState, editor?.undoManager?.isUndoing != true, editor?.undoManager?.isRedoing != true { registerInputUndo(oldInput) }
        }
        let insertsLines = source.range(of: "\n", range: editedRange).location != NSNotFound
        defer { updateLists(source, replaced: replaced, inserted: editedRange, delta: delta, oldLine: oldListLine, changesLines: insertsLines || removesLine, force: listStructureChanged, fenceDirty: listFenceDirty) }
        func shiftedLines(_ lines: Set<Int>) -> Set<Int> {
            guard !lines.isEmpty else { return lines }
            return Set(lines.compactMap { line in
                if line == replaced.location, replaced.length == 0, !insertsLines { return line }
                if line >= NSMaxRange(replaced) { return line + delta }
                return line >= replaced.location ? nil : line
            })
        }
        inputState.literalLines = shiftedLines(inputState.literalLines); inputState.whitespaceLines = shiftedLines(inputState.whitespaceLines)
        inputState.pendingLists = shiftedLines(inputState.pendingLists)
        inputState.list.whitespaceLines = shiftedLines(inputState.list.whitespaceLines)
        inputState.list.literalTaskLines = shiftedLines(inputState.list.literalTaskLines)
        if !inputState.literalLists.isEmpty {
            inputState.literalLists = Dictionary(uniqueKeysWithValues: inputState.literalLists.compactMap { line, prefix in
                if line == replaced.location, replaced.length == 0, !insertsLines { return (line, prefix) }
                if line >= NSMaxRange(replaced) { return (line + delta, prefix) }
                return line >= replaced.location ? nil : (line, prefix)
            })
        }
        if !inputState.list.prefixes.isEmpty {
            inputState.list.prefixes = Dictionary(uniqueKeysWithValues: inputState.list.prefixes.compactMap { line, length in
                if NSMaxRange(replaced) <= line { return (line + delta, length) }
                return replaced.location < line + length ? nil : (line, length)
            })
        }
        if let item = listItems(intersecting: replaced).first,
           replaced.location >= item.body.location, NSMaxRange(replaced) <= NSMaxRange(item.body), !insertsLines, !listStructureChanged {
            let bodyStart = min(item.body.location, source.length)
            let leadingSpace = bodyStart < source.length && [32, 9].contains(source.character(at: bodyStart))
            let noSeparator = NSMaxRange(item.prefix) == NSMaxRange(item.marker)
            let possibleRule: Bool
            let possibleTask: Bool
            if case let .bullet(marker) = lists.groups[item.group].kind, marker != "+", bodyStart < source.length {
                possibleRule = source.character(at: bodyStart) == marker.utf16.first
                possibleTask = marker == "-" && source.character(at: bodyStart) == 91
            } else { possibleRule = false; possibleTask = false }
            if leadingSpace || noSeparator || possibleRule || possibleTask { inputState.list.prefixes[item.prefix.location] = item.prefix.length }
        }
        if !inputState.prefixes.isEmpty {
            inputState.prefixes = Dictionary(uniqueKeysWithValues: inputState.prefixes.compactMap { line, length in
                if NSMaxRange(replaced) <= line { return (line + delta, length) }
                return replaced.location < line + length ? nil : (line, length)
            })
        }
        if let heading = headings(intersecting: replaced).first,
           replaced.location == heading.body.location, !insertsLines,
           editedRange.location < source.length, [32, 9].contains(source.character(at: editedRange.location)) {
            inputState.prefixes[heading.prefix.location] = heading.prefix.length
        }
        codeHighlighting?.willEdit(replaced: replaced, delta: delta)
        if let line = typedClosingLine {
            let fence = blocks(intersecting: NSRange(location: line, length: 0)).first?.fence
            if replaced.location < line {
                typedClosingLine = NSMaxRange(replaced) <= line ? line + delta : nil
            }
            if let start = typedClosingLine, let fence, let marker = fence.first, start <= source.length,
               start == 0 || source.character(at: start - 1) == 10 {
                let newline = source.range(of: "\n", range: NSRange(location: start, length: source.length - start))
                let end = newline.location == NSNotFound ? source.length : newline.location
                let line = NSRange(location: start, length: end - start)
                let partial = source.substring(with: line).allSatisfy { $0 == marker }
                if !partial && !ComposerCodeBlock.closes(source, line: line, fence: fence) { typedClosingLine = nil }
            } else { typedClosingLine = nil }
        }
        let afterTokens = replaced.location > (tokens.last.map { NSMaxRange($0.range) } ?? -1)
        let lastIsFence = afterTokens && (tokens.last.map { token in
            guard (token.character == 96 || token.character == 126) && token.range.length >= 3 else { return false }
            return token.range.location == 0 || source.character(at: token.range.location - 1) == 10
        } ?? false)
        if afterTokens, !lastIsFence,
           Self.tokenPattern.firstMatch(in: storage.string, range: editedRange) == nil {
            rebaseBlocks(replaced: replaced, delta: delta)
            rebaseHeadings(replaced: replaced, delta: delta)
            rebaseLineBreaks(replaced: replaced, delta: delta)
            queueStyle(editedRange)
            return
        }
        // Ordinary edits away from delimiter boundaries only shift cached offsets. Insertion
        // beside a delimiter is also safe when its whitespace/flanking rules remain unchanged.
        if canRebase(source, replaced: replaced, inserted: editedRange) {
            rebaseBlocks(replaced: replaced, delta: delta)
            rebaseHeadings(replaced: replaced, delta: delta)
            rebaseLineBreaks(replaced: replaced, delta: delta)
            func shifted(_ range: NSRange) -> NSRange {
                range.location >= NSMaxRange(replaced) ? NSRange(location: range.location + delta, length: range.length) : range
            }
            if delta != 0 {
                for i in tokens.indices where tokens[i].range.location >= NSMaxRange(replaced) { tokens[i].range.location += delta }
                for i in spans.indices where spans[i].closing.location >= NSMaxRange(replaced) { spans[i].opening = shifted(spans[i].opening); spans[i].closing.location += delta }
                for i in markers.indices where markers[i].location >= NSMaxRange(replaced) { markers[i].location += delta }
                for i in prefixEnd.indices where prefixEnd[i] >= NSMaxRange(replaced) { prefixEnd[i] += delta }
                revealed = Set(revealed.map(shifted))
            }
            queueStyle(editedRange)
            return
        }
        let changesLines = insertsLines || removesLine
        // Only tokenize the changed neighborhood. A 100k-character literal line stays cheap to type in.
        var start = max(0, replaced.location - 2), end = min(previousLength, NSMaxRange(replaced) + 2)
        for token in tokens where token.range.location <= end && NSMaxRange(token.range) >= start {
            start = min(start, token.range.location); end = max(end, NSMaxRange(token.range))
        }
        var remaining: [Token] = []
        for var token in tokens {
            if token.range.location >= start && token.range.location < end { continue }
            if token.range.location >= end { token.range.location += delta }
            remaining.append(token)
        }
        let changed = NSRange(location: start, length: max(0, end + delta - start))
        let added = Self.tokenPattern.matches(in: storage.string, range: changed).map { Token(range: $0.range, character: source.character(at: $0.range.location), lineBreak: source.character(at: NSMaxRange($0.range) - 1) == 10) }
        tokens = (remaining + added).sorted { $0.range.location < $1.range.location }
        lineBreaks = tokens.filter(\.lineBreak).map { NSMaxRange($0.range) - 1 }
        func moved(_ range: NSRange) -> NSRange {
            let begin = range.location >= NSMaxRange(replaced) ? range.location + delta : min(range.location, replaced.location)
            let finish = NSMaxRange(range) >= NSMaxRange(replaced) ? NSMaxRange(range) + delta : NSMaxRange(range)
            return NSRange(location: max(0, begin), length: max(0, finish - begin))
        }
        let oldBlocks = codeBlocks.map { block -> ComposerCodeBlock.Block in
            var block = block
            block.opening = moved(block.opening); block.body = moved(block.body); block.closing = block.closing.map(moved)
            return block
        }
        let old = spans.map { span -> Span in
            var span = span
            span.opening = moved(span.opening); span.closing = moved(span.closing)
            return span
        }
        let oldHeadings = headings.map { heading -> Heading in
            var heading = heading
            heading.prefix = moved(heading.prefix); heading.body = moved(heading.body)
            return heading
        }
        spans = parse(source)
        markers = spans.flatMap { [$0.opening, $0.closing] }.sorted { $0.location < $1.location }
        var maximum = 0
        prefixEnd = spans.map { maximum = max(maximum, NSMaxRange($0.range)); return maximum }
        let oldSet = Set(old), newSet = Set(spans)
        var dirty = editedRange
        for span in old where !newSet.contains(span) { dirty = NSUnionRange(dirty, span.range) }
        for span in spans where !oldSet.contains(span) { dirty = NSUnionRange(dirty, span.range) }
        let oldHeadingSet = Set(oldHeadings), newHeadingSet = Set(headings)
        if oldHeadingSet != newHeadingSet { listStructureChanged = true }
        for heading in oldHeadings where !newHeadingSet.contains(heading) { dirty = NSUnionRange(dirty, heading.range) }
        for heading in headings where !oldHeadingSet.contains(heading) { dirty = NSUnionRange(dirty, heading.range) }
        for prefix in Set(oldHeadings.map(\.prefix)).symmetricDifference(Set(headings.map(\.prefix))) {
            pendingFenceGlyphs = pendingFenceGlyphs.map { NSUnionRange($0, prefix) } ?? prefix
        }
        let oldBlockSet = Set(oldBlocks), newBlockSet = Set(codeBlocks)
        if oldBlockSet != newBlockSet { listFenceDirty = NSRange(location: 0, length: previousLength) }
        for block in oldBlocks where !newBlockSet.contains(block) { dirty = NSUnionRange(dirty, block.range) }
        for block in codeBlocks where !oldBlockSet.contains(block) { dirty = NSUnionRange(dirty, block.range) }
        if changesLines || oldHeadingSet != newHeadingSet || oldBlockSet != newBlockSet {
            for heading in oldHeadings where !newHeadingSet.contains(heading) {
                dirty = NSUnionRange(dirty, NSRange(location: heading.prefix.location, length: min(storage.length, NSMaxRange(heading.range) + 1) - heading.prefix.location))
            }
            let start = max(0, dirty.location - 1), end = min(storage.length, NSMaxRange(dirty) + 1)
            for heading in headings(intersecting: NSRange(location: start, length: max(0, end - start))) {
                dirty = NSUnionRange(dirty, NSRange(location: heading.prefix.location, length: min(storage.length, NSMaxRange(heading.range) + 1) - heading.prefix.location))
            }
            if let closing = blocks(intersecting: NSRange(location: start, length: 0)).first?.closing, NSMaxRange(closing) == start {
                pendingFenceGlyphs = pendingFenceGlyphs.map { NSUnionRange($0, closing) } ?? closing
            }
        }
        let oldFences = Set(oldBlocks.flatMap { [$0.opening] + ($0.closing.map { [$0] } ?? []) })
        let newFences = Set(codeBlocks.flatMap { [$0.opening] + ($0.closing.map { [$0] } ?? []) })
        for fence in oldFences.symmetricDifference(newFences) {
            pendingFenceGlyphs = pendingFenceGlyphs.map { NSUnionRange($0, fence) } ?? fence
        }
        dirty = NSIntersectionRange(dirty, NSRange(location: 0, length: storage.length))
        queueStyle(dirty)
        // Storage invalidates edited characters and styled ranges after this callback. Do not
        // invalidate its old glyph tree while it is still processing the new character count.
        revealed = revealedMarkers(selection, composing: composing)
    }

    private func queueStyle(_ range: NSRange) { pendingStyle = pendingStyle.map { NSUnionRange($0, range) } ?? range }

    private func rebaseBlocks(replaced: NSRange, delta: Int) {
        guard delta != 0 else { return }
        for i in codeBlocks.indices {
            if codeBlocks[i].opening.location >= NSMaxRange(replaced) {
                codeBlocks[i].opening.location += delta; codeBlocks[i].body.location += delta
                if codeBlocks[i].closing != nil { codeBlocks[i].closing!.location += delta }
            } else if replaced.location >= codeBlocks[i].body.location && NSMaxRange(replaced) <= NSMaxRange(codeBlocks[i].body) {
                codeBlocks[i].body.length += delta
                if codeBlocks[i].closing != nil { codeBlocks[i].closing!.location += delta }
            }
        }
    }

    private func rebaseHeadings(replaced: NSRange, delta: Int) {
        guard delta != 0 else { return }
        let start = headings(intersecting: replaced).startIndex
        for index in start..<headings.count {
            if headings[index].prefix.location >= NSMaxRange(replaced) {
                headings[index].prefix.location += delta; headings[index].body.location += delta
            } else if replaced.location >= headings[index].body.location && NSMaxRange(replaced) <= NSMaxRange(headings[index].body) {
                headings[index].body.length += delta
            }
        }
    }

    func headings(intersecting range: NSRange) -> ArraySlice<Heading> {
        var lower = 0, upper = headings.count
        while lower < upper {
            let middle = (lower + upper) / 2
            if NSMaxRange(headings[middle].range) < range.location { lower = middle + 1 } else { upper = middle }
        }
        let start = lower
        while lower < headings.count, headings[lower].prefix.location <= NSMaxRange(range) { lower += 1 }
        return headings[start..<lower]
    }

    func listItems(intersecting range: NSRange) -> ArraySlice<ComposerList.Item> {
        var lower = 0, upper = lists.items.count
        while lower < upper {
            let middle = (lower + upper) / 2
            if NSMaxRange(lists.items[middle].range) < range.location { lower = middle + 1 } else { upper = middle }
        }
        let start = lower
        while lower < lists.items.count, lists.items[lower].prefix.location <= NSMaxRange(range) { lower += 1 }
        return lists.items[start..<lower]
    }

    private func cachedLineRange(_ range: NSRange, length: Int) -> NSRange {
        var lower = 0, upper = lineBreaks.count
        while lower < upper {
            let middle = (lower + upper) / 2
            if lineBreaks[middle] < range.location { lower = middle + 1 } else { upper = middle }
        }
        let start = lower > 0 ? lineBreaks[lower - 1] + 1 : 0
        upper = lineBreaks.count
        while lower < upper {
            let middle = (lower + upper) / 2
            if lineBreaks[middle] < NSMaxRange(range) { lower = middle + 1 } else { upper = middle }
        }
        let end = lower < lineBreaks.count ? lineBreaks[lower] : length
        return NSRange(location: start, length: max(0, end - start))
    }

    private func rebaseLineBreaks(replaced: NSRange, delta: Int) {
        guard delta != 0 else { return }
        var lower = 0, upper = lineBreaks.count
        while lower < upper {
            let middle = (lower + upper) / 2
            if lineBreaks[middle] < NSMaxRange(replaced) { lower = middle + 1 } else { upper = middle }
        }
        for index in lower..<lineBreaks.count { lineBreaks[index] += delta }
    }

    private func rebaseLists(replaced: NSRange, delta: Int) {
        guard delta != 0 else { return }
        listSeparators = listSeparators.compactMap { separator in
            if separator.location >= NSMaxRange(replaced) { return NSRange(location: separator.location + delta, length: separator.length) }
            return NSIntersectionRange(separator, replaced).length > 0 ? nil : separator
        }
        let start = listItems(intersecting: replaced).startIndex
        for index in start..<lists.items.count {
            if lists.items[index].prefix.location >= NSMaxRange(replaced) {
                lists.items[index].prefix.location += delta; lists.items[index].body.location += delta; lists.items[index].marker.location += delta
            } else if replaced.location >= lists.items[index].body.location, NSMaxRange(replaced) <= NSMaxRange(lists.items[index].body) {
                lists.items[index].body.length += delta
            }
        }
        for index in lists.groups.indices {
            if lists.groups[index].range.location >= NSMaxRange(replaced) { lists.groups[index].range.location += delta }
            else if NSMaxRange(lists.groups[index].range) >= NSMaxRange(replaced) { lists.groups[index].range.length += delta }
        }
    }

    private func parseLists(_ source: NSString, range: NSRange) -> ComposerList.Presentation {
        let exclusions = codeBlocks.map(\.range) + inputState.literalLists.keys.map { NSRange(location: $0, length: 1) }
        return ComposerList.parse(source, range: range, excluding: exclusions, input: inputState.list)
    }

    private func updateLists(_ source: NSString, replaced: NSRange, inserted: NSRange, delta: Int, oldLine: NSRange, changesLines: Bool, force: Bool, fenceDirty: NSRange?) {
        let item = listItems(intersecting: replaced).first
        if !force, fenceDirty == nil, !changesLines {
            if let item, item.checked != nil, replaced == NSRange(location: NSMaxRange(item.marker) - 2, length: 1), inserted.length == 1,
               [32, 120, 88].contains(source.character(at: inserted.location)) {
                let index = listItems(intersecting: replaced).startIndex
                lists.items[index] = ComposerList.Item(prefix: item.prefix, body: item.body, marker: item.marker, checked: source.character(at: inserted.location) != 32, group: item.group)
                return
            }
            if let item, replaced.location >= item.body.location, NSMaxRange(replaced) <= NSMaxRange(item.body) {
                rebaseLists(replaced: replaced, delta: delta); return
            }
            if item == nil, replaced.location > oldLine.location + 1, oldLine.location < source.length,
               ![9, 32, 42, 43, 45, 95].contains(source.character(at: oldLine.location)),
               !(48...57).contains(source.character(at: oldLine.location)) {
                rebaseLists(replaced: replaced, delta: delta); return
            }
        }
        var affected = oldLine
        if let fenceDirty { affected = NSUnionRange(affected, fenceDirty) }
        // Complete adjacent roots must be reparsed together: changing one separator can join
        // groups or move a subtree. Ordinary body edits never enter this path.
        for group in lists.groups.reversed() where group.parent == nil && NSMaxRange(group.range) + 1 >= affected.location && group.range.location <= NSMaxRange(affected) + 1 {
            affected = NSUnionRange(affected, group.range)
        }
        for group in lists.groups where group.parent == nil && NSMaxRange(group.range) + 1 >= affected.location && group.range.location <= NSMaxRange(affected) + 1 {
            affected = NSUnionRange(affected, group.range)
        }
        let firstItem = lists.items.firstIndex { $0.prefix.location >= affected.location } ?? lists.items.count
        var lastItem = firstItem
        while lastItem < lists.items.count, lists.items[lastItem].prefix.location <= NSMaxRange(affected) { lastItem += 1 }
        let firstGroup = lists.groups.firstIndex { $0.range.location >= affected.location } ?? lists.groups.count
        var lastGroup = firstGroup
        while lastGroup < lists.groups.count, lists.groups[lastGroup].range.location <= NSMaxRange(affected) { lastGroup += 1 }
        let start = min(affected.location, source.length)
        let end = min(source.length, max(start, NSMaxRange(affected) + delta))
        let changed = NSRange(location: start, length: end - start)
        var parsed = parseLists(source, range: changed)
        let groupDelta = parsed.groups.count - (lastGroup - firstGroup)
        rebaseLists(replaced: replaced, delta: delta)
        for index in lastItem..<lists.items.count { lists.items[index].group += groupDelta }
        for index in lastGroup..<lists.groups.count {
            if let parent = lists.groups[index].parent { lists.groups[index].parent = parent + groupDelta }
        }
        for index in parsed.items.indices { parsed.items[index].group += firstGroup }
        for index in parsed.groups.indices { if let parent = parsed.groups[index].parent { parsed.groups[index].parent = parent + firstGroup } }
        lists.items.replaceSubrange(firstItem..<lastItem, with: parsed.items)
        lists.groups.replaceSubrange(firstGroup..<lastGroup, with: parsed.groups)
        rebuildListLayouts(replacing: firstGroup..<lastGroup, count: parsed.groups.count)
        refreshListSeparators(source)
        let dirty = NSRange(location: start, length: min(source.length, end + 1) - start)
        queueStyle(dirty); pendingFenceGlyphs = pendingFenceGlyphs.map { NSUnionRange($0, dirty) } ?? dirty
        if start > 0 {
            if let heading = headings(intersecting: NSRange(location: start - 1, length: 0)).first { queueStyle(heading.range) }
            if let closing = blocks(intersecting: NSRange(location: start - 1, length: 0)).first?.closing, NSMaxRange(closing) == start - 1 {
                pendingFenceGlyphs = pendingFenceGlyphs.map { NSUnionRange($0, closing) } ?? closing
            }
        }
    }

    private func refreshListSeparators(_ source: NSString) {
        var next: [NSRange] = []
        for group in lists.groups where group.parent == nil {
            let blank = NSMaxRange(group.range) + 1
            guard blank < source.length, source.character(at: blank) == 10 else { continue }
            var following = blank + 1
            while following < source.length, source.character(at: following) == 10 { following += 1 }
            guard following < source.length,
                  !headings(intersecting: NSRange(location: following, length: 0)).contains(where: { $0.prefix.location == following }),
                  !blocks(intersecting: NSRange(location: following, length: 0)).contains(where: { $0.opening.location == following }),
                  !listItems(intersecting: NSRange(location: following, length: 0)).contains(where: { $0.prefix.location == following }),
                  source.character(at: following) != 62 else { continue }
            let newline = source.range(of: "\n", range: NSRange(location: following, length: source.length - following))
            let end = newline.location == NSNotFound ? source.length : newline.location
            if [42, 45, 95].contains(source.character(at: following)) {
                let marker = source.character(at: following)
                var cursor = following, count = 0
                while cursor < end {
                    let unit = source.character(at: cursor)
                    if unit == marker { count += 1 }
                    else if unit != 32 && unit != 9 { break }
                    cursor += 1
                }
                if cursor == end, count >= 3 { continue }
            }
            next.append(NSRange(location: blank, length: 1))
        }
        for range in Set(listSeparators).symmetricDifference(Set(next)) {
            queueStyle(range); pendingFenceGlyphs = pendingFenceGlyphs.map { NSUnionRange($0, range) } ?? range
        }
        listSeparators = next
    }

    private func rebuildListLayouts(replacing range: Range<Int>, count: Int) {
        var tabs: [CGFloat: [NSTextTab]] = [:]
        for geometry in listLayouts { tabs[geometry.bodyIndent] = geometry.tabStops }
        listLayouts.replaceSubrange(range, with: repeatElement(ListLayout(bodyIndent: 0, depth: 0, taskAncestor: false, tabStops: []), count: count))
        for index in range.lowerBound..<(range.lowerBound + count) {
            let group = lists.groups[index], parent = group.parent.map { listLayouts[$0] }
            let width: CGFloat, body: CGFloat, depth: Int
            switch group.kind {
            case .ordered:
                width = max(20, CGFloat(min(11, max(3, group.widestMarkerLength + 1))) * Self.listZeroWidth)
                body = (parent?.bodyIndent ?? 0) + width; depth = parent?.depth ?? 0
            case .bullet:
                width = max(20, Self.listZeroWidth * 2)
                body = (parent?.bodyIndent ?? 0) + width; depth = (parent?.depth ?? 0) + 1
            case .task:
                width = 23.2
                body = (parent?.bodyIndent ?? 0) + (parent?.taskAncestor == true ? 22 : 0) + width; depth = (parent?.depth ?? 0) + 1
            }
            let stops = tabs[body] ?? stride(from: body + Self.plainTabInterval, through: max(body + Self.plainTabInterval, 736), by: Self.plainTabInterval)
                .map { NSTextTab(textAlignment: .left, location: $0, options: [:]) }
            tabs[body] = stops
            listLayouts[index] = ListLayout(bodyIndent: body, depth: depth, taskAncestor: group.kind == .task || parent?.taskAncestor == true, tabStops: stops)
        }
    }

    private func listMargin(from previous: Int?, to next: Int?) -> CGFloat {
        guard previous != next else { return 0 }
        func ancestors(_ index: Int?) -> [Int] {
            var path: [Int] = [], next = index
            while let index = next { path.append(index); next = lists.groups[index].parent }
            return path
        }
        var before = ancestors(previous), after = ancestors(next)
        while let first = before.last, first == after.last { before.removeLast(); after.removeLast() }
        return before.contains { lists.groups[$0].kind != .task } || after.contains { lists.groups[$0].kind != .task } ? 10.4 : 0
    }

    private func listEndMargin(_ group: Int) -> CGFloat {
        var index = group
        while let parent = lists.groups[index].parent {
            if lists.groups[index].kind != .task { return 10.4 }
            index = parent
        }
        return 0
    }

    func blocks(intersecting range: NSRange) -> ArraySlice<ComposerCodeBlock.Block> {
        var lower = 0, upper = codeBlocks.count
        while lower < upper {
            let middle = (lower + upper) / 2
            if NSMaxRange(codeBlocks[middle].range) < range.location { lower = middle + 1 } else { upper = middle }
        }
        let start = lower
        while lower < codeBlocks.count, codeBlocks[lower].opening.location <= NSMaxRange(range) { lower += 1 }
        return codeBlocks[start..<lower]
    }

    func finishEditing() {
        guard let storage = editor?.textStorage, let range = pendingStyle else { return }
        pendingStyle = nil
        // Keep syntax styling out of the character-edit transaction: expanding that transaction's
        // edited range to an entire span makes NSTextView move a typed caret past the closing mark.
        styling = true
        storage.beginEditing()
        style(storage, range: NSIntersectionRange(range, NSRange(location: 0, length: storage.length)))
        storage.endEditing()
        styling = false
        if let range = pendingFenceGlyphs, let layout = editor?.layoutManager {
            pendingFenceGlyphs = nil
            let changed = NSIntersectionRange(range, NSRange(location: 0, length: storage.length))
            layout.invalidateGlyphs(forCharacterRange: changed, changeInLength: 0, actualCharacterRange: nil)
            layout.invalidateLayout(forCharacterRange: changed, actualCharacterRange: nil)
        }
        if let highlighting = codeHighlighting { highlighting.finishEditing(blocks: blocks(intersecting: highlighting.visible)) }
        editor?.needsLayout = true
    }

    private func canRebase(_ source: NSString, replaced: NSRange, inserted: NSRange) -> Bool {
        guard Self.tokenPattern.firstMatch(in: source as String, range: inserted) == nil else { return false }
        func nonspace(_ index: Int) -> Bool {
            guard index >= 0, index < source.length, let scalar = UnicodeScalar(source.character(at: index)) else { return false }
            return !CharacterSet.whitespacesAndNewlines.contains(scalar)
        }
        func word(_ index: Int) -> Bool {
            guard index >= 0, index < source.length, let scalar = UnicodeScalar(source.character(at: index)) else { return false }
            return CharacterSet.alphanumerics.contains(scalar)
        }
        for token in tokens {
            if NSIntersectionRange(token.range, replaced).length > 0 || token.range.location < replaced.location && NSMaxRange(token.range) > replaced.location { return false }
            if (token.character == 96 || token.character == 126), token.range.length >= 3 {
                let newLocation = token.range.location + (token.range.location >= NSMaxRange(replaced) ? inserted.length - replaced.length : 0)
                let previousNewline = source.range(of: "\n", options: .backwards, range: NSRange(location: 0, length: newLocation))
                let nextNewline = source.range(of: "\n", range: NSRange(location: newLocation, length: source.length - newLocation))
                let start = previousNewline.location == NSNotFound ? 0 : NSMaxRange(previousNewline)
                let end = nextNewline.location == NSNotFound ? source.length : nextNewline.location
                if inserted.location >= start && inserted.location <= end,
                   token.range.location >= NSMaxRange(replaced) || newLocation == start { return false }
            }
            if NSMaxRange(token.range) == replaced.location {
                if replaced.length > 0 || !nonspace(inserted.location) || !nonspace(NSMaxRange(inserted)) { return false }
                if token.character == 95, word(inserted.location) != word(NSMaxRange(inserted)) { return false }
            }
            if token.range.location == NSMaxRange(replaced) {
                if replaced.length > 0 || !nonspace(inserted.location - 1) || !nonspace(NSMaxRange(inserted) - 1) { return false }
                if token.character == 95, word(inserted.location - 1) != word(NSMaxRange(inserted) - 1) { return false }
            }
        }
        return true
    }

    private func parse(_ source: NSString) -> [Span] {
        var result: [Span] = [], stack: [(mark: Mark, range: NSRange, character: unichar)] = []
        var code: Token?, fence: (opening: NSRange, marker: String)?, lineStart = 0
        codeBlocks.removeAll(keepingCapacity: true)
        headings.removeAll(keepingCapacity: true)
        func whitespace(_ index: Int) -> Bool {
            guard index >= 0, index < source.length else { return true }
            return UnicodeScalar(source.character(at: index)).map { CharacterSet.whitespacesAndNewlines.contains($0) } ?? false
        }
        func word(_ index: Int) -> Bool {
            guard index >= 0, index < source.length else { return false }
            return UnicodeScalar(source.character(at: index)).map { CharacterSet.alphanumerics.contains($0) } ?? true
        }
        for (tokenIndex, token) in tokens.enumerated() {
            let ch = token.character, range = token.range
            if ch == 10 { lineStart = NSMaxRange(range); code = nil; stack.removeAll(); continue }
            if ch == 92 {
                if NSMaxRange(range) > range.location + 1 && source.character(at: NSMaxRange(range) - 1) == 10 {
                    lineStart = NSMaxRange(range); code = nil; stack.removeAll()
                }
                continue
            }
            if (ch == 96 || ch == 126), range.length >= 3, range.location == lineStart {
                let newline = source.range(of: "\n", range: NSRange(location: range.location, length: source.length - range.location))
                let end = newline.location == NSNotFound ? source.length : newline.location
                let line = NSRange(location: range.location, length: end - range.location)
                if let current = fence {
                    if ComposerCodeBlock.closes(source, line: line, fence: current.marker), !(typedClosingLine == line.location && end == source.length) {
                        let start = NSMaxRange(current.opening) + 1
                        codeBlocks.append(.init(opening: current.opening, body: NSRange(location: start, length: max(0, line.location - 1 - start)), closing: line, fence: current.marker))
                        fence = nil; stack.removeAll(); code = nil; continue
                    }
                } else if end < source.length, let marker = ComposerCodeBlock.opens(source, line: line) {
                    fence = (line, marker); stack.removeAll(); code = nil; continue
                }
            }
            if fence != nil { continue }
            if ch == 35 {
                if range.location == lineStart, range.length <= 6, NSMaxRange(range) < source.length, !inputState.literalLines.contains(lineStart) {
                    var body = NSMaxRange(range)
                    while body < source.length {
                        let unit = source.character(at: body)
                        if let length = inputState.prefixes[lineStart], body >= lineStart + length { break }
                        guard unit == 32 || unit == 9 || (inputState.whitespaceLines.contains(lineStart) && unit != 10 && unit != 13 && UnicodeScalar(unit).map { CodeLanguage.whitespace.contains($0) } == true) else { break }
                        body += 1
                    }
                    if body > NSMaxRange(range) {
                        let newline = source.range(of: "\n", range: NSRange(location: body, length: source.length - body))
                        let end = newline.location == NSNotFound ? source.length : newline.location
                        headings.append(Heading(prefix: NSRange(location: range.location, length: body - range.location), body: NSRange(location: body, length: end - body), level: range.length))
                    }
                }
                continue
            }
            if ch == 96 {
                if let opening = code {
                    if range.length == 1, range.location > NSMaxRange(opening.range) {
                        result.append(Span(mark: .code, opening: opening.range, closing: range)); code = nil
                    }
                } else if range.length == 1 {
                    // An unmatched backtick is literal; it must not swallow later emphasis.
                    let closing = tokens.dropFirst(tokenIndex + 1).first { $0.character == 10 || $0.character == 96 }
                    if closing?.character == 96, closing?.range.length == 1 { code = token }
                }
                continue
            }
            if code != nil { continue }
            let canClose = !whitespace(range.location - 1) && (ch != 95 || !word(NSMaxRange(range)))
            let canOpen = !whitespace(NSMaxRange(range)) && (ch != 95 || !word(range.location - 1))
            var cursor = range.location
            while cursor < NSMaxRange(range) {
                let available = NSMaxRange(range) - cursor
                if let top = stack.last, canClose, top.character == ch, top.range.length <= available,
                   !(top.mark == .italic && available == 2 && canOpen && !stack.contains(where: { $0.mark == .bold })) {
                    stack.removeLast()
                    result.append(Span(mark: top.mark, opening: top.range, closing: NSRange(location: cursor, length: top.range.length)))
                    cursor += top.range.length
                } else if canOpen, ch != 126 || available >= 2 {
                    let count = ch == 126 || available >= 2 ? 2 : 1
                    let mark: Mark = ch == 126 ? .strike : count == 2 ? .bold : .italic
                    if stack.contains(where: { $0.mark == mark }) { break }
                    stack.append((mark, NSRange(location: cursor, length: count), ch)); cursor += count
                } else { break }
            }
        }
        if let fence {
            let start = NSMaxRange(fence.opening) + 1
            codeBlocks.append(.init(opening: fence.opening, body: NSRange(location: start, length: source.length - start), closing: nil, fence: fence.marker))
        }
        return result.sorted { $0.range.location < $1.range.location }
    }

    private func style(_ storage: NSTextStorage, range: NSRange) {
        guard range.length > 0 else { return }
        var boundaries = Set([range.location, NSMaxRange(range)])
        for block in blocks(intersecting: range) {
            for offset in [block.opening.location, NSMaxRange(block.range)] where offset > range.location && offset < NSMaxRange(range) { boundaries.insert(offset) }
        }
        for heading in headings(intersecting: range) {
            for offset in [heading.prefix.location, min(storage.length, NSMaxRange(heading.range) + 1)] where offset > range.location && offset < NSMaxRange(range) { boundaries.insert(offset) }
        }
        for item in listItems(intersecting: range) {
            for offset in [item.prefix.location, min(storage.length, NSMaxRange(item.range) + 1)] where offset > range.location && offset < NSMaxRange(range) { boundaries.insert(offset) }
        }
        for span in intersecting(range) {
            for offset in [span.opening.location, NSMaxRange(span.opening), span.closing.location, NSMaxRange(span.closing)] where offset > range.location && offset < NSMaxRange(range) { boundaries.insert(offset) }
        }
        let offsets = boundaries.sorted()
        for (start, end) in zip(offsets, offsets.dropFirst()) {
            let part = NSRange(location: start, length: end - start), active = intersecting(NSRange(location: start, length: 0))
            let heading = headings(intersecting: part).first { start >= $0.prefix.location && start <= NSMaxRange($0.body) }
            let item = listItems(intersecting: part).first { start >= $0.prefix.location && start <= NSMaxRange($0.body) && !revealed.contains($0.prefix) }
            let size = heading?.size ?? 14, baseFont = heading?.font ?? NSFont.systemFont(ofSize: 14)
            let strong = active.contains { $0.mark == .bold && NSLocationInRange(start, $0.body) }
            let emphasis = active.contains { $0.mark == .italic && NSLocationInRange(start, $0.body) }
            var font = baseFont, strike = false
            for span in active where NSLocationInRange(start, span.body) {
                switch span.mark {
                case .bold:
                    font = heading == nil ? NSFontManager.shared.convert(font, toHaveTrait: .boldFontMask) : NSFont.systemFont(ofSize: size, weight: .black)
                    if emphasis { font = NSFontManager.shared.convert(font, toHaveTrait: .italicFontMask) }
                case .italic: font = NSFontManager.shared.convert(font, toHaveTrait: .italicFontMask)
                case .strike: strike = true
                case .code:
                    font = .monospacedSystemFont(ofSize: size * 0.92, weight: heading == nil ? .regular : strong ? .black : .semibold)
                    if heading != nil && emphasis { font = NSFontManager.shared.convert(font, toHaveTrait: .italicFontMask) }
                }
            }
            var color = heading?.level == 6 ? CodeColor.mutedText : CodeColor.text
            for span in active where NSLocationInRange(start, span.opening) || NSLocationInRange(start, span.closing) {
                if span.mark == .code {
                    font = .monospacedSystemFont(ofSize: size * 0.92, weight: heading == nil ? .regular : strong ? .black : .semibold)
                    if heading != nil && emphasis { font = NSFontManager.shared.convert(font, toHaveTrait: .italicFontMask) }
                }
                else { font = baseFont; color = CodeColor.mutedText.withAlphaComponent(0.75); strike = false }
            }
            var desired: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: color]
            let paragraph = NSMutableParagraphStyle()
            paragraph.tabStops = []
            if blocks(intersecting: part).contains(where: { NSLocationInRange(start, $0.range) }) {
                desired[.font] = NSFont.monospacedSystemFont(ofSize: 13, weight: .regular)
                paragraph.minimumLineHeight = 17.875; paragraph.maximumLineHeight = 17.875
                paragraph.firstLineHeadIndent = 13; paragraph.headIndent = 13; paragraph.tailIndent = -13
                paragraph.tabStops = Self.codeTabStops
                paragraph.defaultTabInterval = Self.codeTabInterval
                desired[.baselineOffset] = 0
            } else if let item {
                let geometry = listLayouts[item.group]
                paragraph.minimumLineHeight = 22.75; paragraph.maximumLineHeight = 22.75
                paragraph.firstLineHeadIndent = geometry.bodyIndent; paragraph.headIndent = geometry.bodyIndent
                paragraph.defaultTabInterval = Self.plainTabInterval; paragraph.tabStops = geometry.tabStops
                let previous = item.prefix.location > 0 ? listItems(intersecting: NSRange(location: item.prefix.location - 1, length: 0)).first : nil
                paragraph.paragraphSpacingBefore = item.prefix.location == 0 ? 0 : listMargin(from: previous?.group, to: item.group)
                let next = NSMaxRange(item.range) + 1
                let followedByBlock = listItems(intersecting: NSRange(location: next, length: 0)).contains { $0.prefix.location == next }
                    || headings(intersecting: NSRange(location: next, length: 0)).contains { $0.prefix.location == next }
                    || blocks(intersecting: NSRange(location: next, length: 0)).contains { $0.opening.location == next }
                paragraph.paragraphSpacing = followedByBlock ? 0 : NSMaxRange(item.range) == storage.length ? listEndMargin(item.group) : listMargin(from: item.group, to: nil)
                desired[.baselineOffset] = 3
            } else if let heading {
                paragraph.minimumLineHeight = heading.lineHeight; paragraph.maximumLineHeight = heading.lineHeight
                paragraph.paragraphSpacingBefore = heading.prefix.location == 0 ? 0 : 20
                let next = NSMaxRange(heading.range) + 1
                let followedByBlock = headings(intersecting: NSRange(location: next, length: 0)).contains { $0.prefix.location == next }
                    || blocks(intersecting: NSRange(location: next, length: 0)).contains { $0.opening.location == next }
                    || listItems(intersecting: NSRange(location: next, length: 0)).contains { $0.prefix.location == next && lists.groups[$0.group].kind != .task }
                paragraph.paragraphSpacing = NSMaxRange(heading.range) == storage.length || followedByBlock ? 0 : 8
                paragraph.defaultTabInterval = heading.tabInterval
                desired[.baselineOffset] = max(0, (heading.lineHeight - (editor?.layoutManager?.defaultLineHeight(for: baseFont) ?? heading.lineHeight)) / 2)
            } else {
                paragraph.minimumLineHeight = 22.75; paragraph.maximumLineHeight = 22.75
                paragraph.defaultTabInterval = Self.plainTabInterval
                desired[.baselineOffset] = 3
            }
            desired[.paragraphStyle] = paragraph
            if strike { desired[.strikethroughStyle] = NSUnderlineStyle.single.rawValue }
            storage.enumerateAttributes(in: part, options: .longestEffectiveRangeNotRequired) { current, run, _ in
                for key: NSAttributedString.Key in [.font, .foregroundColor, .strikethroughStyle, .backgroundColor, .paragraphStyle, .baselineOffset] {
                    if let value = desired[key] {
                        if (current[key] as? NSObject)?.isEqual(value) != true { storage.addAttribute(key, value: value, range: run) }
                    } else if current[key] != nil { storage.removeAttribute(key, range: run) }
                }
            }
        }
    }

    func updateSelection(_ selection: NSRange, composing: Bool) {
        self.selection = selection; self.composing = composing
        resolvePendingLists(selection)
        let next = revealedMarkers(selection, composing: composing)
        let previous = revealed; revealed = next
        guard let layout = editor?.layoutManager else { return }
        // Selection changes invalidate only markers entering or leaving source reveal.
        for range in previous.symmetricDifference(next) {
            if let item = listItems(intersecting: range).first, item.prefix == range { queueStyle(item.range) }
            if NSMaxRange(range) <= (editor?.textStorage?.length ?? 0) {
                layout.invalidateGlyphs(forCharacterRange: range, changeInLength: 0, actualCharacterRange: nil)
                layout.invalidateLayout(forCharacterRange: range, actualCharacterRange: nil)
            }
        }
        if next != previous {
            editor?.needsDisplay = true
            editor?.enclosingScrollView?.invalidateIntrinsicContentSize()
        }
    }

    private func revealedMarkers(_ selection: NSRange, composing: Bool) -> Set<NSRange> {
        let marked = editor?.markedRange() ?? NSRange(location: NSNotFound, length: 0)
        let focus = composing && editor?.hasMarkedText() == true && marked.location != NSNotFound ? NSUnionRange(selection, marked) : selection
        var ranges = intersecting(focus).filter { $0.touches(focus) }.flatMap { [$0.opening, $0.closing] }
        if composing {
            ranges += headings(intersecting: focus).filter { NSIntersectionRange($0.prefix, focus).length > 0 || NSLocationInRange(focus.location, $0.prefix) }.map(\.prefix)
            ranges += listItems(intersecting: focus).filter { NSIntersectionRange($0.prefix, focus).length > 0 || NSLocationInRange(focus.location, $0.prefix) }.map(\.prefix)
        }
        return Set(ranges)
    }

    private func intersecting(_ range: NSRange) -> ArraySlice<Span> {
        var lower = 0, upper = prefixEnd.count
        while lower < upper {
            let middle = (lower + upper) / 2
            if prefixEnd[middle] < range.location { lower = middle + 1 } else { upper = middle }
        }
        let start = lower
        while lower < spans.count, spans[lower].range.location <= NSMaxRange(range) { lower += 1 }
        return spans[start..<lower]
    }

    func layoutManager(_ layoutManager: NSLayoutManager, shouldGenerateGlyphs glyphs: UnsafePointer<CGGlyph>, properties props: UnsafePointer<NSLayoutManager.GlyphProperty>, characterIndexes indexes: UnsafePointer<Int>, font: NSFont, forGlyphRange range: NSRange) -> Int {
        guard range.length > 0, !markers.isEmpty || !codeBlocks.isEmpty || !headings.isEmpty || !lists.items.isEmpty else { return 0 }
        let characterIndexes = UnsafeBufferPointer(start: indexes, count: range.length)
        let first = characterIndexes.min()!, last = characterIndexes.max()!
        let characters = NSRange(location: first, length: last - first + 1)
        let spans = intersecting(characters)
        let codeMarkers = Set(spans.filter { $0.mark == .code }.flatMap { [$0.opening.location, $0.closing.location] }.filter { NSLocationInRange($0, characters) })
        let fences = blocks(intersecting: characters).flatMap { [$0.opening] + ($0.closing.map { [$0] } ?? []) }.filter { NSIntersectionRange($0, characters).length > 0 }
        let prefixes = (headings(intersecting: characters).map(\.prefix) + listItems(intersecting: characters).map(\.prefix)).filter { NSIntersectionRange($0, characters).length > 0 }.sorted { $0.location < $1.location }
        guard !codeMarkers.isEmpty || !fences.isEmpty || !prefixes.isEmpty || spans.contains(where: { NSIntersectionRange($0.opening, characters).length > 0 || NSIntersectionRange($0.closing, characters).length > 0 }) else { return 0 }
        var properties = Array(UnsafeBufferPointer(start: props, count: range.length))
        var prefix = 0
        var fence = 0
        var marker = 0, upper = markers.count
        while marker < upper {
            let middle = (marker + upper) / 2
            if NSMaxRange(markers[middle]) <= first { marker = middle + 1 } else { upper = middle }
        }
        for i in properties.indices {
            while prefix > 0, NSMaxRange(prefixes[prefix - 1]) > indexes[i] { prefix -= 1 }
            while prefix < prefixes.count, NSMaxRange(prefixes[prefix]) <= indexes[i] { prefix += 1 }
            while fence > 0, NSMaxRange(fences[fence - 1]) > indexes[i] { fence -= 1 }
            while fence < fences.count, NSMaxRange(fences[fence]) <= indexes[i] { fence += 1 }
            while marker > 0, NSMaxRange(markers[marker - 1]) > indexes[i] { marker -= 1 }
            while marker < markers.count, NSMaxRange(markers[marker]) <= indexes[i] { marker += 1 }
            if prefix < prefixes.count, NSLocationInRange(indexes[i], prefixes[prefix]), !revealed.contains(prefixes[prefix]) { properties[i] = .controlCharacter }
            else if fence < fences.count, NSLocationInRange(indexes[i], fences[fence]) { properties[i] = .controlCharacter }
            else if codeMarkers.contains(indexes[i]) { properties[i] = .controlCharacter }
            else if marker < markers.count, NSLocationInRange(indexes[i], markers[marker]), !revealed.contains(markers[marker]) { properties[i] = .null }
        }
        properties.withUnsafeBufferPointer { layoutManager.setGlyphs(glyphs, properties: $0.baseAddress!, characterIndexes: indexes, font: font, forGlyphRange: range) }
        return range.length
    }

    private func codeSpan(at index: Int) -> Span? {
        intersecting(NSRange(location: index, length: 0)).first { $0.mark == .code && ($0.opening.location == index || $0.closing.location == index) }
    }

    func layoutManager(_ layoutManager: NSLayoutManager, shouldUse action: NSLayoutManager.ControlCharacterAction, forControlCharacterAt index: Int) -> NSLayoutManager.ControlCharacterAction {
        let headingPrefix = headings(intersecting: NSRange(location: index, length: 0)).contains { NSLocationInRange(index, $0.prefix) && !revealed.contains($0.prefix) }
        let listPrefix = listItems(intersecting: NSRange(location: index, length: 0)).contains { NSLocationInRange(index, $0.prefix) && !revealed.contains($0.prefix) }
        return codeSpan(at: index) == nil && hiddenFence(at: index) == nil && !headingPrefix && !listPrefix ? action : .whitespace
    }

    func layoutManager(_ layoutManager: NSLayoutManager, boundingBoxForControlGlyphAt glyph: Int, for container: NSTextContainer, proposedLineFragment rect: NSRect, glyphPosition position: NSPoint, characterIndex index: Int) -> NSRect {
        guard let span = codeSpan(at: index), let font = layoutManager.textStorage?.attribute(.font, at: index, effectiveRange: nil) as? NSFont else { return .zero }
        let advance = revealed.contains(span.opening) ? ("`" as NSString).size(withAttributes: [.font: font]).width : 0
        // The source backticks reserve native caret positions and the reference's .25em padding.
        return NSRect(x: 0, y: 0, width: font.pointSize * 0.25 + advance, height: 0)
    }

    private func hiddenFence(at index: Int) -> ComposerCodeBlock.Block? {
        blocks(intersecting: NSRange(location: index, length: 0)).first { NSLocationInRange(index, $0.opening) || $0.closing.map { NSLocationInRange(index, $0) } == true }
    }

    private func topMargin(_ block: ComposerCodeBlock.Block) -> CGFloat { block.opening.location == 0 ? 0 : 10.4 }
    private func bottomMargin(_ block: ComposerCodeBlock.Block) -> CGFloat {
        guard let closing = block.closing, let storage = editor?.textStorage, NSMaxRange(closing) < storage.length else { return 0 }
        let next = NSMaxRange(closing) + 1
        return blocks(intersecting: NSRange(location: next, length: 0)).contains(where: { $0.opening.location == next })
            || headings(intersecting: NSRange(location: next, length: 0)).contains(where: { $0.prefix.location == next })
            || listItems(intersecting: NSRange(location: next, length: 0)).contains(where: { $0.prefix.location == next && lists.groups[$0.group].kind != .task }) ? 0 : 10.4
    }

    func layoutManager(_ manager: NSLayoutManager, shouldSetLineFragmentRect rect: UnsafeMutablePointer<NSRect>, lineFragmentUsedRect used: UnsafeMutablePointer<NSRect>, baselineOffset baseline: UnsafeMutablePointer<CGFloat>, in container: NSTextContainer, forGlyphRange glyphs: NSRange) -> Bool {
        guard glyphs.length > 0 else { return false }
        let characters = manager.characterRange(forGlyphRange: glyphs, actualGlyphRange: nil)
        if let separator = listSeparator(at: characters.location), NSLocationInRange(characters.location, separator) {
            rect.pointee.size.height = 0; used.pointee.size.height = 0; baseline.pointee = 0
            return true
        }
        guard let block = blocks(intersecting: characters).first(where: { NSLocationInRange(characters.location, $0.range) }) else { return false }
        if NSLocationInRange(characters.location, block.opening) {
            let margin = topMargin(block)
            rect.pointee.size.height = 35 + margin; used.pointee.origin.y += margin; used.pointee.size.height = 35
            return true
        }
        if let closing = block.closing, NSLocationInRange(characters.location, closing) {
            let empty = closing.location == block.body.location
            rect.pointee.size.height = (empty ? 17.875 : 0) + 9 + bottomMargin(block)
            used.pointee.size.height = empty ? 17.875 : 9
            return true
        }
        if block.closing == nil, NSMaxRange(characters) == NSMaxRange(block.body),
           let storage = manager.textStorage, storage.length > 0, (storage.string as NSString).character(at: storage.length - 1) != 10 {
            rect.pointee.size.height += 9
            return true
        }
        return false
    }

    func layoutManager(_ manager: NSLayoutManager, didCompleteLayoutFor container: NSTextContainer?, atEnd flag: Bool) {
        if flag, let container, let storage = manager.textStorage, storage.length > 0,
           (storage.string as NSString).character(at: storage.length - 1) == 10,
           (headings.last.map({ NSMaxRange($0.range) == storage.length - 1 }) == true || lists.items.last.map({ NSMaxRange($0.range) == storage.length - 1 }) == true),
           manager.extraLineFragmentTextContainer === container {
            var rect = manager.extraLineFragmentRect, used = manager.extraLineFragmentUsedRect
            rect.size.height = 22.75; used.size.height = 22.75
            rect.origin.x = 0; rect.size.width = container.containerSize.width; used.origin.x = 0
            manager.setExtraLineFragmentRect(rect, usedRect: used, textContainer: container)
        }
        if flag, let container, let block = codeBlocks.last, block.closing == nil,
           let storage = manager.textStorage, storage.length > 0, (storage.string as NSString).character(at: storage.length - 1) == 10,
           manager.extraLineFragmentTextContainer === container {
            var rect = manager.extraLineFragmentRect
            rect.origin.x = 13; rect.size.width = max(0, container.containerSize.width - 26); rect.size.height = 26.875
            var used = rect; used.size.width = 0; used.size.height = 17.875
            manager.setExtraLineFragmentRect(rect, usedRect: used, textContainer: container)
        }
        if !codeBlocks.isEmpty { editor?.needsLayout = true }
    }

    var changeCodeLanguage: ((Int, String) -> Void)?
    var changeTaskCheck: ((Int, Bool) -> Void)?
    private var codeHeaders: [CodeLanguageButton] = []
    private var listCheckboxes: [ListCheckbox] = []
    private var viewportObserver: NSObjectProtocol?
    deinit {
        NotificationCenter.default.removeObserver(self)
        if let viewportObserver { NotificationCenter.default.removeObserver(viewportObserver) }
    }

    func observeCodeViewport() {
        if let viewportObserver { NotificationCenter.default.removeObserver(viewportObserver); self.viewportObserver = nil }
        guard let clip = editor?.enclosingScrollView?.contentView else { return }
        clip.postsBoundsChangedNotifications = true
        viewportObserver = NotificationCenter.default.addObserver(forName: NSView.boundsDidChangeNotification, object: clip, queue: .main) { [weak self] _ in
            self?.editor?.needsLayout = true
        }
    }

    func resetCodeHeaders() {
        for header in codeHeaders { header.closePicker(); header.removeFromSuperview() }
        codeHeaders.removeAll()
    }

    func resetListCheckboxes() {
        for checkbox in listCheckboxes { checkbox.removeFromSuperview() }
        listCheckboxes.removeAll()
    }

    func updateListCheckboxes() {
        guard let editor, editor.window != nil, let layout = editor.layoutManager, let container = editor.textContainer, let storage = editor.textStorage else {
            resetListCheckboxes(); return
        }
        let visible = editor.visibleRect
        let glyphs = layout.glyphRange(forBoundingRect: visible.offsetBy(dx: -editor.textContainerOrigin.x, dy: -editor.textContainerOrigin.y), in: container)
        let characters = layout.characterRange(forGlyphRange: glyphs, actualGlyphRange: nil)
        var available = listCheckboxes, active: [ListCheckbox] = []
        for item in listItems(intersecting: characters) where item.checked != nil && NSLocationInRange(item.prefix.location, characters) && !revealed.contains(item.prefix) {
            let glyph = layout.glyphIndexForCharacter(at: item.prefix.location)
            let line = layout.lineFragmentUsedRect(forGlyphAt: glyph, effectiveRange: nil)
            let frame = NSRect(x: editor.textContainerOrigin.x + listLayouts[item.group].bodyIndent - 23.2,
                               y: editor.textContainerOrigin.y + line.minY + (22.75 - 15.2) / 2, width: 15.2, height: 15.2)
            guard frame.intersects(visible) else { continue }
            let location = NSMaxRange(item.marker) - 2
            let matching = available.firstIndex { $0.tag == location }
            let checkbox = matching.map { available.remove(at: $0) } ?? (available.isEmpty ? ListCheckbox(frame: .zero) : available.removeLast())
            checkbox.tag = location; checkbox.state = item.checked == true ? .on : .off; checkbox.isEnabled = editor.isEditable && !editor.hasMarkedText()
            var length = min(160, item.body.length)
            let source = storage.string as NSString
            if length > 0, (0xD800...0xDBFF).contains(source.character(at: item.body.location + length - 1)) { length -= 1 }
            checkbox.setAccessibilityLabel("Task item checkbox for " + source.substring(with: NSRange(location: item.body.location, length: length)))
            checkbox.change = { [weak self, weak checkbox] in
                guard let self, let checkbox, self.editor?.isEditable == true else { return }
                self.changeTaskCheck?(checkbox.tag, checkbox.state == .on)
            }
            checkbox.frame = frame; checkbox.needsDisplay = true
            if checkbox.superview !== editor { editor.addSubview(checkbox) }
            active.append(checkbox)
        }
        for checkbox in available { checkbox.removeFromSuperview() }
        listCheckboxes = active
    }

    private final class ListCheckbox: NSButton {
        var change: (() -> Void)?
        override var isFlipped: Bool { true }
        override init(frame: NSRect) {
            super.init(frame: frame)
            setButtonType(.switch); title = ""; isBordered = false; focusRingType = .exterior; refusesFirstResponder = true
            target = self; action = #selector(changed)
            setAccessibilityIdentifier("composer-task-checkbox")
        }
        required init?(coder: NSCoder) { fatalError() }
        @objc private func changed() { change?() }
        override func draw(_ dirtyRect: NSRect) {
            let box = NSBezierPath(roundedRect: bounds.insetBy(dx: 0.5, dy: 0.5), xRadius: 2, yRadius: 2)
            if state == .on {
                NSColor.controlAccentColor.setFill(); box.fill()
                let check = NSBezierPath(); check.move(to: NSPoint(x: 3.4, y: 7.5)); check.line(to: NSPoint(x: 6.5, y: 10.5)); check.line(to: NSPoint(x: 11.8, y: 4.8))
                NSColor.white.setStroke(); check.lineWidth = 1.8; check.lineCapStyle = .round; check.lineJoinStyle = .round; check.stroke()
            } else {
                NSColor.textBackgroundColor.setFill(); box.fill()
                NSColor.secondaryLabelColor.setStroke(); box.lineWidth = 1; box.stroke()
            }
        }
    }

    func updateCodeHeaders() {
        guard let editor, editor.window != nil, let layout = editor.layoutManager, let container = editor.textContainer, let storage = editor.textStorage else {
            resetCodeHeaders(); codeHighlighting?.reset(); return
        }
        if codeBlocks.isEmpty {
            resetCodeHeaders(); codeHighlighting?.update(blocks: codeBlocks[...], visible: NSRange(location: 0, length: 0)); return
        }
        let visible = editor.visibleRect
        let rect = visible.offsetBy(dx: -editor.textContainerOrigin.x, dy: -editor.textContainerOrigin.y)
        let glyphs = layout.glyphRange(forBoundingRect: rect, in: container)
        let characters = layout.characterRange(forGlyphRange: glyphs, actualGlyphRange: nil)
        codeHighlighting?.update(blocks: blocks(intersecting: characters), visible: characters)
        var available = codeHeaders, active: [CodeLanguageButton] = []
        for block in blocks(intersecting: characters) where NSLocationInRange(block.opening.location, characters) {
            let glyph = layout.glyphIndexForCharacter(at: block.opening.location)
            let line = layout.lineFragmentRect(forGlyphAt: glyph, effectiveRange: nil)
            let origin = NSPoint(x: editor.textContainerOrigin.x + 7, y: editor.textContainerOrigin.y + line.minY + topMargin(block) + 7)
            guard NSRect(origin: origin, size: NSSize(width: max(0, container.containerSize.width - 14), height: 24)).intersects(visible) else { continue }
            let matching = available.firstIndex { $0.tag == block.opening.location }
            let header = matching.map { available.remove(at: $0) } ?? (available.isEmpty ? CodeLanguageButton(frame: .zero) : available.removeLast())
            if header.tag != block.opening.location { header.closePicker() }
            header.tag = block.opening.location
            let info = NSRange(location: block.opening.location + block.fence.utf16.count, length: block.opening.length - block.fence.utf16.count)
            header.rawInfo = (storage.string as NSString).substring(with: info)
            header.isEnabled = editor.isEditable
            header.setAccessibilityIdentifier("composer-code-language")
            header.choose = { [weak self, weak header] info in
                guard let self, let header, self.editor?.isEditable == true else { return }
                self.changeCodeLanguage?(header.tag, info)
            }
            header.frame = NSRect(origin: origin, size: NSSize(width: min(header.intrinsicContentSize.width, max(0, container.containerSize.width - 14)), height: 24))
            if header.superview !== editor { editor.addSubview(header) }
            active.append(header)
        }
        for header in available { header.closePicker(); header.removeFromSuperview() }
        codeHeaders = active
    }

    func listSeparator(at position: Int) -> NSRange? {
        var lower = 0, upper = listSeparators.count
        while lower < upper {
            let middle = (lower + upper) / 2
            if NSMaxRange(listSeparators[middle]) < position { lower = middle + 1 } else { upper = middle }
        }
        return lower < listSeparators.count && listSeparators[lower].location <= position ? listSeparators[lower] : nil
    }

    func sourcePrefix(at position: Int) -> NSRange? {
        let point = NSRange(location: position, length: 0)
        if let heading = headings(intersecting: point).first, position <= NSMaxRange(heading.prefix) { return heading.prefix }
        if let item = listItems(intersecting: point).first, position <= NSMaxRange(item.prefix) { return item.prefix }
        return listSeparator(at: position)
    }

    func caret(_ range: NSRange, previous: NSRange, lineStart: Bool) -> NSRange {
        guard let storage = editor?.textStorage, NSMaxRange(range) <= storage.length else { return range }
        if range.length > 0 {
            var start = range.location, end = NSMaxRange(range)
            if let prefix = sourcePrefix(at: start), NSLocationInRange(start, prefix),
               lineStart || (start < previous.location && end == NSMaxRange(previous)) {
                start = lineStart || prefix.location == 0 ? NSMaxRange(prefix) : prefix.location - 1
            }
            if let prefix = sourcePrefix(at: end), NSLocationInRange(end, prefix),
               end > NSMaxRange(previous), range.location == previous.location { end = NSMaxRange(prefix) }
            return NSRange(location: start, length: max(0, end - start))
        }
        if let prefix = sourcePrefix(at: range.location), NSLocationInRange(range.location, prefix) {
            let destination = listSeparator(at: range.location) == prefix && range.location < previous.location ? max(0, prefix.location - 1) : NSMaxRange(prefix)
            return NSRange(location: destination, length: 0)
        }
        guard let block = blocks(intersecting: range).first else { return range }
        if range.location >= block.opening.location && range.location < block.body.location {
            let destination = range.location < previous.location && block.opening.location > 0 ? block.opening.location - 1 : block.body.location
            return NSRange(location: destination, length: 0)
        }
        if let closing = block.closing, range.location > NSMaxRange(block.body), range.location <= NSMaxRange(closing) {
            let destination = range.location > previous.location && NSMaxRange(closing) < storage.length ? NSMaxRange(closing) + 1 : NSMaxRange(block.body)
            return NSRange(location: destination, length: 0)
        }
        return range
    }

    func emptyClosedBlock(at range: NSRange) -> Bool {
        range.length == 0 && blocks(intersecting: range).contains { $0.body.location == range.location && $0.body.length == 0 && $0.closing?.location == range.location }
    }

    func followingCodeContent(at position: Int) -> ComposerCodeBlock.Following? {
        guard let storage = editor?.textStorage, position < storage.length else { return nil }
        let source = storage.string as NSString, point = NSRange(location: position, length: 0)
        let heading = headings(intersecting: point).first { $0.prefix.location == position }
        let item = listItems(intersecting: point).first { $0.prefix.location == position }
        let body: NSRange
        if let heading { body = heading.body }
        else if let item { body = item.body }
        else {
            let newline = source.range(of: "\n", range: NSRange(location: position, length: source.length - position))
            body = NSRange(location: position, length: (newline.location == NSNotFound ? source.length : newline.location) - position)
        }
        let inline = intersecting(body).filter { NSIntersectionRange($0.body, body).length > 0 }
        let marks = inline.flatMap { [$0.opening, $0.closing] }.filter { NSIntersectionRange($0, body) == $0 }.sorted { $0.location < $1.location }
        var text = "", cursor = body.location, contentStart = body.location
        for marker in marks {
            if marker.location > cursor { text += source.substring(with: NSRange(location: cursor, length: marker.location - cursor)) }
            cursor = max(cursor, NSMaxRange(marker))
            if marker.location == contentStart { contentStart = NSMaxRange(marker) }
        }
        text += source.substring(with: NSRange(location: cursor, length: NSMaxRange(body) - cursor))
        let hasChildren: Bool
        if let item, let next = listItems(intersecting: NSRange(location: NSMaxRange(item.range) + 1, length: 0)).first {
            hasChildren = lists.groups[next.group].parent == item.group
        } else { hasChildren = false }
        return ComposerCodeBlock.Following(body: body, text: text, contentStart: contentStart,
                                           list: item.map { lists.groups[$0.group].range }, hasChildren: hasChildren, hasMarks: !inline.isEmpty)
    }

    /// AppKit otherwise divides the last visible glyph among its following null markers.
    final class Layout: NSLayoutManager {
        override func usedRect(for container: NSTextContainer) -> NSRect {
            var used = super.usedRect(for: container)
            if let markdown = delegate as? ComposerMarkdown, markdown.codeBlocks.last?.closing == nil,
               !markdown.codeBlocks.isEmpty, extraLineFragmentTextContainer === container {
                return NSUnionRect(used, extraLineFragmentRect)
            }
            if let markdown = delegate as? ComposerMarkdown, let storage = textStorage,
               firstUnlaidCharacterIndex() >= storage.length,
               let item = markdown.lists.items.last, NSMaxRange(item.range) == storage.length {
                used.size.height += markdown.listEndMargin(item.group)
            }
            return used
        }

        private func drawCodeSegment(_ rect: NSRect, top: Bool, bottom: Bool) {
            guard rect.width > 0, rect.height > 0 else { return }
            NSGraphicsContext.saveGraphicsState()
            NSBezierPath(rect: rect).addClip()
            var extended = rect
            if !top { extended.origin.y -= 8; extended.size.height += 8 }
            if !bottom { extended.size.height += 8 }
            CodeColor.composerCode.setFill()
            NSBezierPath(roundedRect: extended, xRadius: 8, yRadius: 8).fill()
            let outline = NSBezierPath(roundedRect: extended.insetBy(dx: 0.5, dy: 0.5), xRadius: 7.5, yRadius: 7.5)
            CodeColor.composerCodeBorder.setStroke(); outline.lineWidth = 1; outline.stroke()
            NSGraphicsContext.restoreGraphicsState()
        }

        override func drawBackground(forGlyphRange range: NSRange, at origin: NSPoint) {
            if range.length > 0, let markdown = delegate as? ComposerMarkdown, let storage = textStorage {
                let characters = characterRange(forGlyphRange: range, actualGlyphRange: nil)
                for block in markdown.blocks(intersecting: characters) {
                    let visible = NSIntersectionRange(block.range, characters)
                    guard visible.length > 0 else { continue }
                    enumerateLineFragments(forGlyphRange: glyphRange(forCharacterRange: visible, actualCharacterRange: nil)) { line, _, container, glyphs, _ in
                        let part = self.characterRange(forGlyphRange: glyphs, actualGlyphRange: nil)
                        guard NSLocationInRange(part.location, block.range) else { return }
                        let top = NSLocationInRange(part.location, block.opening)
                        let closed = block.closing.map { NSLocationInRange(part.location, $0) } ?? false
                        let openEnd = block.closing == nil && NSMaxRange(part) == NSMaxRange(block.body) && (storage.string as NSString).character(at: storage.length - 1) != 10
                        let before = top ? markdown.topMargin(block) : 0, after = closed ? markdown.bottomMargin(block) : 0
                        self.drawCodeSegment(NSRect(x: origin.x, y: origin.y + line.minY + before, width: container.containerSize.width, height: line.height - before - after), top: top, bottom: closed || openEnd)
                    }
                }
                for span in markdown.intersecting(characters) where span.mark == .code {
                    guard let font = storage.attribute(.font, at: span.body.location, effectiveRange: nil) as? NSFont else { continue }
                    let visible = glyphRange(forCharacterRange: NSIntersectionRange(span.range, characters), actualCharacterRange: nil)
                    guard visible.length > 0 else { continue }
                    enumerateLineFragments(forGlyphRange: visible) { line, _, container, lineGlyphs, _ in
                        let lineCharacters = self.characterRange(forGlyphRange: lineGlyphs, actualGlyphRange: nil)
                        let part = self.glyphRange(forCharacterRange: NSIntersectionRange(span.range, lineCharacters), actualCharacterRange: nil)
                        let bounds = self.boundingRect(forGlyphRange: part, in: container)
                        let offset = (storage.attribute(.baselineOffset, at: span.body.location, effectiveRange: nil) as? NSNumber)?.doubleValue ?? 0
                        let baseline = line.minY + self.location(forGlyphAt: part.location).y - offset
                        let pill = NSRect(x: bounds.minX + origin.x, y: baseline - font.ascender - font.pointSize * 0.05 + origin.y, width: bounds.width, height: font.ascender - font.descender + font.pointSize * 0.1)
                        CodeColor.mutedText.withAlphaComponent(0.12).setFill()
                        NSBezierPath(roundedRect: pill, xRadius: font.pointSize * 0.3, yRadius: font.pointSize * 0.3).fill()
                    }
                }
            }
            if let markdown = delegate as? ComposerMarkdown, let block = markdown.codeBlocks.last, block.closing == nil,
               let storage = textStorage, storage.length > 0, (storage.string as NSString).character(at: storage.length - 1) == 10,
               let container = extraLineFragmentTextContainer {
                drawCodeSegment(NSRect(x: origin.x, y: origin.y + extraLineFragmentRect.minY, width: container.containerSize.width, height: extraLineFragmentRect.height), top: false, bottom: true)
            }
            super.drawBackground(forGlyphRange: range, at: origin)
        }

        override func drawGlyphs(forGlyphRange range: NSRange, at origin: NSPoint) {
            guard range.length > 0, let markdown = delegate as? ComposerMarkdown, let storage = textStorage else {
                super.drawGlyphs(forGlyphRange: range, at: origin); return
            }
            let characters = characterRange(forGlyphRange: range, actualGlyphRange: nil)
            // Structural prefixes reserve source positions but have native markers/headers.
            // AppKit otherwise walks every hidden character again on each repaint.
            var start = range.location
            let fences = markdown.blocks(intersecting: characters).flatMap { [$0.opening] + ($0.closing.map { [$0] } ?? []) }
            let prefixes = (markdown.headings(intersecting: characters).map(\.prefix) + markdown.listItems(intersecting: characters).map(\.prefix)).filter { !markdown.revealed.contains($0) }
            for prefix in (fences + prefixes).sorted(by: { $0.location < $1.location }) {
                let visiblePrefix = NSIntersectionRange(prefix, characters)
                guard visiblePrefix.length > 0 else { continue }
                let hidden = NSIntersectionRange(glyphRange(forCharacterRange: visiblePrefix, actualCharacterRange: nil), range)
                guard hidden.length > 0 else { continue }
                if hidden.location > start { super.drawGlyphs(forGlyphRange: NSRange(location: start, length: hidden.location - start), at: origin) }
                start = NSMaxRange(hidden)
            }
            if start < NSMaxRange(range) { super.drawGlyphs(forGlyphRange: NSRange(location: start, length: NSMaxRange(range) - start), at: origin) }
            for item in markdown.listItems(intersecting: characters) where item.checked == nil && NSLocationInRange(item.prefix.location, characters) && !markdown.revealed.contains(item.prefix) {
                let glyph = glyphIndexForCharacter(at: item.prefix.location)
                guard NSLocationInRange(glyph, range) else { continue }
                let geometry = markdown.listLayouts[item.group], line = lineFragmentRect(forGlyphAt: glyph, effectiveRange: nil)
                let baseline = line.minY + location(forGlyphAt: glyph).y - 3
                let text: String, font: NSFont
                switch markdown.lists.groups[item.group].kind {
                case .ordered:
                    font = ComposerMarkdown.listNumberFont
                    // Only the right end of an enormous outside marker can reach this viewport.
                    let visibleLength = min(item.marker.length, Int(ceil((max(0, geometry.bodyIndent) + 736) / ComposerMarkdown.listZeroWidth)) + 2)
                    text = (storage.string as NSString).substring(with: NSRange(location: NSMaxRange(item.marker) - visibleLength, length: visibleLength)) + " "
                case .bullet:
                    font = .systemFont(ofSize: 14)
                    text = (geometry.depth == 1 ? "•" : geometry.depth == 2 ? "◦" : "▪") + " "
                case .task: continue
                }
                let attributes: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: CodeColor.text]
                let width = (text as NSString).size(withAttributes: attributes).width
                (text as NSString).draw(at: NSPoint(x: origin.x + geometry.bodyIndent - width, y: origin.y + baseline - font.ascender), withAttributes: attributes)
            }
            for span in markdown.intersecting(characters) where span.mark == .code && markdown.revealed.contains(span.opening) {
                for marker in [span.opening, span.closing] where NSLocationInRange(marker.location, characters) {
                    let glyph = glyphIndexForCharacter(at: marker.location)
                    guard NSLocationInRange(glyph, range), let font = storage.attribute(.font, at: marker.location, effectiveRange: nil) as? NSFont else { continue }
                    let line = lineFragmentRect(forGlyphAt: glyph, effectiveRange: nil), position = location(forGlyphAt: glyph)
                    let offset = (storage.attribute(.baselineOffset, at: marker.location, effectiveRange: nil) as? NSNumber)?.doubleValue ?? 0
                    let point = NSPoint(x: line.minX + position.x + origin.x + (marker == span.opening ? font.pointSize * 0.25 : 0), y: line.minY + position.y - offset - font.ascender + origin.y)
                    let selected = markdown.editor.map { NSLocationInRange(marker.location, $0.selectedRange()) } ?? false
                    let color = selected ? markdown.editor?.selectedTextAttributes[.foregroundColor] as? NSColor : nil
                    ("`" as NSString).draw(at: point, withAttributes: [.font: font, .foregroundColor: color ?? CodeColor.text])
                }
            }
        }

        override func characterIndex(for point: NSPoint, in container: NSTextContainer, fractionOfDistanceBetweenInsertionPoints fraction: UnsafeMutablePointer<CGFloat>?) -> Int {
            var distance: CGFloat = 0
            let glyph = glyphIndex(for: point, in: container, fractionOfDistanceThroughGlyph: &distance)
            if glyph < numberOfGlyphs, let markdown = delegate as? ComposerMarkdown {
                let index = characterIndexForGlyph(at: glyph)
                if let item = markdown.listItems(intersecting: NSRange(location: index, length: 0)).first, NSLocationInRange(index, item.prefix), !markdown.revealed.contains(item.prefix) {
                    fraction?.pointee = 0; return item.body.location
                }
                if let separator = markdown.listSeparator(at: index), NSLocationInRange(index, separator) { fraction?.pointee = 0; return NSMaxRange(separator) }
                if let block = markdown.blocks(intersecting: NSRange(location: index, length: 0)).first {
                    if index >= block.opening.location && index < block.body.location {
                        fraction?.pointee = 0; return block.body.location
                    }
                    if let closing = block.closing, index >= closing.location && index <= NSMaxRange(closing) {
                        fraction?.pointee = 0; return NSMaxRange(block.body)
                    }
                }
            }
            if glyph < numberOfGlyphs, let markdown = delegate as? ComposerMarkdown,
               let span = markdown.codeSpan(at: characterIndexForGlyph(at: glyph)), !markdown.revealed.contains(span.opening) {
                fraction?.pointee = 0
                return characterIndexForGlyph(at: glyph) == span.opening.location ? span.body.location : NSMaxRange(span.body)
            }
            if glyph + 1 < numberOfGlyphs, propertyForGlyph(at: glyph + 1).contains(.null), let storage = textStorage {
                let index = characterIndexForGlyph(at: glyph)
                if index < storage.length {
                    let character = (storage.string as NSString).rangeOfComposedCharacterSequence(at: index)
                    fraction?.pointee = 0
                    return distance < 0.5 ? character.location : NSMaxRange(character)
                }
            }
            return super.characterIndex(for: point, in: container, fractionOfDistanceBetweenInsertionPoints: fraction)
        }
    }
}
