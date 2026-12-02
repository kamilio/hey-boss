import AppKit
import SwiftUI
import XCTest
@testable import HeyCode

final class ProjectPickerReconciliationTests: XCTestCase {
    @MainActor func testVerifiedUnchangedImportRefreshesBrowsedPickerWithoutLosingSearchPosition() async throws {
        _ = NSApplication.shared
        let package = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let directory = package.appendingPathComponent(".build/project-picker-reconciliation-\(UUID().uuidString)")
        let cwd = directory.appendingPathComponent("Workspace 040 legacy")
        try FileManager.default.createDirectory(at: cwd, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = try await HistoryStore(path: directory.appendingPathComponent("history.sqlite").path)
        let file = directory.appendingPathComponent("history.jsonl")
        let records: [[String: Any]] = [
            ["type": "session_meta", "payload": ["id": "picker-reconciliation", "cwd": cwd.path]],
            ["type": "response_item", "payload": ["type": "message", "role": "assistant", "content": [["type": "output_text", "text": "Saved conversation"]]]],
        ]
        var source = Data()
        for record in records { source.append(try JSONSerialization.data(withJSONObject: record)); source.append(10) }
        try source.write(to: file)
        let request: [String: Any] = ["op": "import", "provider": "codex", "path": file.path, "ownerNodeId": "picker-owner"]
        let imported = try await store.json(request)
        let threadID = try XCTUnwrap(imported["threadId"] as? String)
        _ = try await store.json(["op": "openThread", "threadId": threadID])
        let before: ThreadDetail = try await store.call(["op": "thread", "id": threadID])
        let legacy = try XCTUnwrap(before.project), canonicalID = "configured-picker-project"
        XCTAssertEqual(legacy.title, "Workspace 040 legacy")
        try await store.write(["projects": (0..<240).map {
            ["id": "p\($0)", "title": String(format: "Workspace %03d", $0), "path": "/unrelated/\($0)", "environment": "Local"]
        }])
        _ = try await store.json(["op": "executionTargets", "items": [[
            "id": canonicalID, "host": "local", "node_id": "picker-owner", "cwd": cwd.path,
            "title": "Workspace 091 canonical", "local": true, "available": true,
        ]]])
        let discovered: ThreadDetail = try await store.call(["op": "thread", "id": threadID])
        XCTAssertEqual(discovered.thread?.projectId, legacy.id, "Target discovery alone must not migrate unverified history")
        let navigation = NavigationModel(store: store)
        await navigation.refresh(project: legacy)
        try await navigation.flushProjectSelection()
        XCTAssertEqual(navigation.selectedProjectIDs, [legacy.id])
        let window = NSWindow(contentRect: NSRect(x: 200, y: 200, width: 500, height: 500), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        let anchor = ProjectPopover.Anchor(frame: NSRect(x: 20, y: 430, width: 28, height: 28))
        window.contentView?.addSubview(anchor); window.makeKeyAndOrderFront(nil)
        defer { anchor.close(keyboard: false); window.close() }
        var chosen: [String?] = []
        anchor.choose = { project, toggle in XCTAssertFalse(toggle); chosen.append(project?.id) }
        anchor.show(store: store, selectedIDs: navigation.selectedProjectIDs, revision: navigation.catalogRevision)
        func descendants(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap(descendants) }
        func settle() async throws {
            try await Task.sleep(for: .milliseconds(220))
            for target in [window] + (window.childWindows ?? []) { target.contentView?.layoutSubtreeIfNeeded(); target.displayIfNeeded() }
        }
        try await settle()
        let panel = try XCTUnwrap(window.childWindows?.first as? ProjectPopover.Panel)
        let editor = try XCTUnwrap(panel.firstResponder as? NSTextView)
        let table = try XCTUnwrap(descendants(try XCTUnwrap(panel.contentView)).compactMap { $0 as? NSTableView }.first)
        let rows = try XCTUnwrap(table.delegate as? ProjectSelectorRows.Coordinator)
        let scroll = try XCTUnwrap(table.enclosingScrollView)
        editor.insertText("Workspace", replacementRange: NSRange(location: NSNotFound, length: 0)); try await settle()
        rows.owner.choose(.more, false); try await settle()
        XCTAssertEqual(rows.owner.projects.count, 160)
        XCTAssertTrue(rows.owner.projects.contains { $0.id == legacy.id })
        XCTAssertTrue(rows.owner.projects.contains { $0.id == canonicalID })
        XCTAssertTrue(rows.owner.hasMore)
        let loaded = rows.owner.projects, revision = navigation.catalogRevision
        editor.setSelectedRange(NSRange(location: 3, length: 2))
        rows.owner.hover(.project("p88"), NSPoint(x: NSEvent.mouseLocation.x + 100, y: NSEvent.mouseLocation.y)); try await settle()
        let anchorRow = try XCTUnwrap(rows.row(for: .project("p85")))
        scroll.contentView.scroll(to: NSPoint(x: scroll.contentView.bounds.minX, y: table.rect(ofRow: anchorRow).minY + 7))
        scroll.reflectScrolledClipView(scroll.contentView)
        let anchorOffset = table.rect(ofRow: anchorRow).minY - scroll.contentView.bounds.minY

        let reconciled = try await store.json(request)
        XCTAssertEqual(reconciled["changed"] as? Bool, true, "Verified unchanged history must publish the ownership move")
        XCTAssertEqual(reconciled["records"] as? Int, 0)
        XCTAssertEqual(reconciled["messages"] as? Int, 0)
        XCTAssertEqual(try Data(contentsOf: file), source)
        let after: ThreadDetail = try await store.call(["op": "thread", "id": threadID])
        XCTAssertEqual(after.thread?.projectId, canonicalID)
        let transcript: TranscriptPage = try await store.call(["op": "messages", "threadId": threadID])
        XCTAssertEqual(transcript.items.map(\.text), ["Saved conversation"])
        await navigation.refresh(projects: navigation.selectedProjects)
        try await navigation.flushProjectSelection()
        XCTAssertEqual(navigation.selectedProjectIDs, [canonicalID])
        XCTAssertGreaterThan(navigation.catalogRevision, revision)
        anchor.show(store: store, selectedIDs: navigation.selectedProjectIDs, revision: navigation.catalogRevision)
        try await settle()

        XCTAssertTrue(panel.isVisible); XCTAssertTrue(panel.firstResponder === editor)
        XCTAssertEqual(editor.string, "Workspace"); XCTAssertEqual(editor.selectedRange(), NSRange(location: 3, length: 2))
        XCTAssertEqual(rows.owner.selectedIDs, [canonicalID])
        XCTAssertNil(rows.row(for: .project(legacy.id)), "The emptied legacy project must disappear from the open picker")
        XCTAssertEqual(rows.owner.projects.count, 159, "Reconciliation removes only the empty legacy row from the browsed pages")
        XCTAssertEqual(rows.owner.projects.filter { $0.id != canonicalID }, loaded.filter { $0.id != legacy.id && $0.id != canonicalID }, "Unrelated loaded project values and order remain unchanged")
        XCTAssertTrue(rows.owner.hasMore)
        XCTAssertEqual(rows.value(for: table.selectedRow), .project("p88"), "Reconciliation preserves the surviving keyboard highlight")
        let refreshedAnchorRow = try XCTUnwrap(rows.row(for: .project("p85")))
        XCTAssertEqual(table.rect(ofRow: refreshedAnchorRow).minY - scroll.contentView.bounds.minY, anchorOffset, accuracy: 1, "Removing a legacy row above the viewport preserves its surviving scroll anchor")
        let canonicalRow = try XCTUnwrap(rows.row(for: .project(canonicalID)))
        XCTAssertTrue(table.visibleRect.intersects(table.rect(ofRow: canonicalRow)))
        let canonicalCell = try XCTUnwrap(table.view(atColumn: 0, row: canonicalRow, makeIfNecessary: true))
        XCTAssertTrue(canonicalCell.isAccessibilitySelected(), "The canonical project owns the selected badge")
        let highlightedCell = try XCTUnwrap(table.view(atColumn: 0, row: table.selectedRow, makeIfNecessary: true))
        XCTAssertFalse(highlightedCell.isAccessibilitySelected(), "The surviving highlight must not acquire the scope badge")
        let enter = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: panel.windowNumber, context: nil, characters: "\r", charactersIgnoringModifiers: "\r", isARepeat: false, keyCode: 36))
        NSApp.postEvent(enter, atStart: true)
        NSApp.sendEvent(try XCTUnwrap(NSApp.nextEvent(matching: .keyDown, until: .distantPast, inMode: .default, dequeue: true)))
        try await settle()
        XCTAssertEqual(chosen, ["p88"], "Return activates the refreshed highlighted row rather than the removed legacy project")
        XCTAssertFalse(panel.isVisible)
    }
}
