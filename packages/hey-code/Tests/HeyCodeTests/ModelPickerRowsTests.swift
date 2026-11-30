import AppKit
import SwiftUI
import XCTest
@testable import HeyCode

final class ModelPickerRowsTests: XCTestCase {
    @MainActor func testOverflowAndScrollerPreferencesKeepEqualPaddingAndSearchFocus() async throws {
        _ = NSApplication.shared
        let models = (0..<2000).map { ChatModel(id: "m\($0)", provider: "codex", title: $0 == 0 ? "Unique singleton" : String(format: "Model %04d", $0), efforts: []) }
        var chosen: [String] = []
        let host = NSHostingView(rootView: ModelPicker(models: models, selected: "m0") { chosen.append($0.id) })
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 360, height: 346), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false; window.contentView = host
        window.makeKeyAndOrderFront(nil); defer { window.close() }
        func descendants(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap(descendants) }
        func settle() async throws { try await Task.sleep(for: .milliseconds(100)); host.layoutSubtreeIfNeeded(); window.displayIfNeeded() }
        try await settle()
        let table = try XCTUnwrap(descendants(host).compactMap { $0 as? NSTableView }.first)
        let scroll = try XCTUnwrap(table.enclosingScrollView), search = try XCTUnwrap(window.firstResponder as? NSTextView)
        XCTAssertEqual(table.numberOfRows, 2000)
        let width = table.bounds.width
        for query in ["Unique singleton", ""] {
            search.selectAll(nil); search.insertText(query, replacementRange: NSRange(location: NSNotFound, length: 0)); try await settle()
            XCTAssertEqual(table.numberOfRows, query.isEmpty ? 2000 : 1)
            for preference in [NSScroller.Style.legacy, .overlay] {
                scroll.scrollerStyle = preference; scroll.tile(); try await settle()
                XCTAssertEqual(scroll.scrollerStyle, .overlay)
                XCTAssertTrue(scroll.verticalScroller is CodeScroller)
                XCTAssertEqual(table.bounds.width, width, accuracy: 0.5)
                let row = table.convert(table.rect(ofRow: 0), to: scroll)
                XCTAssertEqual(row.minX, 8, accuracy: 0.5)
                XCTAssertEqual(scroll.bounds.maxX - row.maxX, 8, accuracy: 0.5)
                XCTAssertTrue(window.firstResponder === search); XCTAssertEqual(search.string, query)
            }
        }
        var rendered = 0
        table.enumerateAvailableRowViews { _, _ in rendered += 1 }
        XCTAssertLessThan(rendered, 40, "Thousands of models must only instantiate visible rows")
        search.doCommand(by: #selector(NSResponder.scrollToEndOfDocument(_:))); try await settle()
        XCTAssertEqual(table.selectedRow, 1999)
        XCTAssertTrue(table.visibleRect.contains(table.rect(ofRow: 1999)), "Keyboard navigation reveals the entire final row")
        search.doCommand(by: #selector(NSResponder.insertNewline(_:))); try await settle()
        XCTAssertEqual(chosen, ["m1999"]); XCTAssertTrue(window.firstResponder === search)
        search.setMarkedText("候", selectedRange: NSRange(location: 1, length: 0), replacementRange: NSRange(location: 0, length: search.string.utf16.count))
        scroll.scrollerStyle = .legacy; scroll.tile(); try await settle()
        XCTAssertTrue(search.hasMarkedText()); XCTAssertTrue(window.firstResponder === search)
        XCTAssertEqual(chosen, ["m1999"])
        search.unmarkText()
    }

    @MainActor func testEffortRowsKeepWidthAndExposeOnlyEnabledCurrentActions() async throws {
        _ = NSApplication.shared
        let efforts: [String?] = [nil] + (0..<30).map { Optional("level \($0)") }
        var selected: [Int] = []
        func rows(_ choices: [String?], enabled: Bool, reveal: Int) -> ModelPickerRows {
            ModelPickerRows(choices: .efforts(choices), selected: choices.firstIndex(of: "level 29"), highlighted: choices.count - 1, enabled: enabled, scrollRequest: reveal, hover: { _, _ in }) { selected.append($0) }
        }
        let host = NSHostingView(rootView: rows(efforts, enabled: true, reveal: 0))
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 191, height: 298), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false; window.contentView = host
        window.makeKeyAndOrderFront(nil); defer { window.close() }
        func descendants(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap(descendants) }
        func settle() async throws { try await Task.sleep(for: .milliseconds(100)); host.layoutSubtreeIfNeeded(); window.displayIfNeeded() }
        try await settle()
        let table = try XCTUnwrap(descendants(host).compactMap { $0 as? NSTableView }.first)
        let scroll = try XCTUnwrap(table.enclosingScrollView), width = table.bounds.width
        XCTAssertEqual(table.numberOfRows, 31)
        XCTAssertTrue(table.visibleRect.contains(table.rect(ofRow: 30)))
        let last = try XCTUnwrap(table.view(atColumn: 0, row: 30, makeIfNecessary: true))
        XCTAssertTrue(last.accessibilityPerformPress()); XCTAssertEqual(selected, [30])
        for preference in [NSScroller.Style.legacy, .overlay] {
            scroll.scrollerStyle = preference; scroll.tile(); try await settle()
            XCTAssertEqual(scroll.scrollerStyle, .overlay); XCTAssertTrue(scroll.verticalScroller is CodeScroller)
            XCTAssertEqual(table.bounds.width, width, accuracy: 0.5)
            let slot = try XCTUnwrap(scroll.verticalScroller).rect(for: .knobSlot)
            XCTAssertEqual(slot.width, 6, accuracy: 0.5)
        }
        host.rootView = rows(efforts, enabled: false, reveal: 1); try await settle()
        XCTAssertFalse(last.accessibilityPerformPress()); XCTAssertEqual(selected, [30])
        host.rootView = rows([nil], enabled: true, reveal: 2); try await settle()
        XCTAssertEqual(table.bounds.width, width, accuracy: 0.5)
        let first = try XCTUnwrap(table.view(atColumn: 0, row: 0, makeIfNecessary: true))
        XCTAssertEqual(first.accessibilityLabel(), "Default")
        XCTAssertTrue(first.accessibilityPerformPress()); XCTAssertEqual(selected, [30, 0])
    }

    @MainActor func testDuplicateModelIDsHaveOneCheckedProviderAndActivateTheirOwnRows() async throws {
        _ = NSApplication.shared
        let models = [
            ChatModel(id: "shared", provider: "codex", title: "Codex shared model", efforts: []),
            ChatModel(id: "shared", provider: "claude", title: "Claude shared model", efforts: [])
        ]
        var chosen: [ChatModel] = []
        func rows(selected: Int?) -> ModelPickerRows {
            ModelPickerRows(choices: .models(models), selected: selected, highlighted: 0, enabled: true, scrollRequest: 0, hover: { _, _ in }) { chosen.append(models[$0]) }
        }
        let host = NSHostingView(rootView: rows(selected: 1))
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 360, height: 150), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false; window.contentView = host
        window.makeKeyAndOrderFront(nil); defer { window.close() }
        func descendants(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap(descendants) }
        func settle() async throws { try await Task.sleep(for: .milliseconds(100)); host.layoutSubtreeIfNeeded(); window.displayIfNeeded() }
        try await settle()
        let table = try XCTUnwrap(descendants(host).compactMap { $0 as? NSTableView }.first)
        let codex = try XCTUnwrap(table.view(atColumn: 0, row: 0, makeIfNecessary: true))
        let claude = try XCTUnwrap(table.view(atColumn: 0, row: 1, makeIfNecessary: true))
        XCTAssertEqual(table.selectedRow, 0, "Keyboard highlighting is separate from the saved selection")
        XCTAssertFalse(codex.isAccessibilitySelected()); XCTAssertTrue(claude.isAccessibilitySelected())
        XCTAssertEqual(codex.accessibilityLabel(), "Codex shared model")
        XCTAssertEqual(claude.accessibilityLabel(), "Claude shared model")
        XCTAssertTrue(codex.accessibilityPerformPress()); XCTAssertTrue(claude.accessibilityPerformPress())
        XCTAssertEqual(chosen, models)

        host.rootView = rows(selected: 0); try await settle()
        XCTAssertTrue(codex.isAccessibilitySelected()); XCTAssertFalse(claude.isAccessibilitySelected())
        host.rootView = rows(selected: nil); try await settle()
        XCTAssertFalse(codex.isAccessibilitySelected()); XCTAssertFalse(claude.isAccessibilitySelected())
    }
}
