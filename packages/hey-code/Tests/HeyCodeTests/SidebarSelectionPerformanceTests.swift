import AppKit
import SwiftUI
import XCTest
@testable import HeyCode

final class SidebarSelectionPerformanceTests: XCTestCase {
    @MainActor func testSelectionNearEndOfLoadedHistory() async throws {
        _ = NSApplication.shared
        let store = try await HistoryStore(path: ":memory:")
        try await store.write(["projects": [["id": "p", "title": "Project"]]])
        let navigation = NavigationModel(store: store)
        await navigation.refresh()
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 264, height: 500), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = NSHostingView(rootView: ProjectSidebar(navigation: navigation, open: { navigation.selectedThreadID = $0 }, newChat: { _ in }))
        window.makeKeyAndOrderFront(nil); defer { window.close() }
        func descendants(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap(descendants) }
        func paint() {
            window.contentView?.layoutSubtreeIfNeeded(); window.displayIfNeeded()
        }
        try await Task.sleep(for: .milliseconds(100)); paint()
        let content = try XCTUnwrap(window.contentView)
        let outline = try XCTUnwrap(descendants(content).compactMap { $0 as? NSOutlineView }.first)
        let scroll = try XCTUnwrap(outline.enclosingScrollView)
        let search = try XCTUnwrap(descendants(content).compactMap { $0 as? NSTextField }.first { $0.accessibilityIdentifier() == "sidebar-search" })
        XCTAssertTrue(window.makeFirstResponder(search))
        let editor = try XCTUnwrap(window.firstResponder as? NSTextView)
        func milliseconds(_ start: ContinuousClock.Instant) -> Double {
            let elapsed = start.duration(to: .now).components
            return Double(elapsed.seconds) * 1000 + Double(elapsed.attoseconds) / 1e15
        }
        var smallSelection = 0.0
        for count in [80, 10_000, 50_000] {
            for start in stride(from: 0, to: count, by: 1000) {
                try await store.write(["threads": (start..<min(start + 1000, count)).map { ["id": "t\($0)", "projectId": "p", "title": "Chat \($0)", "provider": "codex", "updatedAt": count - $0] as [String: Any] }])
            }
            await navigation.refresh()
            while navigation.hasMoreThreads { await navigation.loadSidebarThreads(append: true) }
            navigation.selectedThreadID = navigation.sidebarThreads.last?.thread.id
            await navigation.reveal(try XCTUnwrap(navigation.sidebarThreads.last).thread)
            try await Task.sleep(for: .milliseconds(100)); paint()
            XCTAssertEqual(outline.numberOfRows, count)
            var selection: [Double] = [], reveal: [Double] = []
            for index in 0..<40 {
                let target = navigation.sidebarThreads[count - 2 + index % 2]
                let start = ContinuousClock.now
                navigation.selectedThreadID = target.thread.id
                let deadline = Date().addingTimeInterval(5)
                repeat {
                    try await Task.sleep(for: .milliseconds(1)); paint()
                } while (outline.item(atRow: outline.selectedRow) as? ThreadNode)?.thread.id != target.thread.id && Date() < deadline
                selection.append(milliseconds(start))
                XCTAssertTrue((outline.item(atRow: outline.selectedRow) as? ThreadNode)?.thread.id == target.thread.id)
                XCTAssertTrue(window.firstResponder === editor)
            }
            for index in 0..<40 {
                let target = navigation.sidebarThreads[count - 2 + index % 2]
                scroll.contentView.scroll(to: .zero); scroll.reflectScrolledClipView(scroll.contentView); paint()
                XCTAssertFalse(outline.visibleRect.intersects(outline.rect(ofRow: navigation.sidebarThreads.firstIndex { $0.thread.id == target.thread.id }!)))
                let start = ContinuousClock.now
                navigation.selectedThreadID = target.thread.id
                await navigation.reveal(target.thread)
                let deadline = Date().addingTimeInterval(5)
                repeat {
                    try await Task.sleep(for: .milliseconds(1)); paint()
                } while ((outline.item(atRow: outline.selectedRow) as? ThreadNode)?.thread.id != target.thread.id || !outline.visibleRect.intersects(outline.rect(ofRow: outline.selectedRow))) && Date() < deadline
                reveal.append(milliseconds(start))
                XCTAssertTrue((outline.item(atRow: outline.selectedRow) as? ThreadNode)?.thread.id == target.thread.id)
                XCTAssertTrue(outline.visibleRect.intersects(outline.rect(ofRow: outline.selectedRow)))
                XCTAssertTrue(window.firstResponder === editor)
            }
            let origin = scroll.contentView.bounds.origin, selectedRow = outline.selectedRow
            var originalRows: [Int: ObjectIdentifier] = [:]
            outline.enumerateAvailableRowViews { row, index in originalRows[index] = ObjectIdentifier(row) }
            let revision = navigation.revision
            var appearances: [Double] = []
            for index in 0..<20 {
                let start = ContinuousClock.now
                window.appearance = NSAppearance(named: index.isMultiple(of: 2) ? .darkAqua : .aqua)
                try await Task.sleep(for: .milliseconds(1)); paint()
                appearances.append(milliseconds(start))
                XCTAssertEqual(scroll.contentView.bounds.origin, origin)
                XCTAssertEqual(outline.selectedRow, selectedRow)
                XCTAssertTrue(window.firstResponder === editor)
                XCTAssertEqual(navigation.revision, revision)
                var currentRows: [Int: ObjectIdentifier] = [:]
                outline.enumerateAvailableRowViews { row, index in currentRows[index] = ObjectIdentifier(row) }
                XCTAssertEqual(currentRows, originalRows, "Appearance changes must redraw existing rows without rebuilding the browsed catalog")
            }
            var rows = 0
            outline.enumerateAvailableRowViews { _, _ in rows += 1 }
            XCTAssertLessThan(rows, 24)
            let selectionP95 = selection.sorted()[37]
            if count == 80 { smallSelection = selectionP95 }
            XCTAssertLessThan(selectionP95, max(20, smallSelection * 5), "Selecting loaded chats must stay responsive as the catalog grows")
            let report: [String: Any] = ["loadedChats": count, "selectionToLayoutP95Ms": selectionP95, "revealToLayoutP95Ms": reveal.sorted()[37], "appearanceToLayoutP95Ms": appearances.sorted()[18], "liveRows": rows,
                "measurement": "Selection, reveal, and appearance changes near end of loaded native catalog; layout includes 1 ms render yield, excludes GPU presentation"]
            print("NATIVE_SIDEBAR_SELECTION " + String(decoding: try JSONSerialization.data(withJSONObject: report, options: [.sortedKeys]), as: UTF8.self))
        }
    }
}
