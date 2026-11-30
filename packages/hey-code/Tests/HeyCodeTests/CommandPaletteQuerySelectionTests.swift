import AppKit
import SwiftUI
import XCTest
@testable import HeyCode

final class CommandPaletteQuerySelectionTests: XCTestCase {
    @MainActor func testEditedQueryClearsHighlightAndArrowsStartAtFirstOrLastResult() async throws {
        let store = try await fixture()
        var opened: [String] = []
        let (window, table, rows, editor) = try await host(store, open: { opened.append($0) })
        defer { window.close() }
        XCTAssertEqual(rows.owner.selection, .newThread, "Opening the root palette still highlights its first action")

        edit("Needle", in: editor)
        try await eventually(window) { rows.owner.model.resultsCurrent && rows.threads.count == 3 && rows.owner.model.query == "Needle" }
        XCTAssertNil(rows.owner.selection); XCTAssertEqual(table.selectedRow, -1)
        let caret = NSRange(location: 2, length: 1)
        editor.setSelectedRange(caret)
        try await key("\u{f701}", code: 125, in: window)
        XCTAssertEqual(rows.owner.selection, .thread("t0"))
        try await key("\u{f701}", code: 125, in: window)
        XCTAssertEqual(rows.owner.selection, .thread("t1"))
        XCTAssertEqual(editor.selectedRange(), caret); XCTAssertTrue(window.firstResponder === editor)

        edit("Needle", in: editor)
        try await settle(window)
        XCTAssertEqual(rows.owner.selection, .thread("t1"), "Writing the same raw query is not a query edit")
        edit("Needle ", in: editor)
        try await eventually(window) { rows.owner.model.resultsCurrent && rows.owner.model.query == "Needle " }
        XCTAssertNil(rows.owner.selection); XCTAssertEqual(table.selectedRow, -1)
        try await key("\u{f700}", code: 126, in: window)
        XCTAssertEqual(rows.owner.selection, .thread("t2"), "Up from no highlight wraps to the final enabled result")

        edit("Needle", in: editor)
        try await eventually(window) { rows.owner.model.resultsCurrent && rows.owner.model.query == "Needle" }
        XCTAssertNil(rows.owner.selection)
        try await key("\r", code: 36, in: window)
        XCTAssertEqual(opened, ["t0"], "Return uses the first enabled result without requiring a visible highlight")

        edit("no-matching-result", in: editor)
        try await eventually(window) { rows.owner.model.resultsCurrent && rows.threads.isEmpty && rows.owner.model.query == "no-matching-result" }
        for (characters, code) in [("\u{f701}", UInt16(125)), ("\u{f700}", 126), ("\r", 36)] {
            try await key(characters, code: code, in: window)
            XCTAssertNil(rows.owner.selection); XCTAssertEqual(table.selectedRow, -1)
        }
        XCTAssertEqual(opened, ["t0"], "An empty result set has no Return fallback")
    }

    @MainActor func testDelayedResultsDoNotRestoreHighlightAfterTyping() async throws {
        let store = try await fixture()
        var opened: [String] = []
        let (window, table, rows, editor) = try await host(store, open: { opened.append($0) })
        defer { window.close() }
        let entered = DispatchSemaphore(value: 0), release = DispatchSemaphore(value: 0)
        let held = Task.detached { await store.holdForRaceTest(entered: entered, release: release) }
        defer { release.signal() }
        XCTAssertEqual(entered.wait(timeout: .now() + 2), .success)

        edit("Needle", in: editor)
        try await eventually(window) { rows.owner.model.loading && !rows.owner.model.resultsCurrent }
        XCTAssertNil(rows.owner.selection); XCTAssertEqual(table.selectedRow, -1)
        try await key("\u{f701}", code: 125, in: window)
        try await key("\r", code: 36, in: window)
        XCTAssertNil(rows.owner.selection); XCTAssertTrue(opened.isEmpty, "Stale rows cannot be activated while the query is loading")
        release.signal(); await held.value
        try await eventually(window) { rows.owner.model.resultsCurrent && !rows.owner.model.loading && rows.threads.count == 3 }
        XCTAssertNil(rows.owner.selection); XCTAssertEqual(table.selectedRow, -1, "Async arrivals must leave the highlight cleared")
        try await key("\u{f701}", code: 125, in: window)
        XCTAssertEqual(rows.owner.selection, .thread("t0"))
        try await key("\r", code: 36, in: window)
        XCTAssertEqual(opened, ["t0"])
    }

    @MainActor func testDisappearingExplicitSelectionDoesNotEnableReturnFallback() async throws {
        let store = try await fixture()
        var opened: [String] = []
        let (window, table, rows, editor) = try await host(store, open: { opened.append($0) })
        defer { window.close() }
        edit("Needle", in: editor)
        try await eventually(window) { rows.owner.model.resultsCurrent && rows.owner.model.query == "Needle" }
        try await key("\u{f701}", code: 125, in: window)
        XCTAssertEqual(rows.owner.selection, .thread("t0"))
        try await store.write(["threads": [["id": "t0", "projectId": "p", "title": "Renamed conversation", "provider": "codex", "updatedAt": 100]]])
        await rows.owner.model.load()
        try await eventually(window) { rows.threads.count == 2 && rows.owner.selection == nil }
        XCTAssertEqual(table.selectedRow, -1)
        try await key("\r", code: 36, in: window)
        XCTAssertTrue(opened.isEmpty, "A vanished explicit choice must not silently open another conversation")
        edit("Needle ", in: editor)
        try await eventually(window) { rows.owner.model.resultsCurrent && rows.owner.model.query == "Needle " }
        XCTAssertNil(rows.owner.selection)
        try await key("\r", code: 36, in: window)
        XCTAssertEqual(opened, ["t1"], "A subsequent real query edit enables the first-result fallback again")
    }

    private func fixture() async throws -> HistoryStore {
        let store = try await HistoryStore(path: ":memory:")
        try await store.write(["projects": [["id": "p", "title": "Orchard"]], "threads": (0..<3).map { index in
            ["id": "t\(index)", "projectId": "p", "title": "Needle conversation \(index)", "provider": "codex", "updatedAt": 100 - index] as [String: Any]
        }])
        return store
    }
    @MainActor private func host(_ store: HistoryStore, open: @escaping (String) -> Void) async throws -> (NSWindow, NSTableView, CommandPaletteRows.Coordinator, NSTextView) {
        _ = NSApplication.shared
        let window = NSWindow(contentRect: NSRect(x: 200, y: 200, width: 576, height: 420), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        let content = NSHostingView(rootView: CommandPalette(store: store, open: open,
            chooseProject: { _ in XCTFail("Unexpected project activation") }, newThread: { _ in XCTFail("Unexpected thread creation") }))
        window.contentView = content
        window.makeKeyAndOrderFront(nil)
        try await eventually(window) {
            self.descendants(content).compactMap { $0 as? NSTableView }.contains {
                ($0.delegate as? CommandPaletteRows.Coordinator)?.owner.model.resultsCurrent == true
            }
        }
        let table = try XCTUnwrap(descendants(content).compactMap { $0 as? NSTableView }.first)
        let rows = try XCTUnwrap(table.delegate as? CommandPaletteRows.Coordinator)
        let editor = try XCTUnwrap(window.firstResponder as? NSTextView)
        return (window, table, rows, editor)
    }
    @MainActor private func edit(_ query: String, in editor: NSTextView) {
        editor.selectAll(nil); editor.insertText(query, replacementRange: NSRange(location: NSNotFound, length: 0))
    }
    @MainActor private func key(_ characters: String, code: UInt16, in window: NSWindow) async throws {
        let event = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: window.windowNumber, context: nil, characters: characters, charactersIgnoringModifiers: characters, isARepeat: false, keyCode: code))
        NSApp.postEvent(event, atStart: true)
        NSApp.sendEvent(try XCTUnwrap(NSApp.nextEvent(matching: .keyDown, until: Date(), inMode: .default, dequeue: true)))
        try await settle(window)
    }
    @MainActor private func settle(_ window: NSWindow) async throws {
        try await Task.sleep(for: .milliseconds(50)); window.contentView?.layoutSubtreeIfNeeded(); window.displayIfNeeded()
    }
    @MainActor private func eventually(_ window: NSWindow, _ condition: () -> Bool) async throws {
        for _ in 0..<80 {
            try await settle(window)
            if condition() { return }
        }
        XCTFail("Native palette did not reach the expected state")
    }
    @MainActor private func descendants(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap(descendants) }
}
