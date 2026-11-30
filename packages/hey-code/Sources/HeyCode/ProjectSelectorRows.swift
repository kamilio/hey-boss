import AppKit
import SwiftUI

enum ProjectPickerSelection: Hashable { case all, project(String), more, retry }

struct ProjectSelectorRows: NSViewRepresentable {
    let projects: [Project]
    let indices: [String: Int]
    let revision: Int
    let selectedIDs: Set<String>
    let selection: ProjectPickerSelection?
    let showsAll: Bool
    let hasMore: Bool
    let error: String?
    let loading: Bool
    let resultsCurrent: Bool
    let scrollRequest: Int
    let choose: (ProjectPickerSelection, Bool) -> Void
    let hover: (ProjectPickerSelection?, NSPoint) -> Void

    func makeCoordinator() -> Coordinator { Coordinator(self) }
    func makeNSView(context: Context) -> NSScrollView {
        let scroll = ProjectScrollView()
        scroll.drawsBackground = false; scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true; scroll.scrollerStyle = .overlay
        scroll.verticalScroller = CodeScroller()
        scroll.scrollerInsets = NSEdgeInsets(top: 1, left: 0, bottom: 1, right: 1)
        scroll.automaticallyAdjustsContentInsets = false
        scroll.contentInsets = NSEdgeInsets(top: 4, left: 4, bottom: 4, right: 4)
        scroll.contentView.wantsLayer = true
        let table = Table()
        table.headerView = nil; table.style = .plain; table.backgroundColor = .clear
        table.rowHeight = 32; table.usesAutomaticRowHeights = false; table.intercellSpacing = .zero
        table.columnAutoresizingStyle = .lastColumnOnlyAutoresizingStyle
        table.allowsMultipleSelection = false; table.allowsEmptySelection = true; table.focusRingType = .none
        let column = NSTableColumn(identifier: .init("project-picker"))
        column.resizingMask = .autoresizingMask; table.addTableColumn(column)
        table.dataSource = context.coordinator; table.delegate = context.coordinator
        table.setAccessibilityIdentifier("project-selector-rows")
        scroll.documentView = table; context.coordinator.table = table
        return scroll
    }
    private final class ProjectScrollView: CodeScrollView {
        private let topFade = CAGradientLayer(), bottomFade = CAGradientLayer()
        private var fadeBounds = CGRect.zero
        private var topLength: CGFloat = -1, bottomLength: CGFloat = -1
        // T3's project picker always overlays its scrollbar, independent of device preferences.
        override var scrollerStyle: NSScroller.Style {
            get { super.scrollerStyle }
            set { super.scrollerStyle = .overlay }
        }
        override func tile() { super.tile(); updateFades() }
        override func reflectScrolledClipView(_ clip: NSClipView) { super.reflectScrolledClipView(clip); updateFades() }
        private func updateFades() {
            guard let documentView, let layer = contentView.layer, layer.bounds.height > 0 else { return }
            let minimum = documentView.frame.minY - contentInsets.top
            let maximum = max(minimum, documentView.frame.maxY + contentInsets.bottom - contentView.bounds.height)
            let offset = min(max(contentView.bounds.minY, minimum), maximum)
            let top = offset - minimum <= 1 ? 0 : min(24, offset - minimum)
            let bottom = maximum - offset <= 1 ? 0 : min(24, maximum - offset)
            let bounds = layer.bounds
            guard bounds != fadeBounds || top != topLength || bottom != bottomLength else { return }
            fadeBounds = bounds; topLength = top; bottomLength = bottom
            CATransaction.begin(); CATransaction.setDisableActions(true)
            defer { CATransaction.commit() }
            guard top > 0 || bottom > 0 else { layer.mask = nil; return }
            if topFade.colors == nil {
                let clear = NSColor.clear.cgColor, opaque = NSColor.black.cgColor
                topFade.colors = [clear, opaque, opaque]; bottomFade.colors = [opaque, opaque, clear]
                topFade.startPoint = CGPoint(x: 0.5, y: 0); topFade.endPoint = CGPoint(x: 0.5, y: 1)
                bottomFade.startPoint = topFade.startPoint; bottomFade.endPoint = topFade.endPoint
                topFade.mask = bottomFade
            }
            // Separate masks also intersect correctly when both fades overlap in a short viewport.
            topFade.frame = bounds; bottomFade.frame = topFade.bounds
            topFade.locations = [0, NSNumber(value: top / bounds.height), 1]
            bottomFade.locations = [0, NSNumber(value: 1 - bottom / bounds.height), 1]
            layer.mask = topFade
        }
    }
    func updateNSView(_ scroll: NSScrollView, context: Context) {
        let c = context.coordinator, previous = context.coordinator.owner
        guard let table = c.table else { return }
        let reload = c.revision != revision || previous.showsAll != showsAll || previous.hasMore != hasMore || previous.error != error
        var anchors: [(ProjectPickerSelection, CGFloat)] = []
        if reload {
            let rows = table.rows(in: scroll.contentView.bounds)
            if rows.location != NSNotFound {
                for row in rows.location..<NSMaxRange(rows) {
                    if let value = c.value(for: row) { anchors.append((value, scroll.contentView.bounds.minY - table.rect(ofRow: row).minY)) }
                }
            }
        }
        c.owner = self
        if reload {
            let firstProjectRow = (error == nil ? 0 : 1) + (showsAll ? 1 : 0)
            let startsAtTop = c.revision != revision && c.scrollRequest != scrollRequest && (c.row(for: selection) ?? Int.max) <= firstProjectRow
            var offset = startsAtTop ? NSPoint(x: -scroll.contentInsets.left, y: -scroll.contentInsets.top) : scroll.contentView.bounds.origin
            c.revision = revision; table.reloadData()
            if !startsAtTop, let anchor = anchors.first(where: { c.row(for: $0.0) != nil }), let row = c.row(for: anchor.0) {
                offset.y = table.rect(ofRow: row).minY + anchor.1
            }
            scroll.contentView.scroll(to: offset); scroll.reflectScrolledClipView(scroll.contentView)
        } else {
            if previous.loading != loading || previous.resultsCurrent != resultsCurrent {
                table.enumerateAvailableRowViews { _, row in c.refresh(row) }
            }
            if previous.selectedIDs != selectedIDs {
                for id in previous.selectedIDs.symmetricDifference(selectedIDs) {
                    if let row = c.row(for: .project(id)) { c.refresh(row) }
                }
                if previous.selectedIDs.isEmpty != selectedIDs.isEmpty, let row = c.row(for: .all) { c.refresh(row) }
            }
        }
        if let row = c.row(for: selection) {
            if table.selectedRow != row { table.selectRowIndexes(IndexSet(integer: row), byExtendingSelection: false) }
        } else if table.selectedRow != -1 { table.deselectAll(nil) }
        if c.scrollRequest != scrollRequest {
            c.scrollRequest = scrollRequest
            if let row = c.row(for: selection) {
                let clip = scroll.contentView, rect = table.rect(ofRow: row)
                let padding = min(24, max(0, (clip.bounds.height - rect.height) / 2))
                var offset = clip.bounds.origin
                if rect.minY - padding < clip.bounds.minY { offset.y = rect.minY - padding }
                else if rect.maxY + padding > clip.bounds.maxY { offset.y = rect.maxY + padding - clip.bounds.height }
                // Keyboard jumps are immediate; native wheel scrolling retains its own animation.
                clip.scroll(to: offset); scroll.reflectScrolledClipView(clip)
            }
        }
    }

    private final class Table: NSTableView {
        private var pointerTracking: NSTrackingArea?
        private var pressed: ProjectPickerSelection?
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
            let value = c.value(for: row(at: convert(event.locationInWindow, from: nil)))
            c.owner.hover(value, NSEvent.mouseLocation)
        }
        override func mouseExited(with event: NSEvent) {
            (delegate as? Coordinator)?.owner.hover(nil, NSEvent.mouseLocation)
        }
        override func mouseDown(with event: NSEvent) {
            guard let c = delegate as? Coordinator else { return }
            pressed = c.value(for: row(at: convert(event.locationInWindow, from: nil)))
        }
        override func mouseUp(with event: NSEvent) {
            defer { pressed = nil }
            guard let c = delegate as? Coordinator, let pressed,
                  c.value(for: row(at: convert(event.locationInWindow, from: nil))) == pressed else { return }
            c.activate(pressed, toggle: event.modifierFlags.contains(.shift))
        }
    }

    @MainActor final class Coordinator: NSObject, NSTableViewDataSource, NSTableViewDelegate {
        var owner: ProjectSelectorRows
        weak var table: NSTableView?
        var revision = -1, scrollRequest = -1
        init(_ owner: ProjectSelectorRows) { self.owner = owner }
        private var projectOffset: Int { (owner.error == nil ? 0 : 1) + (owner.showsAll ? 1 : 0) }
        private var more: Bool { owner.hasMore && owner.error == nil }
        func row(for value: ProjectPickerSelection?) -> Int? {
            switch value {
            case .retry: return owner.error == nil ? nil : 0
            case .all: return owner.showsAll ? (owner.error == nil ? 0 : 1) : nil
            case .project(let id): return owner.indices[id].map { $0 + projectOffset }
            case .more: return more ? projectOffset + owner.projects.count : nil
            case nil: return nil
            }
        }
        func value(for row: Int) -> ProjectPickerSelection? {
            guard row >= 0 else { return nil }
            if owner.error != nil && row == 0 { return .retry }
            if owner.showsAll && row == (owner.error == nil ? 0 : 1) { return .all }
            let index = row - projectOffset
            if owner.projects.indices.contains(index) { return .project(owner.projects[index].id) }
            return more && index == owner.projects.count ? .more : nil
        }
        func numberOfRows(in tableView: NSTableView) -> Int { projectOffset + owner.projects.count + (more ? 1 : 0) }
        func tableView(_ tableView: NSTableView, shouldSelectRow row: Int) -> Bool { false }
        func tableView(_ tableView: NSTableView, rowViewForRow row: Int) -> NSTableRowView? { Row() }
        func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
            guard let value = value(for: row) else { return nil }
            let identifier = NSUserInterfaceItemIdentifier(value.isProject ? "project-picker-project" : "project-picker-action")
            let cell = (tableView.makeView(withIdentifier: identifier, owner: self) as? Cell) ?? Cell(project: value.isProject)
            cell.identifier = identifier; configure(cell, value: value)
            return cell
        }
        func refresh(_ row: Int) {
            guard let value = value(for: row), let cell = table?.view(atColumn: 0, row: row, makeIfNecessary: false) as? Cell else { return }
            configure(cell, value: value)
        }
        private func configure(_ cell: Cell, value: ProjectPickerSelection) {
            let project: Project?
            if case .project(let id) = value, let index = owner.indices[id], owner.projects.indices.contains(index) { project = owner.projects[index] }
            else { project = nil }
            let current: Bool
            switch value {
            case .project(let id): current = owner.selectedIDs.contains(id)
            case .all: current = owner.selectedIDs.isEmpty
            case .more, .retry: current = false
            }
            cell.configure(value, project: project, current: current, error: owner.error, enabled: enabled(value))
            cell.press = { [weak self] in self?.activate(value) ?? false }
        }
        private func enabled(_ value: ProjectPickerSelection) -> Bool {
            switch value {
            case .retry: return owner.error != nil && !owner.loading
            case .more: return more && owner.resultsCurrent && !owner.loading
            case .all, .project: return owner.resultsCurrent
            }
        }
        @discardableResult func activate(_ value: ProjectPickerSelection, toggle: Bool = false) -> Bool {
            guard row(for: value) != nil, enabled(value) else { return false }
            owner.choose(value, value.isProject && toggle); return true
        }
    }

    private final class Row: NSTableRowView {
        override func drawSelection(in dirtyRect: NSRect) {
            CodeColor.text.withAlphaComponent(0.09).setFill()
            NSBezierPath(roundedRect: bounds, xRadius: 4, yRadius: 4).fill()
        }
    }

    private final class Cell: NSTableCellView {
        private let title = Label(labelWithString: ""), trailing = Label(labelWithString: "")
        private let glyph: NSImageView
        private let badge = Badge()
        var press: (() -> Bool)?
        override var isFlipped: Bool { true }
        init(project: Bool) {
            glyph = project ? ProjectIconView() : NSImageView()
            super.init(frame: .zero)
            title.font = .systemFont(ofSize: 14); title.lineBreakMode = .byTruncatingTail; title.maximumNumberOfLines = 1
            trailing.font = .systemFont(ofSize: 12); trailing.alignment = .right
            glyph.imageScaling = .scaleProportionallyUpOrDown
            addSubview(glyph); addSubview(title); addSubview(trailing); addSubview(badge)
            textField = title; imageView = glyph
            setAccessibilityElement(true); setAccessibilityRole(.button)
            glyph.setAccessibilityElement(false); title.setAccessibilityElement(false); trailing.setAccessibilityElement(false)
        }
        required init?(coder: NSCoder) { fatalError() }
        func configure(_ value: ProjectPickerSelection, project: Project?, current: Bool, error: String?, enabled: Bool) {
            let destructive = value == .retry
            let color = destructive ? CodeColor.destructive : CodeColor.text
            title.textColor = color; trailing.textColor = color
            if !value.isProject { glyph.contentTintColor = destructive ? color : CodeColor.mutedText }
            switch value {
            case .project:
                if let project {
                    title.stringValue = project.title; (glyph as? ProjectIconView)?.configure(project)
                    toolTip = [project.title, project.environment, project.path].filter { !$0.isEmpty }.joined(separator: " · ")
                    setAccessibilityHelp([project.environment, project.path].filter { !$0.isEmpty }.joined(separator: " · "))
                }
            case .all: title.stringValue = "All projects"; glyph.image = CodeIcon.folder; toolTip = nil; setAccessibilityHelp(nil)
            case .more: title.stringValue = "More projects"; glyph.image = CodeIcon.more; toolTip = nil; setAccessibilityHelp(nil)
            case .retry: title.stringValue = "Couldn’t load projects"; glyph.image = CodeIcon.refresh; toolTip = error; setAccessibilityHelp(error)
            }
            trailing.stringValue = destructive ? "Retry" : ""; trailing.isHidden = !destructive
            badge.isHidden = !current
            alphaValue = enabled || value.isProject || value == .all ? 1 : 0.5
            setAccessibilityLabel(destructive ? "Couldn’t load projects. Retry" : title.stringValue)
            setAccessibilityIdentifier(destructive ? "project-selector-retry" : nil)
            setAccessibilityEnabled(enabled); setAccessibilitySelected(current)
            needsLayout = true
        }
        override func accessibilityPerformPress() -> Bool { press?() ?? false }
        override func layout() {
            super.layout()
            glyph.frame = NSRect(x: 8, y: 8, width: 16, height: 16)
            let trailingWidth: CGFloat = trailing.isHidden ? 0 : 36
            let titleHeight = title.alignmentRect(forFrame: NSRect(origin: .zero, size: title.intrinsicContentSize)).height
            title.frame = title.frame(forAlignmentRect: NSRect(x: 32, y: (bounds.height - titleHeight) / 2, width: max(0, bounds.width - 40 - trailingWidth), height: titleHeight))
            let trailingHeight = trailing.alignmentRect(forFrame: NSRect(origin: .zero, size: trailing.intrinsicContentSize)).height
            trailing.frame = trailing.frame(forAlignmentRect: NSRect(x: max(32, bounds.width - 44), y: (bounds.height - trailingHeight) / 2, width: 36, height: trailingHeight))
            badge.frame = NSRect(x: 14, y: 14, width: 16, height: 16)
        }
    }

    private final class Label: NSTextField {
        override func draw(_ dirtyRect: NSRect) {
            guard let context = NSGraphicsContext.current?.cgContext else { super.draw(dirtyRect); return }
            context.saveGState()
            // T3 uses antialiased text rather than macOS's heavier font smoothing.
            context.setShouldSmoothFonts(false)
            super.draw(dirtyRect)
            context.restoreGState()
        }
    }

    private final class Badge: NSView {
        override var isFlipped: Bool { true }
        override init(frame: NSRect) {
            super.init(frame: frame)
            setAccessibilityElement(false)
        }
        convenience init() { self.init(frame: .zero) }
        required init?(coder: NSCoder) { fatalError() }
        override func draw(_ dirtyRect: NSRect) {
            CodeColor.popover.setFill(); NSBezierPath(ovalIn: bounds).fill()
            CodeColor.pickerFocusRing.setFill(); NSBezierPath(ovalIn: bounds.insetBy(dx: 2, dy: 2)).fill()
            let scale: CGFloat = 8 / 24
            let check = NSBezierPath()
            check.move(to: NSPoint(x: 4 + 20 * scale, y: 4 + 6 * scale))
            check.line(to: NSPoint(x: 4 + 9 * scale, y: 4 + 17 * scale))
            check.line(to: NSPoint(x: 4 + 4 * scale, y: 4 + 12 * scale))
            check.lineWidth = 4 * scale; check.lineCapStyle = .round; check.lineJoinStyle = .round
            NSColor.white.setStroke(); check.stroke()
        }
        override func viewDidChangeEffectiveAppearance() { super.viewDidChangeEffectiveAppearance(); needsDisplay = true }
    }
}

private extension ProjectPickerSelection {
    var isProject: Bool { if case .project = self { return true }; return false }
}
