import XCTest
import AppKit
import SwiftUI
@testable import HeyCode

final class CommandPaletteProjectTests: XCTestCase {
    @MainActor func testCanonicalEquivalentQueryEditsInvalidateResults() async throws {
        let store = try await HistoryStore(path: ":memory:")
        try await store.write(["projects": [["id": "p", "title": "é"]]])
        for submenu in [false, true] {
            let model = CommandPaletteModel(store: store, startsWithProjects: submenu)
            model.query = "é"; await model.load()
            XCTAssertEqual(model.visibleProjects.map(\.id), ["p"])
            model.query = "e\u{301}"
            XCTAssertFalse(model.resultsCurrent, "A different UTF-16 query must invalidate the old window-length results")
            await model.load()
            XCTAssertTrue(model.resultsCurrent)
            XCTAssertTrue(model.visibleProjects.isEmpty, "A two-unit query cannot fit the one-unit project title")
            model.query = "é"; await model.load()
            XCTAssertEqual(model.visibleProjects.map(\.id), ["p"])
        }
    }

    @MainActor func testCanonicalEquivalentEditorReplacementReloadsPalette() async throws {
        _ = NSApplication.shared
        let store = try await HistoryStore(path: ":memory:")
        try await store.write(["projects": [["id": "p", "title": "é"]]])
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 576, height: 300), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = NSHostingView(rootView: CommandPalette(store: store, startsWithProjects: true, open: { _ in }, chooseProject: { _ in }, newThread: { _ in }))
        window.makeKeyAndOrderFront(nil); defer { window.close() }
        try await Task.sleep(for: .milliseconds(250))
        let editor = try XCTUnwrap(window.firstResponder as? NSTextView)
        func descendants(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap(descendants) }
        let table = try XCTUnwrap(descendants(try XCTUnwrap(window.contentView)).compactMap { $0 as? NSTableView }.first)
        for (text, expected) in [("é", true), ("e\u{301}", false), ("é", true)] {
            editor.selectAll(nil); editor.insertText(text, replacementRange: NSRange(location: NSNotFound, length: 0))
            try await Task.sleep(for: .milliseconds(250)); window.contentView?.layoutSubtreeIfNeeded()
            let labels = (0..<table.numberOfRows).compactMap { table.view(atColumn: 0, row: $0, makeIfNecessary: true)?.accessibilityLabel() }
            XCTAssertEqual(labels.contains("é"), expected, "Query UTF-16: \(Array(text.utf16))")
            XCTAssertEqual(Array(editor.string.utf16), Array(text.utf16))
        }
    }

    @MainActor func testProjectSubstringSearchPreservesInternalSpaces() async throws {
        let store = try await HistoryStore(path: ":memory:")
        try await store.write(["projects": [["id": "a", "title": "Alpha Beta"], ["id": "b", "title": "Alpha  Beta"]]])
        for submenu in [false, true] {
            let model = CommandPaletteModel(store: store, startsWithProjects: submenu)
            model.query = "  ha  be  "
            await model.load()
            XCTAssertEqual(model.visibleProjects.map(\.id), ["b"])
            XCTAssertEqual(model.query, "  ha  be  ")
        }
    }

    @MainActor func testWhitespaceKeepsDefaultGroupsAndPinnedProject() async throws {
        let store = try await HistoryStore(path: ":memory:")
        try await store.write(["projects": (0..<81).map { ["id": "p\($0)", "title": String(format: "Project %03d", $0)] }, "threads": [["id": "chat", "projectId": "p0", "title": "Saved chat", "provider": "codex"]]])
        let model = CommandPaletteModel(store: store, currentProjectID: "p80")
        model.query = " \t\n "
        await model.load()
        XCTAssertTrue(model.resultsCurrent); XCTAssertTrue(model.projects.isEmpty)
        XCTAssertEqual(model.threads.map(\.id), ["chat"])
        _ = await model.beginNewThread()
        XCTAssertTrue(model.projectsOnly)
        model.query = " \t "
        await model.load()
        XCTAssertEqual(model.visibleProjects.first?.id, "p80")
        XCTAssertEqual(model.visibleProjects.count, 81)
        await model.load(more: .projects)
        XCTAssertEqual(model.visibleProjects.count, 81); XCTAssertFalse(model.moreProjects)
        model.back()
        XCTAssertEqual(model.query, " \t\n ", "Back restores the original editor text")
        XCTAssertFalse(model.resultsCurrent)
    }

    @MainActor func testSpacedActionSearchAndSubmenuBackPreserveEditor() async throws {
        _ = NSApplication.shared
        let store = try await HistoryStore(path: ":memory:")
        try await store.write(["projects": [["id": "a", "title": "Alpha"], ["id": "z", "title": "Zulu"]], "threads": [["id": "chat", "projectId": "a", "title": "Saved chat", "provider": "codex"]]])
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 576, height: 420), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = NSHostingView(rootView: CommandPalette(store: store, currentProjectID: "z", open: { _ in XCTFail("Unexpected conversation") }, chooseProject: { _ in XCTFail("Unexpected scope") }, newThread: { _ in XCTFail("Unexpected creation") }))
        window.makeKeyAndOrderFront(nil); defer { window.close() }
        try await Task.sleep(for: .milliseconds(250))
        let editor = try XCTUnwrap(window.firstResponder as? NSTextView)
        func descendants(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap(descendants) }
        let table = try XCTUnwrap(descendants(try XCTUnwrap(window.contentView)).compactMap { $0 as? NSTableView }.first)
        func labels() -> [String] { (0..<table.numberOfRows).compactMap { table.view(atColumn: 0, row: $0, makeIfNecessary: true)?.accessibilityLabel() } }
        func type(_ text: String) async throws {
            editor.selectAll(nil); editor.insertText(text, replacementRange: NSRange(location: NSNotFound, length: 0))
            try await Task.sleep(for: .milliseconds(250))
        }
        func key(_ characters: String, code: UInt16) async throws {
            window.sendEvent(try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: window.windowNumber, context: nil, characters: characters, charactersIgnoringModifiers: characters, isARepeat: false, keyCode: code)))
            try await Task.sleep(for: .milliseconds(250))
        }
        try await type("   ")
        XCTAssertEqual(labels(), ["Actions", "New thread in…", "All projects", "Recent Threads", "Saved chat"])
        let query = "  new   thread  "
        try await type(query)
        XCTAssertEqual(labels(), ["Actions", "New thread in…"])
        try await key("\r", code: 36)
        XCTAssertEqual(editor.string, ""); XCTAssertEqual(labels(), ["Projects", "Zulu", "Alpha"])
        try await type("  ")
        XCTAssertEqual(labels(), ["Projects", "Zulu", "Alpha"])
        try await key("\u{7f}", code: 51)
        XCTAssertEqual(editor.string, " "); XCTAssertEqual(labels().first, "Projects")
        try await key("\u{7f}", code: 51)
        XCTAssertEqual(editor.string, ""); XCTAssertEqual(labels().first, "Projects")
        try await key("\u{7f}", code: 51)
        XCTAssertEqual(editor.string, query); XCTAssertEqual(labels(), ["Actions", "New thread in…"])
        XCTAssertTrue(window.firstResponder === editor)
    }

    @MainActor func testMixedSectionsKeepDistinctIDsAndPageAcrossHeadings() async throws {
        _ = NSApplication.shared
        let store = try await HistoryStore(path: ":memory:")
        try await store.write(["projects": (0..<9).map { ["id": $0 == 0 ? "same" : "p\($0)", "title": String(format: "Match %02d", $0)] }, "threads": (0..<81).map {
            ["id": $0 == 0 ? "same" : "t\($0)", "projectId": "same", "title": "Match conversation \($0)", "provider": "codex", "updatedAt": 81 - $0] as [String: Any]
        }])
        var scopes: [String?] = [], opened: [String] = []
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 576, height: 420), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = NSHostingView(rootView: CommandPalette(store: store, open: { opened.append($0) }, chooseProject: { scopes.append($0?.id) }, newThread: { _ in XCTFail("Unexpected new thread") }))
        window.makeKeyAndOrderFront(nil); defer { window.close() }
        try await Task.sleep(for: .milliseconds(250))
        let editor = try XCTUnwrap(window.firstResponder as? NSTextView)
        editor.insertText("Match", replacementRange: NSRange(location: NSNotFound, length: 0))
        try await Task.sleep(for: .milliseconds(250))
        func descendants(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap(descendants) }
        let content = try XCTUnwrap(window.contentView)
        let table = try XCTUnwrap(descendants(content).compactMap { $0 as? NSTableView }.first)
        func key(_ characters: String, code: UInt16, times: Int = 1) async throws {
            for _ in 0..<times {
                window.sendEvent(try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: window.windowNumber, context: nil, characters: characters, charactersIgnoringModifiers: characters, isARepeat: false, keyCode: code)))
            }
            try await Task.sleep(for: .milliseconds(100))
            content.layoutSubtreeIfNeeded(); window.displayIfNeeded()
        }
        XCTAssertEqual(table.numberOfRows, 92)
        try await key("\r", code: 36)
        XCTAssertEqual(scopes, ["same"]); XCTAssertTrue(opened.isEmpty)
        try await key("\u{f701}", code: 125)
        XCTAssertEqual((table.delegate as? CommandPaletteRows.Coordinator)?.owner.selection, .project("same"), "The first Down after typing highlights the first result")
        try await key("\u{f701}", code: 125, times: 8)
        try await key("\r", code: 36); try await key("\r", code: 36)
        XCTAssertEqual(scopes.last ?? nil, "p8", "A project replaces More without changing the native row count")
        XCTAssertEqual(table.numberOfRows, 92)
        try await key("\u{f701}", code: 125); try await key("\r", code: 36)
        XCTAssertEqual(opened, ["same"], "A conversation sharing a project ID must remain a distinct action")
        XCTAssertEqual(scopes.count, 2, "Crossing the heading must not select the project with the same ID")
        try await key("\u{f701}", code: 125, times: 80)
        try await key("\r", code: 36); try await key("\r", code: 36)
        XCTAssertEqual(opened.last, "t80", "The final conversation replaces its own More row")
        XCTAssertEqual(table.numberOfRows, 92)
        table.scrollRowToVisible(1); content.layoutSubtreeIfNeeded(); window.displayIfNeeded()
        XCTAssertTrue(try XCTUnwrap(table.view(atColumn: 0, row: 1, makeIfNecessary: true)).accessibilityPerformPress())
        XCTAssertEqual(scopes.last ?? nil, "same")
        XCTAssertFalse(try XCTUnwrap(table.view(atColumn: 0, row: 0, makeIfNecessary: true)).accessibilityPerformPress(), "Headings cannot activate a result")
        XCTAssertTrue(window.firstResponder === editor)
    }

    @MainActor func testMainPaletteArrowsWrapAcrossActions() async throws {
        _ = NSApplication.shared
        let store = try await HistoryStore(path: ":memory:")
        try await store.write(["projects": [["id": "p", "title": "Project"]]])
        var scopes: [String?] = [], created: [String?] = []
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 576, height: 300), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = NSHostingView(rootView: CommandPalette(store: store, open: { _ in }, chooseProject: { scopes.append($0?.id) }, newThread: { created.append($0) }))
        window.makeKeyAndOrderFront(nil); defer { window.close() }
        try await Task.sleep(for: .milliseconds(300))
        func key(_ characters: String, code: UInt16) async throws {
            window.sendEvent(try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: window.windowNumber, context: nil, characters: characters, charactersIgnoringModifiers: characters, isARepeat: false, keyCode: code)))
            try await Task.sleep(for: .milliseconds(30))
        }
        try await key("\u{f700}", code: 126); try await key("\r", code: 36)
        XCTAssertEqual(scopes.count, 1); XCTAssertNil(scopes.last ?? nil)
        try await key("\u{f701}", code: 125); try await key("\r", code: 36)
        try await Task.sleep(for: .milliseconds(150))
        XCTAssertEqual(created, ["p"], "Down wraps from All projects back to New thread")
    }

    @MainActor func testCompositionReturnDoesNotRunPaletteAction() async throws {
        _ = NSApplication.shared
        let store = try await HistoryStore(path: ":memory:")
        try await store.write(["projects": [["id": "p", "title": "Project"]]])
        var created: [String?] = []
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 576, height: 300), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = NSHostingView(rootView: CommandPalette(store: store, open: { _ in }, chooseProject: { _ in }, newThread: { created.append($0) }))
        window.makeKeyAndOrderFront(nil); defer { window.close() }
        try await Task.sleep(for: .milliseconds(300))
        let field = try XCTUnwrap(window.firstResponder as? NSTextView)
        field.insertText("New", replacementRange: NSRange(location: NSNotFound, length: 0))
        try await Task.sleep(for: .milliseconds(250))
        field.setMarkedText("New", selectedRange: NSRange(location: 3, length: 0), replacementRange: NSRange(location: 0, length: 3))
        let enter = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: window.windowNumber, context: nil, characters: "\r", charactersIgnoringModifiers: "\r", isARepeat: false, keyCode: 36))
        window.sendEvent(enter); try await Task.sleep(for: .milliseconds(200))
        XCTAssertTrue(created.isEmpty, "Confirming composed text must not run New thread")
        field.unmarkText(); window.sendEvent(enter); try await Task.sleep(for: .milliseconds(200))
        XCTAssertEqual(created, ["p"], "Return still runs the selected action after composition finishes")
    }

    @MainActor func testProjectSubmenuPinsCurrentBeyondFirstPageAndFinishesDuplicateOnlyPage() async throws {
        let store = try await HistoryStore(path: ":memory:")
        try await store.write(["projects": (0..<81).map { ["id": String(format: "p%03d", $0), "title": String(format: "Project %03d", $0)] }, "threads": [["id": "chat", "projectId": "p000", "title": "Project chat", "provider": "codex"]]])
        let model = CommandPaletteModel(store: store, currentProjectID: "p080", startsWithProjects: true)
        await model.load()
        XCTAssertTrue(model.projectsOnly); XCTAssertTrue(model.resultsCurrent)
        XCTAssertEqual(model.projects.count, 80); XCTAssertTrue(model.moreProjects)
        XCTAssertTrue(model.threads.isEmpty); XCTAssertFalse(model.moreThreads)
        XCTAssertEqual(model.visibleProjects.count, 81)
        XCTAssertEqual(model.visibleProjects.first?.id, "p080", "The current project stays available beyond the catalog's first page")
        XCTAssertEqual(Set(model.visibleProjects.map(\.id)).count, 81)
        await model.load(more: .threads)
        XCTAssertTrue(model.threads.isEmpty, "Project selection cannot load conversation results")
        await model.load(more: .projects)
        XCTAssertEqual(model.projects.count, 81); XCTAssertFalse(model.moreProjects)
        XCTAssertEqual(model.visibleProjects.count, 81, "The final page must not repeat the pinned project")
        XCTAssertEqual(model.visibleProjects.first?.id, "p080")
        await model.load(more: .projects)
        XCTAssertEqual(model.visibleProjects.count, 81); XCTAssertFalse(model.moreProjects)
        XCTAssertNil(model.error)
    }

    @MainActor func testProjectSubmenuSearchesFullCatalogAndBackRestoresMainPalette() async throws {
        let store = try await HistoryStore(path: ":memory:")
        try await store.write(["projects": (0..<180).map { ["id": String(format: "p%03d", $0), "title": String(format: "Project %03d", $0)] }, "threads": [["id": "chat", "projectId": "p000", "title": "Saved chat", "provider": "codex"]]])
        let model = CommandPaletteModel(store: store, currentProjectID: "p000")
        await model.load()
        XCTAssertFalse(model.projectsOnly); XCTAssertEqual(model.threads.map(\.id), ["chat"])
        let immediate = await model.beginNewThread()
        XCTAssertNil(immediate); XCTAssertTrue(model.projectsOnly); XCTAssertEqual(model.query, "")
        await model.load()
        XCTAssertEqual(model.projects.count, 80); XCTAssertTrue(model.threads.isEmpty)
        model.query = "ject 179"
        XCTAssertFalse(model.resultsCurrent)
        await model.load()
        XCTAssertEqual(model.visibleProjects.map(\.id), ["p179"], "Search must reach unloaded projects and must not pin a nonmatching current project")
        XCTAssertFalse(model.moreProjects)
        model.back()
        XCTAssertFalse(model.projectsOnly); XCTAssertEqual(model.query, ""); XCTAssertFalse(model.resultsCurrent)
        await model.load()
        XCTAssertTrue(model.resultsCurrent); XCTAssertTrue(model.projects.isEmpty)
        XCTAssertEqual(model.threads.map(\.id), ["chat"])
        model.query = "Project"; await model.load()
        XCTAssertEqual(model.projects.count, 8, "The main palette keeps its compact project section")
        XCTAssertTrue(model.moreProjects); XCTAssertEqual(model.threads.map(\.id), ["chat"])
    }

    @MainActor func testPendingProjectSearchCannotRestoreObsoleteQueryOrSubmenu() async throws {
        let store = try await HistoryStore(path: ":memory:")
        try await store.write(["projects": (0..<180).map { ["id": String(format: "p%03d", $0), "title": String(format: "Project %03d", $0)] }, "threads": [["id": "chat", "projectId": "p000", "title": "Saved chat", "provider": "codex"]]])
        for back in [false, true] {
            let model = CommandPaletteModel(store: store, currentProjectID: "p000", startsWithProjects: true)
            await model.load()
            let entered = DispatchSemaphore(value: 0), release = DispatchSemaphore(value: 0)
            let held = Task.detached { await store.holdForRaceTest(entered: entered, release: release) }
            defer { release.signal() }
            XCTAssertEqual(entered.wait(timeout: .now() + 2), .success)
            model.query = "Project 17"
            let obsolete = Task { await model.load() }
            for _ in 0..<100 { if model.loading { break }; try await Task.sleep(for: .milliseconds(2)) }
            XCTAssertTrue(model.loading)
            if back { model.back() } else { model.query = "179" }
            XCTAssertFalse(model.resultsCurrent)
            var startedCurrent = false
            let current = Task { startedCurrent = true; await model.load() }
            for _ in 0..<100 { if startedCurrent { break }; try await Task.sleep(for: .milliseconds(2)) }
            XCTAssertTrue(startedCurrent)
            release.signal(); await held.value; await obsolete.value; await current.value
            XCTAssertEqual(model.projectsOnly, !back); XCTAssertTrue(model.resultsCurrent)
            XCTAssertEqual(model.query, back ? "" : "179")
            XCTAssertEqual(model.visibleProjects.map(\.id), back ? [] : ["p179"])
            XCTAssertEqual(model.threads.map(\.id), back ? ["chat"] : [])
            XCTAssertFalse(model.loading); XCTAssertNil(model.error)
        }
    }

    @MainActor func testSingleProjectCreatesImmediatelyAndObsoleteResolutionDoesNotCreate() async throws {
        let store = try await HistoryStore(path: ":memory:")
        try await store.write(["projects": [["id": "workspace/唯一", "title": "Only project"]]])
        let model = CommandPaletteModel(store: store)
        await model.load()
        let immediate = await model.beginNewThread()
        XCTAssertEqual(immediate, "workspace/唯一"); XCTAssertFalse(model.projectsOnly)
        XCTAssertFalse(model.loading); XCTAssertNil(model.error)
        let entered = DispatchSemaphore(value: 0), release = DispatchSemaphore(value: 0)
        let held = Task.detached { await store.holdForRaceTest(entered: entered, release: release) }
        defer { release.signal() }
        XCTAssertEqual(entered.wait(timeout: .now() + 2), .success)
        let obsolete = Task { await model.beginNewThread() }
        for _ in 0..<100 { if model.loading { break }; try await Task.sleep(for: .milliseconds(2)) }
        XCTAssertTrue(model.loading)
        model.query = "Changed while resolving"
        release.signal(); await held.value
        let rejected = await obsolete.value
        XCTAssertNil(rejected, "An obsolete single-project lookup must not trigger creation")
        XCTAssertFalse(model.projectsOnly); XCTAssertEqual(model.query, "Changed while resolving")
        XCTAssertFalse(model.loading); XCTAssertFalse(model.resultsCurrent)
    }
}
