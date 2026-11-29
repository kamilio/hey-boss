import XCTest
import AppKit
import SwiftUI
@testable import HeyCode

final class CommandPaletteProjectTests: XCTestCase {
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
        model.query = "179"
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
