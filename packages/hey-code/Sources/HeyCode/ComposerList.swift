import Foundation

enum ComposerList {
    private struct Prefix {
        let indent: String
        let number: String?
        let delimiter: String?
        let contentColumn: Int
        var column: Int { ComposerList.columns(indent) }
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
        let renumber = outdent && current.number != nil && ancestor?.number != nil && current.delimiter == ancestor?.delimiter
        if outdent {
            indent = ancestor?.indent ?? String(current.indent.dropFirst(current.indent.hasPrefix("  ") ? 2 : 1))
            number = renumber ? increment(ancestor!.number!) : nil
        } else if let sibling {
            indent = nested?.indent ?? sibling.indent + String(repeating: " ", count: sibling.contentColumn - sibling.column)
            number = current.number.map { _ in
                if let nested, let number = nested.number, nested.delimiter == current.delimiter { return increment(number) }
                return "1"
            }
        } else {
            return (NSRange(location: line.location, length: 0), "  ", selection.location + 2)
        }
        var end = line.location + current.indent.utf16.count + (number == nil ? 0 : current.number!.utf16.count)
        var replacement = indent + (number ?? "")
        let cursor = selection.location < end ? line.location + indent.utf16.count : selection.location - end + line.location + replacement.utf16.count
        if renumber, let ancestor, let value = Int(ancestor.number!), value <= maximumSafeNumber - 2 {
            var nextNumber = value + 2, scan = NSMaxRange(line)
            while scan < text.length, nextNumber <= maximumSafeNumber {
                let nextLine = lineRange(text, at: scan + 1)
                scan = NSMaxRange(nextLine)
                let source = text.substring(with: nextLine), column = columns(source)
                if column < ancestor.column || blank.firstMatch(in: source, range: NSRange(location: 0, length: nextLine.length)) != nil { break }
                if column > ancestor.column { continue }
                guard let next = prefix(source), let digits = next.number, next.delimiter == ancestor.delimiter else { break }
                let newDigits = padded(nextNumber, width: digits.hasPrefix("0") ? digits.utf16.count : 0)
                if newDigits != digits {
                    let start = nextLine.location + next.indent.utf16.count
                    replacement += text.substring(with: NSRange(location: end, length: start - end)) + newDigits
                    end = start + digits.utf16.count
                }
                nextNumber += 1
            }
        }
        return (NSRange(location: line.location, length: end - line.location), replacement, cursor)
    }
    private static func prefix(_ line: String) -> Prefix? {
        let source = line as NSString, range = NSRange(location: 0, length: source.length)
        for (expression, ordered, task) in patterns {
            guard let match = expression.firstMatch(in: line, range: range) else { continue }
            let indent = source.substring(with: match.range(at: 1))
            let number = ordered ? source.substring(with: match.range(at: 2)) : nil
            let delimiter = ordered ? source.substring(with: match.range(at: 3)) : nil
            let spacing = source.substring(with: match.range(at: ordered ? 4 : task ? 2 : 3))
            let markerEnd = columns(indent) + (number?.utf16.count ?? 0) + 1
            let width = columns(spacing, from: markerEnd)
            return Prefix(indent: indent, number: number, delimiter: delimiter, contentColumn: markerEnd + ((1...4).contains(width) ? width : 1))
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
