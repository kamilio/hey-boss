import AppKit
import SwiftUI
import XCTest
@testable import HeyCode

final class PickerNavigationTests: XCTestCase {
    @MainActor func testModifiedReturnAppliesHighlightedModelWithoutEditingSearch() async throws {
        _ = NSApplication.shared
        var chosen: [String] = []
        let models = [ChatModel(id: "first", provider: "codex", title: "Catalog first", efforts: []), ChatModel(id: "second", provider: "codex", title: "Catalog second", efforts: [])]
        let host = NSHostingView(rootView: ModelPicker(models: models, selected: "first") { chosen.append($0.id) })
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 360, height: 346), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false; window.contentView = host
        window.makeKeyAndOrderFront(nil); defer { window.close() }
        func settle() async throws { try await Task.sleep(for: .milliseconds(100)); host.layoutSubtreeIfNeeded(); window.displayIfNeeded() }
        func key(_ characters: String, code: UInt16, modifiers: NSEvent.ModifierFlags = []) async throws {
            let event = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: modifiers, timestamp: 0, windowNumber: window.windowNumber, context: nil, characters: characters, charactersIgnoringModifiers: characters, isARepeat: false, keyCode: code))
            NSApp.postEvent(event, atStart: true)
            let next = try XCTUnwrap(NSApp.nextEvent(matching: .keyDown, until: Date(), inMode: .default, dequeue: true))
            if modifiers.contains(.command) { _ = window.performKeyEquivalent(with: next) }
            else { NSApp.sendEvent(next) }
            try await settle()
        }
        try await settle()
        let editor = try XCTUnwrap(window.firstResponder as? NSTextView)
        for (code, modifiers) in [(UInt16(36), NSEvent.ModifierFlags.shift), (36, .option), (36, .control), (36, .command), (76, [.command, .numericPad])] {
            editor.selectAll(nil); editor.insertText("", replacementRange: NSRange(location: NSNotFound, length: 0)); try await settle()
            editor.selectAll(nil); editor.insertText("Catalog", replacementRange: NSRange(location: NSNotFound, length: 0)); try await settle()
            try await key("\u{f701}", code: 125)
            let count = chosen.count, caret = NSRange(location: 2, length: 1)
            editor.setSelectedRange(caret)
            try await key(code == 76 ? "\u{3}" : "\r", code: code, modifiers: modifiers)
            XCTAssertEqual(chosen.count, count + 1, "Modified Return should apply the highlighted model: \(modifiers)")
            XCTAssertEqual(chosen.last, "second")
            XCTAssertEqual(editor.string, "Catalog"); XCTAssertEqual(editor.selectedRange(), caret)
            XCTAssertTrue(window.firstResponder === editor)
        }
        for modifiers: NSEvent.ModifierFlags in [.shift, .option, .control, .command] {
            editor.setMarkedText("Catalog", selectedRange: NSRange(location: 1, length: 0), replacementRange: NSRange(location: 0, length: editor.string.utf16.count))
            XCTAssertTrue(editor.hasMarkedText())
            let count = chosen.count
            try await key("\r", code: 36, modifiers: modifiers)
            XCTAssertEqual(chosen.count, count, "Confirming composition must not configure a model")
            editor.unmarkText()
        }
    }

    @MainActor func testCommandSearchIgnoresModifiedReturnWithoutEditingQuery() async throws {
        _ = NSApplication.shared
        let store = try await HistoryStore(path: ":memory:")
        try await store.write(["projects": [["id": "p", "title": "Project"]], "threads": [["id": "t", "projectId": "p", "title": "Needle thread", "provider": "codex"]]])
        var chosen: [String] = []
        let host = NSHostingView(rootView: CommandPalette(store: store, open: { chosen.append($0) }, chooseProject: { _ in XCTFail("Unexpected project") }, newThread: { _ in XCTFail("Unexpected new chat") }))
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 576, height: 420), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false; window.contentView = host
        window.makeKeyAndOrderFront(nil); defer { window.close() }
        func settle() async throws { try await Task.sleep(for: .milliseconds(200)); host.layoutSubtreeIfNeeded(); window.displayIfNeeded() }
        func enter(_ modifiers: NSEvent.ModifierFlags) async throws {
            let event = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: modifiers, timestamp: 0, windowNumber: window.windowNumber, context: nil, characters: "\r", charactersIgnoringModifiers: "\r", isARepeat: false, keyCode: 36))
            NSApp.postEvent(event, atStart: true)
            NSApp.sendEvent(try XCTUnwrap(NSApp.nextEvent(matching: .keyDown, until: Date(), inMode: .default, dequeue: true)))
            try await settle()
        }
        try await settle()
        let editor = try XCTUnwrap(window.firstResponder as? NSTextView)
        for modifiers: NSEvent.ModifierFlags in [.shift, .option, .control, .command] {
            editor.selectAll(nil); editor.insertText("Needle", replacementRange: NSRange(location: NSNotFound, length: 0)); try await settle()
            let count = chosen.count, caret = NSRange(location: 2, length: 1)
            editor.setSelectedRange(caret)
            try await enter(modifiers)
            XCTAssertEqual(chosen.count, count, "Modified Return must not open a Cmd+K result: \(modifiers)")
            XCTAssertEqual(editor.string, "Needle"); XCTAssertEqual(editor.selectedRange(), caret)
            XCTAssertTrue(window.firstResponder === editor)
        }
        editor.selectAll(nil); editor.insertText("Needle", replacementRange: NSRange(location: NSNotFound, length: 0)); try await settle()
        let count = chosen.count
        try await enter([])
        XCTAssertEqual(chosen.count, count + 1); XCTAssertEqual(chosen.last, "t")
    }

    @MainActor func testModelEdgeAndOptionNavigationPreservesSearchAndComposition() async throws {
        _ = NSApplication.shared
        let models = [ChatModel(id: "unrelated-first", provider: "claude", title: "Unrelated first", efforts: [])]
            + (0..<50).map { ChatModel(id: "m\($0)", provider: "codex", title: String(format: "Catalog %02d", $0), efforts: []) }
            + [ChatModel(id: "unrelated-last", provider: "claude", title: "Unrelated last", efforts: [])]
        var selected: [String] = []
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 360, height: 346), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        let host = NSHostingView(rootView: ModelPicker(models: models, selected: "m25") { selected.append($0.id) })
        window.contentView = host; window.makeKeyAndOrderFront(nil); defer { window.close() }
        func settle() async throws {
            try await Task.sleep(for: .milliseconds(120))
            host.layoutSubtreeIfNeeded(); window.displayIfNeeded()
        }
        func key(_ characters: String, code: UInt16, modifiers: NSEvent.ModifierFlags = []) async throws {
            let event = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: modifiers, timestamp: 0, windowNumber: window.windowNumber, context: nil, characters: characters, charactersIgnoringModifiers: characters, isARepeat: false, keyCode: code))
            NSApp.postEvent(event, atStart: true)
            NSApp.sendEvent(try XCTUnwrap(NSApp.nextEvent(matching: .keyDown, until: Date(), inMode: .default, dequeue: true)))
            try await settle()
        }
        try await settle()
        let editor = try XCTUnwrap(window.firstResponder as? NSTextView), query = "Catalog"
        editor.insertText(query, replacementRange: NSRange(location: 0, length: 0)); try await settle()
        for (characters, code, expected) in [("\u{f72b}", UInt16(119), "m49"), ("\u{f729}", UInt16(115), "m0")] {
            let count = selected.count
            editor.setSelectedRange(NSRange(location: 1, length: 2))
            try await key(characters, code: code)
            XCTAssertEqual(selected.count, count, "Navigation must not apply a model")
            XCTAssertEqual(editor.string, query)
            XCTAssertEqual(editor.selectedRange(), NSRange(location: code == 119 ? query.utf16.count : 0, length: 0))
            XCTAssertTrue(window.firstResponder === editor)
            try await key("\r", code: 36)
            XCTAssertEqual(selected.count, count + 1)
            XCTAssertEqual(selected.last, expected, "Return applies the first/last filtered model, including offscreen results")
            XCTAssertEqual(editor.string, query)
            XCTAssertTrue(window.firstResponder === editor)
        }
        for (up, expected) in [(true, "m49"), (false, "m0"), (false, "m1"), (true, "m0")] {
            let count = selected.count, caret = NSRange(location: 2, length: 0)
            editor.setSelectedRange(caret)
            try await key(up ? "\u{f700}" : "\u{f701}", code: up ? 126 : 125, modifiers: .option)
            XCTAssertEqual(selected.count, count, "Option arrows navigate without applying a model")
            XCTAssertEqual(editor.string, query)
            XCTAssertEqual(editor.selectedRange(), caret, "Option arrows must preserve the search caret")
            XCTAssertTrue(window.firstResponder === editor)
            try await key("\r", code: 36)
            XCTAssertEqual(selected.count, count + 1)
            XCTAssertEqual(selected.last, expected, "Option arrows move one model and wrap at either end")
        }
        try await key("\u{f701}", code: 125)
        for (characters, code, modifiers) in [
            ("\u{f729}", UInt16(115), NSEvent.ModifierFlags()), ("\u{f72b}", 119, []), ("\u{f700}", 126, .option), ("\u{f701}", 125, .option),
        ] {
            let count = selected.count
            editor.setMarkedText(query, selectedRange: NSRange(location: 1, length: 0), replacementRange: NSRange(location: 0, length: query.utf16.count))
            XCTAssertTrue(editor.hasMarkedText())
            try await key(characters, code: code, modifiers: modifiers)
            XCTAssertEqual(selected.count, count)
            XCTAssertEqual(editor.string, query)
            XCTAssertTrue(window.firstResponder === editor)
            editor.unmarkText(); try await key("\r", code: 36)
            XCTAssertEqual(selected.count, count + 1)
            XCTAssertEqual(selected.last, "m1", "Edge and Option navigation during composition must keep the interior result highlighted")
        }
        for up in [true, false] {
            let count = selected.count
            editor.setSelectedRange(NSRange(location: 2, length: 0))
            try await key(up ? "\u{f700}" : "\u{f701}", code: up ? 126 : 125, modifiers: [.option, .shift])
            XCTAssertEqual(editor.selectedRange(), up ? NSRange(location: 0, length: 2) : NSRange(location: 2, length: query.utf16.count - 2), "Option+Shift arrows retain native text selection")
            XCTAssertEqual(editor.string, query)
            XCTAssertTrue(window.firstResponder === editor)
            XCTAssertEqual(selected.count, count)
            try await key("\r", code: 36)
            XCTAssertEqual(selected.count, count + 1)
            XCTAssertEqual(selected.last, "m1", "Extending text selection must not navigate models")
        }
    }

    @MainActor func testPickerEdgeAndOptionNavigationPreservesSearchWithoutPaging() async throws {
        _ = NSApplication.shared
        let store = try await HistoryStore(path: ":memory:")
        let projects = (0..<100).map { ["id": "p\($0)", "title": String(format: "Catalog %03d", $0)] }
            + (0..<3).map { ["id": "s\($0)", "title": "Small \($0)"] }
        let threads = (0..<100).map { ["id": "t\($0)", "projectId": "p0", "title": "Catalog chat \($0)", "provider": "codex", "updatedAt": 100 - $0] as [String: Any] }
            + (0..<3).map { ["id": "st\($0)", "projectId": "s0", "title": "Small chat \($0)", "provider": "codex", "updatedAt": 3 - $0] as [String: Any] }
        try await store.write(["projects": projects, "threads": threads])
        for commands in [false, true] {
            var actions = 0
            let content: AnyView = commands
                ? AnyView(CommandPalette(store: store, open: { _ in actions += 1 }, chooseProject: { _ in actions += 1 }, newThread: { _ in actions += 1 }))
                : AnyView(ProjectSelector(store: store, selected: nil) { _ in actions += 1 })
            let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: commands ? 576 : 288, height: 320), styleMask: [.titled], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            let host = NSHostingView(rootView: content); window.contentView = host
            window.makeKeyAndOrderFront(nil); defer { window.close() }
            func settle() async throws {
                try await Task.sleep(for: .milliseconds(250))
                host.layoutSubtreeIfNeeded(); window.displayIfNeeded()
            }
            func key(_ characters: String, code: UInt16, modifiers: NSEvent.ModifierFlags = []) async throws {
                let event = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: modifiers, timestamp: 0, windowNumber: window.windowNumber, context: nil, characters: characters, charactersIgnoringModifiers: characters, isARepeat: false, keyCode: code))
                NSApp.postEvent(event, atStart: true)
                NSApp.sendEvent(try XCTUnwrap(NSApp.nextEvent(matching: .keyDown, until: Date(), inMode: .default, dequeue: true)))
                try await settle()
            }
            try await settle()
            let editor = try XCTUnwrap(window.firstResponder as? NSTextView)
            func descendants(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap(descendants) }
            let table = try XCTUnwrap(descendants(host).compactMap { $0 as? NSTableView }.first)
            let paletteRows = table.delegate as? CommandPaletteRows.Coordinator
            let projectRows = table.delegate as? ProjectSelectorRows.Coordinator
            for query in ["Small", "Catalog"] {
                editor.selectAll(nil); editor.insertText(query, replacementRange: NSRange(location: NSNotFound, length: 0))
                try await settle()
                let rowCount = table.numberOfRows, long = query == "Catalog"
                if commands {
                    let rows = try XCTUnwrap(paletteRows)
                    XCTAssertEqual(rows.owner.model.visibleProjects.count, long ? 8 : 3)
                    XCTAssertEqual(rows.owner.model.threads.count, long ? 80 : 3)
                } else {
                    XCTAssertEqual(try XCTUnwrap(projectRows).owner.projects.count, long ? 80 : 3)
                }
                for (characters, code, end) in [("\u{f72b}", UInt16(119), true), ("\u{f729}", UInt16(115), false)] {
                    editor.setSelectedRange(NSRange(location: 1, length: 2))
                    try await key(characters, code: code)
                    XCTAssertEqual(editor.selectedRange(), NSRange(location: end ? query.utf16.count : 0, length: 0))
                    XCTAssertEqual(editor.string, query)
                    XCTAssertTrue(window.firstResponder === editor)
                    XCTAssertEqual(table.numberOfRows, rowCount, "End must highlight More without loading another page")
                    XCTAssertTrue(table.visibleRect.intersects(table.rect(ofRow: table.selectedRow)), "The destination must scroll into view")
                    if commands {
                        let rows = try XCTUnwrap(paletteRows)
                        let expected: CommandPaletteSelection = end ? (long ? .moreThreads : .thread("st2")) : .project(long ? "p0" : "s0")
                        XCTAssertEqual(rows.owner.selection, expected)
                        XCTAssertEqual(rows.value(for: table.selectedRow), expected)
                        XCTAssertEqual(rows.owner.model.query, query)
                        XCTAssertFalse(rows.owner.model.loading)
                    } else {
                        let rows = try XCTUnwrap(projectRows)
                        let expected: ProjectPickerSelection = end ? (long ? .more : .project("s2")) : .project(long ? "p0" : "s0")
                        XCTAssertEqual(rows.owner.selection, expected)
                        XCTAssertEqual(rows.value(for: table.selectedRow), expected)
                        XCTAssertFalse(rows.owner.loading)
                    }
                    XCTAssertEqual(actions, 0)
                }
                let firstRow = table.selectedRow, caret = NSRange(location: 2, length: 0)
                for (up, expectedRow) in [(true, rowCount - 1), (false, firstRow), (false, firstRow + 1), (true, firstRow)] {
                    editor.setSelectedRange(caret)
                    try await key(up ? "\u{f700}" : "\u{f701}", code: up ? 126 : 125, modifiers: .option)
                    XCTAssertEqual(table.selectedRow, expectedRow, "Option arrows move one result and wrap at either end")
                    XCTAssertEqual(editor.string, query)
                    XCTAssertEqual(editor.selectedRange(), caret, "Option arrows must preserve the search caret")
                    XCTAssertTrue(window.firstResponder === editor)
                    XCTAssertEqual(table.numberOfRows, rowCount, "Wrapping onto More must not load a page")
                    XCTAssertEqual(actions, 0)
                }
                try await key("\u{f701}", code: 125)
                let highlighted = table.selectedRow
                XCTAssertGreaterThan(highlighted, commands ? 1 : 0, "Composition starts with an interior result highlighted")
                for (characters, code) in [("\u{f729}", UInt16(115)), ("\u{f72b}", UInt16(119))] {
                    editor.setMarkedText(query, selectedRange: NSRange(location: 1, length: 0), replacementRange: NSRange(location: 0, length: query.utf16.count))
                    XCTAssertTrue(editor.hasMarkedText())
                    try await key(characters, code: code)
                    XCTAssertEqual(table.selectedRow, highlighted, "Home/End during composition must not navigate results")
                    XCTAssertTrue(window.firstResponder === editor)
                    XCTAssertEqual(actions, 0)
                    editor.unmarkText()
                }
            }
            try await key("\r", code: 36)
            XCTAssertEqual(actions, 1, "Only Return activates the highlighted result")
        }
    }
}
