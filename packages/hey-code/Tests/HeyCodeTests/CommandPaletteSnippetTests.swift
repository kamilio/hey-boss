import AppKit
import SQLite3
import SwiftUI
import XCTest
@testable import HeyCode

final class CommandPaletteSnippetTests: XCTestCase {
    @MainActor func testNativeBodyMatchesShowSpeakerSnippetAndHighlightsInBothAppearances() async throws {
        _ = NSApplication.shared
        let (store, directory) = try await fixture()
        defer { try? FileManager.default.removeItem(at: directory) }
        let titles = ["Focus the composer after a restart", "Resume work on the owning server", "Check the reconnect logs", "Keep the draft through reconnects", "Search older saved work", "Keep agent goals running", "Restore the selected project", "Show subagent progress"]
        let kinds = ["user", "assistant", "tool", "reasoning", "user", "assistant", "tool", "assistant"]
        let bodies = [
            "Keep the lighthouse service reachable when I switch projects.",
            "The lighthouse connection now resumes on its original server.",
            "Checked lighthouse reconnects: 24 requests completed without duplicates.",
            "Preserve lighthouse ownership before restoring the active session.",
            "Find the earlier lighthouse conversation in my saved work.",
            "The lighthouse goal continues while its window is closed.",
            "Read lighthouse state from the owning project.",
            "The lighthouse subagent finished its validation.",
        ]
        try await store.write(["projects": [["id": "orchard", "title": "Orchard", "environment": "Studio"]],
            "threads": titles.enumerated().map { index, title in
                ["id": "thread-\(index)", "projectId": "orchard", "title": title, "provider": index.isMultiple(of: 2) ? "codex" : "claude", "updatedAt": 1000 - index] as [String: Any]
            }, "messages": bodies.enumerated().map { index, text in
                ["threadId": "thread-\(index)", "id": "message", "kind": kinds[index], "text": text]
            }])
        let captures = directory.deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("out/hey-code-native/message-command-results")
        try FileManager.default.createDirectory(at: captures, withIntermediateDirectories: true)
        for (theme, appearance) in [("dark", NSAppearance.Name.darkAqua), ("light", .aqua)] {
            let controller = NSHostingController(rootView: palette(store))
            let window = host(controller, appearance: appearance)
            defer { window.close() }
            try await settle(window)
            let editor = try XCTUnwrap(window.firstResponder as? NSTextView)
            editor.insertText("lighthouse", replacementRange: NSRange(location: NSNotFound, length: 0))
            let table = try XCTUnwrap(descendants(controller.view).compactMap { $0 as? NSTableView }.first)
            let rows = try XCTUnwrap(table.delegate as? CommandPaletteRows.Coordinator)
            try await eventually(window) {
                rows.threads.count == titles.count && self.labels(in: table).contains { $0.stringValue.contains("You:") && $0.stringValue.contains("lighthouse") }
            }
            XCTAssertTrue(rows.threads.allSatisfy { $0.matchSource == "message" })
            XCTAssertTrue(window.firstResponder === editor); XCTAssertEqual(editor.string, "lighthouse")
            for (index, speaker) in [(0, "You:"), (1, "Agent:"), (2, "Tool:")] {
                let row = try XCTUnwrap(rows.row(for: .thread("thread-\(index)")))
                let cell = try XCTUnwrap(table.view(atColumn: 0, row: row, makeIfNecessary: true) as? NSTableCellView)
                try await eventually(window) { self.labels(in: cell).contains { $0.stringValue.contains(speaker) && $0.stringValue.contains("lighthouse") } }
                let visible = labels(in: cell)
                let title = try XCTUnwrap(cell.textField)
                let caption = try XCTUnwrap(visible.first { $0.stringValue.contains(speaker) && $0.stringValue.contains("lighthouse") })
                let metadata = try XCTUnwrap(visible.first { $0.stringValue == "Orchard · Studio" })
                XCTAssertEqual(title.stringValue, titles[index]); XCTAssertEqual(title.font?.pointSize, 14)
                XCTAssertEqual(caption.font?.pointSize, 12); XCTAssertEqual(metadata.font?.pointSize, 12)
                XCTAssertTrue(caption.stringValue.contains(bodies[index]))
                XCTAssertEqual(table.rect(ofRow: row).height, 48, accuracy: 0.5)
                let titleRect = title.alignmentRect(forFrame: title.frame), metadataRect = metadata.alignmentRect(forFrame: metadata.frame)
                let captionRect = caption.alignmentRect(forFrame: caption.frame)
                XCTAssertEqual(metadataRect.minX - titleRect.maxX, 6, accuracy: 0.5)
                XCTAssertEqual(metadataRect.midY, titleRect.midY, accuracy: 0.5)
                XCTAssertGreaterThan(captionRect.midY, titleRect.midY)
                XCTAssertLessThanOrEqual(metadataRect.maxX, cell.bounds.width - 16 + 0.5)
                let match = (caption.stringValue as NSString).range(of: "lighthouse")
                XCTAssertNotEqual(match.location, NSNotFound)
                let font = caption.attributedStringValue.attribute(.font, at: match.location, effectiveRange: nil) as? NSFont
                XCTAssertEqual(font?.fontName, NSFont.systemFont(ofSize: 12, weight: .semibold).fontName)
                XCTAssertTrue(cell.accessibilityHelp()?.contains(bodies[index]) == true)
            }
            try capture(controller.view, to: captures.appendingPathComponent("native-message-results-\(theme).png"))
            try await store.write(["threads": (0..<2).map { index in
                ["id": "thread-\(index)", "projectId": "orchard", "title": titles[index] + " · lighthouse", "provider": index == 0 ? "codex" : "claude", "updatedAt": 1000 - index] as [String: Any]
            }])
            await rows.owner.model.load()
            try await eventually(window) { rows.messageStartIndex == 2 && rows.revision == rows.owner.model.resultsRevision && rows.snippets["thread-2"]?.status == "ready" }
            try capture(controller.view, to: captures.appendingPathComponent("native-mixed-results-\(theme).png"))
            try await store.write(["threads": (0..<2).map { index in
                ["id": "thread-\(index)", "projectId": "orchard", "title": titles[index], "provider": index == 0 ? "codex" : "claude", "updatedAt": 1000 - index] as [String: Any]
            }])
            // A reused native row must lose its message caption when the title wins.
            editor.selectAll(nil); editor.insertText("composer", replacementRange: NSRange(location: NSNotFound, length: 0))
            try await eventually(window) { rows.owner.model.resultsCurrent && rows.threads.first?.matchSource == "title" }
            XCTAssertFalse(labels(in: table).contains { $0.stringValue.contains("lighthouse") })
        }
    }

    @MainActor func testLargeTailWorkerDoesNotBlockNativeSearchAndDropsSupersededViewportDemand() async throws {
        _ = NSApplication.shared
        let (store, directory) = try await fixture()
        defer { try? FileManager.default.removeItem(at: directory) }
        let tail = "The lighthouse tail remains searchable after the giant prefix."
        let body = String(repeating: "x", count: 8 * 1024 * 1024) + " " + tail
        try await store.write(["projects": [["id": "p", "title": "Orchard", "environment": "Studio"]],
            "threads": (0..<45).map { index in
                ["id": "thread-\(index)", "projectId": "p", "title": "Saved conversation \(index)", "provider": "codex", "updatedAt": 1000 - index] as [String: Any]
            }, "messages": (0..<45).map { index in
                ["threadId": "thread-\(index)", "id": "message", "kind": "assistant",
                 "text": index == 0 ? body : index == 44 ? "A quartz reply for the replacement query." : "The lighthouse reply belongs to conversation \(index)."]
            }])
        let controller = NSHostingController(rootView: palette(store))
        let window = host(controller); defer { window.close() }
        try await settle(window)
        let editor = try XCTUnwrap(window.firstResponder as? NSTextView)
        let table = try XCTUnwrap(descendants(controller.view).compactMap { $0 as? NSTableView }.first)
        let rows = try XCTUnwrap(table.delegate as? CommandPaletteRows.Coordinator)
        let database = try openWriter(directory)
        defer { sqlite3_exec(database, "ROLLBACK", nil, nil, nil); sqlite3_close(database) }
        try execute(database, "BEGIN IMMEDIATE")
        editor.insertText("lighthouse", replacementRange: NSRange(location: NSNotFound, length: 0))
        try await eventually(window) { rows.snippets["thread-0"]?.status == "pending" }
        let firstRow = try XCTUnwrap(rows.row(for: .thread("thread-0")))
        XCTAssertTrue(table.visibleRect.intersects(table.rect(ofRow: firstRow)), "A new query must show its first result without selecting it")
        XCTAssertNil(rows.owner.selection)

        // The writer remains held throughout these reads and native editor changes.
        // Completion before releasing it proves the file worker owns its connection.
        let page: ProjectPage = try await store.call(["op": "projects", "limit": 1])
        XCTAssertEqual(page.items.first?.id, "p")
        let metadata = try await store.json(["op": "searchThreads", "query": "conversation", "limit": 1])
        XCTAssertEqual((metadata["items"] as? [[String: Any]])?.count, 1)
        editor.setSelectedRange(NSRange(location: 3, length: 2))
        XCTAssertTrue(window.firstResponder === editor); XCTAssertEqual(editor.selectedRange(), NSRange(location: 3, length: 2))
        XCTAssertEqual(rows.snippets["thread-0"]?.status, "pending")
        XCTAssertNil(rows.snippets["thread-0"]?.text)

        let scroll = try XCTUnwrap(table.enclosingScrollView)
        let distant = try XCTUnwrap(rows.row(for: .thread("thread-30")))
        scroll.contentView.scroll(to: NSPoint(x: 0, y: table.rect(ofRow: distant).minY + 7))
        scroll.reflectScrolledClipView(scroll.contentView)
        try await eventually(window) { !rows.snippetRequests.contains { $0.threadId == "thread-0" } && rows.snippetRequests.contains { $0.threadId == "thread-30" } }
        XCTAssertNil(rows.snippets["thread-0"])
        XCTAssertLessThanOrEqual(rows.snippetRequests.count, 32); XCTAssertLessThanOrEqual(rows.snippets.count, 32)
        editor.selectAll(nil); editor.insertText("quartz", replacementRange: NSRange(location: NSNotFound, length: 0))
        try await eventually(window) { rows.owner.model.resultsCurrent && rows.threads.map(\.id) == ["thread-44"] }
        XCTAssertFalse(rows.snippetRequests.contains { $0.threadId != "thread-44" })
        XCTAssertFalse(rows.snippets.keys.contains { $0 != "thread-44" })
        try execute(database, "COMMIT")
        try await eventually(window) { rows.snippets["thread-44"]?.status == "ready" }
        XCTAssertEqual(rows.snippets["thread-44"]?.text, "A quartz reply for the replacement query.")
        XCTAssertFalse(labels(in: table).contains { $0.stringValue.contains("lighthouse") })

        editor.selectAll(nil); editor.insertText("lighthouse", replacementRange: NSRange(location: NSNotFound, length: 0))
        try await eventually(window) { rows.snippets["thread-0"]?.status == "ready" }
        let snippet = try XCTUnwrap(rows.snippets["thread-0"]?.text)
        XCTAssertTrue(snippet.contains(tail)); XCTAssertLessThanOrEqual(snippet.utf16.count, 240)
        XCTAssertEqual(rows.snippets["thread-0"]?.bodyMatch, rows.threads.first?.bodyMatch)
        XCTAssertTrue(window.firstResponder === editor); XCTAssertEqual(editor.string, "lighthouse")
        window.close()
        XCTAssertTrue(rows.snippetRequests.isEmpty); XCTAssertTrue(rows.snippets.isEmpty)
        try await settle(window)
        XCTAssertTrue(rows.snippetRequests.isEmpty); XCTAssertTrue(rows.snippets.isEmpty, "A completed worker must not republish into a closed palette")
    }

    @MainActor func testPendingSnippetsRejectEditedStatusChangedAndDeletedMessages() async throws {
        _ = NSApplication.shared
        let (store, directory) = try await fixture()
        defer { try? FileManager.default.removeItem(at: directory) }
        let prefix = String(repeating: "x", count: 262_144) + " "
        try await store.write(["projects": [["id": "p", "title": "Orchard"]],
            "threads": ["edited", "status", "deleted"].enumerated().map { index, id in
                ["id": id, "projectId": "p", "title": "Saved work \(index)", "provider": "codex", "updatedAt": 1000 - index] as [String: Any]
            }, "messages": [
                ["threadId": "edited", "id": "message", "kind": "assistant", "text": prefix + "lighthouse obsolete wording", "status": "running"],
                ["threadId": "status", "id": "message", "kind": "tool", "text": prefix + "lighthouse stable tool output", "status": "streaming"],
                ["threadId": "deleted", "id": "message", "kind": "user", "text": prefix + "lighthouse deleted wording", "status": "completed"],
            ]])
        let controller = NSHostingController(rootView: palette(store))
        let window = host(controller); defer { window.close() }
        try await settle(window)
        let editor = try XCTUnwrap(window.firstResponder as? NSTextView)
        let table = try XCTUnwrap(descendants(controller.view).compactMap { $0 as? NSTableView }.first)
        let rows = try XCTUnwrap(table.delegate as? CommandPaletteRows.Coordinator)
        let database = try openWriter(directory)
        defer { sqlite3_exec(database, "ROLLBACK", nil, nil, nil); sqlite3_close(database) }
        try execute(database, "BEGIN IMMEDIATE")
        editor.insertText("lighthouse", replacementRange: NSRange(location: NSNotFound, length: 0))
        try await eventually(window) { rows.snippets.count == 3 && rows.snippets.values.allSatisfy { $0.status == "pending" } }
        let oldMatches = Dictionary(uniqueKeysWithValues: rows.threads.map { ($0.id, $0.bodyMatch) })
        editor.setSelectedRange(NSRange(location: 2, length: 3))
        try execute(database, "UPDATE messages SET text='lighthouse replacement wording',text_chars=30,revision=revision+1 WHERE thread_id='edited'")
        try execute(database, "UPDATE messages SET status='completed',revision=revision+1 WHERE thread_id='status'")
        try execute(database, "DELETE FROM messages WHERE thread_id='deleted'")
        try execute(database, "COMMIT")
        var finished = false
        for _ in 0..<200 {
            window.contentView?.layoutSubtreeIfNeeded(); window.displayIfNeeded()
            XCTAssertFalse(rows.snippets.values.contains { $0.text?.contains("obsolete wording") == true || $0.text?.contains("deleted wording") == true })
            XCTAssertFalse(labels(in: table).contains { $0.stringValue.contains("obsolete wording") || $0.stringValue.contains("deleted wording") })
            if rows.threads.map(\.id) == ["edited", "status"], rows.snippets["edited"]?.status == "ready", rows.snippets["status"]?.status == "ready" { finished = true; break }
            try await Task.sleep(for: .milliseconds(25))
        }
        XCTAssertTrue(finished, "Pending identities must refresh after message mutation and deletion")
        XCTAssertEqual(rows.snippets["edited"]?.text, "lighthouse replacement wording")
        XCTAssertTrue(rows.snippets["status"]?.text?.contains("lighthouse stable tool output") == true)
        XCTAssertEqual(rows.snippets["status"]?.kind, "tool")
        XCTAssertNotEqual(rows.threads.first { $0.id == "edited" }?.bodyMatch, oldMatches["edited"] ?? nil)
        XCTAssertEqual(rows.threads.first { $0.id == "status" }?.bodyMatch, oldMatches["status"] ?? nil, "Status changes settle the existing body identity without reindexing unchanged text")
        XCTAssertNil(rows.snippets["deleted"])
        for thread in rows.threads { XCTAssertEqual(rows.snippets[thread.id]?.bodyMatch, thread.bodyMatch) }
        XCTAssertTrue(window.firstResponder === editor); XCTAssertEqual(editor.string, "lighthouse")
        XCTAssertEqual(editor.selectedRange(), NSRange(location: 2, length: 3))
        XCTAssertTrue(rows.owner.model.resultsCurrent); XCTAssertNil(rows.owner.model.error)

        // Deletion must refresh search even when no other row supplies a stale generation.
        try await store.write(["messages": [["threadId": "deleted", "id": "next", "kind": "user", "text": prefix + "lighthouse deletion only", "status": "streaming"]]])
        await rows.owner.model.load()
        try await eventually(window) { rows.snippets["deleted"]?.status == "pending" }
        try execute(database, "DELETE FROM messages WHERE thread_id='deleted'")
        try await eventually(window) { rows.threads.map(\.id) == ["edited", "status"] && rows.snippets["deleted"] == nil }
        XCTAssertFalse(labels(in: table).contains { $0.stringValue.contains("deletion only") })
        XCTAssertTrue(window.firstResponder === editor); XCTAssertEqual(editor.selectedRange(), NSRange(location: 2, length: 3))

        // Already rendered snippets must revalidate without a catalog update or manual reload.
        try await eventually(window) { rows.snippets["edited"]?.status == "ready" && rows.snippets["status"]?.status == "ready" }
        try await store.write(["messages": [["threadId": "edited", "id": "message", "kind": "assistant", "text": "lighthouse refreshed after readiness", "status": "completed"]]])
        try await eventually(window) { rows.snippets["edited"]?.text == "lighthouse refreshed after readiness" }
        XCTAssertFalse(labels(in: table).contains { $0.stringValue.contains("replacement wording") })
        try execute(database, "DELETE FROM messages WHERE thread_id='status'")
        try await eventually(window) { rows.threads.map(\.id) == ["edited"] && rows.snippets["status"] == nil }
        XCTAssertFalse(labels(in: table).contains { $0.stringValue.contains("stable tool output") })
        XCTAssertTrue(window.firstResponder === editor); XCTAssertEqual(editor.selectedRange(), NSRange(location: 2, length: 3))
    }

    @MainActor func testMessageGroupKeepsKeyboardCaretAndVisibleAnchorAcrossCatalogChanges() async throws {
        _ = NSApplication.shared
        let (store, directory) = try await fixture()
        defer { try? FileManager.default.removeItem(at: directory) }
        let olderThreads: [[String: Any]] = (5..<85).map { index in
            ["id": "older-\(index)", "projectId": "p", "title": index == 84 ? "Older lighthouse planning" : "Older saved work \(index)", "provider": "codex", "updatedAt": 5 - index]
        }
        let olderMessages = (5..<84).map { index in
            ["threadId": "older-\(index)", "id": "message", "kind": "assistant", "text": "A lighthouse reply from earlier work \(index)."]
        }
        try await store.write(["projects": [["id": "p", "title": "Orchard"], ["id": "context", "title": "Lighthouse service"]],
            "threads": [
                ["id": "body-0", "projectId": "p", "title": "Earlier saved instructions", "provider": "codex", "updatedAt": 50],
                ["id": "title-1", "projectId": "p", "title": "Keep lighthouse reconnects fast", "provider": "codex", "updatedAt": 40],
                ["id": "body-2", "projectId": "p", "title": "Previous agent response", "provider": "claude", "updatedAt": 30],
                ["id": "context-3", "projectId": "context", "title": "Inspect the connection logs", "provider": "codex", "updatedAt": 20],
                ["id": "title-4", "projectId": "p", "title": "Polish lighthouse search", "provider": "claude", "updatedAt": 10],
            ] + olderThreads, "messages": [
                ["threadId": "body-0", "id": "message", "kind": "user", "text": "Keep lighthouse replies tied to the owning server."],
                ["threadId": "body-2", "id": "message", "kind": "assistant", "text": "The lighthouse connection is ready."],
            ] + olderMessages])
        let controller = NSHostingController(rootView: palette(store))
        let window = host(controller); defer { window.close() }
        try await settle(window)
        let editor = try XCTUnwrap(window.firstResponder as? NSTextView)
        let table = try XCTUnwrap(descendants(controller.view).compactMap { $0 as? NSTableView }.first)
        let rows = try XCTUnwrap(table.delegate as? CommandPaletteRows.Coordinator)
        editor.insertText("lighthouse", replacementRange: NSRange(location: NSNotFound, length: 0))
        try await eventually(window) { rows.owner.model.resultsCurrent && rows.threads.count == 80 }
        XCTAssertEqual(rows.threads.map(\.id), ["title-1", "context-3", "title-4", "body-0", "body-2"] + (5..<80).map { "older-\($0)" })
        XCTAssertEqual(rows.owner.model.messageStartIndex, 3)
        let field = try XCTUnwrap(descendants(controller.view).compactMap { $0 as? NSTextField }.first { $0.accessibilityIdentifier() == "command-palette-search" })
        let commands = try XCTUnwrap(field.delegate as? PickerSearchField.Coordinator)
        XCTAssertTrue(rows.owner.model.moreThreads)
        XCTAssertTrue(commands.control(field, textView: editor, doCommandBy: #selector(NSResponder.scrollToEndOfDocument(_:))))
        try await settle(window); XCTAssertEqual(rows.owner.selection, .moreThreads)
        XCTAssertTrue(commands.control(field, textView: editor, doCommandBy: #selector(NSResponder.insertNewline(_:))))
        try await eventually(window) { rows.threads.count == 85 && rows.owner.selection == .thread("older-84") }
        let allIDs = ["title-1", "context-3", "title-4", "older-84", "body-0", "body-2"] + (5..<84).map { "older-\($0)" }
        XCTAssertEqual(rows.threads.map(\.id), allIDs)
        XCTAssertEqual(Set(rows.threads.map(\.id)).count, 85)
        XCTAssertFalse(rows.owner.model.moreThreads)
        XCTAssertEqual(rows.owner.model.messageStartIndex, 4)
        XCTAssertTrue(commands.control(field, textView: editor, doCommandBy: #selector(NSResponder.scrollToBeginningOfDocument(_:))))
        try await settle(window)
        for expected in ["title-1", "context-3", "title-4", "older-84", "body-0"] {
            XCTAssertTrue(commands.control(field, textView: editor, doCommandBy: #selector(NSResponder.moveDown(_:))))
            try await settle(window)
            XCTAssertEqual(rows.owner.selection, .thread(expected))
        }
        let titleRow = try XCTUnwrap(rows.row(for: .thread("older-84")))
        let bodyRow = try XCTUnwrap(rows.row(for: .thread("body-0")))
        XCTAssertEqual(bodyRow, titleRow + 2, "The message heading is a nonselectable row between groups")
        let heading = try XCTUnwrap(table.view(atColumn: 0, row: bodyRow - 1, makeIfNecessary: true))
        XCTAssertTrue(labels(in: heading).contains { $0.stringValue == "In messages" })
        XCTAssertTrue(commands.control(field, textView: editor, doCommandBy: #selector(NSResponder.moveUp(_:))))
        try await settle(window); XCTAssertEqual(rows.owner.selection, .thread("older-84"))
        XCTAssertTrue(commands.control(field, textView: editor, doCommandBy: #selector(NSResponder.moveDown(_:))))
        try await settle(window); XCTAssertEqual(rows.owner.selection, .thread("body-0"))
        let scroll = try XCTUnwrap(table.enclosingScrollView)
        scroll.contentView.scroll(to: NSPoint(x: 0, y: table.rect(ofRow: bodyRow).minY - 40))
        scroll.reflectScrolledClipView(scroll.contentView)
        let offset = table.rect(ofRow: bodyRow).minY - scroll.contentView.bounds.minY
        editor.setSelectedRange(NSRange(location: 2, length: 3))
        try await store.write(["projects": [["id": "context", "title": "Archived service"]]])
        let page: ProjectPage = try await store.call(["op": "projects", "limit": 1])
        await rows.owner.model.updateCatalog(revision: page.revision)
        try await eventually(window) { rows.threads.map(\.id) == allIDs.filter { $0 != "context-3" } }
        XCTAssertEqual(rows.owner.model.messageStartIndex, 3)
        XCTAssertEqual(rows.owner.selection, .thread("body-0"))
        XCTAssertTrue(window.firstResponder === editor); XCTAssertEqual(editor.string, "lighthouse")
        XCTAssertEqual(editor.selectedRange(), NSRange(location: 2, length: 3))
        let retained = try XCTUnwrap(rows.row(for: .thread("body-0")))
        XCTAssertEqual(table.rect(ofRow: retained).minY - scroll.contentView.bounds.minY, offset, accuracy: 1)
    }

    private func openWriter(_ directory: URL) throws -> OpaquePointer {
        var database: OpaquePointer?
        guard sqlite3_open(directory.appendingPathComponent("history.sqlite").path, &database) == SQLITE_OK, let database else {
            throw CodeError(message: "Cannot open snippet fixture writer")
        }
        return database
    }
    private func execute(_ database: OpaquePointer, _ sql: String) throws {
        guard sqlite3_exec(database, sql, nil, nil, nil) == SQLITE_OK else { throw CodeError(message: String(cString: sqlite3_errmsg(database))) }
    }
    private func fixture() async throws -> (HistoryStore, URL) {
        let package = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let directory = package.appendingPathComponent(".build/command-snippets-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return (try await HistoryStore(path: directory.appendingPathComponent("history.sqlite").path), directory)
    }
    @MainActor private func palette(_ store: HistoryStore) -> CommandPalette {
        CommandPalette(store: store, open: { _ in XCTFail("Inspecting snippets must not open a chat") },
            chooseProject: { _ in XCTFail("Inspecting snippets must not change scope") }, newThread: { _ in XCTFail("Inspecting snippets must not start an agent") })
    }
    @MainActor private func host(_ controller: NSHostingController<CommandPalette>, appearance: NSAppearance.Name = .darkAqua) -> NSWindow {
        let window = NSWindow(contentRect: NSRect(x: 200, y: 200, width: 576, height: 420), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false; window.isOpaque = false; window.backgroundColor = .clear
        window.appearance = NSAppearance(named: appearance); window.contentViewController = controller
        window.makeKeyAndOrderFront(nil)
        return window
    }
    @MainActor private func eventually(_ window: NSWindow, _ ready: () -> Bool) async throws {
        for _ in 0..<200 {
            window.contentView?.layoutSubtreeIfNeeded(); window.displayIfNeeded()
            if ready() { return }
            try await Task.sleep(for: .milliseconds(25))
        }
        XCTFail("Native snippet state did not settle")
    }
    @MainActor private func settle(_ window: NSWindow) async throws {
        try await Task.sleep(for: .milliseconds(250)); window.contentView?.layoutSubtreeIfNeeded(); window.displayIfNeeded()
    }
    @MainActor private func descendants(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap(descendants) }
    @MainActor private func labels(in view: NSView) -> [NSTextField] {
        descendants(view).compactMap { $0 as? NSTextField }.filter { !$0.isHiddenOrHasHiddenAncestor }
    }
    @MainActor private func capture(_ view: NSView, to path: URL) throws {
        view.layoutSubtreeIfNeeded(); view.window?.displayIfNeeded()
        let bitmap = try XCTUnwrap(view.bitmapImageRepForCachingDisplay(in: view.bounds))
        view.cacheDisplay(in: view.bounds, to: bitmap)
        for (x, y) in [(0, 0), (bitmap.pixelsWide - 1, 0), (0, bitmap.pixelsHigh - 1), (bitmap.pixelsWide - 1, bitmap.pixelsHigh - 1)] {
            XCTAssertLessThan(try XCTUnwrap(bitmap.colorAt(x: x, y: y)).alphaComponent, 0.05)
        }
        try XCTUnwrap(bitmap.representation(using: .png, properties: [:])).write(to: path)
    }
}
