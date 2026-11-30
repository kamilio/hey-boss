import AppKit
import SwiftUI
import SQLite3
import XCTest
@testable import HeyCode

final class CommandPaletteReconciliationTests: XCTestCase {
    private let legacy = "local:/work/palette", configured = "checkout:palette"

    private func fixture(configuredTitle: String = "ZZZ Configured") async throws -> (HistoryStore, URL) {
        let package = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let directory = package.appendingPathComponent(".build/command-palette-reconcile-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        addTeardownBlock { try FileManager.default.removeItem(at: directory) }
        let path = directory.appendingPathComponent("history.sqlite")
        let store = try await HistoryStore(path: path.path)
        var projects = (0..<180).map { ["id": String(format: "p%03d", $0), "title": String(format: "Project %03d", $0)] }
        projects += [["id": legacy, "title": "AAA Legacy", "path": "/work/palette"], ["id": configured, "title": configuredTitle, "path": "/work/palette"]]
        try await store.write(["projects": projects, "threads": [
            ["id": "legacy-chat", "projectId": legacy, "title": "Saved conversation", "provider": "codex"],
            ["id": "legacy-child", "projectId": legacy, "parentId": "legacy-chat", "title": "Saved subagent", "provider": "codex"]
        ]])
        return (store, path)
    }

    private func reconcile(at path: URL) throws {
        var database: OpaquePointer?
        guard sqlite3_open(path.path, &database) == SQLITE_OK else { throw CodeError(message: "Cannot open palette fixture") }
        defer { sqlite3_close(database) }
        let sql = "UPDATE threads SET origin_project_id=project_id,project_id='checkout:palette' WHERE project_id='local:/work/palette'"
        guard sqlite3_exec(database, sql, nil, nil, nil) == SQLITE_OK else {
            throw CodeError(message: String(cString: sqlite3_errmsg(database)))
        }
    }

    private func revision(_ store: HistoryStore) async throws -> Int64 {
        let page: ProjectPage = try await store.call(["op": "projects", "limit": 1])
        return page.revision
    }

    @MainActor func testInitialLoadPinsCanonicalProjectBeyondFirstPage() async throws {
        let (store, path) = try await fixture()
        try reconcile(at: path)
        let model = CommandPaletteModel(store: store, currentProjectID: legacy, startsWithProjects: true)
        await model.load()
        XCTAssertTrue(model.resultsCurrent); XCTAssertTrue(model.moreProjects)
        XCTAssertEqual(model.projects.count, 80)
        XCTAssertEqual(model.visibleProjects.first?.id, configured)
        XCTAssertEqual(model.visibleProjects.count, 81)
        XCTAssertFalse(model.visibleProjects.contains { $0.id == legacy })
        await model.load(more: .projects)
        XCTAssertEqual(model.projects.count, 160)
        XCTAssertEqual(model.visibleProjects.first?.id, configured)
        XCTAssertEqual(Set(model.visibleProjects.map(\.id)).count, model.visibleProjects.count)
        XCTAssertNil(model.error)
    }

    @MainActor func testCatalogRefreshUpdatesLoadedConversationProjectDetails() async throws {
        let (store, path) = try await fixture()
        let model = CommandPaletteModel(store: store)
        model.query = "Saved"; await model.load()
        let ids = model.threads.map(\.id)
        XCTAssertEqual(ids.count, 2)
        XCTAssertTrue(model.threads.allSatisfy { $0.projectId == legacy })
        try reconcile(at: path)
        try await store.write(["projects": [["id": configured, "title": "Renamed checkout", "environment": "Server", "iconPath": "brand.svg"]]])
        await model.updateCatalog(revision: try await revision(store))
        XCTAssertEqual(model.query, "Saved"); XCTAssertTrue(model.resultsCurrent)
        XCTAssertEqual(model.threads.map(\.id), ids)
        XCTAssertTrue(model.threads.allSatisfy { $0.projectId == configured })
        XCTAssertTrue(model.threads.allSatisfy { $0.projectTitle == "Renamed checkout" && $0.environment == "Server" && $0.iconPath == "brand.svg" })
        XCTAssertNil(model.error)
    }

    @MainActor func testRecentThreadsRefreshProjectMetadataWithoutReturningConversationBodies() async throws {
        let (store, _) = try await fixture()
        let body = String(repeating: "full-body-sentinel ", count: 30_000)
        try await store.write(["messages": [["threadId": "legacy-chat", "id": "large", "kind": "assistant", "text": body]]])
        let model = CommandPaletteModel(store: store)
        await model.load()
        let ids = model.threads.map(\.id)
        XCTAssertEqual(ids.count, 2)
        XCTAssertTrue(model.query.isEmpty); XCTAssertTrue(model.visibleProjects.isEmpty)
        try await store.write(["projects": [[
            "id": legacy, "title": "Renamed recent project", "path": "/work/renamed", "environment": "Remote server", "iconPath": "recent.svg",
        ]]])
        await model.updateCatalog(revision: try await revision(store))
        XCTAssertEqual(model.threads.map(\.id), ids)
        XCTAssertTrue(model.threads.allSatisfy {
            $0.projectTitle == "Renamed recent project" && $0.path == "/work/renamed"
                && $0.environment == "Remote server" && $0.iconPath == "recent.svg"
        })
        XCTAssertTrue(model.resultsCurrent); XCTAssertTrue(model.query.isEmpty)
        XCTAssertFalse(model.moreThreads); XCTAssertNil(model.error)
        let response = try await store.json(["op": "refreshSearchThreads", "query": "", "retainedCount": 80])
        let data = try JSONSerialization.data(withJSONObject: response)
        XCTAssertLessThan(data.count, 8_192, "Refreshing recent rows transfers metadata, independent of transcript size")
        XCTAssertFalse(String(decoding: data, as: UTF8.self).contains("full-body-sentinel"))
    }

    @MainActor func testProjectRenameRefillsBrowsedThreadPrefixAndAdvancesCursorWithoutDuplicates() async throws {
        let (store, _) = try await fixture()
        try await store.write(["projects": [
            ["id": "removed", "title": "Needle outgoing"],
            ["id": "stable", "title": "Needle stable"],
            ["id": "incoming", "title": "Unrelated newcomer"],
        ]])
        var threads: [[String: Any]] = []
        for (project, count, time) in [("removed", 120, 5000), ("stable", 200, 3000), ("incoming", 20, 6000)] {
            threads += (0..<count).map {
                ["id": "\(project)-\($0)", "projectId": project, "title": "Conversation \($0)", "provider": "codex", "updatedAt": time - $0]
            }
        }
        try await store.write(["threads": threads])
        let model = CommandPaletteModel(store: store)
        model.query = "Needle"; await model.load(); await model.load(more: .threads)
        XCTAssertEqual(model.threads.map(\.id), (0..<120).map { "removed-\($0)" } + (0..<40).map { "stable-\($0)" })
        XCTAssertTrue(model.moreThreads)

        try await store.write(["projects": [
            ["id": "removed", "title": "Archived project"],
            ["id": "incoming", "title": "Needle newcomer"],
            ["id": "stable", "title": "Needle stable renamed", "environment": "Server", "iconPath": "stable.svg"],
        ]])
        await model.updateCatalog(revision: try await revision(store))
        let refreshed = (0..<20).map { "incoming-\($0)" } + (0..<140).map { "stable-\($0)" }
        XCTAssertEqual(model.threads.map(\.id), refreshed)
        XCTAssertEqual(model.threads.count, 160, "Catalog changes retain the browsed prefix size when enough matches remain")
        XCTAssertEqual(Set(model.threads.map(\.id)).count, 160)
        XCTAssertTrue(model.threads.filter { $0.projectId == "stable" }.allSatisfy {
            $0.projectTitle == "Needle stable renamed" && $0.environment == "Server" && $0.iconPath == "stable.svg"
        })
        XCTAssertTrue(model.moreThreads); XCTAssertTrue(model.resultsCurrent); XCTAssertEqual(model.query, "Needle")

        await model.load(more: .threads)
        let complete = (0..<20).map { "incoming-\($0)" } + (0..<200).map { "stable-\($0)" }
        XCTAssertEqual(model.threads.map(\.id), complete, "More continues after the refreshed last row, not the old cursor")
        XCTAssertEqual(Set(model.threads.map(\.id)).count, 220)
        XCTAssertFalse(model.moreThreads); XCTAssertNil(model.error)
    }

    @MainActor func testHeldCatalogRefreshCannotRestoreThreadsFromSupersededQueryOrMode() async throws {
        for leaveSubmenu in [false, true] {
            let (store, _) = try await fixture()
            try await store.write(["threads": [["id": "needle-chat", "projectId": configured, "title": "Needle conversation", "provider": "claude", "updatedAt": 100]]])
            let model = CommandPaletteModel(store: store)
            model.query = leaveSubmenu ? "Needle" : "Saved"; await model.load()
            if leaveSubmenu {
                _ = await model.beginNewThread(); await model.load()
                XCTAssertTrue(model.projectsOnly); XCTAssertTrue(model.threads.isEmpty)
            } else { XCTAssertEqual(model.threads.count, 2) }
            try await store.write(["projects": [["id": configured, "title": "Refreshed configured project", "environment": "Server"]]])
            let changedRevision = try await revision(store)
            let entered = DispatchSemaphore(value: 0), release = DispatchSemaphore(value: 0)
            let held = Task.detached { await store.holdForRaceTest(entered: entered, release: release) }
            defer { release.signal() }
            XCTAssertEqual(entered.wait(timeout: .now() + 2), .success)
            let obsolete = Task { await model.updateCatalog(revision: changedRevision) }
            for _ in 0..<100 where !model.loading { try await Task.sleep(for: .milliseconds(2)) }
            XCTAssertTrue(model.loading)
            if leaveSubmenu { model.back() } else { model.query = "Needle" }
            let current = Task { await model.load() }
            for _ in 0..<100 where !model.loading { try await Task.sleep(for: .milliseconds(2)) }
            XCTAssertTrue(model.loading)
            release.signal(); await held.value; await obsolete.value; await current.value
            XCTAssertEqual(model.query, "Needle"); XCTAssertFalse(model.projectsOnly)
            XCTAssertTrue(model.resultsCurrent)
            XCTAssertEqual(model.threads.map(\.id), ["needle-chat"])
            XCTAssertEqual(model.threads.first?.projectTitle, "Refreshed configured project")
            XCTAssertEqual(model.threads.first?.environment, "Server")
            XCTAssertFalse(model.loading); XCTAssertNil(model.error)
        }
    }

    @MainActor func testCatalogDeltaReconcilesPinWithoutDiscardingPagesOrderOrQuery() async throws {
        let (store, path) = try await fixture()
        let model = CommandPaletteModel(store: store, currentProjectID: legacy, startsWithProjects: true)
        await model.load(); await model.load(more: .projects)
        let browsed = model.projects.map(\.id)
        XCTAssertEqual(browsed.count, 160); XCTAssertEqual(model.visibleProjects.first?.id, legacy)
        try reconcile(at: path)
        try await store.write(["projects": [["id": "p100", "title": "Renamed loaded project"]]])
        await model.updateCatalog(revision: try await revision(store))
        XCTAssertEqual(model.projects.map(\.id), browsed.filter { $0 != legacy })
        XCTAssertEqual(model.projects.first { $0.id == "p100" }?.title, "Renamed loaded project")
        XCTAssertEqual(model.visibleProjects.first?.id, configured)
        XCTAssertFalse(model.visibleProjects.contains { $0.id == legacy })
        XCTAssertTrue(model.moreProjects); XCTAssertTrue(model.resultsCurrent)

        model.query = "  Project 1  "; await model.load()
        let filtered = model.visibleProjects.map(\.id)
        XCTAssertEqual(filtered.count, 79)
        try await store.write(["projects": [
            ["id": "p110", "title": "No longer matching"],
            ["id": "p179", "title": "Project 179 updated"],
            ["id": "p005", "title": "Project 105 newcomer"]
        ]])
        await model.updateCatalog(revision: try await revision(store))
        XCTAssertEqual(model.query, "  Project 1  "); XCTAssertTrue(model.resultsCurrent)
        XCTAssertEqual(model.visibleProjects.filter { $0.id != "p005" }.map(\.id), filtered.filter { $0 != "p110" })
        XCTAssertTrue(model.visibleProjects.contains { $0.id == "p005" })
        XCTAssertEqual(model.visibleProjects.first { $0.id == "p179" }?.title, "Project 179 updated")
        XCTAssertFalse(model.visibleProjects.contains { [legacy, configured].contains($0.id) })
        XCTAssertFalse(model.moreProjects); XCTAssertNil(model.error)
    }

    @MainActor func testCatalogRevisionDuringPagingAndSupersedingQueryCannotRestoreStaleResults() async throws {
        let (store, path) = try await fixture()
        let model = CommandPaletteModel(store: store, currentProjectID: legacy, startsWithProjects: true)
        await model.load()
        try reconcile(at: path)
        try await store.write(["projects": [["id": "p010", "title": "Project 010 updated"]]])
        let changedRevision = try await revision(store)
        do {
            let entered = DispatchSemaphore(value: 0), release = DispatchSemaphore(value: 0)
            let held = Task.detached { await store.holdForRaceTest(entered: entered, release: release) }
            defer { release.signal() }
            XCTAssertEqual(entered.wait(timeout: .now() + 2), .success)
            let paging = Task { await model.load(more: .projects) }
            for _ in 0..<100 where !model.loading { try await Task.sleep(for: .milliseconds(2)) }
            XCTAssertTrue(model.loading)
            var started = false
            let update = Task { started = true; await model.updateCatalog(revision: changedRevision) }
            for _ in 0..<100 where !started { try await Task.sleep(for: .milliseconds(2)) }
            XCTAssertTrue(started)
            release.signal(); await held.value; await paging.value; await update.value
        }
        XCTAssertEqual(model.projects.map(\.id), (0..<159).map { String(format: "p%03d", $0) })
        XCTAssertEqual(model.visibleProjects.first?.id, configured)
        XCTAssertEqual(model.projects.first { $0.id == "p010" }?.title, "Project 010 updated")
        XCTAssertTrue(model.moreProjects); XCTAssertTrue(model.resultsCurrent)

        model.query = "Project 1"; await model.load()
        try await store.write(["projects": [["id": "p110", "title": "Gone from the query"]]])
        let filteredRevision = try await revision(store)
        let entered = DispatchSemaphore(value: 0), release = DispatchSemaphore(value: 0)
        let held = Task.detached { await store.holdForRaceTest(entered: entered, release: release) }
        defer { release.signal() }
        XCTAssertEqual(entered.wait(timeout: .now() + 2), .success)
        var started = false
        let obsolete = Task { started = true; await model.updateCatalog(revision: filteredRevision) }
        for _ in 0..<100 where !started { try await Task.sleep(for: .milliseconds(2)) }
        XCTAssertTrue(started)
        model.query = "179"
        let current = Task { await model.load() }
        for _ in 0..<100 where !model.loading { try await Task.sleep(for: .milliseconds(2)) }
        XCTAssertTrue(model.loading)
        release.signal(); await held.value; await obsolete.value; await current.value
        XCTAssertEqual(model.query, "179"); XCTAssertTrue(model.resultsCurrent)
        XCTAssertEqual(model.visibleProjects.map(\.id), ["p179"])
        XCTAssertFalse(model.loading); XCTAssertNil(model.error)
    }

    @MainActor func testOpenPaletteReconciliationPreservesEditorAndVisibleAnchorAndEnterUsesCanonicalPin() async throws {
        _ = NSApplication.shared
        let (store, path) = try await fixture(configuredTitle: "Project 050 configured")
        var created: [String?] = []
        func palette(_ revision: Int64) -> CommandPalette {
            CommandPalette(store: store, currentProjectID: legacy, startsWithProjects: true, catalogRevision: revision,
                open: { _ in XCTFail("Unexpected conversation") }, chooseProject: { _ in XCTFail("Unexpected scope change") }, newThread: { created.append($0) })
        }
        let controller = NSHostingController(rootView: palette(try await revision(store)))
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 576, height: 420), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false; window.contentViewController = controller
        window.makeKeyAndOrderFront(nil); defer { window.close() }
        try await settle(window)
        let editor = try XCTUnwrap(window.firstResponder as? NSTextView)
        editor.insertText("  ", replacementRange: NSRange(location: NSNotFound, length: 0)); try await settle(window)
        let table = try XCTUnwrap(descendants(try XCTUnwrap(window.contentView)).compactMap { $0 as? NSTableView }.first)
        let rows = try XCTUnwrap(table.delegate as? CommandPaletteRows.Coordinator)
        await rows.owner.model.load(more: .projects); try await settle(window)
        let scroll = try XCTUnwrap(table.enclosingScrollView)
        let row = try XCTUnwrap(rows.row(for: .project("p100")))
        scroll.contentView.scroll(to: NSPoint(x: scroll.contentView.bounds.minX, y: table.rect(ofRow: row).minY + 7))
        scroll.reflectScrolledClipView(scroll.contentView); try await settle(window)
        let offset = table.rect(ofRow: row).minY - scroll.contentView.bounds.minY
        editor.setSelectedRange(NSRange(location: 1, length: 0))
        XCTAssertNil(rows.owner.selection)
        let browsed = rows.owner.model.projects.map(\.id)
        try reconcile(at: path)
        controller.rootView = palette(try await revision(store)); try await settle(window)
        XCTAssertTrue(window.firstResponder === editor)
        XCTAssertEqual(editor.string, "  "); XCTAssertEqual(editor.selectedRange(), NSRange(location: 1, length: 0))
        XCTAssertTrue(table.delegate === rows)
        XCTAssertEqual(rows.owner.model.projects.map(\.id), browsed.filter { $0 != legacy })
        XCTAssertEqual(rows.owner.model.visibleProjects.first?.id, configured)
        XCTAssertFalse(rows.owner.model.visibleProjects.contains { $0.id == legacy })
        let currentRow = try XCTUnwrap(rows.row(for: .project(configured)))
        let currentCell = try XCTUnwrap(table.view(atColumn: 0, row: currentRow, makeIfNecessary: true))
        XCTAssertTrue(currentCell.accessibilityHelp()?.hasPrefix("Current ·") == true)
        XCTAssertNil(rows.owner.selection, "A catalog refresh must not manufacture a keyboard highlight")
        let survivingRow = try XCTUnwrap(rows.row(for: .project("p100")))
        XCTAssertEqual(table.rect(ofRow: survivingRow).minY - scroll.contentView.bounds.minY, offset, accuracy: 1)
        editor.selectAll(nil); editor.insertText("configured", replacementRange: NSRange(location: NSNotFound, length: 0))
        try await settle(window)
        let filteredRow = try XCTUnwrap(rows.row(for: .project(configured)))
        let filteredCell = try XCTUnwrap(table.view(atColumn: 0, row: filteredRow, makeIfNecessary: true))
        XCTAssertTrue(filteredCell.accessibilityHelp()?.hasPrefix("Current ·") == true, "Searching retains the resolved current-project label")
        editor.selectAll(nil); editor.insertText("  ", replacementRange: NSRange(location: NSNotFound, length: 0))
        try await settle(window)
        window.sendEvent(try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: window.windowNumber, context: nil, characters: "\r", charactersIgnoringModifiers: "\r", isARepeat: false, keyCode: 36)))
        try await settle(window)
        XCTAssertEqual(created, [configured], "Return without a highlight must use the reconciled pinned project")
    }

    @MainActor private func settle(_ window: NSWindow) async throws {
        try await Task.sleep(for: .milliseconds(300)); window.contentView?.layoutSubtreeIfNeeded(); window.displayIfNeeded()
    }
    @MainActor private func descendants(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap(descendants) }
}
