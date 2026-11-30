import Foundation

enum ComposerCodeBlock {
    struct Edit { let range: NSRange; let text: String; let selection: NSRange }
    struct Block: Hashable {
        var opening: NSRange
        var body: NSRange
        var closing: NSRange?
        var fence: String
        var range: NSRange { NSRange(location: opening.location, length: (closing.map(NSMaxRange) ?? NSMaxRange(body)) - opening.location) }
    }
    struct Following {
        let body: NSRange
        let text: String
        let contentStart: Int
        var list: NSRange? = nil
        var hasChildren = false
        var hasMarks = false
    }
    private static let blankTail = try! NSRegularExpression(pattern: #"\n[ \t]*\n[ \t]*$"#)

    static func containsSelection(_ text: NSString, selection: NSRange) -> Bool {
        guard let block = block(text, selection: selection) else { return false }
        return NSMaxRange(block.opening) < text.length && contains(selection, in: block.body)
    }

    static func boundary(_ text: NSString, block: Block, selection: NSRange, keyCode: UInt16, nextBlock: Block?, following: Following? = nil) -> Edit? {
        guard selection.length == 0, contains(selection, in: block.body) else { return nil }
        let start = block.body.location, end = NSMaxRange(block.body)
        switch keyCode {
        case 126 where selection.location == start && block.opening.location == 0:
            return Edit(range: NSRange(location: 0, length: 0), text: "\n", selection: NSRange(location: 0, length: 0))
        case 125 where selection.location == end:
            if let closing = block.closing, NSMaxRange(closing) < text.length {
                let following = NSMaxRange(closing) + 1
                var target = following
                if let nextBlock, nextBlock.opening.location == following { target = nextBlock.body.location }
                return Edit(range: selection, text: "", selection: NSRange(location: target, length: 0))
            }
            let insertion = block.closing == nil ? (block.body.length == 0 ? "" : "\n") + block.fence + "\n" : "\n"
            let at = NSMaxRange(block.range)
            return Edit(range: NSRange(location: at, length: 0), text: insertion,
                        selection: NSRange(location: at + insertion.utf16.count, length: 0))
        case 51 where selection.location == start:
            return Edit(range: block.range, text: text.substring(with: block.body),
                        selection: NSRange(location: block.opening.location, length: 0))
        case 117 where selection.location == end:
            let plainList = following?.list != nil && following?.hasMarks == false
            if block.body.length == 0 && !plainList {
                var range = block.range
                if NSMaxRange(range) < text.length { range.length += 1 }
                else if range.location > 0 { range.location -= 1; range.length += 1 }
                let cursor = following.map { $0.contentStart - range.length } ?? range.location
                return Edit(range: range, text: "", selection: NSRange(location: cursor, length: 0))
            }
            guard let closing = block.closing, NSMaxRange(closing) < text.length else {
                return Edit(range: selection, text: "", selection: selection)
            }
            let nextStart = NSMaxRange(closing) + 1
            if let following, let list = following.list, following.hasMarks {
                if following.hasChildren { return Edit(range: selection, text: "", selection: list) }
                return Edit(range: NSRange(location: nextStart, length: following.body.location - nextStart), text: "", selection: selection)
            }
            let nextBody: NSRange, nextEnd: Int
            if let following {
                nextBody = following.body; nextEnd = NSMaxRange(nextBody)
            } else if let nextBlock, nextBlock.opening.location == nextStart {
                nextBody = nextBlock.body; nextEnd = NSMaxRange(nextBlock.range)
            } else {
                let newline = text.range(of: "\n", range: NSRange(location: nextStart, length: text.length - nextStart))
                nextEnd = newline.location == NSNotFound ? text.length : newline.location
                nextBody = NSRange(location: nextStart, length: nextEnd - nextStart)
            }
            let appended = following?.text ?? text.substring(with: nextBody)
            let retained = following?.list != nil && following?.hasChildren == true
                ? "\n" + text.substring(with: NSRange(location: nextStart, length: nextBody.location - nextStart)) : ""
            let merged = text.substring(with: block.body) + appended
            let marker: unichar = block.fence.hasPrefix("`") ? 96 : 126
            var fenceLength = block.fence.utf16.count
            for line in merged.components(separatedBy: "\n") {
                let line = line as NSString
                guard closes(line, line: NSRange(location: 0, length: line.length), fence: block.fence) else { continue }
                var run = 0
                while run < line.length, line.character(at: run) == marker { run += 1 }
                fenceLength = max(fenceLength, run + 1)
            }
            if fenceLength > block.fence.utf16.count {
                let close = text.substring(with: closing) as NSString
                var closeRun = 0
                while closeRun < close.length, close.character(at: closeRun) == marker { closeRun += 1 }
                fenceLength = max(fenceLength, closeRun)
                let fence = String(repeating: block.fence.hasPrefix("`") ? "`" : "~", count: fenceLength)
                let infoStart = block.opening.location + block.fence.utf16.count
                let info = text.substring(with: NSRange(location: infoStart, length: NSMaxRange(block.opening) - infoStart))
                let replacement = fence + info + "\n" + merged + "\n" + fence + close.substring(from: closeRun) + retained
                return Edit(range: NSRange(location: block.opening.location, length: nextEnd - block.opening.location), text: replacement,
                            selection: NSRange(location: selection.location + fenceLength - block.fence.utf16.count, length: 0))
            }
            let replacement = appended + "\n" + text.substring(with: closing) + retained
            return Edit(range: NSRange(location: end, length: nextEnd - end), text: replacement, selection: selection)
        default:
            return nil
        }
    }

    /// A selected list node owns its serialization separator; an ordinary text selection does not.
    static func replaceList(selection: NSRange, with replacement: String, previous: Block,
                            following: (start: Int, contentStart: Int)?) -> Edit {
        if let following {
            let range = NSRange(location: selection.location, length: following.start - selection.location)
            let value = replacement.isEmpty ? "" : replacement + "\n"
            let cursor = replacement.isEmpty ? following.contentStart - range.length : selection.location + replacement.utf16.count
            return Edit(range: range, text: value, selection: NSRange(location: cursor, length: 0))
        }
        if !replacement.isEmpty {
            return Edit(range: selection, text: replacement, selection: NSRange(location: selection.location + replacement.utf16.count, length: 0))
        }
        return Edit(range: NSRange(location: selection.location - 1, length: selection.length + 1), text: "",
                    selection: NSRange(location: NSMaxRange(previous.body), length: 0))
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
    static func block(_ text: NSString, selection: NSRange) -> Block? {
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
    static func opens(_ text: NSString, line: NSRange) -> String? {
        guard line.length >= 3 else { return nil }
        let marker = text.character(at: line.location)
        guard marker == 96 || marker == 126 else { return nil }
        var end = line.location
        while end < NSMaxRange(line), text.character(at: end) == marker { end += 1 }
        guard end - line.location >= 3 else { return nil }
        if marker == 96, text.range(of: "`", range: NSRange(location: end, length: NSMaxRange(line) - end)).location != NSNotFound { return nil }
        return text.substring(with: NSRange(location: line.location, length: end - line.location))
    }
    static func closes(_ text: NSString, line: NSRange, fence: String) -> Bool {
        let marker: unichar = fence.hasPrefix("`") ? 96 : 126
        var end = line.location
        while end < NSMaxRange(line), text.character(at: end) == marker { end += 1 }
        guard end - line.location >= fence.utf16.count else { return false }
        while end < NSMaxRange(line), text.character(at: end) == 32 || text.character(at: end) == 9 { end += 1 }
        if end < NSMaxRange(line), text.character(at: end) == 13 { end += 1 }
        return end == NSMaxRange(line)
    }
}
