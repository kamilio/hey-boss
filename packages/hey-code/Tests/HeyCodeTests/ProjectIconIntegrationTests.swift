import AppKit
import SwiftUI
import XCTest
@testable import HeyCode

final class ProjectIconIntegrationTests: XCTestCase {
    @MainActor func testProjectIconsReachNativeNavigationAndRefreshInSelectedScope() async throws {
        _ = NSApplication.shared
        let directory = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent(".build/icon-integration-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        for color in ["blue", "red"] {
            try Data("<svg xmlns=\"http://www.w3.org/2000/svg\" width=\"32\" height=\"32\"><rect width=\"32\" height=\"32\" fill=\"\(color)\"/></svg>".utf8).write(to: directory.appendingPathComponent("\(color).svg"))
        }
        let store = try await HistoryStore(path: ":memory:")
        try await store.write(["projects": [["id": "p", "title": "Native icons", "path": directory.path, "iconPath": "blue.svg"]]])
        let navigation = NavigationModel(store: store), conversation = ConversationModel(store: store)
        await navigation.refresh()
        let original = try XCTUnwrap(navigation.groups.first?.project)
        let workspace = HeyCodeWindow(navigation: navigation, conversation: conversation)
        workspace.makeKeyAndOrderFront(nil); defer { workspace.close() }
        func descendants(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap(descendants) }
        func waitForIcons(_ window: NSWindow, count: Int, red: Bool) async throws {
            for _ in 0..<80 {
                window.contentView?.layoutSubtreeIfNeeded(); window.displayIfNeeded()
                let icons = descendants(try XCTUnwrap(window.contentView)).compactMap { $0 as? ProjectIconView }.filter { !$0.isHiddenOrHasHiddenAncestor }
                if icons.count == count, icons.allSatisfy({ icon in
                    guard let data = icon.image?.tiffRepresentation, let pixels = NSBitmapImageRep(data: data),
                          let color = pixels.colorAt(x: pixels.pixelsWide / 2, y: pixels.pixelsHigh / 2)?.usingColorSpace(.sRGB) else { return false }
                    // AppKit color-manages SVG thumbnails; identify the replacement
                    // color without assuming that its TIFF round-trip keeps raw RGB.
                    return red ? color.redComponent > color.blueComponent + 0.5 : color.blueComponent > color.redComponent + 0.5
                }) {
                    for icon in icons {
                        XCTAssertEqual(icon.bounds.width, 16, accuracy: 0.5, "Decoded icons must stay inside their SwiftUI/AppKit row slot")
                        XCTAssertEqual(icon.bounds.height, 16, accuracy: 0.5)
                    }
                    return
                }
                try await Task.sleep(for: .milliseconds(25))
            }
            let icons = descendants(try XCTUnwrap(window.contentView)).compactMap { $0 as? ProjectIconView }.filter { !$0.isHiddenOrHasHiddenAncestor }
            let colors = icons.map { icon -> String in
                guard let data = icon.image?.tiffRepresentation, let pixels = NSBitmapImageRep(data: data) else { return "no image" }
                return String(describing: pixels.colorAt(x: pixels.pixelsWide / 2, y: pixels.pixelsHigh / 2)?.usingColorSpace(.sRGB))
            }
            XCTFail("Expected \(count) resolved \(red ? "red" : "blue") project icons; got \(colors)")
        }
        try await waitForIcons(workspace, count: 1, red: false)
        try await store.write(["projects": [["id": "p", "title": "Native icons", "iconPath": "red.svg"]]])
        await navigation.refresh(project: original)
        XCTAssertEqual(navigation.selectedProject?.iconPath, "red.svg", "Refreshing a selected project must reload host icon changes")
        try await waitForIcons(workspace, count: 2, red: true)

        let picker = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 576, height: 460), styleMask: [.titled], backing: .buffered, defer: false)
        picker.isReleasedWhenClosed = false
        picker.contentView = NSHostingView(rootView: ProjectSelector(store: store, selected: "p") { _ in })
        picker.makeKeyAndOrderFront(nil); defer { picker.close() }
        try await waitForIcons(picker, count: 1, red: true)
        picker.contentView = NSHostingView(rootView: CommandPalette(store: store, open: { _ in }, chooseProject: { _ in }, newThread: { _ in }))
        for _ in 0..<40 {
            if picker.firstResponder is NSTextView { break }
            try await Task.sleep(for: .milliseconds(25))
        }
        let search = try XCTUnwrap(picker.firstResponder as? NSTextView)
        search.insertText("Native", replacementRange: NSRange(location: NSNotFound, length: 0))
        try await waitForIcons(picker, count: 1, red: true)
    }
}
