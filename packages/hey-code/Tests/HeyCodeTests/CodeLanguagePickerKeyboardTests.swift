import AppKit
import XCTest
@testable import HeyCode

final class CodeLanguagePickerKeyboardTests: XCTestCase {
    @MainActor private final class ParentWindow: NSWindow {
        var returnShortcuts = 0
        override func performKeyEquivalent(with event: NSEvent) -> Bool {
            if [36, 76].contains(event.keyCode), event.modifierFlags.contains(.command) {
                returnShortcuts += 1
                return true
            }
            return super.performKeyEquivalent(with: event)
        }
    }

    @MainActor private func settle() async throws {
        try await Task.sleep(for: .milliseconds(80))
        for _ in 0..<100 {
            guard let event = NSApp.nextEvent(matching: .any, until: Date(), inMode: .default, dequeue: true) else { break }
            NSApp.sendEvent(event)
        }
    }
    @MainActor private func descendants(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap(descendants) }
    @MainActor private func key(_ window: NSWindow, code: UInt16, text: String, modifiers: NSEvent.ModifierFlags = []) throws {
        let event = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: modifiers, timestamp: 0,
            windowNumber: window.windowNumber, context: nil, characters: text, charactersIgnoringModifiers: text, isARepeat: false, keyCode: code))
        if modifiers.contains(.command) { XCTAssertTrue(window.performKeyEquivalent(with: event)) }
        else { window.sendEvent(event) }
    }
    @MainActor private func fixture() async throws -> (ParentWindow, CodeLanguageButton, NSTextField, NSWindow, NSTextView, NSTableView) {
        _ = NSApplication.shared
        let policy = NSApp.activationPolicy()
        NSApp.setActivationPolicy(.regular)
        let window = ParentWindow(contentRect: NSRect(x: 160, y: 160, width: 500, height: 480), styleMask: [.titled], backing: .buffered, defer: false)
        addTeardownBlock { @MainActor in
            window.close(); NSApp.setActivationPolicy(policy); try await self.settle()
        }
        window.isReleasedWhenClosed = false
        let button = CodeLanguageButton(frame: NSRect(x: 40, y: 360, width: 130, height: 24))
        button.rawInfo = "swift"
        let next = NSTextField(frame: NSRect(x: 40, y: 310, width: 240, height: 24))
        window.contentView?.addSubview(button); window.contentView?.addSubview(next)
        window.autorecalculatesKeyViewLoop = false; button.nextKeyView = next; next.nextKeyView = button
        window.makeKeyAndOrderFront(nil); NSApp.activate(ignoringOtherApps: true)
        try await settle()
        button.performClick(nil); try await settle()
        let panel = try XCTUnwrap(window.childWindows?.first { $0.isVisible })
        let search = try XCTUnwrap(panel.firstResponder as? NSTextView)
        let table = try XCTUnwrap(descendants(try XCTUnwrap(panel.contentView)).compactMap { $0 as? NSTableView }.first)
        return (window, button, next, panel, search, table)
    }

    @MainActor func testModifiedArrowsWrapWithoutChangingSearchSelection() async throws {
        let (window, button, _, panel, search, table) = try await fixture()
        defer { button.closePicker(); window.close() }
        search.insertText("script", replacementRange: NSRange(location: 0, length: 0))
        try await settle()
        let selection = NSRange(location: 2, length: 2)
        search.setSelectedRange(selection)
        XCTAssertEqual(table.numberOfRows, 2)
        XCTAssertEqual(table.selectedRow, 0)
        for modifiers in [NSEvent.ModifierFlags.option, .shift, .command, .control, [.option, .shift], [.command, .option], [.control, .option]] {
            for (code, text, row) in [(UInt16(126), "\u{f700}", 1), (125, "\u{f701}", 0), (125, "\u{f701}", 1), (125, "\u{f701}", 0)] {
                try key(panel, code: code, text: text, modifiers: modifiers)
                XCTAssertEqual(table.selectedRow, row)
                XCTAssertEqual(search.string, "script")
                XCTAssertEqual(search.selectedRange(), selection)
                XCTAssertTrue(panel.firstResponder === search)
            }
        }
    }

    @MainActor func testModifiedReturnNeverSelectsOrForwardsSendAndKeypadEnterSelects() async throws {
        let (window, button, _, panel, search, table) = try await fixture()
        defer { button.closePicker(); window.close() }
        var chosen: [String] = []
        button.choose = { chosen.append($0) }
        search.insertText("rust", replacementRange: NSRange(location: 0, length: 0))
        try await settle()
        let selection = NSRange(location: 1, length: 2)
        search.setSelectedRange(selection)
        for code in [UInt16(36), 76] {
            for modifiers in [NSEvent.ModifierFlags.shift, .option, .control, .command, [.command, .shift]] {
                try key(panel, code: code, text: code == 76 ? "\u{3}" : "\r", modifiers: modifiers)
                try await settle()
                XCTAssertTrue(panel.isVisible)
                XCTAssertTrue(panel.firstResponder === search)
                XCTAssertEqual(search.string, "rust")
                XCTAssertEqual(search.selectedRange(), selection)
                XCTAssertEqual(table.selectedRow, 0)
                XCTAssertTrue(chosen.isEmpty)
                XCTAssertEqual(window.returnShortcuts, 0, "The popup must consume Command-Return before parent send shortcuts")
            }
        }
        try key(panel, code: 76, text: "\u{3}")
        try await settle()
        XCTAssertEqual(chosen, ["rust"])
        XCTAssertFalse(panel.isVisible)
        XCTAssertTrue(window.firstResponder === button)
    }

    @MainActor func testTabTraversesAndShiftTabRetainsPopupQueryAndCaret() async throws {
        let (window, button, next, panel, search, _) = try await fixture()
        defer { button.closePicker(); window.close() }
        search.insertText("script", replacementRange: NSRange(location: 0, length: 0))
        try await settle()
        let selection = NSRange(location: 2, length: 1)
        search.setSelectedRange(selection)
        try key(panel, code: 48, text: "\t", modifiers: .shift)
        try await settle()
        XCTAssertTrue(panel.isVisible)
        XCTAssertTrue(window.isKeyWindow)
        XCTAssertTrue(window.firstResponder === button)
        let field = try XCTUnwrap(descendants(try XCTUnwrap(panel.contentView)).compactMap { $0 as? NSTextField }.first { $0.accessibilityIdentifier() == "code-language-search" })
        XCTAssertEqual(field.stringValue, "script")
        try key(window, code: 48, text: "\t")
        try await settle()
        let resumed = try XCTUnwrap(panel.firstResponder as? NSTextView)
        XCTAssertTrue(panel.isKeyWindow)
        XCTAssertEqual(resumed.string, "script")
        XCTAssertEqual(resumed.selectedRange(), selection)
        try key(panel, code: 48, text: "\t")
        try await settle()
        XCTAssertFalse(panel.isVisible)
        XCTAssertTrue(window.firstResponder === next.currentEditor())
        button.performClick(nil); try await settle()
        let reopened = try XCTUnwrap(window.childWindows?.first { $0.isVisible })
        XCTAssertEqual((reopened.firstResponder as? NSTextView)?.string, "", "Closing the popup clears its query")
    }

    @MainActor func testCompositionEscapeKeepsPopupAndCommandReturnCannotSend() async throws {
        let (window, button, _, panel, search, _) = try await fixture()
        defer { button.closePicker(); window.close() }
        search.setMarkedText("swift", selectedRange: NSRange(location: 2, length: 0), replacementRange: NSRange(location: 0, length: 0))
        XCTAssertTrue(search.hasMarkedText())
        try key(panel, code: 36, text: "\r", modifiers: .command)
        XCTAssertTrue(search.hasMarkedText())
        XCTAssertEqual(window.returnShortcuts, 0)
        try key(panel, code: 53, text: "\u{1b}")
        try await settle()
        XCTAssertTrue(panel.isVisible)
        XCTAssertFalse(search.hasMarkedText())
        try key(panel, code: 53, text: "\u{1b}")
        try await settle()
        XCTAssertFalse(panel.isVisible)
    }

    @MainActor func testBackwardTabFromTriggerClosesWhenFocusLeavesPopupRegion() async throws {
        let (window, button, previous, panel, _, _) = try await fixture()
        defer { button.closePicker(); window.close() }
        try key(panel, code: 48, text: "\t", modifiers: .shift)
        try await settle()
        XCTAssertTrue(panel.isVisible)
        XCTAssertTrue(window.firstResponder === button)
        try key(window, code: 48, text: "\t", modifiers: .shift)
        try await settle()
        XCTAssertFalse(panel.isVisible)
        XCTAssertTrue(window.firstResponder === previous.currentEditor())
    }

    @MainActor func testSwitchingWindowsFromTriggerClosesPopup() async throws {
        let (window, button, _, panel, _, _) = try await fixture()
        defer { button.closePicker(); window.close() }
        try key(panel, code: 48, text: "\t", modifiers: .shift)
        try await settle()
        XCTAssertTrue(panel.isVisible)
        XCTAssertTrue(window.firstResponder === button)
        let other = NSWindow(contentRect: NSRect(x: 700, y: 160, width: 200, height: 180), styleMask: [.titled], backing: .buffered, defer: false)
        other.isReleasedWhenClosed = false; defer { other.close() }
        other.makeKeyAndOrderFront(nil)
        try await settle()
        XCTAssertTrue(other.isKeyWindow)
        XCTAssertFalse(panel.isVisible)
    }
}
