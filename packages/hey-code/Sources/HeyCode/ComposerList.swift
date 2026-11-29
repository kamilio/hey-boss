import Foundation

enum ComposerList {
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
    private static let maximumSafeNumber = 9_007_199_254_740_991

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
