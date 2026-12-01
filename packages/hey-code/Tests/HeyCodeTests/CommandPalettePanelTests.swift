import AppKit
import XCTest
@testable import HeyCode

@MainActor extension NSWindow {
    var commandPalette: NSWindow? { childWindows?.first { $0.identifier?.rawValue == "command-palette" } }
}

final class CommandPalettePanelTests: XCTestCase {
    @MainActor func testPanelFollowsWorkspaceSwitchesToCommandsAndClosesWithParent() async throws {
        _ = NSApplication.shared
        let store = try await HistoryStore(path: ":memory:")
        try await store.write(["projects": [["id": "a", "title": "Alpha"], ["id": "b", "title": "Beta"]]])
        let navigation = NavigationModel(store: store), conversation = ConversationModel(store: store)
        await navigation.refresh()
        let window = HeyCodeWindow(navigation: navigation, conversation: conversation)
        window.makeKeyAndOrderFront(nil); defer { window.close() }
        func key(_ target: NSWindow, _ character: String, code: UInt16) throws {
            let event = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: .command, timestamp: 0, windowNumber: target.windowNumber, context: nil, characters: character, charactersIgnoringModifiers: character, isARepeat: false, keyCode: code))
            XCTAssertTrue(target.performKeyEquivalent(with: event))
        }
        func settle() async throws { try await Task.sleep(for: .milliseconds(150)); window.contentView?.layoutSubtreeIfNeeded() }
        try await settle()
        try key(window, "n", code: 45); try await settle()
        let panel = try XCTUnwrap(window.commandPalette)
        let original = panel.frame
        window.setFrameOrigin(NSPoint(x: window.frame.minX + 20, y: window.frame.minY - 10))
        try await settle()
        XCTAssertEqual(panel.frame.minX, original.minX + 20, accuracy: 1)
        XCTAssertEqual(panel.frame.minY, original.minY - 10, accuracy: 1)
        window.setContentSize(NSSize(width: 900, height: 600)); try await settle()
        XCTAssertEqual(panel.frame.midX, window.frame.midX, accuracy: 1)
        XCTAssertTrue(window.frame.contains(panel.frame))
        try key(panel, "n", code: 45); try await settle()
        XCTAssertTrue(window.commandPalette === panel, "Repeated New thread must keep its chooser open")
        try key(panel, "k", code: 40); try await settle()
        XCTAssertTrue(window.commandPalette === panel, "Cmd+K switches the open project chooser to commands")
        func descendants(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap(descendants) }
        let search = try XCTUnwrap(descendants(try XCTUnwrap(panel.contentView)).compactMap { $0 as? NSTextField }.first { $0.accessibilityIdentifier() == "command-palette-search" })
        XCTAssertEqual(search.placeholderAttributedString?.string, "Search commands, projects, and threads...")
        XCTAssertTrue(panel.firstResponder is NSTextView)
        window.close(); try await settle()
        XCTAssertFalse(panel.isVisible)
        XCTAssertNil(window.commandPalette)
    }
}
