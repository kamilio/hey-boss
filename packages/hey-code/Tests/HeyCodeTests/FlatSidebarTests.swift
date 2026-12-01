import AppKit
import XCTest
@testable import HeyCode

final class FlatSidebarTests: XCTestCase {
    @MainActor func testGlobalPagingScopeRevealAndUserActivityOrder() async throws {
        let store = try await HistoryStore(path: ":memory:")
        try await store.write(["projects": (0..<120).map { ["id": "p\($0)", "title": String(format: "Project %03d", $0)] },
                               "threads": (0..<240).map { ["id": "t\($0)", "projectId": "p\($0 % 120)", "title": "Thread \($0)", "provider": "codex", "updatedAt": $0] as [String: Any] }])
        let navigation = NavigationModel(store: store)
        await navigation.refresh()
        XCTAssertNil(navigation.error)
        XCTAssertEqual(navigation.sidebarThreads.count, 80)
        XCTAssertEqual(navigation.sidebarThreads.first?.thread.id, "t239", "Newest chats from projects beyond the first project page must be visible")
        navigation.selectedThreadID = "t0"
        let detail: ThreadDetail = try await store.call(["op": "thread", "id": "t0"])
        await navigation.reveal(try XCTUnwrap(detail.thread))
        XCTAssertEqual(navigation.sidebarThreads.count, 81)
        while navigation.hasMoreThreads { await navigation.loadSidebarThreads(append: true) }
        XCTAssertEqual(navigation.sidebarThreads.count, 240)
        XCTAssertEqual(Set(navigation.sidebarThreads.map(\.thread.id)).count, 240)
        try await store.write(["threads": [["id": "t0", "projectId": "p0", "title": "Busy old chat", "provider": "codex", "updatedAt": 1000, "status": "running"]]])
        await navigation.loadSidebarThreads()
        XCTAssertEqual(navigation.sidebarThreads.first?.thread.id, "t239", "Assistant activity must not reorder the list")
        try await store.write(["messages": [["threadId": "t0", "id": "prompt", "kind": "user", "text": "Continue", "createdAt": 1001]]])
        await navigation.loadSidebarThreads()
        XCTAssertEqual(navigation.sidebarThreads.first?.thread.id, "t0")
        let scope = [Project(id: "p0", title: "Project 000", path: "", environment: ""), Project(id: "p119", title: "Project 119", path: "", environment: "")]
        await navigation.refresh(projects: scope)
        XCTAssertEqual(navigation.sidebarThreads.map(\.thread.id), ["t0", "t239", "t120", "t119"])
    }
    @MainActor func testNativeFlatRowsAndWorkDisclosures() async throws {
        _ = NSApplication.shared
        let store = try await HistoryStore(path: ":memory:")
        try await store.write(["projects": [["id": "a", "title": "Hey Code"], ["id": "b", "title": "Poe"]],
                               "threads": [["id": "old", "projectId": "a", "title": "Refine the sidebar", "provider": "codex", "updatedAt": 10], ["id": "new", "projectId": "b", "title": "Polish tool rendering", "provider": "claude", "updatedAt": 20, "status": "running"]],
                               "messages": [
                                ["threadId": "new", "id": "user", "kind": "user", "text": "Match the tool rendering and show elapsed work time.", "createdAt": 100],
                                ["threadId": "new", "id": "comment", "kind": "assistant", "text": "I’ll check how the tools are grouped and keep the final response visible.", "createdAt": 101],
                                ["threadId": "new", "id": "tool", "kind": "tool", "text": "Sidebar source", "toolName": "Read", "toolInput": "{\"file_path\":\"Sidebar.swift\"}", "createdAt": 102],
                                ["threadId": "new", "id": "final", "kind": "assistant", "text": "The sidebar now shows one list with project icons. Tools are grouped beneath a compact work summary.", "createdAt": 7300],
                                ["threadId": "new", "id": "followup", "kind": "user", "text": "Verify the layout in both appearances.", "createdAt": Int64(Date().timeIntervalSince1970) - 600],
                                ["threadId": "new", "id": "running", "kind": "tool", "text": "", "toolName": "exec_command", "toolInput": "{\"cmd\":\"swift test --filter Sidebar\"}", "status": "running", "createdAt": Int64(Date().timeIntervalSince1970) - 590]
                               ]])
        let navigation = NavigationModel(store: store), conversation = ConversationModel(store: store)
        await navigation.refresh(); navigation.selectedThreadID = "new"; await conversation.open("new")
        let window = HeyCodeWindow(navigation: navigation, conversation: conversation)
        window.makeKeyAndOrderFront(nil); defer { window.close() }
        func descendants(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap(descendants) }
        func settle() async throws { try await Task.sleep(for: .milliseconds(180)); window.contentView?.layoutSubtreeIfNeeded(); window.displayIfNeeded() }
        try await settle()
        let outline = try XCTUnwrap(descendants(try XCTUnwrap(window.contentView)).compactMap { $0 as? NSOutlineView }.first)
        XCTAssertEqual(outline.numberOfRows, 2)
        XCTAssertEqual((outline.item(atRow: 0) as? ThreadNode)?.thread.id, "new")
        XCTAssertNil(outline.parent(forItem: outline.item(atRow: 0)))
        XCTAssertEqual(outline.frameOfOutlineCell(atRow: 0), .zero)
        XCTAssertFalse(try XCTUnwrap((outline.view(atColumn: 0, row: 0, makeIfNecessary: true) as? NSTableCellView)?.imageView).isHidden)
        func button(_ id: String) throws -> NSButton { try XCTUnwrap(descendants(try XCTUnwrap(window.contentView)).compactMap { $0 as? NSButton }.first { $0.accessibilityIdentifier() == "disclosure-" + id }) }
        XCTAssertTrue(try button("work-turn:user").title.contains("Worked for 2 hours"))
        XCTAssertTrue(try button("work-live:followup").title.contains("Working for 10 minutes"))
        try button("work-turn:user").performClick(nil); try await settle()
        XCTAssertTrue(try button("work-turn:user").isAccessibilityExpanded())
        try button("work-tools:tool").performClick(nil); try await settle()
        XCTAssertTrue(try button("tool").title.contains("Read Sidebar.swift"))
        try button("tool").performClick(nil); try await settle()
        XCTAssertTrue(descendants(try XCTUnwrap(window.contentView)).compactMap { $0 as? NSTextView }.contains { $0.string.contains("Input\n") && $0.string.contains("Sidebar source") })
        try await store.write(["messages": [["threadId": "new", "id": "tool", "kind": "tool", "text": "Sidebar source", "toolInput": "{\"file_path\":\"Updated.swift\"}"]]])
        await conversation.refreshLatest(); try await settle()
        XCTAssertTrue(descendants(try XCTUnwrap(window.contentView)).compactMap { $0 as? NSTextView }.contains { $0.string.contains("Updated.swift") && $0.string.contains("Sidebar source") })
        try button("work-turn:user").performClick(nil); try await settle()
        for appearance in [NSAppearance.Name.aqua, .darkAqua] {
            window.appearance = NSAppearance(named: appearance); try await settle()
            if let directory = ProcessInfo.processInfo.environment["HEY_CODE_WORK_CAPTURE_DIR"] {
                let frame = try XCTUnwrap(window.contentView?.superview)
                let bitmap = try XCTUnwrap(frame.bitmapImageRepForCachingDisplay(in: frame.bounds))
                frame.cacheDisplay(in: frame.bounds, to: bitmap)
                for (x,y) in [(0,0),(bitmap.pixelsWide-1,0),(0,bitmap.pixelsHigh-1),(bitmap.pixelsWide-1,bitmap.pixelsHigh-1)] {
                    XCTAssertLessThan(try XCTUnwrap(bitmap.colorAt(x:x,y:y)).alphaComponent, 0.05)
                }
                try XCTUnwrap(bitmap.representation(using: .png, properties: [:])).write(to: URL(fileURLWithPath: directory + "/work-" + appearance.rawValue + ".png"))
            }
        }
    }
    @MainActor func testPagingAndBackgroundRefreshPreserveFocusAndScrollAnchor() async throws {
        _ = NSApplication.shared
        let store = try await HistoryStore(path: ":memory:")
        try await store.write(["projects": [["id": "p", "title": "Project"]], "threads": (0..<180).map {
            ["id": "t\($0)", "projectId": "p", "title": "Thread \($0)", "provider": "codex", "updatedAt": 180 - $0] as [String: Any]
        }])
        let navigation = NavigationModel(store: store), conversation = ConversationModel(store: store)
        await navigation.refresh(); navigation.selectedThreadID = "t0"; await conversation.open("t0")
        let window = HeyCodeWindow(navigation: navigation, conversation: conversation)
        window.makeKeyAndOrderFront(nil); defer { window.close() }
        func descendants(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap(descendants) }
        func settle() async throws { try await Task.sleep(for: .milliseconds(120)); window.contentView?.layoutSubtreeIfNeeded() }
        try await settle()
        let outline = try XCTUnwrap(descendants(try XCTUnwrap(window.contentView)).compactMap { $0 as? NSOutlineView }.first)
        let scroll = try XCTUnwrap(outline.enclosingScrollView)
        XCTAssertTrue(window.makeFirstResponder(outline))
        outline.selectRowIndexes(IndexSet(integer: 30), byExtendingSelection: false)
        scroll.contentView.scroll(to: NSPoint(x: 0, y: outline.rect(ofRow: 30).minY + 7))
        scroll.reflectScrolledClipView(scroll.contentView)
        try await store.write(["threads": [["id": "fresh", "projectId": "p", "title": "New conversation", "provider": "claude", "updatedAt": 1000], ["id": "t30", "projectId": "p", "title": "Updated title", "provider": "codex", "updatedAt": 150]]])
        await navigation.refresh(); try await settle()
        XCTAssertEqual((outline.item(atRow: outline.selectedRow) as? ThreadNode)?.thread.id, "t30")
        XCTAssertEqual(outline.rect(ofRow: outline.selectedRow).minY - scroll.contentView.bounds.minY, -7, accuracy: 1)
        XCTAssertTrue(window.firstResponder === outline)
        XCTAssertEqual(navigation.selectedThreadID, "t0")
        outline.selectRowIndexes(IndexSet(integer: 80), byExtendingSelection: false)
        outline.scrollRowToVisible(80)
        let event = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: window.windowNumber, context: nil, characters: "\r", charactersIgnoringModifiers: "\r", isARepeat: false, keyCode: 36))
        window.sendEvent(event); try await settle()
        XCTAssertEqual(navigation.sidebarThreads.count, 160)
        XCTAssertEqual(outline.selectedRow, 80)
        XCTAssertTrue(outline.item(atRow: 80) is ThreadNode)
        XCTAssertEqual(navigation.selectedThreadID, "t0")
        XCTAssertTrue(window.firstResponder === outline)
    }
}
