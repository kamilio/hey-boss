import AppKit
import SwiftUI
import XCTest
@testable import HeyCode

final class CommandPaletteSnippetPerformanceTests: XCTestCase {
    @MainActor func testVisibleExcerptsStayBoundedAfterTenThousandResults() async throws {
        _ = NSApplication.shared
        let package = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let directory = package.appendingPathComponent(".build/snippet-performance-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = try await HistoryStore(path: directory.appendingPathComponent("history.sqlite").path)
        try await store.write(["projects": [["id": "p", "title": "Orchard"]]])
        for batch in 0..<12 {
            let ids = (0..<1000).map { batch * 1000 + $0 }
            try await store.write([
                "threads": ids.map { id in
                    ["id": "t\(id)", "projectId": "p", "title": "Conversation \(id)", "provider": "codex", "updatedAt": id] as [String: Any]
                },
                "messages": ids.map { id in
                    ["threadId": "t\(id)", "id": "m\(id)", "kind": id.isMultiple(of: 2) ? "user" : "assistant", "text": "Keep the needle reply for conversation \(id) after reconnecting."]
                },
            ])
        }
        var chosen: [String] = []
        let controller = NSHostingController(rootView: CommandPalette(store: store,
            open: { chosen.append($0) }, chooseProject: { _ in XCTFail("Unexpected scope change") },
            newThread: { _ in XCTFail("Unexpected agent launch") }))
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 576, height: 420), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false; window.contentViewController = controller
        window.makeKeyAndOrderFront(nil); defer { window.close() }
        func descendants(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap(descendants) }
        func paintUntil(_ ready: () -> Bool) async throws {
            let deadline = Date().addingTimeInterval(10)
            repeat {
                controller.view.layoutSubtreeIfNeeded(); window.displayIfNeeded()
                if ready() { return }
                try await Task.sleep(for: .milliseconds(1))
            } while Date() < deadline
            XCTFail("Message search did not settle")
            throw CodeError(message: "Message search did not settle")
        }
        try await paintUntil { window.firstResponder is NSTextView && descendants(controller.view).contains { $0 is NSTableView } }
        let editor = try XCTUnwrap(window.firstResponder as? NSTextView)
        let table = try XCTUnwrap(descendants(controller.view).compactMap { $0 as? NSTableView }.first)
        let rows = try XCTUnwrap(table.delegate as? CommandPaletteRows.Coordinator)
        let field = try XCTUnwrap(descendants(controller.view).compactMap { $0 as? NSTextField }.first { $0.accessibilityIdentifier() == "command-palette-search" })
        let commands = try XCTUnwrap(field.delegate as? PickerSearchField.Coordinator)
        editor.insertText("needle", replacementRange: NSRange(location: NSNotFound, length: 0))
        try await paintUntil { rows.owner.model.resultsCurrent && rows.threads.count == 80 && rows.loadedQuery == "needle" }
        let model = rows.owner.model
        func command(_ selector: Selector) { XCTAssertTrue(commands.control(field, textView: editor, doCommandBy: selector)) }
        func visible(_ id: String) -> Bool {
            guard let row = rows.row(for: .thread(id)) else { return false }
            return table.visibleRect.intersects(table.rect(ofRow: row))
        }
        func milliseconds(_ duration: Duration) -> Double { Double(duration.components.seconds) * 1000 + Double(duration.components.attoseconds) / 1e15 }
        func p95(_ values: [Double]) -> Double { values.sorted()[values.count * 95 / 100] }
        var metrics: [[String: Any]] = [], pageDurations: [Double] = []
        for target in [80, 10000] {
            while model.threads.count < target {
                let loaded = model.threads.count
                let firstAdded = "t\(11999 - loaded)"
                command(#selector(NSResponder.scrollToEndOfDocument(_:)))
                let start = ContinuousClock.now
                command(#selector(NSResponder.insertNewline(_:)))
                try await paintUntil { rows.threads.count == loaded + 80 && rows.owner.selection == .thread(firstAdded) && visible(firstAdded) }
                pageDurations.append(milliseconds(start.duration(to: .now)))
            }
            let loaded = model.threads.count
            let lastID = "t\(12000 - loaded)"
            command(#selector(NSResponder.scrollToEndOfDocument(_:)))
            command(#selector(NSResponder.moveUp(_:)))
            try await paintUntil { rows.owner.selection == .thread(lastID) && visible(lastID) }
            var dispatch: [Double] = [], paint: [Double] = []
            for sample in 0..<110 {
                let start = ContinuousClock.now
                command(sample.isMultiple(of: 2) ? #selector(NSResponder.moveUp(_:)) : #selector(NSResponder.moveDown(_:)))
                let handled = ContinuousClock.now
                try await Task.sleep(for: .milliseconds(1))
                controller.view.layoutSubtreeIfNeeded(); window.displayIfNeeded()
                if sample >= 10 {
                    dispatch.append(milliseconds(start.duration(to: handled)))
                    paint.append(milliseconds(start.duration(to: .now)))
                }
            }
            try await paintUntil {
                guard let row = rows.row(for: .thread(lastID)), let cell = table.view(atColumn: 0, row: row, makeIfNecessary: false) else { return false }
                return descendants(cell).compactMap { $0 as? NSTextField }.contains { $0.stringValue.contains("needle reply") }
            }
            command(#selector(NSResponder.insertNewline(_:)))
            XCTAssertEqual(chosen.last, lastID)
            XCTAssertTrue(window.firstResponder === editor); XCTAssertEqual(editor.string, "needle")
            XCTAssertTrue(model.threads.allSatisfy { $0.matchSource == "message" && $0.bodyMatch != nil })
            let liveRows = descendants(table).filter { $0 is NSTableRowView }.count
            XCTAssertLessThan(liveRows, 40)
            XCTAssertLessThanOrEqual(rows.snippets.count, 32)
            XCTAssertLessThanOrEqual(rows.snippetRequests.count, 32)
            XCTAssertFalse(rows.snippets.isEmpty)
            metrics.append(["loadedThreads": loaded, "commandP95Ms": p95(dispatch), "commandToLayoutP95Ms": p95(paint), "liveRows": liveRows, "cachedSnippets": rows.snippets.count, "requestedSnippets": rows.snippetRequests.count])
        }
        print("NATIVE_COMMAND_SNIPPET_PERFORMANCE " + String(decoding: try JSONSerialization.data(withJSONObject: ["storedThreads": 12000, "samples": 100, "results": metrics, "pageToRowsP95Ms": p95(pageDurations)], options: [.sortedKeys]), as: UTF8.self))
    }
}
