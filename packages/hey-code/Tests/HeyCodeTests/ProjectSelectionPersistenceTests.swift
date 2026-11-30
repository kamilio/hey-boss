import XCTest
import SQLite3
@testable import HeyCode

final class ProjectSelectionPersistenceTests: XCTestCase {
    private struct Selection: Decodable { let items: [Project] }
    private func fixture() async throws -> (HistoryStore, URL) {
        let package = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let directory = package.appendingPathComponent(".build/project-selection-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        addTeardownBlock { try FileManager.default.removeItem(at: directory) }
        let path = directory.appendingPathComponent("history.sqlite")
        let store = try await HistoryStore(path: path.path)
        try await store.write(["projects": [
            ["id": "local:/work/repo", "title": "Repo", "path": "/work/repo", "environment": "Local"],
            ["id": "remote:project:[\"server\",\"/work/repo\"]", "title": "Repo", "path": "/work/repo", "environment": "Server"],
        ]])
        return (store, path)
    }
    private func projects(_ store: HistoryStore) async throws -> [Project] {
        let page: Page<Project> = try await store.call(["op": "projects", "limit": 200])
        return page.items
    }
    private func savedIDs(_ store: HistoryStore) async throws -> Set<String> {
        let selection: Selection = try await store.call(["op": "projectSelection"])
        return Set(selection.items.map(\.id))
    }
    private func sql(_ statement: String, at path: URL) throws {
        var database: OpaquePointer?
        guard sqlite3_open(path.path, &database) == SQLITE_OK else { throw CodeError(message: "Cannot open fixture") }
        defer { sqlite3_close(database) }
        guard sqlite3_exec(database, statement, nil, nil, nil) == SQLITE_OK else {
            throw CodeError(message: String(cString: sqlite3_errmsg(database)))
        }
    }
    private func forbidSelectionWrites(at path: URL) throws {
        try sql("CREATE TRIGGER fail_selection_insert BEFORE INSERT ON project_selection BEGIN SELECT RAISE(ABORT,'Unexpected selection write'); END", at: path)
        try sql("CREATE TRIGGER fail_selection_delete BEFORE DELETE ON project_selection BEGIN SELECT RAISE(ABORT,'Unexpected selection write'); END", at: path)
    }

    @MainActor func testOwnerQualifiedSelectionAndAllSurviveDatabaseReopen() async throws {
        let (store, path) = try await fixture(), scope = try await projects(store)
        let navigation = NavigationModel(store: store)
        await navigation.refresh(projects: scope + [scope[0]])
        try await navigation.flushProjectSelection()
        let reopened = try await HistoryStore(path: path.path), restored = NavigationModel(store: reopened)
        await restored.restoreProjectSelection()
        XCTAssertEqual(restored.selectedProjectIDs, Set(scope.map(\.id)))
        XCTAssertEqual(restored.selectedProjects.count, 2, "Identical paths and titles on different owners stay distinct")
        XCTAssertNil(restored.projectSelectionSaveError)
        await restored.refresh(project: nil)
        try await restored.flushProjectSelection()
        let finalStore = try await HistoryStore(path: path.path), all = NavigationModel(store: finalStore)
        await all.restoreProjectSelection()
        XCTAssertTrue(all.selectedProjects.isEmpty)
        XCTAssertEqual(all.groups.count, 2)
    }

    @MainActor func testMissingOwnerRemainsSelectedAndLaterDiscoveryUpdatesMetadataWithoutSaving() async throws {
        let (store, path) = try await fixture(), scope = try await projects(store)
        let missing = "checkout:offline-owner"
        try await store.write(["projectSelection": [scope[0].id, missing]])
        try forbidSelectionWrites(at: path)
        let navigation = NavigationModel(store: store)
        await navigation.restoreProjectSelection()
        XCTAssertEqual(navigation.selectedProjectIDs, [scope[0].id, missing])
        XCTAssertEqual(navigation.selectedProjects.first { $0.id == missing }?.title, missing)
        XCTAssertEqual(navigation.selectedProjects.first { $0.id == missing }?.path, "")
        try await store.write(["projects": [["id": missing, "title": "Recovered checkout", "path": "/work/repo", "environment": "Server"]]])
        await navigation.refresh(projects: navigation.selectedProjects)
        XCTAssertEqual(navigation.selectedProjects.first { $0.id == missing }?.title, "Recovered checkout")
        XCTAssertEqual(navigation.selectedProjectIDs, [scope[0].id, missing])
        try await navigation.flushProjectSelection()
        XCTAssertNil(navigation.projectSelectionSaveError)
    }

    @MainActor func testRestoreMetadataRefreshAndPagingDoNotRewriteSelection() async throws {
        let (store, path) = try await fixture()
        try await store.write(["projects": (0..<100).map { ["id": "owner:\($0)", "title": String(format: "Project %03d", $0)] }])
        let scope = try await projects(store)
        try await store.write(["projectSelection": scope.map(\.id)])
        try forbidSelectionWrites(at: path)
        let navigation = NavigationModel(store: store)
        await navigation.restoreProjectSelection()
        XCTAssertTrue(navigation.hasMoreProjects)
        await navigation.refresh(append: true)
        XCTAssertEqual(navigation.groups.count, scope.count)
        try await store.write(["projects": [["id": scope[0].id, "title": "Renamed"]]])
        await navigation.refresh(projects: Array(scope.reversed()) + [scope[0]])
        try await navigation.flushProjectSelection()
        XCTAssertEqual(navigation.selectedProjectIDs, Set(scope.map(\.id)))
        XCTAssertNil(navigation.projectSelectionSaveError)
    }

    @MainActor func testExplicitAllWinsOverPendingRestoreAndPersists() async throws {
        let (store, _) = try await fixture(), scope = try await projects(store)
        try await store.write(["projectSelection": scope.map(\.id)])
        let navigation = NavigationModel(store: store)
        let entered = DispatchSemaphore(value: 0), release = DispatchSemaphore(value: 0)
        let held = Task.detached { await store.holdForRaceTest(entered: entered, release: release) }
        defer { release.signal() }
        XCTAssertEqual(entered.wait(timeout: .now() + 2), .success)
        var started = false
        let restore = Task { started = true; await navigation.restoreProjectSelection() }
        for _ in 0..<100 where !started { try await Task.sleep(for: .milliseconds(2)) }
        XCTAssertTrue(started)
        let all = Task { await navigation.refresh(project: nil) }
        for _ in 0..<100 where !navigation.isLoading { try await Task.sleep(for: .milliseconds(2)) }
        XCTAssertTrue(navigation.isLoading)
        release.signal(); await held.value; await restore.value; await all.value
        try await navigation.flushProjectSelection()
        let saved = try await savedIDs(store)
        XCTAssertTrue(saved.isEmpty); XCTAssertTrue(navigation.selectedProjectIDs.isEmpty)
    }

    @MainActor func testCanceledRestoreDoesNotMakeAnUnchangedRefreshOverwriteDisk() async throws {
        let (store, path) = try await fixture(), scope = try await projects(store)
        try await store.write(["projectSelection": scope.map(\.id)])
        try forbidSelectionWrites(at: path)
        let navigation = NavigationModel(store: store)
        let entered = DispatchSemaphore(value: 0), release = DispatchSemaphore(value: 0)
        let held = Task.detached { await store.holdForRaceTest(entered: entered, release: release) }
        defer { release.signal() }
        XCTAssertEqual(entered.wait(timeout: .now() + 2), .success)
        var started = false
        let restore = Task { started = true; await navigation.restoreProjectSelection() }
        for _ in 0..<100 where !started { try await Task.sleep(for: .milliseconds(2)) }
        XCTAssertTrue(started)
        restore.cancel(); release.signal(); await held.value; await restore.value
        await navigation.refresh(projects: [])
        try await navigation.flushProjectSelection()
        let saved = try await savedIDs(store)
        XCTAssertEqual(saved, Set(scope.map(\.id)))
        XCTAssertNil(navigation.projectSelectionSaveError)
        await navigation.restoreProjectSelection()
        XCTAssertEqual(navigation.selectedProjectIDs, saved, "Cancellation also permits a later restore")
    }

    @MainActor func testFailedRestoreClearsPendingIntentAndCanRetry() async throws {
        let (store, path) = try await fixture(), scope = try await projects(store)
        try await store.write(["projectSelection": scope.map(\.id)])
        try sql("ALTER TABLE project_selection RENAME TO unavailable_selection", at: path)
        let navigation = NavigationModel(store: store)
        await navigation.restoreProjectSelection()
        XCTAssertTrue(navigation.error?.contains("Could not restore project selection") == true)
        XCTAssertEqual(navigation.groups.count, 2, "A selection read failure still loads the catalog")
        try sql("ALTER TABLE unavailable_selection RENAME TO project_selection", at: path)
        try forbidSelectionWrites(at: path)
        await navigation.refresh(projects: [])
        try await navigation.flushProjectSelection()
        let saved = try await savedIDs(store)
        XCTAssertEqual(saved, Set(scope.map(\.id)))
        XCTAssertNil(navigation.projectSelectionSaveError)
        await navigation.restoreProjectSelection()
        XCTAssertEqual(navigation.selectedProjectIDs, saved)
        XCTAssertNil(navigation.error)
    }

    @MainActor func testSelectionChangedDuringRestoreWins() async throws {
        let (store, _) = try await fixture(), scope = try await projects(store)
        try await store.write(["projectSelection": [scope[0].id]])
        let navigation = NavigationModel(store: store)
        let entered = DispatchSemaphore(value: 0), release = DispatchSemaphore(value: 0)
        let held = Task.detached { await store.holdForRaceTest(entered: entered, release: release) }
        defer { release.signal() }
        XCTAssertEqual(entered.wait(timeout: .now() + 2), .success)
        var started = false
        let restore = Task { started = true; await navigation.restoreProjectSelection() }
        for _ in 0..<100 where !started { try await Task.sleep(for: .milliseconds(2)) }
        XCTAssertTrue(started)
        let selection = Task { await navigation.refresh(project: scope[1]) }
        for _ in 0..<100 where navigation.selectedProjectIDs != [scope[1].id] { try await Task.sleep(for: .milliseconds(2)) }
        XCTAssertEqual(navigation.selectedProjectIDs, [scope[1].id])
        release.signal(); await held.value; await restore.value; await selection.value
        try await navigation.flushProjectSelection()
        let saved = try await savedIDs(store)
        XCTAssertEqual(saved, [scope[1].id]); XCTAssertEqual(navigation.selectedProjectIDs, saved)
    }

    @MainActor func testRapidAToBToASerializesWritesAndShutdownFlushWaits() async throws {
        let (store, _) = try await fixture(), scope = try await projects(store)
        let navigation = NavigationModel(store: store)
        await navigation.refresh(project: scope[0]); try await navigation.flushProjectSelection()
        let entered = DispatchSemaphore(value: 0), release = DispatchSemaphore(value: 0)
        let held = Task.detached { await store.holdForRaceTest(entered: entered, release: release) }
        defer { release.signal() }
        XCTAssertEqual(entered.wait(timeout: .now() + 2), .success)
        let b = Task { await navigation.refresh(project: scope[1]) }
        for _ in 0..<100 where navigation.selectedProjectIDs != [scope[1].id] { try await Task.sleep(for: .milliseconds(2)) }
        XCTAssertEqual(navigation.selectedProjectIDs, [scope[1].id])
        // Let the writer snapshot B while the store is held, then change the desired value back to A.
        try await Task.sleep(for: .milliseconds(10))
        let a = Task { await navigation.refresh(project: scope[0]) }
        for _ in 0..<100 where navigation.selectedProjectIDs != [scope[0].id] { try await Task.sleep(for: .milliseconds(2)) }
        XCTAssertEqual(navigation.selectedProjectIDs, [scope[0].id])
        var flushed = false
        let shutdown = Task { try await navigation.flushProjectSelection(); flushed = true }
        try await Task.sleep(for: .milliseconds(10))
        XCTAssertFalse(flushed, "Shutdown must wait for the pending store write")
        release.signal(); await held.value; await b.value; await a.value; try await shutdown.value
        let saved = try await savedIDs(store)
        XCTAssertEqual(saved, [scope[0].id]); XCTAssertTrue(flushed)
        XCTAssertNil(navigation.projectSelectionSaveError)
    }

    @MainActor func testFailedSaveRetainsSelectionRejectsRestoreAndFlushRetries() async throws {
        let (store, path) = try await fixture(), scope = try await projects(store)
        try await store.write(["projectSelection": [scope[0].id]])
        let navigation = NavigationModel(store: store)
        await navigation.restoreProjectSelection()
        try sql("CREATE TRIGGER fail_selection BEFORE INSERT ON project_selection BEGIN SELECT RAISE(ABORT,'Disk unavailable'); END", at: path)
        await navigation.refresh(project: scope[1])
        do { try await navigation.flushProjectSelection(); XCTFail("The write must fail") } catch {}
        XCTAssertTrue(navigation.projectSelectionSaveError?.contains("Disk unavailable") == true)
        let beforeRetry = try await savedIDs(store)
        XCTAssertEqual(beforeRetry, [scope[0].id], "Failed replacement must retain the entire previous selection")
        await navigation.restoreProjectSelection()
        XCTAssertEqual(navigation.selectedProjectIDs, [scope[1].id], "An unsaved user choice must not be replaced by old disk state")
        try sql("DROP TRIGGER fail_selection", at: path)
        try await navigation.flushProjectSelection()
        let saved = try await savedIDs(store)
        XCTAssertEqual(saved, [scope[1].id]); XCTAssertNil(navigation.projectSelectionSaveError)
    }
}
