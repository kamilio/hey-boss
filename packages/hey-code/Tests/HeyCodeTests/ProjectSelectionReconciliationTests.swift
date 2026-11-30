import XCTest
import SQLite3
@testable import HeyCode

final class ProjectSelectionReconciliationTests: XCTestCase {
    private let legacyID = "remote:project:[\"server\",\"/work/repo\"]"
    private let configuredID = "checkout:server-repo"
    private let otherID = "checkout:other"

    private func fixture() async throws -> (HistoryStore, URL, [String: Project]) {
        let package = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let directory = package.appendingPathComponent(".build/project-reconciliation-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        addTeardownBlock { try FileManager.default.removeItem(at: directory) }
        let path = directory.appendingPathComponent("history.sqlite")
        let store = try await HistoryStore(path: path.path)
        try await store.write([
            "projects": [
                ["id": legacyID, "title": "Repo history", "path": "/work/repo", "environment": "Server"],
                ["id": configuredID, "title": "Configured repo", "path": "/work/repo", "environment": "Server"],
                ["id": otherID, "title": "Other", "path": "/work/other", "environment": "Local"],
            ],
            "threads": [
                ["id": "old-0", "projectId": legacyID, "title": "Needle zero", "provider": "codex", "updatedAt": 2],
                ["id": "old-1", "projectId": legacyID, "title": "Needle one", "provider": "claude", "updatedAt": 1],
            ],
        ])
        let projects: Page<Project> = try await store.call(["op": "projects"])
        return (store, path, Dictionary(uniqueKeysWithValues: projects.items.map { ($0.id, $0) }))
    }
    private func sql(_ statement: String, at path: URL) throws {
        var database: OpaquePointer?
        guard sqlite3_open(path.path, &database) == SQLITE_OK else { throw CodeError(message: "Cannot open fixture") }
        defer { sqlite3_close(database) }
        guard sqlite3_exec(database, statement, nil, nil, nil) == SQLITE_OK else {
            throw CodeError(message: String(cString: sqlite3_errmsg(database)))
        }
    }
    private func move(_ thread: String? = nil, at path: URL) throws {
        // Importer tests validate ownership proof; these fixtures isolate navigation after a verified move.
        let predicate = thread.map { "id='\($0)'" } ?? "project_id='\(legacyID)'"
        try sql("UPDATE threads SET origin_project_id=project_id,project_id='\(configuredID)' WHERE \(predicate)", at: path)
    }
    private func storedIDs(at path: URL) throws -> Set<String> {
        var database: OpaquePointer?, statement: OpaquePointer?
        guard sqlite3_open(path.path, &database) == SQLITE_OK else { throw CodeError(message: "Cannot open fixture") }
        defer { sqlite3_finalize(statement); sqlite3_close(database) }
        guard sqlite3_prepare_v2(database, "SELECT project_id FROM project_selection", -1, &statement, nil) == SQLITE_OK else {
            throw CodeError(message: "Cannot read fixture selection")
        }
        var ids = Set<String>()
        while sqlite3_step(statement) == SQLITE_ROW { ids.insert(String(cString: sqlite3_column_text(statement, 0))) }
        return ids
    }
    private func forbidSelectionWrites(at path: URL) throws {
        try sql("CREATE TRIGGER fail_selection_insert BEFORE INSERT ON project_selection BEGIN SELECT RAISE(ABORT,'Unexpected selection write'); END", at: path)
        try sql("CREATE TRIGGER fail_selection_delete BEFORE DELETE ON project_selection BEGIN SELECT RAISE(ABORT,'Unexpected selection write'); END", at: path)
    }

    @MainActor func testPartialMigrationKeepsBothScopesThenRemovesEmptyOriginAndRefreshesSearchAndReveal() async throws {
        let (store, path, projects) = try await fixture(), navigation = NavigationModel(store: store)
        try await store.write(["threads": (0..<100).map {
            ["id": "recent-\($0)", "projectId": configuredID, "title": "Recent conversation \($0)", "provider": "codex", "updatedAt": 100 + $0] as [String: Any]
        }])
        await navigation.refresh(project: try XCTUnwrap(projects[legacyID]))
        try await navigation.flushProjectSelection()
        navigation.selectedThreadID = "old-0"
        let detail: ThreadDetail = try await store.call(["op": "thread", "id": "old-0"])
        await navigation.reveal(try XCTUnwrap(detail.thread))
        let revealRequest = navigation.revealRequest
        navigation.search = "needle"; await navigation.searchThreads()
        XCTAssertEqual(navigation.searchResults.count, 2)

        try move("old-0", at: path)
        await navigation.refresh(projects: navigation.selectedProjects)
        try await navigation.flushProjectSelection()
        XCTAssertEqual(navigation.selectedProjectIDs, [legacyID, configuredID])
        XCTAssertEqual(Set(navigation.groups.map(\.project.id)), [legacyID, configuredID])
        let migratedGroup = try XCTUnwrap(navigation.groups.first { $0.project.id == configuredID })
        XCTAssertFalse(migratedGroup.threads.contains { $0.thread.id == "old-0" }, "The selected older thread lies beyond the loaded page")
        XCTAssertEqual(migratedGroup.revealedThread?.thread.id, "old-0")
        XCTAssertEqual(migratedGroup.revealedThread?.thread.projectId, configuredID, "The retained reveal moves to the configured project")
        XCTAssertEqual(Set(navigation.searchResults.map(\.projectId)), [legacyID, configuredID])
        XCTAssertTrue(navigation.searchResultsCurrent)
        XCTAssertEqual(navigation.selectedThreadID, "old-0"); XCTAssertEqual(navigation.revealRequest, revealRequest)
        XCTAssertEqual(try storedIDs(at: path), [legacyID, configuredID])

        try move("old-1", at: path)
        await navigation.refresh(projects: navigation.selectedProjects)
        try await navigation.flushProjectSelection()
        XCTAssertEqual(navigation.selectedProjectIDs, [configuredID])
        XCTAssertEqual(navigation.groups.map(\.project.id), [configuredID])
        XCTAssertEqual(navigation.groups.first?.revealedThread?.thread.id, "old-0")
        XCTAssertEqual(navigation.groups.first?.revealedThread?.thread.projectId, configuredID)
        XCTAssertEqual(navigation.searchResults.count, 2)
        XCTAssertTrue(navigation.searchResults.allSatisfy { $0.projectId == configuredID })
        XCTAssertEqual(navigation.selectedThreadID, "old-0"); XCTAssertEqual(navigation.revealRequest, revealRequest)
        XCTAssertEqual(try storedIDs(at: path), [configuredID])
    }

    @MainActor func testDirectLegacySelectionAndRestartResolveConfiguredProject() async throws {
        let (store, path, projects) = try await fixture()
        try move(at: path)
        let navigation = NavigationModel(store: store)
        await navigation.refresh(project: try XCTUnwrap(projects[legacyID]))
        try await navigation.flushProjectSelection()
        XCTAssertEqual(navigation.selectedProjectIDs, [configuredID])
        XCTAssertEqual(navigation.selectedProject?.title, "Configured repo")
        XCTAssertEqual(navigation.groups.first?.threads.count, 2)
        XCTAssertEqual(try storedIDs(at: path), [configuredID])
        let reopened = try await HistoryStore(path: path.path), restored = NavigationModel(store: reopened)
        await restored.restoreProjectSelection()
        XCTAssertEqual(restored.selectedProjectIDs, [configuredID])
        XCTAssertEqual(restored.groups.first?.threads.count, 2)
    }

    @MainActor func testRestoringLegacyDiskSelectionNormalizesWithoutRewritingPreferences() async throws {
        let (store, path, _) = try await fixture()
        try await store.write(["projectSelection": [legacyID]])
        try move(at: path)
        try forbidSelectionWrites(at: path)
        let navigation = NavigationModel(store: store)
        await navigation.restoreProjectSelection()
        try await navigation.flushProjectSelection()
        XCTAssertEqual(navigation.selectedProjectIDs, [configuredID])
        XCTAssertEqual(navigation.groups.first?.threads.count, 2)
        XCTAssertNil(navigation.projectSelectionSaveError)
        XCTAssertEqual(try storedIDs(at: path), [legacyID], "Canonical restore reads do not rewrite disk preferences")
    }

    @MainActor func testSupersedingAToBToARefreshStillResolvesWithoutAnotherHistoryNotification() async throws {
        let (store, path, projects) = try await fixture(), navigation = NavigationModel(store: store)
        let legacy = try XCTUnwrap(projects[legacyID]), other = try XCTUnwrap(projects[otherID])
        await navigation.refresh(project: legacy); try await navigation.flushProjectSelection()
        try move(at: path)
        let entered = DispatchSemaphore(value: 0), release = DispatchSemaphore(value: 0)
        let held = Task.detached { await store.holdForRaceTest(entered: entered, release: release) }
        defer { release.signal() }
        XCTAssertEqual(entered.wait(timeout: .now() + 2), .success)
        let first = Task { await navigation.refresh(projects: navigation.selectedProjects) }
        for _ in 0..<100 where !navigation.isLoading { try await Task.sleep(for: .milliseconds(2)) }
        XCTAssertTrue(navigation.isLoading)
        let b = Task { await navigation.refresh(project: other) }
        for _ in 0..<100 where navigation.selectedProjectIDs != [otherID] { try await Task.sleep(for: .milliseconds(2)) }
        XCTAssertEqual(navigation.selectedProjectIDs, [otherID])
        let a = Task { await navigation.refresh(project: legacy) }
        for _ in 0..<100 where navigation.selectedProjectIDs != [legacyID] { try await Task.sleep(for: .milliseconds(2)) }
        XCTAssertEqual(navigation.selectedProjectIDs, [legacyID], "The latest choice is published while the resolver is pending")
        release.signal(); await held.value; await first.value; await b.value; await a.value
        try await navigation.flushProjectSelection()
        XCTAssertEqual(navigation.selectedProjectIDs, [configuredID])
        XCTAssertEqual(navigation.groups.map(\.project.id), [configuredID])
        XCTAssertEqual(try storedIDs(at: path), [configuredID])
        XCTAssertNil(navigation.error); XCTAssertNil(navigation.projectSelectionSaveError)
    }

    @MainActor func testExplicitAllSupersedesPendingResolutionAndStaysAllAfterMigration() async throws {
        let (store, path, projects) = try await fixture(), navigation = NavigationModel(store: store)
        await navigation.refresh(project: try XCTUnwrap(projects[legacyID])); try await navigation.flushProjectSelection()
        try move(at: path)
        let entered = DispatchSemaphore(value: 0), release = DispatchSemaphore(value: 0)
        let held = Task.detached { await store.holdForRaceTest(entered: entered, release: release) }
        defer { release.signal() }
        XCTAssertEqual(entered.wait(timeout: .now() + 2), .success)
        let resolving = Task { await navigation.refresh(projects: navigation.selectedProjects) }
        for _ in 0..<100 where !navigation.isLoading { try await Task.sleep(for: .milliseconds(2)) }
        XCTAssertTrue(navigation.isLoading)
        let all = Task { await navigation.refresh() }
        for _ in 0..<100 where !navigation.selectedProjectIDs.isEmpty { try await Task.sleep(for: .milliseconds(2)) }
        XCTAssertTrue(navigation.selectedProjectIDs.isEmpty)
        release.signal(); await held.value; await resolving.value; await all.value
        try await navigation.flushProjectSelection()
        XCTAssertTrue(try storedIDs(at: path).isEmpty)
        try forbidSelectionWrites(at: path)
        await navigation.refresh(projects: navigation.selectedProjects)
        try await navigation.flushProjectSelection()
        XCTAssertTrue(navigation.selectedProjectIDs.isEmpty)
        XCTAssertEqual(Set(navigation.groups.map(\.project.id)), [configuredID, otherID])
        XCTAssertNil(navigation.projectSelectionSaveError)
    }

    @MainActor func testPendingLegacySaveConvergesAfterOwnershipChangesAndShutdownFlush() async throws {
        let (store, path, projects) = try await fixture(), navigation = NavigationModel(store: store)
        let entered = DispatchSemaphore(value: 0), release = DispatchSemaphore(value: 0)
        let held = Task.detached { await store.holdForRaceTest(entered: entered, release: release) }
        defer { release.signal() }
        XCTAssertEqual(entered.wait(timeout: .now() + 2), .success)
        let legacy = try XCTUnwrap(projects[legacyID])
        let selecting = Task { await navigation.refresh(project: legacy) }
        for _ in 0..<100 where navigation.selectedProjectIDs != [legacyID] { try await Task.sleep(for: .milliseconds(2)) }
        XCTAssertEqual(navigation.selectedProjectIDs, [legacyID])
        try await Task.sleep(for: .milliseconds(10))
        try move(at: path)
        let refresh = Task { await navigation.refresh(projects: navigation.selectedProjects) }
        try await Task.sleep(for: .milliseconds(10))
        release.signal(); await held.value; await selecting.value; await refresh.value
        try await navigation.flushProjectSelection()
        XCTAssertEqual(navigation.selectedProjectIDs, [configuredID])
        XCTAssertEqual(try storedIDs(at: path), [configuredID], "An old queued write cannot resurrect the legacy selection")
        let reopened = try await HistoryStore(path: path.path), restored = NavigationModel(store: reopened)
        await restored.restoreProjectSelection()
        XCTAssertEqual(restored.selectedProjectIDs, [configuredID])
        XCTAssertNil(navigation.projectSelectionSaveError)
    }

    @MainActor func testUnchangedCanonicalScopeRefreshesMetadataAndRevisionWithoutWrites() async throws {
        let (store, path, projects) = try await fixture(), navigation = NavigationModel(store: store)
        try move(at: path)
        await navigation.refresh(project: try XCTUnwrap(projects[configuredID])); try await navigation.flushProjectSelection()
        let revision = navigation.catalogRevision, context = navigation.navigationContext
        try forbidSelectionWrites(at: path)
        try await store.write(["projects": [["id": configuredID, "title": "Renamed checkout", "path": "/work/repo", "environment": "Server"]]])
        await navigation.refresh(projects: navigation.selectedProjects)
        XCTAssertEqual(navigation.selectedProject?.title, "Renamed checkout")
        XCTAssertGreaterThan(navigation.catalogRevision, revision)
        XCTAssertEqual(navigation.navigationContext, context)
        await navigation.refresh(append: true)
        try await navigation.flushProjectSelection()
        XCTAssertNil(navigation.projectSelectionSaveError)
        XCTAssertEqual(try storedIDs(at: path), [configuredID])
    }

    @MainActor func testResolverFailureKeepsIntendedScopeAndOrdinaryRefreshRetries() async throws {
        let (store, path, projects) = try await fixture(), navigation = NavigationModel(store: store)
        await navigation.refresh(project: try XCTUnwrap(projects[legacyID])); try await navigation.flushProjectSelection()
        // Rename only the resolver's ownership column; ordinary project and thread reads remain valid.
        try sql("ALTER TABLE threads RENAME COLUMN origin_project_id TO unavailable_origin", at: path)
        await navigation.refresh(projects: navigation.selectedProjects)
        XCTAssertNotNil(navigation.error)
        XCTAssertEqual(navigation.selectedProjectIDs, [legacyID])
        XCTAssertFalse(navigation.isLoading)
        try sql("ALTER TABLE threads RENAME COLUMN unavailable_origin TO origin_project_id", at: path)
        try move(at: path)
        await navigation.refresh(projects: navigation.selectedProjects)
        try await navigation.flushProjectSelection()
        XCTAssertEqual(navigation.selectedProjectIDs, [configuredID])
        XCTAssertEqual(navigation.groups.first?.threads.count, 2)
        XCTAssertEqual(try storedIDs(at: path), [configuredID])
        XCTAssertNil(navigation.error); XCTAssertNil(navigation.projectSelectionSaveError)
    }
}
