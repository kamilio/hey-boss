import AppKit
import SQLite3
import SwiftUI
import XCTest
@testable import HeyCode

final class ProjectPopoverTests: XCTestCase {
    @MainActor func testCanonicalEquivalentEditorReplacementReloadsSelector() async throws {
        _ = NSApplication.shared
        let store = try await HistoryStore(path: ":memory:")
        try await store.write(["projects": [["id": "p", "title": "é"]]])
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 288, height: 250), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = NSHostingView(rootView: ProjectSelector(store: store, selected: nil) { _ in })
        window.makeKeyAndOrderFront(nil); defer { window.close() }
        try await Task.sleep(for: .milliseconds(250))
        let editor = try XCTUnwrap(window.firstResponder as? NSTextView)
        func descendants(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap(descendants) }
        let table = try XCTUnwrap(descendants(try XCTUnwrap(window.contentView)).compactMap { $0 as? NSTableView }.first)
        let rows = try XCTUnwrap(table.delegate as? ProjectSelectorRows.Coordinator)
        for (text, expected) in [("é", ["p"]), ("e\u{301}", []), ("é", ["p"])] {
            editor.selectAll(nil); editor.insertText(text, replacementRange: NSRange(location: NSNotFound, length: 0))
            try await Task.sleep(for: .milliseconds(250)); window.contentView?.layoutSubtreeIfNeeded()
            XCTAssertTrue(rows.owner.resultsCurrent)
            XCTAssertEqual(rows.owner.projects.map(\.id), expected, "Query UTF-16: \(Array(text.utf16))")
            XCTAssertEqual(Array(editor.string.utf16), Array(text.utf16))
        }
    }

    @MainActor func testProjectSearchFindsContiguousTextInsideNames() async throws {
        _ = NSApplication.shared
        let store = try await HistoryStore(path: ":memory:")
        try await store.write(["projects": [
            ["id": "a", "title": "Alpha Beta"], ["id": "b", "title": "Project navigation", "path": "/work/native-tools"],
            ["id": "c", "title": "Café Notes"], ["id": "d", "title": "Rates 100%_ready"],
            ["id": "e", "title": "Beta Alpha"], ["id": "f", "title": "カフェ・道具"],
            ["id": "g", "title": "Łódź tools"], ["id": "h", "title": "Ａlpha width"],
            ["id": "i", "title": "ガイド"], ["id": "j", "title": "नमस्ते"],
            ["id": "k", "title": "Alpha-Beta"], ["id": "l", "title": "Straße"],
        ]])
        var chosen: [String?] = []
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 288, height: 300), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = NSHostingView(rootView: ProjectSelector(store: store, selected: nil) { chosen.append($0?.id) })
        window.makeKeyAndOrderFront(nil); defer { window.close() }
        func descendants(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap(descendants) }
        try await Task.sleep(for: .milliseconds(200))
        let editor = try XCTUnwrap(window.firstResponder as? NSTextView)
        let table = try XCTUnwrap(descendants(try XCTUnwrap(window.contentView)).compactMap { $0 as? NSTableView }.first)
        let rows = try XCTUnwrap(table.delegate as? ProjectSelectorRows.Coordinator)
        for (query, expected) in [("roj", ["b"]), ("ha be", ["a", "k"]), ("al be", []), ("CAFE", ["c"]), ("%_", ["d"]), ("フェ", ["f"]), ("ive-tools", ["b"]), ("lodz", ["g"]), ("alpha width", ["h"]), ("नमसत", []), ("strasse", []), ("alpha beta", ["a", "k"]), ("ガ", ["f", "i"]), ("beta alpha", ["e"])] {
            editor.selectAll(nil); editor.insertText(query, replacementRange: NSRange(location: NSNotFound, length: 0))
            try await Task.sleep(for: .milliseconds(200)); window.contentView?.layoutSubtreeIfNeeded()
            XCTAssertTrue(rows.owner.resultsCurrent)
            XCTAssertEqual(rows.owner.projects.map(\.id), expected, "Project query: \(query)")
            XCTAssertTrue(window.firstResponder === editor)
            XCTAssertEqual(editor.string, query)
        }
        window.sendEvent(try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: window.windowNumber, context: nil, characters: "\r", charactersIgnoringModifiers: "\r", isARepeat: false, keyCode: 36)))
        try await Task.sleep(for: .milliseconds(30))
        XCTAssertEqual(chosen, ["e"])
    }

    @MainActor func testOpenSelectorRefreshPreservesBrowsedPagesAndSearchPosition() async throws {
        _ = NSApplication.shared
        let store = try await HistoryStore(path: ":memory:")
        try await store.write(["projects": (0..<320).map { ["id": "p\($0)", "title": String(format: "Workspace %03d", $0)] }])
        let navigation = NavigationModel(store: store)
        await navigation.refresh()
        let window = NSWindow(contentRect: NSRect(x: 200, y: 200, width: 500, height: 500), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        let anchor = ProjectPopover.Anchor(frame: NSRect(x: 20, y: 430, width: 28, height: 28))
        window.contentView?.addSubview(anchor)
        window.makeKeyAndOrderFront(nil)
        defer { anchor.close(keyboard: false); window.close() }
        func descendants(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap(descendants) }
        func settle() async throws { try await Task.sleep(for: .milliseconds(250)); window.contentView?.layoutSubtreeIfNeeded() }
        func refresh() async throws {
            await navigation.refresh()
            anchor.show(store: store, selected: "p319", revision: navigation.catalogRevision)
            try await settle()
        }
        anchor.show(store: store, selected: "p319", revision: navigation.catalogRevision)
        try await settle()
        let panel = try XCTUnwrap(window.childWindows?.first as? ProjectPopover.Panel)
        let table = try XCTUnwrap(descendants(try XCTUnwrap(panel.contentView)).compactMap { $0 as? NSTableView }.first)
        let rows = try XCTUnwrap(table.delegate as? ProjectSelectorRows.Coordinator)
        let scroll = try XCTUnwrap(table.enclosingScrollView)
        let editor = try XCTUnwrap(panel.firstResponder as? NSTextView)
        XCTAssertEqual(rows.owner.projects.first?.id, "p0", "Selection must not change catalog order")
        XCTAssertFalse(rows.owner.projects.contains { $0.id == "p319" })
        rows.owner.choose(.more, false); try await settle()
        XCTAssertEqual(rows.owner.projects.count, 160)
        let originalOrder = rows.owner.projects.map(\.id)
        rows.owner.hover(.project("p110"), NSPoint(x: NSEvent.mouseLocation.x + 100, y: NSEvent.mouseLocation.y))
        try await settle()
        let firstRow = try XCTUnwrap(rows.row(for: .project("p105")))
        scroll.contentView.scroll(to: NSPoint(x: scroll.contentView.bounds.minX, y: table.rect(ofRow: firstRow).minY + 7))
        scroll.reflectScrolledClipView(scroll.contentView)
        let originalOrigin = scroll.contentView.bounds.origin
        try await store.write(["projects": [["id": "p120", "title": "Workspace 120 renamed", "iconPath": "brand.svg"]]])
        try await refresh()
        XCTAssertFalse(navigation.groups.contains { $0.project.id == "p120" }, "The changed project is outside navigation's first page")
        XCTAssertEqual(rows.owner.projects.map(\.id), originalOrder, "Refreshing metadata must retain every browsed page and its order")
        let renamed = try XCTUnwrap(rows.owner.projects.first { $0.id == "p120" })
        XCTAssertEqual(renamed.title, "Workspace 120 renamed")
        XCTAssertEqual(renamed.iconPath, "brand.svg")
        XCTAssertTrue(panel.firstResponder === editor)
        XCTAssertEqual(editor.string, "")
        XCTAssertEqual(rows.value(for: table.selectedRow), .project("p110"))
        XCTAssertEqual(scroll.contentView.bounds.minY, originalOrigin.y, accuracy: 1)

        editor.insertText("Workspace", replacementRange: NSRange(location: NSNotFound, length: 0)); try await settle()
        rows.owner.choose(.more, false); try await settle()
        XCTAssertEqual(rows.owner.projects.count, 160)
        let filteredOrder = rows.owner.projects.map(\.id)
        editor.setSelectedRange(NSRange(location: 3, length: 2))
        rows.owner.hover(.project("p105"), NSPoint(x: NSEvent.mouseLocation.x + 101, y: NSEvent.mouseLocation.y))
        try await settle()
        let visibleRow = try XCTUnwrap(rows.row(for: .project("p100")))
        scroll.contentView.scroll(to: NSPoint(x: scroll.contentView.bounds.minX, y: table.rect(ofRow: visibleRow).minY + 7))
        scroll.reflectScrolledClipView(scroll.contentView)
        let visibleOffset = table.rect(ofRow: visibleRow).minY - scroll.contentView.bounds.minY
        try await store.write(["projects": [
            ["id": "p20", "title": "Other 020"],
            ["id": "p300", "title": "Workspace 040 newcomer"],
        ]])
        try await refresh()
        XCTAssertEqual(rows.owner.projects.count, 160)
        XCTAssertFalse(rows.owner.projects.contains { $0.id == "p20" }, "A renamed project must leave results when it stops matching")
        XCTAssertTrue(rows.owner.projects.contains { $0.id == "p300" }, "An unseen project renamed into the browsed range must appear")
        XCTAssertEqual(rows.owner.projects.filter { $0.id != "p300" }.map(\.id), filteredOrder.filter { $0 != "p20" }, "Surviving rows keep their browsing order")
        XCTAssertTrue(panel.firstResponder === editor)
        XCTAssertEqual(editor.string, "Workspace")
        XCTAssertEqual(editor.selectedRange(), NSRange(location: 3, length: 2))
        XCTAssertEqual(rows.value(for: table.selectedRow), .project("p105"))
        let refreshedVisibleRow = try XCTUnwrap(rows.row(for: .project("p100")))
        XCTAssertEqual(table.rect(ofRow: refreshedVisibleRow).minY - scroll.contentView.bounds.minY, visibleOffset, accuracy: 1, "Removing a row above the viewport preserves the visible project and its offset")
        let refreshedOrder = rows.owner.projects.map(\.id)
        rows.owner.choose(.more, false); try await settle()
        let continued = rows.owner.projects.map(\.id)
        XCTAssertEqual(Array(continued.prefix(refreshedOrder.count)), refreshedOrder)
        XCTAssertEqual(continued.count, 240, "The next page resumes after the original cursor")
        XCTAssertEqual(Set(continued).count, continued.count, "A renamed project cannot be added twice")
        XCTAssertTrue(continued.contains("p160"))
        XCTAssertTrue(continued.contains("p239"))
        XCTAssertTrue(rows.owner.hasMore)

        try await store.write(["projects": [["id": "p10", "title": "Workspace 010 updated during paging", "iconPath": "late.svg"]]])
        await navigation.refresh()
        let entered = DispatchSemaphore(value: 0), release = DispatchSemaphore(value: 0)
        let held = Task.detached { await store.holdForRaceTest(entered: entered, release: release) }
        defer { release.signal() }
        XCTAssertEqual(entered.wait(timeout: .now() + 2), .success)
        rows.owner.choose(.more, false); try await settle()
        XCTAssertTrue(rows.owner.loading)
        anchor.show(store: store, selected: "p319", revision: navigation.catalogRevision)
        try await settle()
        release.signal(); await held.value; try await settle()
        XCTAssertEqual(rows.owner.projects.first(where: { $0.id == "p10" })?.iconPath, "late.svg", "An update arriving during paging must reach earlier loaded rows")
        XCTAssertEqual(rows.owner.projects.count, 319)
        XCTAssertFalse(rows.owner.hasMore)
        XCTAssertEqual(rows.value(for: table.selectedRow), .project("p240"), "Finishing metadata refresh must retain the new page's keyboard selection")
        XCTAssertEqual(editor.string, "Workspace")
        XCTAssertEqual(editor.selectedRange(), NSRange(location: 3, length: 2))
        let revision = rows.owner.revision
        try await store.write(["threads": [["id": "thread", "projectId": "p0", "title": "Background work", "provider": "codex"]]])
        try await refresh()
        XCTAssertEqual(rows.owner.revision, revision, "Thread metadata changes must not reload the project picker")
    }

    @MainActor func testOpenProjectPopoverFollowsMultipleScopesWithoutResettingBrowsing() async throws {
        _ = NSApplication.shared
        let store = try await HistoryStore(path: ":memory:")
        try await store.write(["projects": (0..<100).map { ["id": "p\($0)", "title": String(format: "Project %03d", $0)] }])
        let window = NSWindow(contentRect: NSRect(x: 200, y: 200, width: 500, height: 500), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        let anchor = ProjectPopover.Anchor(frame: NSRect(x: 20, y: 430, width: 28, height: 28))
        window.contentView?.addSubview(anchor)
        var chosen: [String?] = []
        anchor.choose = { project, _ in chosen.append(project?.id) }
        window.makeKeyAndOrderFront(nil)
        defer { anchor.close(keyboard: false); window.close() }
        func descendants(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap(descendants) }
        func settle() async throws { try await Task.sleep(for: .milliseconds(200)); window.contentView?.layoutSubtreeIfNeeded() }
        anchor.show(store: store, selectedIDs: ["p0"]); try await settle()
        let panel = try XCTUnwrap(window.childWindows?.first as? ProjectPopover.Panel)
        let table = try XCTUnwrap(descendants(try XCTUnwrap(panel.contentView)).compactMap { $0 as? NSTableView }.first)
        let rows = try XCTUnwrap(table.delegate as? ProjectSelectorRows.Coordinator)
        let editor = try XCTUnwrap(panel.firstResponder as? NSTextView)
        XCTAssertEqual(rows.owner.projects.first?.id, "p0")
        XCTAssertEqual(rows.value(for: table.selectedRow), .project("p0"))
        anchor.show(store: store, selectedIDs: ["p99"]); try await settle()
        XCTAssertEqual(rows.owner.selectedIDs, ["p99"])
        XCTAssertFalse(rows.owner.projects.contains { $0.id == "p99" }, "Selected projects stay on their catalog page")
        XCTAssertEqual(rows.value(for: table.selectedRow), .project("p0"))
        editor.insertText("Project", replacementRange: NSRange(location: NSNotFound, length: 0)); try await settle()
        rows.owner.choose(.more, false); try await settle()
        XCTAssertEqual(rows.owner.projects.count, 100)
        editor.setSelectedRange(NSRange(location: 3, length: 2))
        rows.owner.hover(.project("p85"), NSPoint(x: NSEvent.mouseLocation.x + 100, y: NSEvent.mouseLocation.y)); try await settle()
        let scroll = try XCTUnwrap(table.enclosingScrollView), visibleRow = try XCTUnwrap(rows.row(for: .project("p80")))
        scroll.contentView.scroll(to: NSPoint(x: scroll.contentView.bounds.minX, y: table.rect(ofRow: visibleRow).minY + 7))
        scroll.reflectScrolledClipView(scroll.contentView)
        let origin = scroll.contentView.bounds.origin, order = rows.owner.projects.map(\.id), revision = rows.owner.revision
        for selected: Set<String> in [["p1", "p99"], [], ["p80", "p81", "p99"]] {
            anchor.show(store: store, selectedIDs: selected); try await settle()
            XCTAssertTrue(panel.isVisible); XCTAssertTrue(panel.firstResponder === editor)
            XCTAssertEqual(rows.owner.selectedIDs, selected)
            XCTAssertEqual(rows.owner.projects.map(\.id), order)
            XCTAssertEqual(rows.owner.revision, revision, "Changing scope must not reload the catalog")
            XCTAssertEqual(editor.string, "Project"); XCTAssertEqual(editor.selectedRange(), NSRange(location: 3, length: 2))
            XCTAssertEqual(rows.value(for: table.selectedRow), .project("p85"))
            XCTAssertEqual(scroll.contentView.bounds.origin, origin)
            for id in ["p80", "p81", "p85"] {
                let row = try XCTUnwrap(rows.row(for: .project(id))), cell = try XCTUnwrap(table.view(atColumn: 0, row: row, makeIfNecessary: true))
                XCTAssertEqual(cell.isAccessibilitySelected(), selected.contains(id), "Selection badges are independent of keyboard highlight")
            }
        }
        panel.sendEvent(try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: panel.windowNumber, context: nil, characters: "\r", charactersIgnoringModifiers: "\r", isARepeat: false, keyCode: 36)))
        try await settle()
        XCTAssertEqual(chosen, ["p85"]); XCTAssertFalse(panel.isVisible)
    }

    @MainActor func testProjectInitialHighlightAndUnselectedReturnDismissWithoutChangingScope() async throws {
        _ = NSApplication.shared
        let store = try await HistoryStore(path: ":memory:")
        try await store.write(["projects": (0..<100).map { ["id": "p\($0)", "title": String(format: "Project %03d", $0)] }])
        let window = NSWindow(contentRect: NSRect(x: 200, y: 200, width: 500, height: 500), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        let trigger = NSButton(title: "Projects", target: nil, action: nil)
        trigger.frame = NSRect(x: 20, y: 430, width: 120, height: 28)
        let anchor = ProjectPopover.Anchor(frame: trigger.frame)
        window.contentView?.addSubview(trigger); window.contentView?.addSubview(anchor)
        window.makeKeyAndOrderFront(nil)
        defer { anchor.close(keyboard: false); window.close() }
        var chosen = 0, dismissals: [Bool] = []
        anchor.choose = { _, _ in chosen += 1 }
        anchor.dismissed = { keyboard in
            dismissals.append(keyboard)
            if keyboard { XCTAssertTrue(window.makeFirstResponder(trigger), "The native project trigger must accept restored keyboard focus") }
        }
        func descendants(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap(descendants) }
        func settle() async throws { try await Task.sleep(for: .milliseconds(180)); window.contentView?.layoutSubtreeIfNeeded() }
        func key(_ panel: NSWindow, _ characters: String = "\r", code: UInt16 = 36, shift: Bool = false) throws {
            let event = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: shift ? [.shift] : [], timestamp: 0, windowNumber: panel.windowNumber, context: nil, characters: characters, charactersIgnoringModifiers: characters, isARepeat: false, keyCode: code))
            NSApp.postEvent(event, atStart: true)
            NSApp.sendEvent(try XCTUnwrap(NSApp.nextEvent(matching: .keyDown, until: .distantPast, inMode: .default, dequeue: true)))
        }
        func open(_ selected: Set<String>) async throws -> (ProjectPopover.Panel, NSTableView, ProjectSelectorRows.Coordinator, NSTextView) {
            XCTAssertTrue(window.makeFirstResponder(trigger))
            anchor.show(store: store, selectedIDs: selected); try await settle()
            let panel = try XCTUnwrap(window.childWindows?.first as? ProjectPopover.Panel)
            let table = try XCTUnwrap(descendants(try XCTUnwrap(panel.contentView)).compactMap { $0 as? NSTableView }.first)
            return (panel, table, try XCTUnwrap(table.delegate as? ProjectSelectorRows.Coordinator), try XCTUnwrap(panel.firstResponder as? NSTextView))
        }
        let cases: [(Set<String>, ProjectPickerSelection?)] = [([], .all), (["p2"], .project("p2")), (["p1", "p2"], nil), (["p99"], nil)]
        for (selected, expected) in cases {
            let (panel, table, rows, editor) = try await open(selected)
            XCTAssertEqual(rows.value(for: table.selectedRow), expected)
            XCTAssertEqual(rows.owner.selectedIDs, selected)
            if selected.count > 1 {
                var directory = URL(fileURLWithPath: #filePath)
                for _ in 0..<5 { directory.deleteLastPathComponent() }
                directory.appendPathComponent("out/hey-code-native/project-keyboard")
                try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
                for (name, appearance) in [("dark", NSAppearance.Name.darkAqua), ("light", .aqua)] {
                    window.appearance = NSAppearance(named: appearance); try await settle()
                    let surface = try XCTUnwrap(panel.contentView?.superview)
                    let bitmap = try XCTUnwrap(surface.bitmapImageRepForCachingDisplay(in: surface.bounds))
                    surface.cacheDisplay(in: surface.bounds, to: bitmap)
                    XCTAssertEqual(try XCTUnwrap(bitmap.colorAt(x: 0, y: 0)).alphaComponent, 0, accuracy: 0.01)
                    try XCTUnwrap(bitmap.representation(using: .png, properties: [:])).write(to: directory.appendingPathComponent("native-project-multi-opening-\(name).png"))
                }
            }
            if expected == nil {
                try key(panel, shift: true); try await settle()
                XCTAssertTrue(panel.isVisible); XCTAssertTrue(panel.firstResponder === editor)
                XCTAssertEqual(chosen, 0); XCTAssertEqual(rows.owner.selectedIDs, selected)
                // Replacing the hosted root must retain its dismissal callback and empty highlight.
                anchor.show(store: store, selectedIDs: ["p3", "p4"]); try await settle()
                XCTAssertNil(rows.value(for: table.selectedRow))
                try key(panel); try await settle()
                XCTAssertFalse(panel.isVisible); XCTAssertEqual(chosen, 0)
                XCTAssertEqual(dismissals.last, true)
                XCTAssertTrue(window.firstResponder === trigger, "Return dismissal must restore focus to the project trigger")
            } else {
                try key(panel, "\u{1b}", code: 53); try await settle()
            }
        }

        let (panel, table, rows, editor) = try await open(["p1", "p2"])
        let entered = DispatchSemaphore(value: 0), release = DispatchSemaphore(value: 0)
        let held = Task.detached { await store.holdForRaceTest(entered: entered, release: release) }
        defer { release.signal() }
        XCTAssertEqual(entered.wait(timeout: .now() + 2), .success)
        editor.insertText("No matching project", replacementRange: NSRange(location: NSNotFound, length: 0))
        try await settle()
        XCTAssertFalse(rows.owner.resultsCurrent)
        try key(panel); try await settle()
        XCTAssertTrue(panel.isVisible, "Return must not dismiss while a newer query is pending")
        XCTAssertEqual(chosen, 0)
        release.signal(); await held.value; try await settle()
        XCTAssertTrue(rows.owner.resultsCurrent); XCTAssertNil(rows.value(for: table.selectedRow))
        editor.setMarkedText("No matching project", selectedRange: NSRange(location: 1, length: 0), replacementRange: NSRange(location: 0, length: editor.string.utf16.count))
        XCTAssertTrue(editor.hasMarkedText())
        try key(panel); try await settle()
        XCTAssertTrue(panel.isVisible, "Return confirming composition must not dismiss an empty result list")
        XCTAssertEqual(chosen, 0); editor.unmarkText(); try await settle()
        try key(panel, shift: true); try await settle()
        XCTAssertTrue(panel.isVisible, "Shift Return with no matching row must not dismiss")
        XCTAssertEqual(rows.owner.selectedIDs, ["p1", "p2"])
        try key(panel); try await settle()
        XCTAssertFalse(panel.isVisible); XCTAssertEqual(chosen, 0)
        XCTAssertEqual(dismissals.last, true)
        XCTAssertTrue(window.firstResponder === trigger, "Empty-result Return dismissal must restore the project trigger")
    }

    @MainActor func testProjectPopoverModifierArrowsNavigateWithoutEditingSearchOrPaging() async throws {
        _ = NSApplication.shared
        let store = try await HistoryStore(path: ":memory:")
        try await store.write(["projects": (0..<100).map { ["id": "p\($0)", "title": String(format: "Project %03d", $0)] }])
        let window = NSWindow(contentRect: NSRect(x: 200, y: 200, width: 500, height: 500), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        let anchor = ProjectPopover.Anchor(frame: NSRect(x: 20, y: 430, width: 28, height: 28))
        window.contentView?.addSubview(anchor); window.makeKeyAndOrderFront(nil)
        defer { anchor.close(keyboard: false); window.close() }
        var chosen = 0
        let selectedIDs: Set<String> = ["p1", "p2"]
        anchor.choose = { _, _ in chosen += 1 }
        anchor.show(store: store, selectedIDs: selectedIDs)
        func descendants(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap(descendants) }
        func settle() async throws {
            try await Task.sleep(for: .milliseconds(60))
            for target in [window] + (window.childWindows ?? []) { target.contentView?.layoutSubtreeIfNeeded(); target.displayIfNeeded() }
        }
        try await Task.sleep(for: .milliseconds(200)); try await settle()
        let panel = try XCTUnwrap(window.childWindows?.first as? ProjectPopover.Panel)
        let editor = try XCTUnwrap(panel.firstResponder as? NSTextView)
        let table = try XCTUnwrap(descendants(try XCTUnwrap(panel.contentView)).compactMap { $0 as? NSTableView }.first)
        let rows = try XCTUnwrap(table.delegate as? ProjectSelectorRows.Coordinator)
        func key(_ characters: String, code: UInt16, modifiers: NSEvent.ModifierFlags = []) async throws {
            let event = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: modifiers, timestamp: 0, windowNumber: panel.windowNumber, context: nil, characters: characters, charactersIgnoringModifiers: characters, isARepeat: false, keyCode: code))
            NSApp.postEvent(event, atStart: true)
            let next = try XCTUnwrap(NSApp.nextEvent(matching: .keyDown, until: .distantPast, inMode: .default, dequeue: true))
            if modifiers.contains(.command) {
                let composing = editor.hasMarkedText(), handled = panel.performKeyEquivalent(with: next)
                if !composing { XCTAssertTrue(handled, "Command arrows must be handled before parent shortcuts") }
                if !handled { NSApp.sendEvent(next) }
            } else { NSApp.sendEvent(next) }
            try await settle()
        }
        XCTAssertNil(rows.value(for: table.selectedRow))
        try await key("\u{f701}", code: 125)
        XCTAssertEqual(rows.value(for: table.selectedRow), .all, "Down from no highlight starts at All projects")
        try await key("\u{f700}", code: 126)
        XCTAssertEqual(rows.value(for: table.selectedRow), .more, "Up wraps through All projects to More without paging")
        editor.insertText("Project", replacementRange: NSRange(location: NSNotFound, length: 0))
        try await Task.sleep(for: .milliseconds(200)); try await settle()
        let count = rows.owner.projects.count, caret = NSRange(location: 3, length: 2)
        XCTAssertEqual(count, 80); XCTAssertEqual(rows.value(for: table.selectedRow), .project("p0"))
        func waitForVisibleSelection(flags: NSEvent.ModifierFlags, expected: ProjectPickerSelection) async throws {
            let start = ProcessInfo.processInfo.systemUptime
            while !table.visibleRect.insetBy(dx: -1, dy: -1).contains(table.rect(ofRow: table.selectedRow)), ProcessInfo.processInfo.systemUptime - start < 1 {
                panel.contentView?.layoutSubtreeIfNeeded(); panel.displayIfNeeded()
                try await Task.sleep(for: .milliseconds(5))
            }
            let elapsed = ProcessInfo.processInfo.systemUptime - start
            let context = "modifiers=\(flags.rawValue) expected=\(expected) selectedRow=\(table.selectedRow) rowRect=\(table.rect(ofRow: table.selectedRow)) visibleRect=\(table.visibleRect) clipBounds=\(String(describing: table.enclosingScrollView?.contentView.bounds)) scrollRequest=\(rows.owner.scrollRequest)/\(rows.scrollRequest)"
            if elapsed > 0.06 { print("PROJECT_ARROW_SCROLL_WAIT additional_ms=\(elapsed * 1_000) \(context)") }
            XCTAssertTrue(table.visibleRect.insetBy(dx: -1, dy: -1).contains(table.rect(ofRow: table.selectedRow)), context)
        }
        let modifiers: [NSEvent.ModifierFlags] = [[], .option, .shift, .command, .control, [.option, .shift], [.command, .option], [.control, .option]]
        for flags in modifiers {
            for (down, expected): (Bool, ProjectPickerSelection) in [(false, .more), (true, .project("p0")), (true, .project("p1")), (false, .project("p0"))] {
                editor.setSelectedRange(caret)
                try await key(down ? "\u{f701}" : "\u{f700}", code: down ? 125 : 126, modifiers: flags)
                XCTAssertEqual(rows.value(for: table.selectedRow), expected, "Arrow modifiers: \(flags)")
                XCTAssertEqual(editor.string, "Project"); XCTAssertEqual(editor.selectedRange(), caret)
                XCTAssertEqual(rows.owner.selectedIDs, selectedIDs); XCTAssertEqual(chosen, 0)
                XCTAssertEqual(rows.owner.projects.count, count); XCTAssertFalse(rows.owner.loading)
                try await waitForVisibleSelection(flags: flags, expected: expected)
                XCTAssertTrue(panel.isVisible); XCTAssertTrue(panel.firstResponder === editor)
                XCTAssertTrue(panel.keyboardInteraction)
            }
        }
        for flags in modifiers {
            for down in [false, true] {
                editor.setMarkedText("Project", selectedRange: NSRange(location: 3, length: 0), replacementRange: NSRange(location: 0, length: editor.string.utf16.count))
                XCTAssertTrue(editor.hasMarkedText())
                let highlighted = rows.value(for: table.selectedRow)
                try await key(down ? "\u{f701}" : "\u{f700}", code: down ? 125 : 126, modifiers: flags)
                XCTAssertEqual(rows.value(for: table.selectedRow), highlighted, "Composition retains arrow keys: \(flags)")
                XCTAssertEqual(rows.owner.projects.count, count); XCTAssertEqual(rows.owner.selectedIDs, selectedIDs)
                XCTAssertEqual(chosen, 0); XCTAssertTrue(panel.isVisible); XCTAssertTrue(panel.firstResponder === editor)
                editor.unmarkText()
            }
        }
        try await key("\u{1b}", code: 53)
        XCTAssertFalse(panel.isVisible)
    }

    @MainActor func testProjectScrollEdgesKeepNativeThumbAndKeyboardRowsClearWithCaptures() async throws {
        _ = NSApplication.shared
        let store = try await HistoryStore(path: ":memory:")
        try await store.write(["projects": (0..<100).map { ["id": "p\($0)", "title": String(format: "Project %03d", $0)] }])
        let window = NSWindow(contentRect: NSRect(x: 200, y: 200, width: 500, height: 500), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        let anchor = ProjectPopover.Anchor(frame: NSRect(x: 20, y: 430, width: 28, height: 28))
        window.contentView?.addSubview(anchor); window.makeKeyAndOrderFront(nil)
        defer { anchor.close(keyboard: false); window.close() }
        anchor.choose = { _, _ in XCTFail("Scrolling must not change scope") }
        anchor.show(store: store, selectedIDs: ["p40", "p41"])
        func descendants(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap(descendants) }
        func settle(_ panel: NSWindow) async throws {
            try await Task.sleep(for: .milliseconds(100))
            panel.contentView?.layoutSubtreeIfNeeded(); panel.displayIfNeeded()
        }
        try await Task.sleep(for: .milliseconds(250))
        let panel = try XCTUnwrap(window.childWindows?.first as? ProjectPopover.Panel)
        try await settle(panel)
        let table = try XCTUnwrap(descendants(try XCTUnwrap(panel.contentView)).compactMap { $0 as? NSTableView }.first)
        let rows = try XCTUnwrap(table.delegate as? ProjectSelectorRows.Coordinator)
        let scroll = try XCTUnwrap(table.enclosingScrollView), editor = try XCTUnwrap(panel.firstResponder as? NSTextView)
        let order = rows.owner.projects.map(\.id)
        var directory = URL(fileURLWithPath: #filePath)
        for _ in 0..<5 { directory.deleteLastPathComponent() }
        directory.appendPathComponent("out/hey-code-native/project-scroll")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        func capture(_ panel: NSWindow, name: String) throws {
            let surface = try XCTUnwrap(panel.contentView?.superview)
            let bitmap = try XCTUnwrap(surface.bitmapImageRepForCachingDisplay(in: surface.bounds))
            surface.cacheDisplay(in: surface.bounds, to: bitmap)
            XCTAssertEqual(try XCTUnwrap(bitmap.colorAt(x: 0, y: 0)).alphaComponent, 0, accuracy: 0.01)
            try XCTUnwrap(bitmap.representation(using: .png, properties: [:])).write(to: directory.appendingPathComponent(name + ".png"))
        }
        func geometry(_ scroll: NSScrollView) throws {
            let bar = try XCTUnwrap(scroll.verticalScroller as? CodeScroller)
            scroll.tile(); scroll.tile()
            let slot = bar.convert(bar.rect(for: .knobSlot), to: scroll)
            XCTAssertEqual(bar.rect(for: .knob).width, 6, accuracy: 0.5)
            XCTAssertEqual(scroll.bounds.maxX - slot.maxX, 1, accuracy: 0.5)
            XCTAssertEqual(slot.minY, 4, accuracy: 0.5)
            XCTAssertEqual(scroll.bounds.maxY - slot.maxY, 4, accuracy: 0.5)
            XCTAssertEqual(scroll.bounds.width - scroll.contentView.bounds.width, 0, accuracy: 0.5)
        }
        func move(_ scroll: NSScrollView, y: CGFloat) {
            scroll.contentView.scroll(to: NSPoint(x: scroll.contentView.bounds.minX, y: y))
            scroll.reflectScrolledClipView(scroll.contentView)
            scroll.flashScrollers()
        }
        func arrow(_ panel: NSWindow, down: Bool) throws {
            let text = down ? "\u{f701}" : "\u{f700}"
            let event = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: panel.windowNumber, context: nil, characters: text, charactersIgnoringModifiers: text, isARepeat: false, keyCode: down ? 125 : 126))
            NSApp.postEvent(event, atStart: true)
            NSApp.sendEvent(try XCTUnwrap(NSApp.nextEvent(matching: .keyDown, until: .distantPast, inMode: .default, dequeue: true)))
        }
        for (theme, appearance) in [("dark", NSAppearance.Name.darkAqua), ("light", .aqua)] {
            window.appearance = NSAppearance(named: appearance)
            for (position, y): (String, CGFloat) in [
                ("top", -scroll.contentInsets.top),
                ("middle", table.rect(ofRow: 40).minY + 9),
                ("bottom", table.bounds.maxY - scroll.contentView.bounds.height + scroll.contentInsets.bottom),
            ] {
                move(scroll, y: y); try await settle(panel); try geometry(scroll)
                switch position {
                case "top":
                    XCTAssertLessThanOrEqual(table.visibleRect.minY, 1, "The top capture has only bottom overflow")
                    XCTAssertLessThan(table.visibleRect.maxY, table.bounds.maxY - 24)
                case "bottom":
                    XCTAssertGreaterThanOrEqual(table.visibleRect.maxY, table.bounds.maxY - 1, "The bottom capture has only top overflow")
                    XCTAssertGreaterThan(table.visibleRect.minY, 24)
                default:
                    XCTAssertGreaterThan(table.visibleRect.minY, 24)
                    XCTAssertLessThan(table.visibleRect.maxY, table.bounds.maxY - 24, "The middle capture has overflow at both edges")
                }
                XCTAssertEqual(rows.owner.projects.map(\.id), order)
                XCTAssertLessThan(descendants(table).filter { $0 is NSTableRowView }.count, 25)
                XCTAssertTrue(panel.firstResponder === editor)
                try capture(panel, name: "native-project-scroll-\(position)-\(theme)")
            }
        }
        move(scroll, y: table.rect(ofRow: 40).minY - 9); try await settle(panel)
        for (id, expected) in [("p38", "p39"), ("p50", "p51")] {
            rows.owner.hover(.project(id), NSPoint(x: NSEvent.mouseLocation.x + 100, y: NSEvent.mouseLocation.y))
            try await settle(panel); try arrow(panel, down: true); try await settle(panel)
            XCTAssertEqual(rows.value(for: table.selectedRow), .project(expected))
            let rect = table.rect(ofRow: table.selectedRow), viewport = table.visibleRect
            XCTAssertGreaterThanOrEqual(rect.minY, viewport.minY + 23, "Keyboard rows must clear the top fade")
            XCTAssertLessThanOrEqual(rect.maxY, viewport.maxY - 23, "Keyboard rows must clear the bottom fade")
            XCTAssertTrue(panel.firstResponder === editor); XCTAssertEqual(editor.string, "")
        }
        anchor.close(keyboard: false)

        // A real native popup with a forty-point list exercises overlapping edge fades.
        var picker = ProjectSelector(store: store, selectedIDs: ["p40", "p41"]) { _, _ in XCTFail("Scrolling must not choose a project") }
        picker.maximumHeight = 83
        let compact = ProjectPopover.Panel(contentRect: NSRect(x: 220, y: 300, width: 288, height: 83), styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        compact.isReleasedWhenClosed = false; compact.isOpaque = false; compact.backgroundColor = .clear
        let controller = NSHostingController(rootView: picker)
        controller.view.wantsLayer = true; controller.view.layer?.cornerRadius = 8; controller.view.layer?.masksToBounds = true
        compact.contentViewController = controller
        window.addChildWindow(compact, ordered: .above); compact.makeKeyAndOrderFront(nil)
        defer { window.removeChildWindow(compact); compact.close() }
        try await Task.sleep(for: .milliseconds(200)); try await settle(compact)
        let compactTable = try XCTUnwrap(descendants(controller.view).compactMap { $0 as? NSTableView }.first)
        let compactRows = try XCTUnwrap(compactTable.delegate as? ProjectSelectorRows.Coordinator)
        let compactScroll = try XCTUnwrap(compactTable.enclosingScrollView)
        XCTAssertEqual(compactScroll.bounds.height, 40, accuracy: 1)
        for (theme, appearance) in [("dark", NSAppearance.Name.darkAqua), ("light", .aqua)] {
            compact.appearance = NSAppearance(named: appearance)
            move(compactScroll, y: compactTable.rect(ofRow: 40).minY + 9)
            try await settle(compact); try geometry(compactScroll)
            XCTAssertGreaterThan(compactTable.visibleRect.minY, 24)
            XCTAssertLessThan(compactTable.visibleRect.maxY, compactTable.bounds.maxY - 24)
            try capture(compact, name: "native-project-scroll-constrained-\(theme)")
        }
        compactRows.owner.hover(.project("p39"), NSPoint(x: NSEvent.mouseLocation.x + 101, y: NSEvent.mouseLocation.y))
        try await settle(compact); try arrow(compact, down: true); try await settle(compact)
        XCTAssertEqual(compactRows.value(for: compactTable.selectedRow), .project("p40"))
        XCTAssertTrue(compactTable.visibleRect.insetBy(dx: -1, dy: -1).contains(compactTable.rect(ofRow: compactTable.selectedRow)), "A constrained viewport must prioritize showing the entire keyboard row")
        XCTAssertEqual(compactRows.owner.projects.count, 80)
    }

    @MainActor func testProjectMultiselectPointerKeyboardBadgesAndAppearance() async throws {
        _ = NSApplication.shared
        let store = try await HistoryStore(path: ":memory:")
        try await store.write(["projects": [
            ["id": "a", "title": "Project Alpha"], ["id": "b", "title": "Project Beta"],
            ["id": "c", "title": "Project Gamma"], ["id": "d", "title": "Project Omega"],
        ]])
        let window = NSWindow(contentRect: NSRect(x: 200, y: 200, width: 500, height: 500), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        let anchor = ProjectPopover.Anchor(frame: NSRect(x: 20, y: 430, width: 28, height: 28))
        window.contentView?.addSubview(anchor); window.makeKeyAndOrderFront(nil)
        defer { anchor.close(keyboard: false); window.close() }
        var selected: Set<String> = ["a"], actions: [(String?, Bool)] = []
        anchor.choose = { project, toggle in
            actions.append((project?.id, toggle))
            if let project {
                if toggle { if !selected.insert(project.id).inserted { selected.remove(project.id) } }
                else { selected = [project.id] }
            } else { selected = [] }
            if toggle { anchor.show(store: store, selectedIDs: selected) }
        }
        func descendants(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap(descendants) }
        func settle() async throws { try await Task.sleep(for: .milliseconds(150)); window.contentView?.layoutSubtreeIfNeeded(); window.displayIfNeeded() }
        func open() async throws -> ProjectPopover.Panel {
            anchor.show(store: store, selectedIDs: selected); try await settle()
            return try XCTUnwrap(window.childWindows?.first as? ProjectPopover.Panel)
        }
        func key(_ panel: NSWindow, _ characters: String = "\r", code: UInt16 = 36, shift: Bool = false) throws {
            let event = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: shift ? [.shift] : [], timestamp: 0, windowNumber: panel.windowNumber, context: nil, characters: characters, charactersIgnoringModifiers: characters, isARepeat: false, keyCode: code))
            NSApp.postEvent(event, atStart: true)
            let dispatched = try XCTUnwrap(NSApp.nextEvent(matching: .keyDown, until: .distantPast, inMode: .default, dequeue: true))
            XCTAssertEqual(NSApp.currentEvent?.modifierFlags.contains(.shift), shift)
            NSApp.sendEvent(dispatched)
        }
        func click(_ value: ProjectPickerSelection, table: NSTableView, panel: NSWindow, shift: Bool) throws {
            let rows = try XCTUnwrap(table.delegate as? ProjectSelectorRows.Coordinator)
            let row = try XCTUnwrap(rows.row(for: value)), rect = table.rect(ofRow: row)
            let point = table.convert(NSPoint(x: rect.midX, y: rect.midY), to: nil)
            for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
                NSApp.sendEvent(try XCTUnwrap(NSEvent.mouseEvent(with: type, location: point, modifierFlags: shift ? [.shift] : [], timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: panel.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: type == .leftMouseDown ? 1 : 0)))
            }
        }
        let panel = try await open(), editor = try XCTUnwrap(panel.firstResponder as? NSTextView)
        let table = try XCTUnwrap(descendants(try XCTUnwrap(panel.contentView)).compactMap { $0 as? NSTableView }.first)
        let rows = try XCTUnwrap(table.delegate as? ProjectSelectorRows.Coordinator)
        rows.owner.hover(.all, NSPoint(x: NSEvent.mouseLocation.x + 99, y: NSEvent.mouseLocation.y)); try await settle()
        try key(panel, shift: true); try await settle()
        XCTAssertTrue(actions.isEmpty, "Shift Return on All projects is a no-op")
        XCTAssertTrue(panel.isVisible); XCTAssertEqual(selected, ["a"])
        try click(.project("b"), table: table, panel: panel, shift: true); try await settle()
        XCTAssertEqual(selected, ["a", "b"]); XCTAssertTrue(panel.isVisible)
        XCTAssertTrue(panel.firstResponder === editor)
        XCTAssertEqual(rows.value(for: table.selectedRow), .all, "Shift click preserves the current highlight")
        try key(panel, "\u{f701}", code: 125); try key(panel, shift: true); try await settle()
        XCTAssertEqual(selected, ["b"]); XCTAssertTrue(panel.isVisible)
        XCTAssertEqual(rows.value(for: table.selectedRow), .project("a"))
        editor.insertText("Project", replacementRange: NSRange(location: NSNotFound, length: 0)); try await settle()
        editor.setSelectedRange(NSRange(location: 3, length: 2))
        rows.owner.hover(.project("c"), NSPoint(x: NSEvent.mouseLocation.x + 100, y: NSEvent.mouseLocation.y)); try await settle()
        let origin = table.enclosingScrollView?.contentView.bounds.origin
        try key(panel, shift: true); try await settle()
        XCTAssertEqual(selected, ["b", "c"]); XCTAssertEqual(rows.owner.selectedIDs, selected)
        XCTAssertTrue(panel.isVisible); XCTAssertTrue(panel.firstResponder === editor)
        XCTAssertEqual(editor.string, "Project"); XCTAssertEqual(editor.selectedRange(), NSRange(location: 3, length: 2))
        XCTAssertEqual(rows.value(for: table.selectedRow), .project("c"))
        XCTAssertEqual(table.enclosingScrollView?.contentView.bounds.origin, origin)
        rows.owner.hover(.project("d"), NSPoint(x: NSEvent.mouseLocation.x + 101, y: NSEvent.mouseLocation.y)); try await settle()
        for id in ["a", "b", "c", "d"] {
            let cell = try XCTUnwrap(table.view(atColumn: 0, row: try XCTUnwrap(rows.row(for: .project(id))), makeIfNecessary: true))
            XCTAssertEqual(cell.isAccessibilitySelected(), selected.contains(id))
        }
        var directory = URL(fileURLWithPath: #filePath)
        for _ in 0..<5 { directory.deleteLastPathComponent() }
        directory.appendPathComponent("out/hey-code-native/project-multiselect")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        for (name, appearance) in [("dark", NSAppearance.Name.darkAqua), ("light", .aqua)] {
            window.appearance = NSAppearance(named: appearance); try await settle()
            let surface = try XCTUnwrap(panel.contentView?.superview)
            let bitmap = try XCTUnwrap(surface.bitmapImageRepForCachingDisplay(in: surface.bounds))
            surface.cacheDisplay(in: surface.bounds, to: bitmap)
            XCTAssertEqual(try XCTUnwrap(bitmap.colorAt(x: 0, y: 0)).alphaComponent, 0, accuracy: 0.01)
            try XCTUnwrap(bitmap.representation(using: .png, properties: [:])).write(to: directory.appendingPathComponent("native-project-multiselect-\(name).png"))
        }
        try click(.project("c"), table: table, panel: panel, shift: false); try await settle()
        XCTAssertEqual(selected, ["c"]); XCTAssertFalse(panel.isVisible)
        XCTAssertEqual(actions.last?.1, false)
        let allPanel = try await open()
        let allTable = try XCTUnwrap(descendants(try XCTUnwrap(allPanel.contentView)).compactMap { $0 as? NSTableView }.first)
        try click(.all, table: allTable, panel: allPanel, shift: true); try await settle()
        XCTAssertTrue(selected.isEmpty); XCTAssertFalse(allPanel.isVisible)
        XCTAssertNil(actions.last?.0); XCTAssertEqual(actions.last?.1, false, "All projects clears and closes even with Shift")
        let reopened = try await open()
        XCTAssertEqual(try XCTUnwrap(reopened.firstResponder as? NSTextView).string, "")
        let reopenedTable = try XCTUnwrap(descendants(try XCTUnwrap(reopened.contentView)).compactMap { $0 as? NSTableView }.first)
        let reopenedRows = try XCTUnwrap(reopenedTable.delegate as? ProjectSelectorRows.Coordinator)
        XCTAssertEqual(reopenedRows.value(for: reopenedTable.selectedRow), .all)
        XCTAssertTrue(reopenedRows.owner.selectedIDs.isEmpty)
        try key(reopened, "\u{1b}", code: 53); try await settle()
        XCTAssertFalse(reopened.isVisible, "A clean reopen retains normal Escape dismissal")
    }

    @MainActor func testConstrainedSelectorKeepsLoadErrorsInsideItsViewport() async throws {
        _ = NSApplication.shared
        let directory = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent(".build/project-error-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let path = directory.appendingPathComponent("history.db").path
        let store = try await HistoryStore(path: path)
        try await store.write(["projects": (0..<100).map { ["id": "p\($0)", "title": String(format: "Project %03d", $0)] }])
        var chosen: [String?] = []
        var selector = ProjectSelector(store: store, selected: "p0") { chosen.append($0?.id) }
        selector.maximumHeight = 147
        let controller = NSHostingController(rootView: selector)
        controller.sizingOptions = [.preferredContentSize]
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 288, height: 147), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false; window.contentViewController = controller
        window.makeKeyAndOrderFront(nil); defer { window.close() }
        func descendants(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap(descendants) }
        func currentTable() throws -> NSTableView { try XCTUnwrap(descendants(controller.view).compactMap { $0 as? NSTableView }.first) }
        func settle() async throws { try await Task.sleep(for: .milliseconds(250)); controller.view.layoutSubtreeIfNeeded() }
        try await settle()
        let table = try currentTable()
        try await settle()
        XCTAssertEqual(table.numberOfRows, 82)
        XCTAssertEqual(controller.view.fittingSize.height, 147, accuracy: 1)
        let field = try XCTUnwrap(window.firstResponder as? NSTextView)
        var database: OpaquePointer?
        XCTAssertEqual(sqlite3_open(path, &database), SQLITE_OK)
        defer { sqlite3_close(database) }
        XCTAssertEqual(sqlite3_exec(database, "ALTER TABLE projects RENAME TO unavailable_projects", nil, nil, nil), SQLITE_OK)
        field.insertText("Project", replacementRange: NSRange(location: NSNotFound, length: 0)); try await settle()
        XCTAssertLessThanOrEqual(controller.view.fittingSize.height, 147, "An error must fit inside the same constrained viewport")
        let enter = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: window.windowNumber, context: nil, characters: "\r", charactersIgnoringModifiers: "\r", isARepeat: false, keyCode: 36))
        window.sendEvent(enter); try await settle()
        XCTAssertTrue(chosen.isEmpty, "A failed query cannot select an old project")
        XCTAssertTrue(window.firstResponder === field)
        XCTAssertEqual(sqlite3_exec(database, "ALTER TABLE unavailable_projects RENAME TO projects", nil, nil, nil), SQLITE_OK)
        window.sendEvent(enter); try await settle()
        XCTAssertTrue(chosen.isEmpty, "Return retries the failed search without choosing a stale row")
        XCTAssertEqual(try currentTable().numberOfRows, 81)
        window.sendEvent(enter); try await settle()
        XCTAssertEqual(chosen, ["p0"])
        field.selectAll(nil); field.insertText("Project 001", replacementRange: NSRange(location: NSNotFound, length: 0)); try await settle()
        window.sendEvent(enter); try await settle()
        XCTAssertEqual(chosen, ["p0", "p1"])
        field.selectAll(nil); field.insertText("", replacementRange: NSRange(location: NSNotFound, length: 0)); try await settle()
        XCTAssertEqual(try currentTable().numberOfRows, 82)
        for _ in 0..<80 {
            window.sendEvent(try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: window.windowNumber, context: nil, characters: "\u{f701}", charactersIgnoringModifiers: "\u{f701}", isARepeat: false, keyCode: 125)))
            try await Task.sleep(for: .milliseconds(5))
        }
        try await store.write(["projects": (80..<100).map { ["id": "p\($0)", "title": "Zebra \($0)"] }])
        XCTAssertEqual(sqlite3_exec(database, "ALTER TABLE projects RENAME TO unavailable_projects", nil, nil, nil), SQLITE_OK)
        window.sendEvent(enter); try await settle()
        XCTAssertLessThanOrEqual(controller.view.fittingSize.height, 147)
        XCTAssertEqual(sqlite3_exec(database, "ALTER TABLE unavailable_projects RENAME TO projects", nil, nil, nil), SQLITE_OK)
        try await store.write(["projects": (0..<80).map { ["id": "p\($0)", "title": String(format: "Recovered %03d", $0)] }])
        window.sendEvent(enter); try await settle()
        XCTAssertEqual(try currentTable().numberOfRows, 82, "A duplicate-only retry keeps loaded rows and advances the cursor")
        window.sendEvent(enter); try await settle()
        XCTAssertEqual(try currentTable().numberOfRows, 101, "Retry resumes the failed page instead of replacing already loaded projects")
        window.sendEvent(enter); try await settle()
        XCTAssertEqual(chosen.last ?? nil, "p80")
    }

    @MainActor func testProjectSearchTrimsWhitespaceRestoresSelectionAndWraps() async throws {
        _ = NSApplication.shared
        let store = try await HistoryStore(path: ":memory:")
        try await store.write(["projects": [["id": "a", "title": "Alpha"], ["id": "b", "title": "Beta"]]])
        var chosen: [String?] = []
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 288, height: 147), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = NSHostingView(rootView: ProjectSelector(store: store, selected: "b") { chosen.append($0?.id) })
        window.makeKeyAndOrderFront(nil); defer { window.close() }
        func key(_ characters: String, code: UInt16) async throws {
            window.sendEvent(try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: window.windowNumber, context: nil, characters: characters, charactersIgnoringModifiers: characters, isARepeat: false, keyCode: code)))
            try await Task.sleep(for: .milliseconds(30))
        }
        try await Task.sleep(for: .milliseconds(300))
        let field = try XCTUnwrap(window.firstResponder as? NSTextView)
        field.setMarkedText(" ", selectedRange: NSRange(location: 1, length: 0), replacementRange: NSRange(location: NSNotFound, length: 0))
        try await key("\r", code: 36)
        XCTAssertTrue(chosen.isEmpty, "Return confirms composition without choosing a project")
        field.unmarkText(); field.selectAll(nil); field.insertText("", replacementRange: NSRange(location: NSNotFound, length: 0))
        try await Task.sleep(for: .milliseconds(150))
        field.setMarkedText(" ", selectedRange: NSRange(location: 1, length: 0), replacementRange: NSRange(location: NSNotFound, length: 0))
        try await key("\u{f701}", code: 125)
        field.unmarkText(); try await key("\r", code: 36)
        XCTAssertEqual(chosen, ["b"], "Arrows belong to composition until it is confirmed")
        chosen.removeAll()
        field.selectAll(nil); field.insertText("", replacementRange: NSRange(location: NSNotFound, length: 0))
        try await Task.sleep(for: .milliseconds(150))
        try await key("\u{f701}", code: 125); try await key("\r", code: 36)
        XCTAssertEqual(chosen.count, 1); XCTAssertNil(chosen.last ?? nil, "Down wraps from Beta to All projects")
        field.insertText("   ", replacementRange: NSRange(location: NSNotFound, length: 0))
        try await Task.sleep(for: .milliseconds(150)); try await key("\r", code: 36)
        XCTAssertEqual(chosen.last ?? nil, "b", "Whitespace restores the current project")
        try await key("\u{f700}", code: 126); try await key("\r", code: 36)
        XCTAssertEqual(chosen.last ?? nil, "a", "Arrow navigation follows catalog order")
        try await key("\u{f700}", code: 126); try await key("\r", code: 36)
        XCTAssertNil(chosen.last ?? nil, "All projects stays above the catalog")
        try await key("\u{f700}", code: 126); try await key("\r", code: 36)
        XCTAssertEqual(chosen.last ?? nil, "b", "Up wraps from the first row to the last")
        try await key("\u{f701}", code: 125); try await key("\r", code: 36)
        XCTAssertNil(chosen.last ?? nil, "Down wraps from the last row to the first")
        field.selectAll(nil); field.insertText("  Alpha  ", replacementRange: NSRange(location: NSNotFound, length: 0))
        try await Task.sleep(for: .milliseconds(250)); try await key("\r", code: 36)
        XCTAssertEqual(chosen.last ?? nil, "a")
    }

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
                candidate !== window && candidate.isVisible && candidate.contentView.map { descendants($0).compactMap { $0 as? NSTextField }.contains { $0.accessibilityIdentifier() == "project-selector-search" } } == true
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
        let projectRows = try XCTUnwrap(second.contentView.map(descendants)?.compactMap { $0 as? NSTableView }.first)
        let projectCoordinator = try XCTUnwrap(projectRows.delegate as? ProjectSelectorRows.Coordinator)
        try await store.write(["projects": [["id": "b", "title": "Beta renamed", "iconPath": "brand.svg"]]])
        await navigation.refresh(project: navigation.selectedProject); try await settle()
        XCTAssertEqual(projectCoordinator.owner.projects.first?.title, "Beta renamed", "An open selector must receive host metadata refreshes")
        XCTAssertEqual(projectCoordinator.owner.projects.first?.iconPath, "brand.svg")
        XCTAssertTrue(second.firstResponder === search)
        XCTAssertEqual(search.string, "Beta")
        XCTAssertEqual(projectCoordinator.value(for: projectRows.selectedRow), .project("b"))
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
        composition.insertText(String(repeating: "x", count: 200), replacementRange: NSRange(location: NSNotFound, length: 0)); try await settle()
        let searchField = try XCTUnwrap(descendants(try XCTUnwrap(fifth.contentView)).compactMap { $0 as? NSTextField }.first { $0.accessibilityIdentifier() == "project-selector-search" })
        XCTAssertEqual(fifth.frame.width, 288, accuracy: 1)
        let textBounds = searchField.alignmentRect(forFrame: searchField.bounds)
        XCTAssertLessThanOrEqual(searchField.convert(textBounds, to: fifth.contentView).maxX, 276, "Long queries stay inside the search padding, excluding native cell alignment insets")
        composition.selectAll(nil); composition.insertText("", replacementRange: NSRange(location: NSNotFound, length: 0)); try await settle()
        composition.setMarkedText("候", selectedRange: NSRange(location: 1, length: 0), replacementRange: NSRange(location: NSNotFound, length: 0))
        try key(fifth, "\u{1b}", code: 53); try await settle()
        XCTAssertTrue(fifth.isVisible, "Cancelling an input-method candidate must not dismiss the picker")
        composition.unmarkText()
        let commandK = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: .command, timestamp: 0, windowNumber: fifth.windowNumber, context: nil, characters: "k", charactersIgnoringModifiers: "k", isARepeat: false, keyCode: 40))
        XCTAssertTrue(fifth.performKeyEquivalent(with: commandK)); try await settle()
        XCTAssertFalse(fifth.isVisible)
        let palette = try XCTUnwrap(window.commandPalette, "Cmd+K remains available from the project popover")
        try key(palette, "\u{1b}", code: 53); try await settle()
    }
}
