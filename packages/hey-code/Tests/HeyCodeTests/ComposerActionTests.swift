import AppKit
import XCTest
@testable import HeyCode

final class ComposerActionTests: XCTestCase {
    @MainActor private func attribute(_ object: NSObject, _ name: String) -> Any? {
        // SwiftUI exposes these public getters without adopting the full AppKit protocol.
        let selector = NSSelectorFromString(name)
        return object.responds(to: selector) ? object.perform(selector)?.takeUnretainedValue() : nil
    }
    @MainActor private func control(_ identifier: String, in window: NSWindow) -> NSObject? {
        func find(_ value: Any) -> NSObject? {
            guard let element = value as? NSObject else { return nil }
            if attribute(element, "accessibilityIdentifier") as? String == identifier { return element }
            return (attribute(element, "accessibilityChildren") as? [Any] ?? []).lazy.compactMap(find).first
        }
        return find(window)
    }
    @MainActor private func click(_ button: NSObject, in window: NSWindow, modifiers: NSEvent.ModifierFlags = []) throws {
        let frame = try XCTUnwrap(button as? NSAccessibilityElementProtocol).accessibilityFrame()
        let point = window.convertPoint(fromScreen: NSPoint(x: frame.midX, y: frame.midY))
        func event(_ type: NSEvent.EventType) throws -> NSEvent {
            try XCTUnwrap(NSEvent.mouseEvent(with: type, location: point, modifierFlags: modifiers, timestamp: 0, windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1))
        }
        NSApp.postEvent(try event(.leftMouseUp), atStart: true)
        NSApp.sendEvent(try event(.leftMouseDown))
        if let up = NSApp.nextEvent(matching: .leftMouseUp, until: Date(), inMode: .default, dequeue: true) { NSApp.sendEvent(up) }
    }

    @MainActor func testCommandReturnOnlySendsFromTheFocusedComposer() async throws {
        _ = NSApplication.shared
        let store = try await HistoryStore(path: ":memory:")
        try await store.write(["projects": [["id": "p", "title": "Project"]], "threads": [["id": "t", "projectId": "p", "title": "Chat", "provider": "codex", "model": "first"]]])
        let navigation = NavigationModel(store: store), conversation = ConversationModel(store: store)
        conversation.models = [ChatModel(id: "first", provider: "codex", title: "First model", efforts: [])]
        conversation.actions.configureModel = { _, _, _ in }
        var sent: [String] = []
        conversation.actions.send = { _, text, _ in sent.append(text) }
        await navigation.refresh(); await conversation.open("t")
        conversation.draft = "Keep this unfinished reply"
        let window = HeyCodeWindow(navigation: navigation, conversation: conversation)
        window.makeKeyAndOrderFront(nil); defer { window.close() }
        func settle() async throws { try await Task.sleep(for: .milliseconds(160)); window.contentView?.layoutSubtreeIfNeeded(); window.displayIfNeeded() }
        func descendants(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap(descendants) }
        func key(_ target: NSWindow, _ characters: String, code: UInt16, modifiers: NSEvent.ModifierFlags = .command) throws -> NSEvent {
            try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: modifiers, timestamp: 0, windowNumber: target.windowNumber, context: nil, characters: characters, charactersIgnoringModifiers: characters.lowercased(), isARepeat: false, keyCode: code))
        }
        try await settle()
        let content = try XCTUnwrap(window.contentView)
        let editor = try XCTUnwrap(descendants(content).compactMap { $0 as? NSTextView }.first { $0.accessibilityIdentifier() == "message-composer" })
        let sidebarSearch = try XCTUnwrap(descendants(content).compactMap { $0 as? NSTextField }.first { $0.accessibilityIdentifier() == "sidebar-search" })
        XCTAssertTrue(window.makeFirstResponder(sidebarSearch)); try await settle()
        XCTAssertTrue(window.firstResponder === sidebarSearch.currentEditor())
        _ = window.performKeyEquivalent(with: try key(window, "\r", code: 36))
        try await settle()
        XCTAssertTrue(sent.isEmpty, "Cmd+Return in sidebar search must not submit the background composer")
        XCTAssertEqual(conversation.draft, "Keep this unfinished reply")

        sent.removeAll(); conversation.draft = "Keep this unfinished reply"
        XCTAssertTrue(window.makeFirstResponder(editor)); try await settle()
        XCTAssertTrue(window.performKeyEquivalent(with: try key(window, "M", code: 46, modifiers: [.command, .shift])))
        try await settle()
        let picker = try XCTUnwrap(window.childWindows?.first { $0 is ModelPopover.Panel })
        let pickerSearch = try XCTUnwrap(descendants(try XCTUnwrap(picker.contentView)).compactMap { $0 as? NSTextField }.first { $0.accessibilityIdentifier() == "model-picker-search" })
        XCTAssertTrue(picker.makeFirstResponder(pickerSearch)); try await settle()
        XCTAssertTrue(picker.firstResponder === pickerSearch.currentEditor())
        XCTAssertTrue(window.firstResponder === editor, "The parent retains its composer responder while the picker has keyboard focus")
        _ = picker.performKeyEquivalent(with: try key(picker, "\r", code: 36))
        try await settle()
        XCTAssertTrue(sent.isEmpty, "A child picker must not forward Cmd+Return into its parent's draft")
        XCTAssertEqual(conversation.draft, "Keep this unfinished reply")

        picker.cancelOperation(nil); try await settle()
        sent.removeAll(); conversation.draft = "Send this reply"
        window.makeKeyAndOrderFront(nil)
        XCTAssertTrue(window.makeFirstResponder(editor)); try await settle()
        XCTAssertTrue(window.performKeyEquivalent(with: try key(window, "\r", code: 36)))
        try await settle()
        XCTAssertEqual(sent, ["Send this reply"], "Cmd+Return must still submit when the composer itself has focus")
        XCTAssertTrue(conversation.draft.isEmpty)
    }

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
        func primary() throws -> NSObject { try XCTUnwrap(control("composer-primary-action", in: window)) }
        func label() throws -> String? { attribute(try primary(), "accessibilityLabel") as? String }
        func flags(_ modifiers: NSEvent.ModifierFlags) async throws {
            let event = try XCTUnwrap(NSEvent.keyEvent(with: .flagsChanged, location: .zero, modifierFlags: modifiers, timestamp: 0, windowNumber: window.windowNumber, context: nil, characters: "", charactersIgnoringModifiers: "", isARepeat: false, keyCode: 55))
            NSApp.sendEvent(event); try await settle()
        }
        func click(_ modifiers: NSEvent.ModifierFlags) async throws {
            try self.click(try primary(), in: window, modifiers: modifiers)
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
    @MainActor func testPendingStopStaysRightOfSendAndCompletionGuardsMouseOnly() async throws {
        _ = NSApplication.shared
        NSApp.accessibilitySetValue(true, forAttribute: .init(rawValue: "AXEnhancedUserInterface"))
        defer { NSApp.accessibilitySetValue(false, forAttribute: .init(rawValue: "AXEnhancedUserInterface")) }
        let store = try await HistoryStore(path: ":memory:")
        let effort = "Extended reasoning budget"
        try await store.write(["projects": [["id": "p", "title": "Project"]], "threads": [["id": "t", "projectId": "p", "title": "Running", "provider": "codex", "status": "running", "model": "long", "effort": effort]]])
        let navigation = NavigationModel(store: store), conversation = ConversationModel(store: store)
        conversation.models = [ChatModel(id: "long", provider: "codex", title: "Workspace inference / GPT-6 Astra / Long model alias", efforts: [effort])]
        conversation.actions.configureModel = { _, _, _ in }
        var finish: CheckedContinuation<Void, Never>?, stopCount = 0, sent: [String] = []
        defer { finish?.resume() }
        conversation.actions.stop = { _ in stopCount += 1; await withCheckedContinuation { finish = $0 } }
        conversation.actions.send = { _, text, _ in sent.append(text) }
        await navigation.refresh(); await conversation.open("t")
        let window = HeyCodeWindow(navigation: navigation, conversation: conversation)
        window.setContentSize(NSSize(width: 800, height: 550))
        window.makeKeyAndOrderFront(nil); defer { window.close() }
        func settle() async throws { try await Task.sleep(for: .milliseconds(80)); window.contentView?.layoutSubtreeIfNeeded(); window.displayIfNeeded() }
        func primary() throws -> NSObject { try XCTUnwrap(control("composer-primary-action", in: window)) }
        try await settle()
        XCTAssertEqual(attribute(try primary(), "accessibilityLabel") as? String, "Stop generation")
        try await settle(); try click(try primary(), in: window); try await settle()
        XCTAssertEqual(stopCount, 1); XCTAssertEqual(conversation.stopPhase, .pending)
        XCTAssertEqual(attribute(try primary(), "accessibilityLabel") as? String, "Stopping")
        conversation.draft = "Next instruction"; try await settle()
        let stop = try XCTUnwrap(control("composer-stop-action", in: window))
        XCTAssertEqual(attribute(stop, "accessibilityLabel") as? String, "Stopping")
        XCTAssertEqual(attribute(try primary(), "accessibilityLabel") as? String, "Steer message")
        let stopFrame = try XCTUnwrap(stop as? NSAccessibilityElementProtocol).accessibilityFrame()
        let sendFrame = try XCTUnwrap(primary() as? NSAccessibilityElementProtocol).accessibilityFrame()
        XCTAssertEqual(stopFrame.width, 32, accuracy: 1); XCTAssertEqual(sendFrame.width, 32, accuracy: 1)
        XCTAssertEqual(stopFrame.minX - sendFrame.maxX, 8, accuracy: 1)
        let modelFrame = try XCTUnwrap(control("model-picker-trigger", in: window) as? NSAccessibilityElementProtocol).accessibilityFrame()
        let surfaceFrame = try XCTUnwrap(control("message-composer-surface", in: window) as? NSAccessibilityElementProtocol).accessibilityFrame()
        XCTAssertLessThanOrEqual(modelFrame.width, 364)
        XCTAssertGreaterThanOrEqual(modelFrame.minX, surfaceFrame.minX + 7, "Long names must fit inside the narrow composer with both actions visible")
        XCTAssertEqual(sendFrame.minX - modelFrame.maxX, 8, accuracy: 1)
        try click(stop, in: window); try await settle(); XCTAssertEqual(stopCount, 1)
        let acknowledgement = try XCTUnwrap(finish); finish = nil; acknowledgement.resume()
        try await settle()
        XCTAssertEqual(conversation.stopPhase, .pending, "An RPC acknowledgement is not confirmation that execution stopped")
        XCTAssertNotNil(control("composer-stop-action", in: window))
        try await store.write(["threads": [["id": "t", "projectId": "p", "title": "Running", "provider": "codex", "status": "interrupted"]]])
        await conversation.refreshLatest(); try await settle()
        XCTAssertEqual(conversation.stopPhase, .landed)
        XCTAssertNil(control("composer-stop-action", in: window))
        try click(try primary(), in: window); try await settle()
        XCTAssertTrue(sent.isEmpty, "A click on the former Stop position must not submit the draft")
        XCTAssertEqual(conversation.draft, "Next instruction")
        func descendants(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap(descendants) }
        let editor = try XCTUnwrap(descendants(try XCTUnwrap(window.contentView)).compactMap { $0 as? NSTextView }.first { $0.accessibilityIdentifier() == "message-composer" })
        XCTAssertTrue(window.makeFirstResponder(editor))
        let enter = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: window.windowNumber, context: nil, characters: "\r", charactersIgnoringModifiers: "\r", isARepeat: false, keyCode: 36))
        window.sendEvent(enter); try await settle()
        XCTAssertEqual(sent, ["Next instruction"], "The short mouse guard must not delay intentional keyboard submission")
        conversation.draft = "Later message"
        try await Task.sleep(for: .milliseconds(550)); try await settle()
        try click(try primary(), in: window); try await settle()
        XCTAssertEqual(sent, ["Next instruction", "Later message"])
    }
}
