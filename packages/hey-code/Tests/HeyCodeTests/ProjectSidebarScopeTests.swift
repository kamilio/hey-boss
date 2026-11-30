import AppKit
import XCTest
@testable import HeyCode

final class ProjectSidebarScopeTests: XCTestCase {
    private func store() async throws -> HistoryStore {
        let store = try await HistoryStore(path: ":memory:")
        _ = try await store.json(["op": "executionTargets", "items": [
            ["id": "local", "host": "local", "node_id": "local-node", "cwd": "/Users/kamil/Workspace/hey-code", "repository": "owner/hey-code", "title": "hey-code · local", "available": true, "local": true],
            ["id": "remote", "host": "devbox", "node_id": "remote-node", "cwd": "/home/kamil/hey-boss", "repository": "owner/hey-boss", "title": "hey-boss · devbox", "available": true],
            ["id": "other", "host": "archive-server", "node_id": "archive-node", "cwd": "/srv/notes", "repository": "owner/notes", "title": "notes", "available": false]
        ]])
        return store
    }

    @MainActor func testChangingScopeKeepsOpenConversationOutsideSelectedProjects() async throws {
        let store = try await store()
        try await store.write(["threads": [["id": "outside", "projectId": "other", "title": "Open conversation", "provider": "codex"]], "messages": [["threadId": "outside", "id": "saved", "kind": "assistant", "text": "The open conversation stays here."]]])
        let navigation = NavigationModel(store: store), conversation = ConversationModel(store: store)
        await navigation.refresh(); await conversation.open("outside"); navigation.selectedThreadID = "outside"
        conversation.draft = "Keep this unsent reply."
        let originalItems = conversation.items
        let local = try XCTUnwrap(navigation.groups.first { $0.project.id == "local" }?.project)
        let remote = try XCTUnwrap(navigation.groups.first { $0.project.id == "remote" }?.project)
        await navigation.refresh(projects: [local, remote])
        XCTAssertEqual(navigation.selectedProjectIDs, Set(["local", "remote"]))
        XCTAssertEqual(navigation.groups.map { $0.project.id }, ["remote", "local"])
        XCTAssertEqual(conversation.thread?.id, "outside"); XCTAssertEqual(navigation.selectedThreadID, "outside")
        XCTAssertEqual(conversation.items, originalItems); XCTAssertEqual(conversation.draft, "Keep this unsent reply.")
        await navigation.refresh(projects: navigation.selectedProjects)
        XCTAssertEqual(navigation.selectedProjectIDs, Set(["local", "remote"]))
        XCTAssertEqual(conversation.thread?.id, "outside"); XCTAssertEqual(conversation.draft, "Keep this unsent reply.")
        await navigation.refresh(projects: [])
        XCTAssertTrue(navigation.selectedProjectIDs.isEmpty)
        XCTAssertEqual(Set(navigation.groups.map { $0.project.id }), Set(["local", "remote", "other"]))
        XCTAssertEqual(conversation.items, originalItems); XCTAssertEqual(conversation.draft, "Keep this unsent reply.")
        try await conversation.flushDrafts()
    }

    @MainActor func testNativeScopedSidebarSearchAndNewThreadChooserPreserveDraftWithCaptures() async throws {
        _ = NSApplication.shared
        NSApp.accessibilitySetValue(true, forAttribute: .init(rawValue: "AXEnhancedUserInterface"))
        defer { NSApp.accessibilitySetValue(false, forAttribute: .init(rawValue: "AXEnhancedUserInterface")) }
        let store = try await store()
        let now = Int(Date().timeIntervalSince1970)
        try await store.write(["threads": [
            ["id": "local-current", "projectId": "local", "title": "Keep local and remote work together", "provider": "codex", "model": "gpt-6.2", "effort": "high", "updatedAt": now],
            ["id": "local-input", "projectId": "local", "title": "Polish the native composer", "provider": "codex", "updatedAt": now - 180],
            ["id": "local-search", "projectId": "local", "title": "Search thousands of saved chats", "provider": "claude", "updatedAt": now - 600],
            ["id": "local-icons", "projectId": "local", "title": "Project icons and keyboard focus", "provider": "codex", "updatedAt": now - 3600],
            ["id": "remote-agents", "projectId": "remote", "title": "Resume remote agents after reconnect", "provider": "claude", "updatedAt": now - 60],
            ["id": "remote-search", "projectId": "remote", "title": "Search remote conversation history", "provider": "codex", "updatedAt": now - 300],
            ["id": "remote-goals", "projectId": "remote", "title": "Keep goals running on the server", "provider": "codex", "updatedAt": now - 900],
            ["id": "remote-capacity", "projectId": "remote", "title": "Separate chats from worker capacity", "provider": "claude", "updatedAt": now - 5400],
            ["id": "other-search", "projectId": "other", "title": "Search archived notes", "provider": "claude", "updatedAt": now]
        ], "messages": [
            ["threadId": "local-current", "id": "request", "kind": "user", "text": "Keep the local app and the remote agents in one workspace. I want to move between projects without losing my place."],
            ["threadId": "local-current", "id": "response", "kind": "assistant", "text": "Both checkouts are in view.\n\nSelect projects together to see their conversations in the sidebar. Results stay within those projects, and changing the selection preserves your open chat and unfinished reply.\n\nLocal and remote conversations use the same controls. Each agent stays on its owning machine, with no worker slot reserved."]
        ]])
        let navigation = NavigationModel(store: store), conversation = ConversationModel(store: store)
        await navigation.refresh(); await conversation.open("local-current"); navigation.selectedThreadID = "local-current"
        let local = try XCTUnwrap(navigation.groups.first { $0.project.id == "local" }?.project)
        let remote = try XCTUnwrap(navigation.groups.first { $0.project.id == "remote" }?.project)
        var created: [String] = []
        conversation.actions.send = { _, _, _ in XCTFail("No message should be sent while changing sidebar scope") }
        conversation.actions.newThread = { project in created.append(project); throw CodeError(message: "Choose a project before creating a thread") }
        conversation.draft = "Keep this reply while I search both projects."
        let window = HeyCodeWindow(navigation: navigation, conversation: conversation)
        window.setContentSize(NSSize(width: 1160, height: 780)); window.center(); window.makeKeyAndOrderFront(nil); NSApp.activate(ignoringOtherApps: true)
        defer { window.close() }
        try await settle(window)
        let content = try XCTUnwrap(window.contentView)
        let composer = try XCTUnwrap(descendants(content).compactMap { $0 as? NSTextView }.first { $0.accessibilityIdentifier() == "message-composer" })
        XCTAssertTrue(window.makeFirstResponder(composer)); composer.setSelectedRange(NSRange(location: 5, length: 4))
        await navigation.refresh(projects: [local, remote]); try await settle(window)
        XCTAssertTrue(window.firstResponder === composer); XCTAssertEqual(composer.selectedRange(), NSRange(location: 5, length: 4))
        XCTAssertEqual(conversation.thread?.id, "local-current"); XCTAssertEqual(conversation.draft, "Keep this reply while I search both projects.")
        XCTAssertEqual(attribute(try XCTUnwrap(find("project-selector-trigger", in: window)), "accessibilityLabel") as? String, "Projects: hey-boss · devbox, hey-code · local")
        let outline = try XCTUnwrap(descendants(content).compactMap { $0 as? NSOutlineView }.first)
        for group in navigation.groups { outline.expandItem(group) }
        try await settle(window)
        XCTAssertEqual(outline.numberOfRows, 10, "Only both selected groups and their conversations appear")
        let search = try XCTUnwrap(descendants(content).compactMap { $0 as? NSTextField }.first { $0.accessibilityIdentifier() == "sidebar-search" })
        let package = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let output = package.deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("out/hey-code-native/project-multiselect")
        try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
        for (name, appearance) in [("dark", NSAppearance.Name.darkAqua), ("light", .aqua)] {
            window.appearance = NSAppearance(named: appearance); try await settle(window)
            try capture(window, to: output, name: "native-project-scope-\(name)", includeSidebar: true)
            XCTAssertTrue(window.makeFirstResponder(search))
            let editor = try XCTUnwrap(search.currentEditor() as? NSTextView)
            editor.insertText("Search", replacementRange: NSRange(location: 0, length: editor.string.utf16.count))
            try await settle(window); await navigation.searchThreads(); try await settle(window)
            XCTAssertTrue(navigation.searchResultsCurrent)
            XCTAssertEqual(Set(navigation.searchResults.map(\.id)), Set(["local-search", "remote-search"]))
            let table = try XCTUnwrap(descendants(content).compactMap { $0 as? NSTableView }.first { $0.accessibilityIdentifier() == "sidebar-search-results" })
            XCTAssertEqual(table.numberOfRows, 2)
            editor.setSelectedRange(NSRange(location: 2, length: 0))
            await navigation.refresh(projects: navigation.selectedProjects); try await settle(window)
            XCTAssertTrue(window.firstResponder === editor); XCTAssertEqual(editor.selectedRange(), NSRange(location: 2, length: 0))
            XCTAssertEqual(navigation.selectedProjectIDs, Set(["local", "remote"]))
            try capture(window, to: output, name: "native-project-scope-search-\(name)", includeSidebar: false)
            editor.selectAll(nil); editor.insertText("", replacementRange: NSRange(location: NSNotFound, length: 0)); try await settle(window)
            XCTAssertTrue(window.makeFirstResponder(composer)); composer.setSelectedRange(NSRange(location: 5, length: 4))
        }
        try key(window, "n", code: 45, modifiers: .command); try await settle(window)
        let chooser = try XCTUnwrap(window.attachedSheet, "Cmd+N with multiple projects asks for the destination")
        XCTAssertTrue(created.isEmpty); XCTAssertEqual(conversation.thread?.id, "local-current")
        try key(chooser, "\u{1b}", code: 53); try await settle(window)
        XCTAssertNil(window.attachedSheet); XCTAssertTrue(created.isEmpty)
        XCTAssertEqual(navigation.selectedProjectIDs, Set(["local", "remote"]))
        XCTAssertTrue(window.firstResponder === composer); XCTAssertEqual(composer.selectedRange(), NSRange(location: 5, length: 4))
        XCTAssertEqual(conversation.draft, "Keep this reply while I search both projects.")
        try await conversation.flushDrafts()
    }

    @MainActor private func settle(_ window: NSWindow) async throws {
        try await Task.sleep(for: .milliseconds(180)); window.contentView?.layoutSubtreeIfNeeded(); window.displayIfNeeded()
    }
    @MainActor private func descendants(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap(descendants) }
    @MainActor private func attribute(_ object: NSObject, _ name: String) -> Any? {
        let selector = NSSelectorFromString(name)
        return object.responds(to: selector) ? object.perform(selector)?.takeUnretainedValue() : nil
    }
    @MainActor private func find(_ identifier: String, in object: NSObject) -> NSObject? {
        if attribute(object, "accessibilityIdentifier") as? String == identifier { return object }
        return (attribute(object, "accessibilityChildren") as? [NSObject] ?? []).lazy.compactMap { self.find(identifier, in: $0) }.first
    }
    @MainActor private func key(_ window: NSWindow, _ text: String, code: UInt16, modifiers: NSEvent.ModifierFlags = []) throws {
        let event = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: modifiers, timestamp: 0, windowNumber: window.windowNumber, context: nil, characters: text, charactersIgnoringModifiers: text, isARepeat: false, keyCode: code))
        if modifiers.contains(.command) { XCTAssertTrue(window.performKeyEquivalent(with: event)) } else { window.sendEvent(event) }
    }
    @MainActor private func capture(_ window: NSWindow, to directory: URL, name: String, includeSidebar: Bool) throws {
        let frame = try XCTUnwrap(window.contentView?.superview)
        frame.layoutSubtreeIfNeeded(); window.displayIfNeeded()
        let bitmap = try XCTUnwrap(frame.bitmapImageRepForCachingDisplay(in: frame.bounds))
        frame.cacheDisplay(in: frame.bounds, to: bitmap)
        for (x, y) in [(0, 0), (bitmap.pixelsWide - 1, 0), (0, bitmap.pixelsHigh - 1), (bitmap.pixelsWide - 1, bitmap.pixelsHigh - 1)] {
            XCTAssertLessThan(try XCTUnwrap(bitmap.colorAt(x: x, y: y)).alphaComponent, 0.05, "No square backing outside the native rounded window: \(name)")
        }
        try XCTUnwrap(bitmap.representation(using: .png, properties: [:])).write(to: directory.appendingPathComponent(name + ".png"))
        if includeSidebar {
            let split = try XCTUnwrap(descendants(try XCTUnwrap(window.contentView)).compactMap { $0 as? NSSplitView }.first)
            let width = try XCTUnwrap(split.arrangedSubviews.first).frame.width
            let scale = CGFloat(bitmap.pixelsWide) / frame.bounds.width
            let image = try XCTUnwrap(bitmap.cgImage?.cropping(to: CGRect(x: 0, y: 0, width: ceil(width * scale), height: CGFloat(bitmap.pixelsHigh))))
            try XCTUnwrap(NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:])).write(to: directory.appendingPathComponent(name + "-sidebar.png"))
        }
    }
}
