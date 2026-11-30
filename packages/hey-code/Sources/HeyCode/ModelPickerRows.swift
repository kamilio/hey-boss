import AppKit
import SwiftUI

/// Both columns use the same button rows; retain the provider's model and effort values.
struct ModelPickerRows: NSViewRepresentable {
    enum Choices: Equatable {
        case models([ChatModel]), efforts([String?])
        var count: Int { switch self { case .models(let values): values.count; case .efforts(let values): values.count } }
        func choice(at row: Int) -> Choice? {
            guard row >= 0, row < count else { return nil }
            switch self { case .models(let values): return .model(values[row]); case .efforts(let values): return .effort(values[row]) }
        }
    }
    enum Choice: Equatable {
        case model(ChatModel), effort(String?)
        var id: String? { switch self { case .model(let model): model.id; case .effort(let effort): effort } }
    }
    let choices: Choices
    let selected: String?
    let highlighted: Int?
    let enabled: Bool
    let scrollRequest: Int
    let hover: (Int?, NSPoint) -> Void
    let choose: (Int) -> Void

    func makeCoordinator() -> Coordinator { Coordinator(self) }
    func makeNSView(context: Context) -> NSScrollView {
        let scroll = Scroll()
        scroll.drawsBackground = false; scroll.hasVerticalScroller = true; scroll.autohidesScrollers = true
        scroll.scrollerStyle = .overlay; scroll.verticalScroller = CodeScroller()
        scroll.scrollerInsets = NSEdgeInsets(top: 1, left: 0, bottom: 1, right: 1)
        scroll.automaticallyAdjustsContentInsets = false
        scroll.contentInsets = NSEdgeInsets(top: 6, left: 8, bottom: 6, right: 8)
        let table = Table()
        table.headerView = nil; table.style = .plain; table.backgroundColor = .clear
        table.rowHeight = 32; table.usesAutomaticRowHeights = false; table.intercellSpacing = NSSize(width: 0, height: 2)
        table.columnAutoresizingStyle = .lastColumnOnlyAutoresizingStyle
        table.allowsMultipleSelection = false; table.allowsEmptySelection = true; table.focusRingType = .none
        let column = NSTableColumn(identifier: .init("model-picker-choice"))
        column.resizingMask = .autoresizingMask; table.addTableColumn(column)
        table.dataSource = context.coordinator; table.delegate = context.coordinator
        scroll.documentView = table; context.coordinator.table = table
        return scroll
    }
    func updateNSView(_ scroll: NSScrollView, context: Context) {
        let c = context.coordinator, previous = c.owner
        guard let table = c.table else { return }
        c.owner = self
        let reload = c.scrollRequest == -1 || previous.choices != choices
        if reload { table.reloadData() }
        else if previous.selected != selected || previous.enabled != enabled {
            table.enumerateAvailableRowViews { _, row in c.refresh(row) }
        }
        if let highlighted, choices.choice(at: highlighted) != nil {
            if table.selectedRow != highlighted { table.selectRowIndexes(IndexSet(integer: highlighted), byExtendingSelection: false) }
        } else if table.selectedRow != -1 { table.deselectAll(nil) }
        if reload || c.scrollRequest != scrollRequest {
            c.scrollRequest = scrollRequest
            if let highlighted, choices.choice(at: highlighted) != nil { table.scrollRowToVisible(highlighted) }
        }
    }
    private final class Scroll: CodeScrollView {
        override var scrollerStyle: NSScroller.Style {
            get { super.scrollerStyle }
            set { super.scrollerStyle = .overlay }
        }
    }
    private final class Table: NSTableView {
        private var tracking: NSTrackingArea?
        private var pressed: Choice?
        override var acceptsFirstResponder: Bool { false }
        override var canBecomeKeyView: Bool { false }
        override func hitTest(_ point: NSPoint) -> NSView? { super.hitTest(point) == nil ? nil : self }
        override func updateTrackingAreas() {
            super.updateTrackingAreas()
            if let tracking { removeTrackingArea(tracking) }
            let area = NSTrackingArea(rect: .zero, options: [.mouseMoved, .mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect], owner: self)
            addTrackingArea(area); tracking = area
        }
        override func mouseMoved(with event: NSEvent) {
            guard let c = delegate as? Coordinator else { return }
            let index = row(at: convert(event.locationInWindow, from: nil))
            c.owner.hover(c.owner.choices.choice(at: index) == nil ? nil : index, NSEvent.mouseLocation)
        }
        override func mouseEntered(with event: NSEvent) { mouseMoved(with: event) }
        override func mouseExited(with event: NSEvent) { (delegate as? Coordinator)?.owner.hover(nil, NSEvent.mouseLocation) }
        override func mouseDown(with event: NSEvent) {
            guard let c = delegate as? Coordinator else { return }
            pressed = c.owner.enabled ? c.owner.choices.choice(at: row(at: convert(event.locationInWindow, from: nil))) : nil
        }
        override func mouseUp(with event: NSEvent) {
            defer { pressed = nil }
            guard let c = delegate as? Coordinator, let pressed else { return }
            let index = row(at: convert(event.locationInWindow, from: nil))
            if c.owner.choices.choice(at: index) == pressed { c.activate(index) }
        }
    }
    @MainActor final class Coordinator: NSObject, NSTableViewDataSource, NSTableViewDelegate {
        var owner: ModelPickerRows
        weak var table: NSTableView?
        var scrollRequest = -1
        init(_ owner: ModelPickerRows) { self.owner = owner }
        func numberOfRows(in tableView: NSTableView) -> Int { owner.choices.count }
        func tableView(_ tableView: NSTableView, shouldSelectRow row: Int) -> Bool { false }
        func tableView(_ tableView: NSTableView, rowViewForRow row: Int) -> NSTableRowView? { Row() }
        func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
            guard owner.choices.choice(at: row) != nil else { return nil }
            let identifier = NSUserInterfaceItemIdentifier("model-picker-choice")
            let cell = (tableView.makeView(withIdentifier: identifier, owner: self) as? Cell) ?? Cell()
            cell.identifier = identifier; configure(cell, row: row)
            return cell
        }
        func refresh(_ row: Int) {
            if let cell = table?.view(atColumn: 0, row: row, makeIfNecessary: false) as? Cell { configure(cell, row: row) }
        }
        private func configure(_ cell: Cell, row: Int) {
            guard let choice = owner.choices.choice(at: row) else { return }
            cell.configure(choice, current: choice.id == owner.selected, enabled: owner.enabled)
            cell.press = { [weak self] in
                guard let self, self.owner.choices.choice(at: row) == choice else { return false }
                return self.activate(row)
            }
        }
        @discardableResult func activate(_ row: Int) -> Bool {
            guard owner.enabled, owner.choices.choice(at: row) != nil else { return false }
            owner.choose(row); return true
        }
    }
    private final class Row: NSTableRowView {
        override func drawSelection(in dirtyRect: NSRect) {
            CodeColor.text.withAlphaComponent(0.09).setFill()
            NSBezierPath(roundedRect: bounds, xRadius: 4, yRadius: 4).fill()
        }
    }
    private final class Cell: NSTableCellView {
        private let title = Label(labelWithString: ""), glyph = NSImageView(), check = NSImageView()
        var press: (() -> Bool)?
        override var isFlipped: Bool { true }
        override init(frame: NSRect) {
            super.init(frame: frame)
            title.font = .systemFont(ofSize: 14); title.textColor = CodeColor.text
            title.lineBreakMode = .byTruncatingTail; title.maximumNumberOfLines = 1
            glyph.imageScaling = .scaleProportionallyUpOrDown
            check.image = CodeIcon.check; check.contentTintColor = CodeColor.mutedText; check.imageScaling = .scaleProportionallyUpOrDown
            addSubview(title); addSubview(glyph); addSubview(check); textField = title; imageView = glyph
            setAccessibilityElement(true); setAccessibilityRole(.button)
            title.setAccessibilityElement(false); glyph.setAccessibilityElement(false); check.setAccessibilityElement(false)
        }
        convenience init() { self.init(frame: .zero) }
        required init?(coder: NSCoder) { fatalError() }
        func configure(_ choice: Choice, current: Bool, enabled: Bool) {
            switch choice {
            case .model(let model):
                title.stringValue = model.title; glyph.isHidden = false
                glyph.image = model.provider == "claude" ? CodeIcon.claude : CodeIcon.openAI
                glyph.contentTintColor = model.provider == "claude" ? NSColor(srgbRed: 215/255, green: 119/255, blue: 87/255, alpha: 1) : CodeColor.mutedText
            case .effort(let effort): title.stringValue = effort?.capitalized ?? "Default"; glyph.isHidden = true
            }
            check.isHidden = !current; alphaValue = enabled ? 1 : 0.5
            setAccessibilityLabel(title.stringValue); setAccessibilityEnabled(enabled); setAccessibilitySelected(current)
            needsLayout = true
        }
        override func accessibilityPerformPress() -> Bool { press?() ?? false }
        override func layout() {
            super.layout()
            glyph.frame = NSRect(x: 8, y: 8, width: 16, height: 16)
            let x: CGFloat = glyph.isHidden ? 8 : 32
            let width = max(0, bounds.width - x - 8 - (check.isHidden ? 0 : 22))
            let height = title.alignmentRect(forFrame: NSRect(origin: .zero, size: title.intrinsicContentSize)).height
            let titleWidth = min(width, title.intrinsicContentSize.width)
            title.frame = title.frame(forAlignmentRect: NSRect(x: x, y: (bounds.height - height) / 2, width: titleWidth, height: height))
            check.frame = NSRect(x: glyph.isHidden ? bounds.width - 22 : x + titleWidth + 8, y: 9, width: 14, height: 14)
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
