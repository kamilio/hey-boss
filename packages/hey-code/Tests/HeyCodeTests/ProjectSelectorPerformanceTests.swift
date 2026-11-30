import AppKit
import SwiftUI
import XCTest
@testable import HeyCode

final class ProjectSelectorPerformanceTests: XCTestCase {
    @MainActor func testKeyboardAndPagingAfterExtendedBrowsing() async throws {
        _ = NSApplication.shared
        let store = try await HistoryStore(path: ":memory:")
        for batch in 0..<12 {
            try await store.write(["projects": (0..<1000).map { i in
                let id = batch * 1000 + i
                return ["id": "p\(id)", "title": String(format: "Project %05d", id)]
            }])
        }
        var chosen: [String?] = []
        let controller = NSHostingController(rootView: ProjectSelector(store: store, selected: "p11999") { chosen.append($0?.id) })
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 288, height: 368), styleMask: [.titled], backing: .buffered, defer: false)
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
            throw CodeError(message: "Project picker did not finish paging and scrolling")
        }
        try await paintUntil { descendants(controller.view).compactMap { $0 as? NSTableView }.first?.numberOfRows == 82 && window.firstResponder is NSTextView }
        let table = try XCTUnwrap(descendants(controller.view).compactMap { $0 as? NSTableView }.first)
        let field = try XCTUnwrap(descendants(controller.view).compactMap { $0 as? NSTextField }.first { $0.accessibilityIdentifier() == "project-selector-search" })
        let editor = try XCTUnwrap(window.firstResponder as? NSTextView)
        let delegate = try XCTUnwrap(field.delegate as? PickerSearchField.Coordinator)
        func command(_ selector: Selector) { XCTAssertTrue(delegate.control(field, textView: editor, doCommandBy: selector)) }
        func visible(_ row: Int) -> Bool { table.visibleRect.intersects(table.rect(ofRow: row)) }
        func milliseconds(_ duration: Duration) -> Double { Double(duration.components.seconds) * 1000 + Double(duration.components.attoseconds) / 1e15 }
        func p95(_ values: [Double]) -> Double { values.sorted()[values.count * 95 / 100] }
        command(#selector(NSResponder.insertNewline(_:)))
        XCTAssertTrue(chosen.isEmpty, "An off-page selected project must not highlight or activate All projects")
        command(#selector(NSResponder.moveUp(_:)))
        var loaded = 80, metrics: [[String: Any]] = [], pages: [Double] = []
        for target in [80, 10000] {
            while loaded < target {
                try await paintUntil { visible(loaded + 1) }
                let start = ContinuousClock.now, firstAddedRow = loaded + 1
                command(#selector(NSResponder.insertNewline(_:)))
                loaded += 80
                try await paintUntil { table.numberOfRows == loaded + 2 && visible(firstAddedRow) }
                pages.append(milliseconds(start.duration(to: .now)))
                for _ in 0..<80 { command(#selector(NSResponder.moveDown(_:))) }
            }
            command(#selector(NSResponder.moveUp(_:)))
            try await paintUntil { visible(loaded) }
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
            try await paintUntil { visible(loaded - 40) }
            command(#selector(NSResponder.insertNewline(_:)))
            XCTAssertEqual(chosen.last ?? nil, "p\(loaded - 41)", "Rapid keyboard navigation must scroll beyond the current viewport")
            for _ in 0..<40 { command(#selector(NSResponder.moveDown(_:))) }
            try await paintUntil { visible(loaded) }
            command(#selector(NSResponder.insertNewline(_:)))
            XCTAssertEqual(chosen.last ?? nil, "p\(loaded - 1)")
            XCTAssertTrue(window.firstResponder === editor)
            XCTAssertTrue(visible(loaded), "Keyboard selection must scroll its project into view")
            let liveRows = descendants(table).filter { $0 is NSTableRowView }.count
            XCTAssertLessThan(liveRows, 40)
            metrics.append(["loadedProjects": loaded, "commandP95Ms": p95(dispatch), "commandToLayoutP95Ms": p95(paint), "liveRows": liveRows])
            command(#selector(NSResponder.moveDown(_:)))
        }
        let rows = try XCTUnwrap(table.delegate as? ProjectSelectorRows.Coordinator)
        try await paintUntil { rows.value(for: table.selectedRow) == .more && visible(loaded + 1) }
        let order = rows.owner.projects.map(\.id), origin = table.enclosingScrollView?.contentView.bounds.origin
        let highlighted = rows.value(for: table.selectedRow)
        var refreshes: [Double] = []
        for sample in 0..<20 {
            let title = "Project 09999 · Updated \(sample)"
            let start = ContinuousClock.now
            try await store.write(["projects": [["id": "p9999", "title": title]]])
            let page: ProjectPage = try await store.call(["op": "projects", "limit": 1])
            var picker = controller.rootView; picker.catalogRevision = page.revision; controller.rootView = picker
            try await paintUntil { rows.owner.projects.last?.title == title && !rows.owner.loading }
            refreshes.append(milliseconds(start.duration(to: .now)))
            XCTAssertEqual(rows.owner.projects.map(\.id), order, "Metadata refresh must preserve every browsed page and its order")
            XCTAssertEqual(rows.value(for: table.selectedRow), highlighted)
            XCTAssertEqual(table.enclosingScrollView?.contentView.bounds.origin, origin)
            XCTAssertTrue(window.firstResponder === editor)
        }
        print("NATIVE_PROJECT_REFRESH_PERFORMANCE loadedProjects=\(rows.owner.projects.count) refresh_p95_ms=\(p95(refreshes)) liveRows=\(descendants(table).filter { $0 is NSTableRowView }.count)")
        var scopeUpdates: [Double] = []
        let revision = rows.owner.revision, caret = editor.selectedRange()
        for sample in 0..<20 {
            let selectedIDs: Set<String> = sample.isMultiple(of: 2) ? ["p0", "p9999", "p11999"] : ["p80", "p11999"]
            let start = ContinuousClock.now
            var picker = ProjectSelector(store: store, selectedIDs: selectedIDs, choose: controller.rootView.choose)
            picker.catalogRevision = controller.rootView.catalogRevision
            controller.rootView = picker
            try await paintUntil { rows.owner.selectedIDs == selectedIDs }
            scopeUpdates.append(milliseconds(start.duration(to: .now)))
            XCTAssertEqual(rows.owner.revision, revision, "Scope changes must not reload ten thousand browsed projects")
            XCTAssertEqual(rows.owner.projects.map(\.id), order)
            XCTAssertEqual(rows.value(for: table.selectedRow), highlighted)
            XCTAssertEqual(table.enclosingScrollView?.contentView.bounds.origin, origin)
            XCTAssertTrue(window.firstResponder === editor); XCTAssertEqual(editor.selectedRange(), caret)
            XCTAssertLessThan(descendants(table).filter { $0 is NSTableRowView }.count, 40)
        }
        print("NATIVE_PROJECT_SCOPE_PERFORMANCE loadedProjects=\(rows.owner.projects.count) scope_to_layout_p95_ms=\(p95(scopeUpdates))")
        let lastCell = try XCTUnwrap(table.view(atColumn: 0, row: loaded, makeIfNecessary: true))
        XCTAssertTrue(lastCell.accessibilityPerformPress(), "Reused project cells must expose their native press action")
        XCTAssertEqual(chosen.last ?? nil, "p\(loaded - 1)")
        XCTAssertTrue(window.firstResponder === editor, "Accessibility activation preserves the search editor")
        print("NATIVE_PROJECT_PICKER_PERFORMANCE " + String(decoding: try JSONSerialization.data(withJSONObject: ["storedProjects": 12000, "selectedProject": "p11999", "samples": 100, "results": metrics, "pages": pages.count, "pageToRowsP95Ms": p95(pages), "measurement": "Direct field commands; command-to-layout includes a 1ms render yield and forced native display, excluding GPU presentation. Paging waits for new native rows and the first added project in the viewport."], options: [.sortedKeys]), as: UTF8.self))
    }
}
