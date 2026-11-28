import SwiftUI
import AppKit
import CoreText

public struct ConversationView: View {
    @Bindable var model: ConversationModel
    let openSubagent: (String) -> Void
    @State private var editingGoal = false
    @State private var objective = ""
    @State private var choosingSubagent = false
    public init(model: ConversationModel, openSubagent: @escaping (String) -> Void) { self.model = model; self.openSubagent = openSubagent }
    public var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 12) {
                if let parent = model.thread?.parentId {
                    Button { openSubagent(parent) } label: { Image(nsImage: CodeIcon.parent).resizable().frame(width: 16, height: 16) }
                        .buttonStyle(.plain).help("Parent conversation").accessibilityLabel("Parent conversation")
                }
                Text(model.thread?.title ?? "Choose a conversation").font(.system(size: 14, weight: .semibold)).lineLimit(1)
                if let thread = model.thread { Text(thread.provider == "codex" ? "Codex" : "Claude").font(.system(size: 12)).foregroundStyle(.secondary) }
                Spacer()
                if model.loading { ProgressView().controlSize(.small) }
                if let thread = model.thread { Circle().fill(model.active ? .green : .secondary.opacity(0.5)).frame(width: 6, height: 6); Text(thread.status).font(.system(size: 12)).foregroundStyle(.secondary) }
            }.padding(.horizontal, 24).padding(.top, 17).padding(.bottom, 18)
            Divider().opacity(0.5)
            if model.thread == nil && !model.loading {
                ContentUnavailableView("Your conversations", systemImage: "bubble.left.and.bubble.right", description: Text("Choose a conversation from a project in the sidebar."))
            } else {
                HStack {
                    if model.hasOlder { Button("Earlier messages") { Task { await model.page(older: true) } }.disabled(model.loading) }
                    Spacer()
                    if model.hasNewer { Button("Later messages") { Task { await model.page(older: false) } }; Button("Latest") { if let id = model.thread?.id { Task { await model.open(id) } } } }
                }.buttonStyle(.plain).font(.system(size: 12)).foregroundStyle(.secondary).padding(.horizontal, 32).frame(height: model.hasOlder || model.hasNewer ? 34 : 10)
                TranscriptTable(model: model)
                VStack(spacing: 10) {
                    if !model.subagents.isEmpty {
                        HStack { ForEach(model.subagents) { child in
                            Button { openSubagent(child.id) } label: { HStack { Image(nsImage: CodeIcon.branch).resizable().frame(width: 16, height: 16).foregroundStyle(.teal); Text(child.title).lineLimit(1); Text(child.status).foregroundStyle(.secondary).font(.system(size: 12)) }.padding(8) }
                                .buttonStyle(.plain).background(.primary.opacity(0.025), in: RoundedRectangle(cornerRadius: 9))
                        }
                            if model.hasMoreSubagents {
                                Button("All subagents…") { choosingSubagent = true }.buttonStyle(.plain).font(.system(size: 12)).foregroundStyle(.secondary)
                                    .popover(isPresented: $choosingSubagent) {
                                        if let id = model.thread?.id {
                                            SubagentList(store: model.store, parentID: id) { child in choosingSubagent = false; openSubagent(child) }
                                                .id(id).frame(width: 440, height: 460)
                                        }
                                    }
                            }
                            Spacer(minLength: 0)
                        }
                    }
                    if let goal = model.thread?.goal {
                        HStack(spacing: 10) {
                            VStack(alignment: .leading, spacing: 4) {
                                HStack(spacing: 5) { Image(nsImage: CodeIcon.goal).resizable().frame(width: 12, height: 12); Text("Goal · \(goal.status)") }.font(.system(size: 11, weight: .medium)).foregroundStyle(.teal)
                                Text(goal.objective).font(.system(size: 14)).lineLimit(3)
                                if let used = goal.tokensUsed { Text("\(used.formatted()) tokens").font(.system(size: 12)).foregroundStyle(.secondary) }
                            }; Spacer()
                            if model.actions.goal != nil {
                                Button(goal.status == "active" ? "Pause" : "Resume") { Task { await model.setGoal(objective: goal.objective, status: goal.status == "active" ? "paused" : "active") } }
                                Button("Edit") { objective = goal.objective; editingGoal = true }
                            }
                        }.controlSize(.small).padding(12).background(.primary.opacity(0.025), in: RoundedRectangle(cornerRadius: 11))
                    } else if model.actions.goal != nil && model.thread != nil {
                        HStack { Button { objective = ""; editingGoal = true } label: { HStack(spacing: 5) { Image(nsImage: CodeIcon.goal).resizable().frame(width: 14, height: 14); Text("Set a goal") } }.buttonStyle(.plain).font(.system(size: 12)).foregroundStyle(.secondary); Spacer() }
                    }
                    if let error = model.error { Text(error).font(.system(size: 12)).foregroundStyle(.red).frame(maxWidth: .infinity, alignment: .leading).textSelection(.enabled) }
                    composer
                }.frame(maxWidth: 736).padding(.horizontal, 28).padding(.bottom, 16).frame(maxWidth: .infinity)
            }
        }.background(Color(nsColor: .windowBackgroundColor)).sheet(isPresented: $editingGoal) {
            VStack(alignment: .leading, spacing: 16) {
                Text("Conversation goal").font(.headline)
                TextField("What should the agent accomplish?", text: $objective, axis: .vertical).lineLimit(3...6).textFieldStyle(.roundedBorder)
                HStack { Button("Cancel") { editingGoal = false }; Spacer(); if model.thread?.goal != nil { Button("Complete goal") { let text = objective; editingGoal = false; Task { await model.setGoal(objective: text, status: "complete") } } }; Button("Start goal") { let text = objective; editingGoal = false; Task { await model.setGoal(objective: text, status: "active") } }.keyboardShortcut(.defaultAction).disabled(objective.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty) }
            }.padding(24).frame(width: 460)
        }.accessibilityIdentifier("conversation-window")
    }
    private var composer: some View {
        VStack(spacing: 8) {
            VStack(spacing: 0) {
                ComposerField(text: $model.draft, enabled: model.actions.send != nil && model.thread != nil && !model.loading) { Task { await model.send() } }
                    .frame(height: 78).padding(.horizontal, 13).padding(.top, 10)
                HStack(spacing: 10) {
                    Text(model.thread?.provider == "claude" ? "Claude" : "Codex").font(.system(size: 12)).foregroundStyle(.secondary)
                    Spacer()
                    if model.active && model.thread?.provider == "codex" {
                        Picker("Delivery", selection: $model.delivery) { Text("Send now").tag("steer"); Text("Queue next turn").tag("queue") }.labelsHidden().frame(width: 132).controlSize(.small)
                    } else if model.active { Text("Queue next turn").font(.system(size: 12)).foregroundStyle(.secondary) }
                    if model.active && model.actions.stop != nil { Button("Stop") { Task { await model.stop() } }.controlSize(.small) }
                    Button { Task { await model.send() } } label: { Image(nsImage: CodeIcon.send).resizable().frame(width: 16, height: 16).foregroundStyle(.background).frame(width: 29, height: 29).background(.primary, in: Circle()) }.buttonStyle(.plain).accessibilityLabel("Send message")
                        .disabled(model.actions.send == nil || model.draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || model.loading || model.pending.contains("send:\(model.thread?.id ?? "")"))
                }.padding(.horizontal, 14).padding(.bottom, 12)
            }.background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 16)).overlay(RoundedRectangle(cornerRadius: 16).strokeBorder(.primary.opacity(0.09)))
            Text(model.actions.send == nil ? "Read-only conversation · connect host actions to reply" : "Return to send · Shift + Return for a new line").font(.system(size: 11)).foregroundStyle(.secondary)
        }
    }
}

private struct ComposerField: NSViewRepresentable {
    @Binding var text: String
    let enabled: Bool
    let send: () -> Void
    func makeCoordinator() -> Coordinator { Coordinator(self) }
    func makeNSView(context: Context) -> NSScrollView {
        let scroll = NSScrollView(); scroll.drawsBackground = false; scroll.hasVerticalScroller = true
        let editor = Editor(); editor.drawsBackground = false; editor.isRichText = false; editor.font = .systemFont(ofSize: 14)
        editor.textContainerInset = NSSize(width: 0, height: 4); editor.textContainer?.lineFragmentPadding = 0
        editor.isHorizontallyResizable = false; editor.isVerticallyResizable = true; editor.autoresizingMask = [.width]
        editor.textContainer?.widthTracksTextView = true; editor.delegate = context.coordinator; editor.send = send
        editor.setAccessibilityLabel("Message"); editor.setAccessibilityIdentifier("message-composer")
        scroll.documentView = editor; return scroll
    }
    func updateNSView(_ scroll: NSScrollView, context: Context) {
        context.coordinator.owner = self
        guard let editor = scroll.documentView as? Editor else { return }
        if editor.string != text { editor.string = text; editor.needsDisplay = true }
        editor.isEditable = enabled; editor.send = send
    }
    final class Editor: NSTextView {
        var send: (() -> Void)?
        override func draw(_ dirtyRect: NSRect) {
            super.draw(dirtyRect)
            if string.isEmpty { NSAttributedString(string: "Ask anything…", attributes: [.font: NSFont.systemFont(ofSize: 14), .foregroundColor: NSColor.placeholderTextColor]).draw(at: NSPoint(x: 0, y: 4)) }
        }
        override func keyDown(with event: NSEvent) {
            if event.keyCode == 36 && !event.modifierFlags.contains(.shift) && !hasMarkedText() { if isEditable { send?() }; return }
            super.keyDown(with: event)
        }
    }
    final class Coordinator: NSObject, NSTextViewDelegate {
        var owner: ComposerField; init(_ owner: ComposerField) { self.owner = owner }
        func textDidChange(_ notification: Notification) { if let view = notification.object as? NSTextView { owner.text = view.string } }
    }
}

private struct TranscriptTable: NSViewRepresentable {
    let model: ConversationModel
    func makeCoordinator() -> Coordinator { Coordinator(self) }
    func makeNSView(context: Context) -> NSScrollView {
        let scroll = NSScrollView(); scroll.drawsBackground = false; scroll.hasVerticalScroller = true
        let table = NSTableView(); table.headerView = nil; table.backgroundColor = .clear; table.selectionHighlightStyle = .none
        table.intercellSpacing = NSSize(width: 0, height: 8); table.columnAutoresizingStyle = .lastColumnOnlyAutoresizingStyle
        let column = NSTableColumn(identifier: .init("transcript")); column.resizingMask = .autoresizingMask; table.addTableColumn(column)
        table.delegate = context.coordinator; table.dataSource = context.coordinator
        table.setAccessibilityIdentifier("conversation-transcript"); scroll.documentView = table
        context.coordinator.table = table; context.coordinator.scroll = scroll
        scroll.contentView.postsBoundsChangedNotifications = true
        NotificationCenter.default.addObserver(context.coordinator, selector: #selector(Coordinator.viewportChanged), name: NSView.boundsDidChangeNotification, object: scroll.contentView)
        return scroll
    }
    func updateNSView(_ scroll: NSScrollView, context: Context) {
        let c = context.coordinator; c.owner = self
        guard c.revision != model.revision, let table = c.table else { return }
        let applying = c.applying; c.applying = true; defer { c.applying = applying }
        let oldItems = c.items
        var position = c.position()
        position.bottom = model.scrollToLatest || (model.followsLatest && position.bottom)
        c.pendingPosition = position
        let switchedThread = c.threadID != model.thread?.id
        c.threadID = model.thread?.id; c.items = model.items; c.revision = model.revision
        let ids = Set(model.items.map(\.id))
        if switchedThread { c.cache.removeAll(); c.heights.removeAll(); c.expanded.removeAll() }
        else {
            c.cache = c.cache.filter { ids.contains($0.key) }; c.heights = c.heights.filter { ids.contains($0.key) }
            c.expanded.formIntersection(ids)
        }
        if !switchedThread && oldItems.map(\.id) == model.items.map(\.id) {
            let changed = IndexSet(model.items.indices.filter { oldItems[$0].text != model.items[$0].text || oldItems[$0].status != model.items[$0].status || oldItems[$0].kind != model.items[$0].kind || oldItems[$0].truncated != model.items[$0].truncated })
            for row in changed {
                c.heights.removeValue(forKey: model.items[row].id)
                if let cell = table.view(atColumn: 0, row: row, makeIfNecessary: false) as? MessageCell { c.configure(cell, row: row, in: table) }
            }
            if !changed.isEmpty {
                table.noteHeightOfRows(withIndexesChanged: changed)
            }
        } else { table.reloadData() }
        c.restore(position)
        if !c.heightUpdateScheduled { c.pendingPosition = nil }
    }
    @MainActor final class Coordinator: NSObject, NSTableViewDataSource, NSTableViewDelegate {
        var owner: TranscriptTable
        weak var table: NSTableView?; weak var scroll: NSScrollView?
        var items: [TranscriptItem] = [], revision = -1, expanded = Set<String>()
        var threadID: String?
        var cache: [String: (source: String, kind: String, attributed: NSAttributedString)] = [:]
        var heights: [String: (width: CGFloat, height: CGFloat, truncated: Bool)] = [:]
        var pendingHeights = Set<String>(), heightUpdateScheduled = false
        struct Position { var id: String?; var offset: CGFloat; var bottom: Bool }
        var pendingPosition: Position?
        var layoutWidth: CGFloat = 0
        var applying = false
        var lastViewport: NSRect?
        var detailWindow: NSWindow?
        init(_ owner: TranscriptTable) { self.owner = owner }
        deinit { NotificationCenter.default.removeObserver(self) }
        @objc func viewportChanged() {
            guard let scroll else { return }
            let bounds = scroll.contentView.bounds, previous = lastViewport
            lastViewport = bounds
            guard !applying, previous?.size == bounds.size, previous?.origin != bounds.origin,
                  revision == owner.model.revision, !owner.model.loading else { return }
            let position = position()
            owner.model.followsLatest = position.bottom && !owner.model.hasNewer
            if pendingPosition != nil { pendingPosition = position }
        }
        func numberOfRows(in tableView: NSTableView) -> Int { items.count }
        func text(_ item: TranscriptItem) -> NSAttributedString {
            if let cached = cache[item.id], cached.source == item.text, cached.kind == item.kind { return cached.attributed }
            let value: NSMutableAttributedString
            if item.kind == "assistant", let parsed = try? AttributedString(markdown: item.text, options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace)) {
                value = NSMutableAttributedString(attributedString: NSAttributedString(parsed))
            } else { value = NSMutableAttributedString(string: item.text) }
            let range = NSRange(location: 0, length: value.length)
            value.addAttributes([.font: item.kind == "tool" ? NSFont.monospacedSystemFont(ofSize: 12, weight: .regular) : NSFont.systemFont(ofSize: 14), .foregroundColor: NSColor.labelColor], range: range)
            let paragraph = NSMutableParagraphStyle(); paragraph.lineSpacing = 6
            value.addAttribute(.paragraphStyle, value: paragraph, range: range)
            cache[item.id] = (item.text, item.kind, value); return value
        }
        func collapsed(_ item: TranscriptItem) -> Bool { ["tool", "reasoning"].contains(item.kind) && !expanded.contains(item.id) }
        func width(_ table: NSTableView, for item: TranscriptItem) -> CGFloat {
            max(100, min(736, (table.tableColumns.first?.width ?? table.bounds.width) - 64) - (item.kind == "user" ? 40 : 0))
        }
        func cachedHeight(_ item: TranscriptItem, width: CGFloat) -> CGFloat? {
            guard let cached = heights[item.id], cached.width == width, cached.truncated == item.truncated,
                  let rendered = cache[item.id], rendered.source == item.text, rendered.kind == item.kind else { return nil }
            return cached.height
        }
        func tableView(_ tableView: NSTableView, heightOfRow row: Int) -> CGFloat {
            let item = items[row]; if collapsed(item) { return 48 }
            let width = width(tableView, for: item)
            if let height = cachedHeight(item, width: width) { return height }
            // Offscreen rows need only an estimate. Parse and typeset visible text below.
            return max(48, ceil(CGFloat(item.text.utf8.count) / max(1, width / 7)) * 23 + 30)
        }
        func measure(_ item: TranscriptItem, in table: NSTableView) {
            guard !collapsed(item) else { return }
            let width = width(table, for: item)
            guard cachedHeight(item, width: width) == nil else { return }
            if pendingPosition == nil { pendingPosition = position() }
            let framesetter = CTFramesetterCreateWithAttributedString(text(item))
            let size = CTFramesetterSuggestFrameSizeWithConstraints(framesetter, CFRange(location: 0, length: 0), nil, CGSize(width: width, height: .greatestFiniteMagnitude), nil)
            let height = max(40, ceil(size.height) + 30 + (item.truncated ? 22 : 0) + (["tool", "reasoning"].contains(item.kind) ? 28 : 0))
            heights[item.id] = (width, height, item.truncated)
            pendingHeights.insert(item.id)
            guard !heightUpdateScheduled else { return }
            heightUpdateScheduled = true
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.heightUpdateScheduled = false
                let rows = IndexSet(self.items.indices.filter { self.pendingHeights.contains(self.items[$0].id) })
                self.pendingHeights.removeAll(); self.reflow(rows)
            }
        }
        func reflow(_ rows: IndexSet) {
            guard let table, !rows.isEmpty else { pendingPosition = nil; return }
            let wasApplying = applying; applying = true; defer { applying = wasApplying }
            let position = pendingPosition ?? position()
            table.noteHeightOfRows(withIndexesChanged: rows)
            restore(position)
            if !heightUpdateScheduled { pendingPosition = nil }
        }
        func position() -> Position {
            guard let table, let scroll else { return Position(id: nil, offset: 0, bottom: true) }
            let row = firstVisibleRow()
            return Position(id: row.map { items[$0].id }, offset: row.map { scroll.contentView.bounds.minY - table.rect(ofRow: $0).minY } ?? 0,
                            bottom: scroll.contentView.bounds.maxY >= table.bounds.maxY - 60)
        }
        func restore(_ position: Position) {
            guard let table, let scroll else { return }
            let wasApplying = applying; applying = true; defer { applying = wasApplying }
            if position.bottom && !owner.model.hasNewer && table.numberOfRows > 0 { table.scrollRowToVisible(table.numberOfRows - 1) }
            else if let id = position.id, let row = items.firstIndex(where: { $0.id == id }) {
                scroll.contentView.scroll(to: NSPoint(x: 0, y: table.rect(ofRow: row).minY + position.offset))
                scroll.reflectScrolledClipView(scroll.contentView)
            }
        }
        func firstVisibleRow() -> Int? {
            guard let table, let scroll else { return nil }
            let visible = table.rows(in: scroll.contentView.bounds)
            guard visible.location < items.count else { return nil }
            // Ignore a preceding row when only its bottom padding remains visible.
            return (visible.location..<min(items.count, NSMaxRange(visible))).first {
                table.rect(ofRow: $0).maxY > scroll.contentView.bounds.minY + table.intercellSpacing.height + 15
            }
        }
        func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
            let id = NSUserInterfaceItemIdentifier("message")
            let cell = (tableView.makeView(withIdentifier: id, owner: self) as? MessageCell) ?? MessageCell()
            cell.identifier = id
            let item = items[row]
            let threadID = owner.model.thread?.id
            cell.showFull = { [weak self] in
                guard let self, let threadID else { return }
                Task {
                    do {
                        let result: FullItem = try await self.owner.model.store.call(["op": "item", "threadId": threadID, "itemId": item.id])
                        guard let full = result.item else { return }
                        self.detailWindow?.close()
                        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 760, height: 600), styleMask: [.titled, .closable, .resizable], backing: .buffered, defer: false)
                        window.title = full.truncated ? "Message — first 1,048,576 characters" : "Full message"
                        window.isReleasedWhenClosed = false
                        let scroll = NSScrollView(); scroll.hasVerticalScroller = true; scroll.autoresizingMask = [.width, .height]
                        let text = NSTextView(); text.isEditable = false; text.isSelectable = true; text.font = .monospacedSystemFont(ofSize: 12, weight: .regular)
                        text.string = full.text; text.textContainerInset = NSSize(width: 18, height: 18)
                        text.isVerticallyResizable = true; text.isHorizontallyResizable = false; text.autoresizingMask = [.width]; text.textContainer?.widthTracksTextView = true
                        scroll.documentView = text; window.contentView = scroll; window.center(); window.makeKeyAndOrderFront(nil); self.detailWindow = window
                    } catch { if self.owner.model.thread?.id == threadID { self.owner.model.error = error.localizedDescription } }
                }
            }
            cell.toggleDisclosure = { [weak self] in
                guard let self, self.threadID == threadID else { return }
                self.toggle(item.id)
            }
            configure(cell, row: row, in: tableView)
            return cell
        }
        func configure(_ cell: MessageCell, row: Int, in table: NSTableView) {
            let item = items[row]
            if !collapsed(item) { measure(item, in: table) }
            cell.configure(collapsed(item) ? nil : text(item), item: item, expanded: expanded.contains(item.id))
        }
        func tableView(_ tableView: NSTableView, shouldSelectRow row: Int) -> Bool { false }
        func tableViewColumnDidResize(_ notification: Notification) {
            guard let table, let column = table.tableColumns.first, layoutWidth != column.width else { return }
            layoutWidth = column.width
            reflow(IndexSet(integersIn: 0..<items.count))
            let visible = table.rows(in: table.visibleRect)
            if visible.location < items.count {
                for row in visible.location..<min(items.count, NSMaxRange(visible)) { measure(items[row], in: table) }
            }
        }
        func toggle(_ id: String) {
            guard let table, let row = items.firstIndex(where: { $0.id == id }) else { return }
            let wasApplying = applying; applying = true; defer { applying = wasApplying }
            var position = position(); position.bottom = false; pendingPosition = position
            if expanded.contains(id) { expanded.remove(id) } else { expanded.insert(id) }
            heights.removeValue(forKey: id)
            if let cell = table.view(atColumn: 0, row: row, makeIfNecessary: false) as? MessageCell { configure(cell, row: row, in: table) }
            table.noteHeightOfRows(withIndexesChanged: IndexSet(integer: row))
            restore(position)
            owner.model.followsLatest = self.position().bottom && !owner.model.hasNewer
            if !heightUpdateScheduled { pendingPosition = nil }
        }
    }
}

private final class MessageCell: NSTableCellView {
    let body = NSTextView(), bubble = NSView(), note = NSButton(title: "Show full message…", target: nil, action: nil)
    let disclosure = NSButton(title: "", target: nil, action: nil)
    var user = false
    var showFull: (() -> Void)?
    var toggleDisclosure: (() -> Void)?
    override init(frame: NSRect) {
        super.init(frame: frame); bubble.wantsLayer = true; bubble.layer?.cornerRadius = 13
        body.isEditable = false; body.isSelectable = true; body.drawsBackground = false
        body.textContainerInset = .zero; body.textContainer?.lineFragmentPadding = 0; body.isHorizontallyResizable = false
        note.font = .systemFont(ofSize: 10); note.isBordered = false; note.contentTintColor = .secondaryLabelColor
        note.target = self; note.action = #selector(openFull)
        disclosure.font = .systemFont(ofSize: 11); disclosure.isBordered = false; disclosure.alignment = .left
        disclosure.contentTintColor = .secondaryLabelColor; disclosure.target = self; disclosure.action = #selector(toggle)
        disclosure.setAccessibilityElement(true); disclosure.setAccessibilityRole(.disclosureTriangle)
        addSubview(bubble); addSubview(body); addSubview(note); addSubview(disclosure)
    }
    convenience init() { self.init(frame: .zero) }
    required init?(coder: NSCoder) { fatalError() }
    @objc private func openFull() { showFull?() }
    @objc private func toggle() { toggleDisclosure?() }
    func configure(_ text: NSAttributedString?, item: TranscriptItem, expanded: Bool) {
        user = item.kind == "user"; body.textStorage?.setAttributedString(text ?? NSAttributedString(string: ""))
        body.isHidden = text == nil; bubble.isHidden = !user; note.isHidden = text == nil || !item.truncated
        disclosure.isHidden = !["tool", "reasoning"].contains(item.kind)
        let label = item.kind == "reasoning" ? "Thinking" : "Tool activity"
        disclosure.title = "\(expanded ? "▾" : "▸") \(label)\(item.status.isEmpty ? "" : "  ·  \(item.status)")"
        disclosure.setAccessibilityIdentifier("disclosure-\(item.id)")
        disclosure.setAccessibilityLabel(label + (item.status.isEmpty ? "" : ", " + item.status))
        disclosure.setAccessibilityExpanded(expanded)
        disclosure.setAccessibilityHelp(expanded ? "Collapse \(label.lowercased())" : "Expand \(label.lowercased())")
        bubble.layer?.backgroundColor = NSColor.quaternaryLabelColor.withAlphaComponent(0.09).cgColor
        needsLayout = true
    }
    override func layout() {
        super.layout(); let width = max(100, min(736, bounds.width - 64)), inset: CGFloat = user ? 20 : 0
        let x = (bounds.width - width) / 2 + inset
        bubble.frame = NSRect(x: x - 12, y: 3, width: width - inset + 12, height: bounds.height - 6)
        body.frame = NSRect(x: x, y: note.isHidden ? 15 : 30, width: width - inset * 2, height: max(0, bounds.height - (note.isHidden ? 30 : 45) - (disclosure.isHidden ? 0 : 28)))
        body.textContainer?.containerSize = NSSize(width: body.bounds.width, height: .greatestFiniteMagnitude)
        note.frame = NSRect(x: x, y: 6, width: width, height: 17)
        disclosure.frame = NSRect(x: x, y: bounds.height - 32, width: width, height: 20)
    }
}
