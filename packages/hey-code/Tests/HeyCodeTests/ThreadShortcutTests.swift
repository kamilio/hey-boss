import AppKit
import SwiftUI
import XCTest
@testable import HeyCode

final class ThreadShortcutTests: XCTestCase {
    @MainActor func testThreadShortcutsPreserveScopeSearchDraftsAndFocus() async throws {
        _ = NSApplication.shared
        let store = try await HistoryStore(path: ":memory:")
        try await store.write(["projects": [["id": "a", "title": "Alpha"], ["id": "b", "title": "Beta"]],
                               "threads": [
                                ["id": "a0", "projectId": "a", "title": "First Alpha", "provider": "codex", "updatedAt": 2],
                                ["id": "a1", "projectId": "a", "title": "Second Alpha", "provider": "claude", "updatedAt": 1],
                                ["id": "b0", "projectId": "b", "title": "First Beta", "provider": "codex", "updatedAt": 2],
                                ["id": "b1", "projectId": "b", "title": "Second Beta", "provider": "claude", "updatedAt": 1],
                               ]])
        let navigation = NavigationModel(store: store), conversation = ConversationModel(store: store)
        conversation.actions.send = { _, _, _ in XCTFail("Navigation must not send a draft") }
        await navigation.refresh(); navigation.selectedThreadID = "a0"; await conversation.open("a0")
        conversation.draft = "Keep the first draft"
        let window = HeyCodeWindow(navigation: navigation, conversation: conversation)
        window.makeKeyAndOrderFront(nil); defer { window.close() }
        func settle() async throws {
            try await Task.sleep(for: .milliseconds(150))
            window.contentView?.layoutSubtreeIfNeeded(); window.displayIfNeeded()
        }
        func descendants(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap(descendants) }
        func key(next: Bool, repeated: Bool = false, handled: Bool = true) async throws {
            let event = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [.command, .shift], timestamp: 0,
                windowNumber: window.windowNumber, context: nil, characters: next ? "}" : "{", charactersIgnoringModifiers: next ? "}" : "{", isARepeat: repeated, keyCode: next ? 30 : 33))
            XCTAssertEqual(window.performKeyEquivalent(with: event), handled)
            try await settle()
        }
        try await settle()
        let content = try XCTUnwrap(window.contentView)
        let editor = try XCTUnwrap(descendants(content).compactMap { $0 as? NSTextView }.first { $0.accessibilityIdentifier() == "message-composer" })
        let outline = try XCTUnwrap(descendants(content).compactMap { $0 as? NSOutlineView }.first)
        XCTAssertTrue(window.makeFirstResponder(editor))
        try await key(next: true)
        XCTAssertEqual(conversation.thread?.id, "a1"); XCTAssertTrue(window.firstResponder === editor)
        conversation.draft = "Keep the second draft"
        try await key(next: true, repeated: true, handled: false)
        XCTAssertEqual(conversation.thread?.id, "a1")
        try await key(next: false)
        XCTAssertEqual(conversation.thread?.id, "a0"); XCTAssertEqual(conversation.draft, "Keep the first draft")
        try await key(next: false, handled: false)
        XCTAssertEqual(conversation.thread?.id, "a0", "Previous does not wrap at the start")

        let search = try XCTUnwrap(descendants(content).compactMap { $0 as? NSTextField }.first { $0.accessibilityIdentifier() == "sidebar-search" })
        XCTAssertTrue(window.makeFirstResponder(search))
        let searchEditor = try XCTUnwrap(window.firstResponder as? NSTextView)
        searchEditor.insertText("First Alpha", replacementRange: NSRange(location: NSNotFound, length: 0))
        try await settle()
        XCTAssertEqual(navigation.searchResults.map(\.id), ["a0"])
        try await key(next: true)
        XCTAssertEqual(conversation.thread?.id, "a1", "Brackets use catalog order even when search shows only a different chat")
        XCTAssertEqual(conversation.draft, "Keep the second draft")
        XCTAssertEqual(navigation.search, "First Alpha"); XCTAssertTrue(window.firstResponder === searchEditor)
        navigation.search = ""; try await settle()

        let alpha = try XCTUnwrap(navigation.groups.first { $0.project.id == "a" })
        outline.collapseItem(alpha); try await settle()
        try await key(next: true)
        XCTAssertEqual(conversation.thread?.id, "b0", "The current chat in a collapsed project can navigate to the next project")
        try await key(next: false, handled: false)
        XCTAssertEqual(conversation.thread?.id, "b0", "Other chats in collapsed projects are skipped")
        try await key(next: true)
        XCTAssertEqual(conversation.thread?.id, "b1")
        try await key(next: true, handled: false)
        XCTAssertEqual(conversation.thread?.id, "b1", "Next does not wrap at the end")

        await navigation.refresh(project: alpha.project); try await settle()
        outline.expandItem(try XCTUnwrap(navigation.groups.first)); try await settle()
        try await key(next: true, handled: false)
        XCTAssertEqual(conversation.thread?.id, "b1", "An active chat outside the selected project is not silently replaced")
        navigation.selectedThreadID = nil; try await settle()
        try await key(next: false)
        XCTAssertEqual(conversation.thread?.id, "a1"); XCTAssertEqual(navigation.selectedProject?.id, "a")
        XCTAssertEqual(conversation.draft, "Keep the second draft")
    }

    @MainActor func testThreadShortcutDispatchWithTenThousandLoadedChats() async throws {
        _ = NSApplication.shared
        let store = try await HistoryStore(path: ":memory:")
        try await store.write(["projects": [["id": "p", "title": "Project"]], "threads": (0..<10_000).map {
            ["id": "t\($0)", "projectId": "p", "title": "Chat \($0)", "provider": "codex", "updatedAt": 10_000 - $0] as [String: Any]
        }])
        let navigation = NavigationModel(store: store)
        await navigation.refresh()
        let group = try XCTUnwrap(navigation.groups.first)
        var opened = 0
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 264, height: 500), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = NSHostingView(rootView: ProjectSidebar(navigation: navigation, open: { id in opened += 1; navigation.selectedThreadID = id }, newChat: { _ in XCTFail("Unexpected creation") }))
        window.makeKeyAndOrderFront(nil); defer { window.close() }
        func settle() async throws {
            try await Task.sleep(for: .milliseconds(100))
            window.contentView?.layoutSubtreeIfNeeded(); window.displayIfNeeded()
        }
        func event(next: Bool) throws -> NSEvent {
            try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [.command, .shift], timestamp: 0,
                windowNumber: window.windowNumber, context: nil, characters: next ? "}" : "{", charactersIgnoringModifiers: next ? "}" : "{", isARepeat: false, keyCode: next ? 30 : 33))
        }
        let previous = try event(next: false), next = try event(next: true)
        func measure() async throws -> Double {
            let count = group.threads.count
            navigation.selectedThreadID = "t\(count - 1)"; try await settle()
            let before = opened, revision = navigation.revision
            var durations: [Double] = []
            for index in 0..<200 {
                let start = ContinuousClock.now
                XCTAssertTrue(window.performKeyEquivalent(with: index.isMultiple(of: 2) ? previous : next))
                let elapsed = start.duration(to: .now).components
                durations.append(Double(elapsed.seconds) * 1_000 + Double(elapsed.attoseconds) / 1e15)
            }
            XCTAssertEqual(opened - before, 200)
            XCTAssertEqual(navigation.selectedThreadID, "t\(count - 1)")
            XCTAssertEqual(navigation.revision, revision, "Shortcuts do not reload or page the catalog")
            return durations.sorted()[189]
        }
        let small = try await measure()
        while group.hasMore { await navigation.load(group, append: true) }
        XCTAssertEqual(group.threads.count, 10_000)
        let large = try await measure()
        XCTAssertLessThan(large, max(5, small * 5), "Dispatch must not scale with the number of loaded chats")
        func descendants(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap(descendants) }
        let outline = try XCTUnwrap(descendants(try XCTUnwrap(window.contentView)).compactMap { $0 as? NSOutlineView }.first)
        var rows = 0
        outline.enumerateAvailableRowViews { _, _ in rows += 1 }
        XCTAssertLessThan(rows, 24)

        try await store.write(["threads": [["id": "t9999", "projectId": "p", "title": "Now first", "provider": "codex", "updatedAt": 20_000]]])
        await navigation.load(group); try await settle()
        XCTAssertFalse(window.performKeyEquivalent(with: previous), "Refreshing order invalidates the old position cache")
        XCTAssertTrue(window.performKeyEquivalent(with: next))
        XCTAssertEqual(navigation.selectedThreadID, "t0")
        let report: [String: Any] = ["smallLoadedChats": 80, "largeLoadedChats": 10_000, "smallDispatchP95Ms": small,
            "largeDispatchP95Ms": large, "samples": 200, "liveNativeRows": rows,
            "measurement": "NSWindow shortcut dispatch and selection callback; excludes async conversation loading and layout"]
        let data = try JSONSerialization.data(withJSONObject: report, options: [.sortedKeys])
        print("NATIVE_THREAD_SHORTCUT_PERFORMANCE \(String(decoding: data, as: UTF8.self))")
    }
}
