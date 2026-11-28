import SwiftUI
import AppKit

public struct ConversationView: View {
    @Bindable var model: ConversationModel
    let openSubagent: (String) -> Void
    @State private var editingGoal = false
    @State private var objective = ""
    public init(model: ConversationModel, openSubagent: @escaping (String) -> Void) { self.model = model; self.openSubagent = openSubagent }
    public var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 12) {
                Text(model.thread?.title ?? "Choose a conversation").font(.system(size: 14, weight: .semibold)).lineLimit(1)
                if let thread = model.thread { Text(thread.provider == "codex" ? "Codex" : "Claude").font(.system(size: 11)).foregroundStyle(.secondary) }
                Spacer()
                if model.loading { ProgressView().controlSize(.small) }
                if let thread = model.thread { Circle().fill(model.active ? .green : .secondary.opacity(0.5)).frame(width: 6, height: 6); Text(thread.status).font(.system(size: 11)).foregroundStyle(.secondary) }
            }.padding(.horizontal, 24).padding(.top, 17).padding(.bottom, 18)
            Divider().opacity(0.5)
            if model.thread == nil && !model.loading {
                ContentUnavailableView("Your conversations", systemImage: "bubble.left.and.bubble.right", description: Text("Choose a conversation from a project in the sidebar."))
            } else {
                HStack {
                    if model.hasOlder { Button("Earlier messages") { Task { await model.page(older: true) } }.disabled(model.loading) }
                    Spacer()
                    if model.hasNewer { Button("Later messages") { Task { await model.page(older: false) } }; Button("Latest") { if let id = model.thread?.id { Task { await model.open(id) } } } }
                }.buttonStyle(.plain).font(.system(size: 11)).foregroundStyle(.secondary).padding(.horizontal, 32).frame(height: model.hasOlder || model.hasNewer ? 34 : 10)
                TranscriptTable(model: model)
                VStack(spacing: 10) {
                    if !model.subagents.isEmpty {
                        HStack { ForEach(model.subagents.prefix(4)) { child in
                            Button { openSubagent(child.id) } label: { HStack { Image(systemName: "arrow.triangle.branch").foregroundStyle(.teal); Text(child.title).lineLimit(1); Text(child.status).foregroundStyle(.secondary).font(.system(size: 10)) }.padding(8) }
                                .buttonStyle(.plain).background(.primary.opacity(0.025), in: RoundedRectangle(cornerRadius: 9))
                        }; Spacer(minLength: 0) }
                    }
                    if let goal = model.thread?.goal {
                        HStack(spacing: 10) {
                            VStack(alignment: .leading, spacing: 4) {
                                Text("◎ GOAL · \(goal.status.uppercased())").font(.system(size: 9, weight: .medium)).tracking(0.7).foregroundStyle(.teal)
                                Text(goal.objective).font(.system(size: 12)).lineLimit(3)
                                if let used = goal.tokensUsed { Text("\(used.formatted()) tokens").font(.system(size: 10)).foregroundStyle(.secondary) }
                            }; Spacer()
                            if model.actions.goal != nil {
                                Button(goal.status == "active" ? "Pause" : "Resume") { Task { await model.setGoal(objective: goal.objective, status: goal.status == "active" ? "paused" : "active") } }
                                Button("Edit") { objective = goal.objective; editingGoal = true }
                            }
                        }.controlSize(.small).padding(12).background(.primary.opacity(0.025), in: RoundedRectangle(cornerRadius: 11))
                    } else if model.actions.goal != nil && model.thread != nil {
                        HStack { Button("◎ Set a goal") { objective = ""; editingGoal = true }.buttonStyle(.plain).font(.system(size: 12)).foregroundStyle(.secondary); Spacer() }
                    }
                    if let error = model.error { Text(error).font(.system(size: 12)).foregroundStyle(.red).frame(maxWidth: .infinity, alignment: .leading).textSelection(.enabled) }
                    composer
                }.frame(maxWidth: 760).padding(.horizontal, 28).padding(.bottom, 16).frame(maxWidth: .infinity)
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
                    Text(model.thread?.provider == "claude" ? "Claude" : "Codex").font(.system(size: 11)).foregroundStyle(.secondary)
                    Spacer()
                    if model.active && model.thread?.provider == "codex" {
                        Picker("Delivery", selection: $model.delivery) { Text("Send now").tag("steer"); Text("Queue next turn").tag("queue") }.labelsHidden().frame(width: 132).controlSize(.small)
                    } else if model.active { Text("Queue next turn").font(.system(size: 11)).foregroundStyle(.secondary) }
                    if model.active && model.actions.stop != nil { Button("Stop") { Task { await model.stop() } }.controlSize(.small) }
                    Button { Task { await model.send() } } label: { Image(systemName: "arrow.up").font(.system(size: 14, weight: .semibold)).foregroundStyle(.background).frame(width: 29, height: 29).background(.primary, in: Circle()) }.buttonStyle(.plain).accessibilityLabel("Send message")
                        .disabled(model.actions.send == nil || model.draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || model.loading || model.pending.contains("send:\(model.thread?.id ?? "")"))
                }.padding(.horizontal, 14).padding(.bottom, 12)
            }.background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 16)).overlay(RoundedRectangle(cornerRadius: 16).strokeBorder(.primary.opacity(0.09)))
            Text(model.actions.send == nil ? "Read-only conversation · connect host actions to reply" : "Return to send · Shift + Return for a new line").font(.system(size: 9)).foregroundStyle(.secondary)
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
        let editor = Editor(); editor.drawsBackground = false; editor.isRichText = false; editor.font = .systemFont(ofSize: 13)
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
            if string.isEmpty { NSAttributedString(string: "Ask anything…", attributes: [.font: NSFont.systemFont(ofSize: 13), .foregroundColor: NSColor.placeholderTextColor]).draw(at: NSPoint(x: 0, y: 4)) }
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
        table.target = context.coordinator; table.action = #selector(Coordinator.clicked)
        table.setAccessibilityIdentifier("conversation-transcript"); scroll.documentView = table
        context.coordinator.table = table; context.coordinator.scroll = scroll
        return scroll
    }
    func updateNSView(_ scroll: NSScrollView, context: Context) {
        let c = context.coordinator; c.owner = self
        guard c.revision != model.revision, let table = c.table else { return }
        let visible = table.rows(in: scroll.contentView.bounds)
        let oldItems = c.items
        let anchor = visible.location < oldItems.count ? oldItems[visible.location].id : nil
        let offset = visible.location < oldItems.count ? scroll.contentView.bounds.minY - table.rect(ofRow: visible.location).minY : 0
        let atBottom = scroll.contentView.bounds.maxY >= table.bounds.maxY - 60
        c.items = model.items; c.revision = model.revision
        c.cache = c.cache.filter { key, _ in model.items.contains(where: { $0.id == key }) }
        if oldItems.map(\.id) == model.items.map(\.id) {
            let changed = IndexSet(model.items.indices.filter { oldItems[$0].text != model.items[$0].text || oldItems[$0].status != model.items[$0].status })
            if !changed.isEmpty {
                table.noteHeightOfRows(withIndexesChanged: changed)
                table.reloadData(forRowIndexes: changed, columnIndexes: IndexSet(integer: 0))
            }
        } else { table.reloadData() }
        if model.scrollToLatest || (atBottom && !model.hasNewer) {
            if table.numberOfRows > 0 { table.scrollRowToVisible(table.numberOfRows - 1) }
        } else if let anchor, let row = c.items.firstIndex(where: { $0.id == anchor }) {
            scroll.contentView.scroll(to: NSPoint(x: 0, y: table.rect(ofRow: row).minY + offset)); scroll.reflectScrolledClipView(scroll.contentView)
        }
    }
    @MainActor final class Coordinator: NSObject, NSTableViewDataSource, NSTableViewDelegate {
        var owner: TranscriptTable
        weak var table: NSTableView?; weak var scroll: NSScrollView?
        var items: [TranscriptItem] = [], revision = -1, expanded = Set<String>()
        var cache: [String: (String, NSAttributedString)] = [:]
        var detailWindow: NSWindow?
        init(_ owner: TranscriptTable) { self.owner = owner }
        func numberOfRows(in tableView: NSTableView) -> Int { items.count }
        func text(_ item: TranscriptItem) -> NSAttributedString {
            if let cached = cache[item.id], cached.0 == item.text { return cached.1 }
            let value: NSMutableAttributedString
            if item.kind == "assistant", let parsed = try? AttributedString(markdown: item.text, options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace)) {
                value = NSMutableAttributedString(attributedString: NSAttributedString(parsed))
            } else { value = NSMutableAttributedString(string: item.text) }
            let range = NSRange(location: 0, length: value.length)
            value.addAttributes([.font: item.kind == "tool" ? NSFont.monospacedSystemFont(ofSize: 12, weight: .regular) : NSFont.systemFont(ofSize: 13), .foregroundColor: NSColor.labelColor], range: range)
            let paragraph = NSMutableParagraphStyle(); paragraph.lineSpacing = 5
            value.addAttribute(.paragraphStyle, value: paragraph, range: range)
            cache[item.id] = (item.text, value); return value
        }
        func collapsed(_ item: TranscriptItem) -> Bool { ["tool", "reasoning"].contains(item.kind) && !expanded.contains(item.id) }
        func tableView(_ tableView: NSTableView, heightOfRow row: Int) -> CGFloat {
            let item = items[row]; if collapsed(item) { return 48 }
            let width = max(100, min(740, tableView.bounds.width - 64) - (item.kind == "user" ? 40 : 0))
            return max(40, ceil(text(item).boundingRect(with: NSSize(width: width, height: .greatestFiniteMagnitude), options: [.usesLineFragmentOrigin, .usesFontLeading]).height) + 30 + (item.truncated ? 22 : 0))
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
            if collapsed(item) {
                let label = "▸ \(item.kind == "reasoning" ? "Thinking" : "Tool activity")  ·  \(item.status)"
                cell.configure(NSAttributedString(string: label, attributes: [.font: NSFont.systemFont(ofSize: 11), .foregroundColor: NSColor.secondaryLabelColor]), user: false, truncated: false)
            } else { cell.configure(text(item), user: item.kind == "user", truncated: item.truncated) }
            return cell
        }
        func tableView(_ tableView: NSTableView, shouldSelectRow row: Int) -> Bool { false }
        func tableViewColumnDidResize(_ notification: Notification) {
            if let table { table.noteHeightOfRows(withIndexesChanged: IndexSet(integersIn: 0..<items.count)) }
        }
        @objc func clicked() {
            guard let table, table.clickedRow >= 0 else { return }
            let item = items[table.clickedRow]
            if ["tool", "reasoning"].contains(item.kind) {
                if expanded.contains(item.id) { expanded.remove(item.id) } else { expanded.insert(item.id) }
                table.noteHeightOfRows(withIndexesChanged: IndexSet(integer: table.clickedRow)); table.reloadData(forRowIndexes: IndexSet(integer: table.clickedRow), columnIndexes: IndexSet(integer: 0))
            }
        }
    }
}

private final class MessageCell: NSTableCellView {
    let body = NSTextView(), bubble = NSView(), note = NSButton(title: "Show full message…", target: nil, action: nil)
    var user = false
    var showFull: (() -> Void)?
    override init(frame: NSRect) {
        super.init(frame: frame); bubble.wantsLayer = true; bubble.layer?.cornerRadius = 13
        body.isEditable = false; body.isSelectable = true; body.drawsBackground = false
        body.textContainerInset = .zero; body.textContainer?.lineFragmentPadding = 0; body.isHorizontallyResizable = false
        note.font = .systemFont(ofSize: 10); note.isBordered = false; note.contentTintColor = .secondaryLabelColor
        note.target = self; note.action = #selector(openFull)
        addSubview(bubble); addSubview(body); addSubview(note)
    }
    convenience init() { self.init(frame: .zero) }
    required init?(coder: NSCoder) { fatalError() }
    @objc private func openFull() { showFull?() }
    func configure(_ text: NSAttributedString, user: Bool, truncated: Bool) {
        self.user = user; body.textStorage?.setAttributedString(text); bubble.isHidden = !user; note.isHidden = !truncated
        bubble.layer?.backgroundColor = NSColor.quaternaryLabelColor.withAlphaComponent(0.09).cgColor
        needsLayout = true
    }
    override func layout() {
        super.layout(); let width = max(100, min(740, bounds.width - 64)), inset: CGFloat = user ? 20 : 0
        let x = (bounds.width - width) / 2 + inset
        bubble.frame = NSRect(x: x - 12, y: 3, width: width - inset + 12, height: bounds.height - 6)
        body.frame = NSRect(x: x, y: note.isHidden ? 15 : 30, width: width - inset * 2, height: bounds.height - (note.isHidden ? 30 : 45))
        body.textContainer?.containerSize = NSSize(width: body.bounds.width, height: .greatestFiniteMagnitude)
        note.frame = NSRect(x: x, y: 6, width: width, height: 17)
    }
}
