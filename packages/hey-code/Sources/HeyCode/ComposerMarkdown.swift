import AppKit

/// Markdown remains the text system's source, including its UTF-16 selection and undo offsets.
final class ComposerMarkdown: NSObject, NSTextStorageDelegate, NSLayoutManagerDelegate {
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
    private struct Token { var range: NSRange; var character: unichar }
    private static let tokenPattern = try! NSRegularExpression(pattern: #"\\[\s\S]?|`+|\*+|_+|~+|\n"#)
    private var tokens: [Token] = []
    private(set) var spans: [Span] = []
    private var markers: [NSRange] = []
    private var revealed = Set<NSRange>()
    private var prefixEnd: [Int] = []
    private var selection = NSRange(location: 0, length: 0)
    private var composing = false
    private var styling = false
    private var pendingStyle: NSRange?
    weak var editor: NSTextView?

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
        for span in spans {
            if selection.location >= span.body.location, selection.location < NSMaxRange(span.body) { prefix += source.substring(with: span.opening) }
            if NSMaxRange(selection) > span.body.location, NSMaxRange(selection) <= NSMaxRange(span.body) { suffix = source.substring(with: span.closing) + suffix }
        }
        return prefix + source.substring(with: selection) + suffix
    }

    func attach(to editor: NSTextView) {
        self.editor = editor
        let layout = Layout()
        editor.textContainer?.replaceLayoutManager(layout)
        layout.allowsNonContiguousLayout = true
        layout.delegate = self
        editor.textStorage?.delegate = self
    }

    func textStorage(_ storage: NSTextStorage, willProcessEditing editedMask: NSTextStorageEditActions, range editedRange: NSRange, changeInLength delta: Int) {
        guard editedMask.contains(.editedCharacters), !styling else { return }
        let source = storage.string as NSString
        let previousLength = storage.length - delta
        let replaced = NSRange(location: editedRange.location, length: editedRange.length - delta)
        if replaced.location > (tokens.last.map { NSMaxRange($0.range) } ?? -1),
           Self.tokenPattern.firstMatch(in: storage.string, range: editedRange) == nil {
            queueStyle(editedRange)
            return
        }
        // Ordinary edits away from delimiter boundaries only shift cached offsets. Insertion
        // beside a delimiter is also safe when its whitespace/flanking rules remain unchanged.
        if canRebase(source, replaced: replaced, inserted: editedRange) {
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
        let old = spans.map { span -> Span in
            var span = span
            func moved(_ range: NSRange) -> NSRange {
                let begin = range.location >= NSMaxRange(replaced) ? range.location + delta : min(range.location, replaced.location)
                let finish = NSMaxRange(range) >= NSMaxRange(replaced) ? NSMaxRange(range) + delta : NSMaxRange(range)
                return NSRange(location: max(0, begin), length: max(0, finish - begin))
            }
            span.opening = moved(span.opening); span.closing = moved(span.closing)
            return span
        }
        spans = parse(source)
        markers = spans.flatMap { [$0.opening, $0.closing] }.sorted { $0.location < $1.location }
        var maximum = 0
        prefixEnd = spans.map { maximum = max(maximum, NSMaxRange($0.range)); return maximum }
        let oldSet = Set(old), newSet = Set(spans)
        var dirty = editedRange
        for span in old where !newSet.contains(span) { dirty = NSUnionRange(dirty, span.range) }
        for span in spans where !oldSet.contains(span) { dirty = NSUnionRange(dirty, span.range) }
        dirty = NSIntersectionRange(dirty, NSRange(location: 0, length: storage.length))
        queueStyle(dirty)
        // Storage invalidates edited characters and styled ranges after this callback. Do not
        // invalidate its old glyph tree while it is still processing the new character count.
        revealed = revealedMarkers(selection, composing: composing)
    }

    private func queueStyle(_ range: NSRange) { pendingStyle = pendingStyle.map { NSUnionRange($0, range) } ?? range }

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
            if (token.character == 96 || token.character == 126), token.range.length >= 3, token.range.location >= NSMaxRange(replaced) {
                let newLocation = token.range.location + inserted.length - replaced.length
                if source.lineRange(for: NSRange(location: newLocation, length: 0)).location <= inserted.location { return false }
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
        var code: Token?, fence: unichar?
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
            if ch == 10 { code = nil; stack.removeAll(); continue }
            if ch == 92 { continue }
            if (ch == 96 || ch == 126), range.length >= 3 {
                let line = source.lineRange(for: NSRange(location: range.location, length: 0))
                let prefix = source.substring(with: NSRange(location: line.location, length: range.location - line.location))
                if prefix.allSatisfy({ $0 == " " || $0 == "\t" }) {
                    if fence == nil { fence = ch } else if fence == ch { fence = nil }
                    stack.removeAll(); code = nil; continue
                }
            }
            if fence != nil { continue }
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
        return result.sorted { $0.range.location < $1.range.location }
    }

    private func style(_ storage: NSTextStorage, range: NSRange) {
        guard range.length > 0 else { return }
        var boundaries = Set([range.location, NSMaxRange(range)])
        for span in intersecting(range) {
            for offset in [span.opening.location, NSMaxRange(span.opening), span.closing.location, NSMaxRange(span.closing)] where offset > range.location && offset < NSMaxRange(range) { boundaries.insert(offset) }
        }
        let offsets = boundaries.sorted()
        for (start, end) in zip(offsets, offsets.dropFirst()) {
            let part = NSRange(location: start, length: end - start), active = intersecting(NSRange(location: start, length: 0))
            var font = NSFont.systemFont(ofSize: 14), strike = false
            for span in active where NSLocationInRange(start, span.body) {
                switch span.mark {
                case .bold: font = NSFontManager.shared.convert(font, toHaveTrait: .boldFontMask)
                case .italic: font = NSFontManager.shared.convert(font, toHaveTrait: .italicFontMask)
                case .strike: strike = true
                case .code: font = .monospacedSystemFont(ofSize: 12.88, weight: .regular)
                }
            }
            var color = CodeColor.text
            for span in active where NSLocationInRange(start, span.opening) || NSLocationInRange(start, span.closing) {
                if span.mark == .code { font = .monospacedSystemFont(ofSize: 12.88, weight: .regular) }
                else { font = .systemFont(ofSize: 14); color = CodeColor.mutedText.withAlphaComponent(0.75); strike = false }
            }
            var desired: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: color]
            if strike { desired[.strikethroughStyle] = NSUnderlineStyle.single.rawValue }
            storage.enumerateAttributes(in: part, options: .longestEffectiveRangeNotRequired) { current, run, _ in
                for key: NSAttributedString.Key in [.font, .foregroundColor, .strikethroughStyle, .backgroundColor] {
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
        return Set(intersecting(focus).filter { $0.touches(focus) }.flatMap { [$0.opening, $0.closing] })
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
        guard range.length > 0, !markers.isEmpty else { return 0 }
        var properties = Array(UnsafeBufferPointer(start: props, count: range.length))
        let characterIndexes = UnsafeBufferPointer(start: indexes, count: range.length)
        let first = characterIndexes.min()!, last = characterIndexes.max()!
        let codeMarkers = Set(intersecting(NSRange(location: first, length: last - first + 1)).filter { $0.mark == .code }.flatMap { [$0.opening.location, $0.closing.location] })
        var marker = 0, upper = markers.count
        while marker < upper {
            let middle = (marker + upper) / 2
            if NSMaxRange(markers[middle]) <= first { marker = middle + 1 } else { upper = middle }
        }
        for i in properties.indices {
            while marker > 0, NSMaxRange(markers[marker - 1]) > indexes[i] { marker -= 1 }
            while marker < markers.count, NSMaxRange(markers[marker]) <= indexes[i] { marker += 1 }
            if codeMarkers.contains(indexes[i]) { properties[i] = .controlCharacter }
            else if marker < markers.count, NSLocationInRange(indexes[i], markers[marker]), !revealed.contains(markers[marker]) { properties[i] = .null }
        }
        properties.withUnsafeBufferPointer { layoutManager.setGlyphs(glyphs, properties: $0.baseAddress!, characterIndexes: indexes, font: font, forGlyphRange: range) }
        return range.length
    }

    private func codeSpan(at index: Int) -> Span? {
        intersecting(NSRange(location: index, length: 0)).first { $0.mark == .code && ($0.opening.location == index || $0.closing.location == index) }
    }

    func layoutManager(_ layoutManager: NSLayoutManager, shouldUse action: NSLayoutManager.ControlCharacterAction, forControlCharacterAt index: Int) -> NSLayoutManager.ControlCharacterAction {
        codeSpan(at: index) == nil ? action : .whitespace
    }

    func layoutManager(_ layoutManager: NSLayoutManager, boundingBoxForControlGlyphAt glyph: Int, for container: NSTextContainer, proposedLineFragment rect: NSRect, glyphPosition position: NSPoint, characterIndex index: Int) -> NSRect {
        guard let span = codeSpan(at: index), let font = layoutManager.textStorage?.attribute(.font, at: index, effectiveRange: nil) as? NSFont else { return .zero }
        let advance = revealed.contains(span.opening) ? ("`" as NSString).size(withAttributes: [.font: font]).width : 0
        // The source backticks reserve native caret positions and the reference's .25em padding.
        return NSRect(x: 0, y: 0, width: font.pointSize * 0.25 + advance, height: 0)
    }

    /// AppKit otherwise divides the last visible glyph among its following null markers.
    final class Layout: NSLayoutManager {
        override func drawBackground(forGlyphRange range: NSRange, at origin: NSPoint) {
            if range.length > 0, let markdown = delegate as? ComposerMarkdown, let storage = textStorage {
                let characters = characterRange(forGlyphRange: range, actualGlyphRange: nil)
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
            super.drawBackground(forGlyphRange: range, at: origin)
        }

        override func drawGlyphs(forGlyphRange range: NSRange, at origin: NSPoint) {
            super.drawGlyphs(forGlyphRange: range, at: origin)
            guard range.length > 0, let markdown = delegate as? ComposerMarkdown, let storage = textStorage else { return }
            let characters = characterRange(forGlyphRange: range, actualGlyphRange: nil)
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
