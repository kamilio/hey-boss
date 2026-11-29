import AppKit
import XCTest
@testable import HeyCode

final class ProjectPopoverTests: XCTestCase {
    @MainActor func testWorkspaceProjectPopoverDismissalSelectionAndFocus() async throws {
        _ = NSApplication.shared
        NSApp.accessibilitySetValue(true, forAttribute: .init(rawValue: "AXEnhancedUserInterface"))
        defer { NSApp.accessibilitySetValue(false, forAttribute: .init(rawValue: "AXEnhancedUserInterface")) }
        let store = try await HistoryStore(path: ":memory:")
        try await store.write(["projects": [["id": "a", "title": "Alpha"], ["id": "b", "title": "Beta"]], "threads": [
            ["id": "ta", "projectId": "a", "title": "Alpha chat", "provider": "codex"],
            ["id": "tb", "projectId": "b", "title": "Beta chat", "provider": "claude"],
        ]])
        let navigation = NavigationModel(store: store), conversation = ConversationModel(store: store)
        conversation.actions.send = { _, _, _ in }
        await navigation.refresh(); await conversation.open("ta"); navigation.selectedThreadID = "ta"
        navigation.search = "Alpha"; await navigation.searchThreads()
        conversation.draft = "Keep this draft."
        let window = HeyCodeWindow(navigation: navigation, conversation: conversation)
        window.makeKeyAndOrderFront(nil); defer { window.close() }
        func descendants(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap(descendants) }
        func settle() async throws { try await Task.sleep(for: .milliseconds(180)); window.contentView?.layoutSubtreeIfNeeded() }
        func attribute(_ object: NSObject, _ name: String) -> Any? {
            let selector = NSSelectorFromString(name)
            return object.responds(to: selector) ? object.perform(selector)?.takeUnretainedValue() : nil
        }
        func trigger() throws -> NSObject {
            func find(_ value: Any) -> NSObject? {
                guard let element = value as? NSObject else { return nil }
                if attribute(element, "accessibilityIdentifier") as? String == "project-selector-trigger" { return element }
                return (attribute(element, "accessibilityChildren") as? [Any] ?? []).lazy.compactMap(find).first
            }
            return try XCTUnwrap(find(window))
        }
        func popup(_ stage: String) throws -> NSWindow {
            try XCTUnwrap(NSApp.windows.first { candidate in
                candidate !== window && candidate.isVisible && candidate.contentView.map { descendants($0).compactMap { $0 as? NSTextField }.contains { $0.placeholderString == "Search projects…" } } == true
            }, stage)
        }
        func key(_ target: NSWindow, _ characters: String, code: UInt16) throws {
            target.sendEvent(try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: target.windowNumber, context: nil, characters: characters, charactersIgnoringModifiers: characters, isARepeat: false, keyCode: code)))
        }
        func click(_ point: NSPoint, in target: NSWindow) throws {
            func event(_ type: NSEvent.EventType) throws -> NSEvent {
                try XCTUnwrap(NSEvent.mouseEvent(with: type, location: point, modifierFlags: [], timestamp: 0, windowNumber: target.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1))
            }
            NSApp.postEvent(try event(.leftMouseUp), atStart: true); NSApp.sendEvent(try event(.leftMouseDown))
            if let up = NSApp.nextEvent(matching: .leftMouseUp, until: Date(), inMode: .default, dequeue: true) { NSApp.sendEvent(up) }
        }
        try await settle()
        let button = try XCTUnwrap(trigger() as? NSAccessibilityElementProtocol)
        try await settle()
        let rect = button.accessibilityFrame()
        try click(window.convertPoint(fromScreen: NSPoint(x: rect.midX, y: rect.midY)), in: window)
        try await settle()
        let first = try popup("first")
        XCTAssertTrue(first.firstResponder is NSTextView)
        XCTAssertEqual(first.frame.width, 288, accuracy: 1)
        XCTAssertEqual(first.frame.height, 147, accuracy: 1)
        XCTAssertEqual(first.frame.minX, rect.minX, accuracy: 1)
        XCTAssertEqual(rect.minY - first.frame.maxY, 4, accuracy: 1)
        window.appearance = NSAppearance(named: .aqua); try await settle()
        XCTAssertEqual(first.effectiveAppearance.bestMatch(from: [.aqua, .darkAqua]), .aqua)
        window.appearance = NSAppearance(named: .darkAqua); try await settle()
        XCTAssertEqual(first.effectiveAppearance.bestMatch(from: [.aqua, .darkAqua]), .darkAqua)
        let surface = try XCTUnwrap(first.contentView?.superview)
        let bitmap = try XCTUnwrap(surface.bitmapImageRepForCachingDisplay(in: surface.bounds))
        surface.cacheDisplay(in: surface.bounds, to: bitmap)
        XCTAssertEqual(try XCTUnwrap(bitmap.colorAt(x: 0, y: 0)).alphaComponent, 0, accuracy: 0.01)
        let originalFrame = window.frame
        window.setFrameOrigin(NSPoint(x: originalFrame.minX + 12, y: originalFrame.minY)); try await settle()
        XCTAssertEqual(first.frame.minX, rect.minX + 12, accuracy: 1, "The popover follows its parent window")
        let screen = try XCTUnwrap(first.screen).visibleFrame
        window.setFrameOrigin(NSPoint(x: screen.maxX - 260, y: screen.minY - window.frame.height + 100)); try await settle()
        let edgeRect = try XCTUnwrap(trigger() as? NSAccessibilityElementProtocol).accessibilityFrame()
        XCTAssertEqual(first.frame.minY - edgeRect.maxY, 4, accuracy: 1, "The popover flips above a trigger near the screen bottom")
        XCTAssertLessThanOrEqual(first.frame.maxX, screen.maxX - 8)
        XCTAssertGreaterThanOrEqual(first.frame.minY, screen.minY + 8)
        window.setFrameOrigin(NSPoint(x: originalFrame.minX + 12, y: originalFrame.minY)); try await settle()
        try key(first, "\u{1b}", code: 53); try await settle()
        XCTAssertFalse(first.isVisible, "Escape closes the actual workspace popover")
        XCTAssertEqual(conversation.draft, "Keep this draft.")
        try key(window, " ", code: 49); try await settle()
        let second = try popup("second")
        first.resignKey(); try await settle()
        XCTAssertTrue(second.isVisible, "An old panel's deferred dismissal must not close a newer one")
        let search = try XCTUnwrap(second.firstResponder as? NSTextView)
        search.insertText("Beta", replacementRange: NSRange(location: NSNotFound, length: 0)); try await settle()
        XCTAssertEqual(second.frame.height, 83, accuracy: 1, "The real panel shrinks to its filtered contents")
        try key(second, "\r", code: 36); try await settle()
        XCTAssertFalse(second.isVisible)
        XCTAssertEqual(navigation.selectedProject?.id, "b")
        XCTAssertEqual(navigation.search, "Alpha", "Project selection preserves the thread-search query")
        XCTAssertEqual(conversation.thread?.id, "ta"); XCTAssertEqual(conversation.draft, "Keep this draft.")
        try key(window, "\r", code: 36); try await settle()
        let third = try popup("third")
        try key(third, "\u{1b}", code: 53); try await settle()
        XCTAssertFalse(third.isVisible)
        XCTAssertEqual(conversation.draft, "Keep this draft.")
        try key(window, "\u{f701}", code: 125); try await settle()
        let fourth = try popup("fourth")
        let editor = try XCTUnwrap(descendants(try XCTUnwrap(window.contentView)).compactMap { $0 as? NSTextView }.first { $0.accessibilityIdentifier() == "message-composer" })
        try click(editor.convert(NSPoint(x: 20, y: 10), to: nil), in: window); try await settle()
        XCTAssertFalse(fourth.isVisible, "Clicking outside dismisses the popover")
        XCTAssertTrue(window.firstResponder === editor, "Mouse dismissal must keep focus on the clicked input")
        try key(window, "X", code: 7); try await settle()
        XCTAssertTrue(conversation.draft.contains("X"))
        let nextRect = try XCTUnwrap(trigger() as? NSAccessibilityElementProtocol).accessibilityFrame()
        try click(window.convertPoint(fromScreen: NSPoint(x: nextRect.midX, y: nextRect.midY)), in: window); try await settle()
        let fifth = try popup("pointer reopen after typing")
        let composition = try XCTUnwrap(fifth.firstResponder as? NSTextView)
        XCTAssertTrue(composition.string.isEmpty, "Search starts fresh on each opening")
        composition.setMarkedText("候", selectedRange: NSRange(location: 1, length: 0), replacementRange: NSRange(location: NSNotFound, length: 0))
        try key(fifth, "\u{1b}", code: 53); try await settle()
        XCTAssertTrue(fifth.isVisible, "Cancelling an input-method candidate must not dismiss the picker")
        composition.unmarkText()
        let commandK = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: .command, timestamp: 0, windowNumber: fifth.windowNumber, context: nil, characters: "k", charactersIgnoringModifiers: "k", isARepeat: false, keyCode: 40))
        XCTAssertTrue(fifth.performKeyEquivalent(with: commandK)); try await settle()
        XCTAssertFalse(fifth.isVisible)
        let palette = try XCTUnwrap(window.attachedSheet, "Cmd+K remains available from the project popover")
        try key(palette, "\u{1b}", code: 53); try await settle()
    }
}
