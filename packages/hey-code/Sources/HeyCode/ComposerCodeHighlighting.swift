import AppKit

/// Owned by the AppKit composer. Parsing runs on CodeHighlighter's actor; only
/// visible foreground attributes are installed by the main-actor task below.
final class ComposerCodeHighlighting {
    private struct Entry {
        let id: Int
        var opening: Int
        var info: NSRange
        var body: NSRange
        let text: String
        let language: String
        var dirty = false
        var languageDirty = false
        var highlights: [CodeHighlight]?
    }
    private struct Paint {
        var range: NSRange
        let color: NSColor
    }
    private weak var editor: NSTextView?
    private let highlight: @Sendable (String, String) async throws -> [CodeHighlight]
    private var entries: [Entry] = []
    private var applied: [Paint] = []
    private var inherited: [NSRange] = []
    private var rendered: [Int: NSRange] = [:]
    private(set) var visible = NSRange(location: 0, length: 0)
    private var task: Task<Void, Never>?
    private var pending: [Int] = []
    private var generation = 0
    private var nextID = 0
    private var edited = false
    private var mounted = false
    private var lastEdit: TimeInterval?

    init(editor: NSTextView, highlight: @escaping @Sendable (String, String) async throws -> [CodeHighlight] = { text, language in
        try await CodeHighlighter.shared.highlight(text: text, language: language)
    }) {
        self.editor = editor; self.highlight = highlight
    }
    deinit { task?.cancel() }

    func willEdit(replaced: NSRange, delta: Int) {
        cancel()
        edited = true
        if mounted { lastEdit = ProcessInfo.processInfo.systemUptime }
        let end = NSMaxRange(replaced)
        let inserted = replaced.length + delta
        func map(_ position: Int, association: Int) -> Int {
            if position < replaced.location { return position }
            if position > end { return position + delta }
            if replaced.length == 0 { return replaced.location + (association > 0 ? inserted : 0) }
            if position == replaced.location { return replaced.location }
            if position == end { return replaced.location + inserted }
            return replaced.location + (association > 0 ? inserted : 0)
        }
        // TextKit may inherit colors onto inserted text. Clear that bounded region as well
        // as the mapped decorations, whose endpoints exclude insertions at either edge.
        inherited = inherited.map { range in
            let start = map(range.location, association: -1), finish = map(NSMaxRange(range), association: 1)
            return NSRange(location: start, length: max(0, finish - start))
        }
        if inserted > 0 && applied.contains(where: { $0.range.location <= end && NSMaxRange($0.range) >= replaced.location }) {
            inherited.append(NSRange(location: replaced.location, length: inserted))
        }
        applied = applied.compactMap { paint in
            let start = map(paint.range.location, association: 1), finish = map(NSMaxRange(paint.range), association: -1)
            return finish > start ? Paint(range: NSRange(location: start, length: finish - start), color: paint.color) : nil
        }
        if end <= visible.location && replaced.location < visible.location { visible.location += delta }
        else if replaced.location < visible.location { visible.location = replaced.location }
        entries = entries.compactMap { entry in
            var entry = entry
            if replaced.location <= entry.opening && end > entry.opening { return nil }
            if end <= entry.opening { entry.opening += delta }
            if replaced.location < entry.info.location && end <= entry.info.location { entry.info.location += delta }
            else if replaced.location <= NSMaxRange(entry.info) && end >= entry.info.location { entry.languageDirty = true }
            if replaced.location < entry.body.location && end <= entry.body.location { entry.body.location += delta }
            else if replaced.location <= NSMaxRange(entry.body) && end >= entry.body.location { entry.dirty = true }
            return entry
        }
    }

    func finishEditing(blocks: ArraySlice<ComposerCodeBlock.Block>) {
        guard edited else { return }
        edited = false
        let retained = blocks.filter { $0.body.length <= 20_000 }.flatMap { block in
            clipped(applied, to: NSIntersectionRange(block.body, visible))
        }
        clearApplied()
        install(retained)
    }

    func reset() {
        cancel(); clearApplied()
        entries.removeAll(); edited = false; mounted = false; lastEdit = nil
    }

    func update(blocks: ArraySlice<ComposerCodeBlock.Block>, visible: NSRange) {
        guard let storage = editor?.textStorage else { reset(); return }
        finishEditing(blocks: blocks)
        mounted = true
        self.visible = visible
        let source = storage.mutableString
        var current: [Entry] = []
        for block in blocks {
            // Reject before copying the body, including when its opening header is offscreen.
            guard block.body.length > 0, block.body.length <= 20_000, NSMaxRange(block.body) <= source.length else { continue }
            let previous = entries.first { $0.opening == block.opening.location }
            let info = NSRange(location: block.opening.location + block.fence.utf16.count, length: block.opening.length - block.fence.utf16.count)
            let cachedLanguage = previous.flatMap { !$0.languageDirty && $0.info == info ? $0.language : nil }
            let language = cachedLanguage ?? language(info, source: source)
            let text = previous.flatMap { !$0.dirty && $0.body == block.body ? $0.text : nil } ?? source.substring(with: block.body)
            if var entry = previous, entry.text == text, entry.language == language {
                entry.body = block.body; entry.info = info; entry.dirty = false; entry.languageDirty = false
                current.append(entry)
            } else {
                nextID += 1
                current.append(Entry(id: nextID, opening: block.opening.location, info: info, body: block.body, text: text, language: language))
            }
        }
        entries = current // Offscreen results and source substrings are not retained.
        applyVisible()
        schedule()
    }

    private func schedule() {
        let work = entries.filter { $0.highlights == nil }.sorted { ($0.body.length > 2_000 ? 1 : 0) < ($1.body.length > 2_000 ? 1 : 0) }
        let ids = work.map(\.id)
        guard ids != pending else { return }
        cancel()
        guard !work.isEmpty else { return }
        pending = ids
        let request = generation, highlight = self.highlight, deadline = lastEdit.map { $0 + 0.3 }
        task = Task { @MainActor [weak self] in
            var debounced = false
            for entry in work {
                do {
                    if entry.body.length > 2_000 && !debounced, let deadline {
                        let remaining = deadline - ProcessInfo.processInfo.systemUptime
                        if remaining > 0 { try await Task.sleep(for: .seconds(remaining)) }
                        debounced = true
                    }
                    try Task.checkCancellation()
                    let result = try await highlight(entry.text, entry.language)
                    try Task.checkCancellation()
                    self?.receive(result, id: entry.id, generation: request)
                } catch {
                    if Task.isCancelled { return }
                    self?.receive([], id: entry.id, generation: request)
                }
            }
            if let self, self.generation == request { self.task = nil; self.pending.removeAll() }
        }
    }

    func appearanceChanged() {
        rendered.removeAll()
        applyVisible()
        if !pending.isEmpty { lastEdit = nil; cancel(); schedule() }
    }

    private func cancel() {
        generation += 1; task?.cancel(); task = nil; pending.removeAll()
    }

    private func language(_ info: NSRange, source: NSString) -> String {
        guard info.length > 0 else { return "" }
        // Search whitespace without copying metadata; only the short language token is copied.
        let whitespace = CharacterSet(charactersIn: "\u{0009}\u{000A}\u{000B}\u{000C}\u{000D}\u{0020}\u{00A0}\u{1680}\u{2000}\u{2001}\u{2002}\u{2003}\u{2004}\u{2005}\u{2006}\u{2007}\u{2008}\u{2009}\u{200A}\u{2028}\u{2029}\u{202F}\u{205F}\u{3000}\u{FEFF}")
        let start = source.rangeOfCharacter(from: whitespace.inverted, options: [], range: info).location
        guard start != NSNotFound else { return "" }
        let prefix = NSRange(location: start, length: min(128, NSMaxRange(info) - start))
        let separator = source.rangeOfCharacter(from: whitespace, options: [], range: prefix).location
        let end = separator == NSNotFound ? NSMaxRange(prefix) : separator
        guard separator != NSNotFound || NSMaxRange(prefix) == NSMaxRange(info) else { return "" }
        let language = source.substring(with: NSRange(location: start, length: end - start))
        return language == "gitignore" ? "ini" : language
    }

    private func receive(_ result: [CodeHighlight], id: Int, generation: Int) {
        guard self.generation == generation, let index = entries.firstIndex(where: { $0.id == id }) else { return }
        entries[index].highlights = result
        pending.removeAll { $0 == id }
        rendered.removeAll()
        applyVisible()
    }

    private func clearApplied() {
        if let layout = editor?.layoutManager, let length = editor?.textStorage?.length {
            let source = NSRange(location: 0, length: length)
            for range in applied.map(\.range) + inherited {
                let part = NSIntersectionRange(range, source)
                if part.length > 0 { layout.removeTemporaryAttribute(.foregroundColor, forCharacterRange: part) }
            }
        }
        applied.removeAll(keepingCapacity: true); rendered.removeAll(keepingCapacity: true)
        inherited.removeAll(keepingCapacity: true)
    }

    private func clipped(_ paints: [Paint], to range: NSRange) -> [Paint] {
        guard range.length > 0 else { return [] }
        return paints.compactMap { paint in
            let part = NSIntersectionRange(paint.range, range)
            return part.length > 0 ? Paint(range: part, color: paint.color) : nil
        }
    }

    private func install(_ paints: [Paint]) {
        guard let layout = editor?.layoutManager else { return }
        for paint in paints { layout.addTemporaryAttribute(.foregroundColor, value: paint.color, forCharacterRange: paint.range) }
        applied = paints
    }

    private func applyVisible() {
        guard editor?.layoutManager != nil else { return }
        var next: [Int: NSRange] = [:]
        for entry in entries {
            let part = NSIntersectionRange(entry.body, visible)
            if part.length > 0 { next[entry.id] = part }
        }
        guard next != rendered else { return }
        var paints: [Paint] = []
        var colors: [UInt64: NSColor] = [:]
        for entry in entries {
            guard let visible = next[entry.id] else { continue }
            guard let highlights = entry.highlights else { paints += clipped(applied, to: visible); continue }
            let bodyStart = visible.location - entry.body.location, bodyEnd = NSMaxRange(visible) - entry.body.location
            var lower = 0, upper = highlights.count
            // The actor returns validated, sorted, non-overlapping UTF-16 spans.
            while lower < upper {
                let middle = (lower + upper) / 2, span = highlights[middle]
                if span.location + span.length <= bodyStart { lower = middle + 1 } else { upper = middle }
            }
            while lower < highlights.count {
                let span = highlights[lower]
                if span.location >= bodyEnd { break }
                lower += 1
                guard span.location >= 0, span.length > 0, span.location <= entry.body.length, span.length <= entry.body.length - span.location else { continue }
                let start = max(bodyStart, span.location), end = min(bodyEnd, span.location + span.length)
                guard end > start else { continue }
                let key = UInt64(span.light) << 32 | UInt64(span.dark)
                let color: NSColor
                if let cached = colors[key] { color = cached }
                else {
                    color = NSColor(name: nil) { appearance in
                        let rgb = appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua ? span.dark : span.light
                        return NSColor(srgbRed: CGFloat((rgb >> 16) & 255) / 255, green: CGFloat((rgb >> 8) & 255) / 255, blue: CGFloat(rgb & 255) / 255, alpha: 1)
                    }
                    colors[key] = color
                }
                let range = NSRange(location: entry.body.location + start, length: end - start)
                paints.append(Paint(range: range, color: color))
            }
        }
        clearApplied()
        install(paints)
        rendered = next
    }
}
