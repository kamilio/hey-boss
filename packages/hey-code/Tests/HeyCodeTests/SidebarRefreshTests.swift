import AppKit
import XCTest
@testable import HeyCode

final class SidebarRefreshTests: XCTestCase {
    @MainActor func testProjectLoadStartedDuringRefreshIsIncludedBeforePublication() async throws {
        let store = try await HistoryStore(path: ":memory:")
        try await store.write(["projects": (0..<12).map { ["id": "p\($0)", "title": String(format: "Project %02d", $0)] },
                               "threads": [["id": "t", "projectId": "p6", "title": "Current chat", "provider": "codex", "status": "running"]]])
        let navigation = NavigationModel(store: store)
        await navigation.refresh()
        let oldGroups = navigation.groups, opening = oldGroups[6]
        XCTAssertFalse(opening.loaded)
        let entered = DispatchSemaphore(value: 0), release = DispatchSemaphore(value: 0)
        let held = Task.detached { await store.holdForRaceTest(entered: entered, release: release) }
        defer { release.signal() }
        XCTAssertEqual(entered.wait(timeout: .now() + 2), .success)
        let refresh = Task { await navigation.refresh() }
        for _ in 0..<100 { if navigation.isLoading { break }; try await Task.sleep(for: .milliseconds(2)) }
        XCTAssertTrue(navigation.isLoading)
        let load = Task { await navigation.load(opening) }
        for _ in 0..<100 { if opening.loading { break }; try await Task.sleep(for: .milliseconds(2)) }
        XCTAssertTrue(opening.loading)
        XCTAssertTrue(navigation.groups.elementsEqual(oldGroups, by: { $0 === $1 }), "Keep the existing catalog until fresh groups are ready")
        release.signal(); await held.value; await load.value; await refresh.value
        let refreshed = try XCTUnwrap(navigation.groups.first { $0.project.id == "p6" })
        XCTAssertTrue(refreshed.loaded)
        XCTAssertEqual(refreshed.threads.map(\.thread.id), ["t"])
        XCTAssertEqual(refreshed.threads.first?.thread.status, "running")
        XCTAssertFalse(refreshed.loading); XCTAssertFalse(navigation.isLoading)
        XCTAssertEqual(navigation.groups.filter(\.loaded).count, 7)
        XCTAssertFalse(navigation.groups[7].loaded)
        XCTAssertNil(navigation.error)
    }

    @MainActor func testRefreshReloadsVisibleExpandedProjectBeyondInitialPrefetch() async throws {
        _ = NSApplication.shared
        let store = try await HistoryStore(path: ":memory:")
        let projects = (0..<180).map { ["id": String(format: "p%03d", $0), "title": String(format: "Project %03d", $0)] }
        let threads: [[String: Any]] = (0..<180).map { ["id": "t\($0)", "projectId": "p006", "title": "Conversation \($0)", "provider": "codex", "updatedAt": $0] }
            + (0..<6).map { ["id": "initial\($0)", "projectId": String(format: "p%03d", $0), "title": "Initial \($0)", "provider": "codex", "updatedAt": 0] }
            + [["id": "lazy", "projectId": "p007", "title": "Still unopened", "provider": "claude", "updatedAt": 0]]
        try await store.write(["projects": projects, "threads": threads])
        let navigation = NavigationModel(store: store), conversation = ConversationModel(store: store)
        await navigation.refresh(); await conversation.open("initial0"); navigation.selectedThreadID = "initial0"
        XCTAssertEqual(navigation.groups.count, 80); XCTAssertTrue(navigation.hasMoreProjects)
        XCTAssertEqual(navigation.groups.filter(\.loaded).count, 6)
        XCTAssertTrue(navigation.groups.prefix(6).allSatisfy(\.loaded))
        let seventh = navigation.groups[6]
        XCTAssertEqual(seventh.project.id, "p006"); XCTAssertFalse(seventh.loaded)
        XCTAssertFalse(navigation.groups[7].loaded)

        let window = HeyCodeWindow(navigation: navigation, conversation: conversation)
        window.makeKeyAndOrderFront(nil); defer { window.close() }
        try await settle(window)
        let outline = try XCTUnwrap(descendants(try XCTUnwrap(window.contentView)).compactMap { $0 as? NSOutlineView }.first)
        let scroll = try XCTUnwrap(outline.enclosingScrollView)
        outline.expandItem(seventh)
        for _ in 0..<80 {
            if seventh.loaded { break }
            try await Task.sleep(for: .milliseconds(25))
        }
        XCTAssertTrue(seventh.loaded); XCTAssertEqual(seventh.threads.count, 80)
        await navigation.load(seventh, append: true)
        XCTAssertEqual(seventh.threads.count, 160)
        XCTAssertEqual(seventh.cursor?.id, "t20")
        try await settle(window)
        let anchor = try XCTUnwrap(seventh.threads.first { $0.thread.id == "t150" })
        let anchorRow = outline.row(forItem: anchor)
        XCTAssertGreaterThanOrEqual(anchorRow, 0)
        XCTAssertTrue(window.makeFirstResponder(outline))
        outline.selectRowIndexes(IndexSet(integer: anchorRow), byExtendingSelection: false)
        scroll.contentView.scroll(to: NSPoint(x: 0, y: outline.rect(ofRow: anchorRow).minY + 7))
        scroll.reflectScrolledClipView(scroll.contentView)
        let anchorOffset = outline.rect(ofRow: anchorRow).minY - scroll.contentView.bounds.minY
        XCTAssertFalse(outline.isItemExpanded(navigation.groups[7]))

        try await store.write(["threads": [
            ["id": "new", "projectId": "p006", "title": "New activity", "provider": "claude", "status": "running", "updatedAt": 1000],
            ["id": "t150", "projectId": "p006", "title": "Refreshed visible title", "provider": "codex", "status": "waiting", "updatedAt": 150],
        ]])
        await navigation.refresh()
        for _ in 0..<80 {
            window.contentView?.layoutSubtreeIfNeeded()
            if let group = navigation.groups.first(where: { $0.project.id == "p006" }), group.loaded,
               group.threads.first?.thread.id == "new" { break }
            try await Task.sleep(for: .milliseconds(25))
        }
        try await settle(window)
        let refreshed = try XCTUnwrap(navigation.groups.first { $0.project.id == "p006" })
        XCTAssertTrue(refreshed.loaded, "Restoring an expanded project must reload its rows without another click")
        XCTAssertTrue(outline.isItemExpanded(refreshed))
        XCTAssertEqual(refreshed.threads.count, 80, "Full refresh resets to the first bounded thread page")
        XCTAssertEqual(refreshed.threads.first?.thread.id, "new", "Previously loaded rows cannot simply be copied unchanged")
        XCTAssertEqual(refreshed.cursor?.id, "t101"); XCTAssertTrue(refreshed.hasMore)
        let refreshedAnchor = try XCTUnwrap(refreshed.threads.first { $0.thread.id == "t150" })
        XCTAssertEqual(refreshedAnchor.thread.title, "Refreshed visible title")
        XCTAssertEqual(refreshedAnchor.thread.status, "waiting")
        let refreshedRow = outline.row(forItem: refreshedAnchor)
        XCTAssertGreaterThanOrEqual(refreshedRow, 0)
        XCTAssertEqual(outline.rect(ofRow: refreshedRow).minY - scroll.contentView.bounds.minY, anchorOffset, accuracy: 1)
        XCTAssertEqual((outline.item(atRow: outline.selectedRow) as? ThreadNode)?.thread.id, "t150")
        XCTAssertEqual((outline.view(atColumn: 0, row: refreshedRow, makeIfNecessary: true) as? NSTableCellView)?.textField?.stringValue, "Refreshed visible title")
        XCTAssertTrue(window.firstResponder === outline)
        XCTAssertEqual(conversation.thread?.id, "initial0"); XCTAssertEqual(navigation.selectedThreadID, "initial0")
        XCTAssertEqual(navigation.groups.count, 80); XCTAssertTrue(navigation.hasMoreProjects)
        XCTAssertTrue(navigation.groups.prefix(6).allSatisfy(\.loaded))
        XCTAssertEqual(navigation.groups.filter(\.loaded).count, 7, "Only the initial prefetch and the browsed project need thread data")
        let eighth = try XCTUnwrap(navigation.groups.first { $0.project.id == "p007" })
        XCTAssertFalse(eighth.loaded); XCTAssertTrue(eighth.threads.isEmpty)
        XCTAssertFalse(outline.isItemExpanded(eighth))

        for _ in 0..<4 where refreshed.hasMore { await navigation.load(refreshed, append: true) }
        let ids = refreshed.threads.map(\.thread.id)
        XCTAssertFalse(refreshed.hasMore)
        XCTAssertEqual(ids.count, 181)
        XCTAssertEqual(Set(ids), Set(["new"] + (0..<180).map { "t\($0)" }), "Paging after refresh must neither skip nor duplicate conversations")
        XCTAssertEqual(refreshed.cursor?.id, "t0")
        XCTAssertEqual(navigation.groups.count, 80)
        XCTAssertFalse(eighth.loaded)
    }

    @MainActor private func settle(_ window: NSWindow) async throws {
        try await Task.sleep(for: .milliseconds(180))
        window.contentView?.layoutSubtreeIfNeeded()
    }

    @MainActor private func descendants(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap(descendants) }
}
