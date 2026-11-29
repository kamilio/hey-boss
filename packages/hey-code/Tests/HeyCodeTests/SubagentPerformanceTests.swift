import AppKit
import SwiftUI
import XCTest
@testable import HeyCode

final class SubagentPerformanceTests: XCTestCase {
    @MainActor func testKeyboardAndPagingAfterExtendedBrowsing() async throws {
        _ = NSApplication.shared
        let store = try await HistoryStore(path: ":memory:")
        try await store.write(["projects": [["id": "p", "title": "Project"]], "threads": [["id": "parent", "projectId": "p", "title": "Parent", "provider": "codex"]]])
        for batch in 0..<12 {
            try await store.write(["threads": (0..<1000).map { i in
                let id = batch * 1000 + i
                return ["id": "c\(id)", "projectId": "p", "parentId": "parent", "title": String(format: "Worker %05d", id), "provider": id % 2 == 0 ? "codex" : "claude", "status": "completed"]
            }])
        }
        var chosen: [String] = []
        let controller = NSHostingController(rootView: SubagentList(store: store, parentID: "parent") { chosen.append($0) }.frame(width: 440, height: 460))
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 440, height: 460), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false; window.contentViewController = controller
        window.makeKeyAndOrderFront(nil); defer { window.close() }
        func descendants(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap(descendants) }
        func paintUntil(_ detail: String, _ ready: () -> Bool) async throws {
            let deadline = Date().addingTimeInterval(10)
            repeat {
                controller.view.layoutSubtreeIfNeeded(); window.displayIfNeeded()
                if ready() { return }
                try await Task.sleep(for: .milliseconds(1))
            } while Date() < deadline
            let table = descendants(controller.view).compactMap { $0 as? NSTableView }.first
            throw CodeError(message: "Subagent picker did not finish \(detail); selected=\(table?.selectedRow ?? -2), visible=\(String(describing: table?.visibleRect)), responder=\(String(describing: window.firstResponder))")
        }
        try await paintUntil("initial rows and search focus") { descendants(controller.view).compactMap { $0 as? NSTableView }.first?.numberOfRows == 81 && window.firstResponder is NSTextView }
        let table = try XCTUnwrap(descendants(controller.view).compactMap { $0 as? NSTableView }.first)
        let editor = try XCTUnwrap(window.firstResponder as? NSTextView)
        func key(_ code: UInt16, times: Int = 1) throws {
            for _ in 0..<times {
                let event = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: window.windowNumber, context: nil, characters: code == 125 ? "\u{f701}" : code == 126 ? "\u{f700}" : "\r", charactersIgnoringModifiers: code == 125 ? "\u{f701}" : code == 126 ? "\u{f700}" : "\r", isARepeat: false, keyCode: code))
                window.sendEvent(event)
            }
        }
        func visible(_ row: Int) -> Bool { table.visibleRect.intersects(table.rect(ofRow: row)) }
        func milliseconds(_ duration: Duration) -> Double { Double(duration.components.seconds) * 1000 + Double(duration.components.attoseconds) / 1e15 }
        func p95(_ values: [Double]) -> Double { values.sorted()[values.count * 95 / 100] }
        var loaded = 80, pages: [Double] = []
        try await Task.sleep(for: .milliseconds(100))
        try key(36); try await Task.sleep(for: .milliseconds(10))
        XCTAssertEqual(chosen.last, "c11999", "Initial selection must be ready before measuring navigation")
        XCTAssertTrue(window.firstResponder === editor, "Initial activation must preserve typing focus")
        try key(125, times: 80)
        for target in [80, 10000] {
            while loaded < target {
                try await paintUntil("scrolling to More after \(loaded) children") { visible(loaded) }
                let start = ContinuousClock.now, firstAdded = loaded
                try key(36); loaded += 80
                try await paintUntil("paging to \(loaded) children") { table.numberOfRows == loaded + 1 && visible(firstAdded) }
                pages.append(milliseconds(start.duration(to: .now)))
                try key(125, times: 80)
            }
            try key(126)
            try await paintUntil("scrolling to the last of \(loaded) children") { visible(loaded - 1) }
            var dispatch: [Double] = [], paint: [Double] = []
            for sample in 0..<110 {
                let start = ContinuousClock.now
                try key(sample % 2 == 0 ? 126 : 125)
                let handled = ContinuousClock.now
                try await Task.sleep(for: .milliseconds(1))
                controller.view.layoutSubtreeIfNeeded(); window.displayIfNeeded()
                if sample >= 10 { dispatch.append(milliseconds(start.duration(to: handled))); paint.append(milliseconds(start.duration(to: .now))) }
            }
            print("NATIVE_SUBAGENT_ARROW_BASELINE " + String(decoding: try JSONSerialization.data(withJSONObject: ["loadedSubagents": loaded, "keyP95Ms": p95(dispatch), "keyToLayoutP95Ms": p95(paint)], options: [.sortedKeys]), as: UTF8.self))
            try key(126, times: 40)
            try await paintUntil("rapid scrolling to child row \(loaded - 41)") { visible(loaded - 41) }
            try key(36); try await Task.sleep(for: .milliseconds(10))
            XCTAssertEqual(chosen.last, "c\(12000 - loaded + 40)")
            try key(125, times: 40)
            try await paintUntil("rapid scrolling to child row \(loaded - 1)") { visible(loaded - 1) }
            try key(36); try await Task.sleep(for: .milliseconds(10))
            XCTAssertEqual(chosen.last, "c\(12000 - loaded)")
            XCTAssertTrue(window.firstResponder === editor)
            let liveRows = descendants(table).filter { $0 is NSTableRowView }.count
            XCTAssertLessThan(liveRows, 40)
            print("NATIVE_SUBAGENT_PERFORMANCE " + String(decoding: try JSONSerialization.data(withJSONObject: ["storedSubagents": 12000, "loadedSubagents": loaded, "samples": 100, "keyP95Ms": p95(dispatch), "keyToLayoutP95Ms": p95(paint), "liveRows": liveRows, "measurement": "Native arrows near the end of loaded results; layout includes a 1 ms render yield and excludes GPU presentation"], options: [.sortedKeys]), as: UTF8.self))
            try key(125)
        }
        print("NATIVE_SUBAGENT_PAGING " + String(decoding: try JSONSerialization.data(withJSONObject: ["pages": pages.count, "pageP95Ms": p95(pages)], options: [.sortedKeys]), as: UTF8.self))
        try await paintUntil("selecting More") { table.selectedRow == loaded }
        let rows = try XCTUnwrap(table.delegate as? SubagentRows.Coordinator)
        let pointer = NSEvent.mouseLocation, offset = table.visibleRect.origin
        rows.owner.hover(.child("c2000"), pointer)
        try await Task.sleep(for: .milliseconds(10)); controller.view.layoutSubtreeIfNeeded()
        XCTAssertEqual(table.selectedRow, loaded, "Rows under a stationary pointer must not overwrite keyboard selection")
        rows.owner.hover(.child("c2000"), NSPoint(x: pointer.x + 1, y: pointer.y))
        try await paintUntil("pointer selection") { table.selectedRow == loaded - 1 }
        XCTAssertEqual(table.visibleRect.origin, offset, "Pointer highlight must not scroll")
        let cell = try XCTUnwrap(table.view(atColumn: 0, row: loaded - 1, makeIfNecessary: false))
        XCTAssertTrue(cell.accessibilityPerformPress())
        XCTAssertEqual(chosen.last, "c2000")
        XCTAssertTrue(window.firstResponder === editor)
        let beforeSearch = chosen
        editor.insertText("Worker 11999", replacementRange: NSRange(location: 0, length: editor.string.utf16.count))
        try await paintUntil("disabling stale results") { !cell.isAccessibilityEnabled() }
        XCTAssertFalse(cell.accessibilityPerformPress())
        XCTAssertEqual(chosen, beforeSearch)
        try await paintUntil("filtered child") { table.numberOfRows == 1 && table.selectedRow == 0 }
        let filtered = try XCTUnwrap(table.view(atColumn: 0, row: 0, makeIfNecessary: false))
        XCTAssertEqual(filtered.accessibilityIdentifier(), "subagent-c11999")
        XCTAssertTrue(filtered.accessibilityPerformPress())
        XCTAssertEqual(chosen.last, "c11999", "Reused rows activate their current child")
        try key(126, times: 2); try key(125, times: 2)
        try await Task.sleep(for: .milliseconds(10)); controller.view.layoutSubtreeIfNeeded()
        XCTAssertEqual(table.selectedRow, 0, "Arrows clamp at either end")
        let field = try XCTUnwrap(descendants(controller.view).compactMap { $0 as? NSTextField }.first { $0.accessibilityIdentifier() == "subagent-search" })
        let delegate = try XCTUnwrap(field.delegate as? PickerSearchField.Coordinator)
        editor.setMarkedText("候", selectedRange: NSRange(location: 1, length: 0), replacementRange: NSRange(location: 0, length: editor.string.utf16.count))
        XCTAssertFalse(delegate.control(field, textView: editor, doCommandBy: #selector(NSResponder.moveDown(_:))))
        XCTAssertFalse(delegate.control(field, textView: editor, doCommandBy: #selector(NSResponder.insertNewline(_:))))
        XCTAssertTrue(editor.hasMarkedText())
        XCTAssertTrue(delegate.control(field, textView: editor, doCommandBy: #selector(NSResponder.cancelOperation(_:))))
        XCTAssertFalse(editor.hasMarkedText())
        editor.insertText("No matching child", replacementRange: NSRange(location: 0, length: editor.string.utf16.count))
        try await paintUntil("empty search") { table.numberOfRows == 0 && table.selectedRow == -1 }
        let beforeEmpty = chosen
        try key(36)
        XCTAssertEqual(chosen, beforeEmpty)
        XCTAssertTrue(window.firstResponder === editor)
    }
}
