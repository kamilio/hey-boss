import AppKit
import SwiftUI
import XCTest
@testable import HeyCode

final class PopupScrollerTests: XCTestCase {
    @MainActor func testPopupScrollbarsKeepThinGeometryAndNativeThumbDragging() async throws {
        _ = NSApplication.shared
        let store = try await HistoryStore(path: ":memory:")
        try await store.write(["projects": (0..<80).map { ["id": "p\($0)", "title": "Project \($0)"] },
                               "threads": (0..<80).map { ["id": "t\($0)", "projectId": "p0", "title": "Conversation \($0)", "provider": "codex", "updatedAt": $0] as [String: Any] }])
        for projectPicker in [true, false] {
            let content: NSView = projectPicker
                ? NSHostingView(rootView: ProjectSelector(store: store, selected: nil) { _ in XCTFail("Dragging must not choose a project") })
                : NSHostingView(rootView: CommandPalette(store: store, open: { _ in XCTFail("Dragging must not open a conversation") }, chooseProject: { _ in }, newThread: { _ in }))
            let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: projectPicker ? 288 : 576, height: projectPicker ? 368 : 420), styleMask: [.titled], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false; window.contentView = content; window.makeKeyAndOrderFront(nil)
            defer { window.close() }
            func descendants(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap(descendants) }
            func paint() async throws {
                try await Task.sleep(for: .milliseconds(100))
                content.layoutSubtreeIfNeeded(); window.displayIfNeeded()
            }
            for _ in 0..<30 {
                try await paint()
                if descendants(content).compactMap({ $0 as? NSTableView }).first?.numberOfRows ?? 0 >= 80 { break }
            }
            let table = try XCTUnwrap(descendants(content).compactMap { $0 as? NSTableView }.first)
            let scroll = try XCTUnwrap(table.enclosingScrollView)
            let bar = try XCTUnwrap(scroll.verticalScroller as? CodeScroller)
            let editor = try XCTUnwrap(window.firstResponder as? NSTextView)
            let firstRow = table.convert(table.rect(ofRow: 0), to: scroll)
            XCTAssertEqual(firstRow.minX, projectPicker ? 4 : 0, accuracy: 0.5)
            XCTAssertEqual(firstRow.minY, projectPicker ? 4 : 8, accuracy: 0.5)
            XCTAssertEqual(scroll.bounds.width, projectPicker ? 288 : 576, accuracy: 0.5, "Scrollbar geometry must use the popup width, with row padding inside the viewport")
            for style in [NSScroller.Style.legacy, .overlay] {
                scroll.scrollerStyle = style; try await paint()
                scroll.tile(); scroll.tile()
                let gutter: CGFloat = projectPicker || style == .overlay ? 0 : 6
                XCTAssertEqual(scroll.bounds.width - scroll.contentView.bounds.width, gutter, accuracy: 0.5)
                XCTAssertEqual(bar.rect(for: .knob).width, 6, accuracy: 0.5)
                let slot = bar.convert(bar.rect(for: .knobSlot), to: scroll)
                XCTAssertEqual(scroll.bounds.maxX - slot.maxX, projectPicker ? 1 : 0, accuracy: 0.5, "Repeated tiling must preserve the visible thumb's right inset")
                XCTAssertEqual(slot.minY, projectPicker ? 4 : 8, accuracy: 0.5)
                XCTAssertEqual(scroll.bounds.maxY - slot.maxY, projectPicker ? 4 : 8, accuracy: 0.5)
                XCTAssertGreaterThanOrEqual(bar.rect(for: .knob).minX, 0)
                XCTAssertLessThanOrEqual(bar.rect(for: .knob).maxX, bar.bounds.maxX)
                table.scrollRowToVisible(0); scroll.flashScrollers(); try await paint()
                func event(_ type: NSEvent.EventType, _ point: NSPoint) throws -> NSEvent {
                    try XCTUnwrap(NSEvent.mouseEvent(with: type, location: point, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                        windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1))
                }
                let knob = bar.rect(for: .knob)
                let start = bar.convert(NSPoint(x: knob.midX, y: knob.midY), to: nil)
                let end = bar.convert(NSPoint(x: knob.midX, y: bar.bounds.height * 0.7), to: nil)
                XCTAssertEqual(bar.testPart(start), .knob, "Native hit geometry must match the drawn six-point thumb")
                NSApp.postEvent(try event(.leftMouseUp, end), atStart: true)
                NSApp.postEvent(try event(.leftMouseDragged, end), atStart: true)
                XCTAssertTrue(content.hitTest(content.superview?.convert(start, from: nil) ?? start) === bar, "The drawn thumb must receive pointer events")
                window.sendEvent(try event(.leftMouseDown, start))
                try await paint()
                XCTAssertGreaterThan(scroll.contentView.bounds.minY, 100, "The six-point thumb must retain AppKit's drag behavior")
                XCTAssertTrue(window.firstResponder === editor, "Dragging must leave typing focus in search")
                let beforePage = scroll.contentView.bounds.minY
                let page = bar.rect(for: .decrementPage)
                XCTAssertFalse(page.isEmpty)
                let pagePoint = bar.convert(NSPoint(x: page.midX, y: page.midY), to: nil)
                NSApp.postEvent(try event(.leftMouseUp, pagePoint), atStart: true)
                window.sendEvent(try event(.leftMouseDown, pagePoint))
                try await paint()
                XCTAssertLessThan(scroll.contentView.bounds.minY, beforePage, "Clicking the track above the thumb must retain native paging")
                XCTAssertTrue(window.firstResponder === editor)
            }
        }
    }
}
