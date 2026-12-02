import SwiftUI
import AppKit
import CoreText
import QuartzCore

public struct ConversationView: View {
    @Bindable var model: ConversationModel
    @Environment(\.colorScheme) private var colorScheme
    let openSubagent: (String) -> Void
    let newThreadInProject: ((String) -> Void)?
    @State private var editingGoal = false
    @State private var goalThreadID: String?
    @State private var objective = ""
    @State private var choosingSubagent = false
    @State private var selectedRequestID: String?
    @State private var alternateSend = false
    @State private var transcriptScroll = TranscriptTable.ScrollTarget()
    public init(model: ConversationModel, newThreadInProject: ((String) -> Void)? = nil, openSubagent: @escaping (String) -> Void) {
        self.model = model; self.openSubagent = openSubagent; self.newThreadInProject = newThreadInProject
    }
    public var body: some View {
        let goalIsEmpty = objective.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        let editingThreadID = goalThreadID
        return VStack(spacing: 0) {
            ConversationHeader(project: model.project, parentID: model.thread?.parentId, parentTitle: model.parentTitle,
                               title: model.thread?.title ?? "Choose a conversation", loading: model.loading,
                               openParent: openSubagent, newThread: newThreadInProject).frame(height: 52)
            if model.thread == nil && !model.loading {
                ContentUnavailableView("Your conversations", systemImage: "bubble.left.and.bubble.right", description: Text("Start a new conversation from a project, or press ⌘K to find past chats."))
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                HStack {
                    if model.hasOlder { Button("Earlier messages") { Task { await model.page(older: true) } }.disabled(model.loading) }
                    Spacer()
                    if model.hasNewer { Button("Later messages") { Task { await model.page(older: false) } }; Button("Latest") { if let id = model.thread?.id { Task { await model.open(id) } } } }
                }.buttonStyle(.plain).font(.system(size: 12)).foregroundStyle(.secondary).padding(.horizontal, 32).frame(height: model.hasOlder || model.hasNewer ? 34 : 10)
                TranscriptTable(model: model, scrollTarget: transcriptScroll)
                VStack(spacing: 8) {
                    if !model.subagents.isEmpty {
                        HStack { ForEach(model.subagents) { child in
                            Button { openSubagent(child.id) } label: { HStack(spacing: 5) { Image(nsImage: CodeIcon.branch).resizable().frame(width: 14, height: 14); Text(child.title).lineLimit(1) } }
                                .buttonStyle(.plain).font(.system(size: 12)).foregroundStyle(.secondary).help("\(child.title) · \(child.status)")
                        }.frame(height: 24)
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
                    if let thread = model.thread, let goal = thread.goal {
                        HStack(spacing: 8) {
                            Image(nsImage: CodeIcon.goal).resizable().frame(width: 14, height: 14).foregroundStyle(.secondary)
                            Text("Goal \(goal.status)").fixedSize()
                            if let used = goal.tokensUsed { Text("· \(used.formatted()) tokens").foregroundStyle(.secondary).fixedSize() }
                            Text(goal.objective).foregroundStyle(.secondary).lineLimit(1).layoutPriority(-1).help(goal.objective)
                            Spacer(minLength: 0)
                            if model.canSetGoal {
                                Button(goal.status == "active" ? "Pause" : "Resume") { changeGoal(goal.objective, status: goal.status == "active" ? "paused" : "active", threadID: thread.id) }
                                Button("Edit") { goalThreadID = thread.id; objective = goal.objective; editingGoal = true }
                            }
                        }.font(.system(size: 12)).buttonStyle(.plain).frame(height: 28).disabled(model.opening)
                    } else if model.canSetGoal, model.agentRequests.isEmpty, let thread = model.thread {
                        HStack { Button { goalThreadID = thread.id; objective = ""; editingGoal = true } label: { HStack(spacing: 5) { Image(nsImage: CodeIcon.goal).resizable().frame(width: 14, height: 14); Text("Set a goal") } }.buttonStyle(.plain).font(.system(size: 12)).foregroundStyle(.secondary); Spacer() }.disabled(model.opening)
                    }
                    if model.canResumeExecution {
                        HStack {
                            Text("Resume this session to continue. Earlier messages won’t be sent again.").font(.system(size: 12)).foregroundStyle(.secondary)
                            Spacer()
                            Button("Resume session") { Task { await model.resumeExecution() } }.disabled(model.pending.contains("resume:\(model.thread?.id ?? "")"))
                        }
                    }
                    if let request = model.agentRequests.first(where: { $0.id == selectedRequestID }) ?? model.agentRequests.first {
                        if model.agentRequests.count > 1 {
                            HStack {
                                Text("\(model.agentRequests.count) requests waiting").font(.system(size: 12)).foregroundStyle(.secondary)
                                Spacer()
                                Menu("Choose request") { ForEach(Array(model.agentRequests.enumerated()), id: \.element.id) { index, item in Button("\(index + 1). \(item.title)") { selectedRequestID = item.id } } }
                            }
                        }
                        AgentRequestView(request: request, model: model).id("\(model.thread?.id ?? ""):\(request.id)").fixedSize(horizontal: false, vertical: true).layoutPriority(1)
                    }
                    if let error = model.draftSaveError ?? model.error { Text(error).font(.system(size: 12)).foregroundStyle(.red).frame(maxWidth: .infinity, alignment: .leading).textSelection(.enabled) }
                    composer
                }.frame(maxWidth: 1464).padding(.horizontal, 24).padding(.bottom, 16).frame(maxWidth: .infinity)
            }
        }.frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top).foregroundStyle(Color(nsColor: CodeColor.text)).background(Color(nsColor: CodeColor.canvas)).sheet(isPresented: $editingGoal) {
            VStack(alignment: .leading, spacing: 16) {
                Text("Conversation goal").font(.headline)
                TextField("What should the agent accomplish?", text: $objective, axis: .vertical).lineLimit(3...6).textFieldStyle(.roundedBorder)
                HStack { Button("Cancel") { editingGoal = false }; Spacer(); if model.thread?.goal != nil { Button("Complete goal") { changeGoal(objective, status: "complete", threadID: editingThreadID); editingGoal = false } }; Button("Start goal") { changeGoal(objective, status: "active", threadID: editingThreadID); editingGoal = false }.keyboardShortcut(.defaultAction).disabled(goalIsEmpty) }
            }.padding(24).frame(width: 460)
        }.onChange(of: model.thread?.id) { _, _ in editingGoal = false }
            .onChange(of: model.opening) { _, opening in if opening { editingGoal = false } }
            .accessibilityElement(children: .contain).accessibilityIdentifier("conversation-window")
    }
    private func changeGoal(_ objective: String, status: String, threadID: String?) {
        Task {
            guard let threadID, !model.opening, model.thread?.id == threadID else { return }
            await model.setGoal(objective: objective, status: status)
        }
    }
    private var composer: some View {
        let hasDraft = !model.draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        let stopping = model.stopPhase == .pending
        let stopRequested = stopping || model.stopPhase == .timedOut
        let sending = model.pending.contains("send:\(model.thread?.id ?? "")")
        let showStop = (model.active || stopRequested) && !hasDraft && model.canStop && model.stopPhase != .landed
        let queue = model.active && (model.thread?.provider == "claude" || (alternateSend ? model.delivery != "queue" : model.delivery == "queue"))
        let actionLabel = showStop ? (stopping ? "Stopping" : "Stop generation") : (queue ? "Queue message" : model.active ? "Steer message" : "Send message")
        let actionDisabled = model.opening || (showStop ? stopping : !model.canSend || !hasDraft || sending || model.configuringModel)
        let performAction: (Bool) -> Void = { alternate in
            model.composerFocusRequest += 1
            Task { if showStop { await model.stop() } else { await model.send(alternate: alternate) } }
        }
        return VStack(spacing: 0) {
            ComposerField(text: $model.draft, threadID: model.thread?.id, enabled: model.canSend && model.thread != nil && !model.opening, focusRequest: model.composerFocusRequest, history: model.items, transcriptScroll: transcriptScroll, readPrompt: { threadID, itemID in
                do {
                    let result: FullItem = try await model.store.call(["op": "item", "threadId": threadID, "itemId": itemID])
                    guard !Task.isCancelled, model.thread?.id == threadID else { return nil }
                    guard let item = result.item else { throw CodeError(message: "This message is no longer available") }
                    guard !item.truncated else { throw CodeError(message: "This message is too long to recall in the composer") }
                    return item.text
                } catch { if !Task.isCancelled, model.thread?.id == threadID { model.error = error.localizedDescription }; return nil }
            }) { alternate in Task { await model.send(alternate: alternate) } }
                .fixedSize(horizontal: false, vertical: true).padding(.horizontal, 12).padding(.top, 12).padding(.bottom, 4)
            HStack(spacing: 8) {
                Spacer(minLength: 0)
                ModelControl(model: model)
                Button {
                    guard model.stopPhase != .landed else { return }
                    performAction(NSApp.currentEvent?.modifierFlags.intersection([.command, .control]).isEmpty == false)
                } label: {
                    Group {
                        if showStop { RoundedRectangle(cornerRadius: 1.5).fill(.white).frame(width: 8, height: 8) }
                        else if sending { ProgressView().controlSize(.small).tint(.secondary) }
                        else { Image(nsImage: model.active ? (queue ? CodeIcon.queue : CodeIcon.steer) : CodeIcon.send).resizable().frame(width: model.active ? 16 : 14, height: model.active ? 16 : 14) }
                    }
                }.buttonStyle(ComposerActionStyle(stopping: showStop))
                    .focusable(interactions: .edit)
                    .onKeyPress(keys: [.space, .return]) { event in guard !actionDisabled else { return .ignored }; performAction(!event.modifiers.intersection([.command, .control]).isEmpty); return .handled }
                    .accessibilityIdentifier("composer-primary-action")
                    .accessibilityLabel(actionLabel)
                    .help(showStop ? (stopping ? "Stopping…" : "Interrupt") : model.active && model.thread?.provider == "codex" ? "\(model.delivery == "queue" ? "Queue" : "Steer") (Return) · \(model.delivery == "queue" ? "Steer" : "Queue") (⌘Return or ⌘click)" : "\(actionLabel) (Return) · New line (Shift+Return)")
                    .disabled(actionDisabled)
                if stopRequested && !showStop {
                    Button {
                        model.composerFocusRequest += 1
                        Task { await model.stop() }
                    } label: { RoundedRectangle(cornerRadius: 1.5).fill(.white).frame(width: 8, height: 8) }
                        .buttonStyle(ComposerActionStyle(stopping: true))
                        .focusable(interactions: .edit)
                        .onKeyPress(keys: [.space, .return]) { _ in
                            guard !stopping, !model.opening, model.canStop else { return .ignored }
                            model.composerFocusRequest += 1; Task { await model.stop() }; return .handled
                        }
                        .accessibilityIdentifier("composer-stop-action")
                        .accessibilityLabel(stopping ? "Stopping" : "Stop generation")
                        .help(stopping ? "Stopping…" : "Interrupt")
                        .disabled(stopping || model.opening || model.actions.stop == nil)
                }
            }.frame(height: 32).padding(.horizontal, 8).padding(.bottom, 8)
        }.padding(1).background {
            RoundedRectangle(cornerRadius: 16)
                .fill(Color(nsColor: CodeColor.composer).shadow(.inner(color: colorScheme == .dark ? .white.opacity(0.03) : .clear, radius: 0.5, x: 0, y: 1)))
                .shadow(color: colorScheme == .light ? .black.opacity(0.05) : .clear, radius: 1, x: 0, y: 1)
                .allowsHitTesting(false)
        }
            .overlay(RoundedRectangle(cornerRadius: 16).strokeBorder(colorScheme == .dark ? .white.opacity(0.05) : .black.opacity(0.08)).allowsHitTesting(false))
            .background(ComposerModifiers(alternate: $alternateSend).allowsHitTesting(false))
            .accessibilityElement(children: .contain).accessibilityIdentifier("message-composer-surface")
    }
}

private struct ComposerModifiers: NSViewRepresentable {
    @Binding var alternate: Bool
    func makeNSView(context: Context) -> ModifierView { ModifierView() }
    func updateNSView(_ view: ModifierView, context: Context) { view.changed = { alternate = $0 } }
    static func dismantleNSView(_ view: ModifierView, coordinator: ()) { view.stop(); view.changed = nil }
    final class ModifierView: NSView {
        var changed: ((Bool) -> Void)?
        private var monitor: Any?
        override func hitTest(_ point: NSPoint) -> NSView? { nil }
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow(); stop()
            if let window {
                monitor = NSEvent.addLocalMonitorForEvents(matching: .flagsChanged) { [weak self] event in
                    guard let self, let window = self.window,
                          event.window === window || (event.window == nil && window.isKeyWindow) else { return event }
                    self.changed?(!event.modifierFlags.intersection([.command, .control]).isEmpty)
                    return event
                }
                NotificationCenter.default.addObserver(self, selector: #selector(refresh), name: NSWindow.didBecomeKeyNotification, object: window)
                NotificationCenter.default.addObserver(self, selector: #selector(refresh), name: NSWindow.didResignKeyNotification, object: window)
            }
            DispatchQueue.main.async { [weak self] in self?.refresh() }
        }
        @objc private func refresh() { changed?(window?.isKeyWindow == true && !NSEvent.modifierFlags.intersection([.command, .control]).isEmpty) }
        func stop() {
            if let monitor { NSEvent.removeMonitor(monitor); self.monitor = nil }
            NotificationCenter.default.removeObserver(self)
        }
        deinit { if let monitor { NSEvent.removeMonitor(monitor) } }
    }
}

private struct ComposerActionStyle: ButtonStyle {
    let stopping: Bool
    @Environment(\.isEnabled) private var enabled
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var hovering = false
    func makeBody(configuration: Configuration) -> some View {
        let color = Color(nsColor: stopping ? CodeColor.destructive : CodeColor.text)
        let background = stopping ? color.opacity(hovering && enabled ? 1 : 0.9) : color.opacity(enabled ? (hovering ? 0.9 : 1) : 0.12)
        configuration.label.frame(width: 32, height: 32)
            .foregroundStyle(stopping ? .white : enabled ? Color(nsColor: CodeColor.canvas) : Color(nsColor: CodeColor.mutedText))
            .background(Circle().fill(background.shadow(.inner(color: enabled || stopping ? (configuration.isPressed ? .black.opacity(0.08) : .white.opacity(0.16)) : .clear, radius: 0.5, x: 0, y: 1))))
            .shadow(color: (enabled || stopping) && !configuration.isPressed ? color.opacity(0.24) : .clear, radius: 1, x: 0, y: 1)
            .opacity(stopping && !enabled ? 0.64 : 1)
            .contentShape(Circle())
            .scaleEffect(hovering && enabled && !stopping && !reduceMotion ? 1.05 : 1)
            .animation(reduceMotion ? nil : .easeOut(duration: 0.15), value: hovering && enabled)
            .onHover { hovering = $0 }
    }
}

private struct ComposerField: NSViewRepresentable {
    @Binding var text: String
    let threadID: String?
    let enabled: Bool
    let focusRequest: Int
    let history: [TranscriptItem]
    let transcriptScroll: TranscriptTable.ScrollTarget
    let readPrompt: (String, String) async -> String?
    let send: (Bool) -> Void
    func makeCoordinator() -> Coordinator { Coordinator(self) }
    func makeNSView(context: Context) -> NSScrollView {
        let scroll = CodeScrollView(); scroll.drawsBackground = false; scroll.hasVerticalScroller = true; scroll.autohidesScrollers = true; scroll.scrollerStyle = .overlay
        scroll.verticalScroller = CodeScroller()
        scroll.automaticallyAdjustsContentInsets = false
        scroll.contentInsets = NSEdgeInsets(top: 4, left: 4, bottom: 4, right: 4)
        scroll.scrollerInsets = NSEdgeInsets(top: -3, left: 0, bottom: -3, right: 0)
        let editor = Editor(); editor.drawsBackground = false; editor.isRichText = false; editor.isEditable = enabled; editor.font = .systemFont(ofSize: 14)
        editor.insertionPointColor = CodeColor.text
        editor.allowsUndo = true
        editor.isAutomaticQuoteSubstitutionEnabled = false; editor.isAutomaticDashSubstitutionEnabled = false
        let paragraph = NSMutableParagraphStyle(); paragraph.minimumLineHeight = 22.75; paragraph.maximumLineHeight = 22.75
        paragraph.tabStops = []; paragraph.defaultTabInterval = ComposerMarkdown.plainTabInterval
        editor.defaultParagraphStyle = paragraph
        // Split the extra line leading above/below the glyphs, as in T3's CSS line box.
        editor.typingAttributes = [.font: NSFont.systemFont(ofSize: 14), .paragraphStyle: paragraph, .foregroundColor: CodeColor.text, .baselineOffset: 3]
        editor.markdown.attach(to: editor)
        editor.markdown.changeCodeLanguage = { [weak editor] location, info in editor?.changeCodeLanguage(at: location, to: info) }
        editor.markdown.changeTaskCheck = { [weak editor] location, checked in editor?.changeTaskCheck(at: location, checked: checked) }
        editor.textContainerInset = .zero; editor.textContainer?.lineFragmentPadding = 0
        // sizeThatFits owns width; clip-view autoresizing can reenter text layout during measurement.
        editor.isHorizontallyResizable = false; editor.isVerticallyResizable = true
        editor.layoutManager?.allowsNonContiguousLayout = true
        editor.textContainer?.widthTracksTextView = true; editor.delegate = context.coordinator; editor.send = send; editor.transcriptScroll = transcriptScroll
        editor.setAccessibilityLabel("Message"); editor.setAccessibilityIdentifier("message-composer")
        transcriptScroll.composer = editor
        scroll.documentView = editor
        // NSTextView can move its origin while configuring itself before attachment.
        editor.setFrameOrigin(.zero); return scroll
    }
    func updateNSView(_ scroll: NSScrollView, context: Context) {
        context.coordinator.owner = self
        guard let editor = scroll.documentView as? Editor else { return }
        let changedThread = editor.threadID != threadID
        if changedThread {
            editor.markdown.resetCodeHeaders()
            editor.transcriptScroll?.coordinator?.cancelPageScroll()
            editor.endRecall()
            editor.threadID = threadID; editor.pendingFocus = false; editor.undoManager?.removeAllActions()
            scroll.contentView.scroll(to: NSPoint(x: -scroll.contentInsets.left, y: -scroll.contentInsets.top))
        }
        // Compare exact source without normalizing AppKit's bridged text on every update.
        if changedThread || !(editor.string as NSString).isEqual(to: text) { editor.endRecall(); editor.undoManager?.removeAllActions(); editor.string = text; editor.needsDisplay = true }
        if changedThread {
            let selection = NSRange(location: editor.textStorage?.length ?? 0, length: 0), id = threadID
            editor.setSelectedRange(selection)
            // Reveal a restored draft after layout, without moving focus away from sidebar search.
            DispatchQueue.main.async { [weak editor] in
                guard let editor, editor.threadID == id, editor.selectedRange() == selection else { return }
                editor.enclosingScrollView?.layoutSubtreeIfNeeded()
                editor.scrollRangeToVisible(selection)
            }
        }
        editor.history = history; editor.readPrompt = readPrompt
        if !enabled { editor.endRecall() }
        if editor.isEditable != enabled { editor.isEditable = enabled; editor.needsLayout = true }
        editor.send = send; editor.transcriptScroll = transcriptScroll
        editor.placeholder = enabled ? "Ask anything…" : "Read-only conversation"
        if editor.focusRequest != focusRequest {
            editor.focusRequest = focusRequest
            editor.pendingFocus = enabled
        }
        editor.focusWhenReady()
    }
    func sizeThatFits(_ proposal: ProposedViewSize, nsView scroll: NSScrollView, context: Context) -> NSSize? {
        guard let width = proposal.width, let editor = scroll.documentView as? Editor, let container = editor.textContainer, let layout = editor.layoutManager else { return nil }
        let textWidth = max(0, width - scroll.contentInsets.left - scroll.contentInsets.right)
        editor.setFrameSize(NSSize(width: textWidth, height: max(45.5, editor.frame.height)))
        container.containerSize = NSSize(width: textWidth, height: .greatestFiniteMagnitude)
        layout.ensureLayout(forBoundingRect: NSRect(x: 0, y: 0, width: textWidth, height: 200), in: container)
        let height = layout.usedRect(for: container).height + editor.textContainerInset.height * 2
        return NSSize(width: width, height: min(200, max(45.5, height)) + scroll.contentInsets.top + scroll.contentInsets.bottom)
    }
    final class Editor: NSTextView {
        let markdown = ComposerMarkdown()
        private let inputUndo = UndoManager()
        private struct SelectedList {
            let range: NSRange
            let previousCode: ComposerCodeBlock.Block
        }
        private var selectedList: SelectedList?
        private var preservingViewport = false
        override var string: String {
            get { super.string }
            set { selectedList = nil; markdown.codeHighlighting?.reset(); markdown.typedClosingLine = nil; markdown.resetInputState(); markdown.resetCodeHeaders(); markdown.resetListCheckboxes(); super.string = newValue; markdown.finishEditing() }
        }
        override func didChangeText() {
            selectedList = nil
            markdown.finishEditing()
            super.didChangeText()
        }
        private var interpretingTyping = false
        private var movingToLineStart = false
        private static let selectionDelimiters = ["(": ")", "[": "]", "{": "}", "'": "'", "\"": "\"", "“": "”", "`": "`", "<": ">", "«": "»", "*": "*", "_": "_"]
        override var undoManager: UndoManager? { inputUndo }
        @objc func undo(_ sender: Any?) {
            if isEditable, !hasMarkedText(), inputUndo.canUndo { inputUndo.undo() }
        }
        @objc func redo(_ sender: Any?) {
            if isEditable, !hasMarkedText(), inputUndo.canRedo { inputUndo.redo() }
        }
        override func validateMenuItem(_ item: NSMenuItem) -> Bool {
            if item.action == #selector(undo(_:)) { return isEditable && !hasMarkedText() && inputUndo.canUndo }
            if item.action == #selector(redo(_:)) { return isEditable && !hasMarkedText() && inputUndo.canRedo }
            return super.validateMenuItem(item)
        }
        var threadID: String?
        var history: [TranscriptItem] = []
        var readPrompt: ((String, String) async -> String?)?
        private var recalled: (id: String, text: String)?
        private var recallTask: Task<Void, Never>?
        var focusRequest = 0
        var pendingFocus = false
        private var initialFocus = true
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            markdown.observeCodeViewport()
            if window == nil { markdown.resetCodeHeaders(); markdown.resetListCheckboxes(); markdown.codeHighlighting?.reset() }
            else { needsLayout = true }
            focusWhenReady()
        }
        override func layout() {
            super.layout()
            markdown.updateCodeHeaders()
            markdown.updateListCheckboxes()
        }
        override func viewDidChangeEffectiveAppearance() {
            super.viewDidChangeEffectiveAppearance()
            markdown.codeHighlighting?.appearanceChanged()
        }
        func focusWhenReady() {
            guard isEditable, let window, pendingFocus || initialFocus else { return }
            let request = focusRequest
            DispatchQueue.main.async { [weak self, weak window] in
                guard let self, let window, self.window === window, self.isEditable,
                      self.focusRequest == request, window.attachedSheet == nil, self.pendingFocus || self.initialFocus else { return }
                let explicit = self.pendingFocus
                self.initialFocus = false; self.pendingFocus = false
                if explicit || window.firstResponder == nil || window.firstResponder === window || window.firstResponder === window.contentView {
                    window.makeFirstResponder(self)
                }
            }
        }
        var placeholder = "Ask anything…" { didSet { if oldValue != placeholder { needsDisplay = true } } }
        var send: ((Bool) -> Void)?
        var transcriptScroll: TranscriptTable.ScrollTarget?
        override func resignFirstResponder() -> Bool {
            let resigned = super.resignFirstResponder()
            if resigned { transcriptScroll?.coordinator?.releasePageKey() }
            return resigned
        }
        override func flagsChanged(with event: NSEvent) {
            if !event.modifierFlags.intersection([.command, .control, .option, .shift]).isEmpty { transcriptScroll?.coordinator?.releasePageKey() }
            super.flagsChanged(with: event)
        }
        override func keyUp(with event: NSEvent) {
            if [116, 121].contains(event.keyCode) { transcriptScroll?.coordinator?.releasePageKey(up: event.keyCode == 116); return }
            super.keyUp(with: event)
        }
        override func draw(_ dirtyRect: NSRect) {
            let context = NSGraphicsContext.current?.cgContext
            context?.saveGState(); context?.setShouldSmoothFonts(false)
            defer { context?.restoreGState() }
            super.draw(dirtyRect)
            if string.isEmpty {
                var attributes = typingAttributes; attributes[.foregroundColor] = CodeColor.mutedText
                NSAttributedString(string: placeholder, attributes: attributes).draw(in: NSRect(origin: textContainerOrigin, size: NSSize(width: textContainer?.containerSize.width ?? bounds.width, height: 22.75)))
            }
        }
        override func keyDown(with event: NSEvent) {
            let flags = event.modifierFlags
            movingToLineStart = event.keyCode == 115 || (event.keyCode == 123 && flags.contains(.command))
            defer { movingToLineStart = false }
            if [51, 117].contains(event.keyCode), flags.intersection([.command, .control, .option, .shift]).isEmpty,
               isEditable, !hasMarkedText(), replaceSelectedList(with: "") { return }
            if event.keyCode == 51, flags.intersection([.command, .control, .option, .shift]).isEmpty,
               isEditable, !hasMarkedText(), selectedRange().length == 0,
               let line = markdown.typedHeadingLine,
               let heading = markdown.headings(intersecting: selectedRange()).first,
               heading.prefix.location == line, heading.body.length == 0, selectedRange().location == heading.body.location {
                breakUndoCoalescing(); setHeadingLiteral(at: line, true); breakUndoCoalescing()
                return
            }
            if event.keyCode == 51, flags.intersection([.command, .control, .option, .shift]).isEmpty,
               isEditable, !hasMarkedText(), let undo = markdown.undoListInputRule(selectedRange()) {
                breakUndoCoalescing()
                if let edit = undo.edit { replaceText(in: edit.range, with: edit.text, selection: edit.selection, inputState: undo.input) }
                else { setInputState(undo.input) }
                breakUndoCoalescing(); return
            }
            markdown.typedHeadingLine = nil
            markdown.cancelListInputRule()
            if !flags.intersection([.command, .control, .option, .shift]).isEmpty { transcriptScroll?.coordinator?.releasePageKey() }
            if [116, 121].contains(event.keyCode) {
                if flags.intersection([.command, .control, .option, .shift]).isEmpty,
                   !hasMarkedText(), let scroll = enclosingScrollView, let coordinator = transcriptScroll?.coordinator {
                    let up = event.keyCode == 116, visible = scroll.documentVisibleRect
                    if up ? visible.minY <= bounds.minY + 1 : visible.maxY >= bounds.maxY - 1 {
                        coordinator.pageScroll(up: up)
                        return
                    }
                }
                transcriptScroll?.coordinator?.releasePageKey()
            }
            if [115, 119].contains(event.keyCode), flags.intersection([.command, .control, .option]).isEmpty, !hasMarkedText() {
                // T3 uses the browser's Mac line-boundary behavior, which matches NSTextView.
                if event.keyCode == 115 {
                    if flags.contains(.shift) { moveToBeginningOfLineAndModifySelection(nil) }
                    else { moveToBeginningOfLine(nil) }
                } else {
                    if flags.contains(.shift) { moveToEndOfLineAndModifySelection(nil) }
                    else { moveToEndOfLine(nil) }
                }
                return
            }
            if [51, 117, 125, 126].contains(event.keyCode), flags.intersection([.command, .control, .option, .shift]).isEmpty,
               isEditable, !hasMarkedText(), selectedRange().length == 0,
               let block = markdown.blocks(intersecting: selectedRange()).first(where: { selectedRange().location >= $0.body.location && selectedRange().location <= NSMaxRange($0.body) }) {
                let following = block.closing.map { NSMaxRange($0) + 1 }
                let next = following.flatMap { location in markdown.blocks(intersecting: NSRange(location: location, length: 0)).first { $0.opening.location == location } }
                let content = event.keyCode == 117 && selectedRange().location == NSMaxRange(block.body) && next == nil ? following.flatMap { markdown.followingCodeContent(at: $0) } : nil
                if let edit = ComposerCodeBlock.boundary(string as NSString, block: block, selection: selectedRange(), keyCode: event.keyCode, nextBlock: next, following: content) {
                    if edit.range.length > 0 || !edit.text.isEmpty {
                        breakUndoCoalescing()
                        replaceText(in: edit.range, with: edit.text, selection: edit.selection)
                        breakUndoCoalescing()
                    } else if selectedRange() != edit.selection {
                        setSelectedRange(edit.selection); scrollRangeToVisible(edit.selection)
                        if content?.list == edit.selection {
                            selectedList = SelectedList(range: edit.selection, previousCode: block)
                        }
                    }
                    return
                }
            }
            if [125, 126].contains(event.keyCode), flags.intersection([.command, .control, .option, .shift]).isEmpty,
               !hasMarkedText(), recall(backward: event.keyCode == 126) { return }
            if event.keyCode == 123, flags.intersection([.command, .control, .option, .shift]).isEmpty, !hasMarkedText(), selectedRange().length == 0,
               let prefix = markdown.sourcePrefix(at: selectedRange().location), selectedRange().location == NSMaxRange(prefix) {
                if prefix.location > 0 { setSelectedRange(NSRange(location: prefix.location - 1, length: 0)); scrollRangeToVisible(selectedRange()) }
                return
            }
            if [51, 117].contains(event.keyCode), flags.intersection([.command, .control, .option, .shift]).isEmpty,
               isEditable, !hasMarkedText(), let edit = markdown.headingBoundary(string as NSString, selection: selectedRange(), keyCode: event.keyCode) {
                if edit.range.length > 0 || !edit.text.isEmpty {
                    breakUndoCoalescing(); replaceText(in: edit.range, with: edit.text, selection: edit.selection); breakUndoCoalescing()
                }
                return
            }
            if [51, 117].contains(event.keyCode), flags.intersection([.command, .control, .option, .shift]).isEmpty,
               isEditable, !hasMarkedText(), let edit = ComposerList.boundary(string as NSString, selection: selectedRange(), presentation: markdown.lists, backward: event.keyCode == 51,
                   excluding: markdown.blocks(intersecting: NSRange(location: max(0, selectedRange().location - 1), length: 3)).map(\.range),
                   literalLines: markdown.inputState.literalLines.union(markdown.inputState.literalLists.keys)) {
                if edit.range.length > 0 || !edit.replacement.isEmpty {
                    breakUndoCoalescing(); replaceText(in: edit.range, with: edit.replacement, selection: NSRange(location: edit.cursor, length: 0)); breakUndoCoalescing()
                }
                return
            }
            let codeTab = event.keyCode == 48 && flags.intersection([.command, .control]).isEmpty
            let codeNewline = [36, 76].contains(event.keyCode) && flags.intersection([.command, .control]).isEmpty
            if (codeTab || codeNewline), isEditable, !hasMarkedText(),
               let edit = codeTab ? ComposerCodeBlock.indent(string as NSString, selection: selectedRange(), outdent: flags.contains(.shift)) : ComposerCodeBlock.newline(string as NSString, selection: selectedRange()) {
                if edit.range.length > 0 || !edit.text.isEmpty {
                    breakUndoCoalescing()
                    replaceText(in: edit.range, with: edit.text, selection: edit.selection)
                    breakUndoCoalescing()
                } else if selectedRange() != edit.selection { setSelectedRange(edit.selection) }
                return
            }
            let tab = event.keyCode == 48 && flags.intersection([.command, .option, .control]).isEmpty
            let newline = [36, 76].contains(event.keyCode) && flags.intersection([.command, .control]).isEmpty && !flags.intersection([.shift, .option]).isEmpty
            if newline, isEditable, !hasMarkedText(), let edit = markdown.headingNewline(string as NSString, selection: selectedRange()) {
                let prefixLength = markdown.headings(intersecting: selectedRange()).first?.prefix.length
                breakUndoCoalescing(); replaceText(in: edit.range, with: edit.text, selection: edit.selection); breakUndoCoalescing()
                if edit.text == "\n" {
                    typingAttributes = [.font: NSFont.systemFont(ofSize: 14), .paragraphStyle: defaultParagraphStyle ?? NSParagraphStyle.default, .foregroundColor: CodeColor.text, .baselineOffset: 3]
                } else if let prefixLength {
                    markdown.preserveHeadingPrefix(NSRange(location: edit.selection.location - prefixLength, length: prefixLength))
                    setSelectedRange(edit.selection)
                }
                return
            }
            if tab || newline, !hasMarkedText() {
                let edit = isEditable ? (tab ? ComposerList.edit(string as NSString, selection: selectedRange(), outdent: flags.contains(.shift)) : ComposerList.newline(string as NSString, selection: selectedRange())) : nil
                if let edit {
                    breakUndoCoalescing()
                    replaceText(in: edit.range, with: edit.replacement, selection: NSRange(location: edit.cursor, length: 0), inputState: ComposerMarkdown.InputState())
                    if newline, markdown.sourcePrefix(at: edit.cursor) == nil {
                        typingAttributes = [.font: NSFont.systemFont(ofSize: 14), .paragraphStyle: defaultParagraphStyle ?? NSParagraphStyle.default, .foregroundColor: CodeColor.text, .baselineOffset: 3]
                    }
                    breakUndoCoalescing()
                    return
                }
                if tab {
                    if flags.contains(.shift) { window?.selectPreviousKeyView(self) }
                    else { window?.selectNextKeyView(self) }
                    return
                }
            }
            if submit(event) { return }
            interpretingTyping = flags.intersection([.command, .control]).isEmpty && !hasMarkedText()
            defer { interpretingTyping = false }
            super.keyDown(with: event)
        }
        override func insertText(_ insertString: Any, replacementRange: NSRange) {
            let selected = selectedRange()
            let replaced = replacementRange.location == NSNotFound ? selected : replacementRange
            if isEditable, !hasMarkedText(), replaced == selected,
               let text = (insertString as? String) ?? (insertString as? NSAttributedString)?.string,
               replaceSelectedList(with: text) { return }
            if interpretingTyping, isEditable, !hasMarkedText(),
               let text = (insertString as? String) ?? (insertString as? NSAttributedString)?.string,
               let edit = markdown.prepareListInput(string as NSString, selection: replaced, text: text) {
                interpretingTyping = false
                breakUndoCoalescing(); replaceText(in: edit.range, with: edit.text, selection: edit.selection); breakUndoCoalescing()
                interpretingTyping = true; markdown.finishListInput(); return
            }
            markdown.typedHeadingLine = nil
            let typedHeading = interpretingTyping && isEditable && !hasMarkedText()
                ? ((insertString as? String) ?? (insertString as? NSAttributedString)?.string).flatMap { markdown.prepareHeadingInput(string as NSString, selection: replaced, text: $0) }
                : nil
            if interpretingTyping, isEditable, !hasMarkedText(), replaced.length == 0, replaced.location == (string as NSString).length,
               let text = (insertString as? String) ?? (insertString as? NSAttributedString)?.string,
               text == "`" || text == "~", let block = markdown.blocks(intersecting: replaced).last, block.closing == nil {
                let source = string as NSString
                let newline = source.range(of: "\n", options: .backwards, range: NSRange(location: block.body.location, length: replaced.location - block.body.location))
                let start = newline.location == NSNotFound ? block.body.location : NSMaxRange(newline)
                let line = (source.substring(with: NSRange(location: start, length: replaced.location - start)) + text) as NSString
                if ComposerCodeBlock.closes(line, line: NSRange(location: 0, length: line.length), fence: block.fence) { markdown.typedClosingLine = start }
            }
            if isEditable, !hasMarkedText(), markdown.emptyClosedBlock(at: replaced),
               let text = (insertString as? String) ?? (insertString as? NSAttributedString)?.string, !text.isEmpty {
                // A closed empty block can have no physical body line. Keep its closing fence
                // on a separate line while inserting exactly what the user typed into the body.
                super.insertText(text + "\n", replacementRange: replaced)
                setSelectedRange(NSRange(location: replaced.location + text.utf16.count, length: 0))
                markdown.updateSelection(selectedRange(), composing: false)
                return
            }
            if interpretingTyping, isEditable, !hasMarkedText(), selected.length > 0,
               replacementRange.location == NSNotFound || replacementRange == selected,
               let text = (insertString as? String) ?? (insertString as? NSAttributedString)?.string,
               let closing = Self.selectionDelimiters[text] {
                let content = (string as NSString).substring(with: selected)
                breakUndoCoalescing()
                replaceText(in: selected, with: text + content + closing,
                            selection: NSRange(location: selected.location + text.utf16.count, length: selected.length))
                breakUndoCoalescing()
                return
            }
            var previousTypingAttributes: [NSAttributedString.Key: Any]?
            if !hasMarkedText(), let storage = textStorage, storage.length > 0,
               (markdown.headings(intersecting: replaced).contains { replaced.location >= $0.body.location && NSMaxRange(replaced) <= NSMaxRange($0.body) }
                || markdown.listItems(intersecting: replaced).contains { replaced.location >= $0.prefix.location && NSMaxRange(replaced) <= NSMaxRange($0.body) }) {
                // NSTextView otherwise inserts the plain 14pt paragraph style, then restyles and
                // lays out the entire heading again. Use its existing native attributes once.
                previousTypingAttributes = typingAttributes
                typingAttributes = storage.attributes(at: min(replaced.location, storage.length - 1), effectiveRange: nil)
            }
            super.insertText(insertString, replacementRange: replacementRange)
            if let previousTypingAttributes { typingAttributes = previousTypingAttributes }
            markdown.typedHeadingLine = typedHeading
            if interpretingTyping { markdown.finishListInput() }
            markdown.updateSelection(selectedRange(), composing: hasMarkedText())
        }
        private var selectingWithMouse = false
        override func mouseDown(with event: NSEvent) {
            markdown.typedHeadingLine = nil
            markdown.cancelListInputRule()
            // Keep glyph positions stable while AppKit tracks the pointer, then reveal the
            // selected source. Revealing on mouse-down would move text before mouse-up.
            selectingWithMouse = true
            defer {
                selectingWithMouse = false
                markdown.updateSelection(selectedRange(), composing: hasMarkedText())
            }
            super.mouseDown(with: event)
        }
        override func setSelectedRanges(_ ranges: [NSValue], affinity: NSSelectionAffinity, stillSelecting: Bool) {
            let previous = selectedRange()
            let adjusted = hasMarkedText() || inputUndo.isUndoing || inputUndo.isRedoing ? ranges : ranges.map { NSValue(range: markdown.caret($0.rangeValue, previous: previous, lineStart: movingToLineStart)) }
            super.setSelectedRanges(adjusted, affinity: affinity, stillSelecting: stillSelecting)
            if selectedList?.range != selectedRange() { selectedList = nil }
            if !selectingWithMouse { markdown.updateSelection(selectedRange(), composing: hasMarkedText()) }
        }
        override func setMarkedText(_ string: Any, selectedRange: NSRange, replacementRange: NSRange) {
            selectedList = nil
            let replaced = replacementRange.location == NSNotFound ? self.selectedRange() : replacementRange
            if !hasMarkedText() { markdown.beginListComposition(replaced) }
            if isEditable, !hasMarkedText(), markdown.emptyClosedBlock(at: replaced),
               let text = (string as? String) ?? (string as? NSAttributedString)?.string, !text.isEmpty {
                super.insertText("\n", replacementRange: replaced)
                setSelectedRange(replaced)
            }
            markdown.updateSelection(self.selectedRange(), composing: true)
            super.setMarkedText(string, selectedRange: selectedRange, replacementRange: replacementRange)
            markdown.updateSelection(self.selectedRange(), composing: true)
            markdown.finishEditing()
        }
        override func unmarkText() {
            super.unmarkText()
            markdown.finishListComposition()
            markdown.updateSelection(selectedRange(), composing: false)
            markdown.finishEditing()
        }
        override func writeSelection(to pasteboard: NSPasteboard, type: NSPasteboard.PasteboardType) -> Bool {
            if type == .string || type.rawValue == "NSStringPboardType", selectedRange().length > 0 {
                return pasteboard.setString(markdown.copy(string as NSString, selection: selectedRange()), forType: type)
            }
            return super.writeSelection(to: pasteboard, type: type)
        }
        override func readSelection(from pasteboard: NSPasteboard, type: NSPasteboard.PasteboardType) -> Bool {
            // AppKit still dispatches plain-text paste through the legacy type.
            guard type == .string || type.rawValue == "NSStringPboardType",
                  let text = pasteboard.string(forType: type), text.utf8.contains(13) else {
                return super.readSelection(from: pasteboard, type: type)
            }
            guard isEditable else { return false }
            insertClipboardText(text)
            return true
        }
        func insertClipboardText(_ text: String) {
            let normalized = text.utf8.contains(13) ? text.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n") : text
            // Native paste commits composition and moves the caret after it.
            if hasMarkedText() { unmarkText() }
            breakUndoCoalescing()
            insertText(normalized, replacementRange: selectedRange())
            breakUndoCoalescing()
        }
        func endRecall() { recalled = nil; recallTask?.cancel(); recallTask = nil }
        private func recall(backward: Bool) -> Bool {
            guard isEditable, let threadID, selectedRange().length == 0,
                  (recalled?.text == string || string.isEmpty), onVisualEdge(start: backward) else { return false }
            if recallTask != nil { return true }
            // The transcript window is bounded; navigation never scans the saved history.
            var prompts: [(item: TranscriptItem, text: String)] = []
            for item in history where item.kind == "user" {
                let text = item.text.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !text.isEmpty || item.truncated else { continue }
                if let last = prompts.last, !last.item.truncated, !item.truncated, last.text == text { prompts[prompts.count - 1] = (item, text) }
                else { prompts.append((item, text)) }
            }
            let current = recalled.flatMap { recalled in prompts.firstIndex { $0.item.id == recalled.id } ?? prompts.lastIndex { !$0.item.truncated && $0.text == recalled.text } }
            if current == nil && !string.isEmpty { return false }
            if !backward && current == nil { return false }
            let index = (current ?? prompts.count) + (backward ? -1 : 1)
            guard index >= 0 else { return false }
            guard index < prompts.count else { replacePrompt("", id: nil); return true }
            let item = prompts[index].item
            if !item.truncated {
                // Full-text cleanup can expose a duplicate across an excerpt or blank prompt.
                if prompts[index].text == recalled?.text {
                    recalled = (item.id, string)
                    return recall(backward: backward)
                }
                replacePrompt(prompts[index].text, id: item.id); return true
            }
            guard let readPrompt else { return false }
            let previousText = string, previousSelection = selectedRange()
            recallTask = Task { [weak self] in
                let prompt = await readPrompt(threadID, item.id)?.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !Task.isCancelled, let self else { return }
                self.recallTask = nil
                guard let prompt, self.threadID == threadID, self.isEditable, !self.hasMarkedText(),
                      self.string == previousText, self.selectedRange() == previousSelection else { return }
                if prompt.isEmpty || prompt == self.recalled?.text {
                    self.recalled = (item.id, self.string)
                    _ = self.recall(backward: backward)
                    return
                }
                self.replacePrompt(prompt, id: item.id)
            }
            return true
        }
        private func onVisualEdge(start: Bool) -> Bool {
            let count = (string as NSString).length, cursor = selectedRange().location
            if count == 0 { return true }
            if cursor == count && string.last?.isNewline == true { return !start }
            guard let layout = layoutManager else { return false }
            var range = NSRange()
            let lineStart = (string as NSString).lineRange(for: NSRange(location: cursor, length: 0)).location
            let character = selectionAffinity == .upstream && cursor > lineStart ? cursor - 1 : min(cursor, count - 1)
            let glyph = layout.glyphIndexForCharacter(at: character)
            _ = layout.lineFragmentRect(forGlyphAt: glyph, effectiveRange: &range)
            let characters = layout.characterRange(forGlyphRange: range, actualGlyphRange: nil)
            return start ? characters.location == 0 : NSMaxRange(characters) == count && string.last?.isNewline != true
        }
        private func replacePrompt(_ text: String, id: String?) {
            breakUndoCoalescing()
            insertText(text, replacementRange: NSRange(location: 0, length: (string as NSString).length))
            setSelectedRange(NSRange(location: (text as NSString).length, length: 0)); scrollRangeToVisible(selectedRange())
            breakUndoCoalescing()
            recalled = id.map { ($0, text) }
        }
        override func performKeyEquivalent(with event: NSEvent) -> Bool {
            if window?.firstResponder === self, event.window === window {
                let modifiers = event.modifierFlags.intersection([.command, .shift, .option, .control])
                let mark: ComposerMarkdown.Mark?
                switch (event.charactersIgnoringModifiers?.lowercased(), modifiers) {
                case ("b", .command): mark = .bold
                case ("i", .command): mark = .italic
                case ("e", .command): mark = .code
                case ("s", [.command, .shift]): mark = .strike
                default: mark = nil
                }
                if let mark {
                    guard isEditable, !hasMarkedText(), !ComposerCodeBlock.containsSelection(string as NSString, selection: selectedRange()) else { return true }
                    if !event.isARepeat, let edit = markdown.toggle(mark, in: string as NSString, selection: selectedRange()) {
                        breakUndoCoalescing()
                        replaceText(in: edit.range, with: edit.text, selection: edit.selection)
                        breakUndoCoalescing()
                    }
                    return true
                }
                if modifiers.contains(.command), submit(event) { return true }
            }
            return super.performKeyEquivalent(with: event)
        }
        private func replaceSelectedList(with text: String) -> Bool {
            guard let selectedList, selectedRange() == selectedList.range else { return false }
            let source = string as NSString
            var next = NSMaxRange(selectedList.range)
            let following: (start: Int, contentStart: Int)?
            if next < source.length {
                next += 1
                if let separator = markdown.listSeparator(at: next) { next = NSMaxRange(separator) }
                let code = markdown.blocks(intersecting: NSRange(location: next, length: 0)).first { $0.opening.location == next }
                following = (next, code?.body.location ?? markdown.followingCodeContent(at: next)?.contentStart ?? next)
            } else { following = nil }
            let edit = ComposerCodeBlock.replaceList(selection: selectedList.range, with: text, previous: selectedList.previousCode, following: following)
            breakUndoCoalescing(); replaceText(in: edit.range, with: edit.text, selection: edit.selection); breakUndoCoalescing()
            return true
        }
        override func scrollRangeToVisible(_ range: NSRange) {
            if !preservingViewport { super.scrollRangeToVisible(range) }
        }
        private func replaceText(in range: NSRange, with text: String, selection: NSRange, inputState: ComposerMarkdown.InputState? = nil, revealSelection: Bool = true, listSelection: SelectedList? = nil) {
            // NSTextView's range replacement undo selects the prefix instead of restoring the caret.
            let previousSelection = selectedRange(), previousText = (string as NSString).substring(with: range)
            let previousInputState = markdown.inputBeforeTyping ?? markdown.inputState
            let previousList = selectedList
            let inserted = NSRange(location: range.location, length: text.utf16.count)
            inputUndo.registerUndo(withTarget: self) { editor in
                editor.replaceText(in: inserted, with: previousText, selection: previousSelection, inputState: previousInputState, revealSelection: revealSelection, listSelection: previousList)
            }
            selectedList = nil
            let clip = revealSelection ? nil : enclosingScrollView?.contentView
            let origin = clip?.bounds.origin
            let wasPreservingViewport = preservingViewport
            preservingViewport = preservingViewport || !revealSelection
            defer {
                preservingViewport = wasPreservingViewport
                if let clip, let origin { clip.scroll(to: origin) }
            }
            inputUndo.disableUndoRegistration()
            insertText(text, replacementRange: range)
            inputUndo.enableUndoRegistration()
            if let inputState { markdown.applyInputState(inputState) }
            setSelectedRange(selection)
            selectedList = listSelection
            if revealSelection { scrollRangeToVisible(selection) }
        }
        private func setInputState(_ input: ComposerMarkdown.InputState) {
            let previous = markdown.inputState
            inputUndo.registerUndo(withTarget: self) { editor in editor.setInputState(previous) }
            markdown.applyInputState(input)
        }
        private func setHeadingLiteral(at line: Int, _ literal: Bool) {
            inputUndo.registerUndo(withTarget: self) { editor in editor.setHeadingLiteral(at: line, !literal) }
            markdown.setHeadingLiteral(at: line, literal)
        }
        func changeCodeLanguage(at location: Int, to info: String) {
            guard isEditable, !hasMarkedText(), let block = markdown.blocks(intersecting: NSRange(location: location, length: 0)).first(where: { $0.opening.location == location }) else { return }
            let range = NSRange(location: location + block.fence.utf16.count, length: block.opening.length - block.fence.utf16.count)
            guard (string as NSString).substring(with: range) != info else { return }
            let caret = NSMaxRange(block.body) + info.utf16.count - range.length
            breakUndoCoalescing()
            replaceText(in: range, with: info, selection: NSRange(location: caret, length: 0))
            breakUndoCoalescing()
            window?.makeFirstResponder(self)
        }
        func changeTaskCheck(at location: Int, checked: Bool) {
            guard isEditable, !hasMarkedText(), location < (string as NSString).length,
                  markdown.listItems(intersecting: NSRange(location: location, length: 0)).contains(where: { $0.checked != nil && NSMaxRange($0.marker) - 2 == location }) else { return }
            let selection = selectedRange()
            breakUndoCoalescing(); replaceText(in: NSRange(location: location, length: 1), with: checked ? "x" : " ", selection: selection, revealSelection: false); breakUndoCoalescing()
            if window?.firstResponder !== self { _ = window?.makeFirstResponder(self) }
        }
        private func submit(_ event: NSEvent) -> Bool {
            guard [36, 76].contains(event.keyCode), event.modifierFlags.intersection([.shift, .option]).isEmpty, !hasMarkedText() else { return false }
            if isEditable, !event.isARepeat { send?(event.modifierFlags.intersection([.command, .control]) == .command) }
            return true
        }
    }
    final class Coordinator: NSObject, NSTextViewDelegate {
        var owner: ComposerField; init(_ owner: ComposerField) { self.owner = owner }
        func textDidChange(_ notification: Notification) {
            if let view = notification.object as? Editor {
                view.endRecall()
                var text = view.string
                // Avoid repeated bridged-string comparisons during SwiftUI updates.
                text.makeContiguousUTF8()
                owner.text = text
            }
        }
    }
}

private struct TranscriptTable: NSViewRepresentable {
    let model: ConversationModel
    let scrollTarget: ScrollTarget
    @MainActor final class ScrollTarget {
        weak var coordinator: Coordinator?
        weak var composer: ComposerField.Editor?
    }
    final class Table: NSTableView {
        override func keyDown(with event: NSEvent) {
            if !typeInComposer(event, from: self) { super.keyDown(with: event) }
        }
        private func composer(from source: NSView) -> ComposerField.Editor? {
            guard let coordinator = delegate as? Coordinator, !coordinator.owner.model.opening,
                  coordinator.owner.model.canSend,
                  let editor = coordinator.owner.scrollTarget.composer, editor.isEditable,
                  let threadID = editor.threadID, threadID == coordinator.threadID, threadID == coordinator.owner.model.thread?.id,
                  let window, editor.window === window, source.window === window,
                  window.firstResponder === source, window.attachedSheet == nil,
                  window.childWindows?.contains(where: { $0.isVisible }) != true,
                  !editor.hasMarkedText(), (source as? NSTextView)?.hasMarkedText() != true else { return nil }
            return editor
        }
        func typeInComposer(_ event: NSEvent, from source: NSView) -> Bool {
            guard let window, event.window === window, let editor = composer(from: source),
                  event.modifierFlags.intersection([.command, .control, .option]).isEmpty,
                  let text = event.characters, text.utf16.count == 1, let scalar = text.unicodeScalars.first,
                  !CharacterSet.controlCharacters.contains(scalar), !(0xF700...0xF8FF).contains(scalar.value),
                  let storage = editor.textStorage, window.makeFirstResponder(editor) else { return false }
            editor.breakUndoCoalescing()
            editor.setSelectedRange(NSRange(location: storage.length, length: 0))
            editor.keyDown(with: event)
            return true
        }
        func canPaste(from source: NSView) -> Bool {
            let clipboard = NSPasteboard.general
            return composer(from: source) != nil && clipboard.availableType(from: [.string]) != nil
                && !clipboard.canReadObject(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true])
                && !clipboard.canReadObject(forClasses: [NSImage.self, NSFilePromiseReceiver.self], options: nil)
        }
        func pasteInComposer(from source: NSView) {
            guard canPaste(from: source), let text = NSPasteboard.general.string(forType: .string), !text.isEmpty,
                  let editor = composer(from: source), let storage = editor.textStorage,
                  window?.makeFirstResponder(editor) == true else { return }
            editor.setSelectedRange(NSRange(location: storage.length, length: 0))
            editor.insertClipboardText(text)
        }
        @objc func paste(_ sender: Any?) { pasteInComposer(from: self) }
        override func validateUserInterfaceItem(_ item: NSValidatedUserInterfaceItem) -> Bool {
            if item.action == #selector(paste(_:)) { return canPaste(from: self) }
            return super.validateUserInterfaceItem(item)
        }
    }
    @MainActor final class ScrollView: WheelScrollView {
        weak var coordinator: Coordinator?
        override func scrollWheel(with event: NSEvent) {
            coordinator?.cancelPageScroll()
            super.scrollWheel(with: event)
        }
        override func viewWillMove(toWindow newWindow: NSWindow?) {
            if window !== newWindow { coordinator?.cancelPageScroll() }
            super.viewWillMove(toWindow: newWindow)
        }
    }
    func makeCoordinator() -> Coordinator { Coordinator(self) }
    func makeNSView(context: Context) -> NSScrollView {
        let scroll = ScrollView(); scroll.drawsBackground = false; scroll.hasVerticalScroller = true; scroll.autohidesScrollers = true; scroll.scrollerStyle = .overlay
        let table = Table(); table.headerView = nil; table.backgroundColor = .clear; table.selectionHighlightStyle = .none
        table.intercellSpacing = NSSize(width: 0, height: 8); table.columnAutoresizingStyle = .lastColumnOnlyAutoresizingStyle
        let column = NSTableColumn(identifier: .init("transcript")); column.resizingMask = .autoresizingMask; table.addTableColumn(column)
        table.delegate = context.coordinator; table.dataSource = context.coordinator
        table.setAccessibilityIdentifier("conversation-transcript"); scroll.documentView = table
        context.coordinator.table = table; context.coordinator.scroll = scroll
        scroll.coordinator = context.coordinator
        scrollTarget.coordinator = context.coordinator
        scroll.contentView.postsBoundsChangedNotifications = true
        scroll.contentView.postsFrameChangedNotifications = true
        NotificationCenter.default.addObserver(context.coordinator, selector: #selector(Coordinator.viewportChanged), name: NSView.boundsDidChangeNotification, object: scroll.contentView)
        NotificationCenter.default.addObserver(context.coordinator, selector: #selector(Coordinator.viewportResized), name: NSView.frameDidChangeNotification, object: scroll.contentView)
        NotificationCenter.default.addObserver(context.coordinator, selector: #selector(Coordinator.userScrolled), name: NSScrollView.didLiveScrollNotification, object: scroll)
        NotificationCenter.default.addObserver(context.coordinator, selector: #selector(Coordinator.windowResignedKey), name: NSWindow.didResignKeyNotification, object: nil)
        return scroll
    }
    static func dismantleNSView(_ scroll: NSScrollView, coordinator: Coordinator) { coordinator.cancelPageScroll(); coordinator.scroll?.cancelWheelScroll() }
    func updateNSView(_ scroll: NSScrollView, context: Context) {
        let c = context.coordinator; c.owner = self
        if model.opening { c.cancelPageScroll(); c.scroll?.cancelWheelScroll() }
        guard c.revision != model.revision, let table = c.table else { return }
        let applying = c.applying; c.applying = true; defer { c.applying = applying }
        let oldItems = c.items
        let reveal = model.messageReveal.flatMap { $0.token == c.consumedMessageReveal ? nil : $0 }
        if reveal != nil { c.cancelPageScroll(); c.scroll?.cancelWheelScroll() }
        var position = reveal.map { Coordinator.Position(id: $0.itemID, offset: 0, bottom: false) } ?? c.position()
        if reveal == nil { position.bottom = model.scrollToLatest || (model.followsLatest && position.bottom) }
        c.pendingPosition = position; c.restoringViewport = true
        let switchedThread = c.threadID != model.thread?.id
        if switchedThread { c.cancelPageScroll(); c.scroll?.cancelWheelScroll() }
        c.threadID = model.thread?.id; c.revision = model.revision
        let ids = Set(model.items.map(\.id))
        if switchedThread { c.cache.removeAll(); c.heights.removeAll(); c.expanded.removeAll() }
        else {
            c.cache = c.cache.filter { ids.contains($0.key) }; c.heights = c.heights.filter { ids.contains($0.key) }
            c.expanded = c.expanded.filter { ids.contains($0) || $0.hasPrefix("work-") }
        }
        c.rebuildWork(revealing: reveal?.itemID)
        if !switchedThread && oldItems.map(\.id) == c.items.map(\.id) {
            let changed = IndexSet(c.items.indices.filter { oldItems[$0] != c.items[$0] })
            for row in changed {
                c.heights.removeValue(forKey: c.items[row].id)
                if let cell = table.view(atColumn: 0, row: row, makeIfNecessary: false) as? MessageCell { c.configure(cell, row: row, in: table) }
            }
            if !changed.isEmpty {
                table.noteHeightOfRows(withIndexesChanged: changed)
            }
        } else { table.reloadData() }
        c.restore(position)
        if let reveal { c.consumedMessageReveal = reveal.token }
        if !c.heightUpdateScheduled { c.pendingPosition = nil; c.restoringViewport = false }
    }
    @MainActor final class Coordinator: NSObject, NSTableViewDataSource, NSTableViewDelegate {
        var owner: TranscriptTable
        weak var table: NSTableView?; weak var scroll: ScrollView?
        var items: [TranscriptItem] = [], revision = -1, expanded = Set<String>()
        var workGroups: [String: [TranscriptItem]] = [:]
        func rebuildWork(revealing id: String? = nil) {
            let working = ["running", "starting", "queued", "waiting"].contains(owner.model.thread?.status ?? "")
            var work = TranscriptWork(items: owner.model.items, turns: owner.model.workTurns, working: working, hasNewer: owner.model.hasNewer, expanded: expanded)
            if let id {
                // Reveal can cross both the completed-turn and consecutive-tool disclosures.
                for _ in 0..<2 {
                    for (group, members) in work.groups where members.contains(where: { $0.id == id }) { expanded.insert(group) }
                    work = TranscriptWork(items: owner.model.items, turns: owner.model.workTurns, working: working, hasNewer: owner.model.hasNewer, expanded: expanded)
                }
                expanded.insert(id)
            }
            items = work.items; workGroups = work.groups
            let retained = Set(owner.model.items.map(\.id)).union(work.groups.keys)
            expanded.formIntersection(retained)
        }
        var threadID: String?
        var consumedMessageReveal: UUID?
        var cache: [String: (source: String, kind: String, input: String?, status: String, attributed: NSAttributedString, naturalWidth: CGFloat?)] = [:]
        var heights: [String: (width: CGFloat, height: CGFloat, truncated: Bool)] = [:]
        var pendingHeights = Set<String>(), heightUpdateScheduled = false
        struct Position { var id: String?; var offset: CGFloat; var bottom: Bool }
        var pendingPosition: Position?
        var layoutWidth: CGFloat = 0
        var applying = false
        var restoringViewport = false
        var lastViewport: NSRect?
        var detailWindow: NSWindow?
        struct PageMotion {
            let up: Bool, started: CFTimeInterval, distance: CGFloat
            var keyHeld = true, progress: CGFloat = 0
            var lastFrame: CFTimeInterval
        }
        var pageMotion: PageMotion?
        var pageDisplayLink: CADisplayLink?
        init(_ owner: TranscriptTable) { self.owner = owner }
        deinit { NotificationCenter.default.removeObserver(self) }
        @objc func viewportResized() {
            guard revision == owner.model.revision else { return }
            restoringViewport = true
            if pendingPosition == nil {
                var anchor = position()
                anchor.bottom = owner.model.followsLatest && !owner.model.hasNewer
                pendingPosition = anchor
            }
            scheduleReflow()
        }
        @objc func windowResignedKey(_ notification: Notification) {
            if notification.object as? NSWindow === scroll?.window { cancelPageScroll(); scroll?.cancelWheelScroll() }
        }
        @objc func userScrolled(_ notification: Notification? = nil) {
            if notification != nil { cancelPageScroll() }
            guard !applying, revision == owner.model.revision, !owner.model.loading else { return }
            let position = position()
            owner.model.followsLatest = position.bottom && !owner.model.hasNewer
            if pendingPosition != nil { pendingPosition = position }
            restoringViewport = pendingPosition != nil
        }
        func pageScroll(up: Bool) {
            guard let table, let scroll, revision == owner.model.revision, !owner.model.loading else { return }
            let viewport = scroll.contentView.bounds
            let distance = max(0, viewport.height - 36)
            guard distance > 0, up ? viewport.minY > 1 : viewport.maxY < table.bounds.maxY - 1 else { return }
            if let motion = pageMotion, motion.keyHeld, motion.up == up { return }
            cancelPageScroll()
            let now = CACurrentMediaTime()
            pageMotion = PageMotion(up: up, started: now, distance: distance, lastFrame: now)
            // Release follow before the first small animation frame, including pending resize restoration.
            owner.model.followsLatest = false
            if pendingPosition != nil { pendingPosition?.bottom = false }
            if NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
                pageMotion?.progress = 1
                movePage(by: up ? -distance : distance)
            }
            let link = scroll.displayLink(target: self, selector: #selector(pageFrame))
            pageDisplayLink = link; link.add(to: .main, forMode: .common)
        }
        func releasePageKey(up: Bool? = nil) {
            guard var motion = pageMotion, up == nil || up == motion.up else { return }
            motion.keyHeld = false; pageMotion = motion
            if motion.progress >= 1 || CACurrentMediaTime() - motion.started >= 0.15 { cancelPageScroll() }
        }
        func cancelPageScroll() {
            pageDisplayLink?.invalidate(); pageDisplayLink = nil; pageMotion = nil
        }
        @objc func pageFrame(_ link: CADisplayLink) {
            guard var motion = pageMotion, scroll?.window != nil, threadID == owner.model.thread?.id, !owner.model.loading else { cancelPageScroll(); return }
            guard revision == owner.model.revision else { return }
            let now = link.timestamp, elapsed = max(0, now - motion.started)
            let progress = Self.pageEase(min(1, elapsed / 0.15))
            var delta = motion.distance * max(0, progress - motion.progress)
            motion.progress = max(progress, motion.progress)
            if motion.keyHeld, elapsed > 0.15 {
                let frameTime = max(0, now - max(motion.lastFrame, motion.started + 0.15))
                let speed = max(0, (scroll?.contentView.bounds.height ?? 0) - 36) / 0.15 * (1 + min((elapsed - 0.15) / 0.4, 1))
                delta += speed * frameTime
            scroll?.cancelWheelScroll()
            }
            motion.lastFrame = now; pageMotion = motion
            let before = scroll?.contentView.bounds.minY
            if delta > 0 { movePage(by: motion.up ? -delta : delta) }
            if (!motion.keyHeld && progress >= 1) || (delta > 0 && scroll?.contentView.bounds.minY == before) { cancelPageScroll() }
        }
        static func pageEase(_ progress: Double) -> CGFloat {
            // T3's cubic-bezier(.42, 0, .58, 1).
            var t = progress
            for _ in 0..<5 {
                let error = ((0.52 * t - 0.78) * t + 1.26) * t - progress
                if abs(error) < 0.0001 { break }
                t = min(1, max(0, t - error / ((1.56 * t - 1.56) * t + 1.26)))
            }
            return (-2 * t + 3) * t * t
        }
        func movePage(by delta: CGFloat) {
            guard let table, let scroll else { return }
            let viewport = scroll.contentView.bounds
            let y = min(max(0, table.bounds.maxY - viewport.height), max(0, viewport.minY + delta))
            scroll.contentView.scroll(to: NSPoint(x: viewport.minX, y: y))
            scroll.reflectScrolledClipView(scroll.contentView)
            userScrolled()
        }
        @objc func viewportChanged() {
            guard let scroll else { return }
            let bounds = scroll.contentView.bounds, previous = lastViewport
            lastViewport = bounds
            guard !applying, revision == owner.model.revision, !owner.model.loading else { return }
            // Row measurement can make AppKit adjust its origin before our deferred reflow.
            if !restoringViewport, previous?.size == bounds.size, previous?.origin != bounds.origin {
                let position = position()
                owner.model.followsLatest = position.bottom && !owner.model.hasNewer
                if pendingPosition != nil { pendingPosition = position }
            }
            // AppKit can retain offscreen cells across a resize, so view creation alone
            // does not replace their estimated heights when they enter the viewport.
            if let table {
                let visible = table.rows(in: table.visibleRect)
                if visible.location < items.count {
                    for row in visible.location..<min(items.count, NSMaxRange(visible)) { measure(items[row], in: table) }
                }
            }
        }
        func numberOfRows(in tableView: NSTableView) -> Int { items.count }
        func text(_ item: TranscriptItem) -> NSAttributedString {
            if let cached = cache[item.id], cached.source == item.text, cached.kind == item.kind, cached.input == item.toolInput, cached.status == item.status { return cached.attributed }
            let body = item.kind == "tool" && item.toolInput != nil ? "Input\n" + item.toolInput! + (["running", "inProgress"].contains(item.status) ? "" : "\n\nOutput\n" + item.text) : item.text
            let value = transcriptText(body, kind: item.kind)
            cache[item.id] = (item.text, item.kind, item.toolInput, item.status, value, nil); return value
        }
        func collapsed(_ item: TranscriptItem) -> Bool { ["work", "working"].contains(item.kind) || (["tool", "reasoning"].contains(item.kind) && !expanded.contains(item.id)) }
        func width(_ table: NSTableView, for item: TranscriptItem) -> CGFloat {
            let content = max(100, min(1464, (scroll?.bounds.width ?? table.bounds.width) - 48))
            return item.kind == "user" ? content * 0.8 - 24 : content
        }
        func cachedHeight(_ item: TranscriptItem, width: CGFloat) -> CGFloat? {
            guard let cached = heights[item.id], cached.width == width, cached.truncated == item.truncated,
                  let rendered = cache[item.id], rendered.source == item.text, rendered.kind == item.kind, rendered.input == item.toolInput, rendered.status == item.status else { return nil }
            return cached.height
        }
        func tableView(_ tableView: NSTableView, heightOfRow row: Int) -> CGFloat {
            let item = items[row]; if collapsed(item) { return 32 }
            let width = width(tableView, for: item)
            if let height = cachedHeight(item, width: width) { return height }
            // Offscreen rows need only an estimate. Parse and typeset visible text below.
            return max(32, ceil(CGFloat(item.text.utf8.count) / max(1, width / 7)) * 23 + (item.kind == "user" ? 30 : 16))
        }
        func measure(_ item: TranscriptItem, in table: NSTableView) {
            guard !collapsed(item) else { return }
            let width = width(table, for: item)
            guard cachedHeight(item, width: width) == nil else { return }
            if pendingPosition == nil { pendingPosition = position() }
            var measuredText = text(item)
            if measuredText.string.last?.isNewline == true {
                // CoreText omits a terminal empty line; NSTextView keeps it for selection.
                let copy = NSMutableAttributedString(attributedString: measuredText)
                copy.append(NSAttributedString(string: "\u{200b}", attributes: measuredText.attributes(at: measuredText.length - 1, effectiveRange: nil)))
                measuredText = copy
            }
            let framesetter = CTFramesetterCreateWithAttributedString(measuredText)
            var textWidth = width
            if item.kind == "user", !item.truncated {
                let natural = cache[item.id]?.naturalWidth ?? ceil(CTFramesetterSuggestFrameSizeWithConstraints(framesetter, CFRange(location: 0, length: 0), nil, CGSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude), nil).width)
                cache[item.id]?.naturalWidth = natural
                textWidth = min(width, max(1, natural))
            }
            let size = CTFramesetterSuggestFrameSizeWithConstraints(framesetter, CFRange(location: 0, length: 0), nil, CGSize(width: textWidth, height: .greatestFiniteMagnitude), nil)
            let height = max(32, ceil(size.height) + (item.kind == "user" ? 30 : 16) + (item.truncated ? 22 : 0) + (["tool", "reasoning"].contains(item.kind) ? 28 : 0))
            heights[item.id] = (width, height, item.truncated)
            pendingHeights.insert(item.id)
            scheduleReflow()
        }
        func scheduleReflow() {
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
            guard let table else { pendingPosition = nil; restoringViewport = false; return }
            let wasApplying = applying; applying = true; defer { applying = wasApplying }
            let position = pendingPosition ?? position()
            if !rows.isEmpty { table.noteHeightOfRows(withIndexesChanged: rows) }
            restore(position)
            if !heightUpdateScheduled { pendingPosition = nil; restoringViewport = false }
        }
        func position() -> Position {
            guard let table, let scroll else { return Position(id: nil, offset: 0, bottom: true) }
            let row = firstVisibleRow()
            let bottom = pageMotion.map { !$0.up && scroll.contentView.bounds.maxY >= table.bounds.maxY - 1 }
                ?? (scroll.contentView.bounds.maxY >= table.bounds.maxY - 60)
            return Position(id: row.map { items[$0].id }, offset: row.map { scroll.contentView.bounds.minY - table.rect(ofRow: $0).minY } ?? 0, bottom: bottom)
        }
        func restore(_ position: Position) {
            guard let table, let scroll else { return }
            let wasApplying = applying; applying = true; defer { applying = wasApplying }
            if position.bottom && !owner.model.hasNewer && table.numberOfRows > 0 {
                scroll.contentView.scroll(to: NSPoint(x: 0, y: max(0, table.bounds.maxY - scroll.contentView.bounds.height)))
                scroll.reflectScrolledClipView(scroll.contentView)
            }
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
                        let text = TranscriptTextView(); text.isEditable = false; text.isSelectable = true; text.font = .monospacedSystemFont(ofSize: 12, weight: .regular)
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
            cell.configure(collapsed(item) ? nil : text(item), item: item, naturalWidth: cache[item.id]?.naturalWidth, expanded: expanded.contains(item.id))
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
            if workGroups[id] != nil {
                rebuildWork(); table.reloadData(); restore(position)
                owner.model.followsLatest = self.position().bottom && !owner.model.hasNewer
                if !heightUpdateScheduled { pendingPosition = nil }
                return
            }
            heights.removeValue(forKey: id)
            if let cell = table.view(atColumn: 0, row: row, makeIfNecessary: false) as? MessageCell { configure(cell, row: row, in: table) }
            table.noteHeightOfRows(withIndexesChanged: IndexSet(integer: row))
            restore(position)
            owner.model.followsLatest = self.position().bottom && !owner.model.hasNewer
            if !heightUpdateScheduled { pendingPosition = nil }
        }
    }
}

private final class TranscriptTextView: NSTextView {
    private var transcriptTable: TranscriptTable.Table? {
        isEditable ? nil : enclosingScrollView?.documentView as? TranscriptTable.Table
    }
    override func keyDown(with event: NSEvent) {
        if transcriptTable?.typeInComposer(event, from: self) == true { return }
        super.keyDown(with: event)
    }
    override func paste(_ sender: Any?) {
        if let table = transcriptTable { table.pasteInComposer(from: self) }
        else { super.paste(sender) }
    }
    override func validateMenuItem(_ item: NSMenuItem) -> Bool {
        if item.action == #selector(paste(_:)), let table = transcriptTable { return table.canPaste(from: self) }
        return super.validateMenuItem(item)
    }
    override func validateUserInterfaceItem(_ item: NSValidatedUserInterfaceItem) -> Bool {
        if item.action == #selector(paste(_:)), let table = transcriptTable { return table.canPaste(from: self) }
        return super.validateUserInterfaceItem(item)
    }
    override func draw(_ dirtyRect: NSRect) {
        let context = NSGraphicsContext.current?.cgContext
        context?.saveGState(); context?.setShouldSmoothFonts(false)
        defer { context?.restoreGState() }
        super.draw(dirtyRect)
    }
}

private final class MessageCell: NSTableCellView {
    let body = TranscriptTextView(), bubble = NSView(), note = NSButton(title: "Show full message…", target: nil, action: nil)
    let disclosure = NSButton(title: "", target: nil, action: nil)
    private var timer: Timer?
    private var liveStart: Int64?
    var user = false
    var naturalWidth: CGFloat?
    var showFull: (() -> Void)?
    var toggleDisclosure: (() -> Void)?
    override init(frame: NSRect) {
        super.init(frame: frame); bubble.wantsLayer = true; bubble.layer?.cornerRadius = 16
        body.isEditable = false; body.isSelectable = true; body.drawsBackground = false
        body.textContainerInset = .zero; body.textContainer?.lineFragmentPadding = 0; body.isHorizontallyResizable = false
        note.font = .systemFont(ofSize: 10); note.isBordered = false; note.contentTintColor = .secondaryLabelColor
        note.target = self; note.action = #selector(openFull)
        disclosure.font = .systemFont(ofSize: 12); disclosure.isBordered = false; disclosure.alignment = .left
        disclosure.cell?.lineBreakMode = .byTruncatingTail
        disclosure.contentTintColor = .secondaryLabelColor; disclosure.target = self; disclosure.action = #selector(toggle)
        disclosure.setAccessibilityElement(true); disclosure.setAccessibilityRole(.disclosureTriangle)
        addSubview(bubble); addSubview(body); addSubview(note); addSubview(disclosure)
    }
    convenience init() { self.init(frame: .zero) }
    required init?(coder: NSCoder) { fatalError() }
    @objc private func openFull() { showFull?() }
    @objc private func toggle() { toggleDisclosure?() }
    func configure(_ text: NSAttributedString?, item: TranscriptItem, naturalWidth: CGFloat?, expanded: Bool) {
        user = item.kind == "user"; body.textStorage?.setAttributedString(text ?? NSAttributedString(string: ""))
        self.naturalWidth = item.truncated ? nil : naturalWidth
        body.isHidden = text == nil; bubble.isHidden = !user; note.isHidden = text == nil || !item.truncated
        timer?.invalidate(); timer = nil; liveStart = item.kind == "working" ? item.createdAt : nil
        disclosure.isHidden = !["tool", "reasoning", "work", "working"].contains(item.kind)
        let label = ["work", "working"].contains(item.kind) ? item.text : TranscriptWork.toolLabel(item)
        disclosure.isEnabled = item.kind != "working"
        disclosure.image = item.kind == "work" && item.status == "running" ? CodeIcon.working.copy() as? NSImage : nil
        disclosure.image?.size = NSSize(width: 12, height: 12); disclosure.imagePosition = .imageLeft
        disclosure.contentTintColor = CodeColor.mutedText
        disclosure.title = (item.kind == "working" ? "" : "\(expanded ? "▾" : "▸") ") + label + (item.status == "failed" ? " · Failed" : "")
        if item.kind == "working" { updateElapsed(); startClock() }
        disclosure.setAccessibilityIdentifier("disclosure-\(item.id)")
        disclosure.setAccessibilityLabel(label + (item.status.isEmpty ? "" : ", " + item.status))
        disclosure.setAccessibilityExpanded(expanded)
        disclosure.setAccessibilityHelp(expanded ? "Collapse \(label.lowercased())" : "Expand \(label.lowercased())")
        updateBubbleColor()
        needsLayout = true
    }
    override func viewWillMove(toWindow newWindow: NSWindow?) {
        super.viewWillMove(toWindow: newWindow)
        if newWindow == nil { timer?.invalidate(); timer = nil } else { startClock() }
    }
    private func startClock() {
        guard liveStart != nil, timer == nil else { return }
        timer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] timer in
            guard let self, self.window != nil else { timer.invalidate(); return }
            self.updateElapsed()
        }
    }
    private func updateElapsed() {
        disclosure.title = TranscriptWork.label(start: liveStart, end: nil, active: true)
        disclosure.setAccessibilityLabel(disclosure.title)
    }
    deinit { timer?.invalidate() }
    override func viewDidChangeEffectiveAppearance() { super.viewDidChangeEffectiveAppearance(); updateBubbleColor() }
    private func updateBubbleColor() {
        effectiveAppearance.performAsCurrentDrawingAppearance { bubble.layer?.backgroundColor = CodeColor.message.cgColor }
    }
    override func layout() {
        super.layout()
        let viewportWidth = enclosingScrollView?.bounds.width ?? bounds.width
        let contentWidth = max(100, min(1464, viewportWidth - 48)), inset: CGFloat = user ? 12 : 0
        let width = user ? min(contentWidth * 0.8, max(1, naturalWidth ?? contentWidth) + 24) : contentWidth
        let viewportX = enclosingScrollView.map { convert($0.bounds.origin, from: $0).x } ?? 0
        let x = viewportX + (viewportWidth - contentWidth) / 2 + (user ? contentWidth - width : 0) + inset
        bubble.frame = NSRect(x: x - inset, y: 3, width: width, height: bounds.height - 6)
        let padding: CGFloat = user ? 15 : 8
        body.frame = NSRect(x: x, y: padding + (note.isHidden ? 0 : 22), width: width - inset * 2, height: max(0, bounds.height - padding * 2 - (note.isHidden ? 0 : 22) - (disclosure.isHidden ? 0 : 28)))
        body.textContainer?.containerSize = NSSize(width: body.bounds.width, height: .greatestFiniteMagnitude)
        note.frame = NSRect(x: x, y: 6, width: width - inset * 2, height: 17)
        disclosure.frame = NSRect(x: x, y: bounds.height - 26, width: width, height: 20)
    }
}
