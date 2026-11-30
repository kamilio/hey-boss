import XCTest
import SQLite3
@testable import HeyCode

final class HistoryTests: XCTestCase {
    @MainActor func testCancelledQueuedStoreRequestsDoNotReachRust() async throws {
        let store = try await HistoryStore(path: ":memory:")
        try await store.write(["projects": [["id": "p", "title": "Original"]]])
        let entered = DispatchSemaphore(value: 0), release = DispatchSemaphore(value: 0)
        let held = Task.detached { await store.holdForRaceTest(entered: entered, release: release) }
        defer { release.signal() }
        XCTAssertEqual(entered.wait(timeout: .now() + 2), .success)
        var started = 0
        let read = Task { () throws -> Page<Project> in
            started += 1
            return try await store.call(["op": "projects", "query": "Original"])
        }
        let write = Task {
            started += 1
            try await store.write(["projects": [["id": "p", "title": "Cancelled edit"]]])
        }
        for _ in 0..<100 { if started == 2 { break }; await Task.yield() }
        XCTAssertEqual(started, 2)
        read.cancel(); write.cancel(); release.signal(); await held.value
        do { _ = try await read.value; XCTFail("A cancelled queued search must not execute") }
        catch { XCTAssertTrue(error is CancellationError) }
        do { try await write.value; XCTFail("A cancelled queued write must not execute") }
        catch { XCTAssertTrue(error is CancellationError) }
        let current: Page<Project> = try await store.call(["op": "projects"])
        XCTAssertEqual(current.items.map(\.title), ["Original"], "Cancellation is checked before crossing into Rust, not after a mutation")
    }

    @MainActor func testCancelledNavigationReadsKeepResultsAndCanRetry() async throws {
        let store = try await seeded()
        try await store.write(["threads": [["id": "child", "projectId": "p", "parentId": "a", "title": "Worker", "provider": "claude"]]])
        let navigation = NavigationModel(store: store), palette = CommandPaletteModel(store: store, currentProjectID: nil)
        let children = SubagentListModel(store: store, parentID: "a"), conversation = ConversationModel(store: store)
        await navigation.refresh(); await palette.load(); await children.load(); await conversation.open("a")
        let transcript = conversation.items, recent = palette.threads.map(\.id)
        let entered = DispatchSemaphore(value: 0), release = DispatchSemaphore(value: 0)
        let held = Task.detached { await store.holdForRaceTest(entered: entered, release: release) }
        defer { release.signal() }
        XCTAssertEqual(entered.wait(timeout: .now() + 2), .success)
        navigation.search = "Worker"; palette.query = "Worker"; children.search = "Worker"
        let tasks = [Task { await navigation.searchThreads() }, Task { await palette.load() }, Task { await children.load() }, Task { await conversation.page(older: true) }]
        for _ in 0..<100 {
            if navigation.searching && palette.loading && children.loading && conversation.loading { break }
            await Task.yield()
        }
        XCTAssertTrue(navigation.searching && palette.loading && children.loading && conversation.loading)
        tasks.forEach { $0.cancel() }; release.signal(); await held.value
        for task in tasks { await task.value }
        XCTAssertFalse(navigation.searching || palette.loading || children.loading || conversation.loading)
        XCTAssertNil(navigation.searchError); XCTAssertNil(palette.error); XCTAssertNil(children.error); XCTAssertNil(conversation.error)
        XCTAssertFalse(navigation.searchResultsCurrent); XCTAssertFalse(palette.resultsCurrent); XCTAssertFalse(children.resultsCurrent)
        XCTAssertEqual(palette.threads.map(\.id), recent); XCTAssertEqual(children.items.map(\.id), ["child"])
        XCTAssertEqual(conversation.items, transcript)
        XCTAssertTrue(conversation.followsLatest, "Cancelling an older page must not detach a live conversation from its latest messages")
        try await store.write(["messages": [["threadId": "a", "id": "after-cancellation", "kind": "assistant", "text": "New live reply"]]])
        await conversation.refreshLatest()
        XCTAssertEqual(conversation.items.last?.id, "after-cancellation")
        await navigation.searchThreads(); await palette.load(); await children.load(); await conversation.page(older: true)
        XCTAssertEqual(navigation.searchResults.map(\.id), ["child"]); XCTAssertEqual(palette.threads.map(\.id), ["child"])
        XCTAssertTrue(navigation.searchResultsCurrent && palette.resultsCurrent && children.resultsCurrent)
        XCTAssertEqual(conversation.items.count, 160)
    }

    func testProjectIconMetadataDecodesThroughTheNativeStore() async throws {
        let store = try await HistoryStore(path: ":memory:")
        try await store.write(["projects": [["id": "p", "title": "Project", "iconPath": "assets/project icon.png"], ["id": "plain", "title": "Plain"]]])
        let page: Page<Project> = try await store.call(["op": "projects"])
        XCTAssertEqual(page.items.first { $0.id == "p" }?.iconPath, "assets/project icon.png")
        XCTAssertNil(page.items.first { $0.id == "plain" }?.iconPath)
        try await store.write(["projects": [["id": "p", "title": "Renamed"]]])
        struct Lookup: Decodable { let project: Project }
        let lookup: Lookup = try await store.call(["op": "project", "id": "p"])
        XCTAssertEqual(lookup.project.iconPath, "assets/project icon.png")
        try await store.write(["projects": [["id": "p", "title": "Renamed", "iconPath": NSNull()]]])
        let cleared: Lookup = try await store.call(["op": "project", "id": "p"])
        XCTAssertNil(cleared.project.iconPath)
    }

    @MainActor func testConversationBreadcrumbsRefreshProjectAndParentMetadata() async throws {
        let store = try await HistoryStore(path: ":memory:"), model = ConversationModel(store: store)
        try await store.write(["projects": [
            ["id": "p", "title": "Project", "path": "/work/native", "environment": "Mac", "iconPath": "icons/project.png"],
            ["id": "q", "title": "Moved project", "path": "/work/moved", "environment": "Remote"],
        ], "threads": [
            ["id": "parent", "projectId": "p", "title": "Parent title", "provider": "codex"],
            ["id": "child", "projectId": "p", "title": "Worker", "provider": "claude", "parentId": "parent"],
        ]])
        await model.open("parent")
        XCTAssertEqual(model.project?.id, "p"); XCTAssertEqual(model.project?.title, "Project")
        XCTAssertEqual(model.project?.path, "/work/native"); XCTAssertEqual(model.project?.environment, "Mac")
        XCTAssertEqual(model.project?.iconPath, "icons/project.png"); XCTAssertNil(model.parentTitle)
        await model.open("child")
        XCTAssertEqual(model.thread?.id, "child"); XCTAssertEqual(model.parentTitle, "Parent title")
        XCTAssertEqual(model.project?.id, "p")
        try await store.write(["projects": [["id": "p", "title": "Renamed project", "iconPath": "icons/new.png"]],
                               "threads": [["id": "parent", "projectId": "p", "title": "Renamed parent", "provider": "codex"]]])
        await model.refreshLatest()
        XCTAssertEqual(model.thread?.id, "child"); XCTAssertEqual(model.parentTitle, "Renamed parent")
        XCTAssertEqual(model.project?.title, "Renamed project"); XCTAssertEqual(model.project?.iconPath, "icons/new.png")
        try await store.write(["threads": [["id": "child", "projectId": "q", "title": "Moved worker", "provider": "claude"]]])
        await model.refreshLatest()
        XCTAssertEqual(model.thread?.projectId, "q"); XCTAssertEqual(model.thread?.title, "Moved worker")
        XCTAssertEqual(model.project?.id, "q"); XCTAssertEqual(model.project?.title, "Moved project")
        XCTAssertEqual(model.project?.path, "/work/moved"); XCTAssertEqual(model.project?.environment, "Remote")
        XCTAssertNil(model.project?.iconPath); XCTAssertEqual(model.parentTitle, "Renamed parent")
        try await store.write(["threads": [["id": "child", "projectId": "q", "title": "Worker", "provider": "claude", "parentId": "missing"]]])
        await model.refreshLatest()
        XCTAssertEqual(model.thread?.id, "child"); XCTAssertEqual(model.thread?.parentId, "missing")
        XCTAssertEqual(model.project?.id, "q"); XCTAssertNil(model.parentTitle)
        await model.open("parent")
        XCTAssertEqual(model.project?.id, "p"); XCTAssertNil(model.parentTitle); XCTAssertNil(model.error)
    }

    @MainActor func testDraftsRecoverAcrossStoreReopenWithoutChangingHistory() async throws {
        let directory = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent(".build/draft-recovery-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let path = directory.appendingPathComponent("history.db").path
        let store = try await HistoryStore(path: path), model = ConversationModel(store: store)
        try await store.write(["projects": [["id": "p", "title": "Project"]], "threads": [["id": "a", "projectId": "p", "title": "First", "provider": "codex", "updatedAt": 7], ["id": "b", "projectId": "p", "title": "Second", "provider": "claude"]]])
        await model.open("a")
        for i in 0..<100 { model.draft = "Unfinished λ reply\nRevision \(i)" }
        await model.open("b"); model.draft = "Other draft"
        let revision = model.revision
        try await model.flushDrafts()
        XCTAssertEqual(model.revision, revision); XCTAssertNil(model.draftSaveError)
        let reopened = try await HistoryStore(path: path), recovered = ConversationModel(store: reopened)
        await recovered.open("a"); XCTAssertEqual(recovered.draft, "Unfinished λ reply\nRevision 99")
        XCTAssertEqual(recovered.thread?.updatedAt, 7); XCTAssertTrue(recovered.items.isEmpty)
        await recovered.open("b"); XCTAssertEqual(recovered.draft, "Other draft")
        recovered.draft = ""; try await recovered.flushDrafts()
        let again = ConversationModel(store: reopened)
        await again.open("b"); XCTAssertEqual(again.draft, "")
        await again.open("a"); XCTAssertEqual(again.draft, "Unfinished λ reply\nRevision 99")
    }

    @MainActor func testSendCompletionDoesNotClearANewerIdenticalDraft() async throws {
        let store = try await seeded(), model = ConversationModel(store: store)
        await model.open("a"); model.draft = "Repeat this"
        var finish: CheckedContinuation<Void, Never>?
        model.actions.send = { _, _, _ in await withCheckedContinuation { finish = $0 } }
        let sending = Task { await model.send() }
        for _ in 0..<100 { if finish != nil { break }; try await Task.sleep(for: .milliseconds(2)) }
        let continuation = try XCTUnwrap(finish)
        model.draft = ""; model.draft = "Repeat this"
        await model.open("b"); model.draft = "Other draft"
        continuation.resume(); await sending.value; try await model.flushDrafts()
        let recovered = ConversationModel(store: store)
        await recovered.open("a"); XCTAssertEqual(recovered.draft, "Repeat this")
        await recovered.open("b"); XCTAssertEqual(recovered.draft, "Other draft")
        await model.open("a"); model.actions.send = { _, _, _ in }
        await model.send(); try await model.flushDrafts()
        await recovered.open("b"); await recovered.open("a"); XCTAssertEqual(recovered.draft, "")
        model.draft = "Retry this"
        model.actions.send = { _, _, _ in throw CodeError(message: "Disconnected") }
        await model.send(); try await model.flushDrafts()
        await recovered.open("b"); await recovered.open("a"); XCTAssertEqual(recovered.draft, "Retry this")
    }

    @MainActor func testSendCompletionPreservesCanonicallyEquivalentDraftEdit() async throws {
        let store = try await seeded(), model = ConversationModel(store: store)
        let original = "caf\u{e9}", replacement = "cafe\u{301}"
        await model.open("a"); model.draft = original
        var finish: CheckedContinuation<Void, Never>?
        model.actions.send = { _, text, _ in
            XCTAssertEqual(Array(text.utf8), Array(original.utf8))
            await withCheckedContinuation { finish = $0 }
        }
        let sending = Task { await model.send() }
        for _ in 0..<100 { if finish != nil { break }; try await Task.sleep(for: .milliseconds(2)) }
        let continuation = try XCTUnwrap(finish)
        model.draft = replacement
        continuation.resume(); await sending.value; try await model.flushDrafts()
        XCTAssertEqual(Array(model.draft.utf8), Array(replacement.utf8))
        let restored = ConversationModel(store: store)
        await restored.open("a")
        XCTAssertEqual(Array(restored.draft.utf8), Array(replacement.utf8), "A visually identical newer edit is still an unsent draft")
    }

    @MainActor func testSendFlushesDraftWithoutWaitingForAutosave() async throws {
        let store = try await seeded(), model = ConversationModel(store: store)
        await model.open("a")
        var latencies: [Duration] = []
        var started = ContinuousClock.now
        model.actions.send = { id, text, _ in
            latencies.append(started.duration(to: .now))
            let saved: DraftText = try await store.call(["op": "draft", "threadId": id])
            XCTAssertEqual(saved.text, text, "Delivery must still wait for durable draft storage")
        }
        model.actions.acknowledgeSend = { _, _, _ in }
        for index in 0..<5 {
            model.draft = "Send immediately \(index)"
            started = .now
            await model.send()
            XCTAssertNil(model.error)
            XCTAssertEqual(model.draft, "")
        }
        try await model.flushDrafts()
        XCTAssertEqual(latencies.count, 5)
        let median = try XCTUnwrap(latencies.sorted().dropFirst(2).first)
        print("NATIVE_SEND_DRAFT_FLUSH median=\(median)")
        XCTAssertLessThan(median, .milliseconds(200), "Send must bypass the 250 ms autosave delay")
    }

    @MainActor func testContendedDraftWriteKeepsInputResponsiveAndSavesNewestEdit() async throws {
        let directory = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent(".build/draft-contention-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let path = directory.appendingPathComponent("history.db").path
        let store = try await HistoryStore(path: path), model = ConversationModel(store: store)
        try await store.write(["projects": [["id": "p", "title": "Project"]], "threads": [["id": "a", "projectId": "p", "title": "First", "provider": "codex"]]])
        await model.open("a")
        var blocker: OpaquePointer?
        XCTAssertEqual(sqlite3_open(path, &blocker), SQLITE_OK)
        defer { sqlite3_close(blocker) }
        XCTAssertEqual(sqlite3_exec(blocker, "BEGIN IMMEDIATE", nil, nil, nil), SQLITE_OK)
        model.draft = "Before the write"
        let start = ContinuousClock.now
        try await Task.sleep(for: .milliseconds(350))
        model.draft = "Typed during the write"
        XCTAssertLessThan(start.duration(to: .now), .seconds(1), "Saving must not block input on the UI executor")
        XCTAssertEqual(sqlite3_exec(blocker, "ROLLBACK", nil, nil, nil), SQLITE_OK)
        try await model.flushDrafts()
        let saved: DraftText = try await store.call(["op": "draft", "threadId": "a"])
        XCTAssertEqual(saved.text, "Typed during the write")
        XCTAssertEqual(model.draft, saved.text); XCTAssertNil(model.draftSaveError)
        XCTAssertEqual(sqlite3_exec(blocker, "CREATE TRIGGER fail_draft BEFORE UPDATE ON drafts BEGIN SELECT RAISE(ABORT,'Disk unavailable'); END", nil, nil, nil), SQLITE_OK)
        model.draft = "Keep after failure"
        do { try await model.flushDrafts(); XCTFail("The write must fail") } catch {}
        XCTAssertEqual(model.draft, "Keep after failure"); XCTAssertNotNil(model.draftSaveError)
        XCTAssertEqual(sqlite3_exec(blocker, "DROP TRIGGER fail_draft", nil, nil, nil), SQLITE_OK)
        try await model.flushDrafts()
        let retry: DraftText = try await store.call(["op": "draft", "threadId": "a"])
        XCTAssertEqual(retry.text, "Keep after failure"); XCTAssertNil(model.draftSaveError)
    }

    @MainActor func testModelChangesPreserveDraftHistoryAndFailedSelections() async throws {
        let store = try await seeded(), model = ConversationModel(store: store)
        try await store.write(["threads": [["id": "a", "projectId": "p", "title": "First", "provider": "codex", "model": "first", "effort": "high"]]])
        model.models = [ChatModel(id: "first", provider: "codex", title: "First model", efforts: ["high"]), ChatModel(id: "second", provider: "codex", title: "Second model", efforts: ["low"]), ChatModel(id: "claude", provider: "claude", title: "Claude model", efforts: [])]
        await model.open("a"); model.draft = "Keep my draft"
        let revision = model.revision, items = model.items
        var calls = 0
        model.actions.configureModel = { _, _, _ in calls += 1; throw CodeError(message: "Model unavailable") }
        await model.configureModel(id: "claude", effort: nil)
        await model.configureModel(id: "second", effort: "high")
        XCTAssertEqual(calls, 0, "Only this provider's supported choices may reach the host")
        await model.configureModel(id: "second", effort: "low")
        XCTAssertEqual(model.thread?.model, "first"); XCTAssertEqual(model.thread?.effort, "high")
        XCTAssertEqual(model.error, "Model unavailable"); XCTAssertEqual(model.draft, "Keep my draft")
        model.actions.configureModel = { id, choice, effort in
            try await store.write(["threads": [["id": id, "projectId": "p", "title": "First", "provider": "codex", "model": choice, "effort": effort as Any? ?? NSNull()]]])
        }
        await model.configureModel(id: "second", effort: nil)
        XCTAssertEqual(model.thread?.model, "second"); XCTAssertNil(model.thread?.effort); XCTAssertNil(model.error)
        XCTAssertTrue(model.active); XCTAssertEqual(model.thread?.updatedAt, 2)
        XCTAssertEqual(model.revision, revision); XCTAssertEqual(model.items, items, "Changing settings must not reload transcript text")
        XCTAssertEqual(model.draft, "Keep my draft")
        await model.open("b"); XCTAssertEqual(model.availableModels.map(\.id), ["claude"])
        await model.open("a"); XCTAssertEqual(model.thread?.model, "second"); XCTAssertNil(model.thread?.effort)
    }

    @MainActor func testPendingModelChangeBlocksSendAndDoesNotFollowNavigation() async throws {
        let store = try await seeded(), model = ConversationModel(store: store)
        model.models = [ChatModel(id: "next", provider: "codex", title: "Next model", efforts: [])]
        await model.open("a"); model.draft = "Wait for the model change"
        var finish: CheckedContinuation<Void, Never>?, configured = 0, sent = 0
        model.actions.send = { _, _, _ in sent += 1 }
        model.actions.configureModel = { id, choice, _ in
            configured += 1
            await withCheckedContinuation { finish = $0 }
            try await store.write(["threads": [["id": id, "projectId": "p", "title": "First", "provider": "codex", "model": choice]]])
        }
        let pending = Task { await model.configureModel(id: "next", effort: nil) }
        for _ in 0..<100 { if finish != nil { break }; try await Task.sleep(for: .milliseconds(2)) }
        let continuation = try XCTUnwrap(finish)
        XCTAssertTrue(model.configuringModel)
        await model.send(); await model.configureModel(id: "next", effort: nil)
        XCTAssertEqual(sent, 0); XCTAssertEqual(configured, 1)
        await model.open("b"); model.draft = "Other thread"
        continuation.resume(); await pending.value
        XCTAssertEqual(model.thread?.id, "b"); XCTAssertNil(model.thread?.model)
        XCTAssertEqual(model.draft, "Other thread"); XCTAssertFalse(model.configuringModel)
        await model.open("a")
        XCTAssertEqual(model.thread?.model, "next"); XCTAssertEqual(model.draft, "Wait for the model change")
        await model.send(); XCTAssertEqual(sent, 1)
    }

    @MainActor func testCommandPalettePagesProjectsAndThreadsWithoutLosingQueryScope() async throws {
        let store = try await HistoryStore(path: ":memory:")
        try await store.write(["projects": (0..<20).map { ["id": "p\($0)", "title": String(format: "Workspace %02d", $0)] },
                               "threads": (0..<190).map { ["id": "t\($0)", "projectId": "p\($0 % 20)", "title": "Session \($0)", "provider": "codex", "updatedAt": $0 / 2] as [String: Any] }])
        let model = CommandPaletteModel(store: store)
        await model.load()
        XCTAssertEqual(model.threads.count, 80); XCTAssertTrue(model.projects.isEmpty)
        model.query = "Workspace"
        XCTAssertFalse(model.resultsCurrent)
        await model.load(more: .threads)
        XCTAssertFalse(model.resultsCurrent, "Paging must not adopt stale results for a new query")
        await model.load()
        XCTAssertTrue(model.resultsCurrent); XCTAssertEqual(model.projects.count, 8); XCTAssertEqual(model.threads.count, 80)
        await model.load(more: .projects)
        XCTAssertEqual(model.projects.count, 16); XCTAssertEqual(model.threads.count, 80)
        await model.load(more: .projects)
        XCTAssertEqual(model.projects.count, 20); XCTAssertFalse(model.moreProjects)
        await model.load(more: .threads); await model.load(more: .threads)
        XCTAssertEqual(model.threads.count, 190); XCTAssertFalse(model.moreThreads)
        XCTAssertEqual(Set(model.threads.map(\.id)).count, 190)
        model.query = "Workspace 19"; await model.load()
        XCTAssertEqual(model.projects.map(\.id), ["p19"])
        XCTAssertTrue(model.threads.allSatisfy { $0.projectId == "p19" })
        XCTAssertEqual(model.threads.count, 9)
        model.query = "no-such-result"; await model.load()
        XCTAssertTrue(model.resultsCurrent); XCTAssertTrue(model.projects.isEmpty); XCTAssertTrue(model.threads.isEmpty)
    }
    @MainActor func testOpeningAContendedStoreDoesNotBlockTheUI() async throws {
        let directory = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent(".build/open-store-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let path = directory.appendingPathComponent("history.db").path
        let original = try await HistoryStore(path: path)
        try await original.write(["projects": [["id": "p", "title": "Preserved project"]]])
        let ready = DispatchSemaphore(value: 0), release = DispatchSemaphore(value: 0)
        let blocker = Task.detached {
            var db: OpaquePointer?
            guard sqlite3_open(path, &db) == SQLITE_OK else { throw CodeError(message: "Cannot open lock fixture") }
            defer { sqlite3_close(db) }
            guard sqlite3_exec(db, "BEGIN IMMEDIATE", nil, nil, nil) == SQLITE_OK else { throw CodeError(message: "Cannot lock fixture") }
            ready.signal()
            _ = release.wait(timeout: .now() + 2)
            guard sqlite3_exec(db, "ROLLBACK", nil, nil, nil) == SQLITE_OK else { throw CodeError(message: "Cannot unlock fixture") }
        }
        defer { release.signal() }
        XCTAssertEqual(ready.wait(timeout: .now() + 2), .success)
        var ticks = 0, longestGap = Duration.zero
        let ticker = Task {
            var previous = ContinuousClock.now
            while !Task.isCancelled {
                let now = ContinuousClock.now
                longestGap = max(longestGap, previous.duration(to: now)); previous = now; ticks += 1
                try? await Task.sleep(for: .milliseconds(10))
            }
        }
        defer { ticker.cancel() }
        while ticks == 0 { try await Task.sleep(for: .milliseconds(1)) }
        DispatchQueue.global().asyncAfter(deadline: .now() + 0.3) { release.signal() }
        let start = ContinuousClock.now
        let reopened = try await HistoryStore(path: path)
        let opening = start.duration(to: .now)
        try await Task.sleep(for: .milliseconds(20))
        ticker.cancel(); await ticker.value; try await blocker.value
        XCTAssertGreaterThan(opening, .milliseconds(200), "The fixture must exercise a contended open")
        XCTAssertGreaterThan(ticks, 10, "The UI executor must run while Rust waits for the index")
        XCTAssertLessThan(longestGap, .milliseconds(150), "Database opening must not stall the UI executor")
        let page: Page<Project> = try await reopened.call(["op": "projects"])
        XCTAssertEqual(page.items.map(\.title), ["Preserved project"])
        do {
            _ = try await HistoryStore(path: directory.path)
            XCTFail("Opening a directory as a database must fail")
        } catch { XCTAssertTrue(error.localizedDescription.contains("Could not open the conversation index")) }
    }
    func seeded() async throws -> HistoryStore {
        let store = try await HistoryStore(path: ":memory:")
        try await store.write(["projects": [["id": "p", "title": "Project", "path": "/work/native", "environment": "Mac"]], "threads": [
            ["id": "a", "projectId": "p", "title": "First", "provider": "codex", "status": "running", "updatedAt": 2],
            ["id": "b", "projectId": "p", "title": "Second", "provider": "claude", "status": "completed", "updatedAt": 1],
        ]])
        for batch in 0..<3 {
            try await store.write(["messages": (0..<1000).map { i in ["threadId": "a", "id": "m\(batch * 1000 + i)", "kind": "assistant", "text": "Message \(batch * 1000 + i)"] }])
        }
        return store
    }
    func testRustBridgePagesAndErrors() async throws {
        let store = try await seeded()
        let projects: Page<Project> = try await store.call(["op": "projects", "query": "nat"])
        XCTAssertEqual(projects.items.map(\.id), ["p"])
        let page: TranscriptPage = try await store.call(["op": "messages", "threadId": "a"])
        XCTAssertEqual(page.items.count, 80); XCTAssertEqual(page.items.last?.id, "m2999"); XCTAssertTrue(page.hasOlder)
        do { let _: StoreStats = try await store.call(["op": "missing"]); XCTFail("invalid operation accepted") } catch { XCTAssertTrue(error.localizedDescription.contains("Unknown operation")) }
    }
    func testIncrementalProviderImportThroughBridge() async throws {
        let directory = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent(".build/import-bridge-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let source = directory.appendingPathComponent("session.jsonl")
        let records: [[String: Any]] = [
            ["type": "session_meta", "payload": ["id": "saved", "cwd": "/work/native"]],
            ["type": "response_item", "payload": ["type": "message", "role": "user", "content": [["type": "input_text", "text": "Saved conversation"]]]],
        ]
        var data = Data()
        for record in records { data.append(try JSONSerialization.data(withJSONObject: record)); data.append(10) }
        try data.write(to: source)
        let store = try await HistoryStore(path: directory.appendingPathComponent("history.db").path)
        let request: [String: Any] = ["op": "import", "provider": "codex", "path": source.path]
        let first: ImportProgress = try await store.call(request)
        XCTAssertEqual(first.threadId, "codex:saved"); XCTAssertEqual(first.messages, 1); XCTAssertFalse(first.hasMore)
        let unchanged: ImportProgress = try await store.call(request)
        XCTAssertEqual(unchanged.bytesRead, 0)
        let page: TranscriptPage = try await store.call(["op": "messages", "threadId": "codex:saved"])
        XCTAssertEqual(page.items.first?.text, "Saved conversation")
    }
    @MainActor func testSubagentsPageSearchAndNavigateWithoutLoadingTheirTranscripts() async throws {
        let store = try await seeded()
        try await store.write(["threads": (0..<503).map { ["id": "child\($0)", "projectId": "p", "parentId": "a", "title": $0 == 7 ? "Unique recovery worker" : "Worker \($0)", "provider": "claude", "updatedAt": $0] }])
        try await store.write(["threads": [["id": "nested", "projectId": "p", "parentId": "child7", "title": "Unique nested worker", "provider": "codex"]]])
        let conversation = ConversationModel(store: store), children = SubagentListModel(store: store, parentID: "a")
        await conversation.open("a")
        XCTAssertEqual(conversation.subagents.count, 2); XCTAssertTrue(conversation.hasMoreSubagents)
        await children.load()
        XCTAssertEqual(children.items.count, 80); XCTAssertTrue(children.hasMore)
        try await store.write(["threads": [["id": "child100", "projectId": "p", "title": "Worker 100", "provider": "claude", "status": "running", "updatedAt": 999999]]])
        while children.hasMore { await children.load(append: true) }
        XCTAssertEqual(children.items.count, 503); XCTAssertEqual(Set(children.items.map(\.id)).count, 503)
        XCTAssertFalse(children.items.contains { $0.id == "nested" })
        children.search = "recovery"
        XCTAssertFalse(children.resultsCurrent)
        await children.load(append: true)
        XCTAssertEqual(children.items.map(\.id), ["child7"]); XCTAssertTrue(children.resultsCurrent)
        children.search = "Worker"; await children.load()
        XCTAssertEqual(children.items.count, 80); XCTAssertTrue(children.hasMore)
        await conversation.open("child7")
        XCTAssertEqual(conversation.thread?.parentId, "a")
        XCTAssertEqual(conversation.subagents.map(\.id), ["nested"]); XCTAssertFalse(conversation.hasMoreSubagents)
        await conversation.open("nested")
        XCTAssertEqual(conversation.thread?.parentId, "child7")
        XCTAssertTrue(conversation.items.isEmpty)
    }
    @MainActor func testObsoleteSubagentSearchCannotReplaceCurrentResults() async throws {
        let store = try await seeded(), children = SubagentListModel(store: store, parentID: "a")
        try await store.write(["threads": [["id": "child", "projectId": "p", "parentId": "a", "title": "Recovery", "provider": "claude"]]])
        await children.load()
        let entered = DispatchSemaphore(value: 0), release = DispatchSemaphore(value: 0)
        let revision = children.revision
        let held = Task.detached { await store.holdForRaceTest(entered: entered, release: release) }
        defer { release.signal() }
        XCTAssertEqual(entered.wait(timeout: .now() + 2), .success)
        children.search = "missing"
        let old = Task { await children.load() }
        for _ in 0..<100 { if children.loading { break }; await Task.yield() }
        XCTAssertTrue(children.loading); XCTAssertFalse(children.resultsCurrent)
        children.search = "Recovery"
        release.signal(); await held.value; await old.value
        XCTAssertFalse(children.resultsCurrent)
        XCTAssertEqual(children.revision, revision)
        XCTAssertEqual(children.indices, ["child": 0], "An obsolete query must not replace the navigation index")
        await children.load()
        XCTAssertEqual(children.items.map(\.id), ["child"])
        XCTAssertTrue(children.resultsCurrent); XCTAssertFalse(children.loading); XCTAssertNil(children.error)
    }
    @MainActor func testLongHistoryRetainsOnlyBoundedWindow() async throws {
        let store = try await seeded(), model = ConversationModel(store: store)
        await model.open("a")
        for _ in 0..<20 { await model.page(older: true); XCTAssertLessThanOrEqual(model.items.count, 160) }
        XCTAssertTrue(model.hasNewer); XCTAssertTrue(model.hasOlder)
        let oldFirst = model.items.first!.sequence
        await model.page(older: false); XCTAssertGreaterThan(model.items.first!.sequence, oldFirst)
        await model.open("b"); XCTAssertEqual(model.items.count, 0); XCTAssertEqual(model.thread?.provider, "claude")
    }
    @MainActor func testGoalUpdatesKeepRunningChatAndSidebarOrder() async throws {
        let store = try await seeded(), navigation = NavigationModel(store: store), model = ConversationModel(store: store)
        await navigation.refresh(); await model.open("a")
        model.actions.goal = { id, objective, status in
            try await store.write(["threads": [["id": id, "projectId": "p", "title": "First", "provider": "codex", "goal": ["objective": objective, "status": status]]]])
        }
        await model.setGoal(objective: "Finish the work", status: "paused")
        try await store.write(["projects": [["id": "p", "title": "Renamed project"]]])
        await navigation.refresh()
        XCTAssertTrue(model.active); XCTAssertEqual(model.thread?.status, "running")
        XCTAssertEqual(model.thread?.updatedAt, 2); XCTAssertEqual(model.thread?.goal?.status, "paused")
        XCTAssertEqual(navigation.groups[0].threads.map(\.thread.id), ["a", "b"])
        XCTAssertEqual(navigation.groups[0].threads[0].thread.goalStatus, "paused")
        XCTAssertNil(navigation.groups[0].threads[0].thread.goal, "Sidebar pages carry the phase, not the full objective")
        let matches: Page<ThreadSummary> = try await store.call(["op": "threads", "projectId": "p", "query": "First"])
        XCTAssertEqual(matches.items.first?.goalStatus, "paused")
        XCTAssertEqual(navigation.groups[0].project.path, "/work/native")
        XCTAssertEqual(navigation.groups[0].project.environment, "Mac")
        var delivery: String?
        model.actions.send = { _, _, mode in delivery = mode }
        model.draft = "Keep going"; await model.send()
        XCTAssertEqual(delivery, "steer", "Editing a goal must not change a live reply into a fresh send")
        try await store.write(["threads": [["id": "a", "projectId": "p", "title": "First", "provider": "codex", "status": "interrupted"]]])
        await model.refreshLatest(); await navigation.refresh()
        XCTAssertFalse(model.active); XCTAssertEqual(model.thread?.updatedAt, 2)
        XCTAssertEqual(model.thread?.goal?.status, "paused")
        XCTAssertEqual(navigation.groups[0].threads.map(\.thread.id), ["a", "b"])
    }
    @MainActor func testDraftIsolationAndFailedSend() async throws {
        let store = try await seeded(), model = ConversationModel(store: store)
        await model.open("a"); model.draft = "Keep this"
        model.actions.send = { _, _, _ in throw CodeError(message: "Disconnected") }
        await model.send(); XCTAssertEqual(model.draft, "Keep this"); XCTAssertEqual(model.error, "Disconnected")
        await model.open("b"); model.draft = "Other draft"
        await model.open("a"); XCTAssertEqual(model.draft, "Keep this")
        var delivered: [String] = []
        model.actions.send = { id, text, mode in delivered = [id, text, mode] }
        await model.send(); XCTAssertEqual(delivered, ["a", "Keep this", "steer"]); XCTAssertEqual(model.draft, "")
        await model.open("b"); XCTAssertEqual(model.draft, "Other draft")
    }
    @MainActor func testRefreshKeepsTheLoadedHistoryWindow() async throws {
        let store = try await seeded(), model = ConversationModel(store: store)
        await model.open("a"); await model.page(older: true)
        let ids = model.items.map(\.id)
        XCTAssertEqual(ids.count, 160)
        try await store.write(["messages": [["threadId": "a", "id": "new", "kind": "assistant", "text": "New reply"]]])
        await model.refreshLatest()
        XCTAssertEqual(model.items.map(\.id), ids)
        XCTAssertTrue(model.hasNewer)
    }
    @MainActor func testRefreshDeltaIncludesEarlierEditsAndEmptyNewMessages() async throws {
        let store = try await seeded(), model = ConversationModel(store: store)
        await model.open("a")
        let known = Dictionary(uniqueKeysWithValues: model.items.map { (String($0.sequence), $0.revision) })
        let unchanged: TranscriptPage = try await store.call(["op": "messages", "threadId": "a", "known": known])
        XCTAssertTrue(unchanged.items.isEmpty)
        XCTAssertEqual(unchanged.order, model.items.map(\.sequence))
        try await store.write(["messages": [
            ["threadId": "a", "id": "m2950", "kind": "tool", "status": "completed", "text": "Edited earlier item"],
            ["threadId": "a", "id": "empty", "kind": "assistant", "text": ""],
        ]])
        let changed: TranscriptPage = try await store.call(["op": "messages", "threadId": "a", "known": known])
        XCTAssertEqual(changed.items.map(\.id), ["m2950", "empty"])
        XCTAssertEqual(changed.order.count, 80)
        await model.refreshLatest()
        XCTAssertEqual(model.items.count, 80); XCTAssertEqual(Set(model.items.map(\.id)).count, 80)
        XCTAssertEqual(model.items.first?.id, "m2921")
        XCTAssertEqual(model.items.last?.id, "empty"); XCTAssertEqual(model.items.last?.text, "")
        XCTAssertEqual(model.items.first { $0.id == "m2950" }?.kind, "tool")
        XCTAssertEqual(model.items.first { $0.id == "m2950" }?.text, "Edited earlier item")
        let revision = model.revision
        await model.refreshLatest()
        XCTAssertEqual(model.revision, revision, "Unchanged messages must not invalidate native rows")
        XCTAssertNil(model.error)
    }
    @MainActor func testOlderHistoryStillReceivesStatusGoalAndSubagentUpdates() async throws {
        let store = try await seeded(), model = ConversationModel(store: store)
        await model.open("a")
        for _ in 0..<3 { await model.page(older: true) }
        let ids = model.items.map(\.id)
        XCTAssertTrue(model.hasNewer)
        try await store.write(["threads": [
            ["id": "a", "projectId": "p", "title": "First", "provider": "codex", "status": "completed", "goal": ["objective": "Finish the work", "status": "complete"]],
            ["id": "child", "projectId": "p", "title": "Subagent", "provider": "claude", "status": "completed", "parentId": "a"],
        ], "messages": [["threadId": "a", "id": ids[0], "kind": "assistant", "text": "Updated saved item"]]])
        await model.refreshLatest()
        XCTAssertEqual(model.items.map(\.id), ids)
        XCTAssertEqual(model.items.first?.text, "Updated saved item")
        XCTAssertEqual(model.thread?.status, "completed")
        XCTAssertEqual(model.thread?.goal?.status, "complete")
        XCTAssertEqual(model.subagents.map(\.id), ["child"])
    }
    @MainActor func testRefreshDuringPagingIsAppliedAfterThePageFinishes() async throws {
        let store = try await seeded(), model = ConversationModel(store: store)
        await model.open("a")
        try await store.write(["threads": [["id": "a", "projectId": "p", "title": "First", "provider": "codex", "status": "completed"]], "messages": [["threadId": "a", "id": "new", "kind": "assistant", "text": "New reply"]]])
        let entered = DispatchSemaphore(value: 0), release = DispatchSemaphore(value: 0)
        let held = Task.detached { await store.holdForRaceTest(entered: entered, release: release) }
        defer { release.signal() }
        XCTAssertEqual(entered.wait(timeout: .now() + 2), .success)
        let paging = Task { await model.page(older: true) }
        for _ in 0..<100 { if model.loading { break }; await Task.yield() }
        XCTAssertTrue(model.loading)
        let refresh = Task { await model.refreshLatest() }
        try await Task.sleep(for: .milliseconds(30))
        release.signal(); await held.value; await paging.value; await refresh.value
        for _ in 0..<50 { if model.thread?.status == "completed" && model.hasNewer { break }; try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertEqual(model.thread?.status, "completed")
        XCTAssertEqual(model.items.count, 160)
        XCTAssertEqual(model.items.first?.id, "m2840")
        XCTAssertEqual(model.items.last?.id, "m2999")
        XCTAssertTrue(model.hasNewer)
    }
    @MainActor func testDelayedRefreshCannotReplaceAnotherConversation() async throws {
        let store = try await seeded(), model = ConversationModel(store: store)
        try await store.write(["projects": [["id": "q", "title": "Other project", "iconPath": "other.png"]],
                               "threads": [["id": "b", "projectId": "q", "title": "Second", "provider": "claude", "parentId": "a"]]])
        await model.open("a")
        let entered = DispatchSemaphore(value: 0), release = DispatchSemaphore(value: 0)
        let held = Task.detached { await store.holdForRaceTest(entered: entered, release: release) }
        defer { release.signal() }
        XCTAssertEqual(entered.wait(timeout: .now() + 2), .success)
        let refresh = Task { await model.refreshLatest() }
        try await Task.sleep(for: .milliseconds(25))
        let opening = Task { await model.open("b") }
        for _ in 0..<100 { if model.loading { break }; await Task.yield() }
        XCTAssertTrue(model.loading)
        release.signal(); await held.value; await opening.value; await refresh.value
        try await Task.sleep(for: .milliseconds(30))
        XCTAssertEqual(model.thread?.id, "b")
        XCTAssertEqual(model.thread?.provider, "claude")
        XCTAssertEqual(model.project?.id, "q"); XCTAssertEqual(model.project?.title, "Other project")
        XCTAssertEqual(model.project?.iconPath, "other.png"); XCTAssertEqual(model.parentTitle, "First")
        XCTAssertTrue(model.items.isEmpty)
        XCTAssertFalse(model.active); XCTAssertNil(model.error)
    }
    @MainActor func testNavigationDoesNotObserveStreamingModel() async throws {
        let store = try await seeded(), navigation = NavigationModel(store: store), conversation = ConversationModel(store: store)
        await navigation.refresh(); let revision = navigation.revision
        await conversation.open("a")
        try await store.write(["messages": [["threadId": "a", "id": "stream", "kind": "assistant", "text": "Streaming"]]])
        await conversation.refreshLatest()
        XCTAssertEqual(navigation.revision, revision)
        XCTAssertEqual(conversation.items.last?.text, "Streaming")
    }
    @MainActor func testCatalogPagingMergesMovedRowsAndAdvancesThroughDuplicatePages() async throws {
        let store = try await HistoryStore(path: ":memory:")
        try await store.write(["projects": (0..<400).map { ["id": "p\($0)", "title": String(format: "Project %03d", $0)] }, "threads": (0..<400).map { ["id": "t\($0)", "projectId": "p0", "title": "Conversation \($0)", "provider": "codex", "updatedAt": $0] as [String: Any] }])
        let navigation = NavigationModel(store: store)
        await navigation.refresh(); await navigation.refresh(append: true)
        let group = try XCTUnwrap(navigation.groups.first)
        await navigation.load(group, append: true)
        XCTAssertEqual(navigation.groups.count, 160); XCTAssertEqual(group.threads.count, 160)
        try await store.write(["projects": (0..<160).map { ["id": "p\($0)", "title": String(format: "Zed %03d", $0)] }, "threads": (240..<400).map { ["id": "t\($0)", "projectId": "p0", "title": "Conversation \($0)", "provider": "codex", "status": "waiting", "updatedAt": -1] as [String: Any] }])
        for _ in 0..<10 where navigation.hasMoreProjects {
            await navigation.refresh(append: true)
            XCTAssertEqual(Set(navigation.groups.map(\.project.id)).count, navigation.groups.count, "Renaming a project must not duplicate its sidebar group")
        }
        XCTAssertFalse(navigation.hasMoreProjects, "Paging must advance even when a whole page contains existing projects")
        XCTAssertEqual(navigation.groups.count, 400)
        XCTAssertTrue(navigation.groups.first === group, "Updating project metadata must retain its loaded conversations")
        XCTAssertEqual(group.project.title, "Zed 000"); XCTAssertEqual(group.threads.count, 160)
        for _ in 0..<10 where group.hasMore {
            await navigation.load(group, append: true)
            XCTAssertEqual(Set(group.threads.map(\.thread.id)).count, group.threads.count, "Activity changes must not duplicate a loaded conversation")
        }
        XCTAssertFalse(group.hasMore, "Paging must advance even when a whole page contains existing conversations")
        XCTAssertEqual(group.threads.count, 400)
        XCTAssertTrue(group.threads.prefix(160).allSatisfy { $0.thread.status == "waiting" })
        for _ in 0..<2 { await navigation.refresh(append: true); await navigation.load(group, append: true) }
        XCTAssertEqual(navigation.groups.count, 400); XCTAssertEqual(group.threads.count, 400)
        XCTAssertFalse(navigation.hasMoreProjects); XCTAssertFalse(group.hasMore)
        XCTAssertNil(navigation.error)
    }
    @MainActor func testSearchFindsConversationsInUnloadedProjects() async throws {
        let store = try await HistoryStore(path: ":memory:")
        try await store.write(["projects": (0..<180).map { ["id": "p\($0)", "title": String(format: "Project %03d", $0)] }, "threads": (0..<180).map { ["id": "t\($0)", "projectId": "p\($0)", "title": "Other work", "provider": "codex"] }])
        try await store.write(["threads": [["id": "child", "projectId": "p179", "parentId": "t179", "title": "Worker", "provider": "claude"]], "messages": [
            ["threadId": "t179", "id": "body", "kind": "assistant", "text": "Unique recovery fix"],
            ["threadId": "child", "id": "body", "kind": "assistant", "text": "Subagent recovery verification"],
        ]])
        let navigation = NavigationModel(store: store)
        await navigation.refresh(); await navigation.refresh(append: true)
        let first = try XCTUnwrap(navigation.groups.first), lazy = navigation.groups[100]
        await navigation.load(lazy)
        let revision = navigation.revision
        XCTAssertEqual(navigation.groups.count, 160)
        XCTAssertFalse(navigation.groups.contains { $0.project.id == "p179" })
        navigation.search = "recovery"; await navigation.searchThreads()
        XCTAssertEqual(Set(navigation.searchResults.map(\.id)), ["t179", "child"], "Full-text search includes message-only and subagent matches in unloaded projects")
        XCTAssertTrue(navigation.searchResults.allSatisfy { $0.projectId == "p179" && $0.projectTitle == "Project 179" })
        XCTAssertFalse(navigation.hasMoreSearchResults); XCTAssertTrue(navigation.searchResultsCurrent)
        XCTAssertEqual(navigation.groups.count, 160); XCTAssertEqual(navigation.revision, revision)
        XCTAssertTrue(navigation.groups.first === first); XCTAssertTrue(navigation.groups[100] === lazy)
        XCTAssertEqual(lazy.threads.map(\.thread.id), ["t100"])
        navigation.search = "Other"; await navigation.searchThreads()
        XCTAssertEqual(navigation.searchResults.count, 80); XCTAssertTrue(navigation.hasMoreSearchResults)
        await navigation.searchThreads(append: true); await navigation.searchThreads()
        XCTAssertEqual(navigation.searchResults.count, 160, "A duplicate search preserves browsed result pages")
        navigation.search = ""; await navigation.searchThreads()
        XCTAssertTrue(navigation.searchResults.isEmpty); XCTAssertFalse(navigation.hasMoreSearchResults)
        XCTAssertEqual(navigation.groups.count, 160); XCTAssertTrue(navigation.groups.first === first)
        XCTAssertEqual(navigation.revision, revision, "Clearing search restores the same browsed catalog without a rebuild")
        let selected = first.project
        navigation.search = "Other"; await navigation.refresh(project: selected)
        XCTAssertEqual(navigation.searchResults.map(\.id), ["t0"])
        navigation.search = "recovery"; await navigation.searchThreads()
        XCTAssertTrue(navigation.searchResults.isEmpty, "Search stays inside the selected project")
        XCTAssertEqual(navigation.groups[0].threads.count, 1, "Search does not filter catalog rows")
        try await store.write(["threads": (0..<100).map { ["id": "extra\($0)", "projectId": selected.id, "title": "Other paged work", "provider": "claude"] }])
        navigation.search = "Other"; await navigation.searchThreads()
        XCTAssertEqual(navigation.searchResults.count, 80); XCTAssertTrue(navigation.hasMoreSearchResults)
        await navigation.searchThreads(append: true)
        XCTAssertEqual(navigation.searchResults.count, 101); XCTAssertFalse(navigation.hasMoreSearchResults)
        XCTAssertEqual(Set(navigation.searchResults.map(\.id)).count, 101)
        try await store.write(["threads": [["id": "fresh", "projectId": selected.id, "title": "Other fresh activity", "provider": "codex", "updatedAt": 100]]])
        await navigation.refresh(project: selected)
        XCTAssertEqual(navigation.searchResults.first?.id, "fresh", "A host refresh updates search even when its query and scope are unchanged")
        XCTAssertTrue(navigation.searchResultsCurrent)
        let scoped = navigation.groups[0]
        await navigation.load(scoped, append: true)
        XCTAssertEqual(scoped.threads.count, 102)
        navigation.search = ""; await navigation.searchThreads()
        XCTAssertTrue(navigation.groups[0] === scoped); XCTAssertEqual(scoped.threads.count, 102)
    }
    @MainActor func testSearchPagingMergesActivityChangesAndAdvancesDuplicatePages() async throws {
        let store = try await HistoryStore(path: ":memory:")
        try await store.write(["projects": [["id": "p", "title": "Project"]], "threads": (0..<400).map { ["id": "t\($0)", "projectId": "p", "title": "Conversation \($0)", "provider": "codex", "updatedAt": $0] as [String: Any] }])
        let navigation = NavigationModel(store: store)
        await navigation.refresh(); let group = try XCTUnwrap(navigation.groups.first), revision = navigation.revision
        navigation.search = "Conversation"; await navigation.searchThreads(); await navigation.searchThreads(append: true)
        XCTAssertEqual(navigation.searchResults.count, 160)
        try await store.write(["threads": (240..<400).map { ["id": "t\($0)", "projectId": "p", "title": "Conversation \($0)", "provider": "codex", "status": "waiting", "updatedAt": -1] as [String: Any] }])
        for _ in 0..<10 where navigation.hasMoreSearchResults {
            let count = navigation.searchResults.count
            await navigation.searchThreads(append: true)
            XCTAssertLessThanOrEqual(navigation.searchResults.count - count, 80)
            XCTAssertEqual(Set(navigation.searchResults.map(\.id)).count, navigation.searchResults.count)
        }
        XCTAssertEqual(navigation.searchResults.count, 400); XCTAssertFalse(navigation.hasMoreSearchResults)
        XCTAssertTrue(navigation.searchResults.prefix(160).allSatisfy { $0.status == "waiting" })
        XCTAssertTrue(navigation.groups.first === group); XCTAssertEqual(group.threads.count, 80); XCTAssertEqual(navigation.revision, revision)
        XCTAssertNil(navigation.searchError)
    }
    @MainActor func testUnchangedSearchDoesNotRestartInFlightCatalogPaging() async throws {
        let store = try await HistoryStore(path: ":memory:")
        try await store.write(["projects": (0..<200).map { ["id": "p\($0)", "title": String(format: "Project %03d", $0)] }])
        for previousError in [nil, "Previous catalog read failed"] {
            let navigation = NavigationModel(store: store)
            await navigation.refresh(); await navigation.refresh(append: true)
            XCTAssertEqual(navigation.groups.count, 160)
            navigation.error = previousError
            let first = try XCTUnwrap(navigation.groups.first)
            let entered = DispatchSemaphore(value: 0), release = DispatchSemaphore(value: 0)
            let held = Task.detached { await store.holdForRaceTest(entered: entered, release: release) }
            defer { release.signal() }
            XCTAssertEqual(entered.wait(timeout: .now() + 2), .success)
            let paging = Task { await navigation.refresh(append: true) }
            for _ in 0..<100 { if navigation.isLoading { break }; try await Task.sleep(for: .milliseconds(2)) }
            XCTAssertTrue(navigation.isLoading)
            var startedSearch = false
            let duplicate = Task { startedSearch = true; await navigation.searchThreads() }
            for _ in 0..<100 { if startedSearch { break }; try await Task.sleep(for: .milliseconds(2)) }
            XCTAssertTrue(startedSearch)
            release.signal(); await held.value; await paging.value; await duplicate.value
            XCTAssertEqual(navigation.groups.count, 200, "An unchanged delayed search must not discard browsed pages or replace the pending page")
            XCTAssertTrue(navigation.groups.first === first, "Paging must retain existing project groups")
            XCTAssertFalse(navigation.hasMoreProjects); XCTAssertFalse(navigation.isLoading); XCTAssertNil(navigation.error)
            navigation.error = "Previous catalog read failed"
            await navigation.searchThreads()
            XCTAssertEqual(navigation.error, "Previous catalog read failed", "Search does not own catalog errors")
            XCTAssertEqual(navigation.groups.count, 200)
        }
    }
    @MainActor func testSearchRevertedDuringLoadingRetainsItsBrowsedResults() async throws {
        let store = try await HistoryStore(path: ":memory:")
        try await store.write(["projects": (0..<200).map { ["id": "p\($0)", "title": String(format: "Project %03d", $0)] }, "threads": (0..<200).map { ["id": "t\($0)", "projectId": "p\($0)", "title": "Prior conversation", "provider": "codex"] }])
        let navigation = NavigationModel(store: store)
        await navigation.refresh(); let first = try XCTUnwrap(navigation.groups.first)
        navigation.search = "Prior"
        await navigation.searchThreads(); await navigation.searchThreads(append: true)
        XCTAssertEqual(navigation.searchResults.count, 160)
        let results = navigation.searchResults.map(\.id)
        let entered = DispatchSemaphore(value: 0), release = DispatchSemaphore(value: 0)
        let held = Task.detached { await store.holdForRaceTest(entered: entered, release: release) }
        defer { release.signal() }
        XCTAssertEqual(entered.wait(timeout: .now() + 2), .success)
        navigation.search = "Other"
        let obsolete = Task { await navigation.searchThreads() }
        for _ in 0..<100 { if navigation.searching { break }; try await Task.sleep(for: .milliseconds(2)) }
        XCTAssertTrue(navigation.searching); XCTAssertFalse(navigation.searchResultsCurrent)
        navigation.search = "Prior"
        await navigation.searchThreads()
        XCTAssertFalse(navigation.searching); XCTAssertTrue(navigation.searchResultsCurrent)
        release.signal(); await held.value; await obsolete.value
        XCTAssertEqual(navigation.searchResults.map(\.id), results, "Returning to the displayed query must preserve all browsed result pages")
        XCTAssertTrue(navigation.groups.first === first)
        XCTAssertFalse(navigation.searching); XCTAssertNil(navigation.searchError)
        await navigation.searchThreads(append: true)
        XCTAssertEqual(navigation.searchResults.count, 200, "The retained query must keep its next-page cursor")
        navigation.search = "Other"; await navigation.searchThreads()
        XCTAssertTrue(navigation.searchResults.isEmpty, "A subsequent changed query must still load")
        XCTAssertEqual(navigation.groups.count, 80)
    }
    @MainActor func testUnchangedSearchAllowsSelectedProjectRefreshToFinish() async throws {
        let store = try await HistoryStore(path: ":memory:")
        try await store.write(["projects": [["id": "p", "title": "Before"]], "threads": [["id": "t", "projectId": "p", "title": "Before", "provider": "codex"]]])
        let navigation = NavigationModel(store: store)
        await navigation.refresh()
        let project = try XCTUnwrap(navigation.groups.first?.project)
        await navigation.refresh(project: project)
        try await store.write(["projects": [["id": "p", "title": "After", "iconPath": "new.png"]], "threads": [["id": "t", "projectId": "p", "title": "After", "provider": "codex"]]])
        let entered = DispatchSemaphore(value: 0), release = DispatchSemaphore(value: 0)
        let held = Task.detached { await store.holdForRaceTest(entered: entered, release: release) }
        defer { release.signal() }
        XCTAssertEqual(entered.wait(timeout: .now() + 2), .success)
        let refresh = Task { await navigation.refresh(project: project) }
        for _ in 0..<100 { if navigation.isLoading { break }; try await Task.sleep(for: .milliseconds(2)) }
        XCTAssertTrue(navigation.isLoading)
        var startedSearch = false
        let duplicate = Task { startedSearch = true; await navigation.searchThreads() }
        for _ in 0..<100 { if startedSearch { break }; try await Task.sleep(for: .milliseconds(2)) }
        XCTAssertTrue(startedSearch)
        release.signal(); await held.value; await refresh.value; await duplicate.value
        XCTAssertEqual(navigation.selectedProject?.id, "p")
        XCTAssertEqual(navigation.selectedProject?.title, "After")
        XCTAssertEqual(navigation.selectedProject?.iconPath, "new.png")
        XCTAssertEqual(navigation.groups.map(\.project.id), ["p"])
        XCTAssertEqual(navigation.groups.first?.threads.first?.thread.title, "After")
        XCTAssertFalse(navigation.isLoading); XCTAssertNil(navigation.error)
    }
    @MainActor func testEquivalentSidebarQueriesKeepPagesAndInFlightRequests() async throws {
        let store = try await HistoryStore(path: ":memory:")
        try await store.write(["projects": [["id": "p", "title": "Project"]], "threads": (0..<180).map { ["id": "t\($0)", "projectId": "p", "title": "Work \($0)", "provider": "codex"] }])
        let navigation = NavigationModel(store: store)
        await navigation.refresh()
        let group = try XCTUnwrap(navigation.groups.first), revision = navigation.revision
        navigation.search = " \t\n\u{00a0}"; await navigation.searchThreads()
        XCTAssertTrue(navigation.searchResults.isEmpty, "Whitespace-only input must not load recent conversations as search results")
        XCTAssertFalse(navigation.searchResultsCurrent)
        navigation.search = " Work "; await navigation.searchThreads(); await navigation.searchThreads(append: true)
        XCTAssertEqual(navigation.searchResults.count, 160)
        let resultRevision = navigation.searchResultsRevision
        navigation.search = "Work\t"
        XCTAssertTrue(navigation.searchResultsCurrent, "Padding changes must preserve the loaded query and cursor")
        XCTAssertEqual(navigation.searchResultsRevision, resultRevision)
        let entered = DispatchSemaphore(value: 0), release = DispatchSemaphore(value: 0)
        let held = Task.detached { await store.holdForRaceTest(entered: entered, release: release) }
        defer { release.signal() }
        XCTAssertEqual(entered.wait(timeout: .now() + 2), .success)
        let paging = Task { await navigation.searchThreads(append: true) }
        for _ in 0..<100 { if navigation.searching { break }; try await Task.sleep(for: .milliseconds(2)) }
        XCTAssertTrue(navigation.searching)
        navigation.search = "\nWork \u{00a0}"
        XCTAssertTrue(navigation.searching, "Equivalent edits must not invalidate a pending page")
        release.signal(); await held.value; await paging.value
        XCTAssertEqual(navigation.searchResults.count, 180)
        XCTAssertFalse(navigation.hasMoreSearchResults)
        XCTAssertTrue(navigation.searchResultsCurrent)
        XCTAssertEqual(navigation.search, "\nWork \u{00a0}", "Query normalization must not rewrite the editable text")
        navigation.search = "   "; await navigation.searchThreads()
        XCTAssertTrue(navigation.searchResults.isEmpty)
        XCTAssertFalse(navigation.searchResultsCurrent)
        XCTAssertFalse(navigation.searching)
        XCTAssertTrue(navigation.groups.first === group)
        XCTAssertEqual(navigation.revision, revision)
    }
    @MainActor func testPaddingOnlySearchEditsDoNotInvalidateThreadCreation() async throws {
        let store = try await seeded(), navigation = NavigationModel(store: store)
        await navigation.refresh(); navigation.selectedThreadID = "a"; navigation.search = "Work"
        let created = await navigation.createThread(projectID: "p") { project in
            navigation.search = "  Work  "
            try await store.write(["threads": [["id": "new", "projectId": project, "title": "New conversation", "provider": "codex"]]])
            return "new"
        }
        XCTAssertEqual(created, "new")
        XCTAssertEqual(navigation.selectedThreadID, "new")
        XCTAssertEqual(navigation.search, "")
        XCTAssertFalse(navigation.creatingThread)
        XCTAssertNil(navigation.error)
    }
    @MainActor func testUnchangedSearchDoesNotRestartInFlightResultPaging() async throws {
        let store = try await HistoryStore(path: ":memory:")
        try await store.write(["projects": [["id": "p", "title": "Project"]], "threads": (0..<180).map { ["id": "t\($0)", "projectId": "p", "title": "Work \($0)", "provider": "codex"] }])
        let navigation = NavigationModel(store: store)
        navigation.search = "Work"; await navigation.searchThreads(); await navigation.searchThreads(append: true)
        XCTAssertEqual(navigation.searchResults.count, 160)
        let entered = DispatchSemaphore(value: 0), release = DispatchSemaphore(value: 0)
        let held = Task.detached { await store.holdForRaceTest(entered: entered, release: release) }
        defer { release.signal() }
        XCTAssertEqual(entered.wait(timeout: .now() + 2), .success)
        let paging = Task { await navigation.searchThreads(append: true) }
        for _ in 0..<100 { if navigation.searching { break }; try await Task.sleep(for: .milliseconds(2)) }
        XCTAssertTrue(navigation.searching)
        await navigation.searchThreads(); await navigation.searchThreads(append: true)
        XCTAssertTrue(navigation.searching); XCTAssertEqual(navigation.searchResults.count, 160)
        release.signal(); await held.value; await paging.value
        XCTAssertEqual(navigation.searchResults.count, 180); XCTAssertFalse(navigation.hasMoreSearchResults)
        XCTAssertFalse(navigation.searching); XCTAssertNil(navigation.searchError)
    }
    @MainActor func testDelayedSearchCannotRestoreOldProjectOrClearedQuery() async throws {
        let store = try await HistoryStore(path: ":memory:")
        try await store.write(["projects": [["id": "a", "title": "First"], ["id": "b", "title": "Second"]], "threads": [
            ["id": "ta", "projectId": "a", "title": "Work first", "provider": "codex"],
            ["id": "tb", "projectId": "b", "title": "Work second", "provider": "claude"],
        ]])
        let navigation = NavigationModel(store: store), conversation = ConversationModel(store: store)
        await navigation.refresh(); await conversation.open("ta"); conversation.draft = "Keep this unsent draft"
        let target = try XCTUnwrap(navigation.groups.first { $0.project.id == "b" }?.project)
        for clear in [false, true] {
            let entered = DispatchSemaphore(value: 0), release = DispatchSemaphore(value: 0)
            let held = Task.detached { await store.holdForRaceTest(entered: entered, release: release) }
            defer { release.signal() }
            XCTAssertEqual(entered.wait(timeout: .now() + 2), .success)
            navigation.search = clear ? "second" : "Work"
            let obsolete = Task { await navigation.searchThreads() }
            for _ in 0..<100 { if navigation.searching { break }; try await Task.sleep(for: .milliseconds(2)) }
            XCTAssertTrue(navigation.searching)
            var switching: Task<Void, Never>?
            if clear { navigation.search = ""; await navigation.searchThreads() }
            else {
                switching = Task { await navigation.refresh(project: target) }
                for _ in 0..<100 { if navigation.selectedProject?.id == "b" { break }; try await Task.sleep(for: .milliseconds(2)) }
                XCTAssertEqual(navigation.selectedProject?.id, "b")
                XCTAssertTrue(navigation.searchResults.isEmpty); XCTAssertFalse(navigation.searchResultsCurrent)
            }
            release.signal(); await held.value; await obsolete.value; await switching?.value
            XCTAssertEqual(navigation.selectedProject?.id, "b")
            XCTAssertEqual(navigation.groups.map(\.project.id), ["b"])
            XCTAssertEqual(navigation.searchResults.map(\.id), clear ? [] : ["tb"])
            XCTAssertEqual(navigation.search, clear ? "" : "Work")
            XCTAssertFalse(navigation.searching); XCTAssertNil(navigation.searchError)
            XCTAssertEqual(conversation.thread?.id, "ta"); XCTAssertEqual(conversation.draft, "Keep this unsent draft")
        }
        try await conversation.flushDrafts()
    }
    @MainActor func testNewChatUsesActiveConversationProjectIncludingSubagents() async throws {
        let store = try await HistoryStore(path: ":memory:")
        try await store.write(["projects": [["id": "a", "title": "Alphabetic first"], ["id": "z", "title": "Working project"]], "threads": [
            ["id": "parent", "projectId": "z", "title": "Current conversation", "provider": "codex"],
            ["id": "child", "projectId": "z", "parentId": "parent", "title": "Current subagent", "provider": "claude"],
        ]])
        let navigation = NavigationModel(store: store)
        await navigation.refresh()
        XCTAssertEqual(navigation.groups.first?.project.id, "a")
        var targets: [String] = []
        let create: (String) async throws -> String = { project in
            targets.append(project)
            let id = "created-\(targets.count)"
            try await store.write(["threads": [["id": id, "projectId": project, "title": "New conversation", "provider": "codex"]]])
            return id
        }
        navigation.selectedThreadID = "parent"
        let parent = await navigation.createThread(using: create)
        XCTAssertEqual(parent, "created-1"); XCTAssertEqual(targets, ["z"])
        navigation.selectedThreadID = "child"
        navigation.search = "Current"; await navigation.searchThreads()
        let child = await navigation.createThread(using: create)
        XCTAssertEqual(child, "created-2"); XCTAssertEqual(targets, ["z", "z"])
        XCTAssertEqual(navigation.search, "", "A successful creation clears the previous conversation filter")
        let explicit = try XCTUnwrap(navigation.groups.first { $0.project.id == "a" }?.project)
        let working = try XCTUnwrap(navigation.groups.first { $0.project.id == "z" }?.project)
        await navigation.refresh(project: explicit)
        navigation.selectedThreadID = "child"
        _ = await navigation.createThread(using: create)
        XCTAssertEqual(targets, ["z", "z", "z"], "Current-project creation follows the active subagent and ignores the sidebar filter")
        XCTAssertEqual(navigation.selectedProject?.id, "a", "Creating in the active project preserves the sidebar filter")
        _ = await navigation.createThread(projectID: navigation.selectedProject?.id, using: create)
        XCTAssertEqual(targets, ["z", "z", "z", "a"], "An explicit selected-filter ID overrides the active conversation")
        await navigation.refresh(project: working); navigation.selectedThreadID = nil
        _ = await navigation.createThread(using: create)
        XCTAssertEqual(targets, ["z", "z", "z", "a", "a"], "Without an active chat, the first global project wins over the selected filter")
        XCTAssertEqual(navigation.selectedProject?.id, "z")
        XCTAssertEqual(navigation.selectedThreadID, "created-5")
        XCTAssertFalse(navigation.creatingThread); XCTAssertNil(navigation.error)
        navigation.selectedThreadID = "missing"
        let missing = await navigation.createThread(using: create)
        XCTAssertNil(missing); XCTAssertEqual(targets.count, 5)
        XCTAssertEqual(navigation.error, "The selected conversation is no longer available.")
    }
    @MainActor func testDelayedNewChatProjectResolutionDoesNotCallHostAfterNavigationChanges() async throws {
        let store = try await HistoryStore(path: ":memory:")
        try await store.write(["projects": [["id": "p", "title": "Project"]], "threads": [["id": "parent", "projectId": "p", "title": "Parent", "provider": "codex"], ["id": "child", "projectId": "p", "parentId": "parent", "title": "Child", "provider": "claude"]]])
        let navigation = NavigationModel(store: store)
        await navigation.refresh()
        for selection in ["parent", nil] {
            navigation.selectedThreadID = selection
            navigation.search = "Keep this filter"
            let entered = DispatchSemaphore(value: 0), release = DispatchSemaphore(value: 0)
            let held = Task.detached { await store.holdForRaceTest(entered: entered, release: release) }
            defer { release.signal() }
            XCTAssertEqual(entered.wait(timeout: .now() + 2), .success)
            var calls = 0
            let create: (String) async throws -> String = { _ in calls += 1; return "unexpected" }
            let creating = Task { await navigation.createThread(using: create) }
            for _ in 0..<100 { if navigation.creatingThread { break }; try await Task.sleep(for: .milliseconds(2)) }
            XCTAssertTrue(navigation.creatingThread)
            let duplicate = await navigation.createThread(using: create)
            XCTAssertNil(duplicate)
            let next = selection == nil ? "parent" : "child"
            navigation.selectedThreadID = next
            release.signal(); await held.value
            let created = await creating.value
            XCTAssertNil(created); XCTAssertEqual(calls, 0, "A stale project lookup must not start creation on the host")
            XCTAssertEqual(navigation.selectedThreadID, next)
            XCTAssertEqual(navigation.search, "Keep this filter")
            XCTAssertFalse(navigation.creatingThread); XCTAssertNil(navigation.error)
        }
    }
    @MainActor func testProjectRowCreationOverridesActiveScopeAndPreservesBrowsedCatalog() async throws {
        let store = try await HistoryStore(path: ":memory:")
        try await store.write(["projects": (0..<180).map { ["id": "p\($0)", "title": String(format: "Project %03d", $0)] }, "threads": (0..<180).map { ["id": "t\($0)", "projectId": "p0", "title": "Existing \($0)", "provider": "codex", "updatedAt": $0] as [String: Any] }])
        let navigation = NavigationModel(store: store), conversation = ConversationModel(store: store)
        await navigation.refresh(); await navigation.refresh(append: true)
        let original = try XCTUnwrap(navigation.groups.first), target = navigation.groups[120]
        await navigation.load(original, append: true)
        await conversation.open("t179"); conversation.draft = "Unsent in the active project"
        navigation.selectedThreadID = "t179"
        navigation.search = "Existing"; await navigation.searchThreads()
        let groups = navigation.groups, originalThreads = original.threads
        var targets: [String] = []
        let create: (String) async throws -> String = { project in
            targets.append(project)
            let id = "created-\(targets.count)"
            try await store.write(["threads": [["id": id, "projectId": project, "title": "New conversation", "provider": "codex", "updatedAt": 1000]]])
            return id
        }
        let created = await navigation.createThread(projectID: target.project.id, using: create)
        XCTAssertEqual(created, "created-1"); XCTAssertEqual(targets, ["p120"], "The project-row target overrides the active conversation's project")
        XCTAssertEqual(navigation.groups.count, 160); XCTAssertTrue(navigation.hasMoreProjects)
        XCTAssertTrue(navigation.groups.elementsEqual(groups, by: { $0 === $1 }), "Creation must preserve browsed project pages and their row identities")
        XCTAssertTrue(original.threads.elementsEqual(originalThreads, by: { $0 === $1 }), "Unrelated project thread pages remain intact")
        XCTAssertEqual(original.threads.count, 160)
        XCTAssertTrue(target.loaded); XCTAssertEqual(target.threads.map(\.thread.id), ["created-1"])
        XCTAssertEqual(navigation.selectedThreadID, "created-1"); XCTAssertEqual(navigation.search, "")
        XCTAssertEqual(conversation.thread?.id, "t179"); XCTAssertEqual(conversation.draft, "Unsent in the active project")
        await navigation.refresh(append: true)
        XCTAssertEqual(navigation.groups.count, 180, "The retained catalog cursor continues beyond the browsed pages")
        await navigation.refresh(project: original.project); navigation.selectedThreadID = "t179"
        let overridden = await navigation.createThread(projectID: "p120", using: create)
        XCTAssertEqual(overridden, "created-2"); XCTAssertEqual(targets, ["p120", "p120"], "An explicit row target also overrides the selected project filter")
        XCTAssertEqual(navigation.selectedProject?.id, "p0", "The unloaded-target fallback preserves the user's project scope")
        XCTAssertEqual(navigation.groups.map(\.project.id), ["p0"])
        XCTAssertEqual(navigation.selectedThreadID, "created-2")
        XCTAssertEqual(conversation.draft, "Unsent in the active project")
        XCTAssertFalse(navigation.creatingThread); XCTAssertNil(navigation.error)
        try await conversation.flushDrafts()
    }
    @MainActor func testProjectRowCreationSupersedesPendingThreadPaging() async throws {
        let store = try await HistoryStore(path: ":memory:")
        try await store.write(["projects": [["id": "p", "title": "Project"]], "threads": (0..<160).map { ["id": "t\($0)", "projectId": "p", "title": "Existing \($0)", "provider": "codex", "updatedAt": $0] as [String: Any] }])
        let navigation = NavigationModel(store: store)
        await navigation.refresh(); navigation.selectedThreadID = "t159"
        let group = try XCTUnwrap(navigation.groups.first)
        XCTAssertEqual(group.threads.count, 80); XCTAssertTrue(group.hasMore)
        var finish: CheckedContinuation<String, Error>?
        let creating = Task {
            await navigation.createThread(projectID: "p") { _ in
                try await withCheckedThrowingContinuation { finish = $0 }
            }
        }
        for _ in 0..<100 { if finish != nil { break }; try await Task.sleep(for: .milliseconds(2)) }
        let continuation = try XCTUnwrap(finish)
        try await store.write(["threads": [["id": "new", "projectId": "p", "title": "New conversation", "provider": "codex", "updatedAt": 1000]]])
        let entered = DispatchSemaphore(value: 0), release = DispatchSemaphore(value: 0)
        let held = Task.detached { await store.holdForRaceTest(entered: entered, release: release) }
        defer { release.signal() }
        XCTAssertEqual(entered.wait(timeout: .now() + 2), .success)
        let paging = Task { await navigation.load(group, append: true) }
        for _ in 0..<100 { if group.loading { break }; try await Task.sleep(for: .milliseconds(2)) }
        XCTAssertTrue(group.loading)
        let pagingRequest = group.request
        continuation.resume(returning: "new")
        for _ in 0..<100 { if group.request > pagingRequest { break }; try await Task.sleep(for: .milliseconds(2)) }
        XCTAssertGreaterThan(group.request, pagingRequest, "Creation must supersede the pending page with a fresh group read")
        release.signal(); await held.value; await paging.value
        let created = await creating.value
        XCTAssertEqual(created, "new"); XCTAssertEqual(navigation.selectedThreadID, "new")
        XCTAssertTrue(navigation.groups.first === group)
        XCTAssertEqual(group.threads.first?.thread.id, "new", "The old paging cursor must not hide the newly created conversation")
        XCTAssertEqual(group.threads.count, 80, "The obsolete append must not overwrite or merge into the refreshed first page")
        XCTAssertTrue(group.hasMore); XCTAssertFalse(group.loading); XCTAssertFalse(navigation.creatingThread)
        XCTAssertNil(navigation.error)
    }
    @MainActor func testProjectRowCreationRejectsDuplicatesAndStaleNavigationWithoutClearingSearchOnFailure() async throws {
        let store = try await seeded(), navigation = NavigationModel(store: store)
        try await store.write(["projects": [["id": "target", "title": "Target project"]]])
        await navigation.refresh(); navigation.selectedThreadID = "a"
        navigation.search = "Original filter"
        var finish: CheckedContinuation<String, Error>?, calls = 0
        let create: (String) async throws -> String = { project in
            XCTAssertEqual(project, "target"); calls += 1
            return try await withCheckedThrowingContinuation { finish = $0 }
        }
        let pending = Task { await navigation.createThread(projectID: "target", using: create) }
        for _ in 0..<100 { if finish != nil { break }; try await Task.sleep(for: .milliseconds(2)) }
        let continuation = try XCTUnwrap(finish)
        let duplicate = await navigation.createThread(projectID: "target", using: create)
        XCTAssertNil(duplicate); XCTAssertEqual(calls, 1); XCTAssertTrue(navigation.creatingThread)
        navigation.search = "Newer filter"; navigation.selectedThreadID = "b"
        try await store.write(["threads": [["id": "created", "projectId": "target", "title": "New conversation", "provider": "codex"]]])
        continuation.resume(returning: "created")
        let stale = await pending.value
        XCTAssertNil(stale); XCTAssertEqual(navigation.selectedThreadID, "b"); XCTAssertEqual(navigation.search, "Newer filter")
        XCTAssertFalse(navigation.creatingThread); XCTAssertNil(navigation.error)
        let groups = navigation.groups
        let failed = await navigation.createThread(projectID: "target") { _ in throw CodeError(message: "Project unavailable") }
        XCTAssertNil(failed); XCTAssertEqual(navigation.error, "Project unavailable")
        XCTAssertEqual(navigation.search, "Newer filter"); XCTAssertEqual(navigation.selectedThreadID, "b")
        XCTAssertTrue(navigation.groups.elementsEqual(groups, by: { $0 === $1 }))
        XCTAssertFalse(navigation.creatingThread)
    }
    @MainActor func testProjectSwitchKeepsItsScopeWhenADelayedSearchStarts() async throws {
        let store = try await HistoryStore(path: ":memory:")
        try await store.write(["projects": [["id": "a", "title": "First"], ["id": "b", "title": "Second"]], "threads": [
            ["id": "ta", "projectId": "a", "title": "Work in first", "provider": "codex"],
            ["id": "tb", "projectId": "b", "title": "Work in second", "provider": "claude"],
        ]])
        let navigation = NavigationModel(store: store)
        await navigation.refresh()
        let target = try XCTUnwrap(navigation.groups.first { $0.project.id == "b" }?.project)
        for scope in [Optional(target), nil] {
            let entered = DispatchSemaphore(value: 0), release = DispatchSemaphore(value: 0)
            let held = Task.detached { await store.holdForRaceTest(entered: entered, release: release) }
            defer { release.signal() }
            XCTAssertEqual(entered.wait(timeout: .now() + 2), .success)
            let switching = Task { await navigation.refresh(project: scope) }
            for _ in 0..<100 { if navigation.isLoading { break }; try await Task.sleep(for: .milliseconds(2)) }
            XCTAssertTrue(navigation.isLoading)
            XCTAssertEqual(navigation.selectedProject?.id, scope?.id, "Project intent must update before a query finishes")
            XCTAssertTrue(navigation.groups.allSatisfy { $0.project.id == scope?.id }, "Previous project rows must not remain actionable under the new scope")
            navigation.search = "Work"
            var startedSearch = false
            let searching = Task { startedSearch = true; await navigation.searchThreads() }
            for _ in 0..<100 { if startedSearch { break }; try await Task.sleep(for: .milliseconds(2)) }
            release.signal(); await held.value; await switching.value; await searching.value
            XCTAssertEqual(navigation.selectedProject?.id, scope?.id)
            XCTAssertEqual(navigation.groups.map(\.project.id), scope == nil ? ["a", "b"] : ["b"])
            XCTAssertEqual(navigation.groups.flatMap { $0.threads.map(\.thread.id) }, scope == nil ? ["ta", "tb"] : ["tb"])
            XCTAssertEqual(Set(navigation.searchResults.map(\.id)), scope == nil ? ["ta", "tb"] : ["tb"])
            XCTAssertTrue(navigation.searchResultsCurrent); XCTAssertFalse(navigation.searching); XCTAssertNil(navigation.searchError)
            XCTAssertFalse(navigation.isLoading); XCTAssertNil(navigation.error)
        }
    }
    @MainActor func testDelayedCreationDoesNotDuplicateOrReplaceANewerSelection() async throws {
        let store = try await seeded(), navigation = NavigationModel(store: store)
        await navigation.refresh(); navigation.selectedThreadID = "a"
        var finish: CheckedContinuation<String, Error>?
        var calls = 0
        let create: (String) async throws -> String = { project in
            XCTAssertEqual(project, "p"); calls += 1
            return try await withCheckedThrowingContinuation { finish = $0 }
        }
        let pending = Task { await navigation.createThread(using: create) }
        for _ in 0..<100 { if finish != nil { break }; try await Task.sleep(for: .milliseconds(2)) }
        let continuation = try XCTUnwrap(finish)
        XCTAssertTrue(navigation.creatingThread)
        let duplicate = await navigation.createThread(using: create)
        XCTAssertNil(duplicate); XCTAssertEqual(calls, 1)
        navigation.selectedThreadID = "b"
        try await store.write(["threads": [["id": "new", "projectId": "p", "title": "New conversation", "provider": "codex"]]])
        continuation.resume(returning: "new")
        let result = await pending.value
        XCTAssertNil(result); XCTAssertEqual(navigation.selectedThreadID, "b")
        XCTAssertFalse(navigation.creatingThread)
        let failed = await navigation.createThread { _ in throw CodeError(message: "Disconnected") }
        XCTAssertNil(failed); XCTAssertEqual(navigation.error, "Disconnected"); XCTAssertFalse(navigation.creatingThread)
        finish = nil
        let retry = Task { await navigation.createThread(using: create) }
        for _ in 0..<100 { if finish != nil { break }; try await Task.sleep(for: .milliseconds(2)) }
        let retryContinuation = try XCTUnwrap(finish)
        try await store.write(["threads": [["id": "retry", "projectId": "p", "title": "New conversation", "provider": "codex"]]])
        await navigation.refresh()
        retryContinuation.resume(returning: "retry")
        let retried = await retry.value
        XCTAssertEqual(retried, "retry", "A metadata refresh must not cancel the original navigation intent")
        XCTAssertEqual(navigation.selectedThreadID, "retry")
        XCTAssertNil(navigation.error); XCTAssertFalse(navigation.creatingThread)
    }
}

extension HistoryStore {
    func holdForRaceTest(entered: DispatchSemaphore, release: DispatchSemaphore) {
        entered.signal(); _ = release.wait(timeout: .now() + 2)
    }
}
