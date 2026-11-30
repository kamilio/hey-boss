import Foundation

enum ComposerCodeBlock {
    struct Edit { let range: NSRange; let text: String; let selection: NSRange }
    private struct Block {
        let opening: NSRange
        let body: NSRange
        let closing: NSRange?
        let fence: String
    }
    private static let blankTail = try! NSRegularExpression(pattern: #"\n[ \t]*\n[ \t]*$"#)

    static func containsSelection(_ text: NSString, selection: NSRange) -> Bool {
        guard let block = block(text, selection: selection) else { return false }
        return NSMaxRange(block.opening) < text.length && contains(selection, in: block.body)
    }

    static func newline(_ text: NSString, selection: NSRange) -> Edit? {
        guard let block = block(text, selection: selection) else { return nil }
        if selection.length == 0, selection.location == NSMaxRange(block.opening) {
            return Edit(range: selection, text: "\n", selection: NSRange(location: selection.location + 1, length: 0))
        }
        if selection.length == 0, let closing = block.closing, selection.location == NSMaxRange(closing) {
            return Edit(range: selection, text: "\n", selection: NSRange(location: selection.location + 1, length: 0))
        }
        guard contains(selection, in: block.body), NSMaxRange(block.opening) < text.length else { return nil }
        if selection.length == 0, selection.location == NSMaxRange(block.body),
           let tail = blankTail.firstMatch(in: text as String, range: block.body) {
            let start = NSMaxRange(block.body) - tail.range.length
            let close = block.closing.map { text.substring(with: $0) } ?? block.fence
            let replacement = (start == block.body.location ? "" : "\n") + close + "\n"
            let end = block.closing.map(NSMaxRange) ?? text.length
            return Edit(range: NSRange(location: start, length: end - start), text: replacement,
                        selection: NSRange(location: start + replacement.utf16.count, length: 0))
        }
        let start = lineStart(text, at: selection.location, lowerBound: block.body.location)
        var end = start
        while end < selection.location, text.character(at: end) == 32 || text.character(at: end) == 9 { end += 1 }
        let insertion = "\n" + text.substring(with: NSRange(location: start, length: end - start))
        return Edit(range: selection, text: insertion, selection: NSRange(location: selection.location + insertion.utf16.count, length: 0))
    }

    static func indent(_ text: NSString, selection: NSRange, outdent: Bool) -> Edit? {
        guard let block = block(text, selection: selection), contains(selection, in: block.body),
              NSMaxRange(block.opening) < text.length else { return nil }
        if selection.length == 0 && !outdent {
            return Edit(range: selection, text: "  ", selection: NSRange(location: selection.location + 2, length: 0))
        }
        let start = lineStart(text, at: selection.location, lowerBound: block.body.location)
        let last = max(selection.location, NSMaxRange(selection) - 1)
        let newline = text.range(of: "\n", range: NSRange(location: last, length: NSMaxRange(block.body) - last))
        let end = newline.location == NSNotFound ? NSMaxRange(block.body) : newline.location
        let range = NSRange(location: start, length: end - start)
        let lines = text.substring(with: range).components(separatedBy: "\n")
        let changed = lines.map { line in
            if !outdent { return line.isEmpty ? line : "  " + line }
            if line.hasPrefix("  ") { return String(line.dropFirst(2)) }
            if line.hasPrefix(" ") || line.hasPrefix("\t") { return String(line.dropFirst()) }
            return line
        }
        let replacement = changed.joined(separator: "\n")
        if changed == lines { return Edit(range: NSRange(location: selection.location, length: 0), text: "", selection: selection) }
        let firstDelta = changed[0].utf16.count - lines[0].utf16.count
        let delta = replacement.utf16.count - range.length
        let lower = max(start, selection.location + firstDelta), upper = max(lower, NSMaxRange(selection) + delta)
        return Edit(range: range, text: replacement, selection: NSRange(location: lower, length: upper - lower))
    }

    private static func contains(_ selection: NSRange, in range: NSRange) -> Bool {
        selection.location >= range.location && NSMaxRange(selection) <= NSMaxRange(range)
    }
    private static func lineStart(_ text: NSString, at position: Int, lowerBound: Int) -> Int {
        let newline = text.range(of: "\n", options: .backwards, range: NSRange(location: lowerBound, length: position - lowerBound))
        return newline.location == NSNotFound ? lowerBound : newline.location + 1
    }
    private static func block(_ text: NSString, selection: NSRange) -> Block? {
        guard selection.location >= 0, selection.location <= text.length,
              selection.length >= 0, selection.length <= text.length - selection.location else { return nil }
        var opening: NSRange?, fence = "", start = 0
        while start <= text.length {
            let newline = text.range(of: "\n", range: NSRange(location: start, length: text.length - start))
            let end = newline.location == NSNotFound ? text.length : newline.location
            let line = NSRange(location: start, length: end - start)
            if let current = opening {
                if closes(text, line: line, fence: fence) {
                    if selection.location <= end {
                        let bodyStart = min(text.length, NSMaxRange(current) + 1)
                        return Block(opening: current, body: NSRange(location: bodyStart, length: max(0, start - 1 - bodyStart)), closing: line, fence: fence)
                    }
                    opening = nil
                }
            } else if let marker = opens(text, line: line) {
                if selection.location < start { return nil }
                opening = line; fence = marker
            }
            if end == text.length { break }
            start = end + 1
        }
        guard let opening else { return nil }
        let bodyStart = min(text.length, NSMaxRange(opening) + 1)
        return Block(opening: opening, body: NSRange(location: bodyStart, length: text.length - bodyStart), closing: nil, fence: fence)
    }
    private static func opens(_ text: NSString, line: NSRange) -> String? {
        guard line.length >= 3 else { return nil }
        let marker = text.character(at: line.location)
        guard marker == 96 || marker == 126 else { return nil }
        var end = line.location
        while end < NSMaxRange(line), text.character(at: end) == marker { end += 1 }
        guard end - line.location >= 3 else { return nil }
        if marker == 96, text.range(of: "`", range: NSRange(location: end, length: NSMaxRange(line) - end)).location != NSNotFound { return nil }
        return text.substring(with: NSRange(location: line.location, length: end - line.location))
    }
    private static func closes(_ text: NSString, line: NSRange, fence: String) -> Bool {
        let marker: unichar = fence.hasPrefix("`") ? 96 : 126
        var end = line.location
        while end < NSMaxRange(line), text.character(at: end) == marker { end += 1 }
        guard end - line.location >= fence.utf16.count else { return false }
        while end < NSMaxRange(line), text.character(at: end) == 32 || text.character(at: end) == 9 { end += 1 }
        if end < NSMaxRange(line), text.character(at: end) == 13 { end += 1 }
        return end == NSMaxRange(line)
    }
}
