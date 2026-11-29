import XCTest
@testable import HeyCode

final class NavigationRevealTests: XCTestCase {
    @MainActor func testDelayedProjectRevealRejectsNewSelectionAndScope() async throws {
        for changeScope in [false, true] {
            let (store, navigation) = try await fixture()
            let target = try await thread("remote179", in: store)
            let originalProject = try XCTUnwrap(navigation.groups.first?.project)
            navigation.selectedThreadID = target.id
            let request = navigation.revealRequest
            let entered = DispatchSemaphore(value: 0), release = DispatchSemaphore(value: 0)
            let held = Task.detached { await store.holdForRaceTest(entered: entered, release: release) }
            defer { release.signal() }
            XCTAssertEqual(entered.wait(timeout: .now() + 2), .success)
            var started = false
            let pending = Task { started = true; await navigation.reveal(target) }
            for _ in 0..<100 { if started { break }; try await Task.sleep(for: .milliseconds(2)) }
            XCTAssertTrue(started)
            var switching: Task<Void, Never>?
            if changeScope {
                switching = Task { await navigation.refresh(project: originalProject) }
                for _ in 0..<100 { if navigation.isLoading { break }; try await Task.sleep(for: .milliseconds(2)) }
                XCTAssertEqual(navigation.selectedProject?.id, originalProject.id)
                XCTAssertTrue(navigation.isLoading)
            } else { navigation.selectedThreadID = "t179" }
            release.signal(); await held.value; await pending.value
            if let switching { await switching.value }
            XCTAssertEqual(navigation.revealRequest, request, "An obsolete project lookup must not request a sidebar scroll")
            XCTAssertFalse(navigation.groups.contains { $0.project.id == "p179" })
            XCTAssertTrue(navigation.groups.allSatisfy { $0.revealedThread == nil })
            XCTAssertEqual(navigation.selectedThreadID, changeScope ? target.id : "t179")
            XCTAssertEqual(navigation.selectedProject?.id, changeScope ? originalProject.id : nil)
            XCTAssertNil(navigation.error)
        }
    }

    @MainActor func testRepeatedRevealsRetainOnlyOneExtraProjectAndThread() async throws {
        let (store, navigation) = try await fixture()
        let baseline = navigation.groups
        let ids = Set(baseline.map { $0.project.id })
        let paged = try XCTUnwrap(baseline.first)
        let threads = paged.threads, cursor = paged.cursor?.id
        for index in 100..<120 {
            let target = try await thread("remote\(index)", in: store)
            navigation.selectedThreadID = target.id
            await navigation.reveal(target)
            XCTAssertEqual(navigation.groups.count, baseline.count + 1)
            XCTAssertEqual(navigation.groups.filter { !ids.contains($0.project.id) }.map { $0.project.id }, [target.projectId!])
            XCTAssertEqual(navigation.groups.filter { $0.revealedThread != nil }.count, 1)
            XCTAssertTrue(baseline.allSatisfy { previous in navigation.groups.contains { $0 === previous } })
            XCTAssertTrue(paged.threads.elementsEqual(threads, by: { $0 === $1 }))
            XCTAssertEqual(paged.cursor?.id, cursor)
        }
        for index in 0..<20 {
            let target = try await thread("t\(index)", in: store)
            navigation.selectedThreadID = target.id
            await navigation.reveal(target)
            XCTAssertEqual(navigation.groups.count, baseline.count, "Previous temporary projects must not accumulate")
            XCTAssertEqual(navigation.groups.filter { $0.revealedThread != nil }.count, 1)
            XCTAssertNotNil(paged.revealedThread)
            XCTAssertTrue(paged.threads.elementsEqual(threads, by: { $0 === $1 }), "Reveals must not grow the paged thread list")
            XCTAssertEqual(paged.cursor?.id, cursor)
        }
        let loaded = try await thread("t179", in: store)
        navigation.selectedThreadID = loaded.id
        await navigation.reveal(loaded)
        XCTAssertTrue(navigation.groups.allSatisfy { $0.revealedThread == nil }, "An ordinary loaded row needs no retained extra")
        XCTAssertTrue(paged.hasMore)
    }

    @MainActor func testNormalPagingAdoptsRevealedItemsWithoutMovingCursors() async throws {
        let (store, navigation) = try await fixture()
        let group = try XCTUnwrap(navigation.groups.first)
        let initialIDs = group.threads.map(\.thread.id), cursor = group.cursor?.id
        let oldThread = try await thread("t0", in: store)
        navigation.selectedThreadID = oldThread.id
        await navigation.reveal(oldThread)
        XCTAssertNotNil(group.revealedThread)
        XCTAssertEqual(group.threads.map(\.thread.id), initialIDs)
        XCTAssertEqual(group.cursor?.id, cursor)
        for _ in 0..<4 where group.hasMore { await navigation.load(group, append: true) }
        XCTAssertFalse(group.hasMore); XCTAssertNil(group.revealedThread)
        XCTAssertEqual(group.threads.count, 180)
        XCTAssertEqual(Set(group.threads.map(\.thread.id)), Set((0..<180).map { "t\($0)" }))

        let remote = try await thread("remote179", in: store)
        navigation.selectedThreadID = remote.id
        await navigation.reveal(remote)
        let extra = try XCTUnwrap(navigation.groups.first { $0.project.id == "p179" })
        XCTAssertEqual(navigation.groups.count, 81)
        for _ in 0..<4 where navigation.hasMoreProjects { await navigation.refresh(append: true) }
        XCTAssertFalse(navigation.hasMoreProjects)
        XCTAssertEqual(navigation.groups.count, 180)
        XCTAssertEqual(Set(navigation.groups.map { $0.project.id }), Set((0..<180).map { String(format: "p%03d", $0) }))
        XCTAssertTrue(navigation.groups.first { $0.project.id == "p179" } === extra, "Paging adopts the revealed project without replacing its row")
        await navigation.load(extra)
        XCTAssertNil(extra.revealedThread)
        XCTAssertEqual(extra.threads.map(\.thread.id), ["remote179"])
        let loaded = try await thread("t179", in: store)
        navigation.selectedThreadID = loaded.id
        await navigation.reveal(loaded)
        XCTAssertEqual(navigation.groups.count, 180, "An adopted project remains after the active chat changes")
        XCTAssertTrue(navigation.groups.contains { $0 === extra })
    }

    @MainActor func testSubagentRevealNeverInjectsAChildIntoRootCatalog() async throws {
        let (store, navigation) = try await fixture()
        try await store.write(["threads": [["id": "child", "projectId": "p179", "title": "Child", "provider": "claude", "parentId": "remote179"]]])
        let child = try await thread("child", in: store)
        XCTAssertEqual(child.parentId, "remote179")
        let original = navigation.groups, request = navigation.revealRequest
        navigation.selectedThreadID = child.id
        await navigation.reveal(child)
        XCTAssertTrue(navigation.groups.elementsEqual(original, by: { $0 === $1 }))
        XCTAssertTrue(navigation.groups.allSatisfy { $0.revealedThread == nil })
        XCTAssertFalse(navigation.groups.flatMap(\.threads).contains { $0.thread.id == child.id })
        XCTAssertEqual(navigation.revealRequest, request)
    }

    @MainActor private func fixture() async throws -> (HistoryStore, NavigationModel) {
        let store = try await HistoryStore(path: ":memory:")
        let projects = (0..<180).map { ["id": String(format: "p%03d", $0), "title": String(format: "Project %03d", $0)] }
        let threads: [[String: Any]] = (0..<180).map { ["id": "t\($0)", "projectId": "p000", "title": "Root \($0)", "provider": "codex", "updatedAt": $0] }
            + (100..<180).map { ["id": "remote\($0)", "projectId": String(format: "p%03d", $0), "title": "Remote \($0)", "provider": "codex", "updatedAt": $0] }
        try await store.write(["projects": projects, "threads": threads])
        let navigation = NavigationModel(store: store)
        await navigation.refresh()
        return (store, navigation)
    }

    private func thread(_ id: String, in store: HistoryStore) async throws -> ThreadSummary {
        let detail: ThreadDetail = try await store.call(["op": "thread", "id": id])
        return try XCTUnwrap(detail.thread)
    }
}
