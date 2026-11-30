import AppKit
import SwiftUI

enum CommandPaletteSelection: Hashable { case newThread, allProjects, project(String), thread(String), moreProjects, moreThreads }

struct CommandPaletteRows: NSViewRepresentable {
    let model: CommandPaletteModel
    let actions: [CommandPaletteSelection]
    let selection: CommandPaletteSelection?
    let scrollRequest: Int
    let activate: (CommandPaletteSelection) -> Void
    let hover: (CommandPaletteSelection) -> Void

    func makeCoordinator() -> Coordinator { Coordinator(self) }
    func makeNSView(context: Context) -> NSScrollView {
        let scroll = CodeScrollView()
        scroll.drawsBackground = false; scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true; scroll.scrollerStyle = .overlay
        scroll.verticalScroller = CodeScroller()
        scroll.scrollerInsets = NSEdgeInsets(top: 5, left: 0, bottom: 5, right: 0)
        scroll.automaticallyAdjustsContentInsets = false
        scroll.contentInsets = NSEdgeInsets(top: 8, left: 0, bottom: 8, right: 0)
        let table = Table()
        table.headerView = nil; table.style = .plain; table.backgroundColor = .clear
        table.rowHeight = 48; table.usesAutomaticRowHeights = false; table.intercellSpacing = .zero
        table.columnAutoresizingStyle = .lastColumnOnlyAutoresizingStyle
        table.allowsMultipleSelection = false; table.allowsEmptySelection = true; table.focusRingType = .none
        let column = NSTableColumn(identifier: .init("command-palette"))
        column.resizingMask = .autoresizingMask; table.addTableColumn(column)
        table.dataSource = context.coordinator; table.delegate = context.coordinator
        table.setAccessibilityIdentifier("command-palette-rows")
        scroll.documentView = table; context.coordinator.table = table
        return scroll
    }
    func updateNSView(_ scroll: NSScrollView, context: Context) {
        let c = context.coordinator
        c.owner = self
        guard let table = c.table else { return }
        let reload = c.revision != model.resultsRevision || c.actions != actions || c.projectsOnly != model.projectsOnly || c.moreProjects != model.moreProjects || c.moreThreads != model.moreThreads
        let replaced = c.projectsOnly != model.projectsOnly || c.loadedQuery != model.loadedQuery
        if reload {
            var anchors: [(CommandPaletteSelection, CGFloat)] = []
            let visible = table.rows(in: scroll.contentView.bounds)
            if !replaced, visible.location != NSNotFound {
                for row in visible.location..<NSMaxRange(visible) {
                    if let value = c.value(for: row) { anchors.append((value, scroll.contentView.bounds.minY - table.rect(ofRow: row).minY)) }
                }
            }
            var offset = replaced ? NSPoint(x: -scroll.contentInsets.left, y: -scroll.contentInsets.top) : scroll.contentView.bounds.origin
            c.projects = model.visibleProjects; c.threads = model.threads
            c.projectIndices = model.projectIndices; c.threadIndices = model.threadIndices
            c.actions = actions; c.projectsOnly = model.projectsOnly
            c.moreProjects = model.moreProjects; c.moreThreads = model.moreThreads
            c.loadedQuery = model.loadedQuery; c.queryEmpty = model.searchQuery.isEmpty; c.revision = model.resultsRevision
            table.reloadData()
            if let anchor = anchors.first(where: { c.row(for: $0.0) != nil }), let row = c.row(for: anchor.0) {
                offset.y = table.rect(ofRow: row).minY + anchor.1
            }
            scroll.contentView.scroll(to: offset); scroll.reflectScrolledClipView(scroll.contentView)
        } else if c.queryEmpty != model.searchQuery.isEmpty {
            c.queryEmpty = model.searchQuery.isEmpty
            if c.showsThreads { c.refresh(c.threadOffset - 1) }
        }
        if c.loading != model.loading || c.resultsCurrent != model.resultsCurrent {
            c.loading = model.loading; c.resultsCurrent = model.resultsCurrent
            if !reload { table.enumerateAvailableRowViews { _, row in c.refresh(row) } }
        }
        let previous = table.selectedRow, next = c.row(for: selection)
        if let next {
            if previous != next { table.selectRowIndexes(IndexSet(integer: next), byExtendingSelection: false) }
        } else if previous != -1 { table.deselectAll(nil) }
        if previous != table.selectedRow {
            if previous >= 0 && previous < table.numberOfRows { (table.view(atColumn: 0, row: previous, makeIfNecessary: false) as? Cell)?.setAccessibilitySelected(false) }
            if let next { (table.view(atColumn: 0, row: next, makeIfNecessary: false) as? Cell)?.setAccessibilitySelected(true) }
        }
        if c.scrollRequest != scrollRequest {
            c.scrollRequest = scrollRequest
            if let next { table.scrollRowToVisible(next) }
        }
    }

    private final class Table: NSTableView {
        private var pointerTracking: NSTrackingArea?
        private var pressed: CommandPaletteSelection?
        override var acceptsFirstResponder: Bool { false }
        override var canBecomeKeyView: Bool { false }
        override func hitTest(_ point: NSPoint) -> NSView? { super.hitTest(point) == nil ? nil : self }
        override func updateTrackingAreas() {
            super.updateTrackingAreas()
            if let pointerTracking { removeTrackingArea(pointerTracking) }
            let area = NSTrackingArea(rect: .zero, options: [.mouseMoved, .activeInKeyWindow, .inVisibleRect], owner: self)
            addTrackingArea(area); pointerTracking = area
        }
        override func mouseMoved(with event: NSEvent) {
            guard let c = delegate as? Coordinator, c.current,
                  let value = c.value(for: row(at: convert(event.locationInWindow, from: nil))), value != c.owner.selection else { return }
            c.owner.hover(value)
        }
        override func mouseDown(with event: NSEvent) {
            pressed = (delegate as? Coordinator)?.value(for: row(at: convert(event.locationInWindow, from: nil)))
        }
        override func mouseUp(with event: NSEvent) {
            defer { pressed = nil }
            guard let c = delegate as? Coordinator, let pressed,
                  c.value(for: row(at: convert(event.locationInWindow, from: nil))) == pressed else { return }
            c.activate(pressed)
        }
    }

    @MainActor final class Coordinator: NSObject, NSTableViewDataSource, NSTableViewDelegate {
        var owner: CommandPaletteRows
        weak var table: NSTableView?
        var projects: [Project] = [], threads: [SearchThread] = []
        var projectIndices: [String: Int] = [:], threadIndices: [String: Int] = [:]
        var actions: [CommandPaletteSelection] = []
        var revision = -1, scrollRequest = -1
        var projectsOnly = false, moreProjects = false, moreThreads = false
        var loading = false, resultsCurrent = false, queryEmpty = true
        var loadedQuery: NSString?
        init(_ owner: CommandPaletteRows) { self.owner = owner }
        var current: Bool { owner.model.resultsCurrent && revision == owner.model.resultsRevision && projectsOnly == owner.model.projectsOnly }
        private var actionRows: Int { actions.isEmpty ? 0 : actions.count + 1 }
        private var showsProjects: Bool { projectsOnly || !projects.isEmpty }
        var showsThreads: Bool { !projectsOnly && !threads.isEmpty }
        private var projectOffset: Int { actionRows + (showsProjects ? 1 : 0) }
        var threadOffset: Int { projectOffset + projects.count + (showsProjects && moreProjects ? 1 : 0) + (showsThreads ? 1 : 0) }
        func row(for value: CommandPaletteSelection?) -> Int? {
            switch value {
            case .newThread, .allProjects: return actions.firstIndex(where: { $0 == value }).map { $0 + 1 }
            case .project(let id): return projectIndices[id].map { projectOffset + $0 }
            case .thread(let id): return showsThreads ? threadIndices[id].map { threadOffset + $0 } : nil
            case .moreProjects: return showsProjects && moreProjects ? projectOffset + projects.count : nil
            case .moreThreads: return showsThreads && moreThreads ? threadOffset + threads.count : nil
            case nil: return nil
            }
        }
        func value(for row: Int) -> CommandPaletteSelection? {
            guard row >= 0 else { return nil }
            if !actions.isEmpty && row > 0 && row <= actions.count { return actions[row - 1] }
            let project = row - projectOffset
            if projects.indices.contains(project) { return .project(projects[project].id) }
            if showsProjects && moreProjects && project == projects.count { return .moreProjects }
            if showsThreads {
                let thread = row - threadOffset
                if threads.indices.contains(thread) { return .thread(threads[thread].id) }
                if moreThreads && thread == threads.count { return .moreThreads }
            }
            return nil
        }
        private func heading(for row: Int) -> String? {
            if !actions.isEmpty && row == 0 { return "Actions" }
            if showsProjects && row == projectOffset - 1 { return "Projects" }
            if showsThreads && row == threadOffset - 1 { return queryEmpty ? "Recent Threads" : "Threads" }
            return nil
        }
        func numberOfRows(in tableView: NSTableView) -> Int { threadOffset + (showsThreads ? threads.count + (moreThreads ? 1 : 0) : 0) }
        func tableView(_ tableView: NSTableView, shouldSelectRow row: Int) -> Bool { false }
        func tableView(_ tableView: NSTableView, heightOfRow row: Int) -> CGFloat {
            switch value(for: row) {
            case .project, .thread: return 48
            case .newThread, .allProjects, .moreProjects, .moreThreads: return 32
            case nil: return row == 0 ? 28 : 34
            }
        }
        func tableView(_ tableView: NSTableView, rowViewForRow row: Int) -> NSTableRowView? { Row() }
        func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
            if let heading = heading(for: row) {
                let identifier = NSUserInterfaceItemIdentifier("command-palette-heading")
                let view = (tableView.makeView(withIdentifier: identifier, owner: self) as? Heading) ?? Heading()
                view.identifier = identifier; view.configure(heading); return view
            }
            guard let value = value(for: row) else { return nil }
            let project: Bool
            if case .project = value { project = true } else { project = false }
            let identifier = NSUserInterfaceItemIdentifier(project ? "command-palette-project" : "command-palette-item")
            let cell = (tableView.makeView(withIdentifier: identifier, owner: self) as? Cell) ?? Cell(project: project)
            cell.identifier = identifier; configure(cell, value: value); return cell
        }
        func refresh(_ row: Int) {
            if let heading = heading(for: row), let view = table?.view(atColumn: 0, row: row, makeIfNecessary: false) as? Heading { view.configure(heading) }
            else if let value = value(for: row), let cell = table?.view(atColumn: 0, row: row, makeIfNecessary: false) as? Cell { configure(cell, value: value) }
        }
        private func configure(_ cell: Cell, value: CommandPaletteSelection) {
            switch value {
            case .newThread: cell.configure(title: "New thread in…", icon: CodeIcon.newThread, shortcut: "⌘N")
            case .allProjects: cell.configure(title: "All projects", icon: CodeIcon.folder)
            case .moreProjects: cell.configure(title: "More projects…", icon: CodeIcon.folder)
            case .moreThreads: cell.configure(title: "More threads…", icon: CodeIcon.conversation)
            case .project(let id):
                guard let index = projectIndices[id], projects.indices.contains(index) else { return }
                let project = projects[index]
                let detail = projectsOnly
                    ? [id == owner.model.currentProject?.id ? "Current" : "", project.environment.isEmpty ? "Local" : project.environment, project.path]
                    : [project.environment, project.path]
                cell.configure(title: project.title, detail: detail.filter { !$0.isEmpty }.joined(separator: " · "), project: project)
            case .thread(let id):
                guard let index = threadIndices[id], threads.indices.contains(index) else { return }
                let thread = threads[index]
                let environment = thread.environment.isEmpty ? "Local" : thread.environment
                cell.configure(title: thread.title, detail: [thread.projectTitle, environment, thread.provider == "codex" ? "Codex" : "Claude"].filter { !$0.isEmpty }.joined(separator: " · "), icon: CodeIcon.conversation, thread: thread, query: loadedQuery.map { $0 as String } ?? "")
            }
            let more = value == .moreProjects || value == .moreThreads
            cell.alphaValue = more && owner.model.loading ? 0.5 : 1
            cell.setAccessibilityEnabled(current && (!more || !owner.model.loading))
            cell.setAccessibilitySelected(value == owner.selection)
            cell.press = { [weak self] in self?.activate(value) ?? false }
        }
        @discardableResult func activate(_ value: CommandPaletteSelection) -> Bool {
            guard current, row(for: value) != nil else { return false }
            if (value == .moreProjects || value == .moreThreads) && owner.model.loading { return false }
            owner.activate(value); return true
        }
    }

    private final class Row: NSTableRowView {
        override func drawSelection(in dirtyRect: NSRect) {
            CodeColor.commandSelection.setFill()
            NSBezierPath(roundedRect: bounds.insetBy(dx: 8, dy: 0), xRadius: 4, yRadius: 4).fill()
        }
    }

    private final class Heading: NSTableCellView {
        private let label = Label(labelWithString: "")
        override var isFlipped: Bool { true }
        override init(frame: NSRect) {
            super.init(frame: frame)
            label.font = .systemFont(ofSize: 12, weight: .medium); label.textColor = CodeColor.mutedText
            addSubview(label); textField = label; label.setAccessibilityElement(false); setAccessibilityElement(true)
            setAccessibilityRole(.init(rawValue: "AXHeading"))
        }
        convenience init() { self.init(frame: .zero) }
        required init?(coder: NSCoder) { fatalError() }
        func configure(_ title: String) { label.stringValue = title; setAccessibilityLabel(title); needsLayout = true }
        override func layout() {
            super.layout()
            let height = label.alignmentRect(forFrame: NSRect(origin: .zero, size: label.intrinsicContentSize)).height
            label.frame = label.frame(forAlignmentRect: NSRect(x: 16, y: bounds.height - 28 + (28 - height) / 2, width: max(0, bounds.width - 32), height: height))
        }
    }

    private final class Cell: NSTableCellView {
        private let title = Label(labelWithString: ""), detail = Label(labelWithString: ""), shortcut = Label(labelWithString: ""), suffix = Label(labelWithString: "")
        private let glyph: NSImageView
        private let projectGlyph = ProjectIconView(), providerGlyph = NSImageView()
        private let environment = Label(labelWithString: ""), environmentDot = Label(labelWithString: "·"), providerDot = Label(labelWithString: "·")
        var press: (() -> Bool)?
        override var isFlipped: Bool { true }
        init(project: Bool) {
            glyph = project ? ProjectIconView() : NSImageView()
            super.init(frame: .zero)
            title.font = .systemFont(ofSize: 14); title.textColor = CodeColor.text
            detail.font = .systemFont(ofSize: 12); detail.textColor = CodeColor.mutedText.withAlphaComponent(0.7)
            suffix.font = .systemFont(ofSize: 12); suffix.textColor = CodeColor.mutedText.withAlphaComponent(0.7)
            for field in [title, detail, shortcut, suffix] {
                field.lineBreakMode = .byTruncatingTail; field.maximumNumberOfLines = 1
                addSubview(field); field.setAccessibilityElement(false)
            }
            glyph.imageScaling = .scaleProportionallyUpOrDown; addSubview(glyph); glyph.setAccessibilityElement(false)
            for field in [environment, environmentDot, providerDot] {
                field.font = .systemFont(ofSize: 12)
                field.textColor = CodeColor.mutedText.withAlphaComponent(field === environment ? 0.7 : 0.5)
                field.lineBreakMode = .byTruncatingTail; field.maximumNumberOfLines = 1
                addSubview(field); field.setAccessibilityElement(false); field.isHidden = true
            }
            for image in [projectGlyph, providerGlyph] {
                image.imageScaling = .scaleProportionallyUpOrDown; image.isHidden = true
                addSubview(image); image.setAccessibilityElement(false)
            }
            providerGlyph.contentTintColor = CodeColor.mutedText; providerGlyph.alphaValue = 0.7
            textField = title; imageView = glyph
            setAccessibilityElement(true); setAccessibilityRole(.button)
        }
        required init?(coder: NSCoder) { fatalError() }
        func configure(title: String, detail: String? = nil, icon: NSImage? = nil, shortcut: String? = nil, project: Project? = nil, thread: SearchThread? = nil, query: String = "") {
            let inline = thread?.matchSource == "title" || (thread?.matchSource == nil && query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            let inlineThread = inline ? thread : nil
            self.title.attributedStringValue = NSAttributedString(string: title, attributes: [.font: NSFont.systemFont(ofSize: 14), .foregroundColor: CodeColor.text])
            self.detail.attributedStringValue = NSAttributedString(string: inlineThread?.projectTitle ?? detail ?? "", attributes: [.font: NSFont.systemFont(ofSize: 12), .foregroundColor: CodeColor.mutedText.withAlphaComponent(0.7)])
            self.detail.isHidden = detail == nil && thread == nil
            suffix.stringValue = ""; suffix.isHidden = true
            self.shortcut.isHidden = shortcut == nil
            self.shortcut.attributedStringValue = NSAttributedString(string: shortcut ?? "", attributes: [.font: NSFont.systemFont(ofSize: 12, weight: .medium), .kern: 1.2, .foregroundColor: CodeColor.mutedText])
            if let project { (glyph as? ProjectIconView)?.configure(project) }
            else { glyph.image = icon; glyph.contentTintColor = CodeColor.mutedText }
            projectGlyph.isHidden = inlineThread == nil; providerGlyph.isHidden = inlineThread == nil
            providerDot.isHidden = inlineThread == nil
            environment.stringValue = inlineThread.map { $0.environment.isEmpty ? "Local" : $0.environment } ?? ""
            environment.isHidden = inlineThread == nil || environment.stringValue.isEmpty
            environmentDot.isHidden = environment.isHidden
            if let thread = inlineThread {
                projectGlyph.configure(Project(id: thread.projectId, title: thread.projectTitle, path: thread.path,
                    environment: thread.environment, iconPath: thread.iconPath, localFilesAvailable: thread.localFilesAvailable, iconSource: thread.iconSource))
                providerGlyph.image = thread.provider == "claude" ? CodeIcon.claude : CodeIcon.openAI
            } else {
                projectGlyph.reset(); providerGlyph.image = nil
            }
            var accessibilityDetail = detail ?? shortcut
            if let thread {
                let hint: (String, String)?
                switch thread.matchSource {
                case "project": hint = ("Project", thread.projectTitle)
                case "environment": hint = ("Environment", thread.environment)
                case "path": hint = ("Path", thread.path)
                case "context": hint = ("Project", [thread.projectTitle, thread.environment, thread.path].filter { !$0.isEmpty }.joined(separator: " · "))
                default: hint = nil
                }
                if let (label, value) = hint {
                    let location = thread.environment.isEmpty ? "Local" : thread.environment
                    suffix.stringValue = [thread.projectTitle, location].filter { !$0.isEmpty && $0 != value }.joined(separator: " · ")
                    suffix.isHidden = suffix.stringValue.isEmpty
                    let caption = NSMutableAttributedString(string: label + ": ", attributes: [.font: NSFont.systemFont(ofSize: 12), .foregroundColor: CodeColor.mutedText.withAlphaComponent(0.7)])
                    let prefixLength = caption.length
                    caption.append(NSAttributedString(string: value, attributes: [.font: NSFont.systemFont(ofSize: 12), .foregroundColor: CodeColor.mutedText.withAlphaComponent(0.85)]))
                    for range in Self.hintMatches(value, query: query) {
                        caption.addAttributes([.font: NSFont.systemFont(ofSize: 12, weight: .semibold), .foregroundColor: CodeColor.text], range: NSRange(location: prefixLength + range.location, length: range.length))
                    }
                    self.detail.attributedStringValue = caption
                    accessibilityDetail = [detail ?? "", thread.path].filter { !$0.isEmpty }.joined(separator: " · ")
                }
            }
            let description = [title, accessibilityDetail ?? ""].filter { !$0.isEmpty }.joined(separator: "\n")
            toolTip = description; setAccessibilityLabel(title); setAccessibilityHelp(accessibilityDetail)
            needsLayout = true
        }
        private static func hintMatches(_ text: String, query: String) -> [NSRange] {
            // Fold individual UTF-16 units without expansion so ranges still address the
            // original caption. Ligatures and sharp-s must not change its offsets.
            func fold(_ text: String) -> NSString {
                let units = text.utf16.map { unit -> UInt16 in
                    if unit == 0x03c2 { return 0x03c3 }
                    if unit == 0x2018 || unit == 0x2019 { return 0x27 }
                    guard let scalar = Unicode.Scalar(unit) else { return unit }
                    let lower = String(scalar).lowercased()
                    let folded = lower.decomposedStringWithCompatibilityMapping.unicodeScalars.filter {
                        ![.nonspacingMark, .spacingMark, .enclosingMark].contains($0.properties.generalCategory)
                    }
                    let value = String(String.UnicodeScalarView(folded))
                    return value.utf16.count == 1 ? value.utf16.first! : (lower.utf16.count == 1 ? lower.utf16.first! : unit)
                }
                return String(decoding: units, as: UTF16.self) as NSString
            }
            let units = Array(text.utf16)
            guard !units.isEmpty else { return [] }
            let kinds = units.map { unit in
                let category = Unicode.Scalar(unit)?.properties.generalCategory
                let letter = [.uppercaseLetter, .lowercaseLetter, .titlecaseLetter, .modifierLetter, .otherLetter].contains(category)
                let number = [.decimalNumber, .letterNumber, .otherNumber].contains(category)
                return (word: letter || number || category == .otherSymbol, letter: letter, number: number,
                    upper: category == .uppercaseLetter, lower: category == .lowercaseLetter,
                    apostrophe: unit == 0x27 || unit == 0x2018 || unit == 0x2019,
                    cjk: (0x3040...0x30ff).contains(unit) || (0x3400...0x9fff).contains(unit) || (0xac00...0xd7af).contains(unit) || (0xf900...0xfaff).contains(unit))
            }
            let starts = kinds.indices.map { index -> Bool in
                let current = kinds[index]
                guard current.word else { return false }
                guard index > 0 else { return true }
                let previous = kinds[index - 1]
                let contraction = previous.apostrophe && index > 1 && kinds[index - 2].letter
                return current.cjk || (!previous.word && !contraction)
                    || (previous.lower && current.upper)
                    || (previous.upper && current.upper && index + 1 < kinds.count && kinds[index + 1].lower)
                    || (previous.number && current.letter) || (previous.letter && current.number)
            }
            func boundary(_ index: Int) -> Bool {
                guard index < kinds.count else { return true }
                if starts[index] { return true }
                let contraction = kinds[index].apostrophe && index > 0 && kinds[index - 1].letter && index + 1 < kinds.count && kinds[index + 1].letter
                return !kinds[index].word && !contraction
            }
            let boundedQuery = String(String.UnicodeScalarView(query.unicodeScalars.prefix(256)))
            var normalized = boundedQuery.trimmingCharacters(in: CodeLanguage.whitespace).precomposedStringWithCanonicalMapping
            if let first = normalized.first, ["\"", "'", "`"].contains(first), normalized.count > 1, normalized.last == first {
                normalized.removeFirst(); normalized.removeLast()
            }
            let folded = fold(text)
            var ranges: [NSRange] = []
            for term in normalized.components(separatedBy: CodeLanguage.whitespace).filter({ !$0.isEmpty }).prefix(12) {
                let token = fold(term), category = term.unicodeScalars.first?.properties.generalCategory
                let wordToken = [.uppercaseLetter, .lowercaseLetter, .titlecaseLetter, .modifierLetter, .otherLetter, .decimalNumber, .letterNumber, .otherNumber, .otherSymbol].contains(category)
                var position = 0, best: NSRange?, score: Double = 0
                while position < folded.length {
                    let match = folded.range(of: token as String, options: .literal, range: NSRange(location: position, length: folded.length - position))
                    guard match.location != NSNotFound else { break }
                    position = match.location + 1
                    guard !wordToken || starts[match.location] else { continue }
                    let end = NSMaxRange(match)
                    if boundary(end) { best = match; break }
                    var wordEnd = end
                    while !boundary(wordEnd) { wordEnd += 1 }
                    let candidate = 0.7 + 0.2 * Double(match.length) / Double(wordEnd - match.location)
                    if candidate > score { best = match; score = candidate }
                }
                if let best { ranges.append(best) }
            }
            var merged: [NSRange] = []
            for range in ranges.sorted(by: { $0.location < $1.location }) {
                if let last = merged.last, NSMaxRange(last) >= range.location { merged[merged.count - 1] = NSUnionRange(last, range) }
                else { merged.append(range) }
            }
            return merged
        }
        override func accessibilityPerformPress() -> Bool { press?() ?? false }
        override func layout() {
            super.layout()
            glyph.frame = NSRect(x: 16, y: 8, width: 16, height: 16)
            let shortcutWidth = shortcut.isHidden ? 0 : shortcut.intrinsicContentSize.width
            let titleHeight = title.alignmentRect(forFrame: NSRect(origin: .zero, size: title.intrinsicContentSize)).height
            let availableTitleWidth = max(0, bounds.width - 56 - (shortcutWidth > 0 ? shortcutWidth + 8 : 0))
            let suffixWidth = suffix.isHidden ? 0 : min(suffix.intrinsicContentSize.width, availableTitleWidth * 0.45)
            let titleWidth = suffix.isHidden ? availableTitleWidth : min(title.intrinsicContentSize.width, max(0, availableTitleWidth - suffixWidth - 6))
            title.frame = title.frame(forAlignmentRect: NSRect(x: 40, y: 6 + (20 - titleHeight) / 2, width: titleWidth, height: titleHeight))
            if !suffix.isHidden {
                let height = suffix.alignmentRect(forFrame: NSRect(origin: .zero, size: suffix.intrinsicContentSize)).height
                suffix.frame = suffix.frame(forAlignmentRect: NSRect(x: 40 + titleWidth + 6, y: 6 + (20 - height) / 2, width: suffixWidth, height: height))
            }
            if !detail.isHidden {
                let height = detail.alignmentRect(forFrame: NSRect(origin: .zero, size: detail.intrinsicContentSize)).height
                if !projectGlyph.isHidden {
                    projectGlyph.frame = NSRect(x: 40, y: 28, width: 12, height: 12)
                    let providerDotWidth = providerDot.intrinsicContentSize.width
                    let environmentDotWidth = environment.isHidden ? 0 : environmentDot.intrinsicContentSize.width
                    let fixedWidth = 24 + providerDotWidth + (environment.isHidden ? 12 : 20 + environmentDotWidth)
                    let available = max(0, bounds.width - 56 - fixedWidth)
                    let environmentWidth = environment.isHidden ? 0 : min(environment.intrinsicContentSize.width, available)
                    let titleWidth = min(detail.intrinsicContentSize.width, max(0, available - environmentWidth))
                    detail.frame = detail.frame(forAlignmentRect: NSRect(x: 56, y: 26 + (16 - height) / 2, width: titleWidth, height: height))
                    var x = 56 + titleWidth + 4
                    if !environment.isHidden {
                        let dotHeight = environmentDot.alignmentRect(forFrame: NSRect(origin: .zero, size: environmentDot.intrinsicContentSize)).height
                        environmentDot.frame = environmentDot.frame(forAlignmentRect: NSRect(x: x, y: 26 + (16 - dotHeight) / 2, width: environmentDotWidth, height: dotHeight))
                        x += environmentDotWidth + 4
                        let environmentHeight = environment.alignmentRect(forFrame: NSRect(origin: .zero, size: environment.intrinsicContentSize)).height
                        environment.frame = environment.frame(forAlignmentRect: NSRect(x: x, y: 26 + (16 - environmentHeight) / 2, width: environmentWidth, height: environmentHeight))
                        x += environmentWidth + 4
                    }
                    let dotHeight = providerDot.alignmentRect(forFrame: NSRect(origin: .zero, size: providerDot.intrinsicContentSize)).height
                    providerDot.frame = providerDot.frame(forAlignmentRect: NSRect(x: x, y: 26 + (16 - dotHeight) / 2, width: providerDotWidth, height: dotHeight))
                    providerGlyph.frame = NSRect(x: x + providerDotWidth + 4, y: 28, width: 12, height: 12)
                } else {
                    detail.frame = detail.frame(forAlignmentRect: NSRect(x: 40, y: 26 + (16 - height) / 2, width: max(0, bounds.width - 56), height: height))
                }
            }
            if !shortcut.isHidden {
                let height = shortcut.alignmentRect(forFrame: NSRect(origin: .zero, size: shortcut.intrinsicContentSize)).height
                shortcut.frame = shortcut.frame(forAlignmentRect: NSRect(x: max(40, bounds.width - 16 - shortcutWidth), y: 6 + (20 - height) / 2, width: shortcutWidth, height: height))
            }
        }
    }

    private final class Label: NSTextField {
        override func draw(_ dirtyRect: NSRect) {
            guard let context = NSGraphicsContext.current?.cgContext else { super.draw(dirtyRect); return }
            context.saveGState(); context.setShouldSmoothFonts(false)
            super.draw(dirtyRect); context.restoreGState()
        }
    }
}
