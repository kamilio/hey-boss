import AppKit
import SwiftUI

enum SidebarSearchSelection: Equatable { case thread(String), more }

struct SidebarSearchResults: NSViewRepresentable {
    let model: NavigationModel
    let activate: (String) -> Void
    @Binding var selection: SidebarSearchSelection?
    let scrollRequest: Int

    func makeCoordinator() -> Coordinator { Coordinator(self) }
    func makeNSView(context: Context) -> NSScrollView {
        let scroll = NSScrollView()
        // Match the catalog's gutter-free scrolling area.
        scroll.drawsBackground = false
        let table = Table()
        table.headerView = nil; table.style = .plain; table.backgroundColor = .clear
        table.rowHeight = 36; table.usesAutomaticRowHeights = false
        table.intercellSpacing = NSSize(width: 0, height: 1)
        table.columnAutoresizingStyle = .lastColumnOnlyAutoresizingStyle
        table.allowsMultipleSelection = false; table.allowsEmptySelection = true
        let column = NSTableColumn(identifier: .init("search-result"))
        column.resizingMask = .autoresizingMask; table.addTableColumn(column)
        table.dataSource = context.coordinator; table.delegate = context.coordinator
        table.setAccessibilityIdentifier("sidebar-search-results")
        scroll.documentView = table; context.coordinator.table = table
        return scroll
    }
    func updateNSView(_ scroll: NSScrollView, context: Context) {
        let c = context.coordinator; c.owner = self
        guard let table = c.table else { return }
        c.applying = true; defer { c.applying = false }
        if c.revision != model.searchResultsRevision {
            let offset = scroll.contentView.bounds.origin
            let replaced = model.searchResultsCurrent && (c.query != model.searchQuery || c.projectIDs != model.selectedProjectIDs)
            let previousCount = c.results.count
            let wasPaging = !replaced && selection == .more
            c.results = model.searchResults; c.more = model.hasMoreSearchResults
            c.rowsByID = model.searchResultIndices
            c.revision = model.searchResultsRevision
            table.reloadData()
            if model.searchResultsCurrent { c.query = model.searchQuery; c.projectIDs = model.selectedProjectIDs }
            scroll.contentView.scroll(to: replaced ? .zero : offset)
            scroll.reflectScrolledClipView(scroll.contentView)
            if model.searchResultsCurrent {
                var next = selection
                if replaced { next = c.results.first.map { .thread($0.id) } }
                else if wasPaging {
                    if c.results.count > previousCount { next = .thread(c.results[previousCount].id) }
                    else if !c.more { next = c.results.last.map { .thread($0.id) } }
                } else if c.row(for: selection) == nil { next = c.results.first.map { .thread($0.id) } }
                if next != selection {
                    let revision = c.revision, previousSelection = selection, resolved = next
                    DispatchQueue.main.async { [weak c] in
                        guard let c, c.current, c.revision == revision, c.owner.selection == previousSelection else { return }
                        c.owner.selection = resolved
                        if wasPaging, let row = c.row(for: resolved) { c.table?.scrollRowToVisible(row) }
                    }
                }
            }
        }
        if let row = c.row(for: selection) {
            if table.selectedRow != row { table.selectRowIndexes(IndexSet(integer: row), byExtendingSelection: false) }
        } else { table.deselectAll(nil) }
        if c.scrollRequest != scrollRequest {
            c.scrollRequest = scrollRequest
            if c.current, let row = c.row(for: selection) { table.scrollRowToVisible(row) }
        }
        if c.more, let button = table.view(atColumn: 0, row: c.results.count, makeIfNecessary: false) as? NSButton {
            button.isEnabled = c.current && !model.searching
        }
        table.enumerateAvailableRowViews { row, index in
            (row as? SidebarRow)?.isCurrent = c.results.indices.contains(index) && c.results[index].id == model.selectedThreadID
        }
    }

    private final class Table: NSTableView {
        private var pointerTracking: NSTrackingArea?
        override func updateTrackingAreas() {
            super.updateTrackingAreas()
            if let pointerTracking { removeTrackingArea(pointerTracking) }
            // Enter events also fire when keyboard scrolling moves rows under a stationary pointer.
            let area = NSTrackingArea(rect: .zero, options: [.mouseMoved, .activeInKeyWindow, .inVisibleRect], owner: self)
            addTrackingArea(area); pointerTracking = area
        }
        override func mouseMoved(with event: NSEvent) {
            guard let coordinator = delegate as? Coordinator, coordinator.current, !coordinator.applying else { return }
            let row = row(at: convert(event.locationInWindow, from: nil))
            guard row >= 0, row < numberOfRows, row != selectedRow else { return }
            selectRowIndexes(IndexSet(integer: row), byExtendingSelection: false)
        }
        override func mouseDown(with event: NSEvent) {
            super.mouseDown(with: event)
            let row = row(at: convert(event.locationInWindow, from: nil))
            guard row == selectedRow, let coordinator = delegate as? Coordinator,
                  coordinator.results.indices.contains(row) else { return }
            coordinator.activate(row)
        }
        override func keyDown(with event: NSEvent) {
            if event.modifierFlags.intersection([.command, .control, .option, .shift]).isEmpty,
               let coordinator = delegate as? Coordinator {
                if ["\r", "\u{3}"].contains(event.charactersIgnoringModifiers) {
                    coordinator.activate(selectedRow); return
                }
                if event.charactersIgnoringModifiers == " ", selectedRow == coordinator.results.count, coordinator.more {
                    coordinator.activate(selectedRow); return
                }
            }
            super.keyDown(with: event)
        }
    }

    @MainActor final class Coordinator: NSObject, NSTableViewDataSource, NSTableViewDelegate {
        var owner: SidebarSearchResults
        weak var table: NSTableView?
        var results: [SearchThread] = []
        var rowsByID: [String: Int] = [:]
        var more = false, applying = false
        var revision = -1, scrollRequest = -1
        var query: String?
        var projectIDs: Set<String> = []
        var current: Bool { owner.model.searchResultsCurrent && revision == owner.model.searchResultsRevision }
        init(_ owner: SidebarSearchResults) { self.owner = owner }
        func row(for selection: SidebarSearchSelection?) -> Int? {
            switch selection {
            case .thread(let id)?: return rowsByID[id]
            case .more?: return more ? results.count : nil
            case nil: return nil
            }
        }
        func numberOfRows(in tableView: NSTableView) -> Int { results.count + (more ? 1 : 0) }
        func tableView(_ tableView: NSTableView, shouldSelectRow row: Int) -> Bool { current }
        func tableViewSelectionDidChange(_ notification: Notification) {
            guard !applying, current, let table else { return }
            if results.indices.contains(table.selectedRow) { owner.selection = .thread(results[table.selectedRow].id) }
            else if table.selectedRow == results.count && more { owner.selection = .more }
            else { owner.selection = nil }
        }
        func tableView(_ tableView: NSTableView, rowViewForRow row: Int) -> NSTableRowView? {
            let view = SidebarRow(); view.drawsSelectionBorder = false
            view.isCurrent = results.indices.contains(row) && results[row].id == owner.model.selectedThreadID
            return view
        }
        func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
            if row == results.count && more {
                let identifier = NSUserInterfaceItemIdentifier("more-search-results")
                let button = (tableView.makeView(withIdentifier: identifier, owner: self) as? NSButton) ?? NSButton(title: "More conversations…", target: nil, action: nil)
                button.identifier = identifier; button.isBordered = false; button.alignment = .left
                button.font = .systemFont(ofSize: 12); button.image = CodeIcon.more; button.imagePosition = .imageLeft
                button.target = self; button.action = #selector(loadMore)
                button.isEnabled = current && !owner.model.searching
                button.setAccessibilityIdentifier("sidebar-search-more")
                return button
            }
            guard results.indices.contains(row) else { return nil }
            let identifier = NSUserInterfaceItemIdentifier("sidebar-search-result")
            let cell = (tableView.makeView(withIdentifier: identifier, owner: self) as? SearchCell) ?? SearchCell()
            cell.identifier = identifier
            let result = results[row]
            cell.configure(result)
            cell.press = { [weak self] in
                guard let self, self.current, let row = self.rowsByID[result.id] else { return false }
                self.activate(row); return true
            }
            return cell
        }
        func activate(_ row: Int) {
            guard current else { return }
            if row == results.count && more { loadMore(); return }
            guard results.indices.contains(row) else { return }
            let id = results[row].id
            owner.selection = .thread(id); owner.model.search = ""; owner.activate(id)
        }
        @objc func loadMore() {
            guard current, more, !owner.model.searching else { return }
            owner.selection = .more
            let query = owner.model.searchQuery, projectIDs = owner.model.selectedProjectIDs
            Task {
                guard owner.model.searchQuery == query, owner.model.selectedProjectIDs == projectIDs else { return }
                await owner.model.searchThreads(append: true)
            }
        }
    }
}

private final class SearchCell: NSTableCellView {
    private let title = SidebarLabel(labelWithString: ""), glyph = ProjectIconView()
    var press: (() -> Bool)?
    private var settled = false, attention = false
    override var backgroundStyle: NSView.BackgroundStyle { didSet { updateAppearance() } }
    private func updateAppearance() {
        let subdued = settled && backgroundStyle != .emphasized
        title.font = .systemFont(ofSize: 14, weight: attention || (superview as? SidebarRow)?.isCurrent == true ? .medium : .regular)
        title.textColor = subdued ? CodeColor.sidebarSecondaryText.withAlphaComponent(0.7) : CodeColor.sidebarText
        let opacity: CGFloat = subdued ? 0.4 : 1
        if glyph.alphaValue != opacity {
            glyph.alphaValue = opacity
            glyph.isGrayscale = subdued
        }
    }
    override init(frame: NSRect) {
        super.init(frame: frame)
        title.font = .systemFont(ofSize: 14); title.textColor = CodeColor.text
        title.lineBreakMode = .byTruncatingTail; title.maximumNumberOfLines = 1
        addSubview(title); addSubview(glyph)
        textField = title; imageView = glyph
    }
    convenience init() { self.init(frame: .zero) }
    required init?(coder: NSCoder) { fatalError() }
    func configure(_ result: SearchThread) {
        title.stringValue = result.title; settled = ["completed", "idle"].contains(result.status)
        attention = result.status == "failed"; updateAppearance()
        let detail = [result.projectTitle, result.environment, result.provider == "codex" ? "Codex" : "Claude"].filter { !$0.isEmpty }.joined(separator: " · ")
        toolTip = [result.title, detail, result.path].filter { !$0.isEmpty }.joined(separator: "\n")
        setAccessibilityLabel(result.title); setAccessibilityHelp(detail)
        glyph.configure(Project(id: result.projectId, title: result.projectTitle, path: result.path, environment: result.environment, iconPath: result.iconPath, localFilesAvailable: result.localFilesAvailable, iconSource: result.iconSource))
    }
    override func accessibilityPerformPress() -> Bool { press?() ?? false }
    override func layout() {
        super.layout()
        glyph.frame = NSRect(x: 10, y: (bounds.height - 16) / 2, width: 16, height: 16)
        let width = max(0, min(bounds.maxX, visibleRect.maxX) - 46)
        let height = title.alignmentRect(forFrame: NSRect(origin: .zero, size: title.intrinsicContentSize)).height
        title.frame = title.frame(forAlignmentRect: NSRect(x: 36, y: (bounds.height - height) / 2, width: width, height: height))
    }
}
