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

    @MainActor func testRepositoryHeadingsGroupMachinesWithoutChangingThreadTargets() async throws {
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
        XCTAssertEqual(outline.numberOfChildren(ofItem: nil), 2, "Repository identity groups matching remotes, not matching names")
        let root = try XCTUnwrap((0..<outline.numberOfChildren(ofItem: nil)).compactMap { outline.child($0, ofItem: nil) as? ProjectGroup }.first { $0.project.id.hasPrefix("repository:") })
        outline.expandItem(root)
        XCTAssertEqual(outline.numberOfChildren(ofItem: root), 2)
        for index in 0..<2 {
            let checkout = try XCTUnwrap(outline.child(index, ofItem: root) as? ProjectGroup)
            outline.expandItem(checkout)
            await navigation.load(checkout)
        }
        try await Task.sleep(for: .milliseconds(200)); window.contentView?.layoutSubtreeIfNeeded()
        let mac = try XCTUnwrap(navigation.groups.first { $0.project.id == "mac" })
        let server = try XCTUnwrap(navigation.groups.first { $0.project.id == "server" })
        XCTAssertEqual(mac.threads.first?.thread.projectId, "mac"); XCTAssertEqual(server.threads.first?.thread.projectId, "server")
        for (group, title) in [(mac, "This Mac"), (server, "devbox")] {
            let row = outline.row(forItem: group)
            XCTAssertGreaterThanOrEqual(row, 0)
            let cell = try XCTUnwrap(outline.view(atColumn: 0, row: row, makeIfNecessary: true) as? NSTableCellView)
            XCTAssertEqual(cell.textField?.stringValue, title)
            XCTAssertTrue(descendants(cell).contains { $0.accessibilityIdentifier() == "project-new-thread-" + group.project.id })
        }
        outline.collapseItem(root)
        navigation.selectedThreadID = "chat-server"
        await navigation.reveal(try XCTUnwrap(server.threads.first?.thread))
        try await Task.sleep(for: .milliseconds(200)); window.contentView?.layoutSubtreeIfNeeded()
        XCTAssertTrue(outline.isItemExpanded(root))
        XCTAssertGreaterThanOrEqual(outline.row(forItem: try XCTUnwrap(server.threads.first)), 0)
        try capture(window, "repository-groups")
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
