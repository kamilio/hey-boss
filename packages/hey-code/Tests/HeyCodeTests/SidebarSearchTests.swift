import AppKit
import SwiftUI
import XCTest
@testable import HeyCode

final class SidebarSearchTests: XCTestCase {
    @MainActor func testThreadIDCannotBeMistakenForThePaginationRow() async throws {
        _ = NSApplication.shared
        for additionalMatches in [0, 85] {
            let store = try await HistoryStore(path: ":memory:")
            let threads: [[String: Any]] = [
                ["id": "original", "projectId": "p", "title": "Original", "provider": "codex"],
                ["id": "__more__", "projectId": "p", "title": "Match target", "provider": "claude", "updatedAt": 1000],
            ] + (0..<additionalMatches).map { ["id": "t\($0)", "projectId": "p", "title": "Match \($0)", "provider": "codex", "updatedAt": 100 - $0] }
            try await store.write(["projects": [["id": "p", "title": "Project"]], "threads": threads])
            let navigation = NavigationModel(store: store), conversation = ConversationModel(store: store)
            await navigation.refresh(); await conversation.open("original"); navigation.selectedThreadID = "original"
            let window = HeyCodeWindow(navigation: navigation, conversation: conversation)
            window.makeKeyAndOrderFront(nil); defer { window.close() }
            func descendants(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap(descendants) }
            func settle() async throws { try await Task.sleep(for: .milliseconds(220)); window.contentView?.layoutSubtreeIfNeeded() }
            try await settle()
            let content = try XCTUnwrap(window.contentView)
            let field = try XCTUnwrap(descendants(content).compactMap { $0 as? NSTextField }.first { $0.accessibilityIdentifier() == "sidebar-search" })
            func search() async throws -> (NSTableView, NSTextView) {
                XCTAssertTrue(window.makeFirstResponder(field))
                let editor = try XCTUnwrap(window.firstResponder as? NSTextView)
                editor.insertText("Match", replacementRange: NSRange(location: 0, length: editor.string.utf16.count))
                try await settle()
                let table = try XCTUnwrap(descendants(content).compactMap { $0 as? NSTableView }.first { $0.accessibilityIdentifier() == "sidebar-search-results" })
                return (table, editor)
            }
            func key(_ characters: String, _ code: UInt16) throws {
                window.sendEvent(try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: window.windowNumber, context: nil, characters: characters, charactersIgnoringModifiers: characters, isARepeat: false, keyCode: code)))
            }
            let (table, editor) = try await search()
            XCTAssertEqual(navigation.searchResults.first?.id, "__more__", "The store accepts this thread ID unchanged")
            XCTAssertEqual(navigation.hasMoreSearchResults, additionalMatches > 0)
            XCTAssertEqual(table.selectedRow, 0, "A matching thread must not highlight the pagination footer")
            try key("\u{f701}", 125); try await settle()
            XCTAssertEqual(table.selectedRow, additionalMatches > 0 ? 1 : 0)
            try key("\u{f700}", 126); try await settle()
            XCTAssertEqual(table.selectedRow, 0)
            XCTAssertTrue(window.firstResponder === editor)
            try key("\r", 36); try await settle()
            XCTAssertEqual(conversation.thread?.id, "__more__", "Return opens the thread even when its ID resembles an action")
            XCTAssertEqual(navigation.search, "")
            guard additionalMatches > 0, conversation.thread?.id == "__more__" else { continue }

            let (pagedTable, pagedEditor) = try await search()
            XCTAssertEqual(navigation.searchResults.count, 80)
            XCTAssertTrue(navigation.hasMoreSearchResults)
            pagedTable.selectRowIndexes(IndexSet(integer: 80), byExtendingSelection: false)
            pagedTable.scrollRowToVisible(80); try await settle()
            XCTAssertEqual(pagedTable.selectedRow, 80)
            try key("\r", 36); try await settle()
            XCTAssertEqual(navigation.searchResults.count, 86)
            XCTAssertFalse(navigation.hasMoreSearchResults)
            XCTAssertEqual(pagedTable.selectedRow, 80, "Paging selects the first appended conversation")
            XCTAssertEqual(conversation.thread?.id, "__more__", "The pagination row does not open a conversation")
            XCTAssertTrue(window.firstResponder === pagedEditor)
            pagedTable.selectRowIndexes(IndexSet(integer: 0), byExtendingSelection: false)
            try await settle()
            XCTAssertEqual(pagedTable.selectedRow, 0)
            try key("\r", 36); try await settle()
            XCTAssertEqual(navigation.search, "", "The original result still opens after pagination finishes")
        }
    }

    @MainActor func testWhitespaceKeepsCatalogAndEquivalentQueryKeepsSearchPosition() async throws {
        _ = NSApplication.shared
        let store = try await HistoryStore(path: ":memory:")
        try await store.write(["projects": [["id": "p", "title": "Project"]], "threads": (0..<180).map { ["id": "t\($0)", "projectId": "p", "title": "Match \($0)", "provider": "codex", "updatedAt": 180 - $0] as [String: Any] }])
        let navigation = NavigationModel(store: store), conversation = ConversationModel(store: store)
        await navigation.refresh(); await conversation.open("t0"); navigation.selectedThreadID = "t0"
        conversation.draft = "Keep this draft"
        let window = HeyCodeWindow(navigation: navigation, conversation: conversation)
        window.makeKeyAndOrderFront(nil); defer { window.close() }
        func descendants(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap(descendants) }
        func settle() async throws { try await Task.sleep(for: .milliseconds(220)); window.contentView?.layoutSubtreeIfNeeded() }
        try await settle()
        let content = try XCTUnwrap(window.contentView)
        let outline = try XCTUnwrap(descendants(content).compactMap { $0 as? NSOutlineView }.first)
        outline.scrollRowToVisible(50); try await settle()
        let catalogOffset = outline.enclosingScrollView?.contentView.bounds.origin, catalogRevision = navigation.revision
        let field = try XCTUnwrap(descendants(content).compactMap { $0 as? NSTextField }.first { $0.accessibilityIdentifier() == "sidebar-search" })
        XCTAssertTrue(window.makeFirstResponder(field))
        let editor = try XCTUnwrap(window.firstResponder as? NSTextView)
        func replace(_ text: String) { editor.insertText(text, replacementRange: NSRange(location: 0, length: editor.string.utf16.count)) }
        func searchTable() -> NSTableView? { descendants(content).compactMap { $0 as? NSTableView }.first { $0.accessibilityIdentifier() == "sidebar-search-results" } }
        replace("   "); try await settle()
        XCTAssertNil(searchTable(), "Whitespace-only input must keep the project outline visible")
        XCTAssertEqual(outline.enclosingScrollView?.contentView.bounds.origin, catalogOffset)
        replace("Match"); try await settle()
        await navigation.searchThreads(append: true); try await settle()
        let table = try XCTUnwrap(searchTable())
        XCTAssertEqual(table.numberOfRows, 161)
        table.selectRowIndexes(IndexSet(integer: 100), byExtendingSelection: false)
        table.scrollRowToVisible(100); try await settle()
        let offset = table.enclosingScrollView?.contentView.bounds.origin, revision = navigation.searchResultsRevision
        let row = try XCTUnwrap(table.view(atColumn: 0, row: 100, makeIfNecessary: false))
        replace("  Match  "); try await settle()
        XCTAssertTrue(searchTable() === table)
        XCTAssertEqual(table.numberOfRows, 161)
        XCTAssertEqual(table.selectedRow, 100)
        XCTAssertEqual(table.enclosingScrollView?.contentView.bounds.origin, offset)
        XCTAssertTrue(table.view(atColumn: 0, row: 100, makeIfNecessary: false) === row)
        XCTAssertEqual(navigation.searchResultsRevision, revision)
        XCTAssertEqual(editor.string, "  Match  ")
        XCTAssertTrue(window.firstResponder === editor)
        replace("   "); try await settle()
        XCTAssertNil(searchTable())
        XCTAssertEqual(outline.enclosingScrollView?.contentView.bounds.origin, catalogOffset)
        XCTAssertEqual(navigation.revision, catalogRevision)
        XCTAssertEqual(conversation.thread?.id, "t0"); XCTAssertEqual(conversation.draft, "Keep this draft")
        window.sendEvent(try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: window.windowNumber, context: nil, characters: "\u{1b}", charactersIgnoringModifiers: "\u{1b}", isARepeat: false, keyCode: 53)))
        try await settle()
        XCTAssertEqual(navigation.search, "", "Escape must still clear raw whitespace")
        XCTAssertTrue(window.firstResponder === editor)
    }

    @MainActor func testPointerHighlightPreservesTypingAndRestoresProjectIcons() async throws {
        _ = NSApplication.shared
        let store = try await HistoryStore(path: ":memory:")
        try await store.write(["projects": [["id": "p", "title": "Project"]], "threads": (0..<85).map {
            ["id": "t\($0)", "projectId": "p", "title": "Match \($0)", "provider": "codex", "status": $0 == 3 ? "running" : "completed", "updatedAt": 85 - $0] as [String: Any]
        }])
        let navigation = NavigationModel(store: store), conversation = ConversationModel(store: store)
        await navigation.refresh(); await conversation.open("t2"); navigation.selectedThreadID = "t2"
        let window = HeyCodeWindow(navigation: navigation, conversation: conversation)
        window.makeKeyAndOrderFront(nil); defer { window.close() }
        func descendants(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap(descendants) }
        func settle() async throws { try await Task.sleep(for: .milliseconds(180)); window.contentView?.layoutSubtreeIfNeeded() }
        try await settle()
        let content = try XCTUnwrap(window.contentView)
        let field = try XCTUnwrap(descendants(content).compactMap { $0 as? NSTextField }.first { $0.accessibilityIdentifier() == "sidebar-search" })
        XCTAssertTrue(window.makeFirstResponder(field))
        let editor = try XCTUnwrap(window.firstResponder as? NSTextView)
        editor.insertText("Match", replacementRange: NSRange(location: 0, length: editor.string.utf16.count)); try await settle()
        let table = try XCTUnwrap(descendants(content).compactMap { $0 as? NSTableView }.first { $0.accessibilityIdentifier() == "sidebar-search-results" })
        func cell(_ row: Int) throws -> NSTableCellView { try XCTUnwrap(table.view(atColumn: 0, row: row, makeIfNecessary: true) as? NSTableCellView) }
        func move(_ row: Int) throws {
            let rect = table.rect(ofRow: row), point = table.convert(NSPoint(x: rect.midX, y: rect.midY), to: nil)
            table.mouseMoved(with: try XCTUnwrap(NSEvent.mouseEvent(with: .mouseMoved, location: point, modifierFlags: [], timestamp: 0, windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 0, pressure: 0)))
        }
        XCTAssertTrue(table.trackingAreas.contains { $0.owner === table && $0.options.contains([.mouseMoved, .activeInKeyWindow, .inVisibleRect]) })
        let firstCell = try cell(0), mutedCell = try cell(1), currentCell = try cell(2), runningCell = try cell(3)
        XCTAssertEqual(firstCell.imageView?.alphaValue, 1)
        XCTAssertEqual(mutedCell.imageView?.alphaValue, 0.4)
        XCTAssertEqual((mutedCell.imageView as? ProjectIconView)?.isGrayscale, true)
        XCTAssertEqual(currentCell.imageView?.alphaValue, 1)
        XCTAssertEqual(runningCell.imageView?.alphaValue, 1)
        let revision = navigation.searchResultsRevision, offset = table.enclosingScrollView?.contentView.bounds.origin
        let row = try XCTUnwrap(table.rowView(atRow: 1, makeIfNecessary: true))
        row.mouseEntered(with: try XCTUnwrap(NSEvent.enterExitEvent(with: .mouseEntered, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: window.windowNumber, context: nil, eventNumber: 0, trackingNumber: 0, userData: nil)))
        XCTAssertEqual(table.selectedRow, 0, "A row moving under a stationary pointer must not replace the keyboard target")
        XCTAssertEqual(mutedCell.imageView?.alphaValue, 1)
        XCTAssertEqual((mutedCell.imageView as? ProjectIconView)?.isGrayscale, false)
        try move(1); try await settle()
        XCTAssertEqual(table.selectedRow, 1)
        XCTAssertTrue(window.firstResponder === editor)
        XCTAssertEqual(conversation.thread?.id, "t2")
        XCTAssertEqual(table.enclosingScrollView?.contentView.bounds.origin, offset)
        XCTAssertEqual(navigation.searchResultsRevision, revision)
        XCTAssertTrue(try cell(0) === firstCell)
        XCTAssertTrue(try cell(1) === mutedCell)
        XCTAssertEqual(firstCell.imageView?.alphaValue, 0.4)
        XCTAssertEqual(currentCell.imageView?.alphaValue, 1)
        window.sendEvent(try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: window.windowNumber, context: nil, characters: "\u{f701}", charactersIgnoringModifiers: "\u{f701}", isARepeat: false, keyCode: 125)))
        try await settle()
        XCTAssertEqual(table.selectedRow, 2, "Arrow navigation must continue from the pointer-highlighted result")
        navigation.search = "pending"
        try move(3)
        XCTAssertEqual(table.selectedRow, 2, "Pointer motion must ignore stale search results")
        navigation.search = "Match"
        table.scrollRowToVisible(80); try await settle()
        let bottom = table.enclosingScrollView?.contentView.bounds.origin
        try move(80); try await settle()
        XCTAssertEqual(table.selectedRow, 80)
        XCTAssertEqual(navigation.searchResults.count, 80, "Hovering More must not fetch a page")
        XCTAssertEqual(table.enclosingScrollView?.contentView.bounds.origin, bottom)
        XCTAssertTrue(window.firstResponder === editor)
    }

    @MainActor func testSidebarModifierArrowsAndEnterKeepSearchRoutingAndComposition() async throws {
        _ = NSApplication.shared
        let store = try await HistoryStore(path: ":memory:")
        try await store.write(["projects": [["id": "p", "title": "Project"]], "threads": [
            ["id": "original", "projectId": "p", "title": "Original", "provider": "codex"],
        ] + (0..<3).map { ["id": "t\($0)", "projectId": "p", "title": "Match \($0)", "provider": "codex", "updatedAt": 3 - $0] as [String: Any] }])
        let navigation = NavigationModel(store: store), conversation = ConversationModel(store: store)
        var sent = 0
        conversation.actions.send = { _, _, _ in sent += 1 }
        await navigation.refresh(); await conversation.open("original"); navigation.selectedThreadID = "original"
        conversation.draft = "Keep this unsent draft"
        XCTAssertTrue(conversation.canSend, "The fixture must be capable of exposing accidental composer submission")
        try await conversation.flushDrafts()
        let window = HeyCodeWindow(navigation: navigation, conversation: conversation)
        window.makeKeyAndOrderFront(nil); defer { window.close() }
        func descendants(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap(descendants) }
        func settle(_ milliseconds: Int = 80) async throws {
            try await Task.sleep(for: .milliseconds(milliseconds)); window.contentView?.layoutSubtreeIfNeeded(); window.displayIfNeeded()
        }
        try await settle(220)
        let content = try XCTUnwrap(window.contentView)
        let field = try XCTUnwrap(descendants(content).compactMap { $0 as? NSTextField }.first { $0.accessibilityIdentifier() == "sidebar-search" })
        func search(_ query: String = "Match") async throws -> (NSTextView, NSTableView?) {
            XCTAssertTrue(window.makeFirstResponder(field))
            let editor = try XCTUnwrap(window.firstResponder as? NSTextView)
            editor.insertText(query, replacementRange: NSRange(location: 0, length: editor.string.utf16.count))
            try await settle(220)
            return (editor, descendants(content).compactMap { $0 as? NSTableView }.first { $0.accessibilityIdentifier() == "sidebar-search-results" })
        }
        func key(_ characters: String, code: UInt16, modifiers: NSEvent.ModifierFlags = []) async throws {
            let composing = (window.firstResponder as? NSTextView)?.hasMarkedText() == true
            let event = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: modifiers, timestamp: 0, windowNumber: window.windowNumber, context: nil, characters: characters, charactersIgnoringModifiers: characters, isARepeat: false, keyCode: code))
            NSApp.postEvent(event, atStart: true)
            let next = try XCTUnwrap(NSApp.nextEvent(matching: .keyDown, until: .distantPast, inMode: .default, dequeue: true))
            if modifiers.contains(.command) {
                let handled = window.performKeyEquivalent(with: next)
                if !composing { XCTAssertTrue(handled, "Sidebar search must own Command navigation: key=\(code) modifiers=\(modifiers)") }
                if !handled { NSApp.sendEvent(next) }
            } else { NSApp.sendEvent(next) }
            try await settle()
        }
        let modifiers: [NSEvent.ModifierFlags] = [[], .option, .shift, .command, .control, [.option, .shift], [.command, .option], [.control, .option]]
        let (editor, initial) = try await search(), table = try XCTUnwrap(initial)
        XCTAssertEqual(navigation.searchResults.map(\.id), ["t0", "t1", "t2"])
        let revision = navigation.searchResultsRevision, caret = NSRange(location: 2, length: 2)
        for flags in modifiers {
            for (down, expected) in [(false, 2), (true, 0), (true, 1), (false, 0)] {
                editor.setSelectedRange(caret)
                try await key(down ? "\u{f701}" : "\u{f700}", code: down ? 125 : 126, modifiers: flags)
                XCTAssertEqual(table.selectedRow, expected, "Arrow modifiers: \(flags)")
                XCTAssertEqual(editor.string, "Match"); XCTAssertEqual(editor.selectedRange(), caret)
                XCTAssertEqual(navigation.search, "Match"); XCTAssertEqual(navigation.searchResultsRevision, revision)
                XCTAssertTrue(window.firstResponder === editor)
                XCTAssertEqual(conversation.thread?.id, "original"); XCTAssertEqual(conversation.draft, "Keep this unsent draft")
                XCTAssertEqual(sent, 0)
            }
        }
        for flags in modifiers {
            for code: UInt16 in [36, 76] {
                let (input, result) = try await search()
                let resultTable = try XCTUnwrap(result)
                resultTable.selectRowIndexes(IndexSet(integer: code == 36 ? 1 : 2), byExtendingSelection: false)
                try await settle()
                input.setSelectedRange(caret)
                try await key(code == 76 ? "\u{3}" : "\r", code: code, modifiers: code == 76 ? flags.union(.numericPad) : flags)
                XCTAssertEqual(conversation.thread?.id, code == 36 ? "t1" : "t2", "Enter opens the highlighted result: key=\(code) modifiers=\(flags)")
                XCTAssertEqual(navigation.search, "", "Opening a result restores the catalog")
                XCTAssertEqual(sent, 0, "Modified Enter in sidebar search must never send a composer draft")
            }
        }
        await conversation.open("original"); navigation.selectedThreadID = "original"; try await settle()
        XCTAssertEqual(conversation.draft, "Keep this unsent draft")
        let (pendingEditor, _) = try await search()
        let entered = DispatchSemaphore(value: 0), release = DispatchSemaphore(value: 0)
        let held = Task.detached { await store.holdForRaceTest(entered: entered, release: release) }
        defer { release.signal() }
        XCTAssertEqual(entered.wait(timeout: .now() + 2), .success)
        pendingEditor.insertText("Absent", replacementRange: NSRange(location: 0, length: pendingEditor.string.utf16.count))
        try await settle(220)
        XCTAssertFalse(navigation.searchResultsCurrent)
        for flags in modifiers {
            try await key("\r", code: 36, modifiers: flags)
            XCTAssertEqual(conversation.thread?.id, "original", "Pending search must not activate a stale result")
            XCTAssertEqual(navigation.search, "Absent"); XCTAssertTrue(window.firstResponder === pendingEditor)
            XCTAssertEqual(sent, 0)
        }
        release.signal(); await held.value; try await settle(220)
        XCTAssertTrue(navigation.searchResultsCurrent); XCTAssertTrue(navigation.searchResults.isEmpty)
        for flags in modifiers {
            for code: UInt16 in [36, 76] {
                try await key(code == 76 ? "\u{3}" : "\r", code: code, modifiers: code == 76 ? flags.union(.numericPad) : flags)
                XCTAssertEqual(conversation.thread?.id, "original"); XCTAssertEqual(navigation.search, "Absent")
                XCTAssertTrue(window.firstResponder === pendingEditor); XCTAssertEqual(sent, 0)
            }
        }
        let (composingEditor, composingResults) = try await search(), composingTable = try XCTUnwrap(composingResults)
        composingTable.selectRowIndexes(IndexSet(integer: 1), byExtendingSelection: false); try await settle()
        for flags in modifiers {
            for (characters, code): (String, UInt16) in [("\u{f700}", 126), ("\u{f701}", 125), ("\r", 36), ("\u{3}", 76)] {
                composingEditor.setMarkedText("Match", selectedRange: NSRange(location: 2, length: 0), replacementRange: NSRange(location: 0, length: composingEditor.string.utf16.count))
                XCTAssertTrue(composingEditor.hasMarkedText())
                try await key(characters, code: code, modifiers: code == 76 ? flags.union(.numericPad) : flags)
                XCTAssertEqual(composingTable.selectedRow, 1, "Composition owns navigation: key=\(code) modifiers=\(flags)")
                XCTAssertEqual(navigation.search, composingEditor.string, "Native composition changes must remain published to search")
                XCTAssertEqual(conversation.thread?.id, "original")
                XCTAssertTrue(window.firstResponder === composingEditor); XCTAssertEqual(sent, 0)
                composingEditor.unmarkText()
            }
        }
        try await key("\u{1b}", code: 53)
        XCTAssertEqual(navigation.search, ""); XCTAssertEqual(conversation.draft, "Keep this unsent draft")
    }

    @MainActor func testFocusAndMarkedTextSurviveViewUpdates() async throws {
        _ = NSApplication.shared
        var text = "Match", focused = false
        func search() -> SidebarSearchField {
            SidebarSearchField(text: Binding(get: { text }, set: { text = $0 }), focused: Binding(get: { focused }, set: { focused = $0 }), command: { _ in false })
        }
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 280, height: 80), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        let host = NSHostingView(rootView: search()); window.contentView = host
        window.makeKeyAndOrderFront(nil); defer { window.close() }
        try await Task.sleep(for: .milliseconds(100))
        func descendants(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap(descendants) }
        let field = try XCTUnwrap(descendants(host).compactMap { $0 as? NSTextField }.first)
        XCTAssertTrue(window.makeFirstResponder(field))
        XCTAssertTrue(focused, "Focus styling must update before the user types")
        XCTAssertTrue(window.makeFirstResponder(nil))
        XCTAssertFalse(focused, "Leaving an untouched search field must clear its focus styling")
        XCTAssertTrue(window.makeFirstResponder(field))
        let editor = try XCTUnwrap(window.firstResponder as? NSTextView)
        editor.insertText("x", replacementRange: NSRange(location: 5, length: 0))
        XCTAssertEqual(text, "Matchx")
        text = "Match"; host.rootView = search(); try await Task.sleep(for: .milliseconds(50))
        XCTAssertEqual(editor.string, "Match", "A reset before the next view update must replace the native edit")
        editor.setMarkedText("候補", selectedRange: NSRange(location: 2, length: 0), replacementRange: NSRange(location: 5, length: 0))
        XCTAssertEqual(text, "Match候補", "Search must follow unfinished composition")
        host.rootView = search(); try await Task.sleep(for: .milliseconds(50))
        XCTAssertTrue(editor.hasMarkedText(), "An unrelated view update must preserve composition")
        XCTAssertEqual(editor.string, "Match候補")
        editor.unmarkText(); XCTAssertTrue(window.makeFirstResponder(nil))
        XCTAssertFalse(focused)
        focused = true; host.rootView = search(); try await Task.sleep(for: .milliseconds(50))
        XCTAssertTrue(window.firstResponder === field.currentEditor(), "Clear-button focus requests must return to the search editor")
    }

    @MainActor func testCompositionKeepsSearchCommandsInTheTextEditor() async throws {
        _ = NSApplication.shared
        let store = try await HistoryStore(path: ":memory:")
        try await store.write(["projects": [["id": "p", "title": "Project"]], "threads": (0..<3).map { ["id": "t\($0)", "projectId": "p", "title": "Match \($0)", "provider": "codex", "updatedAt": 3 - $0] as [String: Any] }])
        let navigation = NavigationModel(store: store), conversation = ConversationModel(store: store)
        await navigation.refresh(); await conversation.open("t2"); navigation.selectedThreadID = "t2"
        let window = HeyCodeWindow(navigation: navigation, conversation: conversation)
        window.makeKeyAndOrderFront(nil); defer { window.close() }
        func descendants(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap(descendants) }
        func settle() async throws { try await Task.sleep(for: .milliseconds(180)); window.contentView?.layoutSubtreeIfNeeded() }
        try await settle()
        let content = try XCTUnwrap(window.contentView)
        let field = try XCTUnwrap(descendants(content).compactMap { $0 as? NSTextField }.first { $0.accessibilityIdentifier() == "sidebar-search" })
        for (characters, code) in [("\u{f701}", UInt16(125)), ("\u{f700}", 126), ("\r", 36), ("\u{1b}", 53)] {
            navigation.search = ""; try await settle()
            XCTAssertTrue(window.makeFirstResponder(field))
            let editor = try XCTUnwrap(window.firstResponder as? NSTextView)
            editor.insertText("Match", replacementRange: NSRange(location: 0, length: editor.string.utf16.count)); try await settle()
            let table = try XCTUnwrap(descendants(content).compactMap { $0 as? NSTableView }.first { $0.accessibilityIdentifier() == "sidebar-search-results" })
            XCTAssertEqual(table.selectedRow, 0)
            editor.setMarkedText("Match", selectedRange: NSRange(location: 5, length: 0), replacementRange: NSRange(location: 0, length: 5))
            XCTAssertTrue(editor.hasMarkedText())
            let key = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: window.windowNumber, context: nil, characters: characters, charactersIgnoringModifiers: characters, isARepeat: false, keyCode: code))
            window.sendEvent(key); try await settle()
            XCTAssertEqual(navigation.search, "Match", "Key \(code) must not clear the query while composing")
            XCTAssertEqual(table.selectedRow, 0, "Key \(code) must not move the search highlight while composing")
            XCTAssertEqual(conversation.thread?.id, "t2", "Key \(code) must not open a search result while composing")
            XCTAssertTrue(window.firstResponder === editor)
            editor.unmarkText()
        }
    }
}
