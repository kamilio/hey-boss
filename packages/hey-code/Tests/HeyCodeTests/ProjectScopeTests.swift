import XCTest
@testable import HeyCode

final class ProjectScopeTests: XCTestCase {
    private func fixture(count: Int = 180) async throws -> (HistoryStore, [Project]) {
        let store = try await HistoryStore(path: ":memory:")
        try await store.write([
            "projects": (0..<count).map { ["id": "owner:p\($0)", "title": String(format: "Project %03d", $0)] },
            "threads": (0..<count).map { ["id": "t\($0)", "projectId": "owner:p\($0)", "title": "Conversation \($0)", "provider": "codex", "updatedAt": $0] as [String: Any] },
            "messages": (0..<count).map { ["threadId": "t\($0)", "id": "m", "kind": "assistant", "text": "Needle in the conversation body"] },
        ])
        let page: Page<Project> = try await store.call(["op": "projects", "limit": 200])
        XCTAssertEqual(page.items.count, count)
        return (store, page.items)
    }

    @MainActor func testSelectedUnionPagesProjectsAndFullTextSearchWithoutLosingScope() async throws {
        let (store, projects) = try await fixture()
        let scope = projects.enumerated().filter { $0.offset % 3 != 0 }.map(\.element)
        let ids = Set(scope.map(\.id)), navigation = NavigationModel(store: store)
        await navigation.refresh(projects: scope)
        XCTAssertEqual(navigation.selectedProjectIDs, ids); XCTAssertNil(navigation.selectedProject)
        XCTAssertEqual(navigation.groups.count, 80); XCTAssertTrue(navigation.hasMoreProjects)
        XCTAssertEqual(navigation.groups.filter(\.loaded).count, 6, "Scoped catalogs still load only the first six groups eagerly")
        let first = try XCTUnwrap(navigation.groups.first)
        await navigation.refresh(append: true)
        XCTAssertEqual(navigation.selectedProjectIDs, ids)
        XCTAssertEqual(Set(navigation.groups.map(\.project.id)), ids)
        XCTAssertEqual(navigation.groups.count, 120); XCTAssertFalse(navigation.hasMoreProjects)
        XCTAssertTrue(navigation.groups.first === first)

        navigation.search = "needle"; await navigation.searchThreads()
        XCTAssertEqual(navigation.searchResults.count, 80); XCTAssertTrue(navigation.hasMoreSearchResults)
        XCTAssertTrue(navigation.searchResults.allSatisfy { ids.contains($0.projectId) })
        await navigation.searchThreads(append: true)
        XCTAssertEqual(navigation.searchResults.count, 120); XCTAssertFalse(navigation.hasMoreSearchResults)
        XCTAssertEqual(Set(navigation.searchResults.map(\.projectId)), ids)
        XCTAssertTrue(navigation.searchResultsCurrent)
        XCTAssertEqual(navigation.selectedProjectIDs, ids)
    }

    @MainActor func testMembershipSwitchRejectsPendingCatalogSearchAndRevealResults() async throws {
        let (store, projects) = try await fixture()
        let navigation = NavigationModel(store: store)
        await navigation.refresh(projects: Array(projects.prefix(120)))
        navigation.search = "needle"; await navigation.searchThreads()
        navigation.selectedThreadID = "t119"
        let detail: ThreadDetail = try await store.call(["op": "thread", "id": "t119"])
        let thread = try XCTUnwrap(detail.thread), revealRequest = navigation.revealRequest
        let entered = DispatchSemaphore(value: 0), release = DispatchSemaphore(value: 0)
        let held = Task.detached { await store.holdForRaceTest(entered: entered, release: release) }
        defer { release.signal() }
        XCTAssertEqual(entered.wait(timeout: .now() + 2), .success)
        let catalog = Task { await navigation.refresh(append: true) }
        let search = Task { await navigation.searchThreads(append: true) }
        var revealing = false
        let reveal = Task { revealing = true; await navigation.reveal(thread) }
        for _ in 0..<100 where !navigation.isLoading || !navigation.searching || !revealing { try await Task.sleep(for: .milliseconds(2)) }
        XCTAssertTrue(navigation.isLoading && navigation.searching && revealing)
        let scope = Array(projects.suffix(2)), ids = Set(scope.map(\.id))
        let switching = Task { await navigation.refresh(projects: scope) }
        for _ in 0..<100 where navigation.selectedProjectIDs != ids { try await Task.sleep(for: .milliseconds(2)) }
        XCTAssertEqual(navigation.selectedProjectIDs, ids)
        XCTAssertTrue(navigation.groups.isEmpty); XCTAssertTrue(navigation.searchResults.isEmpty)
        release.signal(); await held.value
        await catalog.value; await search.value; await reveal.value; await switching.value
        XCTAssertEqual(Set(navigation.groups.map(\.project.id)), ids)
        XCTAssertEqual(Set(navigation.searchResults.map(\.projectId)), ids)
        XCTAssertTrue(navigation.searchResultsCurrent)
        XCTAssertEqual(navigation.revealRequest, revealRequest)
        XCTAssertFalse(navigation.isLoading || navigation.searching)
        XCTAssertNil(navigation.error); XCTAssertNil(navigation.searchError)
    }

    @MainActor func testMetadataRefreshDeduplicatesScopeAndMatchesCatalogOrdering() async throws {
        let (store, projects) = try await fixture(count: 6)
        let navigation = NavigationModel(store: store)
        await navigation.refresh(projects: Array(projects.reversed()))
        let context = navigation.navigationContext, ids = navigation.selectedProjectIDs
        let titles = ["éclair", "Éclair", "apple", "Apple", "Zebra", "ábaco"]
        try await store.write(["projects": projects.enumerated().map { ["id": $0.element.id, "title": titles[$0.offset], "iconPath": "icon-\($0.offset).png"] }])
        await navigation.refresh(projects: Array(projects.reversed()) + [projects[0]])
        XCTAssertEqual(navigation.navigationContext, context, "Reordering, duplicate IDs and metadata updates preserve navigation intent")
        XCTAssertEqual(navigation.selectedProjectIDs, ids)
        XCTAssertEqual(navigation.selectedProjects.count, 6); XCTAssertNil(navigation.selectedProject)
        XCTAssertEqual(navigation.selectedProjects.map(\.id), navigation.groups.map(\.project.id), "Selected labels use the same ASCII-NOCASE/title then binary-ID order as the catalog")
        XCTAssertEqual(navigation.selectedProjects.map(\.title), ["apple", "Apple", "Zebra", "Éclair", "ábaco", "éclair"])
        XCTAssertTrue(navigation.selectedProjects.allSatisfy { $0.iconPath != nil })

        await navigation.refresh(project: projects[0])
        XCTAssertEqual(navigation.selectedProject?.title, "éclair")
        XCTAssertEqual(navigation.selectedProjectIDs, [projects[0].id])
        await navigation.refresh(project: nil)
        XCTAssertTrue(navigation.selectedProjectIDs.isEmpty); XCTAssertTrue(navigation.selectedProjects.isEmpty)
        XCTAssertEqual(navigation.groups.count, 6)
    }

    @MainActor func testRevealIncludesOnlySelectedProjectsEvenBeyondTheLoadedPage() async throws {
        let (store, projects) = try await fixture()
        let navigation = NavigationModel(store: store)
        await navigation.refresh(projects: Array(projects.prefix(120)))
        let included: ThreadDetail = try await store.call(["op": "thread", "id": "t119"])
        let excluded: ThreadDetail = try await store.call(["op": "thread", "id": "t179"])
        navigation.selectedThreadID = "t119"; await navigation.reveal(try XCTUnwrap(included.thread))
        XCTAssertEqual(navigation.groups.count, 81)
        XCTAssertEqual(navigation.groups.last?.revealedThread?.thread.id, "t119")
        let revealRequest = navigation.revealRequest
        await navigation.refresh(projects: Array(projects.suffix(2)))
        XCTAssertEqual(navigation.groups.count, 2)
        XCTAssertTrue(navigation.groups.allSatisfy { $0.thread(id: "t119") == nil })
        try await store.write(["threads": [["id": "t119", "projectId": "owner:p119", "title": "Updated while filtered out", "provider": "codex", "updatedAt": 119]]])
        await navigation.refresh(projects: Array(projects.prefix(120)))
        XCTAssertEqual(navigation.groups.count, 81)
        XCTAssertEqual(navigation.groups.last?.revealedThread?.thread.title, "Updated while filtered out")
        XCTAssertEqual(navigation.revealRequest, revealRequest, "Returning to a scope restores the retained root without another activation scroll")
        navigation.selectedThreadID = "t179"; await navigation.reveal(try XCTUnwrap(excluded.thread))
        XCTAssertEqual(navigation.groups.count, 80)
        XCTAssertEqual(navigation.revealRequest, revealRequest)
        XCTAssertTrue(navigation.groups.allSatisfy { navigation.selectedProjectIDs.contains($0.project.id) })
        await navigation.refresh(projects: Array(projects.suffix(2)))
        await navigation.reveal(try XCTUnwrap(excluded.thread))
        XCTAssertEqual(navigation.groups.count, 2)
        XCTAssertEqual(navigation.revealRequest, revealRequest + 1)
    }

    @MainActor func testCreationPreservesUnionAndRejectsOnlyChangedMembership() async throws {
        let (store, projects) = try await fixture(count: 3)
        let navigation = NavigationModel(store: store), scope = Array(projects.suffix(2))
        await navigation.refresh(projects: scope)
        navigation.selectedThreadID = "t0"; navigation.search = "needle"; await navigation.searchThreads()
        var targets: [String] = []
        let created = await navigation.createThread { project in
            targets.append(project)
            try await store.write(["threads": [["id": "new", "projectId": project, "title": "New", "provider": "codex"]]])
            return "new"
        }
        XCTAssertEqual(created, "new"); XCTAssertEqual(targets, [projects[0].id], "The current conversation still determines the implicit target")
        XCTAssertEqual(navigation.selectedProjectIDs, Set(scope.map(\.id)))
        XCTAssertEqual(Set(navigation.groups.map(\.project.id)), Set(scope.map(\.id)))
        XCTAssertEqual(navigation.search, "")

        var finish: CheckedContinuation<String, Error>?
        let create: (String) async throws -> String = { _ in try await withCheckedThrowingContinuation { finish = $0 } }
        let pending = Task { await navigation.createThread(projectID: projects[0].id, using: create) }
        for _ in 0..<100 where finish == nil { try await Task.sleep(for: .milliseconds(2)) }
        let continuation = try XCTUnwrap(finish)
        let context = navigation.navigationContext
        try await store.write(["projects": [["id": projects[1].id, "title": "Renamed"]], "threads": [["id": "metadata-kept", "projectId": projects[0].id, "title": "Created", "provider": "codex"]]])
        await navigation.refresh(projects: Array(scope.reversed()) + [scope[0]])
        XCTAssertEqual(navigation.navigationContext, context)
        continuation.resume(returning: "metadata-kept")
        let kept = await pending.value
        XCTAssertEqual(kept, "metadata-kept")
        XCTAssertEqual(navigation.selectedProjectIDs, Set(scope.map(\.id)))
        XCTAssertEqual(navigation.selectedProjects.first { $0.id == projects[1].id }?.title, "Renamed")

        finish = nil
        let stale = Task { await navigation.createThread(projectID: projects[0].id, using: create) }
        for _ in 0..<100 where finish == nil { try await Task.sleep(for: .milliseconds(2)) }
        let staleContinuation = try XCTUnwrap(finish)
        let replacement = Array(projects.prefix(2))
        await navigation.refresh(projects: replacement)
        staleContinuation.resume(returning: "obsolete")
        let discarded = await stale.value
        XCTAssertNil(discarded)
        XCTAssertEqual(navigation.selectedThreadID, "metadata-kept")
        XCTAssertEqual(navigation.selectedProjectIDs, Set(replacement.map(\.id)))
        XCTAssertFalse(navigation.creatingThread); XCTAssertNil(navigation.error)
    }
}
