import AppKit
import SQLite3
import SwiftUI
import XCTest
@testable import HeyCode

final class MessageSearchRevealTests: XCTestCase {
    @MainActor func testNativePaletteRoutesExactBodySequenceAndKeepsLegacyTitleAndContextActions() async throws {
        _ = NSApplication.shared
        let (store, directory) = try await fixture()
        defer { try? FileManager.default.removeItem(at: directory) }
        try await store.write(["projects": [["id": "p", "title": "Orchard"]],
            "threads": [["id": "t", "projectId": "p", "title": "Saved conversation", "provider": "codex"]],
            "messages": [["threadId": "t", "id": "before", "kind": "assistant", "text": "Earlier reply"],
                         ["threadId": "t", "id": "match", "kind": "user", "text": "Keep the lighthouse connection responsive."]]])
        let page: TranscriptPage = try await store.call(["op": "messages", "threadId": "t"])
        let target = try XCTUnwrap(page.items.first { $0.id == "match" }?.sequence)
        for (query, source, legacy) in [("lighthouse", "message", false), ("Saved", "title", false), ("Orchard", "project", false), ("lighthouse", "message", true)] {
            var opened: [String] = [], revealed: [(String, Int64)] = []
            let reveal: ((String, Int64) -> Void)? = legacy ? nil : { revealed.append(($0, $1)) }
            let controller = NSHostingController(rootView: CommandPalette(store: store, open: { opened.append($0) }, openMessage: reveal,
                chooseProject: { _ in XCTFail("Opening a result must not change project scope") },
                newThread: { _ in XCTFail("Opening saved work must not start an agent") }))
            let window = paletteWindow(controller); defer { window.close() }
            try await settle(window)
            let editor = try XCTUnwrap(window.firstResponder as? NSTextView)
            let table = try XCTUnwrap(descendants(controller.view).compactMap { $0 as? NSTableView }.first)
            let rows = try XCTUnwrap(table.delegate as? CommandPaletteRows.Coordinator)
            editor.insertText(query, replacementRange: NSRange(location: NSNotFound, length: 0))
            try await eventually(window) { rows.current && rows.threads.first?.matchSource == source }
            XCTAssertEqual(rows.threads.first?.id, "t")
            XCTAssertTrue(rows.activate(.thread("t")))
            if source == "message" && !legacy {
                XCTAssertTrue(opened.isEmpty); XCTAssertEqual(revealed.count, 1)
                XCTAssertEqual(revealed.first?.0, "t"); XCTAssertEqual(revealed.first?.1, target)
            } else {
                XCTAssertEqual(opened, ["t"]); XCTAssertTrue(revealed.isEmpty)
            }
        }

        var opened: [String] = [], revealed: [Int64] = []
        let controller = NSHostingController(rootView: CommandPalette(store: store, open: { opened.append($0) }, openMessage: { _, seq in revealed.append(seq) }, chooseProject: { _ in }, newThread: { _ in }))
        let window = paletteWindow(controller); defer { window.close() }
        try await settle(window)
        let editor = try XCTUnwrap(window.firstResponder as? NSTextView)
        let table = try XCTUnwrap(descendants(controller.view).compactMap { $0 as? NSTableView }.first)
        let rows = try XCTUnwrap(table.delegate as? CommandPaletteRows.Coordinator)
        editor.insertText("lighthouse", replacementRange: NSRange(location: NSNotFound, length: 0))
        try await eventually(window) { rows.current && rows.threads.first?.matchSource == "message" }
        let entered = DispatchSemaphore(value: 0), release = DispatchSemaphore(value: 0)
        let held = Task.detached { await store.holdForRaceTest(entered: entered, release: release) }
        defer { release.signal() }
        XCTAssertEqual(entered.wait(timeout: .now() + 2), .success)
        editor.selectAll(nil); editor.insertText("Saved", replacementRange: NSRange(location: NSNotFound, length: 0))
        try await eventually(window) { !rows.current }
        XCTAssertFalse(rows.activate(.thread("t")), "A row from the superseded body query cannot reveal its old message")
        XCTAssertTrue(opened.isEmpty); XCTAssertTrue(revealed.isEmpty)
        release.signal(); await held.value
        try await eventually(window) { rows.current && rows.threads.first?.matchSource == "title" }
        XCTAssertTrue(rows.activate(.thread("t")))
        XCTAssertEqual(opened, ["t"]); XCTAssertTrue(revealed.isEmpty)
    }

    @MainActor func testInterleavedMessageRevealIsBoundedRepeatableAndRejectsMissingOrForeignSequences() async throws {
        let (store, directory) = try await fixture(interleavedHistory: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let model = ConversationModel(store: store)
        await model.open("t"); model.draft = "Keep this unsent draft"
        await model.open("t", messageSequence: 81)
        XCTAssertEqual(model.items.map(\.id), (40..<120).map { "m\($0)" })
        XCTAssertEqual(model.items.map(\.sequence), (40..<120).map { Int64(2 * $0 + 1) })
        XCTAssertLessThanOrEqual(model.items.count, 80)
        XCTAssertTrue(model.hasOlder); XCTAssertTrue(model.hasNewer)
        XCTAssertFalse(model.followsLatest); XCTAssertFalse(model.scrollToLatest)
        XCTAssertEqual(model.messageReveal?.itemID, "m40")
        let token = try XCTUnwrap(model.messageReveal?.token)
        await model.open("t", messageSequence: 81)
        XCTAssertNotEqual(model.messageReveal?.token, token, "Repeated hits in the same chat must issue a new viewport reveal")
        XCTAssertEqual(model.items.first?.id, "m40"); XCTAssertEqual(model.draft, "Keep this unsent draft")

        await model.open("t", messageSequence: 701)
        XCTAssertEqual(model.items.map(\.id), (350..<360).map { "m\($0)" })
        XCTAssertTrue(model.hasOlder); XCTAssertFalse(model.hasNewer); XCTAssertFalse(model.followsLatest)
        let retained = model.items
        try sql(directory, "DELETE FROM messages WHERE thread_id='t' AND item_id='m20'")
        for missing in [Int64(41), Int64(82)] {
            await model.open("t", messageSequence: missing)
            XCTAssertEqual(model.thread?.id, "t"); XCTAssertEqual(model.items, retained)
            XCTAssertEqual(model.draft, "Keep this unsent draft")
            XCTAssertEqual(model.error, "This message is no longer available")
            XCTAssertNil(model.messageReveal)
        }
        await model.open("t")
        XCTAssertEqual(model.items.last?.id, "m359"); XCTAssertTrue(model.followsLatest)
        XCTAssertNil(model.messageReveal); XCTAssertNil(model.error)
    }

    @MainActor func testDelayedRevealCannotReplaceNewerThreadOrSameThreadTarget() async throws {
        let (store, directory) = try await fixture(interleavedHistory: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let model = ConversationModel(store: store)
        await model.open("t")
        for (thread, sequence, item) in [("other", Int64(202), "other100"), ("t", Int64(401), "m200")] {
            let entered = DispatchSemaphore(value: 0), release = DispatchSemaphore(value: 0)
            let held = Task.detached { await store.holdForRaceTest(entered: entered, release: release) }
            defer { release.signal() }
            XCTAssertEqual(entered.wait(timeout: .now() + 2), .success)
            let old = Task { await model.open("t", messageSequence: 81) }
            for _ in 0..<100 where !model.loading { await Task.yield() }
            XCTAssertTrue(model.loading)
            var started = false
            let current = Task { started = true; await model.open(thread, messageSequence: sequence) }
            for _ in 0..<100 where !started { await Task.yield() }
            XCTAssertTrue(started)
            release.signal(); await held.value; await old.value; await current.value
            XCTAssertEqual(model.thread?.id, thread); XCTAssertEqual(model.items.first?.id, item)
            XCTAssertEqual(model.messageReveal?.itemID, item)
            XCTAssertFalse(model.items.contains { $0.id == "m40" })
            XCTAssertFalse(model.loading); XCTAssertNil(model.error)
        }
    }

    @MainActor func testNativeRevealSurvivesMeasurementResizeAndStreamingAndCancelsHeldPageMotion() async throws {
        _ = NSApplication.shared
        let (store, directory) = try await fixture(interleavedHistory: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let navigation = NavigationModel(store: store), model = ConversationModel(store: store)
        model.actions.send = { _, _, _ in XCTFail("Revealing a result must not send the draft") }
        await navigation.refresh(); await model.open("t")
        let window = HeyCodeWindow(navigation: navigation, conversation: model)
        window.makeKeyAndOrderFront(nil); defer { window.close() }
        try await settle(window)
        let views = descendants(try XCTUnwrap(window.contentView))
        let editor = try XCTUnwrap(views.compactMap { $0 as? NSTextView }.first { $0.accessibilityIdentifier() == "message-composer" })
        let table = try XCTUnwrap(views.compactMap { $0 as? NSTableView }.first { $0.accessibilityIdentifier() == "conversation-transcript" })
        let scroll = try XCTUnwrap(table.enclosingScrollView)
        XCTAssertTrue(window.makeFirstResponder(editor))
        try pageUp(window, type: .keyDown)
        try await Task.sleep(for: .milliseconds(200))
        await model.open("t", messageSequence: 81)
        try await eventually(window) {
            guard let row = model.items.firstIndex(where: { $0.id == "m40" }) else { return false }
            return table.numberOfRows == model.items.count && table.rect(ofRow: row).intersects(scroll.contentView.bounds)
        }
        try await settle(window)
        let target = try XCTUnwrap(model.items.firstIndex { $0.id == "m40" })
        XCTAssertEqual(table.rect(ofRow: target).minY - scroll.contentView.bounds.minY, 0, accuracy: 1)
        let stationary = scroll.contentView.bounds.minY
        try await settle(window)
        XCTAssertEqual(scroll.contentView.bounds.minY, stationary, accuracy: 1, "A same-thread reveal cancels the old held PageUp display link")
        try pageUp(window, type: .keyUp)
        XCTAssertFalse(model.followsLatest)

        window.setContentSize(NSSize(width: 980, height: 680)); model.draft = String(repeating: "Draft line\n", count: 8)
        try await settle(window)
        XCTAssertTrue(table.rect(ofRow: target).intersects(scroll.contentView.bounds))
        XCTAssertEqual(table.rect(ofRow: target).minY - scroll.contentView.bounds.minY, 0, accuracy: 1)
        let before = model.items.map(\.id), offset = table.rect(ofRow: target).minY - scroll.contentView.bounds.minY
        try await store.write(["messages": [["threadId": "t", "id": "streamed", "kind": "assistant", "text": "A later streamed reply"]]])
        await model.refreshLatest(); try await settle(window)
        XCTAssertEqual(model.items.map(\.id), before); XCTAssertTrue(model.hasNewer)
        XCTAssertFalse(model.followsLatest); XCTAssertEqual(table.rect(ofRow: target).minY - scroll.contentView.bounds.minY, offset, accuracy: 1)

        table.scrollRowToVisible(10); try await settle(window)
        XCTAssertGreaterThan(scroll.contentView.bounds.minY, table.rect(ofRow: target).maxY)
        await model.open("t", messageSequence: 81); try await settle(window)
        XCTAssertEqual(table.rect(ofRow: 0).minY - scroll.contentView.bounds.minY, 0, accuracy: 1, "Repeating a result recenters the same loaded message")
    }

    @MainActor func testWorkspaceBodyActivationDismissesPaletteRevealsOldMessageAndRollsBackMissingTarget() async throws {
        _ = NSApplication.shared
        let (store, directory) = try await fixture(interleavedHistory: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let navigation = NavigationModel(store: store), model = ConversationModel(store: store)
        model.actions.send = { _, _, _ in XCTFail("Opening a saved search result must not send") }
        await navigation.refresh(); await model.open("t"); navigation.selectedThreadID = "t"
        model.draft = "Keep the unfinished reply"
        let window = HeyCodeWindow(navigation: navigation, conversation: model)
        window.makeKeyAndOrderFront(nil); defer { window.close() }
        try await settle(window)
        let views = descendants(try XCTUnwrap(window.contentView))
        let composer = try XCTUnwrap(views.compactMap { $0 as? NSTextView }.first { $0.accessibilityIdentifier() == "message-composer" })
        let table = try XCTUnwrap(views.compactMap { $0 as? NSTableView }.first { $0.accessibilityIdentifier() == "conversation-transcript" })
        let scroll = try XCTUnwrap(table.enclosingScrollView)
        XCTAssertFalse(model.items.contains { $0.id == "m40" })
        let focus = model.composerFocusRequest
        try key(window, "k", code: 40, modifiers: .command)
        try await eventually(window) { window.commandPalette?.firstResponder is NSTextView }
        let sheet = try XCTUnwrap(window.commandPalette), search = try XCTUnwrap(sheet.firstResponder as? NSTextView)
        search.insertText("weekoldmatch", replacementRange: NSRange(location: NSNotFound, length: 0))
        let matches = try XCTUnwrap(descendants(try XCTUnwrap(sheet.contentView)).compactMap { $0 as? NSTableView }.first)
        let rows = try XCTUnwrap(matches.delegate as? CommandPaletteRows.Coordinator)
        try await eventually(sheet) { rows.current && rows.threads.first?.bodyMatch?.seq == 81 }
        try key(sheet, "\r", code: 36)
        try await eventually(window) { window.commandPalette == nil && model.messageReveal?.itemID == "m40" && model.composerFocusRequest > focus && window.firstResponder === composer }
        try await settle(window)
        XCTAssertEqual(model.thread?.id, "t"); XCTAssertEqual(navigation.selectedThreadID, "t")
        XCTAssertEqual(model.items.first?.id, "m40"); XCTAssertFalse(model.followsLatest)
        XCTAssertEqual(table.rect(ofRow: 0).minY - scroll.contentView.bounds.minY, 0, accuracy: 1)
        XCTAssertEqual(model.draft, "Keep the unfinished reply")

        let retained = model.items, retainedFocus = model.composerFocusRequest
        try key(window, "k", code: 40, modifiers: .command)
        try await eventually(window) { window.commandPalette?.firstResponder is NSTextView }
        let missingSheet = try XCTUnwrap(window.commandPalette)
        let missingSearch = try XCTUnwrap(missingSheet.firstResponder as? NSTextView)
        missingSearch.insertText("missingmatch", replacementRange: NSRange(location: NSNotFound, length: 0))
        let missingTable = try XCTUnwrap(descendants(try XCTUnwrap(missingSheet.contentView)).compactMap { $0 as? NSTableView }.first)
        let missingRows = try XCTUnwrap(missingTable.delegate as? CommandPaletteRows.Coordinator)
        try await eventually(missingSheet) { missingRows.current && missingRows.threads.first?.id == "other" && missingRows.threads.first?.bodyMatch?.seq == 42 }
        let entered = DispatchSemaphore(value: 0), release = DispatchSemaphore(value: 0)
        let held = Task.detached { await store.holdForRaceTest(entered: entered, release: release) }
        defer { release.signal() }
        XCTAssertEqual(entered.wait(timeout: .now() + 2), .success)
        try sql(directory, "DELETE FROM messages WHERE thread_id='other' AND item_id='other20'")
        try key(missingSheet, "\r", code: 36)
        try await eventually(window) { window.commandPalette == nil && navigation.selectedThreadID == "other" && model.loading }
        release.signal(); await held.value
        try await eventually(window) { !model.loading && model.error == "This message is no longer available" && navigation.selectedThreadID == "t" }
        XCTAssertEqual(model.thread?.id, "t"); XCTAssertEqual(model.items, retained)
        XCTAssertEqual(model.composerFocusRequest, retainedFocus)
        XCTAssertEqual(model.draft, "Keep the unfinished reply"); XCTAssertNil(window.commandPalette)
        XCTAssertEqual(table.rect(ofRow: 0).minY - scroll.contentView.bounds.minY, 0, accuracy: 1)
    }

    private func fixture(interleavedHistory: Bool = false) async throws -> (HistoryStore, URL) {
        let package = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let directory = package.appendingPathComponent(".build/message-search-reveal-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let store = try await HistoryStore(path: directory.appendingPathComponent("history.sqlite").path)
        if interleavedHistory {
            var messages: [[String: String]] = []
            for index in 0..<360 {
                let text = index == 40 ? "weekoldmatch\n\n" + String(repeating: "A long saved paragraph wraps differently after the native window resizes.\n\n", count: 20) : "Saved reply \(index).\n\nThe conversation remains on its owning project."
                messages.append(["threadId": "t", "id": "m\(index)", "kind": "assistant", "text": text])
                messages.append(["threadId": "other", "id": "other\(index)", "kind": "assistant", "text": index == 20 ? "missingmatch" : "Another conversation's reply \(index)."])
            }
            try await store.write(["projects": [["id": "p", "title": "Orchard"]], "threads": [
                ["id": "t", "projectId": "p", "title": "Saved work", "provider": "codex", "status": "running"],
                ["id": "other", "projectId": "p", "title": "Other saved work", "provider": "claude"],
            ], "messages": messages])
        }
        return (store, directory)
    }
    private func sql(_ directory: URL, _ statement: String) throws {
        var database: OpaquePointer?
        guard sqlite3_open(directory.appendingPathComponent("history.sqlite").path, &database) == SQLITE_OK else { throw CodeError(message: "Cannot open reveal fixture") }
        defer { sqlite3_close(database) }
        guard sqlite3_exec(database, statement, nil, nil, nil) == SQLITE_OK else { throw CodeError(message: String(cString: sqlite3_errmsg(database))) }
    }
    @MainActor private func paletteWindow(_ controller: NSHostingController<CommandPalette>) -> NSWindow {
        let window = NSWindow(contentRect: NSRect(x: 200, y: 200, width: 576, height: 420), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false; window.contentViewController = controller; window.makeKeyAndOrderFront(nil)
        return window
    }
    @MainActor private func pageUp(_ window: NSWindow, type: NSEvent.EventType) throws {
        window.sendEvent(try XCTUnwrap(NSEvent.keyEvent(with: type, location: .zero, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
            windowNumber: window.windowNumber, context: nil, characters: "\u{f72c}", charactersIgnoringModifiers: "\u{f72c}", isARepeat: false, keyCode: 116)))
    }
    @MainActor private func key(_ window: NSWindow, _ text: String, code: UInt16, modifiers: NSEvent.ModifierFlags = []) throws {
        let event = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: modifiers, timestamp: 0,
            windowNumber: window.windowNumber, context: nil, characters: text, charactersIgnoringModifiers: text, isARepeat: false, keyCode: code))
        if modifiers.isEmpty { window.sendEvent(event) } else { XCTAssertTrue(window.performKeyEquivalent(with: event)) }
    }
    @MainActor private func eventually(_ window: NSWindow, _ ready: () -> Bool) async throws {
        for _ in 0..<160 {
            window.contentView?.layoutSubtreeIfNeeded(); window.displayIfNeeded()
            if ready() { return }
            try await Task.sleep(for: .milliseconds(25))
        }
        XCTFail("Native message reveal did not settle")
    }
    @MainActor private func settle(_ window: NSWindow) async throws {
        try await Task.sleep(for: .milliseconds(250)); window.contentView?.layoutSubtreeIfNeeded(); window.displayIfNeeded()
    }
    @MainActor private func descendants(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap(descendants) }
}
