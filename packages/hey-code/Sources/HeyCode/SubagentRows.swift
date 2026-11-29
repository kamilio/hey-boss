import AppKit
import SwiftUI

struct SubagentRows: NSViewRepresentable {
    let items: [ThreadSummary]
    let indices: [String: Int]
    let revision: Int
    let hasMore: Bool
    let loading: Bool
    let resultsCurrent: Bool
    let selection: SubagentSelection?
    let scrollRequest: Int
    let choose: (SubagentSelection) -> Void
    let hover: (SubagentSelection?, NSPoint) -> Void

    func makeCoordinator() -> Coordinator { Coordinator(self) }
    func makeNSView(context: Context) -> NSScrollView {
        let scroll = NSScrollView()
        scroll.drawsBackground = false; scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true; scroll.scrollerStyle = .overlay
        let table = Table()
        table.headerView = nil; table.style = .plain; table.backgroundColor = .clear
        table.rowHeight = 50; table.usesAutomaticRowHeights = false; table.intercellSpacing = .zero
        table.columnAutoresizingStyle = .lastColumnOnlyAutoresizingStyle
        table.allowsMultipleSelection = false; table.allowsEmptySelection = true; table.focusRingType = .none
        let column = NSTableColumn(identifier: .init("subagent")); column.resizingMask = .autoresizingMask; table.addTableColumn(column)
        table.dataSource = context.coordinator; table.delegate = context.coordinator
        table.setAccessibilityIdentifier("subagent-rows")
        scroll.documentView = table; context.coordinator.table = table
        return scroll
    }
    func updateNSView(_ scroll: NSScrollView, context: Context) {
        let c = context.coordinator, previous = c.owner
        c.owner = self
        guard let table = c.table else { return }
        if c.revision != revision {
            let offset = c.scrollRequest != scrollRequest && c.row(for: selection) == 0 ? .zero : scroll.contentView.bounds.origin
            c.revision = revision; table.reloadData()
            scroll.contentView.scroll(to: offset); scroll.reflectScrolledClipView(scroll.contentView)
        } else if previous.loading != loading || previous.resultsCurrent != resultsCurrent {
            table.enumerateAvailableRowViews { _, row in c.refresh(row) }
        } else if previous.selection != selection {
            if let row = c.row(for: previous.selection) { c.refresh(row) }
            if let row = c.row(for: selection) { c.refresh(row) }
        }
        if let row = c.row(for: selection) {
            if table.selectedRow != row { table.selectRowIndexes(IndexSet(integer: row), byExtendingSelection: false) }
        } else if table.selectedRow != -1 { table.deselectAll(nil) }
        if c.scrollRequest != scrollRequest {
            c.scrollRequest = scrollRequest
            if let row = c.row(for: selection) { table.scrollRowToVisible(row) }
        }
    }

    private final class Table: NSTableView {
        private var pointerTracking: NSTrackingArea?
        private var pressed: SubagentSelection?
        override var acceptsFirstResponder: Bool { false }
        override var canBecomeKeyView: Bool { false }
        override func hitTest(_ point: NSPoint) -> NSView? { super.hitTest(point) == nil ? nil : self }
        override func updateTrackingAreas() {
            super.updateTrackingAreas()
            if let pointerTracking { removeTrackingArea(pointerTracking) }
            let area = NSTrackingArea(rect: .zero, options: [.mouseMoved, .mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect], owner: self)
            addTrackingArea(area); pointerTracking = area
        }
        override func mouseMoved(with event: NSEvent) {
            guard let c = delegate as? Coordinator else { return }
            c.owner.hover(c.value(for: row(at: convert(event.locationInWindow, from: nil))), NSEvent.mouseLocation)
        }
        override func mouseDown(with event: NSEvent) {
            guard let c = delegate as? Coordinator else { return }
            pressed = c.value(for: row(at: convert(event.locationInWindow, from: nil)))
        }
        override func mouseUp(with event: NSEvent) {
            defer { pressed = nil }
            guard let c = delegate as? Coordinator, let pressed,
                  c.value(for: row(at: convert(event.locationInWindow, from: nil))) == pressed else { return }
            c.activate(pressed)
        }
    }

    @MainActor final class Coordinator: NSObject, NSTableViewDataSource, NSTableViewDelegate {
        var owner: SubagentRows
        weak var table: NSTableView?
        var revision = -1, scrollRequest = -1
        init(_ owner: SubagentRows) { self.owner = owner }
        func row(for value: SubagentSelection?) -> Int? {
            switch value {
            case .child(let id): return owner.indices[id]
            case .more: return owner.hasMore ? owner.items.count : nil
            case nil: return nil
            }
        }
        func value(for row: Int) -> SubagentSelection? {
            if owner.items.indices.contains(row) { return .child(owner.items[row].id) }
            return owner.hasMore && row == owner.items.count ? .more : nil
        }
        func numberOfRows(in tableView: NSTableView) -> Int { owner.items.count + (owner.hasMore ? 1 : 0) }
        func tableView(_ tableView: NSTableView, heightOfRow row: Int) -> CGFloat { row == owner.items.count ? 32 : 50 }
        func tableView(_ tableView: NSTableView, shouldSelectRow row: Int) -> Bool { false }
        func tableView(_ tableView: NSTableView, rowViewForRow row: Int) -> NSTableRowView? { Row() }
        func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
            let id = NSUserInterfaceItemIdentifier("subagent-cell")
            let cell = (tableView.makeView(withIdentifier: id, owner: self) as? Cell) ?? Cell()
            cell.identifier = id; configure(cell, row: row)
            return cell
        }
        func refresh(_ row: Int) {
            guard let cell = table?.view(atColumn: 0, row: row, makeIfNecessary: false) as? Cell else { return }
            configure(cell, row: row)
        }
        private func configure(_ cell: Cell, row: Int) {
            guard let value = value(for: row) else { return }
            cell.configure(owner.items.indices.contains(row) ? owner.items[row] : nil, selected: value == owner.selection, enabled: enabled(value))
            cell.press = { [weak self] in self?.activate(value) ?? false }
        }
        private func enabled(_ value: SubagentSelection) -> Bool {
            owner.resultsCurrent && (value != .more || !owner.loading)
        }
        @discardableResult func activate(_ value: SubagentSelection) -> Bool {
            guard row(for: value) != nil, enabled(value) else { return false }
            owner.choose(value); return true
        }
    }

    private final class Row: NSTableRowView {
        override func drawSelection(in dirtyRect: NSRect) {
            CodeColor.text.withAlphaComponent(0.09).setFill()
            NSBezierPath(roundedRect: bounds, xRadius: 4, yRadius: 4).fill()
        }
    }
    private final class Cell: NSTableCellView {
        private let title = SidebarLabel(labelWithString: ""), detail = SidebarLabel(labelWithString: "")
        private let glyph = NSImageView()
        var press: (() -> Bool)?
        override var isFlipped: Bool { true }
        override init(frame: NSRect) {
            super.init(frame: frame)
            title.font = .systemFont(ofSize: 14); detail.font = .systemFont(ofSize: 12)
            title.textColor = CodeColor.text; detail.textColor = CodeColor.mutedText
            for label in [title, detail] { label.lineBreakMode = .byTruncatingTail; label.maximumNumberOfLines = 1; label.setAccessibilityElement(false); addSubview(label) }
            glyph.imageScaling = .scaleProportionallyUpOrDown; glyph.contentTintColor = CodeColor.mutedText
            glyph.setAccessibilityElement(false); addSubview(glyph)
            textField = title; imageView = glyph
            setAccessibilityElement(true); setAccessibilityRole(.button)
        }
        convenience init() { self.init(frame: .zero) }
        required init?(coder: NSCoder) { fatalError() }
        func configure(_ child: ThreadSummary?, selected: Bool, enabled: Bool) {
            title.stringValue = child?.title ?? "More subagents"
            detail.stringValue = child.map { "\($0.provider == "codex" ? "Codex" : "Claude") · \($0.status)" } ?? ""
            detail.isHidden = child == nil; glyph.image = child == nil ? CodeIcon.more : CodeIcon.branch
            alphaValue = child == nil && !enabled ? 0.5 : 1
            toolTip = child.map { "\($0.title) · \(detail.stringValue)" }
            setAccessibilityIdentifier(child.map { "subagent-\($0.id)" } ?? "subagent-more")
            setAccessibilityLabel(title.stringValue); setAccessibilityHelp(detail.isHidden ? nil : detail.stringValue)
            setAccessibilityEnabled(enabled); setAccessibilitySelected(selected)
            needsLayout = true
        }
        override func accessibilityPerformPress() -> Bool { press?() ?? false }
        override func layout() {
            super.layout()
            glyph.frame = NSRect(x: 8, y: (bounds.height - 16) / 2, width: 16, height: 16)
            let titleHeight = title.alignmentRect(forFrame: NSRect(origin: .zero, size: title.intrinsicContentSize)).height
            let detailHeight = detail.isHidden ? 0 : detail.alignmentRect(forFrame: NSRect(origin: .zero, size: detail.intrinsicContentSize)).height
            let y = (bounds.height - titleHeight - (detail.isHidden ? 0 : detailHeight + 2)) / 2
            title.frame = title.frame(forAlignmentRect: NSRect(x: 32, y: y, width: max(0, bounds.width - 40), height: titleHeight))
            detail.frame = detail.frame(forAlignmentRect: NSRect(x: 32, y: y + titleHeight + 2, width: max(0, bounds.width - 40), height: detailHeight))
        }
    }
}
