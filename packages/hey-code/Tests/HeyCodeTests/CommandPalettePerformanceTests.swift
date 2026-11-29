import AppKit
import SwiftUI
import XCTest
@testable import HeyCode

final class CommandPalettePerformanceTests: XCTestCase {
    @MainActor func testKeyboardAndPagingAfterExtendedBrowsing() async throws {
        _ = NSApplication.shared
        let store = try await HistoryStore(path: ":memory:")
        try await store.write(["projects": [["id": "p", "title": "Project"]]])
        for batch in 0..<12 {
            try await store.write(["threads": (0..<1000).map { i in
                let id = batch * 1000 + i
                return ["id": "t\(id)", "projectId": "p", "title": "Conversation \(id)", "provider": "codex", "updatedAt": id] as [String: Any]
            }])
        }
        var chosen: [String] = []
        let controller = NSHostingController(rootView: CommandPalette(store: store, open: { chosen.append($0) }, chooseProject: { _ in XCTFail("Unexpected project action") }, newThread: { _ in XCTFail("Unexpected new-thread action") }))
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
            let table = descendants(controller.view).compactMap { $0 as? NSTableView }.first
            throw CodeError(message: "Command palette did not finish paging and scrolling: \(table?.numberOfRows ?? -1) rows, viewport \(String(describing: table?.visibleRect))")
        }
        try await paintUntil { descendants(controller.view).compactMap { $0 as? NSTableView }.first?.numberOfRows == 85 && window.firstResponder is NSTextView }
        let table = try XCTUnwrap(descendants(controller.view).compactMap { $0 as? NSTableView }.first)
        let field = try XCTUnwrap(descendants(controller.view).compactMap { $0 as? NSTextField }.first { $0.accessibilityIdentifier() == "command-palette-search" })
        let editor = try XCTUnwrap(window.firstResponder as? NSTextView)
        let delegate = try XCTUnwrap(field.delegate as? PickerSearchField.Coordinator)
        func command(_ selector: Selector) { XCTAssertTrue(delegate.control(field, textView: editor, doCommandBy: selector)) }
        func visible(_ row: Int) -> Bool { table.visibleRect.intersects(table.rect(ofRow: row)) }
        func milliseconds(_ duration: Duration) -> Double { Double(duration.components.seconds) * 1000 + Double(duration.components.attoseconds) / 1e15 }
        func p95(_ values: [Double]) -> Double { values.sorted()[values.count * 95 / 100] }
        command(#selector(NSResponder.moveUp(_:)))
        var loaded = 80, metrics: [[String: Any]] = [], pages: [Double] = []
        for target in [80, 10000] {
            while loaded < target {
                try await paintUntil { visible(loaded + 4) }
                let start = ContinuousClock.now, firstAddedRow = loaded + 4
                command(#selector(NSResponder.insertNewline(_:)))
                loaded += 80
                try await paintUntil { table.numberOfRows == loaded + 5 && visible(firstAddedRow) }
                pages.append(milliseconds(start.duration(to: .now)))
                for _ in 0..<80 { command(#selector(NSResponder.moveDown(_:))) }
            }
            command(#selector(NSResponder.moveUp(_:)))
            try await paintUntil { visible(loaded + 3) }
            var dispatch: [Double] = [], paint: [Double] = []
            for sample in 0..<110 {
                let selector = sample % 2 == 0 ? #selector(NSResponder.moveUp(_:)) : #selector(NSResponder.moveDown(_:))
                let start = ContinuousClock.now
                let accepted = delegate.control(field, textView: editor, doCommandBy: selector)
                let handled = ContinuousClock.now
                XCTAssertTrue(accepted)
                try await Task.sleep(for: .milliseconds(1))
                controller.view.layoutSubtreeIfNeeded(); window.displayIfNeeded()
                if sample >= 10 {
                    dispatch.append(milliseconds(start.duration(to: handled)))
                    paint.append(milliseconds(start.duration(to: .now)))
                }
            }
            for _ in 0..<40 { command(#selector(NSResponder.moveUp(_:))) }
            try await paintUntil { visible(loaded - 37) }
            command(#selector(NSResponder.insertNewline(_:)))
            XCTAssertEqual(chosen.last, "t\(12000 - loaded + 40)", "Rapid keyboard navigation must scroll beyond the current viewport")
            for _ in 0..<40 { command(#selector(NSResponder.moveDown(_:))) }
            try await paintUntil { visible(loaded + 3) }
            command(#selector(NSResponder.insertNewline(_:)))
            XCTAssertEqual(chosen.last, "t\(12000 - loaded)")
            XCTAssertTrue(window.firstResponder === editor)
            XCTAssertTrue(visible(loaded + 3), "Keyboard selection must scroll its conversation into view")
            let liveRows = descendants(table).filter { $0 is NSTableRowView }.count
            XCTAssertLessThan(liveRows, 40)
            metrics.append(["loadedThreads": loaded, "commandP95Ms": p95(dispatch), "commandToLayoutP95Ms": p95(paint), "liveRows": liveRows])
            command(#selector(NSResponder.moveDown(_:)))
        }
        XCTAssertTrue(try XCTUnwrap(table.view(atColumn: 0, row: loaded + 3, makeIfNecessary: true)).accessibilityPerformPress())
        XCTAssertEqual(chosen.last, "t\(12000 - loaded)")
        XCTAssertTrue(window.firstResponder === editor)
        print("NATIVE_COMMAND_PALETTE_PERFORMANCE " + String(decoding: try JSONSerialization.data(withJSONObject: ["storedThreads": 12000, "samples": 100, "results": metrics, "pages": pages.count, "pageToRowsP95Ms": p95(pages), "measurement": "Direct field commands; command-to-layout includes a 1ms render yield and forced native display, excluding GPU presentation. Paging waits for new native rows and the first added conversation in the viewport."], options: [.sortedKeys]), as: UTF8.self))
    }
}
