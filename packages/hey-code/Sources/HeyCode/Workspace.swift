import SwiftUI
import AppKit

public struct HeyCodeWorkspace: View {
    @Bindable var navigation: NavigationModel
    @Bindable var conversation: ConversationModel
    public init(navigation: NavigationModel, conversation: ConversationModel) { self.navigation = navigation; self.conversation = conversation }
    public var body: some View {
        HSplitView {
            ProjectSidebar(navigation: navigation, open: open, newChat: { project in
                guard let create = conversation.actions.newThread else { navigation.error = "Connect the orchestrator to create conversations."; return }
                Task { do { let id = try await create(project); await navigation.refresh(project: navigation.selectedProject); open(id) } catch { navigation.error = error.localizedDescription } }
            }).frame(width: 264)
            ConversationView(model: conversation, openSubagent: open).frame(minWidth: 520, maxWidth: .infinity, maxHeight: .infinity)
        }.ignoresSafeArea().frame(minWidth: 800, minHeight: 550)
    }
    private func open(_ id: String) { navigation.selectedThreadID = id; Task { await conversation.open(id) } }
}

/// The native material owns the window's rounded edge. No backing outside its bounds.
@MainActor public final class HeyCodeWindow: NSWindow {
    public init(navigation: NavigationModel, conversation: ConversationModel) {
        super.init(contentRect: NSRect(x: 0, y: 0, width: 1260, height: 880), styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView], backing: .buffered, defer: false)
        title = "hey-code"; titleVisibility = .hidden; titlebarAppearsTransparent = true; titlebarSeparatorStyle = .none
        isOpaque = false; backgroundColor = .clear; isReleasedWhenClosed = false
        minSize = NSSize(width: 800, height: 550)
        let host = NSHostingView(rootView: HeyCodeWorkspace(navigation: navigation, conversation: conversation))
        host.sizingOptions = []; host.wantsLayer = true; host.layer?.backgroundColor = NSColor.clear.cgColor
        host.layer?.cornerRadius = 16; host.layer?.masksToBounds = true
        host.frame = contentView?.bounds ?? .zero; host.autoresizingMask = [.width, .height]
        contentView = host
        center()
    }
}
