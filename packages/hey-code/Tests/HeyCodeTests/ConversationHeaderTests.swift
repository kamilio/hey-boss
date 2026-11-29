import AppKit
import SwiftUI
import XCTest
@testable import HeyCode

final class ConversationHeaderTests: XCTestCase {
    @MainActor func testBreadcrumbTextFitsAndParentCollapsesWithoutLosingNavigation() async throws {
        _ = NSApplication.shared
        let project = Project(id: "p", title: "Orchestrator", path: "", environment: "")
        var opened: [String] = [], created: [String] = []
        let title = "Check history paging and preserve the reading position throughout a long-running conversation"
        let host = NSHostingView(rootView: ConversationHeader(project: project, parentID: "parent", parentTitle: "Project navigation",
                                                             title: title, loading: false, openParent: { opened.append($0) }, newThread: { created.append($0) }).frame(height: 52))
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1200, height: 52), styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false; window.contentView = host; window.orderFront(nil)
        defer { window.close() }
        func descendants(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap(descendants) }
        func paint() async throws {
            try await Task.sleep(for: .milliseconds(25))
            host.layoutSubtreeIfNeeded(); window.displayIfNeeded()
        }
        try await paint()
        let header = try XCTUnwrap(descendants(host).compactMap { $0 as? ConversationHeader.Header }.first)
        XCTAssertEqual(header.parent.label.stringValue, "Project navigation")
        for label in [header.project.label, header.parent.label, header.projectSlash, header.parentSlash, header.title] {
            XCTAssertGreaterThanOrEqual(label.bounds.width, try XCTUnwrap(label.cell).cellSize.width,
                                       "An uncompressed breadcrumb must leave room for NSTextField's text insets")
        }
        XCTAssertEqual(header.project.icon.frame.width, 14)
        XCTAssertEqual(header.project.label.alignmentRect(forFrame: header.project.label.frame).minX - header.project.icon.frame.maxX, 6)
        window.setContentSize(NSSize(width: 535, height: 52)); try await paint()
        XCTAssertEqual(header.parent.label.stringValue, "...")
        XCTAssertEqual(header.parent.toolTip, "Project navigation")
        XCTAssertEqual(header.parent.accessibilityLabel(), "Open parent thread: Project navigation")
        XCTAssertGreaterThanOrEqual(header.title.alignmentRect(forFrame: header.title.frame).width, 40)
        XCTAssertLessThanOrEqual(header.parent.frame.maxX, header.title.frame.minX)
        for label in [header.project.label, header.parent.label, header.projectSlash, header.parentSlash] {
            XCTAssertGreaterThanOrEqual(label.bounds.width, try XCTUnwrap(label.cell).cellSize.width)
        }
        header.parent.performClick(nil); header.project.performClick(nil)
        XCTAssertEqual(opened, ["parent"]); XCTAssertEqual(created, ["p"])
        window.setContentSize(NSSize(width: 1200, height: 52)); try await paint()
        XCTAssertEqual(header.parent.label.stringValue, "Project navigation")
        XCTAssertEqual(header.project.label.stringValue, "Orchestrator")
    }
}
