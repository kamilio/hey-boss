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

    @MainActor private func settle(_ window: NSWindow) async throws {
        try await Task.sleep(for: .milliseconds(180))
        window.contentView?.layoutSubtreeIfNeeded()
    }

    @MainActor private func descendants(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap(descendants) }
}
