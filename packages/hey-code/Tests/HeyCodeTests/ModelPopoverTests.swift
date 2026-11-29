import AppKit
import SwiftUI
import XCTest
@testable import HeyCode

final class ModelPopoverTests: XCTestCase {
    @MainActor func testEffortFocusRevealsAnUnchangedOffscreenSelection() async throws {
        _ = NSApplication.shared
        let store = try await HistoryStore(path: ":memory:")
        let efforts = (0..<12).map { "level \($0)" }
        try await store.write(["projects": [["id": "p", "title": "Project"]], "threads": [["id": "t", "projectId": "p", "title": "Chat", "provider": "codex", "model": "m", "effort": efforts.last!]]])
        let navigation = NavigationModel(store: store), conversation = ConversationModel(store: store)
        conversation.models = [ChatModel(id: "m", provider: "codex", title: "Model", efforts: efforts)]
        conversation.actions.send = { _, _, _ in }
        var configurations = 0
        conversation.actions.configureModel = { _, _, _ in configurations += 1 }
        await navigation.refresh(); await conversation.open("t"); conversation.draft = "Keep this draft."
        let window = HeyCodeWindow(navigation: navigation, conversation: conversation)
        window.makeKeyAndOrderFront(nil); defer { window.close() }
        func descendants(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap(descendants) }
        func shortcut(_ target: NSWindow, _ character: String, code: UInt16) async throws {
            let event = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [.command, .shift], timestamp: 0, windowNumber: target.windowNumber, context: nil, characters: character, charactersIgnoringModifiers: character.lowercased(), isARepeat: false, keyCode: code))
            XCTAssertTrue(target.performKeyEquivalent(with: event))
            try await Task.sleep(for: .milliseconds(160))
            target.contentView?.layoutSubtreeIfNeeded(); target.displayIfNeeded()
        }
        try await Task.sleep(for: .milliseconds(160))
        try await shortcut(window, "M", code: 46)
        let popup = try XCTUnwrap(window.childWindows?.compactMap { $0 as? ModelPopover.Panel }.first { $0.isVisible })
        let search = try XCTUnwrap(popup.firstResponder as? NSTextView)
        func effortScroll(_ popup: NSWindow) throws -> NSScrollView {
            let content = try XCTUnwrap(popup.contentView)
            return try XCTUnwrap(descendants(content).compactMap { $0 as? NSScrollView }.max { $0.convert($0.bounds, to: content).minX < $1.convert($1.bounds, to: content).minX })
        }
        func assertSelectedVisible(_ scroll: NSScrollView) throws {
            XCTAssertGreaterThanOrEqual(scroll.documentVisibleRect.maxY, try XCTUnwrap(scroll.documentView).bounds.maxY - 6, "Focusing effort must reveal the entire selected last row even when its index has not changed")
        }
        let scroll = try effortScroll(popup)
        XCTAssertGreaterThan(try XCTUnwrap(scroll.documentView).bounds.height, scroll.contentView.bounds.height + 100)
        for fromSearch in [true, false, true] {
            if fromSearch { XCTAssertTrue(popup.makeFirstResponder(search)) }
            try await Task.sleep(for: .milliseconds(50))
            scroll.contentView.scroll(to: .zero); scroll.reflectScrolledClipView(scroll.contentView)
            XCTAssertEqual(scroll.documentVisibleRect.minY, 0, accuracy: 1)
            try await shortcut(popup, "E", code: 14)
            XCTAssertFalse(popup.firstResponder === search)
            try assertSelectedVisible(scroll)
            XCTAssertEqual(conversation.thread?.effort, efforts.last)
            XCTAssertEqual(configurations, 0, "Moving focus must not apply model settings")
            XCTAssertEqual(conversation.draft, "Keep this draft.")
        }
        popup.cancelOperation(nil)
        try await Task.sleep(for: .milliseconds(160))
        try await shortcut(window, "E", code: 14)
        let reopened = try XCTUnwrap(window.childWindows?.compactMap { $0 as? ModelPopover.Panel }.first { $0.isVisible })
        XCTAssertFalse(reopened.firstResponder is NSTextView, "Opening directly into effort must keep focus there")
        try assertSelectedVisible(effortScroll(reopened))
    }

    @MainActor func testEdgeNavigationKeepsSearchFocusWhenModelConfigurationFinishes() async throws {
        _ = NSApplication.shared
        let store = try await HistoryStore(path: ":memory:")
        try await store.write(["projects": [["id": "p", "title": "Project"]], "threads": [["id": "t", "projectId": "p", "title": "Chat", "provider": "codex", "model": "m0", "effort": "low"]]])
        let conversation = ConversationModel(store: store)
        conversation.models = (0..<3).map { ChatModel(id: "m\($0)", provider: "codex", title: "Model \($0)", efforts: ["low", "high"]) }
        var release: CheckedContinuation<Void, Never>?
        defer { release?.resume() }
        conversation.actions.configureModel = { id, model, effort in
            await withCheckedContinuation { release = $0 }
            try await store.write(["threads": [["id": id, "projectId": "p", "title": "Chat", "provider": "codex", "model": model, "effort": effort as Any? ?? NSNull()]]])
        }
        await conversation.open("t")
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 554, height: 348), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = NSHostingView(rootView: ModelOptionsPicker(model: conversation, effortFocusRequest: 0))
        window.makeKeyAndOrderFront(nil); defer { window.close() }
        func key(_ characters: String, code: UInt16) async throws {
            window.sendEvent(try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: window.windowNumber, context: nil, characters: characters, charactersIgnoringModifiers: characters, isARepeat: false, keyCode: code)))
            try await Task.sleep(for: .milliseconds(100))
        }
        try await Task.sleep(for: .milliseconds(150))
        func descendants(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap(descendants) }
        let field = try XCTUnwrap(descendants(try XCTUnwrap(window.contentView)).compactMap { $0 as? NSTextField }.first { $0.accessibilityIdentifier() == "model-picker-search" })
        XCTAssertTrue(window.makeFirstResponder(field))
        try await Task.sleep(for: .milliseconds(50))
        let editor = try XCTUnwrap(window.firstResponder as? NSTextView)
        try await key("\u{f701}", code: 125); try await key("\r", code: 36)
        XCTAssertTrue(conversation.configuringModel)
        XCTAssertNotNil(release)
        try await key("\u{f72b}", code: 119)
        release?.resume(); release = nil
        for _ in 0..<40 where conversation.configuringModel { try await Task.sleep(for: .milliseconds(25)) }
        try await Task.sleep(for: .milliseconds(150))
        XCTAssertFalse(conversation.configuringModel)
        XCTAssertEqual(conversation.thread?.model, "m1")
        XCTAssertTrue(window.firstResponder === editor, "Browsing another model must prevent a late configuration reply from moving focus to effort choices")
        XCTAssertEqual(editor.string, "")
    }

    @MainActor func testAnchoringDismissalCompositionAndParentShortcuts() async throws {
        _ = NSApplication.shared
        NSApp.accessibilitySetValue(true, forAttribute: .init(rawValue: "AXEnhancedUserInterface"))
        defer { NSApp.accessibilitySetValue(false, forAttribute: .init(rawValue: "AXEnhancedUserInterface")) }
        let store = try await HistoryStore(path: ":memory:")
        try await store.write(["projects": [["id": "p", "title": "Project"]], "threads": [["id": "t", "projectId": "p", "title": "Chat", "provider": "codex", "model": "first", "effort": "low"]]])
        let navigation = NavigationModel(store: store), conversation = ConversationModel(store: store)
        conversation.models = [ChatModel(id: "first", provider: "codex", title: "First model", efforts: ["low", "high"])]
        conversation.actions.send = { _, _, _ in }
        var configurations = 0
        conversation.actions.configureModel = { _, _, _ in configurations += 1 }
        await navigation.refresh(); await conversation.open("t"); conversation.draft = "Keep this draft."
        let window = HeyCodeWindow(navigation: navigation, conversation: conversation)
        window.makeKeyAndOrderFront(nil); defer { window.close() }
        func descendants(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap(descendants) }
        func settle() async throws {
            try await Task.sleep(for: .milliseconds(160))
            window.contentView?.layoutSubtreeIfNeeded(); window.displayIfNeeded()
        }
        func attribute(_ object: NSObject, _ name: String) -> Any? {
            let selector = NSSelectorFromString(name)
            return object.responds(to: selector) ? object.perform(selector)?.takeUnretainedValue() : nil
        }
        func triggerFrame() throws -> NSRect {
            func find(_ value: Any) -> NSObject? {
                guard let element = value as? NSObject else { return nil }
                if attribute(element, "accessibilityIdentifier") as? String == "model-picker-trigger" { return element }
                return (attribute(element, "accessibilityChildren") as? [Any] ?? []).lazy.compactMap(find).first
            }
            return try XCTUnwrap(find(window) as? NSAccessibilityElementProtocol).accessibilityFrame()
        }
        func key(_ target: NSWindow, _ characters: String, code: UInt16, modifiers: NSEvent.ModifierFlags = []) throws {
            let event = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: modifiers, timestamp: 0, windowNumber: target.windowNumber, context: nil, characters: characters, charactersIgnoringModifiers: characters.lowercased(), isARepeat: false, keyCode: code))
            if modifiers.contains(.command) { XCTAssertTrue(target.performKeyEquivalent(with: event)) }
            else { target.sendEvent(event) }
        }
        func open() async throws -> ModelPopover.Panel {
            try key(window, "M", code: 46, modifiers: [.command, .shift]); try await settle()
            return try XCTUnwrap(window.childWindows?.compactMap { $0 as? ModelPopover.Panel }.first { $0.isVisible })
        }
        try await settle()
        let editor = try XCTUnwrap(descendants(try XCTUnwrap(window.contentView)).compactMap { $0 as? NSTextView }.first { $0.accessibilityIdentifier() == "message-composer" })
        XCTAssertTrue(window.makeFirstResponder(editor)); editor.setSelectedRange(NSRange(location: 5, length: 4))
        let first = try await open(), originalFrame = window.frame
        let trigger = try triggerFrame()
        XCTAssertEqual(first.frame.width, 554, accuracy: 1); XCTAssertEqual(first.frame.height, 348, accuracy: 1)
        XCTAssertEqual(first.frame.maxX, trigger.maxX, accuracy: 1)
        XCTAssertEqual(first.frame.minY - trigger.maxY, 4, accuracy: 1)
        XCTAssertFalse(first.isOpaque); XCTAssertEqual(first.contentView?.layer?.cornerRadius, 8)
        let search = try XCTUnwrap(first.firstResponder as? NSTextView)
        search.insertText("Fir", replacementRange: NSRange(location: NSNotFound, length: 0)); try await settle()
        let nextThread = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [.command, .shift], timestamp: 0,
            windowNumber: first.windowNumber, context: nil, characters: "}", charactersIgnoringModifiers: "}", isARepeat: false, keyCode: 30))
        XCTAssertTrue(nextThread.window === first)
        XCTAssertFalse(first.performKeyEquivalent(with: nextThread), "A model picker must not forward conversation navigation into its parent workspace")
        try await settle()
        XCTAssertTrue(first.isVisible); XCTAssertTrue(first.firstResponder === search); XCTAssertEqual(search.string, "Fir")
        XCTAssertNil(navigation.selectedThreadID); XCTAssertEqual(conversation.draft, "Keep this draft.")
        window.setFrameOrigin(NSPoint(x: originalFrame.minX + 12, y: originalFrame.minY)); try await settle()
        XCTAssertEqual(first.frame.maxX, try triggerFrame().maxX, accuracy: 1)
        XCTAssertEqual(search.string, "Fir", "Repositioning keeps the same search and editor")
        let screen = try XCTUnwrap(first.screen).visibleFrame
        window.setContentSize(NSSize(width: 800, height: 550)); try await settle()
        window.setFrameOrigin(NSPoint(x: screen.minX - 440, y: screen.maxY - 200)); try await settle()
        XCTAssertGreaterThanOrEqual(first.frame.minX, screen.minX + 8)
        XCTAssertLessThanOrEqual(first.frame.maxX, screen.maxX - 8)
        XCTAssertLessThanOrEqual(first.frame.maxY, screen.maxY - 8)
        XCTAssertEqual(search.string, "Fir")
        window.setFrame(originalFrame, display: true); try await settle()
        let sidebar = try XCTUnwrap(descendants(try XCTUnwrap(window.contentView)).compactMap { $0 as? NSTextField }.first { $0.accessibilityIdentifier() == "sidebar-search" })
        let point = sidebar.convert(NSPoint(x: sidebar.bounds.midX, y: sidebar.bounds.midY), to: nil)
        func mouse(_ type: NSEvent.EventType) throws -> NSEvent {
            try XCTUnwrap(NSEvent.mouseEvent(with: type, location: point, modifierFlags: [], timestamp: 0, windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1))
        }
        NSApp.postEvent(try mouse(.leftMouseUp), atStart: true)
        NSApp.sendEvent(try mouse(.leftMouseDown))
        if let up = NSApp.nextEvent(matching: .leftMouseUp, until: Date(), inMode: .default, dequeue: true) { NSApp.sendEvent(up) }
        try await settle()
        XCTAssertFalse(first.isVisible)
        XCTAssertTrue(window.firstResponder === sidebar.currentEditor())
        try key(window, "x", code: 7); try await settle()
        XCTAssertEqual(navigation.search, "x"); XCTAssertEqual(conversation.draft, "Keep this draft.")
        XCTAssertTrue(window.makeFirstResponder(editor)); editor.setSelectedRange(NSRange(location: 5, length: 4))
        let second = try await open()
        first.resignKey(); try await settle()
        XCTAssertTrue(second.isVisible, "An old panel cannot dismiss a newly opened picker")
        let composition = try XCTUnwrap(second.firstResponder as? NSTextView)
        XCTAssertEqual(composition.string, "")
        composition.setMarkedText("候", selectedRange: NSRange(location: 1, length: 0), replacementRange: NSRange(location: NSNotFound, length: 0))
        try key(second, "\u{1b}", code: 53); try await settle()
        XCTAssertTrue(second.isVisible, "Escape must first cancel input-method composition")
        XCTAssertEqual(configurations, 0)
        composition.unmarkText()
        try key(second, "\u{1b}", code: 53); try await settle()
        XCTAssertFalse(second.isVisible)
        XCTAssertTrue(window.firstResponder === editor)
        XCTAssertEqual(editor.selectedRange(), NSRange(location: 5, length: 4))
        let third = try await open()
        try key(third, "k", code: 40, modifiers: .command); try await settle()
        XCTAssertFalse(third.isVisible)
        let palette = try XCTUnwrap(window.attachedSheet)
        XCTAssertTrue(palette.firstResponder is NSTextView)
        try key(palette, "\u{1b}", code: 53); try await settle()
        let anchor = try XCTUnwrap(descendants(try XCTUnwrap(window.contentView)).compactMap { $0 as? ModelPopover.Anchor }.first)
        anchor.show(model: conversation, effortFocusRequest: 0)
        let pending = try XCTUnwrap(window.childWindows?.compactMap { $0 as? ModelPopover.Panel }.first)
        let sheet = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 300, height: 100), styleMask: [.titled], backing: .buffered, defer: false)
        sheet.isReleasedWhenClosed = false
        window.beginSheet(sheet, completionHandler: nil); try await settle()
        XCTAssertFalse(pending.isVisible, "A sheet opened before picker focus must cancel the pending picker")
        XCTAssertTrue(window.attachedSheet === sheet)
        window.endSheet(sheet); sheet.orderOut(nil); try await settle()
        anchor.show(model: conversation, effortFocusRequest: 0)
        let fourth = try XCTUnwrap(window.childWindows?.compactMap { $0 as? ModelPopover.Panel }.first)
        window.close(); try await settle()
        XCTAssertFalse(fourth.isVisible, "Closing the workspace must also cancel a picker whose focus change is still pending")
    }
}
