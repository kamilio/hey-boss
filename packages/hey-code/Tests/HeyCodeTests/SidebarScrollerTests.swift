import AppKit
import XCTest
@testable import HeyCode

final class SidebarScrollerTests: XCTestCase {
    @MainActor func testCatalogAndSearchKeepTheirWidthAndScrollingAcrossScrollerStyles() async throws {
        _ = NSApplication.shared
        let store = try await HistoryStore(path: ":memory:")
        try await store.write(["projects": [["id": "p", "title": "Project"]], "threads": [["id": "short", "projectId": "p", "title": "Short catalog", "provider": "codex"]]])
        let navigation = NavigationModel(store: store), conversation = ConversationModel(store: store)
        await navigation.refresh()
        let window = HeyCodeWindow(navigation: navigation, conversation: conversation)
        window.makeKeyAndOrderFront(nil); defer { window.close() }
        func descendants(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap(descendants) }
        func paint() async throws {
            try await Task.sleep(for: .milliseconds(100))
            window.contentView?.layoutSubtreeIfNeeded(); window.displayIfNeeded()
        }
        try await paint()
        let outline = try XCTUnwrap(descendants(try XCTUnwrap(window.contentView)).compactMap { $0 as? NSOutlineView }.first)
        let scroll = try XCTUnwrap(outline.enclosingScrollView)
        let shortWidth = scroll.contentView.bounds.width
        XCTAssertEqual(shortWidth, scroll.bounds.width, accuracy: 0.5)
        try await store.write(["threads": (0..<80).map { ["id": "t\($0)", "projectId": "p", "title": "Long catalog \($0)", "provider": "codex"] }])
        await navigation.refresh(); try await paint()
        let wheel = try XCTUnwrap(CGEvent(scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 1, wheel1: -280, wheel2: 0, wheel3: 0))
        for style in [NSScroller.Style.legacy, .overlay] {
            scroll.scrollerStyle = style; try await paint()
            XCTAssertEqual(scroll.contentView.bounds.width, shortWidth, accuracy: 0.5, "Overflow must not take space from thread names or project controls")
            XCTAssertEqual(outline.bounds.width, shortWidth, accuracy: 0.5)
            outline.scrollRowToVisible(0)
            scroll.scrollWheel(with: try XCTUnwrap(NSEvent(cgEvent: wheel))); try await paint()
            XCTAssertGreaterThan(scroll.contentView.bounds.minY, 0, "Hiding the scrollbar must preserve native wheel scrolling")
            XCTAssertTrue(window.makeFirstResponder(outline))
            for (character, keyCode, row) in [("\u{f72b}", UInt16(119), outline.numberOfRows - 1), ("\u{f729}", UInt16(115), 0)] {
                window.sendEvent(try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0,
                    windowNumber: window.windowNumber, context: nil, characters: character, charactersIgnoringModifiers: character,
                    isARepeat: false, keyCode: keyCode)))
                try await paint()
                XCTAssertEqual(outline.selectedRow, row)
                XCTAssertTrue(outline.visibleRect.intersects(outline.rect(ofRow: row)))
            }
        }
        navigation.search = "Long catalog"; await navigation.searchThreads(); try await paint()
        let search = try XCTUnwrap(descendants(try XCTUnwrap(window.contentView)).compactMap { $0 as? NSTableView }.first { $0.accessibilityIdentifier() == "sidebar-search-results" })
        let searchScroll = try XCTUnwrap(search.enclosingScrollView)
        XCTAssertEqual(navigation.searchResults.count, 80)
        for style in [NSScroller.Style.legacy, .overlay] {
            searchScroll.scrollerStyle = style; try await paint()
            XCTAssertEqual(searchScroll.contentView.bounds.width, shortWidth, accuracy: 0.5, "Search and catalog rows must keep the same right edge")
            XCTAssertEqual(search.bounds.width, shortWidth, accuracy: 0.5)
            search.scrollRowToVisible(0)
            searchScroll.scrollWheel(with: try XCTUnwrap(NSEvent(cgEvent: wheel))); try await paint()
            XCTAssertGreaterThan(searchScroll.contentView.bounds.minY, 0)
        }
        navigation.search = ""; try await paint()
        XCTAssertEqual(scroll.contentView.bounds.width, shortWidth, accuracy: 0.5)
        XCTAssertEqual(navigation.groups.first?.threads.count, 80, "Scrolling must not eagerly load the remaining catalog")
    }
}
