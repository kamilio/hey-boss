import Foundation

enum ComposerList {
    enum Kind: Hashable { case bullet(String), ordered(String), task }
    struct Item: Hashable {
        var prefix: NSRange
        var body: NSRange
        var marker: NSRange
        let checked: Bool?
        var group: Int
        var range: NSRange { NSUnionRange(prefix, body) }
        var indent: NSRange { NSRange(location: prefix.location, length: marker.location - prefix.location) }
    }
    struct Group: Hashable {
        var range: NSRange
        let kind: Kind
        var parent: Int?
        var widestMarkerLength: Int
    }
    struct Presentation {
        var items: [Item]
        var groups: [Group]
    }
    struct Input: Equatable {
        var whitespaceLines = Set<Int>()
        var prefixes: [Int: Int] = [:]
        var literalTaskLines = Set<Int>()
    }

    /// Parse complete LF-delimited lines covering this range. Callers expand changed list runs
    /// before parsing; ordinary body edits only rebase these source ranges.
    static func parse(_ source: NSString, range: NSRange, excluding exclusions: [NSRange] = [], input: Input = Input()) -> Presentation {
        guard range.location >= 0, range.length >= 0, range.location <= source.length,
              range.length <= source.length - range.location else { return Presentation(items: [], groups: []) }
        let start = lineRange(source, at: range.location).location
        let end = NSMaxRange(lineRange(source, at: range.length == 0 ? range.location : NSMaxRange(range) - 1))
        let excluded = exclusions.filter { $0.location < end && NSMaxRange($0) > start }.sorted { $0.location < $1.location }
        struct Frame { var indent: NSRange; var group: Int }
        var frames: [Frame] = [], items: [Item] = [], groups: [Group] = []
        var position = start, exclusion = 0
        func starts(with prefix: NSRange, indent: NSRange) -> Bool {
            guard indent.length >= prefix.length else { return false }
            for offset in 0..<prefix.length where source.character(at: prefix.location + offset) != source.character(at: indent.location + offset) { return false }
            return true
        }
        while position < end {
            let next = source.range(of: "\n", range: NSRange(location: position, length: end - position))
            let finish = next.location == NSNotFound ? end : next.location
            let line = NSRange(location: position, length: finish - position)
            while exclusion < excluded.count, NSMaxRange(excluded[exclusion]) <= position { exclusion += 1 }
            let hidden = exclusion < excluded.count && excluded[exclusion].location < finish && NSMaxRange(excluded[exclusion]) > position
            if !hidden, let parsed = presentationPrefix(source, line: line, input: input) {
                let indent = NSRange(location: position, length: parsed.marker.location - position)
                let group: Int
                while true {
                    guard let frame = frames.last else {
                        let index = groups.count
                        groups.append(Group(range: line, kind: parsed.kind, parent: nil, widestMarkerLength: 0))
                        frames.append(Frame(indent: indent, group: index)); continue
                    }
                    let same = frame.indent.length == indent.length && starts(with: frame.indent, indent: indent)
                    if same || (frames.count == 1 && frame.indent.length > 0 && !starts(with: frame.indent, indent: indent)) {
                        // The reference retargets an inconsistently indented root; it does not
                        // normalize tabs/spaces or necessarily start another same-kind group.
                        frames[frames.count - 1].indent = indent
                        if groups[frame.group].kind != parsed.kind {
                            let index = groups.count
                            groups.append(Group(range: line, kind: parsed.kind, parent: groups[frame.group].parent, widestMarkerLength: 0))
                            frames[frames.count - 1].group = index
                        }
                        group = frames[frames.count - 1].group; break
                    }
                    if frame.indent.length > 0, !starts(with: frame.indent, indent: indent) {
                        frames.removeLast(); continue
                    }
                    let index = groups.count
                    groups.append(Group(range: line, kind: parsed.kind, parent: frame.group, widestMarkerLength: 0))
                    frames.append(Frame(indent: indent, group: index)); group = index; break
                }
                items.append(Item(prefix: NSRange(location: position, length: parsed.body - position), body: NSRange(location: parsed.body, length: finish - parsed.body), marker: parsed.marker, checked: parsed.checked, group: group))
                groups[group].widestMarkerLength = max(groups[group].widestMarkerLength, parsed.marker.length)
                for frame in frames { groups[frame.group].range.length = finish - groups[frame.group].range.location }
            } else { frames.removeAll(keepingCapacity: true) }
            if next.location == NSNotFound { break }
            position = finish + 1
        }
        return Presentation(items: items, groups: groups)
    }

    private static func presentationPrefix(_ source: NSString, line: NSRange, input: Input) -> (kind: Kind, marker: NSRange, checked: Bool?, body: Int)? {
        let retained = input.prefixes[line.location]
        if let retained, retained < 1 || retained > line.length { return nil }
        let end = retained.map { line.location + $0 } ?? NSMaxRange(line)
        let typedWhitespace = input.whitespaceLines.contains(line.location)
        func space(_ position: Int) -> Bool {
            guard position < end else { return false }
            let unit = source.character(at: position)
            return unit == 32 || unit == 9 || (typedWhitespace && unit != 10 && unit != 13 && UnicodeScalar(unit).map { CodeLanguage.whitespace.contains($0) } == true)
        }
        var cursor = line.location
        while space(cursor) { cursor += 1 }
        guard cursor < end else { return nil }
        let markerStart = cursor, first = source.character(at: cursor)
        // Restored thematic breaks are recognized before list prefixes.
        if retained == nil, markerStart == line.location, [45, 42].contains(first) {
            var scan = cursor, count = 0
            while scan < end {
                if source.character(at: scan) == first { count += 1 }
                else if !space(scan) && !(source.character(at: scan) == 13 && scan == end - 1) { break }
                scan += 1
            }
            if scan == end, count >= 3 { return nil }
        }
        if first == 45, !input.literalTaskLines.contains(line.location) {
            var bracket = cursor + 1
            while space(bracket) { bracket += 1 }
            if bracket > cursor + 1, bracket + 2 < end, source.character(at: bracket) == 91,
               [32, 120, 88].contains(source.character(at: bracket + 1)), source.character(at: bracket + 2) == 93 {
                var body = bracket + 3
                while space(body) { body += 1 }
                if (body == end || body > bracket + 3), retained == nil || body == end {
                    return (.task, NSRange(location: markerStart, length: bracket + 3 - markerStart), source.character(at: bracket + 1) != 32, body)
                }
            }
        }
        let kind: Kind
        if (48...57).contains(first) {
            repeat { cursor += 1 } while cursor < end && (48...57).contains(source.character(at: cursor))
            guard cursor < end, [46, 41].contains(source.character(at: cursor)) else { return nil }
            kind = .ordered(source.character(at: cursor) == 46 ? "." : ")")
        } else {
            switch first { case 45: kind = .bullet("-"); case 42: kind = .bullet("*"); case 43: kind = .bullet("+"); default: return nil }
        }
        cursor += 1
        let marker = NSRange(location: markerStart, length: cursor - markerStart)
        guard cursor == end || space(cursor) else { return nil }
        while space(cursor) { cursor += 1 }
        guard retained == nil || cursor == end else { return nil }
        return (kind, marker, nil, cursor)
    }

    private struct Prefix {
        let indent: String
        let number: String?
        let marker: String
        let space: String
        let markerEnd: Int
        let contentColumn: Int
        var column: Int { ComposerList.columns(indent) }
        var continuation: String { indent + (number.map(ComposerList.increment) ?? "") + marker + " " }
    }
    // JavaScript whitespace includes BOM but excludes NEL; ICU's default differs.
    private static let patterns = [
        (try! NSRegularExpression(pattern: #"^([ \t]*)([0-9]+)([.)])([ \t]+|[\s\uFEFF&&[^\u0085]]*\z)"#), true, false),
        (try! NSRegularExpression(pattern: #"^([ \t]*)-([\s\uFEFF&&[^\u0085]])\[[ xX]\]([ \t]+|[\s\uFEFF&&[^\u0085]]*\z)"#), false, true),
        (try! NSRegularExpression(pattern: #"^([ \t]*)([-*+])([ \t]+|[\s\uFEFF&&[^\u0085]]*\z)"#), false, false),
    ]
    private static let blank = try! NSRegularExpression(pattern: #"^[\s\uFEFF&&[^\u0085]]*\z"#)
    private static let blockPrefix = try! NSRegularExpression(pattern: #"^(?:#{1,6}[ \t]+|>[ \t]*|([-*_])(?:[ \t]*\1){2,}[ \t]*\r?$)"#)
    private static let maximumSafeNumber = 9_007_199_254_740_991

    /// Structural deletion uses the restored list tree, unlike the source-based Tab helper.
    static func boundary(_ text: NSString, selection: NSRange, presentation: Presentation, backward: Bool,
                         excluding exclusions: [NSRange] = [], literalLines: Set<Int> = []) -> (range: NSRange, replacement: String, cursor: Int)? {
        guard selection.length == 0, selection.location >= 0, selection.location <= text.length else { return nil }
        let caret = selection.location
        if !backward, caret == text.length || text.character(at: caret) != 10 { return nil }
        guard !exclusions.contains(where: { $0.location <= caret && caret < NSMaxRange($0) }) else { return nil }
        let items = presentation.items, groups = presentation.groups
        // A normal keystroke should not scan every item in a long draft.
        var low = 0, high = items.count
        while low < high {
            let middle = low + (high - low) / 2
            if items[middle].prefix.location <= caret { low = middle + 1 } else { high = middle }
        }
        let index = low - 1
        let item = index >= 0 && caret <= NSMaxRange(items[index].body) ? items[index] : nil
        func startsParagraph(at position: Int) -> Bool {
            guard position < text.length,
                  !(items.indices.contains(index + 1) && items[index + 1].prefix.location == position),
                  !exclusions.contains(where: { $0.location <= position && position < NSMaxRange($0) }) else { return false }
            let line = lineRange(text, at: position), value = text.substring(with: line)
            return line.length > 0 && (literalLines.contains(position) || blockPrefix.firstMatch(in: value, range: NSRange(location: 0, length: line.length)) == nil)
        }
        func hasParagraphSeparator(after end: Int) -> Bool {
            var position = end + 1
            guard position < text.length, text.character(at: position) == 10 else { return false }
            repeat { position += 1 } while position < text.length && text.character(at: position) == 10
            return startsParagraph(at: position)
        }
        if backward {
            if let item {
                guard caret == item.body.location else { return nil }
                if let parent = groups[item.group].parent,
                   let owner = items[..<index].last(where: { $0.group == parent }),
                   (item.checked != nil) == (owner.checked != nil) {
                    let indent = text.substring(with: owner.indent)
                    let marker: String
                    if item.checked != nil {
                        // Task state belongs to this item; only the marker's spacing is inherited.
                        let ownerMarker = text.substring(with: owner.marker)
                        let spacing = String(ownerMarker.dropFirst().dropLast(3))
                        marker = "-" + spacing + (item.checked == true ? "[x]" : "[ ]")
                    } else {
                        let previous = text.substring(with: owner.marker)
                        if case .ordered = groups[parent].kind {
                            marker = increment(String(previous.dropLast())) + String(previous.suffix(1))
                        } else { marker = previous }
                    }
                    let space = text.substring(with: NSRange(location: NSMaxRange(item.marker), length: item.body.location - NSMaxRange(item.marker)))
                    var replacement = indent + marker + space
                    let cursor = item.prefix.location + replacement.utf16.count
                    var end = item.body.location
                    if case .ordered = groups[parent].kind, item.checked == nil {
                        var previous = marker
                        for following in items[(index + 1)...] {
                            if following.prefix.location > NSMaxRange(groups[parent].range) { break }
                            guard following.group == parent else { continue }
                            previous = increment(String(previous.dropLast())) + String(previous.suffix(1))
                            replacement += text.substring(with: NSRange(location: end, length: following.marker.location - end)) + previous
                            end = NSMaxRange(following.marker)
                        }
                    }
                    return (NSRange(location: item.prefix.location, length: end - item.prefix.location), replacement, cursor)
                }
                if groups[item.group].parent != nil, index > 0 {
                    // The reference permits one paragraph per item. Lifting across task and
                    // ordinary item types fails, then joins the preceding textblock instead.
                    let end = NSMaxRange(items[index - 1].body)
                    if index + 1 < items.count, groups[items[index + 1].group].parent == item.group {
                        let replacement = text.substring(with: item.body) + "\n" + text.substring(with: item.prefix)
                        return (NSRange(location: end, length: NSMaxRange(item.body) - end), replacement, end)
                    }
                    return (NSRange(location: end, length: caret - end), "", end)
                }
                // Root items become paragraphs. A preceding root list needs the serializer's
                // extra separator newline.
                let separator = index > 0 && NSMaxRange(items[index - 1].body) + 1 == item.prefix.location ? "\n" : ""
                return (item.prefix, separator, item.prefix.location + separator.utf16.count)
            }
            guard index >= 0, caret == 0 || text.character(at: caret - 1) == 10 else { return nil }
            let end = NSMaxRange(items[index].body)
            guard caret - end == 1 || caret - end == 2 else { return nil }
            let separator = text.substring(with: NSRange(location: end, length: caret - end))
            guard separator == "\n" || separator == "\n\n" else { return nil }
            let hiddenSeparator = hasParagraphSeparator(after: end)
            guard separator == (hiddenSeparator ? "\n\n" : "\n") else { return nil }
            let empty = caret == text.length || text.character(at: caret) == 10
            return (NSRange(location: end, length: caret - end), empty && hiddenSeparator ? "\n" : "", end)
        }
        var next = caret + 1
        if exclusions.contains(where: { $0.location <= next && next < NSMaxRange($0) }) {
            return (NSRange(location: caret, length: 0), "", caret)
        }
        if let following = items.indices.contains(index + 1) ? items[index + 1] : nil, following.prefix.location == next {
            let hasChildren = index + 2 < items.count && groups[items[index + 2].group].parent == following.group
            let keepsContainer = item.map { ($0.checked != nil) != (following.checked != nil) || groups[following.group].parent == $0.group } ?? true
            if hasChildren && keepsContainer {
                let replacement = text.substring(with: following.body) + "\n" + text.substring(with: following.prefix)
                return (NSRange(location: caret, length: NSMaxRange(following.body) - caret), replacement, caret)
            }
            return (NSRange(location: caret, length: following.body.location - caret), "", caret)
        }
        guard item != nil else { return nil }
        if hasParagraphSeparator(after: caret), next + 1 < text.length, text.character(at: next + 1) != 10 {
            next += 1
        }
        let nextLine = lineRange(text, at: next), value = text.substring(with: nextLine)
        if !literalLines.contains(next), let prefix = blockPrefix.firstMatch(in: value, range: NSRange(location: 0, length: nextLine.length)) {
            if prefix.range(at: 1).location != NSNotFound { return nil }
            next += prefix.range.length
        }
        return (NSRange(location: caret, length: next - caret), "", caret)
    }

    static func edit(_ text: NSString, selection: NSRange, outdent: Bool) -> (range: NSRange, replacement: String, cursor: Int)? {
        guard selection.length == 0, selection.location >= 0, selection.location <= text.length else { return nil }
        let line = lineRange(text, at: selection.location)
        guard let current = prefix(text.substring(with: line)), !outdent || !current.indent.isEmpty else { return nil }
        var position = line.location
        var ancestor: Prefix?, sibling: Prefix?, nested: Prefix?
        while position > 0 {
            let previous = lineRange(text, at: position - 1)
            guard let candidate = prefix(text.substring(with: previous)) else { break }
            if candidate.column < current.column { ancestor = candidate; break }
            if !outdent {
                if candidate.column == current.column { sibling = candidate; break }
                if nested == nil || candidate.column < nested!.column { nested = candidate }
            }
            position = previous.location
        }
        let indent: String, number: String?
        let renumber = outdent && current.number != nil && ancestor?.number != nil && current.marker == ancestor?.marker
        if outdent {
            indent = ancestor?.indent ?? String(current.indent.dropFirst(current.indent.hasPrefix("  ") ? 2 : 1))
            number = renumber ? increment(ancestor!.number!) : nil
        } else if let sibling {
            indent = nested?.indent ?? sibling.indent + String(repeating: " ", count: sibling.contentColumn - sibling.column)
            number = current.number.map { _ in
                if let nested, let number = nested.number, nested.marker == current.marker { return increment(number) }
                return "1"
            }
        } else {
            return (NSRange(location: line.location, length: 0), "  ", selection.location + 2)
        }
        var end = line.location + current.indent.utf16.count + (number == nil ? 0 : current.number!.utf16.count)
        var replacement = indent + (number ?? "")
        let cursor = selection.location < end ? line.location + indent.utf16.count : selection.location - end + line.location + replacement.utf16.count
        if renumber, let ancestor, let following = renumberFollowing(text, after: NSMaxRange(line), parent: ancestor) {
            replacement += text.substring(with: NSRange(location: end, length: NSMaxRange(line) - end)) + following.text
            end = following.end
        }
        return (NSRange(location: line.location, length: end - line.location), replacement, cursor)
    }
    static func newline(_ text: NSString, selection: NSRange) -> (range: NSRange, replacement: String, cursor: Int)? {
        guard selection.length == 0, selection.location >= 0, selection.location <= text.length else { return nil }
        let caret = selection.location, line = lineRange(text, at: caret)
        guard let current = prefix(text.substring(with: line)), !current.space.isEmpty, caret >= line.location + current.markerEnd else { return nil }
        let bodyRange = NSRange(location: line.location + current.markerEnd, length: line.length - current.markerEnd)
        let body = text.substring(with: bodyRange)
        let start: Int, continuation: String, parent: Prefix?
        if blank.firstMatch(in: body, range: NSRange(location: 0, length: bodyRange.length)) != nil {
            var position = line.location, ancestor: Prefix?
            while position > 0 {
                let previous = lineRange(text, at: position - 1)
                guard let candidate = prefix(text.substring(with: previous)) else { break }
                if candidate.column < current.column { ancestor = candidate; break }
                position = previous.location
            }
            start = line.location; continuation = ancestor?.continuation ?? ""; parent = ancestor
        } else {
            start = caret; continuation = "\n" + current.continuation; parent = current
        }
        let cursor = start + continuation.utf16.count
        if let parent, let following = renumberFollowing(text, after: NSMaxRange(line), parent: parent) {
            let replacement = continuation + text.substring(with: NSRange(location: caret, length: NSMaxRange(line) - caret)) + following.text
            return (NSRange(location: start, length: following.end - start), replacement, cursor)
        }
        return (NSRange(location: start, length: caret - start), continuation, cursor)
    }
    private static func renumberFollowing(_ text: NSString, after lineEnd: Int, parent: Prefix) -> (end: Int, text: String)? {
        guard let digits = parent.number, let value = Int(digits), value <= maximumSafeNumber - 2 else { return nil }
        var nextNumber = value + 2, scan = lineEnd, end = lineEnd, replacement = ""
        while scan < text.length, nextNumber <= maximumSafeNumber {
            let nextLine = lineRange(text, at: scan + 1)
            scan = NSMaxRange(nextLine)
            let source = text.substring(with: nextLine), column = columns(source)
            if column < parent.column || blank.firstMatch(in: source, range: NSRange(location: 0, length: nextLine.length)) != nil { break }
            if column > parent.column { continue }
            guard let next = prefix(source), let digits = next.number, next.marker == parent.marker else { break }
            let newDigits = padded(nextNumber, width: digits.hasPrefix("0") ? digits.utf16.count : 0)
            if newDigits != digits {
                let start = nextLine.location + next.indent.utf16.count
                replacement += text.substring(with: NSRange(location: end, length: start - end)) + newDigits
                end = start + digits.utf16.count
            }
            nextNumber += 1
        }
        return end == lineEnd ? nil : (end, replacement)
    }
    private static func prefix(_ line: String) -> Prefix? {
        let source = line as NSString, range = NSRange(location: 0, length: source.length)
        for (expression, ordered, task) in patterns {
            guard let match = expression.firstMatch(in: line, range: range) else { continue }
            let indent = source.substring(with: match.range(at: 1))
            let number = ordered ? source.substring(with: match.range(at: 2)) : nil
            let marker = ordered ? source.substring(with: match.range(at: 3)) : task ? "- [ ]" : source.substring(with: match.range(at: 2))
            let space = source.substring(with: match.range(at: ordered ? 4 : 3))
            let spacing = task ? source.substring(with: match.range(at: 2)) : space
            let markerEnd = columns(indent) + (number?.utf16.count ?? 0) + 1
            let width = columns(spacing, from: markerEnd)
            return Prefix(indent: indent, number: number, marker: marker, space: space, markerEnd: NSMaxRange(match.range), contentColumn: markerEnd + ((1...4).contains(width) ? width : 1))
        }
        return nil
    }
    private static func lineRange(_ text: NSString, at position: Int) -> NSRange {
        let preceding = text.range(of: "\n", options: .backwards, range: NSRange(location: 0, length: position))
        let start = preceding.location == NSNotFound ? 0 : NSMaxRange(preceding)
        let following = text.range(of: "\n", range: NSRange(location: position, length: text.length - position))
        let end = following.location == NSNotFound ? text.length : following.location
        return NSRange(location: start, length: end - start)
    }
    private static func columns(_ text: String, from start: Int = 0) -> Int {
        var column = start
        for character in text.utf16 {
            if character == 32 { column += 1 }
            else if character == 9 { column += 4 - column % 4 }
            else { break }
        }
        return column - start
    }
    private static func padded(_ number: Int, width: Int) -> String {
        let digits = String(number)
        return String(repeating: "0", count: max(0, width - digits.utf16.count)) + digits
    }
    private static func increment(_ digits: String) -> String {
        guard let number = Int(digits), number <= maximumSafeNumber else { return digits }
        return padded(number + 1, width: digits.utf16.count)
    }
}
