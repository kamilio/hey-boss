import AppKit
import SwiftUI
import XCTest
@testable import HeyCode

final class NativeViewTests: XCTestCase {
    @MainActor func testMarkdownHeadingsAndCodeFitNativeRowsAfterResize() async throws {
        _ = NSApplication.shared
        let store = try await HistoryStore(path: ":memory:")
        let messages = (1...6).map { String(repeating: "#", count: $0) + " Heading with `code` 🦀\n\nA paragraph with **bold**, *italic*, and `inline code`. 第二行 café.\n\n```swift\nlet greeting = \"Hello 🦀\"\n\nprint(greeting)\n```\n\nLast paragraph with descenders: gjpqy." }
        try await store.write(["projects": [["id": "p", "title": "Project"]], "threads": [["id": "t", "projectId": "p", "title": "Chat", "provider": "codex"]], "messages": messages.enumerated().map { ["threadId": "t", "id": "m\($0.offset)", "kind": "assistant", "text": $0.element] }])
        let navigation = NavigationModel(store: store), conversation = ConversationModel(store: store)
        await navigation.refresh(); await conversation.open("t")
        let window = HeyCodeWindow(navigation: navigation, conversation: conversation)
        window.makeKeyAndOrderFront(nil); defer { window.close() }
        try await Task.sleep(for: .milliseconds(200))
        func descendants(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap(descendants) }
        let table = try XCTUnwrap(descendants(try XCTUnwrap(window.contentView)).compactMap { $0 as? NSTableView }.first { $0.accessibilityIdentifier() == "conversation-transcript" })
        for width: CGFloat in [1260, 800, 1260] {
            window.setContentSize(NSSize(width: width, height: 880))
            for row in messages.indices {
                for _ in 0..<3 {
                    table.scrollRowToVisible(row)
                    try await Task.sleep(for: .milliseconds(100))
                    window.contentView?.layoutSubtreeIfNeeded(); window.displayIfNeeded()
                }
                let cell = try XCTUnwrap(table.view(atColumn: 0, row: row, makeIfNecessary: false))
                let text = try XCTUnwrap(cell.subviews.compactMap { $0 as? NSTextView }.first)
                let container = try XCTUnwrap(text.textContainer), layout = try XCTUnwrap(text.layoutManager)
                layout.ensureLayout(for: container)
                XCTAssertLessThanOrEqual(layout.usedRect(for: container).height, text.bounds.height + 1, "Heading \(row + 1) and code must fit the measured row at width \(width)")
                XCTAssertLessThanOrEqual(layout.usedRect(for: container).width, text.bounds.width + 1)
                text.setSelectedRange(NSRange(location: 0, length: text.string.utf16.count))
                XCTAssertEqual(text.selectedRange().length, text.string.utf16.count)
            }
        }
    }

    @MainActor func testUserBubblesFitTextAlignRightAndWrapAfterResize() async throws {
        _ = NSApplication.shared
        let store = try await HistoryStore(path: ":memory:")
        let messages = ["Yes.\n", "An assistant response.", String(repeating: "Keep the native transcript fast and readable. ", count: 12), "First line\n第二行 🦀\nA third line\n\n", String(repeating: "abcdefghij", count: 50)]
        try await store.write(["projects": [["id": "p", "title": "Project"]], "threads": [["id": "t", "projectId": "p", "title": "Chat", "provider": "codex"]], "messages": messages.enumerated().map { ["threadId": "t", "id": "m\($0.offset)", "kind": $0.offset == 1 ? "assistant" : "user", "text": $0.element] }])
        let navigation = NavigationModel(store: store), conversation = ConversationModel(store: store)
        await navigation.refresh(); await conversation.open("t")
        let window = HeyCodeWindow(navigation: navigation, conversation: conversation)
        window.makeKeyAndOrderFront(nil); defer { window.close() }
        try await Task.sleep(for: .milliseconds(200))
        func descendants(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap(descendants) }
        let table = try XCTUnwrap(descendants(try XCTUnwrap(window.contentView)).compactMap { $0 as? NSTableView }.first { !($0 is NSOutlineView) })
        func show(_ row: Int) async throws -> NSView {
            table.scrollRowToVisible(row)
            try await Task.sleep(for: .milliseconds(150))
            window.contentView?.layoutSubtreeIfNeeded(); window.displayIfNeeded()
            return try XCTUnwrap(table.view(atColumn: 0, row: row, makeIfNecessary: false))
        }
        func body(_ cell: NSView) throws -> NSTextView { try XCTUnwrap(cell.subviews.compactMap { $0 as? NSTextView }.first) }
        for width: CGFloat in [1260, 800, 1260] {
            window.setContentSize(NSSize(width: width, height: 880))
            let assistant = try body(await show(1))
            let assistantRect = assistant.convert(assistant.bounds, to: table)
            for row in [0, 2, 3, 4] {
                let cell = try await show(row), text = try body(cell)
                let bubble = try XCTUnwrap(cell.subviews.first { ($0.layer?.cornerRadius ?? 0) > 0 })
                let rect = bubble.convert(bubble.bounds, to: table)
                XCTAssertEqual(rect.maxX, assistantRect.maxX, accuracy: 1, "User messages share the transcript's right edge")
                XCTAssertLessThanOrEqual(rect.width, assistantRect.width * 0.8 + 1)
                if row == 0 { XCTAssertLessThan(rect.width, assistantRect.width / 2, "Short replies shrink to their text") }
                XCTAssertEqual(text.frame.minX - bubble.frame.minX, 12, accuracy: 1)
                XCTAssertEqual(bubble.frame.maxX - text.frame.maxX, 12, accuracy: 1)
                let container = try XCTUnwrap(text.textContainer), layout = try XCTUnwrap(text.layoutManager)
                layout.ensureLayout(for: container)
                XCTAssertLessThanOrEqual(layout.usedRect(for: container).height, text.bounds.height + 1, "Wrapped text must fit row \(row) at width \(width); table height \(table.rect(ofRow: row).height), cell height \(cell.bounds.height)")
                XCTAssertLessThanOrEqual(layout.usedRect(for: container).width, text.bounds.width + 1)
                XCTAssertEqual(text.string, messages[row])
            }
        }
    }
    @MainActor func testAppearanceChangesUpdateExistingMessageSurfaceWithoutReloadingText() async throws {
        _ = NSApplication.shared
        let store = try await HistoryStore(path: ":memory:")
        try await store.write(["projects": [["id": "p", "title": "Project"]], "threads": [["id": "t", "projectId": "p", "title": "Chat", "provider": "codex"]], "messages": [["threadId": "t", "id": "m", "kind": "user", "text": "Keep this selection"]]])
        let navigation = NavigationModel(store: store), conversation = ConversationModel(store: store)
        await navigation.refresh(); await conversation.open("t")
        let window = HeyCodeWindow(navigation: navigation, conversation: conversation)
        window.appearance = NSAppearance(named: .aqua)
        window.makeKeyAndOrderFront(nil); defer { window.close() }
        try await Task.sleep(for: .milliseconds(200))
        func descendants(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap(descendants) }
        let table = try XCTUnwrap(descendants(try XCTUnwrap(window.contentView)).compactMap { $0 as? NSTableView }.first { !($0 is NSOutlineView) })
        let cell = try XCTUnwrap(table.view(atColumn: 0, row: 0, makeIfNecessary: false))
        let text = try XCTUnwrap(cell.subviews.compactMap { $0 as? NSTextView }.first)
        let bubble = try XCTUnwrap(cell.subviews.first { ($0.layer?.cornerRadius ?? 0) > 0 })
        text.setSelectedRange(NSRange(location: 5, length: 4))
        for name in [NSAppearance.Name.darkAqua, .aqua] {
            window.appearance = NSAppearance(named: name)
            try await Task.sleep(for: .milliseconds(150))
            window.contentView?.layoutSubtreeIfNeeded(); window.displayIfNeeded()
            XCTAssertTrue(table.view(atColumn: 0, row: 0, makeIfNecessary: false) === cell)
            XCTAssertEqual(text.selectedRange(), NSRange(location: 5, length: 4))
            let color = try XCTUnwrap(NSColor(cgColor: try XCTUnwrap(bubble.layer?.backgroundColor))?.usingColorSpace(.sRGB))
            if name == .darkAqua { XCTAssertLessThan(color.redComponent, 0.2) }
            else { XCTAssertGreaterThan(color.redComponent, 0.8) }
        }
    }
    @MainActor func testComposerKeyboardControlsPreserveDraft() async throws {
        _ = NSApplication.shared
        let store = try await HistoryStore(path: ":memory:")
        try await store.write(["projects": [["id": "p", "title": "Project"]], "threads": [["id": "t", "projectId": "p", "title": "Chat", "provider": "codex", "model": "first", "status": "running"]]])
        let navigation = NavigationModel(store: store), conversation = ConversationModel(store: store)
        conversation.models = [ChatModel(id: "first", provider: "codex", title: "First model", efforts: ["high"])]
        conversation.actions.send = { _, _, _ in }; conversation.actions.configureModel = { _, _, _ in }
        await navigation.refresh(); await conversation.open("t"); conversation.draft = "Keep this draft."
        let window = HeyCodeWindow(navigation: navigation, conversation: conversation)
        window.makeKeyAndOrderFront(nil); defer { window.close() }
        try await Task.sleep(for: .milliseconds(200))
        func descendants(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap(descendants) }
        let editor = try XCTUnwrap(descendants(try XCTUnwrap(window.contentView)).compactMap { $0 as? NSTextView }.first { $0.accessibilityIdentifier() == "message-composer" })
        XCTAssertTrue(window.makeFirstResponder(editor))
        editor.setSelectedRange(NSRange(location: 5, length: 4))
        func tab(_ modifiers: NSEvent.ModifierFlags = []) async throws {
            let event = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: modifiers, timestamp: 0, windowNumber: window.windowNumber, context: nil, characters: "\t", charactersIgnoringModifiers: "\t", isARepeat: false, keyCode: 48))
            window.sendEvent(event); try await Task.sleep(for: .milliseconds(75))
        }
        try await tab()
        XCTAssertEqual(conversation.draft, "Keep this draft.")
        XCTAssertFalse(window.firstResponder === editor, "Tab must leave the editor")
        XCTAssertTrue(window.makeFirstResponder(editor))
        try await tab(.shift)
        XCTAssertFalse(window.firstResponder === editor, "Shift+Tab must leave the editor")
        XCTAssertEqual(conversation.draft, "Keep this draft.")
        XCTAssertTrue(window.makeFirstResponder(editor))
        XCTAssertEqual(editor.selectedRange(), NSRange(location: 5, length: 4))
        try await tab(.option)
        XCTAssertEqual(conversation.draft, "Keep \t draft.")
        XCTAssertTrue(window.firstResponder === editor)
    }
    @MainActor func testComposerModelAndEffortSharePopupAndPreserveDraftThroughChanges() async throws {
        _ = NSApplication.shared
        let store = try await HistoryStore(path: ":memory:")
        try await store.write(["projects": [["id": "p", "title": "Project"]], "threads": [["id": "t", "projectId": "p", "title": "Chat", "provider": "codex", "model": "first", "effort": "low"]]])
        let navigation = NavigationModel(store: store), conversation = ConversationModel(store: store)
        conversation.models = [ChatModel(id: "first", provider: "codex", title: "First model", efforts: ["low", "high"]), ChatModel(id: "second", provider: "codex", title: "Second model", efforts: ["low", "high", "highest"]), ChatModel(id: "plain", provider: "codex", title: "Plain model", efforts: []), ChatModel(id: "claude", provider: "claude", title: "Claude model", efforts: [])]
        conversation.actions.send = { _, _, _ in }
        var configured: [(String, String?)] = [], reject = false
        conversation.actions.configureModel = { id, model, effort in
            configured.append((model, effort))
            try await Task.sleep(for: .milliseconds(100))
            if reject { throw CodeError(message: "Settings unavailable") }
            try await store.write(["threads": [["id": id, "projectId": "p", "title": "Chat", "provider": "codex", "model": model, "effort": effort as Any? ?? NSNull()]]])
        }
        await navigation.refresh(); await conversation.open("t"); conversation.draft = "Keep this draft."
        let window = HeyCodeWindow(navigation: navigation, conversation: conversation)
        window.makeKeyAndOrderFront(nil); defer { window.close() }
        func descendants(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap(descendants) }
        func settle(_ milliseconds: Int = 160) async throws { try await Task.sleep(for: .milliseconds(milliseconds)); window.contentView?.layoutSubtreeIfNeeded() }
        func key(_ target: NSWindow, _ characters: String, code: UInt16, modifiers: NSEvent.ModifierFlags = []) throws {
            let event = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: modifiers, timestamp: 0, windowNumber: target.windowNumber, context: nil, characters: characters, charactersIgnoringModifiers: characters.lowercased(), isARepeat: false, keyCode: code))
            if modifiers.contains(.command) { XCTAssertTrue(target.performKeyEquivalent(with: event), "Shortcut \(characters) should be handled") }
            else {
                NSApp.postEvent(event, atStart: true)
                NSApp.sendEvent(try XCTUnwrap(NSApp.nextEvent(matching: .keyDown, until: Date(), inMode: .default, dequeue: true)))
            }
        }
        func popup() throws -> NSWindow {
            try XCTUnwrap(NSApp.windows.first { candidate in
                candidate !== window && candidate.isVisible && candidate.contentView.map { descendants($0).compactMap { $0 as? NSTextField }.contains { $0.accessibilityIdentifier() == "model-picker-search" } } == true
            })
        }
        try await settle(250)
        let editor = try XCTUnwrap(descendants(try XCTUnwrap(window.contentView)).compactMap { $0 as? NSTextView }.first { $0.accessibilityIdentifier() == "message-composer" })
        XCTAssertTrue(window.makeFirstResponder(editor)); editor.setSelectedRange(NSRange(location: 5, length: 4))
        try key(window, "M", code: 46, modifiers: [.command, .shift]); try await settle()
        let picker = try popup(), search = try XCTUnwrap(try popup().firstResponder as? NSTextView)
        try key(picker, "\u{f701}", code: 125); try await settle(30)
        for modifiers: NSEvent.ModifierFlags in [.shift, .option, .command, .control] {
            let arrow = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: modifiers, timestamp: 0, windowNumber: picker.windowNumber, context: nil, characters: "\u{f703}", charactersIgnoringModifiers: "\u{f703}", isARepeat: false, keyCode: 124))
            NSApp.postEvent(arrow, atStart: true)
            NSApp.sendEvent(try XCTUnwrap(NSApp.nextEvent(matching: .keyDown, until: Date(), inMode: .default, dequeue: true))); try await settle(30)
            XCTAssertTrue(configured.isEmpty, "Modified Right-arrow must remain text navigation")
            XCTAssertTrue(picker.firstResponder === search)
        }
        try key(picker, "\u{f703}", code: 124); try await settle(25)
        XCTAssertTrue(conversation.configuringModel); XCTAssertEqual(conversation.thread?.model, "first")
        try key(picker, "\r", code: 36); try await settle()
        XCTAssertEqual(configured.count, 1, "Pending model changes must not repeat")
        XCTAssertEqual(conversation.thread?.model, "second")
        XCTAssertTrue(try popup() === picker, "Choosing a model must keep the same options popup open")
        XCTAssertFalse(picker.firstResponder === search, "Choosing a model should focus its effort choices")
        XCTAssertTrue(picker.makeFirstResponder(search)); try await settle(30)
        try key(picker, "E", code: 14, modifiers: [.command, .shift]); try await settle(30)
        XCTAssertFalse(picker.firstResponder === search, "Effort focus must recover after a pointer or native focus change back to search")
        try key(picker, "\u{f701}", code: 125); try key(picker, "\r", code: 36); try await settle()
        XCTAssertEqual(conversation.thread?.effort, "high")
        XCTAssertTrue(try popup() === picker, "Changing effort must leave the popup open")
        let beforeTyping = configured.count
        try key(picker, "h", code: 4); try await settle(30)
        XCTAssertEqual(configured.count, beforeTyping, "Typeahead moves the highlight without applying effort")
        try key(picker, "\r", code: 36); try await settle()
        XCTAssertEqual(conversation.thread?.effort, "highest", "Repeated initials advance to the next matching effort")
        try key(picker, "H", code: 4, modifiers: .shift); try await settle(30)
        try key(picker, "\r", code: 36); try await settle()
        XCTAssertEqual(conversation.thread?.effort, "high", "Shifted letters wrap to the first matching effort")
        try key(picker, "d", code: 2); try await settle(30)
        try key(picker, "\r", code: 36); try await settle()
        XCTAssertNil(conversation.thread?.effort, "Default participates in effort typeahead")
        try key(picker, "h", code: 4, modifiers: .control); try await settle(30)
        try key(picker, "h", code: 4, modifiers: .option); try await settle(30)
        try key(picker, "z", code: 6); try await settle(30)
        try key(picker, "\r", code: 36); try await settle()
        XCTAssertNil(conversation.thread?.effort, "Modified letters and unmatched initials do not change the highlight")
        try key(picker, "h", code: 4); try await settle(30)
        try key(picker, " ", code: 49); try await settle()
        XCTAssertEqual(conversation.thread?.effort, "high", "Space still applies the highlighted effort")
        let searchField = try XCTUnwrap(descendants(try XCTUnwrap(picker.contentView)).compactMap { $0 as? NSTextField }.first { $0.accessibilityIdentifier() == "model-picker-search" })
        let point = searchField.convert(NSPoint(x: searchField.bounds.midX, y: searchField.bounds.midY), to: nil)
        func mouse(_ type: NSEvent.EventType) throws -> NSEvent {
            try XCTUnwrap(NSEvent.mouseEvent(with: type, location: point, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: picker.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: type == .leftMouseDown ? 1 : 0))
        }
        NSApp.postEvent(try mouse(.leftMouseUp), atStart: true)
        picker.sendEvent(try mouse(.leftMouseDown))
        if let up = NSApp.nextEvent(matching: .leftMouseUp, until: Date(), inMode: .default, dequeue: true) { picker.sendEvent(up) }
        try await settle(30)
        XCTAssertTrue(picker.firstResponder === search, "Clicking model search must leave the effort pane and restore text input")
        try key(picker, "x", code: 7); try await settle(30)
        XCTAssertTrue(search.string.contains("x"), "Typing after clicking search must edit the query")
        search.selectAll(nil); search.insertText("zzzz", replacementRange: NSRange(location: NSNotFound, length: 0)); try await settle(30)
        search.setSelectedRange(NSRange(location: 0, length: 0))
        try key(picker, "\u{f703}", code: 124); try await settle(30)
        XCTAssertTrue(picker.firstResponder === search, "Right within an unmatched query still moves the caret")
        XCTAssertEqual(search.selectedRange(), NSRange(location: 1, length: 0))
        search.setSelectedRange(NSRange(location: 4, length: 0))
        let beforeEmptyResultNavigation = configured.count
        try key(picker, "\u{f703}", code: 124); try await settle(30)
        XCTAssertFalse(picker.firstResponder === search, "Right at the end of an unmatched query enters the current model's effort pane")
        XCTAssertEqual(configured.count, beforeEmptyResultNavigation)
        XCTAssertEqual(conversation.thread?.model, "second"); XCTAssertEqual(conversation.thread?.effort, "high")
        XCTAssertEqual(conversation.draft, "Keep this draft.")
        let effortResponder = picker.firstResponder
        for modifiers: NSEvent.ModifierFlags in [.option, .control, .command] {
            let arrow = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: modifiers, timestamp: 0, windowNumber: picker.windowNumber, context: nil, characters: "\u{f702}", charactersIgnoringModifiers: "\u{f702}", isARepeat: false, keyCode: 123))
            NSApp.postEvent(arrow, atStart: true)
            NSApp.sendEvent(try XCTUnwrap(NSApp.nextEvent(matching: .keyDown, until: Date(), inMode: .default, dequeue: true))); try await settle(30)
            XCTAssertTrue(picker.firstResponder === effortResponder, "Option/Ctrl/Cmd+Left must keep effort focus")
            XCTAssertEqual(searchField.stringValue, "zzzz")
            XCTAssertEqual(configured.count, beforeEmptyResultNavigation)
            try key(picker, "E", code: 14, modifiers: [.command, .shift]); try await settle(30)
        }
        try key(picker, "\u{f702}", code: 123, modifiers: .shift); try await settle(30)
        XCTAssertTrue(picker.firstResponder === search, "Shift+Left returns to model search")
        XCTAssertEqual(search.string, "zzzz")
        try key(picker, "E", code: 14, modifiers: [.command, .shift]); try await settle(30)
        try key(picker, "\u{f702}", code: 123); try await settle(30)
        XCTAssertTrue(picker.firstResponder === search); XCTAssertEqual(search.string, "zzzz")
        try key(picker, "E", code: 14, modifiers: [.command, .shift]); try await settle(30)
        try key(picker, "\u{f702}", code: 123); try await settle(30)
        XCTAssertTrue(picker.firstResponder === search)
        try key(picker, "E", code: 14, modifiers: [.command, .shift]); try await settle(30)
        XCTAssertTrue(try popup() === picker)
        XCTAssertFalse(picker.firstResponder === search, "The effort shortcut should focus the existing popup without closing it")
        try key(picker, "\u{f702}", code: 123); try await settle(30)
        search.selectAll(nil); search.insertText("First", replacementRange: NSRange(location: NSNotFound, length: 0)); try await settle(30)
        reject = true; try key(picker, "\r", code: 36); try await settle()
        XCTAssertEqual(conversation.thread?.model, "second"); XCTAssertEqual(conversation.thread?.effort, "high")
        XCTAssertEqual(conversation.error, "Settings unavailable")
        XCTAssertTrue(picker.firstResponder === search, "A failed model change must not move focus to unrelated effort choices")
        reject = false
        try key(picker, "\r", code: 36); try await settle(25)
        XCTAssertTrue(conversation.configuringModel)
        search.selectAll(nil); search.insertText("Plain", replacementRange: NSRange(location: NSNotFound, length: 0)); try await settle()
        XCTAssertEqual(conversation.thread?.model, "first")
        XCTAssertTrue(picker.firstResponder === search, "A completed model change must not steal focus after a newer search edit")
        XCTAssertEqual(search.string, "Plain")
        try key(picker, "\r", code: 36); try await settle()
        XCTAssertEqual(conversation.thread?.model, "plain"); XCTAssertNil(conversation.thread?.effort)
        XCTAssertTrue(try popup() === picker)
        XCTAssertTrue(picker.firstResponder === search, "Models without effort levels keep model search ready")
        try key(picker, "\u{1b}", code: 53); try await settle()
        XCTAssertFalse(picker.isVisible)
        XCTAssertTrue(window.firstResponder === editor)
        XCTAssertEqual(editor.selectedRange(), NSRange(location: 5, length: 4)); XCTAssertEqual(conversation.draft, "Keep this draft.")
        await conversation.configureModel(id: "second", effort: "low"); try await settle(30)
        try key(window, "E", code: 0, modifiers: [.command, .shift]); try await settle()
        let effortPopup = try popup()
        XCTAssertFalse(effortPopup.firstResponder is NSTextView, "The effort shortcut opens the shared popup at its effort pane")
        try key(effortPopup, "\u{f701}", code: 125); try key(effortPopup, "\r", code: 36); try await settle()
        XCTAssertEqual(conversation.thread?.effort, "high")
        try key(effortPopup, "M", code: 0, modifiers: [.command, .shift]); try await settle()
        XCTAssertFalse(effortPopup.isVisible, "The model shortcut toggles an already open options popup closed")
        XCTAssertTrue(window.firstResponder === editor)
        XCTAssertEqual(conversation.draft, "Keep this draft.")
    }
    @MainActor func testPickerFinalPageIncludesSelectedProjectInOrderAndCommandProjects() async throws {
        _ = NSApplication.shared
        let store = try await HistoryStore(path: ":memory:")
        try await store.write(["projects": (0..<81).map { ["id": String(format: "p%03d", $0), "title": String(format: "Project %03d", $0)] }])
        var picked: [String] = []
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 288, height: 368), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = NSHostingView(rootView: ProjectSelector(store: store, selected: "p080") { picked.append($0?.id ?? "all") })
        window.makeKeyAndOrderFront(nil); defer { window.close() }
        func key(_ characters: String, code: UInt16, times: Int = 1) throws {
            for _ in 0..<times {
                let event = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: window.windowNumber, context: nil, characters: characters, charactersIgnoringModifiers: characters, isARepeat: false, keyCode: code))
                NSApp.postEvent(event, atStart: true)
                let dispatched = try XCTUnwrap(NSApp.nextEvent(matching: .keyDown, until: .distantPast, inMode: .default, dequeue: true))
                NSApp.sendEvent(dispatched)
            }
        }
        func descendants(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap(descendants) }
        func table() -> NSTableView? { window.contentView.flatMap { descendants($0).compactMap { $0 as? NSTableView }.first } }
        func waitForRows(_ count: Int) async throws {
            for _ in 0..<60 {
                if table()?.numberOfRows == count, window.firstResponder is NSTextView { return }
                try await Task.sleep(for: .milliseconds(25))
            }
            XCTAssertEqual(table()?.numberOfRows, count)
        }
        try await waitForRows(82)
        try key("\u{f701}", code: 125, times: 82)
        // The selected project appears only when its catalog page is loaded.
        try key("\r", code: 36); try await waitForRows(82)
        try await Task.sleep(for: .milliseconds(150))
        XCTAssertTrue(picked.isEmpty)
        try key("\r", code: 36); try await Task.sleep(for: .milliseconds(25))
        XCTAssertEqual(picked, ["p080"], "The final page highlights its newly loaded project")

        try await store.write(["projects": (0..<9).map { ["id": "w\($0)", "title": "Workspace \($0)"] }])
        picked = []
        window.setContentSize(NSSize(width: 576, height: 460))
        window.contentView = NSHostingView(rootView: CommandPalette(store: store, open: { picked.append($0) }, chooseProject: { picked.append($0?.id ?? "all") }, newThread: { _ in picked.append("new") }))
        try await waitForRows(3)
        let search = try XCTUnwrap(window.firstResponder as? NSTextView)
        search.insertText("Workspace", replacementRange: NSRange(location: NSNotFound, length: 0))
        try await waitForRows(10)
        try key("\u{f701}", code: 125, times: 8)
        try key("\r", code: 36)
        // One project replaces the More row, so the native row count stays the same.
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertTrue(picked.isEmpty)
        try key("\r", code: 36); try await Task.sleep(for: .milliseconds(25))
        XCTAssertEqual(picked, ["w8"], "Cmd+K must select the newly loaded project")
    }
    @MainActor func testPickersPageFromKeyboardAndKeepNavigationDuringLoading() async throws {
        _ = NSApplication.shared
        let store = try await HistoryStore(path: ":memory:")
        try await store.write(["projects": (0..<180).map { ["id": String(format: "p%03d", $0), "title": String(format: "Project %03d", $0)] }, "threads": [["id": "parent", "projectId": "p000", "title": "Parent", "provider": "codex", "updatedAt": -1]]])
        try await store.write(["threads": (0..<180).map { ["id": String(format: "c%03d", $0), "projectId": "p000", "parentId": "parent", "title": String(format: "Worker %03d", $0), "provider": "codex", "updatedAt": $0] as [String: Any] }])
        var picked: [String] = []
        func check<Content: View>(_ content: Content, size: NSSize = NSSize(width: 576, height: 460), initialRows: Int, down: Int, next: String, previous: String, finalRows: Int) async throws {
            picked = []
            let window = NSWindow(contentRect: NSRect(origin: .zero, size: size), styleMask: [.titled], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false; window.contentView = NSHostingView(rootView: content)
            window.makeKeyAndOrderFront(nil); defer { window.close() }
            try await Task.sleep(for: .milliseconds(200))
            func descendants(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap(descendants) }
            let table = try XCTUnwrap(descendants(try XCTUnwrap(window.contentView)).compactMap { $0 as? NSTableView }.first)
            func waitForRows(_ count: Int) async throws {
                for _ in 0..<60 {
                    if table.numberOfRows == count, window.firstResponder is NSTextView { break }
                    try await Task.sleep(for: .milliseconds(25))
                }
                XCTAssertEqual(table.numberOfRows, count)
                XCTAssertTrue(window.firstResponder is NSTextView, "Paging must keep typing focus in search")
            }
            func key(_ characters: String, code: UInt16, times: Int = 1) throws {
                for _ in 0..<times {
                    let event = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: window.windowNumber, context: nil, characters: characters, charactersIgnoringModifiers: characters, isARepeat: false, keyCode: code))
                    NSApp.postEvent(event, atStart: true)
                    let dispatched = try XCTUnwrap(NSApp.nextEvent(matching: .keyDown, until: .distantPast, inMode: .default, dequeue: true))
                    NSApp.sendEvent(dispatched)
                }
            }
            try await waitForRows(initialRows)
            try key("\u{f701}", code: 125, times: down)
            for _ in 0..<60 {
                if table.visibleRect.intersects(table.rect(ofRow: table.numberOfRows - 1)) { break }
                try await Task.sleep(for: .milliseconds(25))
            }
            XCTAssertTrue(table.visibleRect.intersects(table.rect(ofRow: table.numberOfRows - 1)), "Keyboard navigation must bring the paging action into view")
            try key("\r", code: 36); try await waitForRows(initialRows + 80)
            XCTAssertTrue(picked.isEmpty, "Loading another page must not open a result")
            try key("\r", code: 36); try await Task.sleep(for: .milliseconds(25))
            XCTAssertEqual(picked, [next], "The first new result should be ready to open after paging")
            try key("\u{f701}", code: 125, times: 80)
            let entered = DispatchSemaphore(value: 0), release = DispatchSemaphore(value: 0)
            let held = Task.detached { await store.holdForRaceTest(entered: entered, release: release) }
            defer { release.signal() }
            XCTAssertEqual(entered.wait(timeout: .now() + 2), .success)
            try key("\r", code: 36); try await Task.sleep(for: .milliseconds(25))
            try key("\u{f700}", code: 126)
            release.signal(); await held.value
            try await waitForRows(finalRows)
            XCTAssertEqual(picked, [next])
            try key("\r", code: 36); try await Task.sleep(for: .milliseconds(25))
            XCTAssertEqual(picked, [next, previous], "A completed page must not replace a newer keyboard selection")
            XCTAssertLessThanOrEqual(table.subviews.compactMap { $0 as? NSTableRowView }.count, table.rows(in: table.visibleRect).length + 8)
        }
        try await check(ProjectSelector(store: store, selected: nil) { picked.append($0?.id ?? "all") }, size: NSSize(width: 288, height: 368), initialRows: 82, down: 81, next: "p080", previous: "p159", finalRows: 181)
        try await check(SubagentList(store: store, parentID: "parent") { picked.append($0) }, initialRows: 81, down: 80, next: "c099", previous: "c020", finalRows: 180)
        try await check(CommandPalette(store: store, open: { picked.append($0) }, chooseProject: { picked.append($0?.id ?? "all") }, newThread: { _ in picked.append("new") }), initialRows: 85, down: 82, next: "c099", previous: "c020", finalRows: 185)
        try await check(CommandPalette(store: store, currentProjectID: "p179", startsWithProjects: true, open: { picked.append($0) }, chooseProject: { picked.append($0?.id ?? "all") }, newThread: { picked.append($0 ?? "new") }), initialRows: 83, down: 82, next: "p080", previous: "p159", finalRows: 181)
    }
    @MainActor func testCreatingFirstThreadFocusesNewlyMountedComposer() async throws {
        _ = NSApplication.shared
        let store = try await HistoryStore(path: ":memory:")
        try await store.write(["projects": [["id": "p", "title": "Empty project"]]])
        let navigation = NavigationModel(store: store), conversation = ConversationModel(store: store)
        await navigation.refresh()
        conversation.actions.send = { _, _, _ in }
        conversation.actions.newThread = { project in
            try await store.write(["threads": [["id": "first", "projectId": project, "title": "First thread", "provider": "codex"]]])
            return "first"
        }
        let window = HeyCodeWindow(navigation: navigation, conversation: conversation)
        window.makeKeyAndOrderFront(nil); defer { window.close() }
        func descendants(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap(descendants) }
        try await Task.sleep(for: .milliseconds(200))
        let outline = try XCTUnwrap(descendants(try XCTUnwrap(window.contentView)).compactMap { $0 as? NSOutlineView }.first)
        XCTAssertTrue(window.makeFirstResponder(outline))
        let event = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: .command, timestamp: 0, windowNumber: window.windowNumber, context: nil, characters: "n", charactersIgnoringModifiers: "n", isARepeat: false, keyCode: 45))
        XCTAssertTrue(window.performKeyEquivalent(with: event))
        for _ in 0..<40 {
            if (window.firstResponder as? NSTextView)?.accessibilityIdentifier() == "message-composer" { break }
            try await Task.sleep(for: .milliseconds(25))
        }
        XCTAssertEqual(conversation.thread?.id, "first")
        let editor = try XCTUnwrap(window.firstResponder as? NSTextView)
        XCTAssertEqual(editor.accessibilityIdentifier(), "message-composer")
        editor.insertText("Ready to start", replacementRange: NSRange(location: NSNotFound, length: 0))
        XCTAssertEqual(conversation.draft, "Ready to start")
    }
    @MainActor func testModelShortcutFromComposerAppliesSelectionAndKeepsDraft() async throws {
        _ = NSApplication.shared
        let store = try await HistoryStore(path: ":memory:")
        try await store.write(["projects": [["id": "p", "title": "Project"]], "threads": [["id": "t", "projectId": "p", "title": "Chat", "provider": "codex", "model": "first", "effort": "high"]]])
        let navigation = NavigationModel(store: store), conversation = ConversationModel(store: store)
        conversation.models = [ChatModel(id: "first", provider: "codex", title: "First model", efforts: ["high"]), ChatModel(id: "second", provider: "codex", title: "Second model", efforts: ["low"])]
        conversation.actions.send = { _, _, _ in }
        conversation.actions.configureModel = { id, model, effort in
            try await store.write(["threads": [["id": id, "projectId": "p", "title": "Chat", "provider": "codex", "model": model, "effort": effort as Any? ?? NSNull()]]])
        }
        await navigation.refresh(); await conversation.open("t"); conversation.draft = "An unfinished reply"
        let window = HeyCodeWindow(navigation: navigation, conversation: conversation)
        window.makeKeyAndOrderFront(nil); defer { window.close() }
        func descendants(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap(descendants) }
        try await Task.sleep(for: .milliseconds(200))
        let editor = try XCTUnwrap(descendants(try XCTUnwrap(window.contentView)).compactMap { $0 as? NSTextView }.first { $0.accessibilityIdentifier() == "message-composer" })
        XCTAssertTrue(window.makeFirstResponder(editor))
        let shortcut = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [.command, .shift], timestamp: 0, windowNumber: window.windowNumber, context: nil, characters: "M", charactersIgnoringModifiers: "m", isARepeat: false, keyCode: 46))
        XCTAssertTrue(window.performKeyEquivalent(with: shortcut))
        try await Task.sleep(for: .milliseconds(200))
        let picker = try XCTUnwrap(NSApp.windows.first { candidate in
            candidate !== window && candidate.isVisible && candidate.contentView.map { descendants($0).compactMap { $0 as? NSTextField }.contains { $0.accessibilityIdentifier() == "model-picker-search" } } == true
        })
        let search = try XCTUnwrap(picker.firstResponder as? NSTextView)
        search.insertText("second", replacementRange: NSRange(location: NSNotFound, length: 0))
        try await Task.sleep(for: .milliseconds(50))
        let enter = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: picker.windowNumber, context: nil, characters: "\r", charactersIgnoringModifiers: "\r", isARepeat: false, keyCode: 36))
        picker.sendEvent(enter)
        for _ in 0..<40 { if conversation.thread?.model == "second" { break }; try await Task.sleep(for: .milliseconds(25)) }
        XCTAssertEqual(conversation.thread?.model, "second")
        XCTAssertNil(conversation.thread?.effort, "An unsupported effort must fall back to the new model's default")
        XCTAssertEqual(conversation.draft, "An unfinished reply")
        XCTAssertTrue(picker.isVisible, "A model choice keeps its effort options available")
        try await Task.sleep(for: .milliseconds(150))
        XCTAssertFalse(picker.firstResponder === search, "Successful model selection moves focus to effort")
        for (characters, code) in [("\u{f701}", UInt16(125)), ("\r", UInt16(36))] {
            let event = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: picker.windowNumber, context: nil, characters: characters, charactersIgnoringModifiers: characters, isARepeat: false, keyCode: code))
            picker.sendEvent(event)
        }
        for _ in 0..<40 { if conversation.thread?.effort == "low" { break }; try await Task.sleep(for: .milliseconds(25)) }
        XCTAssertEqual(conversation.thread?.effort, "low")
        XCTAssertEqual(conversation.draft, "An unfinished reply")
        XCTAssertTrue(picker.isVisible)
        let escape = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: picker.windowNumber, context: nil, characters: "\u{1b}", charactersIgnoringModifiers: "\u{1b}", isARepeat: false, keyCode: 53))
        picker.sendEvent(escape); try await Task.sleep(for: .milliseconds(150))
        XCTAssertFalse(picker.isVisible)
        XCTAssertTrue(window.firstResponder === editor, "Closing model options must return focus to the input")
    }
    @MainActor func testModelPickerSearchAndKeyboardSelection() async throws {
        _ = NSApplication.shared
        let choices = [ChatModel(id: "first", provider: "codex", title: "First model", efforts: []), ChatModel(id: "second", provider: "codex", title: "Second model", efforts: ["high"])]
        var selected: [String] = []
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 320, height: 346), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = NSHostingView(rootView: ModelPicker(models: choices, selected: "second") { selected.append($0.id) })
        window.makeKeyAndOrderFront(nil); defer { window.close() }
        try await Task.sleep(for: .milliseconds(200))
        let field = try XCTUnwrap(window.firstResponder as? NSTextView)
        func key(_ characters: String, code: UInt16) throws {
            let event = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: window.windowNumber, context: nil, characters: characters, charactersIgnoringModifiers: characters, isARepeat: false, keyCode: code))
            window.sendEvent(event)
        }
        try key("\r", code: 36); try await Task.sleep(for: .milliseconds(20))
        XCTAssertEqual(selected, ["second"])
        try key("\u{f700}", code: 126); try key("\r", code: 36); try await Task.sleep(for: .milliseconds(20))
        XCTAssertEqual(selected.last, "first")
        try key("\u{f700}", code: 126); try key("\r", code: 36); try await Task.sleep(for: .milliseconds(20))
        XCTAssertEqual(selected.last, "second", "Up wraps from the first model to the last")
        try key("\u{f701}", code: 125); try key("\r", code: 36); try await Task.sleep(for: .milliseconds(20))
        XCTAssertEqual(selected.last, "first", "Down wraps from the last model to the first")
        field.insertText("second", replacementRange: NSRange(location: NSNotFound, length: 0))
        try await Task.sleep(for: .milliseconds(50))
        try key("\r", code: 36); try await Task.sleep(for: .milliseconds(20))
        XCTAssertEqual(selected.last, "second")
        field.insertText(" missing", replacementRange: NSRange(location: NSNotFound, length: 0))
        try await Task.sleep(for: .milliseconds(50))
        let count = selected.count
        try key("\r", code: 36); try await Task.sleep(for: .milliseconds(20))
        XCTAssertEqual(selected.count, count)
    }
    @MainActor func testComposerGrowsAndHandlesNewlinesAlternateSendAndIsolatedUndo() async throws {
        _ = NSApplication.shared
        let store = try await HistoryStore(path: ":memory:")
        try await store.write(["projects": [["id": "p", "title": "Native project"]], "threads": [
            ["id": "a", "projectId": "p", "title": "First", "provider": "codex", "status": "running"],
            ["id": "b", "projectId": "p", "title": "Second", "provider": "claude", "status": "running"],
        ], "messages": [["threadId": "a", "id": "reply", "kind": "assistant", "text": "Aligned response"]]])
        let navigation = NavigationModel(store: store), conversation = ConversationModel(store: store)
        await navigation.refresh(); await conversation.open("a")
        var sent: [[String]] = []
        conversation.actions.send = { id, text, mode in sent.append([id, text, mode]) }
        let window = HeyCodeWindow(navigation: navigation, conversation: conversation)
        window.makeKeyAndOrderFront(nil); defer { window.close() }
        func descendants(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap(descendants) }
        func settle() async throws {
            try await Task.sleep(for: .milliseconds(100))
            window.contentView?.layoutSubtreeIfNeeded(); window.displayIfNeeded()
        }
        try await settle()
        let editor = try XCTUnwrap(descendants(try XCTUnwrap(window.contentView)).compactMap { $0 as? NSTextView }.first { $0.accessibilityIdentifier() == "message-composer" })
        let scroll = try XCTUnwrap(editor.enclosingScrollView)
        let reply = try XCTUnwrap(descendants(try XCTUnwrap(window.contentView)).compactMap { $0 as? NSTextView }.first { $0.string == "Aligned response" })
        let transcriptScroll = try XCTUnwrap(reply.enclosingScrollView)
        for style in [NSScroller.Style.legacy, .overlay] {
            transcriptScroll.scrollerStyle = style
            try await settle()
            XCTAssertEqual(reply.convert(.zero, to: window.contentView).x, editor.convert(.zero, to: window.contentView).x - 17, accuracy: 1, "Composer text keeps its 17-point shell inset relative to the transcript, regardless of scrollbar preference")
        }
        window.setContentSize(NSSize(width: 800, height: 550)); try await settle()
        let content = try XCTUnwrap(window.contentView)
        let split = try XCTUnwrap(descendants(content).compactMap { $0 as? NSSplitView }.first)
        XCTAssertEqual(split.bounds.height, content.bounds.height, accuracy: 1, "The minimum window size must not crop the input beneath the titlebar safe area")
        window.setContentSize(NSSize(width: 1260, height: 880)); try await settle()
        let compactHeight = scroll.frame.height
        let initialTextOrigin = editor.convert(editor.textContainerOrigin, to: scroll)
        XCTAssertLessThanOrEqual(compactHeight, 54)
        XCTAssertTrue(window.makeFirstResponder(editor))
        func key(_ characters: String, code: UInt16 = 36, modifiers: NSEvent.ModifierFlags = [], repeating: Bool = false) throws {
            let event = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: modifiers, timestamp: 0, windowNumber: window.windowNumber, context: nil, characters: characters, charactersIgnoringModifiers: characters, isARepeat: repeating, keyCode: code))
            if modifiers.contains(.command) { XCTAssertTrue(window.performKeyEquivalent(with: event)) }
            else { window.sendEvent(event) }
        }
        editor.insertText("First line", replacementRange: NSRange(location: NSNotFound, length: 0))
        try key("\r", modifiers: .shift)
        editor.insertText("Second line", replacementRange: NSRange(location: NSNotFound, length: 0))
        try await settle()
        XCTAssertEqual(conversation.draft, "First line\nSecond line"); XCTAssertTrue(sent.isEmpty)
        XCTAssertEqual(scroll.frame.height, compactHeight, accuracy: 1, "Two lines must fit in the composer's minimum height")
        try key("\r", modifiers: .command)
        try await settle()
        XCTAssertEqual(sent, [["a", "First line\nSecond line", "queue"]])
        XCTAssertTrue(conversation.draft.isEmpty)
        XCTAssertEqual(conversation.delivery, "steer", "Alternate send must not change the preferred action")
        editor.insertText("Continue now", replacementRange: NSRange(location: NSNotFound, length: 0))
        try key("\r")
        try await settle()
        XCTAssertEqual(sent.last, ["a", "Continue now", "steer"])
        for modifiers: NSEvent.ModifierFlags in [.control, [.command, .control]] {
            conversation.draft = "Ordinary modified send"; try await settle()
            let count = sent.count
            try key("\r", modifiers: modifiers); try await settle()
            XCTAssertEqual(sent.count, count + 1)
            XCTAssertEqual(sent.last, ["a", "Ordinary modified send", "steer"], "Control+Return uses ordinary delivery even with Command held")
            XCTAssertEqual(conversation.draft, "")
        }
        var failedDeliveries: [String] = []
        conversation.actions.send = { _, _, mode in failedDeliveries.append(mode); throw CodeError(message: "Send failed") }
        editor.insertText("Retry this draft", replacementRange: NSRange(location: NSNotFound, length: 0))
        editor.setSelectedRange(NSRange(location: 5, length: 0))
        try key("\r"); try await settle()
        XCTAssertEqual(failedDeliveries, ["steer"])
        for code: UInt16 in [36, 76] {
            for modifiers: NSEvent.ModifierFlags in [[], .command, .control, [.command, .control]] {
                try key("\r", code: code, modifiers: modifiers, repeating: true)
            }
        }
        try await settle()
        XCTAssertEqual(failedDeliveries, ["steer"], "Held Return or Command-Return must not retry a failed send")
        XCTAssertEqual(conversation.draft, "Retry this draft")
        XCTAssertEqual(editor.selectedRange(), NSRange(location: 5, length: 0))
        try key("\r", modifiers: .command); try await settle()
        XCTAssertEqual(failedDeliveries, ["steer", "queue"], "A fresh key press can still retry with alternate delivery")
        conversation.actions.send = { id, text, mode in sent.append([id, text, mode]) }
        conversation.error = nil
        editor.selectAll(nil); editor.insertText("", replacementRange: NSRange(location: NSNotFound, length: 0))
        let longDraft = (0..<30).map { "Draft line \($0)" }.joined(separator: "\n")
        editor.insertText(longDraft, replacementRange: NSRange(location: NSNotFound, length: 0))
        try await settle()
        XCTAssertGreaterThan(scroll.frame.height, compactHeight + 50)
        XCTAssertLessThanOrEqual(scroll.frame.height - scroll.contentInsets.top - scroll.contentInsets.bottom, 200)
        XCTAssertGreaterThan(editor.frame.height, scroll.contentSize.height, "Long drafts must scroll inside the bounded input")
        XCTAssertTrue(window.firstResponder === editor)
        XCTAssertFalse(editor.isAutomaticQuoteSubstitutionEnabled); XCTAssertFalse(editor.isAutomaticDashSubstitutionEnabled)
        await conversation.open("b"); try await settle()
        XCTAssertEqual(editor.string, ""); XCTAssertFalse(editor.undoManager?.canUndo ?? true)
        editor.insertText("Other draft", replacementRange: NSRange(location: NSNotFound, length: 0))
        editor.breakUndoCoalescing()
        XCTAssertTrue(editor.undoManager?.canUndo ?? false)
        editor.undoManager?.undo(); try await settle()
        XCTAssertEqual(conversation.draft, "")
        editor.insertText("Queue for Claude", replacementRange: NSRange(location: NSNotFound, length: 0))
        try key("\r", modifiers: .command); try await settle()
        XCTAssertEqual(sent.last, ["b", "Queue for Claude", "queue"])
        await conversation.open("a"); try await settle()
        XCTAssertEqual(editor.string, longDraft)
        XCTAssertFalse(editor.undoManager?.canUndo ?? true, "Undo must never restore another thread's message")
        conversation.draft = ""; try await settle()
        XCTAssertEqual(scroll.frame.height, compactHeight, accuracy: 1)
        XCTAssertEqual(editor.convert(editor.textContainerOrigin, to: scroll).y, initialTextOrigin.y, accuracy: 1, "Clearing a long draft must not shift the placeholder vertically")
        let count = sent.count
        for modifiers: NSEvent.ModifierFlags in [[], .control] {
            editor.setMarkedText("候", selectedRange: NSRange(location: 1, length: 0), replacementRange: NSRange(location: NSNotFound, length: 0))
            try key("\r", modifiers: modifiers); try await settle()
            XCTAssertEqual(sent.count, count, "Confirming an input-method candidate must not send the draft")
            editor.unmarkText()
        }
    }
    @MainActor func testCommandKSearchAndNewThreadShortcutsPreserveComposerDraft() async throws {
        _ = NSApplication.shared
        let store = try await HistoryStore(path: ":memory:")
        try await store.write(["projects": [["id": "p", "title": "Native project"]], "threads": [
            ["id": "t", "projectId": "p", "title": "Older transcript", "provider": "codex", "updatedAt": 10],
            ["id": "child", "projectId": "p", "title": "Worker result", "provider": "claude", "parentId": "t", "updatedAt": 20],
        ], "messages": (0..<300).map { ["threadId": "t", "id": "m\($0)", "kind": "assistant", "text": $0 == 0 ? "hiddenneedle" : "Saved message \($0)"] }])
        try await store.write(["messages": [["threadId": "child", "id": "result", "kind": "assistant", "text": "hiddenneedle"]]])
        let navigation = NavigationModel(store: store), conversation = ConversationModel(store: store)
        await navigation.refresh(); await conversation.open("t"); navigation.selectedThreadID = "t"
        conversation.actions.send = { _, _, _ in }
        var created: [String] = []
        conversation.actions.newThread = { project in
            created.append(project)
            try await store.write(["threads": [["id": "new", "projectId": project, "title": "New thread", "provider": "codex", "updatedAt": 30]]])
            return "new"
        }
        conversation.draft = "Keep my unfinished reply"
        XCTAssertFalse(conversation.items.contains { $0.text.contains("hiddenneedle") })
        let window = HeyCodeWindow(navigation: navigation, conversation: conversation)
        window.makeKeyAndOrderFront(nil); defer { window.close() }
        func descendants(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap(descendants) }
        func key(_ target: NSWindow, _ characters: String, code: UInt16, modifiers: NSEvent.ModifierFlags = []) throws {
            let event = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: modifiers, timestamp: 0, windowNumber: target.windowNumber, context: nil, characters: characters, charactersIgnoringModifiers: characters, isARepeat: false, keyCode: code))
            if !modifiers.isEmpty { XCTAssertTrue(target.performKeyEquivalent(with: event)) }
            else { target.sendEvent(event) }
        }
        try await Task.sleep(for: .milliseconds(200))
        let composer = try XCTUnwrap(descendants(try XCTUnwrap(window.contentView)).compactMap { $0 as? NSTextView }.first { $0.accessibilityIdentifier() == "message-composer" })
        for _ in 0..<40 {
            if window.firstResponder === composer { break }
            try await Task.sleep(for: .milliseconds(25))
        }
        XCTAssertTrue(window.firstResponder === composer, "The initial editable conversation should accept typing after its first layout")
        let outline = try XCTUnwrap(descendants(try XCTUnwrap(window.contentView)).compactMap { $0 as? NSOutlineView }.first)
        XCTAssertTrue(window.makeFirstResponder(outline))
        try key(window, "k", code: 40, modifiers: .command)
        try await Task.sleep(for: .milliseconds(250))
        let palette = try XCTUnwrap(window.attachedSheet)
        let field = try XCTUnwrap(palette.firstResponder as? NSTextView)
        field.setMarkedText("候", selectedRange: NSRange(location: 1, length: 0), replacementRange: NSRange(location: NSNotFound, length: 0))
        try key(palette, "\u{1b}", code: 53)
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertTrue(window.attachedSheet === palette, "Escape cancels composition before dismissing commands")
        XCTAssertFalse(field.hasMarkedText())
        field.selectAll(nil); field.insertText("", replacementRange: NSRange(location: NSNotFound, length: 0))
        field.insertText("hiddenneedle", replacementRange: NSRange(location: NSNotFound, length: 0))
        try key(palette, "\r", code: 36)
        XCTAssertTrue(created.isEmpty, "Return during a pending query must not run the previous selected action")
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertNotNil(window.attachedSheet)
        XCTAssertTrue(created.isEmpty)
        let matches: Page<SearchThread> = try await store.call(["op": "searchThreads", "query": "hiddenneedle"])
        XCTAssertEqual(matches.items.map(\.id), ["child", "t"])
        // Edited queries start without a highlight; visit both rows and return to the first.
        try key(palette, "\u{f701}", code: 125)
        try await Task.sleep(for: .milliseconds(20))
        try key(palette, "\u{f701}", code: 125)
        try await Task.sleep(for: .milliseconds(20))
        try key(palette, "\u{f700}", code: 126)
        try await Task.sleep(for: .milliseconds(20))
        try key(palette, "\r", code: 36)
        for _ in 0..<40 {
            if conversation.thread?.id == "child" && window.attachedSheet == nil { break }
            try await Task.sleep(for: .milliseconds(50))
        }
        XCTAssertEqual(conversation.thread?.id, "child")
        XCTAssertNil(window.attachedSheet)
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertFalse(conversation.canSend, "This child has no independently verified resume identity")
        XCTAssertFalse(composer.isEditable)
        XCTAssertFalse(window.firstResponder === composer)
        await conversation.open("t")
        XCTAssertEqual(conversation.draft, "Keep my unfinished reply")
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertTrue(window.makeFirstResponder(composer))
        try key(window, "k", code: 40, modifiers: .command)
        try await Task.sleep(for: .milliseconds(200))
        let reopened = try XCTUnwrap(window.attachedSheet)
        try key(reopened, "\u{1b}", code: 53)
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertNil(window.attachedSheet)
        XCTAssertEqual(conversation.draft, "Keep my unfinished reply")
        XCTAssertTrue(window.firstResponder === composer, "Cancelling search returns to the previous responder")
        XCTAssertTrue(window.makeFirstResponder(outline))
        try key(window, "n", code: 45, modifiers: .command)
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertEqual(created, ["p"])
        XCTAssertEqual(conversation.thread?.id, "new")
        XCTAssertTrue(window.firstResponder === composer, "A new thread must be ready to type into")
        await conversation.open("t")
        XCTAssertEqual(conversation.draft, "Keep my unfinished reply")
        try key(window, "k", code: 40, modifiers: .command)
        try await Task.sleep(for: .milliseconds(250))
        let delayedPalette = try XCTUnwrap(window.attachedSheet)
        let entered = DispatchSemaphore(value: 0), release = DispatchSemaphore(value: 0)
        let held = Task.detached { await store.holdForRaceTest(entered: entered, release: release) }
        defer { release.signal() }
        XCTAssertEqual(entered.wait(timeout: .now() + 2), .success)
        try key(delayedPalette, "\r", code: 36)
        try await Task.sleep(for: .milliseconds(25))
        try key(delayedPalette, "\u{1b}", code: 53)
        release.signal(); await held.value
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertNil(window.attachedSheet); XCTAssertEqual(created, ["p"], "Cancelling a pending project lookup cannot create a chat")
        try key(window, "k", code: 40, modifiers: .command)
        try await Task.sleep(for: .milliseconds(250))
        try key(try XCTUnwrap(window.attachedSheet), "\u{1b}", code: 53)
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertEqual(created, ["p"], "A cancelled lookup cannot leave an action queued for the next dismissal")
        XCTAssertEqual(conversation.draft, "Keep my unfinished reply")
        let enteredOuter = DispatchSemaphore(value: 0), releaseOuter = DispatchSemaphore(value: 0)
        let heldOuter = Task.detached { await store.holdForRaceTest(entered: enteredOuter, release: releaseOuter) }
        defer { releaseOuter.signal() }
        XCTAssertEqual(enteredOuter.wait(timeout: .now() + 2), .success)
        try key(window, "n", code: 45, modifiers: .command)
        try await Task.sleep(for: .milliseconds(25))
        try key(window, "k", code: 40, modifiers: .command)
        try await Task.sleep(for: .milliseconds(200))
        try key(try XCTUnwrap(window.attachedSheet), "\u{1b}", code: 53)
        try await Task.sleep(for: .milliseconds(250))
        releaseOuter.signal(); await heldOuter.value
        try await Task.sleep(for: .milliseconds(250))
        XCTAssertNil(window.attachedSheet); XCTAssertEqual(created, ["p"], "Opening and cancelling commands invalidates the earlier global new-thread lookup")
    }
    @MainActor func testNewThreadProjectPickerShortcutsPreserveDraftAndDistinguishScope() async throws {
        _ = NSApplication.shared
        let store = try await HistoryStore(path: ":memory:")
        try await store.write(["projects": [["id": "a", "title": "Alpha"], ["id": "z", "title": "Zulu"]], "threads": [["id": "original", "projectId": "z", "title": "Original chat", "provider": "codex"]]])
        let navigation = NavigationModel(store: store), conversation = ConversationModel(store: store)
        await navigation.refresh()
        let filtered = try XCTUnwrap(navigation.groups.first?.project)
        await navigation.refresh(project: filtered); navigation.selectedThreadID = "original"; await conversation.open("original")
        conversation.actions.send = { _, _, _ in }; conversation.draft = "Keep my draft and selection"
        var created: [String] = []
        conversation.actions.newThread = { project in
            created.append(project)
            let id = "new-\(created.count)"
            try await store.write(["threads": [["id": id, "projectId": project, "title": "New chat", "provider": "codex"]]])
            return id
        }
        let window = HeyCodeWindow(navigation: navigation, conversation: conversation)
        window.makeKeyAndOrderFront(nil); defer { window.close() }
        func descendants(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap(descendants) }
        func settle() async throws { try await Task.sleep(for: .milliseconds(240)); window.contentView?.layoutSubtreeIfNeeded() }
        func waitForCreation(_ count: Int) async throws {
            for _ in 0..<60 {
                if conversation.thread?.id == "new-\(count)", !conversation.loading, !navigation.creatingThread, window.attachedSheet == nil { return }
                try await Task.sleep(for: .milliseconds(25))
            }
            XCTAssertEqual(conversation.thread?.id, "new-\(count)")
        }
        func key(_ target: NSWindow, _ characters: String, code: UInt16, modifiers: NSEvent.ModifierFlags = []) throws {
            let event = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: modifiers, timestamp: 0, windowNumber: target.windowNumber, context: nil, characters: characters, charactersIgnoringModifiers: characters.lowercased(), isARepeat: false, keyCode: code))
            if modifiers.contains(.command) { XCTAssertTrue(target.performKeyEquivalent(with: event)) }
            else { target.sendEvent(event) }
        }
        try await settle()
        let content = try XCTUnwrap(window.contentView)
        let editor = try XCTUnwrap(descendants(content).compactMap { $0 as? NSTextView }.first { $0.accessibilityIdentifier() == "message-composer" })
        XCTAssertTrue(window.makeFirstResponder(editor)); editor.setSelectedRange(NSRange(location: 5, length: 2))
        try key(window, "O", code: 31, modifiers: [.command, .shift]); try await settle()
        var sheet = try XCTUnwrap(window.attachedSheet)
        for _ in 0..<40 {
            if sheet.contentView?.bounds.height == 231 { break }
            try await Task.sleep(for: .milliseconds(25))
        }
        XCTAssertEqual(try XCTUnwrap(sheet.contentView).bounds.height, 231, accuracy: 2, "Short project lists fit their rows instead of filling the height cap")
        let frame = try XCTUnwrap(sheet.contentView?.superview)
        frame.layoutSubtreeIfNeeded(); sheet.displayIfNeeded()
        let bitmap = try XCTUnwrap(frame.bitmapImageRepForCachingDisplay(in: frame.bounds))
        frame.cacheDisplay(in: frame.bounds, to: bitmap)
        XCTAssertLessThan(try XCTUnwrap(bitmap.colorAt(x: 0, y: 0)).alphaComponent, 0.05, "The native sheet has no square backing outside the rounded surface")
        XCTAssertLessThan(try XCTUnwrap(bitmap.colorAt(x: bitmap.pixelsWide - 1, y: 0)).alphaComponent, 0.05)
        XCTAssertTrue(created.isEmpty, "Cmd+Shift+O uses the same global project chooser as Cmd+N, even under a single project filter")
        XCTAssertEqual(conversation.draft, "Keep my draft and selection")
        XCTAssertTrue(sheet.firstResponder is NSTextView)
        try key(sheet, "\u{7f}", code: 51); try await settle()
        let mainSearch = try XCTUnwrap(sheet.firstResponder as? NSTextView)
        mainSearch.insertText("New thread", replacementRange: NSRange(location: NSNotFound, length: 0)); try await settle()
        try key(sheet, "\r", code: 36); try await settle()
        XCTAssertTrue(created.isEmpty, "New thread in Cmd+K enters the project submenu")
        XCTAssertEqual((sheet.firstResponder as? NSTextView)?.string, "")
        try key(sheet, "\u{1b}", code: 53); try await settle()
        XCTAssertNil(window.attachedSheet); XCTAssertTrue(window.firstResponder === editor)
        XCTAssertEqual(conversation.draft, "Keep my draft and selection"); XCTAssertEqual(editor.selectedRange(), NSRange(location: 5, length: 2))

        try key(window, "n", code: 45, modifiers: .command); try await settle()
        sheet = try XCTUnwrap(window.attachedSheet)
        // The first Down must highlight the first row, rather than skipping the current project.
        try key(sheet, "\u{f701}", code: 125); try key(sheet, "\r", code: 36); try await waitForCreation(1); try await settle()
        XCTAssertEqual(created, ["z"]); XCTAssertEqual(conversation.thread?.projectId, "z")
        XCTAssertEqual(navigation.selectedProject?.id, "a"); XCTAssertNil(window.attachedSheet)
        XCTAssertTrue(window.firstResponder === editor); XCTAssertEqual(conversation.draft, "")
        navigation.selectedThreadID = "original"; await conversation.open("original"); try await settle()
        XCTAssertEqual(conversation.draft, "Keep my draft and selection")

        try key(window, "N", code: 45, modifiers: [.command, .shift]); try await waitForCreation(2); try await settle()
        XCTAssertEqual(created, ["z", "z"], "Cmd+Shift+N uses the active chat rather than the project filter")
        XCTAssertNil(window.attachedSheet); XCTAssertEqual(navigation.selectedProject?.id, "a")
        navigation.selectedThreadID = "original"; await conversation.open("original"); try await settle()
        try key(window, "n", code: 45, modifiers: .command); try await settle()
        sheet = try XCTUnwrap(window.attachedSheet)
        let search = try XCTUnwrap(sheet.firstResponder as? NSTextView)
        search.insertText("Alpha", replacementRange: NSRange(location: NSNotFound, length: 0))
        try key(sheet, "\r", code: 36)
        XCTAssertEqual(created.count, 2, "Return cannot activate the prior project while search is pending")
        try await settle()
        XCTAssertEqual(try XCTUnwrap(sheet.contentView).bounds.height, 183, accuracy: 2, "The picker shrinks around a single matching project")
        try key(sheet, "\r", code: 36); try await waitForCreation(3); try await settle()
        XCTAssertEqual(created, ["z", "z", "a"]); XCTAssertEqual(conversation.thread?.projectId, "a")
        navigation.selectedThreadID = "original"; await conversation.open("original"); try await settle()

        let split = try XCTUnwrap(descendants(content).compactMap { $0 as? NSSplitView }.first)
        let sidebar = try XCTUnwrap(split.arrangedSubviews.first)
        let point = sidebar.convert(NSPoint(x: sidebar.bounds.maxX - 22, y: sidebar.isFlipped ? 68 : sidebar.bounds.maxY - 68), to: nil)
        func mouse(_ type: NSEvent.EventType, modifiers: NSEvent.ModifierFlags = []) throws -> NSEvent {
            try XCTUnwrap(NSEvent.mouseEvent(with: type, location: point, modifierFlags: modifiers, timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: type == .leftMouseDown ? 1 : 0))
        }
        NSApp.postEvent(try mouse(.leftMouseUp), atStart: true); window.sendEvent(try mouse(.leftMouseDown))
        if let up = NSApp.nextEvent(matching: .leftMouseUp, until: Date(), inMode: .default, dequeue: true) { window.sendEvent(up) }
        try await waitForCreation(4); try await settle()
        XCTAssertEqual(created, ["z", "z", "a", "a"], "The toolbar uses the explicit project filter")
        XCTAssertNil(window.attachedSheet)
        navigation.selectedThreadID = "original"; await conversation.open("original"); try await settle()
        NSApp.postEvent(try mouse(.leftMouseUp, modifiers: .shift), atStart: true); window.sendEvent(try mouse(.leftMouseDown, modifiers: .shift))
        if let up = NSApp.nextEvent(matching: .leftMouseUp, until: Date(), inMode: .default, dequeue: true) { window.sendEvent(up) }
        try await waitForCreation(5)
        XCTAssertEqual(created, ["z", "z", "a", "a", "z"], "Shift-click follows the active conversation")
        navigation.selectedThreadID = "original"; await conversation.open("original"); try await settle()
        try key(window, "n", code: 45, modifiers: .command); try await settle()
        try key(try XCTUnwrap(window.attachedSheet), "N", code: 45, modifiers: [.command, .shift])
        try await waitForCreation(6)
        XCTAssertEqual(created, ["z", "z", "a", "a", "z", "z"], "The current-project shortcut also works while the picker owns keyboard focus")
        XCTAssertNil(window.attachedSheet)
        await conversation.open("original"); XCTAssertEqual(conversation.draft, "Keep my draft and selection")
    }
    @MainActor func testSidebarFullTextSearchKeyboardAndClearPreserveDraft() async throws {
        _ = NSApplication.shared
        let store = try await HistoryStore(path: ":memory:")
        try await store.write(["projects": [["id": "p", "title": "Project"]], "threads": [
            ["id": "root", "projectId": "p", "title": "Original", "provider": "codex", "updatedAt": 1],
            ["id": "child", "projectId": "p", "title": "Worker", "provider": "claude", "parentId": "root", "status": "running", "updatedAt": 2],
            ["id": "child2", "projectId": "p", "title": "Other worker", "provider": "claude", "parentId": "root", "updatedAt": 0],
        ], "messages": [["threadId": "child", "id": "m", "kind": "assistant", "text": "archivedneedle focusword"], ["threadId": "child2", "id": "m", "kind": "assistant", "text": "archivedneedle"]]])
        let navigation = NavigationModel(store: store), conversation = ConversationModel(store: store)
        await navigation.refresh(); await conversation.open("root"); navigation.selectedThreadID = "root"
        conversation.actions.send = { _, _, _ in }; conversation.draft = "Unfinished reply"
        let window = HeyCodeWindow(navigation: navigation, conversation: conversation)
        window.makeKeyAndOrderFront(nil); defer { window.close() }
        func descendants(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap(descendants) }
        func settle() async throws { try await Task.sleep(for: .milliseconds(220)); window.contentView?.layoutSubtreeIfNeeded() }
        func key(_ characters: String, code: UInt16) throws {
            window.sendEvent(try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: window.windowNumber, context: nil, characters: characters, charactersIgnoringModifiers: characters, isARepeat: false, keyCode: code)))
        }
        try await settle()
        let content = try XCTUnwrap(window.contentView)
        let field = try XCTUnwrap(descendants(content).compactMap { $0 as? NSTextField }.first { $0.accessibilityIdentifier() == "sidebar-search" })
        XCTAssertEqual(field.font?.pointSize, 14)
        XCTAssertTrue(window.makeFirstResponder(field))
        let editor = try XCTUnwrap(window.firstResponder as? NSTextView)
        editor.insertText("Project", replacementRange: NSRange(location: NSNotFound, length: 0)); try await settle()
        let initialTable = try XCTUnwrap(descendants(content).compactMap { $0 as? NSTableView }.first { $0.accessibilityIdentifier() == "sidebar-search-results" })
        let searchCell = try XCTUnwrap(initialTable.view(atColumn: 0, row: 0, makeIfNecessary: true) as? NSTableCellView)
        let searchTitle = try XCTUnwrap(searchCell.textField)
        XCTAssertEqual(searchCell.convert(searchTitle.alignmentRect(forFrame: searchTitle.frame), to: content).minX, 44, accuracy: 1)
        let activeRow = try XCTUnwrap(initialTable.rowView(atRow: 1, makeIfNecessary: true) as? SidebarRow)
        XCTAssertEqual(navigation.searchResults.map(\.id), ["child", "root", "child2"])
        XCTAssertTrue(activeRow.isCurrent)
        XCTAssertEqual(activeRow.interiorBackgroundStyle, .emphasized)
        XCTAssertEqual(searchTitle.font, .systemFont(ofSize: 14), "An inactive running conversation keeps regular weight")
        let currentTitle = try XCTUnwrap((initialTable.view(atColumn: 0, row: 1, makeIfNecessary: true) as? NSTableCellView)?.textField)
        XCTAssertEqual(currentTitle.font, .systemFont(ofSize: 14, weight: .medium), "The current conversation remains emphasized regardless of status")
        try key("\u{f700}", code: 126); try await settle()
        XCTAssertEqual(initialTable.selectedRow, 2, "Up wraps from the first result to the last")
        XCTAssertTrue(activeRow.isCurrent, "Keyboard highlight does not remove the current conversation's fill")
        try key("\u{f701}", code: 125); try await settle()
        XCTAssertEqual(initialTable.selectedRow, 0, "Down wraps from the last result to the first")
        let searchRevision = navigation.searchResultsRevision
        navigation.selectedThreadID = "child2"; try await settle()
        XCTAssertFalse(activeRow.isCurrent)
        XCTAssertEqual(currentTitle.font, .systemFont(ofSize: 14), "Changing the current conversation refreshes its weight without reloading results")
        XCTAssertTrue((initialTable.rowView(atRow: 2, makeIfNecessary: true) as? SidebarRow)?.isCurrent == true)
        XCTAssertEqual(navigation.searchResultsRevision, searchRevision, "Current-row styling must not query or reload the result list")
        navigation.selectedThreadID = "root"; editor.selectAll(nil)
        editor.insertText("archivedneedle", replacementRange: NSRange(location: NSNotFound, length: 0))
        try key("\r", code: 36)
        XCTAssertEqual(conversation.thread?.id, "root", "Pending queries cannot open old results")
        try await settle()
        XCTAssertEqual(navigation.searchResults.map(\.id), ["child", "child2"])
        let table = try XCTUnwrap(descendants(content).compactMap { $0 as? NSTableView }.first { $0.accessibilityIdentifier() == "sidebar-search-results" })
        XCTAssertEqual(table.numberOfRows, 2)
        XCTAssertTrue(window.firstResponder === editor)
        try key("\u{f701}", code: 125)
        XCTAssertEqual(conversation.thread?.id, "root", "Arrow navigation must not open a conversation")
        try await settle()
        XCTAssertEqual(table.selectedRow, 1)
        editor.selectAll(nil); editor.insertText("archivedneedle focusword", replacementRange: NSRange(location: NSNotFound, length: 0))
        try await settle()
        XCTAssertEqual(table.numberOfRows, 1)
        XCTAssertEqual(table.selectedRow, 0, "Narrowing results must repair selection even when the first ID is unchanged")
        try key("\r", code: 36); try await settle()
        XCTAssertEqual(conversation.thread?.id, "child")
        XCTAssertEqual(navigation.search, "", "Opening a result clears search and restores the catalog")
        let composer = try XCTUnwrap(descendants(content).compactMap { $0 as? NSTextView }.first { $0.accessibilityIdentifier() == "message-composer" })
        XCTAssertFalse(conversation.canSend, "Unverified subagents remain read-only when opened from search")
        XCTAssertFalse(composer.isEditable)
        XCTAssertFalse(window.firstResponder === composer)
        await conversation.open("root"); XCTAssertEqual(conversation.draft, "Unfinished reply")
        XCTAssertTrue(window.makeFirstResponder(field))
        editor.insertText("archivedneedle", replacementRange: NSRange(location: NSNotFound, length: 0)); try await settle()
        XCTAssertEqual(navigation.search, "archivedneedle")
        try key("\u{1b}", code: 53); try await settle()
        XCTAssertEqual(navigation.search, "")
        XCTAssertEqual(navigation.groups.first?.threads.map(\.thread.id), ["root"])
        XCTAssertEqual(conversation.draft, "Unfinished reply")
        XCTAssertTrue(window.firstResponder is NSTextView)
        editor.insertText("archivedneedle", replacementRange: NSRange(location: NSNotFound, length: 0)); try await settle()
        let returnedTable = try XCTUnwrap(descendants(content).compactMap { $0 as? NSTableView }.first { $0.accessibilityIdentifier() == "sidebar-search-results" })
        let resultCell = try XCTUnwrap(returnedTable.view(atColumn: 0, row: 0, makeIfNecessary: true))
        XCTAssertTrue(resultCell.accessibilityPerformPress())
        try await settle()
        XCTAssertEqual(navigation.search, "", "Pressing a result uses the same search dismissal as Return")
        XCTAssertEqual(conversation.thread?.id, "child")
        XCTAssertFalse(conversation.canSend)
        XCTAssertFalse(composer.isEditable)
        XCTAssertFalse(window.firstResponder === composer)
    }
    @MainActor func testSidebarSearchPagesWithoutOpeningAThreadOrLosingTypingFocus() async throws {
        _ = NSApplication.shared
        let store = try await HistoryStore(path: ":memory:")
        try await store.write(["projects": [["id": "p", "title": "Project"]], "threads": (0..<180).map { ["id": "t\($0)", "projectId": "p", "title": "Match \($0)", "provider": "codex", "updatedAt": 180 - $0] as [String: Any] }])
        let navigation = NavigationModel(store: store), conversation = ConversationModel(store: store)
        await navigation.refresh(); await conversation.open("t0"); navigation.selectedThreadID = "t0"
        let window = HeyCodeWindow(navigation: navigation, conversation: conversation)
        window.makeKeyAndOrderFront(nil); defer { window.close() }
        func descendants(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap(descendants) }
        func settle() async throws { try await Task.sleep(for: .milliseconds(220)); window.contentView?.layoutSubtreeIfNeeded() }
        func enter() throws {
            window.sendEvent(try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: window.windowNumber, context: nil, characters: "\r", charactersIgnoringModifiers: "\r", isARepeat: false, keyCode: 36)))
        }
        try await settle()
        let content = try XCTUnwrap(window.contentView)
        let field = try XCTUnwrap(descendants(content).compactMap { $0 as? NSTextField }.first { $0.accessibilityIdentifier() == "sidebar-search" })
        XCTAssertTrue(window.makeFirstResponder(field))
        let editor = try XCTUnwrap(window.firstResponder as? NSTextView)
        editor.insertText("Match", replacementRange: NSRange(location: NSNotFound, length: 0)); try await settle()
        let table = try XCTUnwrap(descendants(content).compactMap { $0 as? NSTableView }.first { $0.accessibilityIdentifier() == "sidebar-search-results" })
        XCTAssertEqual(table.numberOfRows, 81)
        func arrow(_ down: Bool) throws {
            window.sendEvent(try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: window.windowNumber, context: nil, characters: down ? "\u{f701}" : "\u{f700}", charactersIgnoringModifiers: down ? "\u{f701}" : "\u{f700}", isARepeat: false, keyCode: down ? 125 : 126)))
        }
        for _ in 0..<80 { try arrow(true) }
        try await settle()
        XCTAssertEqual(table.selectedRow, 80, "Consecutive keys before rendering must reach More without losing steps")
        XCTAssertEqual(navigation.searchResults.count, 80, "Highlighting More must not fetch its page")
        try arrow(true); try await settle()
        XCTAssertEqual(table.selectedRow, 0, "Down wraps through More to the first result")
        try arrow(false)
        try enter(); try await settle()
        XCTAssertEqual(table.numberOfRows, 161)
        XCTAssertEqual(table.selectedRow, 80, "Paging highlights the first new result without opening it")
        XCTAssertEqual(conversation.thread?.id, "t0")
        XCTAssertTrue(window.firstResponder === editor)
        table.scrollRowToVisible(160); try await settle()
        let button = try XCTUnwrap(table.view(atColumn: 0, row: 160, makeIfNecessary: false) as? NSButton)
        button.performClick(nil); try await settle()
        XCTAssertEqual(table.numberOfRows, 180)
        XCTAssertEqual(table.selectedRow, 160)
        XCTAssertFalse(navigation.hasMoreSearchResults)
        XCTAssertEqual(conversation.thread?.id, "t0")
        XCTAssertTrue(window.firstResponder === editor)
    }
    @MainActor func testSidebarProjectHeadersAlignAndToggleFromTitleAndTrailingDisclosure() async throws {
        _ = NSApplication.shared
        let store = try await HistoryStore(path: ":memory:")
        try await store.write(["projects": [["id": "a", "title": "Alpha"], ["id": "b", "title": "Beta"]], "threads": (0..<3).map { ["id": "t\($0)", "projectId": $0 < 2 ? "a" : "b", "title": "Thread \($0)", "provider": "codex", "status": "completed", "updatedAt": 3 - $0] as [String: Any] }])
        let navigation = NavigationModel(store: store), conversation = ConversationModel(store: store)
        await navigation.refresh(); navigation.selectedThreadID = "t0"
        let window = HeyCodeWindow(navigation: navigation, conversation: conversation)
        window.makeKeyAndOrderFront(nil); defer { window.close() }
        func descendants(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap(descendants) }
        func settle() async throws { try await Task.sleep(for: .milliseconds(150)); window.contentView?.layoutSubtreeIfNeeded() }
        try await settle()
        let content = try XCTUnwrap(window.contentView)
        let outline = try XCTUnwrap(descendants(content).compactMap { $0 as? NSOutlineView }.first)
        XCTAssertEqual(outline.frameOfCell(atColumn: 0, row: 0).height, 32)
        XCTAssertEqual(outline.frameOfCell(atColumn: 0, row: 1).height, 36)
        XCTAssertEqual(outline.frameOfCell(atColumn: 0, row: 3).height, 32)
        XCTAssertEqual(outline.frameOfCell(atColumn: 0, row: 3).minY - outline.rect(ofRow: 3).minY, 8, "Later project headers include an eight-point group gap")
        XCTAssertEqual(outline.intercellSpacing.height, 1)
        let project = try XCTUnwrap(outline.view(atColumn: 0, row: 0, makeIfNecessary: false) as? NSTableCellView)
        let selected = try XCTUnwrap(outline.view(atColumn: 0, row: 1, makeIfNecessary: false) as? NSTableCellView)
        let quiet = try XCTUnwrap(outline.view(atColumn: 0, row: 2, makeIfNecessary: false) as? NSTableCellView)
        let projectTitle = try XCTUnwrap(project.textField), selectedTitle = try XCTUnwrap(selected.textField)
        XCTAssertEqual(project.convert(projectTitle.alignmentRect(forFrame: projectTitle.frame), to: content).minX, 44, accuracy: 1)
        XCTAssertEqual(selected.convert(selectedTitle.alignmentRect(forFrame: selectedTitle.frame), to: content).minX, 44, accuracy: 1)
        let icon = try XCTUnwrap(project.imageView)
        XCTAssertEqual(icon.convert(icon.bounds, to: content).minX, 18, accuracy: 1)
        XCTAssertEqual(icon.bounds.size, NSSize(width: 16, height: 16))
        XCTAssertEqual(selectedTitle.textColor?.alphaComponent, 1)
        XCTAssertEqual(quiet.textField?.textColor?.alphaComponent ?? 0, 0.75, accuracy: 0.01)
        func click(_ point: NSPoint) throws {
            func mouse(_ type: NSEvent.EventType) throws -> NSEvent {
                try XCTUnwrap(NSEvent.mouseEvent(with: type, location: point, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: type == .leftMouseDown ? 1 : 0))
            }
            NSApp.postEvent(try mouse(.leftMouseUp), atStart: true)
            window.sendEvent(try mouse(.leftMouseDown))
        }
        try click(projectTitle.convert(NSPoint(x: 10, y: 10), to: nil)); try await settle()
        XCTAssertFalse(outline.isItemExpanded(navigation.groups[0]))
        XCTAssertTrue(window.firstResponder === outline, "Clicking the project title must move keyboard navigation into the sidebar")
        XCTAssertEqual(outline.numberOfRows, 3)
        let disclosure = outline.frameOfOutlineCell(atRow: 0)
        XCTAssertEqual(disclosure.maxX, outline.bounds.maxX - 10, accuracy: 1)
        try click(outline.convert(NSPoint(x: disclosure.midX, y: disclosure.midY), to: nil)); try await settle()
        XCTAssertTrue(outline.isItemExpanded(navigation.groups[0]))
        XCTAssertEqual(outline.numberOfRows, 5)
        XCTAssertEqual(navigation.selectedThreadID, "t0", "Toggling projects must preserve the active conversation")
        XCTAssertTrue((outline.item(atRow: outline.selectedRow) as? ProjectGroup) === navigation.groups[0], "Toggling a project keeps keyboard focus on its header")
        let activeRow = try XCTUnwrap(outline.rowView(atRow: 1, makeIfNecessary: false) as? SidebarRow)
        XCTAssertTrue(activeRow.isCurrent, "Reopening a project restores the active thread fill independently of focused header")
    }
    @MainActor func testProjectRowNewThreadTargetsProjectAndPreservesDraftWithKeyboardAndPointer() async throws {
        _ = NSApplication.shared
        let store = try await HistoryStore(path: ":memory:")
        try await store.write(["projects": [["id": "a", "title": "Alpha"], ["id": "b", "title": "Beta"]], "threads": [["id": "original", "projectId": "a", "title": "Original chat", "provider": "codex"]]])
        let navigation = NavigationModel(store: store), conversation = ConversationModel(store: store)
        await navigation.refresh(); navigation.selectedThreadID = "original"; await conversation.open("original")
        conversation.actions.send = { _, _, _ in }; conversation.draft = "Keep the original draft"
        var projects: [String] = [], pending: CheckedContinuation<Void, Never>?, reject = true
        conversation.actions.newThread = { project in
            projects.append(project)
            await withCheckedContinuation { pending = $0 }
            if reject { throw CodeError(message: "Creation unavailable") }
            try await store.write(["threads": [["id": "created", "projectId": project, "title": "Created chat", "provider": "codex"]]])
            return "created"
        }
        let window = HeyCodeWindow(navigation: navigation, conversation: conversation)
        window.makeKeyAndOrderFront(nil); defer { pending?.resume(); window.close() }
        func descendants(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap(descendants) }
        func settle() async throws { try await Task.sleep(for: .milliseconds(180)); window.contentView?.layoutSubtreeIfNeeded() }
        func key(_ characters: String, code: UInt16, modifiers: NSEvent.ModifierFlags = []) throws {
            let event = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: modifiers, timestamp: 0, windowNumber: window.windowNumber, context: nil, characters: characters, charactersIgnoringModifiers: characters, isARepeat: false, keyCode: code))
            window.sendEvent(event)
        }
        try await settle()
        let content = try XCTUnwrap(window.contentView)
        let outline = try XCTUnwrap(descendants(content).compactMap { $0 as? NSOutlineView }.first)
        func action(_ project: String) throws -> NSButton {
            try XCTUnwrap(descendants(outline).compactMap { $0 as? NSButton }.first { $0.accessibilityIdentifier() == "project-new-thread-\(project)" })
        }
        let group = try XCTUnwrap(navigation.groups.first { $0.project.id == "b" })
        let row = outline.row(forItem: group), button = try action("b")
        XCTAssertEqual(button.frame.size, NSSize(width: 24, height: 24))
        XCTAssertEqual(button.image?.size, NSSize(width: 14, height: 14))
        XCTAssertEqual(button.convert(button.bounds, to: outline).maxX, outline.bounds.maxX - 24, accuracy: 1)
        XCTAssertEqual(button.convert(button.bounds, to: outline).midY, outline.frameOfCell(atColumn: 0, row: row).midY, accuracy: 1)
        XCTAssertEqual(button.accessibilityLabel(), "New thread in Beta")
        XCTAssertFalse(button.isHidden, "Hover actions remain available to accessibility and keyboard navigation")
        XCTAssertTrue(window.makeFirstResponder(outline)); outline.selectRowIndexes(IndexSet(integer: row), byExtendingSelection: false)
        try key("\t", code: 48); try await settle()
        XCTAssertTrue(window.firstResponder === button, "Tab from the project header reaches its action")
        try key("\u{19}", code: 48, modifiers: .shift); try await settle()
        XCTAssertTrue(window.firstResponder === outline)
        XCTAssertEqual(outline.selectedRow, row)
        outline.selectRowIndexes(IndexSet(integer: 0), byExtendingSelection: false); XCTAssertTrue(window.makeFirstResponder(button))
        try key("\u{19}", code: 48, modifiers: .shift); try await settle()
        XCTAssertTrue(window.firstResponder === outline); XCTAssertEqual(outline.selectedRow, row, "Backtab returns to the action's own project")
        try key("\t", code: 48); try key(" ", code: 49); try await settle()
        XCTAssertEqual(projects, ["b"]); XCTAssertTrue(navigation.creatingThread)
        XCTAssertFalse(try action("a").isEnabled); XCTAssertFalse(try action("b").isEnabled)
        try action("a").performClick(nil); try key("\r", code: 36); try await settle()
        XCTAssertEqual(projects, ["b"], "Pending creation disables every project action")
        pending?.resume(); pending = nil; try await settle()
        XCTAssertEqual(navigation.error, "Creation unavailable"); XCTAssertEqual(conversation.thread?.id, "original")
        XCTAssertEqual(conversation.draft, "Keep the original draft"); XCTAssertTrue(try action("b").isEnabled)
        reject = false
        let point = button.convert(NSPoint(x: 12, y: 12), to: nil)
        func mouse(_ type: NSEvent.EventType) throws -> NSEvent {
            try XCTUnwrap(NSEvent.mouseEvent(with: type, location: point, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: type == .leftMouseDown ? 1 : 0))
        }
        NSApp.postEvent(try mouse(.leftMouseUp), atStart: true); window.sendEvent(try mouse(.leftMouseDown)); try await settle()
        XCTAssertEqual(projects, ["b", "b"])
        pending?.resume(); pending = nil; try await settle()
        XCTAssertNil(navigation.selectedProject, "The project action preserves the sidebar scope")
        XCTAssertEqual(conversation.thread?.id, "created"); XCTAssertEqual(conversation.thread?.projectId, "b")
        XCTAssertEqual(conversation.draft, "")
        XCTAssertEqual((window.firstResponder as? NSTextView)?.accessibilityIdentifier(), "message-composer")
        XCTAssertTrue(outline.isItemExpanded(group), "Clicking the action must not toggle the header")
        XCTAssertEqual(group.threads.map(\.thread.id), ["created"])
        await conversation.open("original"); XCTAssertEqual(conversation.draft, "Keep the original draft")
        let threadRow = outline.row(forItem: try XCTUnwrap(group.threads.first))
        let threadCell = try XCTUnwrap(outline.view(atColumn: 0, row: threadRow, makeIfNecessary: true))
        XCTAssertFalse(descendants(threadCell).contains { $0 is NSButton }, "Thread cells never inherit project actions")
    }
    @MainActor func testSidebarBrowsingRetainsFocusUntilThreadActivation() async throws {
        _ = NSApplication.shared
        let store = try await HistoryStore(path: ":memory:")
        try await store.write(["projects": [["id": "p", "title": "Project"]], "threads": (0..<3).map { ["id": "t\($0)", "projectId": "p", "title": "Thread \($0)", "provider": "codex", "updatedAt": 3 - $0] as [String: Any] }])
        let navigation = NavigationModel(store: store), conversation = ConversationModel(store: store)
        conversation.actions.send = { _, _, _ in }
        await navigation.refresh(); await conversation.open("t0"); navigation.selectedThreadID = "t0"
        conversation.draft = "Keep the original draft"
        let window = HeyCodeWindow(navigation: navigation, conversation: conversation)
        window.makeKeyAndOrderFront(nil); defer { window.close() }
        func descendants(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap(descendants) }
        func settle() async throws { try await Task.sleep(for: .milliseconds(150)) }
        try await settle()
        let views = descendants(try XCTUnwrap(window.contentView))
        let outline = try XCTUnwrap(views.compactMap { $0 as? NSOutlineView }.first)
        let editor = try XCTUnwrap(views.compactMap { $0 as? NSTextView }.first { $0.accessibilityIdentifier() == "message-composer" })
        XCTAssertTrue(window.makeFirstResponder(outline))
        for id in ["t1", "t2"] {
            let down = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: window.windowNumber, context: nil, characters: "\u{f701}", charactersIgnoringModifiers: "\u{f701}", isARepeat: false, keyCode: 125))
            window.sendEvent(down); try await settle()
            XCTAssertEqual((outline.item(atRow: outline.selectedRow) as? ThreadNode)?.thread.id, id)
            XCTAssertEqual(conversation.thread?.id, "t0", "Arrow navigation only moves keyboard focus")
            XCTAssertEqual(navigation.selectedThreadID, "t0")
            XCTAssertEqual(conversation.draft, "Keep the original draft")
            XCTAssertTrue(window.firstResponder === outline, "Arrow browsing must not move focus into the conversation")
        }
        let enter = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: window.windowNumber, context: nil, characters: "\r", charactersIgnoringModifiers: "\r", isARepeat: false, keyCode: 36))
        window.sendEvent(enter); try await settle()
        XCTAssertEqual(conversation.thread?.id, "t2"); XCTAssertEqual(navigation.selectedThreadID, "t2")
        XCTAssertTrue(window.firstResponder === editor)
        editor.insertText("Keep this selection", replacementRange: NSRange(location: NSNotFound, length: 0))
        editor.setSelectedRange(NSRange(location: 5, length: 4))
        await conversation.refreshLatest(); try await settle()
        XCTAssertTrue(window.firstResponder === editor)
        XCTAssertEqual(editor.selectedRange(), NSRange(location: 5, length: 4))
        XCTAssertTrue(window.makeFirstResponder(outline))
        await conversation.refreshLatest(); try await settle()
        XCTAssertTrue(window.firstResponder === outline, "Background refreshes must not steal keyboard focus")
        conversation.actions.send = nil
        window.sendEvent(enter); try await settle()
        XCTAssertFalse(editor.isEditable)
        XCTAssertTrue(window.firstResponder === outline, "A read-only conversation must not take input focus")
        await conversation.open("t0")
        XCTAssertEqual(conversation.draft, "Keep the original draft")
    }
    @MainActor func testSidebarKeyboardTraversesHeadersAndPreservesFocusedIDsAcrossRefresh() async throws {
        _ = NSApplication.shared
        let store = try await HistoryStore(path: ":memory:")
        try await store.write(["projects": [["id": "a", "title": "Alpha"], ["id": "b", "title": "Beta"]], "threads": [
            ["id": "t0", "projectId": "a", "title": "Original", "provider": "codex", "updatedAt": 2],
            ["id": "t1", "projectId": "a", "title": "Other", "provider": "codex", "updatedAt": 1],
            ["id": "t2", "projectId": "b", "title": "Another project", "provider": "claude", "updatedAt": 1],
        ]])
        let navigation = NavigationModel(store: store), conversation = ConversationModel(store: store)
        conversation.actions.send = { _, _, _ in }
        await navigation.refresh(); await conversation.open("t0"); navigation.selectedThreadID = "t0"
        conversation.draft = "Keep this unsent reply"
        let window = HeyCodeWindow(navigation: navigation, conversation: conversation)
        window.makeKeyAndOrderFront(nil); defer { window.close() }
        func descendants(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap(descendants) }
        func settle() async throws { try await Task.sleep(for: .milliseconds(150)); window.contentView?.layoutSubtreeIfNeeded() }
        try await settle()
        let views = descendants(try XCTUnwrap(window.contentView))
        let outline = try XCTUnwrap(views.compactMap { $0 as? NSOutlineView }.first)
        let editor = try XCTUnwrap(views.compactMap { $0 as? NSTextView }.first { $0.accessibilityIdentifier() == "message-composer" })
        func key(_ characters: String, code: UInt16) async throws {
            window.sendEvent(try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: window.windowNumber, context: nil, characters: characters, charactersIgnoringModifiers: characters, isARepeat: false, keyCode: code)))
            try await settle()
        }
        func assertBrowsing() {
            XCTAssertEqual(conversation.thread?.id, "t0"); XCTAssertEqual(navigation.selectedThreadID, "t0")
            XCTAssertEqual(conversation.draft, "Keep this unsent reply")
            XCTAssertTrue(window.firstResponder === outline, "Moving through sidebar rows must leave focus in the sidebar")
        }
        XCTAssertTrue(window.makeFirstResponder(outline))
        try await settle()
        XCTAssertTrue((outline.rowView(atRow: outline.selectedRow, makeIfNecessary: false) as? SidebarRow)?.showsKeyboardFocus == true, "Entering the outline must show focus before the first arrow key")
        try await key("\u{f729}", code: 115)
        XCTAssertEqual((outline.item(atRow: outline.selectedRow) as? ProjectGroup)?.project.id, "a", "Home includes the first project header")
        try await key("\u{f702}", code: 123)
        XCTAssertFalse(outline.isItemExpanded(navigation.groups[0]))
        XCTAssertEqual((outline.item(atRow: outline.selectedRow) as? ProjectGroup)?.project.id, "a")
        try await key("\u{f703}", code: 124)
        XCTAssertTrue(outline.isItemExpanded(navigation.groups[0]))
        XCTAssertEqual((outline.item(atRow: outline.selectedRow) as? ProjectGroup)?.project.id, "a", "Right expands a closed project while retaining header focus")
        try await key("\u{f703}", code: 124)
        XCTAssertEqual((outline.item(atRow: outline.selectedRow) as? ThreadNode)?.thread.id, "t0", "Right on an expanded header enters its first child")
        try await key("\u{f701}", code: 125)
        XCTAssertEqual((outline.item(atRow: outline.selectedRow) as? ThreadNode)?.thread.id, "t1")
        let current = try XCTUnwrap(outline.rowView(atRow: 1, makeIfNecessary: false) as? SidebarRow)
        let focused = try XCTUnwrap(outline.rowView(atRow: 2, makeIfNecessary: false) as? SidebarRow)
        XCTAssertTrue(current.isCurrent); XCTAssertFalse(current.isSelected && current.showsKeyboardFocus)
        XCTAssertFalse(focused.isCurrent); XCTAssertTrue(focused.isSelected && focused.showsKeyboardFocus, "Keyboard focus is distinct from the active conversation fill")
        assertBrowsing()
        try await key("\u{f702}", code: 123)
        XCTAssertEqual((outline.item(atRow: outline.selectedRow) as? ProjectGroup)?.project.id, "a", "Left on a child focuses its parent")
        XCTAssertTrue(outline.isItemExpanded(navigation.groups[0]))
        try await key("\r", code: 36)
        XCTAssertFalse(outline.isItemExpanded(navigation.groups[0]), "Return toggles the focused header")
        try await key(" ", code: 49)
        XCTAssertTrue(outline.isItemExpanded(navigation.groups[0]), "Space also toggles the focused header")
        assertBrowsing()
        try await key("\u{f72b}", code: 119)
        XCTAssertEqual((outline.item(atRow: outline.selectedRow) as? ThreadNode)?.thread.id, "t2", "End focuses the last visible row")
        try await key("\u{f700}", code: 126)
        XCTAssertEqual((outline.item(atRow: outline.selectedRow) as? ProjectGroup)?.project.id, "b", "Up traversal includes intervening project headers")
        try await key("\u{f701}", code: 125)
        XCTAssertEqual((outline.item(atRow: outline.selectedRow) as? ThreadNode)?.thread.id, "t2")
        let oldGroup = navigation.groups[1], oldThread = outline.item(atRow: outline.selectedRow) as? ThreadNode
        try await store.write(["threads": [["id": "new", "projectId": "b", "title": "New activity", "provider": "codex", "updatedAt": 100]]])
        await navigation.refresh(); try await settle()
        XCTAssertFalse(navigation.groups[1] === oldGroup)
        XCTAssertFalse((outline.item(atRow: outline.selectedRow) as? ThreadNode) === oldThread)
        XCTAssertEqual((outline.item(atRow: outline.selectedRow) as? ThreadNode)?.thread.id, "t2", "Refresh preserves focused thread ID across replacement objects and inserted rows")
        assertBrowsing()
        try await key("\u{f729}", code: 115)
        let oldHeader = navigation.groups[0]
        try await store.write(["projects": [["id": "a", "title": "Alpha updated"]]])
        await navigation.refresh(); try await settle()
        XCTAssertFalse(navigation.groups[0] === oldHeader)
        XCTAssertEqual((outline.item(atRow: outline.selectedRow) as? ProjectGroup)?.project.id, "a", "Refresh also preserves focused project ID")
        assertBrowsing()
        try await key("\u{f72b}", code: 119)
        try await key(" ", code: 49)
        XCTAssertEqual(conversation.thread?.id, "t2"); XCTAssertEqual(navigation.selectedThreadID, "t2")
        XCTAssertTrue(window.firstResponder === editor, "Space activates a focused thread and then focuses its composer")
        XCTAssertFalse((outline.rowView(atRow: outline.selectedRow, makeIfNecessary: false) as? SidebarRow)?.showsKeyboardFocus == true, "Moving into the composer hides the sidebar focus ring")
        await conversation.open("t0")
        XCTAssertEqual(conversation.draft, "Keep this unsent reply")
    }
    @MainActor func testSidebarPagesWithKeyboardAndAccessibleButton() async throws {
        _ = NSApplication.shared
        let store = try await HistoryStore(path: ":memory:")
        try await store.write(["projects": [["id": "p", "title": "Native project"]], "threads": (0..<320).map { ["id": "t\($0)", "projectId": "p", "title": "Conversation \($0)", "provider": "codex", "updatedAt": $0] as [String: Any] }])
        let navigation = NavigationModel(store: store), conversation = ConversationModel(store: store)
        await navigation.refresh()
        let group = try XCTUnwrap(navigation.groups.first)
        navigation.selectedThreadID = group.threads.last?.thread.id
        let window = HeyCodeWindow(navigation: navigation, conversation: conversation)
        window.makeKeyAndOrderFront(nil); defer { window.close() }
        func descendants(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap(descendants) }
        try await Task.sleep(for: .milliseconds(200))
        let outline = try XCTUnwrap(descendants(try XCTUnwrap(window.contentView)).compactMap { $0 as? NSOutlineView }.first)
        func key(_ characters: String, code: UInt16) throws {
            let event = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: window.windowNumber, context: nil, characters: characters, charactersIgnoringModifiers: characters, isARepeat: false, keyCode: code))
            window.sendEvent(event)
        }
        for (characters, code, count) in [("\r", UInt16(36), 160), (" ", UInt16(49), 240)] {
            let last = try XCTUnwrap(group.threads.last)
            navigation.selectedThreadID = last.thread.id
            outline.selectRowIndexes(IndexSet(integer: outline.row(forItem: last)), byExtendingSelection: false)
            outline.scrollRowToVisible(outline.selectedRow)
            XCTAssertTrue(window.makeFirstResponder(outline))
            try key("\u{f701}", code: 125)
            XCTAssertTrue(outline.item(atRow: outline.selectedRow) is MoreNode)
            try key(characters, code: code)
            try await Task.sleep(for: .milliseconds(150))
            window.contentView?.layoutSubtreeIfNeeded(); window.displayIfNeeded()
            XCTAssertEqual(group.threads.count, count, "The selected paging row must respond to Return and Space")
            guard group.threads.count == count else { return }
            XCTAssertEqual(navigation.selectedThreadID, last.thread.id, "Loading a page must not open another conversation")
            XCTAssertTrue(window.firstResponder === outline)
            XCTAssertTrue(outline.item(atRow: outline.selectedRow) is MoreNode, "Paging preserves focus on the More row while it remains")
            try key("\u{f700}", code: 126)
            XCTAssertEqual((outline.item(atRow: outline.selectedRow) as? ThreadNode)?.thread.id, group.threads[count - 1].thread.id, "Up focuses the last newly loaded row")
            XCTAssertEqual(navigation.selectedThreadID, last.thread.id, "Arrow movement after paging still does not activate a thread")
        }
        outline.scrollRowToVisible(outline.numberOfRows - 1)
        window.contentView?.layoutSubtreeIfNeeded(); window.displayIfNeeded()
        let button = try XCTUnwrap(descendants(outline).compactMap { $0 as? NSButton }.first { $0.title == "More conversations…" })
        XCTAssertEqual(button.accessibilityRole(), .button)
        let activeID = navigation.selectedThreadID
        outline.selectRowIndexes(IndexSet(integer: outline.numberOfRows - 1), byExtendingSelection: false)
        _ = button.accessibilityPerformPress()
        try await Task.sleep(for: .milliseconds(150))
        XCTAssertEqual(group.threads.count, 320); XCTAssertFalse(group.hasMore)
        XCTAssertEqual(Set(group.threads.map(\.thread.id)).count, 320)
        XCTAssertTrue((outline.item(atRow: outline.selectedRow) as? ProjectGroup) === group, "When the paging row disappears, keyboard focus returns to its project")
        XCTAssertEqual(navigation.selectedThreadID, activeID)
        XCTAssertTrue(window.firstResponder === outline)
    }
    @MainActor func testSidebarKeepsVisibleConversationWhenRowsAboveItChange() async throws {
        _ = NSApplication.shared
        let store = try await HistoryStore(path: ":memory:")
        try await store.write(["projects": (0..<3).map { ["id": "p\($0)", "title": "Project \($0)"] }, "threads": (0..<300).map { i in
            ["id": "t\(i)", "projectId": "p\(i / 100)", "title": "Conversation \(i)", "provider": "codex", "updatedAt": i] as [String: Any]
        }])
        let navigation = NavigationModel(store: store), conversation = ConversationModel(store: store)
        await navigation.refresh(); navigation.selectedThreadID = "t260"
        let window = HeyCodeWindow(navigation: navigation, conversation: conversation)
        window.orderFront(nil); defer { window.close() }
        func descendants(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap(descendants) }
        try await Task.sleep(for: .milliseconds(200))
        let outline = try XCTUnwrap(descendants(try XCTUnwrap(window.contentView)).compactMap { $0 as? NSOutlineView }.first)
        let scroll = try XCTUnwrap(outline.enclosingScrollView)
        func anchorRow() throws -> Int {
            let group = try XCTUnwrap(navigation.groups.first { $0.project.id == "p2" })
            let node = try XCTUnwrap(group.threads.first { $0.thread.id == "t260" })
            let row = outline.row(forItem: node)
            XCTAssertGreaterThanOrEqual(row, 0)
            return row
        }
        scroll.contentView.scroll(to: NSPoint(x: 0, y: outline.rect(ofRow: try anchorRow()).minY + 7))
        scroll.reflectScrolledClipView(scroll.contentView)
        let offset = outline.rect(ofRow: try anchorRow()).minY - scroll.contentView.bounds.minY
        await navigation.load(navigation.groups[0], append: true)
        try await Task.sleep(for: .milliseconds(60))
        window.contentView?.layoutSubtreeIfNeeded(); window.displayIfNeeded()
        XCTAssertEqual(outline.rect(ofRow: try anchorRow()).minY - scroll.contentView.bounds.minY, offset, accuracy: 1, "Paging an earlier project must not move the visible conversation")
        try await store.write(["threads": [["id": "new", "projectId": "p2", "title": "New activity", "provider": "claude", "updatedAt": 1000]]])
        await navigation.load(navigation.groups[2])
        try await Task.sleep(for: .milliseconds(60))
        window.contentView?.layoutSubtreeIfNeeded(); window.displayIfNeeded()
        XCTAssertEqual(outline.rect(ofRow: try anchorRow()).minY - scroll.contentView.bounds.minY, offset, accuracy: 1, "A new conversation in the same project must not move the visible conversation")
        XCTAssertEqual((outline.item(atRow: outline.selectedRow) as? ThreadNode)?.thread.id, "t260")
        await navigation.refresh()
        try await Task.sleep(for: .milliseconds(60))
        window.contentView?.layoutSubtreeIfNeeded(); window.displayIfNeeded()
        XCTAssertEqual(outline.rect(ofRow: try anchorRow()).minY - scroll.contentView.bounds.minY, offset, accuracy: 1, "Replacing project objects must preserve the visible conversation by ID")
        let project = navigation.groups[2]
        scroll.contentView.scroll(to: NSPoint(x: 0, y: outline.rect(ofRow: outline.row(forItem: project)).minY + 7))
        scroll.reflectScrolledClipView(scroll.contentView)
        await navigation.load(navigation.groups[0], append: true)
        try await Task.sleep(for: .milliseconds(60))
        window.contentView?.layoutSubtreeIfNeeded(); window.displayIfNeeded()
        XCTAssertEqual(outline.rect(ofRow: outline.row(forItem: project)).minY - scroll.contentView.bounds.minY, -7, accuracy: 1, "A visible project header must also keep its position")
        let catalogOffset = scroll.contentView.bounds.minY
        navigation.search = "Conversation"; await navigation.searchThreads()
        try await Task.sleep(for: .milliseconds(60))
        window.contentView?.layoutSubtreeIfNeeded(); window.displayIfNeeded()
        XCTAssertEqual(scroll.contentView.bounds.minY, catalogOffset, accuracy: 1, "Search must preserve the underlying catalog scroll")
        navigation.search = ""; await navigation.searchThreads()
        try await Task.sleep(for: .milliseconds(60))
        XCTAssertEqual(scroll.contentView.bounds.minY, catalogOffset, accuracy: 1, "Clearing search restores the browsed catalog position")
        scroll.contentView.scroll(to: NSPoint(x: 0, y: outline.rect(ofRow: try anchorRow()).minY + 7))
        scroll.reflectScrolledClipView(scroll.contentView)
        await navigation.refresh(project: project.project)
        try await Task.sleep(for: .milliseconds(60))
        window.contentView?.layoutSubtreeIfNeeded(); window.displayIfNeeded()
        XCTAssertEqual(scroll.contentView.bounds.minY, 0, accuracy: 1, "Switching project scope starts at the top")
    }
    @MainActor func testToolAndReasoningDisclosuresExposeNativeActionsAndPreservePosition() async throws {
        _ = NSApplication.shared
        let store = try await HistoryStore(path: ":memory:")
        let toolText = String(repeating: "Tool output that wraps across the native transcript.\n", count: 140)
        try await store.write(["projects": [["id": "p", "title": "Native"]], "threads": [["id": "t", "projectId": "p", "title": "Tool activity", "provider": "codex", "status": "running"]], "messages": [
            ["threadId": "t", "id": "intro", "kind": "assistant", "text": "Inspecting the project."],
            ["threadId": "t", "id": "tool", "kind": "tool", "text": toolText, "status": "running"],
            ["threadId": "t", "id": "reason", "kind": "reasoning", "text": "Check the native interaction.", "status": "completed"],
        ]])
        let navigation = NavigationModel(store: store), conversation = ConversationModel(store: store)
        await navigation.refresh(); await conversation.open("t")
        let window = HeyCodeWindow(navigation: navigation, conversation: conversation)
        window.makeKeyAndOrderFront(nil); defer { window.close() }
        func descendants(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap(descendants) }
        func disclosure(_ id: String) throws -> NSButton {
            try XCTUnwrap(descendants(try XCTUnwrap(window.contentView)).compactMap { $0 as? NSButton }.first { $0.accessibilityIdentifier() == "disclosure-\(id)" })
        }
        try await Task.sleep(for: .milliseconds(180))
        let table = try XCTUnwrap(descendants(try XCTUnwrap(window.contentView)).compactMap { $0 as? NSTableView }.first { !($0 is NSOutlineView) })
        let scroll = try XCTUnwrap(table.enclosingScrollView)
        let offset = table.rect(ofRow: 0).minY - scroll.contentView.bounds.minY
        let button = try disclosure("tool")
        let collapsedHeight = table.rect(ofRow: 1).height
        XCTAssertEqual(button.accessibilityRole(), .disclosureTriangle)
        XCTAssertFalse(button.isAccessibilityExpanded())
        button.performClick(nil)
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertTrue(try disclosure("tool").isAccessibilityExpanded())
        XCTAssertGreaterThan(table.rect(ofRow: 1).height, 1000)
        XCTAssertEqual(table.rect(ofRow: 0).minY - scroll.contentView.bounds.minY, offset, accuracy: 1)
        XCTAssertFalse(conversation.followsLatest)
        let body = try XCTUnwrap(descendants(table).compactMap { $0 as? NSTextView }.first { !$0.isHidden && $0.string == toolText })
        let container = try XCTUnwrap(body.textContainer), layout = try XCTUnwrap(body.layoutManager)
        layout.ensureLayout(for: container)
        XCTAssertLessThanOrEqual(layout.usedRect(for: container).height, body.bounds.height + 1)
        try await store.write(["messages": [["threadId": "t", "id": "tool", "kind": "tool", "text": toolText + "Finished.", "status": "completed"]]])
        await conversation.refreshLatest(); try await Task.sleep(for: .milliseconds(80))
        XCTAssertTrue(try disclosure("tool").isAccessibilityExpanded())
        XCTAssertTrue(try disclosure("tool").title.contains("completed"))
        _ = try disclosure("tool").accessibilityPerformPress()
        try await Task.sleep(for: .milliseconds(80))
        XCTAssertEqual(table.rect(ofRow: 1).height, collapsedHeight)
        XCTAssertFalse(try disclosure("tool").isAccessibilityExpanded())
        let reasoning = try disclosure("reason")
        XCTAssertTrue(window.makeFirstResponder(reasoning))
        let space = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: window.windowNumber, context: nil, characters: " ", charactersIgnoringModifiers: " ", isARepeat: false, keyCode: 49))
        window.sendEvent(space)
        try await Task.sleep(for: .milliseconds(80))
        XCTAssertTrue(try disclosure("reason").isAccessibilityExpanded())
        try await store.write(["messages": [["threadId": "t", "id": "reason", "kind": "reasoning", "text": "Native controls retain keyboard focus.", "status": "completed"]]])
        await conversation.refreshLatest(); try await Task.sleep(for: .milliseconds(80))
        XCTAssertTrue(window.firstResponder === reasoning)
        window.sendEvent(space)
        try await Task.sleep(for: .milliseconds(80))
        XCTAssertFalse(try disclosure("reason").isAccessibilityExpanded(), "Keyboard focus must survive row replacement")
    }
    @MainActor func testProjectSelectorKeepsSelectedProjectInCatalogOrderBeyondFirstPage() async throws {
        _ = NSApplication.shared
        let store = try await HistoryStore(path: ":memory:")
        try await store.write(["projects": (0..<400).map { ["id": "p\($0)", "title": $0 == 399 ? "Zebra workspace" : String(format: "Project %03d", $0)] }])
        var chosen: [String?] = []
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 288, height: 368), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = NSHostingView(rootView: ProjectSelector(store: store, selected: "p399") { chosen.append($0?.id) })
        window.makeKeyAndOrderFront(nil); defer { window.close() }
        func descendants(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap(descendants) }
        func waitForRows(_ count: Int) async throws {
            for _ in 0..<80 {
                if let content = window.contentView,
                   descendants(content).compactMap({ $0 as? NSTableView }).first?.numberOfRows == count,
                   window.firstResponder is NSTextView { return }
                try await Task.sleep(for: .milliseconds(25))
            }
            XCTFail("The project selector did not display \(count) rows")
        }
        try await waitForRows(82)
        func key(_ characters: String, code: UInt16) async throws {
            let event = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: window.windowNumber, context: nil, characters: characters, charactersIgnoringModifiers: characters, isARepeat: false, keyCode: code))
            window.sendEvent(event)
            try await Task.sleep(for: .milliseconds(20))
        }
        try await key("\r", code: 36)
        XCTAssertTrue(chosen.isEmpty, "An off-page scope opens without highlighting All projects")
        try await key("\u{f701}", code: 125)
        try await key("\u{f701}", code: 125); try await key("\r", code: 36)
        XCTAssertEqual(chosen.last ?? nil, "p0", "Catalog order starts with the first project")
        let field = try XCTUnwrap(window.firstResponder as? NSTextView)
        field.insertText("Project 001", replacementRange: NSRange(location: NSNotFound, length: 0))
        try await waitForRows(1); try await key("\r", code: 36)
        XCTAssertEqual(chosen.last ?? nil, "p1", "The current project must not appear as a nonmatching search result")
        field.selectAll(nil); field.insertText("", replacementRange: NSRange(location: NSNotFound, length: 0))
        try await waitForRows(82); try await key("\r", code: 36)
        XCTAssertEqual(chosen.last ?? nil, "p1", "Clearing search restores no highlight for an off-page scope")
        let views = descendants(try XCTUnwrap(window.contentView))
        let table = try XCTUnwrap(views.compactMap { $0 as? NSTableView }.first)
        XCTAssertEqual(table.numberOfRows, 82, "Only the first catalog page should load")
        let coordinator = try XCTUnwrap(table.delegate as? ProjectSelectorRows.Coordinator)
        XCTAssertFalse(coordinator.owner.projects.contains { $0.id == "p399" })
        for (index, rows) in [162, 242, 322, 402, 402, 401].enumerated() {
            table.scrollRowToVisible(table.numberOfRows - 1)
            window.contentView?.layoutSubtreeIfNeeded(); window.displayIfNeeded()
            let rect = table.rect(ofRow: table.numberOfRows - 1)
            let point = table.convert(NSPoint(x: rect.minX + 50, y: rect.midY), to: nil)
            func mouse(_ type: NSEvent.EventType) throws -> NSEvent {
                try XCTUnwrap(NSEvent.mouseEvent(with: type, location: point, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: type == .leftMouseDown ? 1 : 0))
            }
            NSApp.postEvent(try mouse(.leftMouseUp), atStart: true)
            window.sendEvent(try mouse(.leftMouseDown))
            if let up = NSApp.nextEvent(matching: .leftMouseUp, until: Date(), inMode: .default, dequeue: true) { window.sendEvent(up) }
            try await Task.sleep(for: .milliseconds(150))
            window.contentView?.layoutSubtreeIfNeeded(); window.displayIfNeeded()
            XCTAssertEqual(table.numberOfRows, rows, "The selected project must not skip catalog pages or appear twice")
            if index == 0 {
                try await store.write(["projects": (0..<160).map { ["id": "p\($0)", "title": String(format: "Zzz %03d", $0)] }])
            }
        }
        let liveRows = table.subviews.compactMap { $0 as? NSTableRowView }
        XCTAssertLessThanOrEqual(liveRows.count, table.rows(in: table.visibleRect).length + 8, "Picker styling must preserve native row reuse after browsing the full catalog")
    }
    @MainActor func testProjectSelectorKeyboardAndPendingSearchDoNotChooseStaleResults() async throws {
        _ = NSApplication.shared
        let store = try await HistoryStore(path: ":memory:")
        try await store.write(["projects": (0..<180).map { ["id": "p\($0)", "title": $0 == 179 ? "Zebra needle" : String(format: "Project %03d", $0)] }])
        var chosen: [String?] = []
        let parent = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 800, height: 600), styleMask: [.titled], backing: .buffered, defer: false)
        parent.isReleasedWhenClosed = false; parent.center(); parent.makeKeyAndOrderFront(nil)
        let popover = NSPopover(); popover.behavior = .transient
        let controller = NSHostingController(rootView: ProjectSelector(store: store, selected: nil) { chosen.append($0?.id) })
        controller.sizingOptions = [.preferredContentSize]
        popover.contentViewController = controller
        popover.show(relativeTo: NSRect(x: 40, y: 500, width: 28, height: 28), of: try XCTUnwrap(parent.contentView), preferredEdge: .minY)
        defer { popover.close(); parent.close() }
        try await Task.sleep(for: .milliseconds(300))
        let window = try XCTUnwrap(popover.contentViewController?.view.window)
        XCTAssertTrue(popover.isShown)
        func descendants(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap(descendants) }
        func currentTable() throws -> NSTableView { try XCTUnwrap(descendants(try XCTUnwrap(window.contentView)).compactMap { $0 as? NSTableView }.first) }
        for _ in 0..<40 {
            if try currentTable().numberOfRows > 1, window.firstResponder is NSTextView { break }
            try await Task.sleep(for: .milliseconds(25))
        }
        controller.view.layoutSubtreeIfNeeded()
        XCTAssertEqual(controller.view.fittingSize.width, 288, accuracy: 1)
        XCTAssertEqual(controller.view.fittingSize.height, 368, accuracy: 1, "Long project lists stay bounded")
        XCTAssertEqual(popover.contentSize.width, 288, accuracy: 1)
        XCTAssertLessThanOrEqual(popover.contentSize.height, 368)
        XCTAssertEqual(try currentTable().rect(ofRow: 0).height, 32, accuracy: 1)
        XCTAssertEqual(try currentTable().rect(ofRow: 1).height, 32, accuracy: 1)
        let search = try XCTUnwrap(descendants(controller.view).compactMap { $0 as? NSTextField }.first { $0.accessibilityIdentifier() == "project-selector-search" })
        let list = try XCTUnwrap(try currentTable().enclosingScrollView)
        let listRect = list.convert(list.bounds, to: controller.view)
        let listTop = controller.view.isFlipped ? listRect.minY : controller.view.bounds.maxY - listRect.maxY
        XCTAssertEqual(listTop, 43, accuracy: 1, "The scroll viewport starts immediately below search")
        XCTAssertEqual(controller.view.bounds.height - listRect.height - listTop, 0, accuracy: 1, "There is no footer below the viewport")
        let firstRow = try currentTable().convert(currentTable().rect(ofRow: 0), to: list)
        XCTAssertEqual(firstRow.minY, 4, accuracy: 1, "Results retain four-point padding inside the scroll viewport")
        XCTAssertEqual(list.contentInsets.bottom, 4, accuracy: 1)
        XCTAssertEqual(search.font?.pointSize, 14)
        let icon = try XCTUnwrap(descendants(try currentTable()).compactMap { $0 as? ProjectIconView }.first)
        XCTAssertEqual(icon.convert(icon.bounds, to: controller.view).minX, 12, accuracy: 1, "Native row insets must not duplicate the dropdown's icon padding")
        func key(_ characters: String, code: UInt16) throws {
            let event = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: window.windowNumber, context: nil, characters: characters, charactersIgnoringModifiers: characters, isARepeat: false, keyCode: code))
            window.sendEvent(event)
        }
        try key("\r", code: 36)
        try await Task.sleep(for: .milliseconds(20))
        XCTAssertEqual(chosen, [nil])
        try key("\u{f701}", code: 125); try key("\u{f701}", code: 125)
        try key("\r", code: 36)
        try await Task.sleep(for: .milliseconds(20))
        XCTAssertEqual(chosen.last ?? nil, "p1")
        try key("\u{f700}", code: 126); try key("\r", code: 36)
        try await Task.sleep(for: .milliseconds(20))
        XCTAssertEqual(chosen.last ?? nil, "p0")
        let field = try XCTUnwrap(window.firstResponder as? NSTextView)
        let entered = DispatchSemaphore(value: 0), release = DispatchSemaphore(value: 0)
        let held = Task.detached { await store.holdForRaceTest(entered: entered, release: release) }
        defer { release.signal() }
        XCTAssertEqual(entered.wait(timeout: .now() + 2), .success)
        let previousTable = try currentTable(), previousRows = try currentTable().numberOfRows
        field.insertText("needle", replacementRange: NSRange(location: NSNotFound, length: 0))
        let count = chosen.count
        try key("\r", code: 36)
        try await Task.sleep(for: .milliseconds(150))
        XCTAssertEqual(chosen.count, count, "Return must not choose a row belonging to the previous query")
        XCTAssertTrue(try currentTable() === previousTable, "Pending input must leave the displayed result set intact")
        XCTAssertEqual(try currentTable().numberOfRows, previousRows, "Pending search must not insert or remove catalog rows")
        release.signal(); await held.value
        try await Task.sleep(for: .milliseconds(150))
        try key("\r", code: 36)
        try await Task.sleep(for: .milliseconds(20))
        XCTAssertEqual(chosen.last ?? nil, "p179", "Search must find a project outside the first page")
        window.contentView?.layoutSubtreeIfNeeded(); window.displayIfNeeded()
        XCTAssertTrue(window.firstResponder === field, "Replacing results must preserve search input focus")
        XCTAssertEqual(controller.view.fittingSize.height, 83, accuracy: 1, "A single match shrinks the selector to one 32-point row")
        XCTAssertEqual(popover.contentSize.height, 83, accuracy: 1, "The native popover follows content sizing")
        let table = try currentTable()
        let rect = table.rect(ofRow: 0), beforeClick = chosen.count
        let point = table.convert(NSPoint(x: rect.maxX - 16, y: rect.midY), to: nil)
        func mouse(_ type: NSEvent.EventType) throws -> NSEvent {
            try XCTUnwrap(NSEvent.mouseEvent(with: type, location: point, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: type == .leftMouseDown ? 1 : 0))
        }
        NSApp.postEvent(try mouse(.leftMouseUp), atStart: true)
        window.sendEvent(try mouse(.leftMouseDown))
        if let up = NSApp.nextEvent(matching: .leftMouseUp, until: Date(), inMode: .default, dequeue: true) { window.sendEvent(up) }
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertEqual(chosen.count, beforeClick + 1, "A styled result must remain clickable while its search field has focus")
        XCTAssertEqual(chosen.last ?? nil, "p179")
        field.selectAll(nil); field.insertText("no-such-project", replacementRange: NSRange(location: NSNotFound, length: 0))
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertEqual(try currentTable().numberOfRows, 0)
        XCTAssertEqual(controller.view.fittingSize.height, 83, accuracy: 1, "Empty results keep a compact readable message")
        field.selectAll(nil); field.insertText("", replacementRange: NSRange(location: NSNotFound, length: 0))
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertEqual(try currentTable().numberOfRows, 82)
        XCTAssertEqual(controller.view.fittingSize.height, 368, accuracy: 1)
        XCTAssertTrue(window.firstResponder === field, "Resizing search results must preserve the field editor")
    }
    @MainActor func testSubagentPickerOpensSelectedChildWithReturn() async throws {
        _ = NSApplication.shared
        let store = try await HistoryStore(path: ":memory:")
        try await store.write(["projects": [["id": "p", "title": "Native"]], "threads": [
            ["id": "parent", "projectId": "p", "title": "Parent", "provider": "codex"],
            ["id": "child", "projectId": "p", "parentId": "parent", "title": "Review history", "provider": "claude"],
            ["id": "child2", "projectId": "p", "parentId": "parent", "title": "Check native UI", "provider": "codex"],
        ]])
        var opened: String?
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 440, height: 460), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = NSHostingView(rootView: SubagentList(store: store, parentID: "parent") { opened = $0 })
        window.makeKeyAndOrderFront(nil); defer { window.close() }
        try await Task.sleep(for: .milliseconds(300))
        window.contentView?.layoutSubtreeIfNeeded(); window.displayIfNeeded()
        let event = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: window.windowNumber, context: nil, characters: "\r", charactersIgnoringModifiers: "\r", isARepeat: false, keyCode: 36))
        window.sendEvent(event)
        try await Task.sleep(for: .milliseconds(20))
        XCTAssertEqual(opened, "child2")
        let down = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: window.windowNumber, context: nil, characters: "\u{f701}", charactersIgnoringModifiers: "\u{f701}", isARepeat: false, keyCode: 125))
        window.sendEvent(down); window.sendEvent(event)
        try await Task.sleep(for: .milliseconds(20))
        XCTAssertEqual(opened, "child")
    }
    @MainActor func testStreamingFollowsTheBottomAndPreservesAnOlderReadingPosition() async throws {
        _ = NSApplication.shared
        let store = try await HistoryStore(path: ":memory:")
        try await store.write(["projects": [["id": "p", "title": "Native"]], "threads": [["id": "t", "projectId": "p", "title": "Live history", "provider": "codex", "status": "running"]], "messages": (0..<200).map { ["threadId": "t", "id": "m\($0)", "kind": "assistant", "text": "Message \($0)\n\nA reply in a long conversation."] }])
        let navigation = NavigationModel(store: store), conversation = ConversationModel(store: store)
        await navigation.refresh(); await conversation.open("t")
        let window = HeyCodeWindow(navigation: navigation, conversation: conversation)
        window.orderFront(nil); defer { window.close() }
        func descendants(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap(descendants) }
        try await Task.sleep(for: .milliseconds(150))
        let table = try XCTUnwrap(descendants(try XCTUnwrap(window.contentView)).compactMap { $0 as? NSTableView }.first { !($0 is NSOutlineView) })
        let scroll = try XCTUnwrap(table.enclosingScrollView)
        XCTAssertTrue(conversation.followsLatest)
        for batch in 0..<3 {
            try await store.write(["messages": (0..<100).map { ["threadId": "t", "id": "live-\(batch)-\($0)", "kind": "assistant", "text": "Live reply \(batch)-\($0)"] }])
            await conversation.refreshLatest(); try await Task.sleep(for: .milliseconds(60))
            XCTAssertEqual(conversation.items.last?.id, "live-\(batch)-99")
            XCTAssertLessThanOrEqual(conversation.items.count, 160)
            XCTAssertTrue(conversation.followsLatest)
            XCTAssertGreaterThanOrEqual(scroll.contentView.bounds.maxY, table.bounds.maxY - 60)
        }
        table.scrollRowToVisible(0)
        try await Task.sleep(for: .milliseconds(40))
        XCTAssertFalse(conversation.followsLatest)
        let ids = conversation.items.map(\.id), revision = conversation.revision
        let offset = table.rect(ofRow: 0).minY - scroll.contentView.bounds.minY
        try await store.write(["threads": [["id": "t", "projectId": "p", "title": "Live history", "provider": "codex", "status": "waiting", "goal": ["objective": "Finish the work", "status": "paused"]]], "messages": [["threadId": "t", "id": "newest", "kind": "assistant", "text": "A new reply while you read"]]])
        await conversation.refreshLatest(); try await Task.sleep(for: .milliseconds(60))
        XCTAssertEqual(conversation.items.map(\.id), ids)
        XCTAssertEqual(conversation.revision, revision, "Metadata and offscreen arrivals must not reload the transcript")
        XCTAssertEqual(table.rect(ofRow: 0).minY - scroll.contentView.bounds.minY, offset, accuracy: 1)
        XCTAssertTrue(conversation.hasNewer)
        XCTAssertEqual(conversation.thread?.status, "waiting")
        XCTAssertEqual(conversation.thread?.goal?.status, "paused")
        table.scrollRowToVisible(table.numberOfRows - 1)
        try await Task.sleep(for: .milliseconds(30))
        XCTAssertFalse(conversation.followsLatest, "The bottom of an older page must not jump across unloaded history")
        await conversation.open("t"); try await Task.sleep(for: .milliseconds(60))
        XCTAssertEqual(conversation.items.last?.id, "newest")
        XCTAssertFalse(conversation.hasNewer); XCTAssertTrue(conversation.followsLatest)
    }
    @MainActor func testNativeTablesReuseVisibleRowsAndKeepWindowRounded() async throws {
        _ = NSApplication.shared
        let store = try await HistoryStore(path: ":memory:")
        try await store.write(["projects": [["id": "p", "title": "Native project"]], "threads": [["id": "t", "projectId": "p", "title": "Long chat", "provider": "codex", "status": "running"]], "messages": (0..<1000).map { ["threadId": "t", "id": "m\($0)", "kind": "assistant", "text": "A native message with enough text to occupy a full row.\n\nSecond paragraph."] }])
        let navigation = NavigationModel(store: store), conversation = ConversationModel(store: store)
        await navigation.refresh(); await conversation.open("t")
        let window = HeyCodeWindow(navigation: navigation, conversation: conversation)
        window.orderFront(nil)
        defer { window.close() }
        try await Task.sleep(for: .milliseconds(250))
        window.contentView?.layoutSubtreeIfNeeded()
        func descendants(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap(descendants) }
        let views = descendants(try XCTUnwrap(window.contentView))
        let outline = try XCTUnwrap(views.compactMap { $0 as? NSOutlineView }.first)
        let transcript = try XCTUnwrap(views.compactMap { $0 as? NSTableView }.first { !($0 is NSOutlineView) })
        XCTAssertGreaterThan(outline.numberOfRows, 0)
        XCTAssertEqual(transcript.numberOfRows, 80)
        let visible = transcript.rows(in: transcript.visibleRect)
        XCTAssertLessThan(visible.length, 30)
        let liveRows = descendants(transcript).filter { $0 is NSTableRowView }.count
        XCTAssertLessThan(liveRows, 35, "AppKit instantiated nonvisible transcript rows")
        XCTAssertEqual(window.contentView?.layer?.cornerRadius, 16)
        XCTAssertEqual(window.contentView?.layer?.masksToBounds, true)
        XCTAssertFalse(window.isOpaque)
        XCTAssertFalse(views.contains { String(describing: type(of: $0)).contains("WebView") })
        transcript.scrollRowToVisible(0)
        let scroll = try XCTUnwrap(transcript.enclosingScrollView)
        // A wheel gesture declares user intent even while measured row heights are settling.
        NotificationCenter.default.post(name: NSScrollView.didLiveScrollNotification, object: scroll)
        XCTAssertFalse(conversation.followsLatest)
        let firstVisible = transcript.rows(in: scroll.contentView.bounds).location
        let anchor = conversation.items[firstVisible].id
        let position = transcript.rect(ofRow: firstVisible).minY - scroll.contentView.bounds.minY
        await conversation.page(older: true)
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertLessThanOrEqual(conversation.items.count, 160)
        let anchorRow = try XCTUnwrap(conversation.items.firstIndex { $0.id == anchor })
        XCTAssertEqual(transcript.rect(ofRow: anchorRow).minY - scroll.contentView.bounds.minY, position, accuracy: 1)
        window.setContentSize(NSSize(width: 1000, height: 880))
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(transcript.rect(ofRow: anchorRow).minY - scroll.contentView.bounds.minY, position, accuracy: 1)
    }
    @MainActor func testTruncationChangeWithIdenticalExcerptUpdatesNativeRow() async throws {
        _ = NSApplication.shared
        for kind in ["assistant", "user"] {
            let store = try await HistoryStore(path: ":memory:")
            let text = String(repeating: "x", count: 8192)
            try await store.write(["projects": [["id": "p", "title": "Native"]], "threads": [["id": "t", "projectId": "p", "title": "Streaming", "provider": "codex"]], "messages": [["threadId": "t", "id": "m", "kind": kind, "text": text]]])
            let navigation = NavigationModel(store: store), conversation = ConversationModel(store: store)
            await navigation.refresh(); await conversation.open("t")
            let window = HeyCodeWindow(navigation: navigation, conversation: conversation)
            window.orderFront(nil); defer { window.close() }
            func descendants(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap(descendants) }
            func fullMessageButtons() -> [NSButton] { window.contentView.map { descendants($0).compactMap { $0 as? NSButton }.filter { $0.title == "Show full message…" } } ?? [] }
            try await Task.sleep(for: .milliseconds(150))
            XCTAssertTrue(fullMessageButtons().allSatisfy(\.isHidden))
            try await store.write(["messages": [["threadId": "t", "id": "m", "kind": kind, "text": text + "tail"]]])
            await conversation.refreshLatest()
            for _ in 0..<50 {
                if fullMessageButtons().contains(where: { !$0.isHidden }) { break }
                try await Task.sleep(for: .milliseconds(10))
            }
            XCTAssertEqual(conversation.items.first?.text, text)
            XCTAssertTrue(fullMessageButtons().contains(where: { !$0.isHidden }), "A newly truncated message must expose its full-text control even when the excerpt is unchanged")
        }
    }
}
