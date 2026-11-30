import AppKit
import XCTest
@testable import HeyCode

final class SidebarRevealTests: XCTestCase {
    @MainActor func testSearchRevealsThreadBeyondFirstPageWithoutSkippingLaterPages() async throws {
        try await checkReveal(.olderThread)
    }

    @MainActor func testSearchRevealsProjectBeyondFirstPageWithoutSkippingLaterProjects() async throws {
        try await checkReveal(.unloadedProject)
    }

    @MainActor func testSearchRevealsThreadInsideCollapsedProject() async throws {
        try await checkReveal(.collapsedProject)
    }

    @MainActor func testSearchRevealsOffscreenThreadOnlyOnce() async throws {
        try await checkReveal(.offscreenThread)
    }

    @MainActor func testCommandKOpensRootWithoutReplacingSelectedProjectScope() async throws {
        try await checkCrossScopeActivation(superseded: false)
    }

    @MainActor func testDelayedConversationOpenCannotUndoNewerProjectScope() async throws {
        try await checkCrossScopeActivation(superseded: true)
    }

    private enum Scenario { case olderThread, unloadedProject, collapsedProject, offscreenThread }

    @MainActor private func checkReveal(_ scenario: Scenario) async throws {
        _ = NSApplication.shared
        let projectCount = scenario == .unloadedProject ? 180 : 1
        let threadCount = scenario == .olderThread ? 180 : scenario == .offscreenThread ? 80 : 2
        let targetProject = scenario == .unloadedProject ? "p179" : "p000"
        let projects = (0..<projectCount).map { ["id": String(format: "p%03d", $0), "title": String(format: "Project %03d", $0)] }
        let threads: [[String: Any]] = (0..<threadCount).map { index in
            ["id": "t\(index)", "projectId": index == 0 ? targetProject : "p000",
             "title": index == 0 ? "Unique reveal target" : "Conversation \(index)",
             "provider": "codex", "updatedAt": index]
        }
        let store = try await HistoryStore(path: ":memory:")
        try await store.write(["projects": projects, "threads": threads])
        let navigation = NavigationModel(store: store), conversation = ConversationModel(store: store)
        conversation.actions.send = { _, _, _ in }
        await navigation.refresh()
        await conversation.open("t\(threadCount - 1)")
        navigation.selectedThreadID = conversation.thread?.id
        let originalGroups = navigation.groups
        let initialThreadCount = originalGroups.reduce(0) { $0 + $1.threads.count }
        let window = HeyCodeWindow(navigation: navigation, conversation: conversation)
        window.makeKeyAndOrderFront(nil); defer { window.close() }
        try await settle(window)
        let content = try XCTUnwrap(window.contentView)
        let outline = try XCTUnwrap(descendants(content).compactMap { $0 as? NSOutlineView }.first)
        let scroll = try XCTUnwrap(outline.enclosingScrollView)
        if scenario == .collapsedProject {
            outline.collapseItem(try XCTUnwrap(navigation.groups.first))
            try await settle(window)
        } else if scenario == .offscreenThread {
            scroll.contentView.scroll(to: .zero); scroll.reflectScrolledClipView(scroll.contentView)
            let target = try XCTUnwrap(navigation.groups.first?.threads.first { $0.thread.id == "t0" })
            XCTAssertFalse(outline.visibleRect.intersects(outline.rect(ofRow: outline.row(forItem: target))))
        } else {
            XCTAssertFalse(navigation.groups.flatMap(\.threads).contains { $0.thread.id == "t0" })
        }

        let field = try XCTUnwrap(descendants(content).compactMap { $0 as? NSTextField }.first { $0.accessibilityIdentifier() == "sidebar-search" })
        XCTAssertTrue(window.makeFirstResponder(field))
        let editor = try XCTUnwrap(window.firstResponder as? NSTextView)
        editor.insertText("Unique reveal target", replacementRange: NSRange(location: 0, length: editor.string.utf16.count))
        for _ in 0..<80 {
            if navigation.searchResultsCurrent, navigation.searchResults.map(\.id) == ["t0"] { break }
            try await Task.sleep(for: .milliseconds(25))
        }
        XCTAssertEqual(navigation.searchResults.map(\.id), ["t0"])
        try await settle(window)
        window.sendEvent(try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0,
            windowNumber: window.windowNumber, context: nil, characters: "\r", charactersIgnoringModifiers: "\r", isARepeat: false, keyCode: 36)))
        for _ in 0..<80 {
            window.contentView?.layoutSubtreeIfNeeded()
            if conversation.thread?.id == "t0", (outline.item(atRow: outline.selectedRow) as? ThreadNode)?.thread.id == "t0",
               outline.visibleRect.contains(outline.rect(ofRow: outline.selectedRow)),
               (window.firstResponder as? NSTextView)?.accessibilityIdentifier() == "message-composer" { break }
            try await Task.sleep(for: .milliseconds(25))
        }
        XCTAssertEqual(conversation.thread?.id, "t0")
        XCTAssertEqual(navigation.selectedThreadID, "t0")
        XCTAssertEqual(navigation.search, "")
        let selected = try XCTUnwrap(outline.item(atRow: outline.selectedRow) as? ThreadNode)
        XCTAssertEqual(selected.thread.id, "t0", "Opening search must reveal the target in the restored catalog")
        let parent = try XCTUnwrap(outline.parent(forItem: selected) as? ProjectGroup)
        XCTAssertEqual(parent.project.id, targetProject)
        XCTAssertTrue(outline.isItemExpanded(parent))
        XCTAssertTrue(outline.visibleRect.contains(outline.rect(ofRow: outline.selectedRow)))
        XCTAssertTrue((outline.rowView(atRow: outline.selectedRow, makeIfNecessary: false) as? SidebarRow)?.isCurrent == true)
        XCTAssertEqual((window.firstResponder as? NSTextView)?.accessibilityIdentifier(), "message-composer")
        XCTAssertLessThanOrEqual(navigation.groups.count, originalGroups.count + 1)
        XCTAssertLessThanOrEqual(navigation.groups.reduce(0) { $0 + $1.threads.count }, initialThreadCount + 81,
                                 "Reveal must not load every preceding catalog page")
        XCTAssertTrue(originalGroups.allSatisfy { original in navigation.groups.contains { $0 === original } },
                      "Revealing a target preserves previously browsed project objects")

        if scenario == .olderThread {
            let anchor = try XCTUnwrap(parent.threads.first)
            scroll.contentView.scroll(to: NSPoint(x: 0, y: outline.rect(ofRow: outline.row(forItem: anchor)).minY + 7))
            scroll.reflectScrolledClipView(scroll.contentView)
            let offset = scroll.contentView.bounds.minY, request = navigation.revealRequest
            XCTAssertFalse(outline.visibleRect.intersects(outline.rect(ofRow: outline.selectedRow)))
            await navigation.refresh()
            try await settle(window)
            let refreshed = try XCTUnwrap(navigation.groups.first)
            XCTAssertEqual(refreshed.threads.count, 80)
            XCTAssertEqual(refreshed.revealedThread?.thread.id, "t0", "A full refresh must retain the extra active root")
            XCTAssertEqual(navigation.revealRequest, request)
            XCTAssertEqual(scroll.contentView.bounds.minY, offset, accuracy: 1, "A full refresh must not repeat the reveal scroll")
            XCTAssertEqual((outline.item(atRow: outline.selectedRow) as? ThreadNode)?.thread.id, "t0")
            XCTAssertFalse(outline.visibleRect.intersects(outline.rect(ofRow: outline.selectedRow)))
            for _ in 0..<4 where refreshed.hasMore { await navigation.load(refreshed, append: true) }
            let ids = refreshed.threads.map(\.thread.id)
            XCTAssertFalse(refreshed.hasMore)
            XCTAssertEqual(ids.count, threadCount)
            XCTAssertEqual(Set(ids), Set(threads.compactMap { $0["id"] as? String }), "Reveal must preserve the thread paging cursor")
        } else if scenario == .unloadedProject {
            for _ in 0..<4 where navigation.hasMoreProjects { await navigation.refresh(append: true) }
            let ids = navigation.groups.map { $0.project.id }
            XCTAssertFalse(navigation.hasMoreProjects)
            XCTAssertEqual(ids.count, projectCount)
            XCTAssertEqual(Set(ids), Set(projects.compactMap { $0["id"] }), "Reveal must preserve the project paging cursor")
            let target = try XCTUnwrap(navigation.groups.first { $0.project.id == targetProject })
            if !target.loaded { await navigation.load(target) }
            XCTAssertEqual(target.threads.map(\.thread.id), ["t0"], "Ordinary paging must not duplicate the revealed target")
        } else if scenario == .offscreenThread {
            let anchor = try XCTUnwrap(parent.threads.first { $0.thread.id == "t79" })
            scroll.contentView.scroll(to: NSPoint(x: 0, y: outline.rect(ofRow: outline.row(forItem: anchor)).minY + 7))
            scroll.reflectScrolledClipView(scroll.contentView)
            let offset = scroll.contentView.bounds.minY
            XCTAssertFalse(outline.visibleRect.intersects(outline.rect(ofRow: outline.selectedRow)))
            await navigation.load(parent)
            try await settle(window)
            XCTAssertEqual(scroll.contentView.bounds.minY, offset, accuracy: 1, "A background refresh must not repeat activation's scroll")
            XCTAssertFalse(outline.visibleRect.intersects(outline.rect(ofRow: outline.selectedRow)))
            XCTAssertEqual((outline.item(atRow: outline.selectedRow) as? ThreadNode)?.thread.id, "t0")
        }
    }

    @MainActor private func checkCrossScopeActivation(superseded: Bool) async throws {
        _ = NSApplication.shared
        let store = try await HistoryStore(path: ":memory:")
        try await store.write(["projects": [["id": "a", "title": "Alpha"], ["id": "b", "title": "Beta"], ["id": "c", "title": "Gamma"]], "threads": [
            ["id": "original", "projectId": "a", "title": "Original", "provider": "codex"],
            ["id": "target", "projectId": "b", "title": "Acrossscope", "provider": "codex"],
        ]])
        let navigation = NavigationModel(store: store), conversation = ConversationModel(store: store)
        conversation.actions.send = { _, _, _ in }
        await navigation.refresh()
        let original = try XCTUnwrap(navigation.groups.first { $0.project.id == "a" }?.project)
        let newer = try XCTUnwrap(navigation.groups.first { $0.project.id == "c" }?.project)
        await navigation.refresh(project: original)
        await conversation.open("original"); navigation.selectedThreadID = "original"
        let window = HeyCodeWindow(navigation: navigation, conversation: conversation)
        window.makeKeyAndOrderFront(nil); defer { window.close() }
        try await settle(window)
        let content = try XCTUnwrap(window.contentView)
        let outline = try XCTUnwrap(descendants(content).compactMap { $0 as? NSOutlineView }.first)
        XCTAssertTrue(window.makeFirstResponder(outline))
        let shortcut = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: .command, timestamp: 0,
            windowNumber: window.windowNumber, context: nil, characters: "k", charactersIgnoringModifiers: "k", isARepeat: false, keyCode: 40))
        XCTAssertTrue(window.performKeyEquivalent(with: shortcut))
        try await settle(window)
        let palette = try XCTUnwrap(window.attachedSheet)
        let search = try XCTUnwrap(palette.firstResponder as? NSTextView)
        search.insertText("Acrossscope", replacementRange: NSRange(location: 0, length: search.string.utf16.count))
        let rows = try XCTUnwrap(descendants(try XCTUnwrap(palette.contentView)).compactMap { $0 as? NSTableView }.first { $0.accessibilityIdentifier() == "command-palette-rows" })
        for _ in 0..<80 {
            if rows.numberOfRows == 2, rows.selectedRow == -1 { break }
            try await Task.sleep(for: .milliseconds(25))
        }
        XCTAssertEqual(rows.numberOfRows, 2); XCTAssertEqual(rows.selectedRow, -1, "Typing clears the highlight; Return still opens the first result")
        XCTAssertEqual((rows.view(atColumn: 0, row: 1, makeIfNecessary: true) as? NSTableCellView)?.textField?.stringValue, "Acrossscope")
        let request = navigation.revealRequest, focusRequest = conversation.composerFocusRequest
        let entered = DispatchSemaphore(value: 0), release = DispatchSemaphore(value: 0)
        var held: Task<Void, Never>?
        if superseded {
            held = Task.detached { await store.holdForRaceTest(entered: entered, release: release) }
            XCTAssertEqual(entered.wait(timeout: .now() + 2), .success)
        }
        defer { release.signal() }
        palette.sendEvent(try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0,
            windowNumber: palette.windowNumber, context: nil, characters: "\r", charactersIgnoringModifiers: "\r", isARepeat: false, keyCode: 36)))
        if superseded {
            for _ in 0..<80 {
                if conversation.loading, navigation.selectedThreadID == "target" { break }
                try await Task.sleep(for: .milliseconds(10))
            }
            XCTAssertTrue(conversation.loading, "The pending operation must be conversation.open, before reveal starts")
            XCTAssertEqual(navigation.selectedThreadID, "target")
            let switching = Task { await navigation.refresh(project: newer) }
            for _ in 0..<80 {
                if navigation.selectedProject?.id == newer.id { break }
                try await Task.sleep(for: .milliseconds(2))
            }
            XCTAssertEqual(navigation.selectedProject?.id, newer.id)
            release.signal()
            if let held { await held.value }
            await switching.value
        }
        for _ in 0..<80 {
            window.contentView?.layoutSubtreeIfNeeded()
            if conversation.thread?.id == "target", !conversation.loading, !navigation.isLoading, window.attachedSheet == nil,
               superseded || (window.firstResponder as? NSTextView)?.accessibilityIdentifier() == "message-composer" { break }
            try await Task.sleep(for: .milliseconds(25))
        }
        try await settle(window)
        XCTAssertEqual(conversation.thread?.id, "target")
        XCTAssertEqual(navigation.selectedProject?.id, superseded ? "c" : "a")
        XCTAssertEqual(navigation.groups.map { $0.project.id }, superseded ? ["c"] : ["a"])
        XCTAssertNil(window.attachedSheet)
        if superseded {
            XCTAssertEqual(navigation.revealRequest, request, "A newer scope choice invalidates the entire pending activation")
            XCTAssertEqual(conversation.composerFocusRequest, focusRequest)
            XCTAssertTrue(navigation.groups.allSatisfy { $0.revealedThread == nil })
        } else {
            XCTAssertEqual(navigation.selectedThreadID, "target")
            XCTAssertEqual(navigation.revealRequest, request, "An out-of-scope chat must not replace the chosen project filter")
            XCTAssertTrue(navigation.groups.allSatisfy { $0.revealedThread == nil })
            XCTAssertEqual(conversation.composerFocusRequest, focusRequest + 1)
            XCTAssertEqual((window.firstResponder as? NSTextView)?.accessibilityIdentifier(), "message-composer")
        }
    }

    @MainActor private func settle(_ window: NSWindow) async throws {
        try await Task.sleep(for: .milliseconds(180))
        window.contentView?.layoutSubtreeIfNeeded()
    }

    @MainActor private func descendants(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap(descendants) }
}
