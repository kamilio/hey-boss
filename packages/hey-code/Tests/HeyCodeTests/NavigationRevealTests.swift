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

    @MainActor func testRefreshUpdatesRetainedThreadOutsideFirstPage() async throws {
        for wholeCatalog in [false, true] {
            let (store, navigation) = try await fixture()
            let target = try await thread("t0", in: store)
            navigation.selectedThreadID = target.id
            await navigation.reveal(target)
            let original = try XCTUnwrap(navigation.groups.first)
            XCTAssertEqual(original.revealedThread?.thread.id, "t0")
            let request = navigation.revealRequest, cursor = original.cursor?.id
            try await store.write(["threads": [["id": "t0", "projectId": "p000", "title": "Updated retained root", "provider": "codex", "status": "waiting", "updatedAt": 0]]])
            if wholeCatalog { await navigation.refresh() }
            else { await navigation.load(original) }
            let refreshed = try XCTUnwrap(navigation.groups.first { $0.project.id == "p000" })
            let retained = try XCTUnwrap(refreshed.revealedThread?.thread)
            XCTAssertEqual(retained.id, "t0")
            XCTAssertEqual(retained.title, "Updated retained root", "Refreshing must update the active row outside the first thread page")
            XCTAssertEqual(retained.status, "waiting")
            XCTAssertEqual(retained.updatedAt, 0)
            XCTAssertEqual(refreshed.threads.count, 80)
            XCTAssertFalse(refreshed.threads.contains { $0.thread.id == "t0" })
            XCTAssertEqual(refreshed.cursor?.id, cursor); XCTAssertTrue(refreshed.hasMore)
            XCTAssertEqual(navigation.groups.count, 80)
            XCTAssertEqual(navigation.revealRequest, request, "Fresh metadata must not scroll the sidebar again")
            XCTAssertEqual(navigation.selectedThreadID, "t0")
        }
    }

    @MainActor func testScopeRoundTripRestoresFreshRetainedRoot() async throws {
        for (wholeCatalog, moved) in [(false, false), (true, false), (false, true), (true, true)] {
            let (store, navigation) = try await fixture()
            let target = try await thread("t0", in: store)
            let destination = try XCTUnwrap(navigation.groups.first { $0.project.id == (moved ? "p002" : "p000") }?.project)
            let away = try XCTUnwrap(navigation.groups.first { $0.project.id == "p001" }?.project)
            if moved {
                let rows: [[String: Any]] = (0..<80).map {
                    ["id": "newer\($0)", "projectId": destination.id, "title": "Newer root \($0)", "provider": "codex", "updatedAt": $0 + 1]
                }
                try await store.write(["threads": rows])
            }
            navigation.selectedThreadID = target.id
            await navigation.reveal(target)
            let request = navigation.revealRequest
            await navigation.refresh(project: away)
            XCTAssertEqual(navigation.groups.map { $0.project.id }, [away.id])
            XCTAssertTrue(navigation.groups.allSatisfy { $0.thread(id: target.id) == nil })
            XCTAssertEqual(navigation.selectedThreadID, target.id)
            XCTAssertEqual(navigation.revealRequest, request)

            try await store.write(["threads": [["id": target.id, "projectId": destination.id, "title": "Updated while hidden", "provider": "codex", "status": "waiting", "updatedAt": 0]]])
            await navigation.refresh(project: away)
            XCTAssertEqual(navigation.selectedProject?.id, away.id)
            XCTAssertEqual(navigation.groups.map { $0.project.id }, [away.id])
            XCTAssertTrue(navigation.groups.allSatisfy { $0.revealedThread == nil })
            await navigation.refresh(project: wholeCatalog ? nil : destination)
            let group = try XCTUnwrap(navigation.groups.first { $0.project.id == destination.id })
            let restored = try XCTUnwrap(group.revealedThread?.thread)
            XCTAssertEqual(restored.id, target.id)
            XCTAssertEqual(restored.projectId, destination.id)
            XCTAssertEqual(restored.title, "Updated while hidden")
            XCTAssertEqual(restored.status, "waiting"); XCTAssertEqual(restored.updatedAt, 0)
            XCTAssertEqual(group.threads.count, 80)
            XCTAssertFalse(group.threads.contains { $0.thread.id == target.id })
            XCTAssertEqual(group.cursor?.id, moved ? "newer0" : "t100")
            XCTAssertEqual(navigation.groups.count, wholeCatalog ? 80 : 1)
            XCTAssertEqual(navigation.selectedProject?.id, wholeCatalog ? nil : destination.id)
            XCTAssertEqual(navigation.selectedThreadID, target.id)
            XCTAssertEqual(navigation.revealRequest, request, "Changing the project filter must not trigger another activation scroll")
        }
    }

    @MainActor func testRefreshUpdatesRetainedProjectOutsideCatalogPage() async throws {
        for wholeCatalog in [false, true] {
            let (store, navigation) = try await fixture()
            let target = try await thread("remote179", in: store)
            navigation.selectedThreadID = target.id
            await navigation.reveal(target)
            let request = navigation.revealRequest
            XCTAssertEqual(navigation.groups.count, 81)
            try await store.write(["projects": [["id": "p179", "title": "Zed renamed project", "path": "/updated/project", "environment": "Updated machine", "iconPath": "fresh.svg"]]])
            if wholeCatalog { await navigation.refresh() }
            else { await navigation.load(try XCTUnwrap(navigation.groups.last)) }
            let extra = try XCTUnwrap(navigation.groups.first { $0.project.id == "p179" })
            XCTAssertEqual(extra.project.title, "Zed renamed project")
            XCTAssertEqual(extra.project.path, "/updated/project")
            XCTAssertEqual(extra.project.environment, "Updated machine")
            XCTAssertEqual(extra.project.iconPath, "fresh.svg")
            XCTAssertEqual(extra.thread(id: target.id)?.thread.id, target.id)
            XCTAssertEqual(navigation.groups.count, 81)
            XCTAssertEqual(navigation.groups.last?.project.id, "p179")
            XCTAssertEqual(navigation.revealRequest, request)
            await navigation.refresh(append: true)
            XCTAssertEqual(navigation.groups.count, 161)
            XCTAssertEqual(navigation.groups.last?.project.id, "p179", "Metadata lookup must not advance the catalog cursor")
            XCTAssertEqual(Set(navigation.groups.map { $0.project.id }).count, navigation.groups.count)
        }
    }

    @MainActor func testRefreshMovesRetainedRootWithoutLeavingDuplicateInOldProject() async throws {
        for (wholeCatalog, scoped) in [(false, false), (true, false), (false, true), (true, true)] {
            let (store, navigation) = try await fixture()
            let target = try await thread("t0", in: store)
            let project = try XCTUnwrap(navigation.groups.first?.project)
            if scoped { await navigation.refresh(project: project) }
            navigation.selectedThreadID = target.id
            await navigation.reveal(target)
            let owner = try XCTUnwrap(navigation.groups.first)
            let request = navigation.revealRequest
            try await store.write(["threads": [["id": "t0", "projectId": "p001", "title": "Moved root", "provider": "codex", "status": "running", "updatedAt": 1000]]])
            if wholeCatalog { await navigation.refresh(project: scoped ? project : nil) }
            else { await navigation.load(owner) }
            let previous = try XCTUnwrap(navigation.groups.first { $0.project.id == "p000" })
            XCTAssertNil(previous.thread(id: target.id), "A moved active chat must disappear from its former project")
            let displayed = navigation.groups.flatMap { $0.threads + [$0.revealedThread].compactMap { $0 } }
            XCTAssertEqual(displayed.filter { $0.thread.id == target.id }.count, scoped ? 0 : 1)
            XCTAssertEqual(navigation.selectedProject?.id, scoped ? "p000" : nil)
            if scoped { XCTAssertEqual(navigation.groups.map { $0.project.id }, ["p000"]) }
            else {
                let destination = try XCTUnwrap(navigation.groups.first { $0.project.id == "p001" })
                let moved = try XCTUnwrap(destination.thread(id: target.id)?.thread)
                XCTAssertEqual(moved.projectId, "p001"); XCTAssertEqual(moved.title, "Moved root")
                XCTAssertEqual(moved.status, "running")
            }
            XCTAssertEqual(navigation.revealRequest, request)
            XCTAssertEqual(navigation.selectedThreadID, target.id)
        }
    }

    @MainActor func testRefreshRemovesRetainedRootThatBecomesSubagent() async throws {
        for wholeCatalog in [false, true] {
            let (store, navigation) = try await fixture()
            let target = try await thread("t0", in: store)
            navigation.selectedThreadID = target.id
            await navigation.reveal(target)
            let request = navigation.revealRequest
            try await store.write(["threads": [["id": "t0", "projectId": "p000", "title": "Now a child", "provider": "codex", "parentId": "t179", "updatedAt": 0]]])
            if wholeCatalog { await navigation.refresh() }
            else { await navigation.load(try XCTUnwrap(navigation.groups.first)) }
            XCTAssertTrue(navigation.groups.allSatisfy { $0.thread(id: target.id) == nil }, "A retained snapshot must not reinsert a chat after it becomes a subagent")
            XCTAssertTrue(navigation.groups.allSatisfy { $0.revealedThread == nil })
            XCTAssertEqual(navigation.groups.count, 80)
            XCTAssertEqual(navigation.selectedThreadID, target.id, "Refreshing the root catalog must not navigate away from the open child")
            XCTAssertEqual(navigation.revealRequest, request)
        }
    }

    private enum RefreshChange { case sameThread, selection, scope }

    @MainActor func testPendingRefreshDoesNotOverwriteNewerRevealOrNavigation() async throws {
        for wholeCatalog in [false, true] {
            for change in [RefreshChange.sameThread, .selection, .scope] {
                let (store, navigation) = try await fixture()
                var target = try await thread("t0", in: store)
                var next = try await thread("t1", in: store)
                let newerScope = try XCTUnwrap(navigation.groups.first { $0.project.id == "p001" }?.project)
                navigation.selectedThreadID = target.id
                await navigation.reveal(target)
                let owner = try XCTUnwrap(navigation.groups.first)
                try await store.write(["threads": [["id": "t179", "projectId": "p000", "title": "Fresh paged row", "provider": "codex", "updatedAt": 179]]])
                let entered = DispatchSemaphore(value: 0), release = DispatchSemaphore(value: 0)
                let held = Task.detached { await store.holdForRaceTest(entered: entered, release: release) }
                defer { release.signal() }
                XCTAssertEqual(entered.wait(timeout: .now() + 2), .success)
                let refreshing = Task {
                    if wholeCatalog { await navigation.refresh() }
                    else { await navigation.load(owner) }
                }
                for _ in 0..<100 {
                    if wholeCatalog ? navigation.isLoading : owner.loading { break }
                    try await Task.sleep(for: .milliseconds(2))
                }
                XCTAssertTrue(wholeCatalog ? navigation.isLoading : owner.loading)
                var switching: Task<Void, Never>?
                switch change {
                case .sameThread:
                    target.title = "Newer activation of same root"
                    await navigation.reveal(target)
                case .selection:
                    next.title = "Newly selected root"
                    navigation.selectedThreadID = next.id
                    await navigation.reveal(next)
                case .scope:
                    switching = Task { await navigation.refresh(project: newerScope) }
                    for _ in 0..<100 {
                        if navigation.selectedProject?.id == newerScope.id { break }
                        try await Task.sleep(for: .milliseconds(2))
                    }
                    XCTAssertEqual(navigation.selectedProject?.id, newerScope.id)
                }
                let newestNode = navigation.groups.first { $0.project.id == "p000" }?.revealedThread
                let request = navigation.revealRequest
                release.signal(); await held.value; await refreshing.value
                if let switching { await switching.value }
                XCTAssertEqual(navigation.revealRequest, request, "Background publication cannot request another reveal")
                if change == .scope {
                    XCTAssertEqual(navigation.selectedProject?.id, "p001")
                    XCTAssertEqual(navigation.groups.map { $0.project.id }, ["p001"])
                    XCTAssertTrue(navigation.groups.allSatisfy { $0.revealedThread == nil })
                } else {
                    let group = try XCTUnwrap(navigation.groups.first { $0.project.id == "p000" })
                    let expected = change == .sameThread ? target : next
                    XCTAssertNotNil(newestNode)
                    XCTAssertTrue(group.revealedThread === newestNode, "A result captured before the newer reveal must not replace its node")
                    XCTAssertEqual(group.revealedThread?.thread.title, expected.title)
                    XCTAssertEqual(navigation.selectedThreadID, expected.id)
                    XCTAssertEqual(group.threads.first?.thread.title, "Fresh paged row", "The still-valid page refresh must publish alongside the newer reveal")
                    XCTAssertEqual(group.threads.count, 80)
                }
            }
        }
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
