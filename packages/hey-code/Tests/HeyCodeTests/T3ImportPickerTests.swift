import AppKit
import SwiftUI
import XCTest
@testable import HeyCode

final class T3ImportPickerTests: XCTestCase {
    @MainActor func testT3ActionIsAvailableInNewThreadStarterAndBackRestoresSearch() async throws {
        _ = NSApplication.shared
        let store = try await HistoryStore(path: ":memory:")
        try await store.write(["projects": [["id": "p", "title": "Project"]]])
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 576, height: 320), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = NSHostingView(rootView: CommandPalette(store: store, startsWithProjects: true, open: { _ in XCTFail("Searching must not import") }, chooseProject: { _ in }, newThread: { _ in XCTFail("Searching must not create a thread") }))
        window.makeKeyAndOrderFront(nil); defer { window.close() }
        try await Task.sleep(for: .milliseconds(250))
        let editor = try XCTUnwrap(window.firstResponder as? NSTextView)
        editor.insertText("t3", replacementRange: NSRange(location: 0, length: editor.string.utf16.count))
        try await Task.sleep(for: .milliseconds(250)); window.contentView?.layoutSubtreeIfNeeded()
        let table = try XCTUnwrap(descendants(try XCTUnwrap(window.contentView)).compactMap { $0 as? NSTableView }.first)
        let rows = try XCTUnwrap(table.delegate as? CommandPaletteRows.Coordinator)
        XCTAssertEqual(rows.actions, [.importT3])
        XCTAssertEqual((0..<table.numberOfRows).compactMap { table.view(atColumn: 0, row: $0, makeIfNecessary: true)?.accessibilityLabel() }.filter { $0 == "Import T3 threads…" }.count, 1)
        let model = rows.owner.model
        XCTAssertTrue(rows.activate(.importT3))
        XCTAssertTrue(model.t3Import); XCTAssertFalse(model.projectsOnly); XCTAssertEqual(model.query, "")
        model.back()
        XCTAssertFalse(model.t3Import); XCTAssertTrue(model.projectsOnly); XCTAssertEqual(model.query, "t3")
        await model.load()
        try capture(window, "t3-import-action")
    }

    @MainActor func testFlatWorkspaceKeepsConfiguredMachinesAndThreadTargetsDistinct() async throws {
        _ = NSApplication.shared
        let store = try await HistoryStore(path: ":memory:")
        let targets: [[String: Any]] = [
            ["id": "mac", "title": "poe-code", "host": "local", "node_id": "mac-node", "cwd": "/repo/mac", "local": true, "repository": "github.com/poe-platform/poe-code"],
            ["id": "server", "title": "poe-code", "host": "devbox", "node_id": "server-node", "cwd": "/repo/server", "repository": "github.com/poe-platform/poe-code"],
            ["id": "different", "title": "poe-code", "host": "other", "node_id": "other-node", "cwd": "/repo/other", "repository": "github.com/another-owner/poe-code"],
        ]
        _ = try await store.json(["op": "executionTargets", "items": targets])
        try await store.write(["threads": targets.map { ["id": "chat-" + ($0["id"] as! String), "projectId": $0["id"]!, "title": "Chat on " + ($0["host"] as! String), "provider": "codex"] }])
        let navigation = NavigationModel(store: store), conversation = ConversationModel(store: store)
        await navigation.refresh()
        let window = HeyCodeWindow(navigation: navigation, conversation: conversation)
        window.makeKeyAndOrderFront(nil); defer { window.close() }
        try await Task.sleep(for: .milliseconds(200)); window.contentView?.layoutSubtreeIfNeeded()
        let outline = try XCTUnwrap(descendants(try XCTUnwrap(window.contentView)).compactMap { $0 as? NSOutlineView }.first)
        XCTAssertEqual(outline.numberOfChildren(ofItem: nil), 3)
        let threads = (0..<outline.numberOfRows).compactMap { outline.item(atRow: $0) as? ThreadNode }
        XCTAssertEqual(Set(threads.compactMap(\.thread.projectId)), ["mac", "server", "different"])
        for node in threads {
            XCTAssertNil(outline.parent(forItem: node))
            XCTAssertFalse(outline.isExpandable(node))
            let row = outline.row(forItem: node)
            let cell = try XCTUnwrap(outline.view(atColumn: 0, row: row, makeIfNecessary: true) as? NSTableCellView)
            XCTAssertEqual(cell.textField?.stringValue, node.thread.title)
            XCTAssertFalse(try XCTUnwrap(cell.imageView).isHidden)
        }
        navigation.selectedThreadID = "chat-server"
        await navigation.reveal(try XCTUnwrap(threads.first { $0.thread.id == "chat-server" }).thread)
        try await Task.sleep(for: .milliseconds(200)); window.contentView?.layoutSubtreeIfNeeded()
        XCTAssertEqual((outline.item(atRow: outline.selectedRow) as? ThreadNode)?.thread.projectId, "server")
        try capture(window, "flat-machine-threads")
        let binding = try await store.json(["op": "bindExecution", "threadId": "chat-server", "session": "test-session"])
        let execution = try XCTUnwrap(binding["execution"] as? [String: Any])
        XCTAssertEqual(execution["nodeId"] as? String, "server-node")
        XCTAssertEqual((execution["launch"] as? [String: Any])?["cwd"] as? String, "/repo/server")
    }

    @MainActor private func descendants(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap(descendants) }
    @MainActor private func capture(_ window: NSWindow, _ name: String) throws {
        guard let directory = ProcessInfo.processInfo.environment["HEY_CODE_TEST_SCREENSHOTS"] else { return }
        let view = try XCTUnwrap(window.contentView?.superview)
        view.layoutSubtreeIfNeeded(); window.displayIfNeeded()
        let bitmap = try XCTUnwrap(view.bitmapImageRepForCachingDisplay(in: view.bounds))
        view.cacheDisplay(in: view.bounds, to: bitmap)
        try XCTUnwrap(bitmap.representation(using: .png, properties: [:])).write(to: URL(fileURLWithPath: directory).appendingPathComponent(name + ".png"))
    }
}
