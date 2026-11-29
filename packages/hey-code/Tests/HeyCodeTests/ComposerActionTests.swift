import AppKit
import XCTest
@testable import HeyCode

final class ComposerActionTests: XCTestCase {
    @MainActor func testModifiersUpdateActionAndClicksUseTheDisplayedDelivery() async throws {
        _ = NSApplication.shared
        NSApp.accessibilitySetValue(true, forAttribute: .init(rawValue: "AXEnhancedUserInterface"))
        defer { NSApp.accessibilitySetValue(false, forAttribute: .init(rawValue: "AXEnhancedUserInterface")) }
        let store = try await HistoryStore(path: ":memory:")
        try await store.write(["projects": [["id": "p", "title": "Project"]], "threads": [
            ["id": "codex", "projectId": "p", "title": "Codex", "provider": "codex", "status": "running"],
            ["id": "claude", "projectId": "p", "title": "Claude", "provider": "claude", "status": "running"],
            ["id": "idle", "projectId": "p", "title": "Idle", "provider": "codex"],
        ]])
        let navigation = NavigationModel(store: store), conversation = ConversationModel(store: store)
        var deliveries: [String] = []
        conversation.actions.send = { _, _, mode in deliveries.append(mode) }
        conversation.actions.stop = { _ in }
        await navigation.refresh(); await conversation.open("codex"); conversation.draft = "Continue"
        let window = HeyCodeWindow(navigation: navigation, conversation: conversation)
        window.makeKeyAndOrderFront(nil); defer { window.close() }
        func settle() async throws { try await Task.sleep(for: .milliseconds(80)); window.contentView?.layoutSubtreeIfNeeded(); window.displayIfNeeded() }
        func attribute(_ object: NSObject, _ name: String) -> Any? {
            // SwiftUI exposes these public getters without adopting the full AppKit protocol.
            let selector = NSSelectorFromString(name)
            return object.responds(to: selector) ? object.perform(selector)?.takeUnretainedValue() : nil
        }
        func primary() throws -> NSObject {
            func find(_ value: Any) -> NSObject? {
                guard let element = value as? NSObject else { return nil }
                let identifier = attribute(element, "accessibilityIdentifier") as? String
                let children = attribute(element, "accessibilityChildren") as? [Any] ?? []
                if identifier == "composer-primary-action" { return element }
                return children.lazy.compactMap(find).first
            }
            return try XCTUnwrap(find(window))
        }
        func label() throws -> String? { attribute(try primary(), "accessibilityLabel") as? String }
        func flags(_ modifiers: NSEvent.ModifierFlags) async throws {
            let event = try XCTUnwrap(NSEvent.keyEvent(with: .flagsChanged, location: .zero, modifierFlags: modifiers, timestamp: 0, windowNumber: window.windowNumber, context: nil, characters: "", charactersIgnoringModifiers: "", isARepeat: false, keyCode: 55))
            NSApp.sendEvent(event); try await settle()
        }
        func click(_ modifiers: NSEvent.ModifierFlags) async throws {
            let frame = try XCTUnwrap(primary() as? NSAccessibilityElementProtocol).accessibilityFrame()
            let point = window.convertPoint(fromScreen: NSPoint(x: frame.midX, y: frame.midY))
            func event(_ type: NSEvent.EventType) throws -> NSEvent {
                try XCTUnwrap(NSEvent.mouseEvent(with: type, location: point, modifierFlags: modifiers, timestamp: 0, windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1))
            }
            NSApp.postEvent(try event(.leftMouseUp), atStart: true)
            NSApp.sendEvent(try event(.leftMouseDown))
            if let up = NSApp.nextEvent(matching: .leftMouseUp, until: Date(), inMode: .default, dequeue: true) { NSApp.sendEvent(up) }
            try await settle()
        }
        try await settle()
        XCTAssertEqual(try label(), "Steer message")
        // The first accessibility query materializes SwiftUI's native descendants.
        try await settle()
        func descendants(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap(descendants) }
        let editor = try XCTUnwrap(descendants(try XCTUnwrap(window.contentView)).compactMap { $0 as? NSTextView }.first { $0.accessibilityIdentifier() == "message-composer" })
        XCTAssertTrue(window.makeFirstResponder(editor)); editor.setSelectedRange(NSRange(location: 2, length: 3))
        for modifier in [NSEvent.ModifierFlags.command, .control] {
            try await flags(modifier)
            XCTAssertEqual(try label(), "Queue message", "Modifier \(modifier.rawValue)")
            XCTAssertEqual(conversation.draft, "Continue")
            XCTAssertEqual(editor.selectedRange(), NSRange(location: 2, length: 3))
            try await flags([])
            XCTAssertEqual(try label(), "Steer message")
        }
        try await flags(.command); try await click(.command)
        XCTAssertEqual(deliveries, ["queue"]); XCTAssertEqual(conversation.delivery, "steer")
        XCTAssertTrue(window.firstResponder === editor, "Clicking send keeps the input ready for the next message")
        XCTAssertEqual(try label(), "Stop generation", "Modifiers must not turn an empty input into a send")
        conversation.draft = "Continue"; try await flags(.control); try await click(.control)
        XCTAssertEqual(deliveries, ["queue", "queue"])
        try await flags([]); conversation.draft = "Continue"; try await settle(); try await click([])
        XCTAssertEqual(deliveries, ["queue", "queue", "steer"])
        conversation.delivery = "queue"; conversation.draft = "Continue"; try await settle()
        XCTAssertEqual(try label(), "Queue message")
        try await flags(.command)
        XCTAssertEqual(try label(), "Steer message")
        try await click(.command); XCTAssertEqual(deliveries.last, "steer"); XCTAssertEqual(conversation.delivery, "queue")
        conversation.draft = "Continue"; try await settle()
        let other = NSWindow(contentRect: .zero, styleMask: [.titled], backing: .buffered, defer: false)
        other.isReleasedWhenClosed = false; other.makeKeyAndOrderFront(nil)
        // XCTest dispatches events directly without running NSApplication's focus loop.
        NotificationCenter.default.post(name: NSWindow.didResignKeyNotification, object: window)
        try await settle()
        XCTAssertEqual(try label(), "Queue message", "Losing focus clears modifier feedback")
        let otherFlags = try XCTUnwrap(NSEvent.keyEvent(with: .flagsChanged, location: .zero, modifierFlags: .command, timestamp: 0, windowNumber: other.windowNumber, context: nil, characters: "", charactersIgnoringModifiers: "", isARepeat: false, keyCode: 55))
        NSApp.sendEvent(otherFlags); try await settle()
        XCTAssertEqual(try label(), "Queue message", "Another window's modifiers must not change this composer")
        other.close(); window.makeKeyAndOrderFront(nil); try await settle()
        await conversation.open("claude"); conversation.draft = "Continue"; try await flags(.command)
        XCTAssertEqual(conversation.delivery, "queue", "Opening another provider preserves the host's follow-up preference")
        XCTAssertEqual(try label(), "Queue message")
        try await click(.command); XCTAssertEqual(deliveries.last, "queue")
        await conversation.open("idle"); conversation.draft = "Continue"; try await flags(.command)
        XCTAssertEqual(try label(), "Send message")
        try await click(.command); XCTAssertEqual(deliveries.last, "send")
        await conversation.open("codex"); conversation.draft = "Continue"; try await flags([])
        XCTAssertEqual(conversation.delivery, "queue")
        XCTAssertEqual(try label(), "Queue message")
    }
}
