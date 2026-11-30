import AppKit

/// Markdown remains the text system's source, including its UTF-16 selection and undo offsets.
final class ComposerMarkdown: NSObject, NSTextStorageDelegate, NSLayoutManagerDelegate {
    // CSS tab-size uses the block's space advance, including its .01px word spacing.
    static let plainTabInterval = (" " as NSString).size(withAttributes: [.font: NSFont.systemFont(ofSize: 14)]).width * 4 + 0.04
    private static let codeTabInterval = (" " as NSString).size(withAttributes: [.font: NSFont.monospacedSystemFont(ofSize: 13, weight: .regular)]).width * 4 + 0.04
    private static let headingFonts = [CGFloat(20), 18, 16, 14].map { NSFont.systemFont(ofSize: $0, weight: .semibold) }
    private static let headingTabIntervals = headingFonts.map { (" " as NSString).size(withAttributes: [.font: $0]).width * 4 + 0.04 }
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
    private struct Token { var range: NSRange; var character: unichar }
    private static let tokenPattern = try! NSRegularExpression(pattern: #"\\[\s\S]?|`+|\*+|_+|~+|#+|\n"#)
    private var tokens: [Token] = []
    private(set) var spans: [Span] = []
    private(set) var codeBlocks: [ComposerCodeBlock.Block] = []
    private(set) var headings: [Heading] = []
    var typedHeadingLine: Int?
    struct HeadingInput: Equatable {
        var literalLines = Set<Int>()
        var whitespaceLines = Set<Int>()
        var prefixes: [Int: Int] = [:]
    }
    private(set) var headingInput = HeadingInput()
    private var headingUndoStart: HeadingInput?
    private var headingUndoPending: HeadingInput?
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
        for span in spans {
            if selection.location >= span.body.location, selection.location < NSMaxRange(span.body) { prefix += source.substring(with: span.opening) }
            if NSMaxRange(selection) > span.body.location, NSMaxRange(selection) <= NSMaxRange(span.body) { suffix = source.substring(with: span.closing) + suffix }
        }
        return prefix + source.substring(with: selection) + suffix
    }

    func resetHeadingInput() { typedHeadingLine = nil; headingInput = HeadingInput() }

    @objc private func beginHeadingUndo(_ notification: Notification) { headingUndoStart = headingInput }
    @objc private func finishHeadingUndo(_ notification: Notification) {
        defer { headingUndoStart = nil; headingUndoPending = nil }
        if let pending = headingUndoPending { applyHeadingInput(pending) }
    }
    func applyHeadingInput(_ input: HeadingInput) {
        guard input != headingInput, let storage = editor?.textStorage else { return }
        headingInput = input
        spans = parse(storage.string as NSString)
        let range = NSRange(location: 0, length: storage.length)
        queueStyle(range); pendingFenceGlyphs = range; finishEditing()
    }
    func preserveHeadingPrefix(_ prefix: NSRange) {
        if headings(intersecting: prefix).contains(where: { $0.prefix == prefix }) { return }
        var input = headingInput; input.prefixes[prefix.location] = prefix.length
        applyHeadingInput(input)
    }
    private func restoreHeadingInput(_ input: HeadingInput) {
        registerHeadingUndo(headingUndoStart ?? headingInput)
        headingUndoPending = input
    }
    private func registerHeadingUndo(_ input: HeadingInput) {
        editor?.undoManager?.registerUndo(withTarget: self) { $0.restoreHeadingInput(input) }
    }

    func prepareHeadingInput(_ source: NSString, selection: NSRange, text: String) -> Int? {
        guard selection.length == 0, selection.location <= source.length, text.utf16.count == 1,
              let scalar = text.unicodeScalars.first, CodeLanguage.whitespace.contains(scalar),
              scalar.value != 10, scalar.value != 13 else { return nil }
        var start = selection.location
        while start > 0, selection.location - start < 7, source.character(at: start - 1) == 35 { start -= 1 }
        guard (1...6).contains(selection.location - start), start == 0 || source.character(at: start - 1) == 10,
              !blocks(intersecting: NSRange(location: start, length: 0)).contains(where: { NSLocationInRange(start, $0.range) }) else { return nil }
        headingInput.literalLines.remove(start)
        if scalar.value != 32 && scalar.value != 9 { headingInput.whitespaceLines.insert(start) }
        return start
    }

    func setHeadingLiteral(at line: Int, _ literal: Bool) {
        guard let storage = editor?.textStorage else { return }
        if literal { headingInput.literalLines.insert(line) } else { headingInput.literalLines.remove(line) }
        typedHeadingLine = literal ? nil : line
        let old = headings(intersecting: NSRange(location: line, length: 0)).first?.range
        spans = parse(storage.string as NSString)
        if let range = old ?? headings(intersecting: NSRange(location: line, length: 0)).first?.range {
            queueStyle(range); pendingFenceGlyphs = pendingFenceGlyphs.map { NSUnionRange($0, range) } ?? range
            if line > 0 {
                let previous = NSRange(location: line - 1, length: 0)
                if let heading = headings(intersecting: previous).first, NSMaxRange(heading.range) == line - 1 { queueStyle(heading.range) }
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
                NotificationCenter.default.addObserver(self, selector: #selector(beginHeadingUndo(_:)), name: name, object: undo)
            }
            for name in [Notification.Name.NSUndoManagerDidUndoChange, .NSUndoManagerDidRedoChange] {
                NotificationCenter.default.addObserver(self, selector: #selector(finishHeadingUndo(_:)), name: name, object: undo)
            }
        }
    }

    func textStorage(_ storage: NSTextStorage, willProcessEditing editedMask: NSTextStorageEditActions, range editedRange: NSRange, changeInLength delta: Int) {
        guard editedMask.contains(.editedCharacters), !styling else { return }
        let source = storage.string as NSString
        let previousLength = storage.length - delta
        let replaced = NSRange(location: editedRange.location, length: editedRange.length - delta)
        let oldInput = headingInput
        defer {
            if oldInput != headingInput, editor?.undoManager?.isUndoing != true, editor?.undoManager?.isRedoing != true { registerHeadingUndo(oldInput) }
        }
        let insertsLines = source.range(of: "\n", range: editedRange).location != NSNotFound
        func shiftedLines(_ lines: Set<Int>) -> Set<Int> {
            guard !lines.isEmpty else { return lines }
            return Set(lines.compactMap { line in
                if line == replaced.location, replaced.length == 0, !insertsLines { return line }
                if line >= NSMaxRange(replaced) { return line + delta }
                return line >= replaced.location ? nil : line
            })
        }
        headingInput.literalLines = shiftedLines(headingInput.literalLines); headingInput.whitespaceLines = shiftedLines(headingInput.whitespaceLines)
        if !headingInput.prefixes.isEmpty {
            headingInput.prefixes = Dictionary(uniqueKeysWithValues: headingInput.prefixes.compactMap { line, length in
                if NSMaxRange(replaced) <= line { return (line + delta, length) }
                return replaced.location < line + length ? nil : (line, length)
            })
        }
        if let heading = headings(intersecting: replaced).first,
           replaced.location == heading.body.location, !insertsLines,
           editedRange.location < source.length, [32, 9].contains(source.character(at: editedRange.location)) {
            headingInput.prefixes[heading.prefix.location] = heading.prefix.length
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
            queueStyle(editedRange)
            return
        }
        // Ordinary edits away from delimiter boundaries only shift cached offsets. Insertion
        // beside a delimiter is also safe when its whitespace/flanking rules remain unchanged.
        if canRebase(source, replaced: replaced, inserted: editedRange) {
            rebaseBlocks(replaced: replaced, delta: delta)
            rebaseHeadings(replaced: replaced, delta: delta)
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
        let changesLines = insertsLines || (replaced.length > 0 && tokens.contains { $0.character == 10 && NSIntersectionRange($0.range, replaced).length > 0 })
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
        let added = Self.tokenPattern.matches(in: storage.string, range: changed).map { Token(range: $0.range, character: source.character(at: $0.range.location)) }
        tokens = (remaining + added).sorted { $0.range.location < $1.range.location }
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
        for heading in oldHeadings where !newHeadingSet.contains(heading) { dirty = NSUnionRange(dirty, heading.range) }
        for heading in headings where !oldHeadingSet.contains(heading) { dirty = NSUnionRange(dirty, heading.range) }
        for prefix in Set(oldHeadings.map(\.prefix)).symmetricDifference(Set(headings.map(\.prefix))) {
            pendingFenceGlyphs = pendingFenceGlyphs.map { NSUnionRange($0, prefix) } ?? prefix
        }
        let oldBlockSet = Set(oldBlocks), newBlockSet = Set(codeBlocks)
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
                if range.location == lineStart, range.length <= 6, NSMaxRange(range) < source.length, !headingInput.literalLines.contains(lineStart) {
                    var body = NSMaxRange(range)
                    while body < source.length {
                        let unit = source.character(at: body)
                        if let length = headingInput.prefixes[lineStart], body >= lineStart + length { break }
                        guard unit == 32 || unit == 9 || (headingInput.whitespaceLines.contains(lineStart) && unit != 10 && unit != 13 && UnicodeScalar(unit).map { CodeLanguage.whitespace.contains($0) } == true) else { break }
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
        for span in intersecting(range) {
            for offset in [span.opening.location, NSMaxRange(span.opening), span.closing.location, NSMaxRange(span.closing)] where offset > range.location && offset < NSMaxRange(range) { boundaries.insert(offset) }
        }
        let offsets = boundaries.sorted()
        for (start, end) in zip(offsets, offsets.dropFirst()) {
            let part = NSRange(location: start, length: end - start), active = intersecting(NSRange(location: start, length: 0))
            let heading = headings(intersecting: part).first { start >= $0.prefix.location && start <= NSMaxRange($0.body) }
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
            } else if let heading {
                paragraph.minimumLineHeight = heading.lineHeight; paragraph.maximumLineHeight = heading.lineHeight
                paragraph.paragraphSpacingBefore = heading.prefix.location == 0 ? 0 : 20
                let next = NSMaxRange(heading.range) + 1
                let followedByBlock = headings(intersecting: NSRange(location: next, length: 0)).contains { $0.prefix.location == next }
                    || blocks(intersecting: NSRange(location: next, length: 0)).contains { $0.opening.location == next }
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
        let next = revealedMarkers(selection, composing: composing)
        let previous = revealed; revealed = next
        guard let layout = editor?.layoutManager else { return }
        // Selection changes invalidate only markers entering or leaving source reveal.
        for range in previous.symmetricDifference(next) {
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
        guard range.length > 0, !markers.isEmpty || !codeBlocks.isEmpty || !headings.isEmpty else { return 0 }
        let characterIndexes = UnsafeBufferPointer(start: indexes, count: range.length)
        let first = characterIndexes.min()!, last = characterIndexes.max()!
        let characters = NSRange(location: first, length: last - first + 1)
        let spans = intersecting(characters)
        let codeMarkers = Set(spans.filter { $0.mark == .code }.flatMap { [$0.opening.location, $0.closing.location] }.filter { NSLocationInRange($0, characters) })
        let fences = blocks(intersecting: characters).flatMap { [$0.opening] + ($0.closing.map { [$0] } ?? []) }.filter { NSIntersectionRange($0, characters).length > 0 }
        let prefixes = headings(intersecting: characters).map(\.prefix).filter { NSIntersectionRange($0, characters).length > 0 }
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
        return codeSpan(at: index) == nil && hiddenFence(at: index) == nil && !headingPrefix ? action : .whitespace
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
            || headings(intersecting: NSRange(location: next, length: 0)).contains(where: { $0.prefix.location == next }) ? 0 : 10.4
    }

    func layoutManager(_ manager: NSLayoutManager, shouldSetLineFragmentRect rect: UnsafeMutablePointer<NSRect>, lineFragmentUsedRect used: UnsafeMutablePointer<NSRect>, baselineOffset baseline: UnsafeMutablePointer<CGFloat>, in container: NSTextContainer, forGlyphRange glyphs: NSRange) -> Bool {
        guard glyphs.length > 0 else { return false }
        let characters = manager.characterRange(forGlyphRange: glyphs, actualGlyphRange: nil)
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
           headings.last.map({ NSMaxRange($0.range) == storage.length - 1 }) == true,
           manager.extraLineFragmentTextContainer === container {
            var rect = manager.extraLineFragmentRect, used = manager.extraLineFragmentUsedRect
            rect.size.height = 22.75; used.size.height = 22.75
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
    private var codeHeaders: [CodeLanguageButton] = []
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

    func caret(_ range: NSRange, previous: NSRange, lineStart: Bool) -> NSRange {
        guard let storage = editor?.textStorage, NSMaxRange(range) <= storage.length else { return range }
        if range.length > 0 {
            var start = range.location, end = NSMaxRange(range)
            if let heading = headings(intersecting: NSRange(location: start, length: 0)).first, NSLocationInRange(start, heading.prefix),
               lineStart || (start < previous.location && end == NSMaxRange(previous)) {
                start = lineStart || heading.prefix.location == 0 ? heading.body.location : heading.prefix.location - 1
            }
            if let heading = headings(intersecting: NSRange(location: end, length: 0)).first, NSLocationInRange(end, heading.prefix),
               end > NSMaxRange(previous), range.location == previous.location { end = heading.body.location }
            return NSRange(location: start, length: max(0, end - start))
        }
        if let heading = headings(intersecting: range).first, NSLocationInRange(range.location, heading.prefix) {
            return NSRange(location: heading.body.location, length: 0)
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

    /// AppKit otherwise divides the last visible glyph among its following null markers.
    final class Layout: NSLayoutManager {
        override func usedRect(for container: NSTextContainer) -> NSRect {
            let used = super.usedRect(for: container)
            if let markdown = delegate as? ComposerMarkdown, markdown.codeBlocks.last?.closing == nil,
               !markdown.codeBlocks.isEmpty, extraLineFragmentTextContainer === container {
                return NSUnionRect(used, extraLineFragmentRect)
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
            // Fence text reserves layout space but is represented by the native header.
            // AppKit otherwise walks every hidden character again on each repaint.
            var start = range.location
            for block in markdown.blocks(intersecting: characters) {
                for fence in [block.opening] + (block.closing.map { [$0] } ?? []) {
                    let visibleFence = NSIntersectionRange(fence, characters)
                    guard visibleFence.length > 0 else { continue }
                    let hidden = NSIntersectionRange(glyphRange(forCharacterRange: visibleFence, actualCharacterRange: nil), range)
                    guard hidden.length > 0 else { continue }
                    if hidden.location > start { super.drawGlyphs(forGlyphRange: NSRange(location: start, length: hidden.location - start), at: origin) }
                    start = NSMaxRange(hidden)
                }
            }
            if start < NSMaxRange(range) { super.drawGlyphs(forGlyphRange: NSRange(location: start, length: NSMaxRange(range) - start), at: origin) }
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
