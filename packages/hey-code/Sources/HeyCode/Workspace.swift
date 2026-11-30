import SwiftUI
import AppKit

public struct HeyCodeWorkspace: View {
    @Bindable var navigation: NavigationModel
    @Bindable var conversation: ConversationModel
    public init(navigation: NavigationModel, conversation: ConversationModel) { self.navigation = navigation; self.conversation = conversation }
    public var body: some View {
        NativeWorkspace(navigation: navigation, conversation: conversation).ignoresSafeArea().frame(minWidth: 800, minHeight: 550)
            .onChange(of: navigation.catalogRevision) { _, _ in
                Task { await conversation.refreshLatest() }
            }
    }
}

private struct NativeWorkspace: NSViewRepresentable {
    let navigation: NavigationModel
    let conversation: ConversationModel
    private var sidebar: ProjectSidebar {
        ProjectSidebar(navigation: navigation, currentProjectID: conversation.thread?.projectId, open: { activate($0, focusComposer: false) }, openMessage: { activate($0, messageSequence: $1) }, activate: { activate($0) }, newChat: newThread)
    }
    private var detail: ConversationView {
        ConversationView(model: conversation, newThreadInProject: conversation.actions.newThread == nil ? nil : newThread, openSubagent: { activate($0) })
    }
    private func newThread(_ projectID: String?) {
        Task {
            if let id = await navigation.createThread(projectID: projectID, using: conversation.actions.newThread), navigation.selectedThreadID == id { activate(id) }
        }
    }
    func makeNSView(context: Context) -> Split {
        let split = Split()
        split.isVertical = true; split.dividerStyle = .thin; split.delegate = split
        let sidebar = NSHostingView(rootView: sidebar)
        let detail = NSHostingView(rootView: detail)
        sidebar.sizingOptions = []; sidebar.safeAreaRegions = []
        detail.sizingOptions = []; detail.safeAreaRegions = []
        split.addArrangedSubview(sidebar); split.addArrangedSubview(detail)
        return split
    }
    func updateNSView(_ split: Split, context: Context) {
        (split.arrangedSubviews[0] as? NSHostingView<ProjectSidebar>)?.rootView = sidebar
        (split.arrangedSubviews[1] as? NSHostingView<ConversationView>)?.rootView = detail
    }
    private func activate(_ id: String, focusComposer: Bool = true, messageSequence: Int64? = nil) {
        let previousSelection = navigation.selectedThreadID
        if focusComposer { navigation.search = "" }
        navigation.selectedThreadID = id
        let context = navigation.navigationContext
        Task {
            guard navigation.navigationContext == context, navigation.selectedThreadID == id else { return }
            if messageSequence != nil || conversation.thread?.id != id || conversation.loading {
                let request = conversation.generation + 1
                await conversation.open(id, messageSequence: messageSequence)
                guard navigation.navigationContext == context, navigation.selectedThreadID == id, conversation.generation == request else { return }
                if messageSequence != nil, conversation.messageReveal == nil {
                    navigation.selectedThreadID = previousSelection
                    return
                }
            }
            guard navigation.navigationContext == context, navigation.selectedThreadID == id, let thread = conversation.thread, thread.id == id, !conversation.loading else { return }
            if focusComposer { conversation.composerFocusRequest += 1 }
            await navigation.reveal(thread)
        }
    }
    final class Split: NSSplitView, NSSplitViewDelegate {
        override func drawDivider(in rect: NSRect) {
            CodeColor.canvas.setFill(); rect.fill()
            NSColor.separatorColor.setFill(); rect.fill()
        }
        override func resizeSubviews(withOldSize oldSize: NSSize) {
            guard arrangedSubviews.count == 2 else { return }
            let width = min(max(oldSize.width > 0 ? arrangedSubviews[0].frame.width : 264, 230), min(330, max(230, bounds.width - 521)))
            arrangedSubviews[0].frame = NSRect(x: 0, y: 0, width: width, height: bounds.height)
            arrangedSubviews[1].frame = NSRect(x: width + dividerThickness, y: 0, width: max(0, bounds.width - width - dividerThickness), height: bounds.height)
        }
        func splitView(_ splitView: NSSplitView, constrainMinCoordinate proposedMinimumPosition: CGFloat, ofSubviewAt dividerIndex: Int) -> CGFloat { 230 }
        func splitView(_ splitView: NSSplitView, constrainMaxCoordinate proposedMaximumPosition: CGFloat, ofSubviewAt dividerIndex: Int) -> CGFloat { min(330, bounds.width - 521) }
    }
}

/// The native surface owns the window's rounded edge. No backing outside its bounds.
@MainActor public final class HeyCodeWindow: NSWindow {
    public init(navigation: NavigationModel, conversation: ConversationModel) {
        super.init(contentRect: NSRect(x: 0, y: 0, width: 1260, height: 880), styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView], backing: .buffered, defer: false)
        title = "hey-code"; titleVisibility = .hidden; titlebarAppearsTransparent = true; titlebarSeparatorStyle = .none
        isOpaque = false; backgroundColor = .clear; isReleasedWhenClosed = false
        minSize = NSSize(width: 800, height: 550)
        let host = NSHostingView(rootView: HeyCodeWorkspace(navigation: navigation, conversation: conversation))
        host.sizingOptions = []; host.safeAreaRegions = []; host.wantsLayer = true; host.layer?.backgroundColor = NSColor.clear.cgColor
        host.layer?.cornerRadius = 16; host.layer?.masksToBounds = true
        host.frame = contentView?.bounds ?? .zero; host.autoresizingMask = [.width, .height]
        contentView = host
        center()
    }
}
