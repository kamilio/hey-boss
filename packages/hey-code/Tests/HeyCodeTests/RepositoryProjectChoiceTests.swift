import AppKit
import SwiftUI
import XCTest
@testable import HeyCode

final class RepositoryProjectChoiceTests: XCTestCase {
    @MainActor func testRepositoryChoiceFiltersEveryCheckoutAndRestoresOneSelection() async throws {
        let store = try await HistoryStore(path: ":memory:")
        _ = try await store.json(["op": "executionTargets", "items": [
            ["id": "local", "title": "poe-code", "host": "local", "node_id": "mac", "cwd": "/local/code", "repository": "github.com/poe-platform/poe-code", "local": true],
            ["id": "remote", "title": "poe-code", "host": "devbox", "node_id": "server", "cwd": "/remote/code", "repository": "github.com/poe-platform/poe-code"],
            ["id": "boss", "title": "hey-boss", "host": "local", "node_id": "mac", "cwd": "/local/boss", "repository": "github.com/kamilio/hey-boss", "local": true]
        ]])
        try await store.write(["threads": [
            ["id": "local-chat", "projectId": "local", "title": "Matching local chat", "provider": "codex"],
            ["id": "remote-chat", "projectId": "remote", "title": "Matching remote chat", "provider": "codex"],
            ["id": "boss-chat", "projectId": "boss", "title": "Matching other chat", "provider": "codex"]
        ]])
        let page: ProjectPage = try await store.call(["op": "projectChoices", "workspace": true])
        XCTAssertEqual(page.items.map(\.title), ["hey-boss", "poe-code"])
        let choice = try XCTUnwrap(page.items.last)
        let palette = CommandPaletteModel(store: store, currentProjectID: "remote", startsWithProjects: true)
        await palette.load()
        XCTAssertEqual(palette.visibleProjects.map(\.id), ["local", "boss"])
        palette.query = "devbox"
        await palette.load()
        XCTAssertEqual(palette.visibleProjects.map(\.id), ["local"])
        let navigation = NavigationModel(store: store)
        await navigation.refresh(project: choice)
        XCTAssertEqual(navigation.selectedProjects.count, 1)
        XCTAssertEqual(navigation.selectedProjectIDs, ["local", "remote"])
        XCTAssertEqual(Set(navigation.sidebarThreads.map { $0.thread.id }), ["local-chat", "remote-chat"])
        navigation.search = "Matching"
        await navigation.searchThreads()
        XCTAssertEqual(Set(navigation.searchResults.map(\.id)), ["local-chat", "remote-chat"])
        await navigation.refresh(projects: navigation.selectedProjects)
        XCTAssertEqual(navigation.selectedProject?.scopeIDs, ["local", "remote"])
        try await navigation.flushProjectSelection()
        let restored = NavigationModel(store: store)
        await restored.restoreProjectSelection()
        XCTAssertEqual(restored.selectedProjects.count, 1)
        XCTAssertEqual(restored.selectedProjectIDs, ["local", "remote"])
        try await restored.flushProjectSelection()

        _ = NSApplication.shared
        let window = NSWindow(contentRect: NSRect(x: 100, y: 100, width: 288, height: 180), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = NSHostingView(rootView: ProjectSelector(store: store, selectedIDs: restored.selectedProjectIDs) { _, _ in })
        window.makeKeyAndOrderFront(nil)
        defer { window.close() }
        try await Task.sleep(for: .milliseconds(250))
        func descendants(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap(descendants) }
        let table = try XCTUnwrap(descendants(try XCTUnwrap(window.contentView)).compactMap { $0 as? NSTableView }.first)
        let rows = try XCTUnwrap(table.delegate as? ProjectSelectorRows.Coordinator)
        XCTAssertEqual(rows.owner.projects.map(\.title), ["hey-boss", "poe-code"])
        XCTAssertEqual(rows.value(for: table.selectedRow), .project("local"))
    }
}
