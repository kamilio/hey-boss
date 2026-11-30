import XCTest
@testable import HeyCode

final class SelectedHistoryTests: XCTestCase {
    private func fixture() async throws -> (HistoryStore, NativeAgentExecution, URL) {
        let package = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let directory = package.appendingPathComponent(".build/selected-history-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        for (source, target) in [("history-agent.rb", "hey-boss"), ("native-agent.rb", "native-agent.rb")] {
            try FileManager.default.copyItem(at: package.appendingPathComponent("Tests/Fixtures/\(source)"), to: directory.appendingPathComponent(target))
        }
        let executable = directory.appendingPathComponent("hey-boss")
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: executable.path)
        let store = try await HistoryStore(path: directory.appendingPathComponent("history.sqlite").path)
        return (store, NativeAgentExecution(store: store, executable: executable), directory)
    }
    private func append(_ messages: [String], to file: URL) throws {
        var bytes = Data()
        for text in messages {
            bytes.append(try JSONSerialization.data(withJSONObject: ["type": "response_item", "payload": ["type": "message", "role": "assistant", "content": [["type": "output_text", "text": text]]]]))
            bytes.append(10)
        }
        let handle = try FileHandle(forWritingTo: file)
        defer { try? handle.close() }
        try handle.seekToEnd(); try handle.write(contentsOf: bytes)
    }
    private func seed(_ store: HistoryStore, execution: NativeAgentExecution, directory: URL, remote: Bool, delay: Double = 0) async throws -> (String, URL) {
        let name = remote ? "remote" : "local", file = directory.appendingPathComponent("\(name).jsonl")
        try (JSONSerialization.data(withJSONObject: ["type": "session_meta", "payload": ["id": name, "cwd": "/project"]]) + Data([10])).write(to: file)
        try append(["\(name) saved history"], to: file)
        if !remote {
            let result = try await store.json(["op": "import", "provider": "codex", "path": file.path])
            return (try XCTUnwrap(result["threadId"] as? String), file)
        }
        let path = "/owner/remote.jsonl"
        try JSONSerialization.data(withJSONObject: ["remote-node": ["read_delay": delay, "sources": [["provider": "codex", "path": path, "file": file.path]]]]).write(to: directory.appendingPathComponent("history.json"))
        let response = try await execution.run(["agent", "history", "--host", "remote-node", "read"], input: ["provider": "codex", "path": path, "length": 0])
        var request = try XCTUnwrap(response["source"] as? [String: Any])
        let bytes = try Data(contentsOf: file)
        request["op"] = "applyImport"; request["nodeId"] = "remote-node"; request["offset"] = 0
        request["anchor"] = ""; request["data"] = bytes.base64EncodedString(); request["observedLength"] = bytes.count
        let result = try await store.json(request)
        return (try XCTUnwrap(result["threadId"] as? String), file)
    }
    private func calls(_ directory: URL) throws -> [[String: Any]] {
        let path = directory.appendingPathComponent("calls.jsonl")
        guard FileManager.default.fileExists(atPath: path.path) else { return [] }
        return try Data(contentsOf: path).split(separator: 10).map { try XCTUnwrap(JSONSerialization.jsonObject(with: Data($0)) as? [String: Any]) }
    }
    private func assertWatching(_ snapshot: ExecutionSnapshot?, more: Bool = false, file: StaticString = #filePath, line: UInt = #line) throws {
        let snapshot = try XCTUnwrap(snapshot, file: file, line: line)
        XCTAssertEqual(snapshot.hasMore, more, file: file, line: line)
        XCTAssertFalse(snapshot.active, file: file, line: line)
        XCTAssertFalse(snapshot.ownerAlive, file: file, line: line)
        XCTAssertFalse(snapshot.canSetGoal, file: file, line: line)
        XCTAssertFalse(snapshot.canResume, file: file, line: line)
        XCTAssertTrue(snapshot.requests.isEmpty, file: file, line: line)
        XCTAssertNil(snapshot.error, file: file, line: line)
    }
    func testRefreshReadsLocalAndRemoteAppendsWithoutDiscoveryOrExecution() async throws {
        for remote in [false, true] {
            let (store, execution, directory) = try await fixture(); defer { try? FileManager.default.removeItem(at: directory) }
            let (id, file) = try await seed(store, execution: execution, directory: directory, remote: remote)
            await execution.stopHistorySynchronization()
            try? FileManager.default.removeItem(at: directory.appendingPathComponent("calls.jsonl"))
            try append(["New external response"], to: file)
            try assertWatching(try await execution.refresh(id))
            let page: TranscriptPage = try await store.call(["op": "messages", "threadId": id])
            XCTAssertEqual(page.items.last?.text, "New external response")
            XCTAssertEqual(page.items.count, 2)
            let binding = try await store.json(["op": "threadExecution", "threadId": id])
            XCTAssertTrue(binding["execution"] is NSNull)
            let requests = try calls(directory)
            if remote {
                XCTAssertTrue(requests.contains { ($0["input"] as? [String: Any])?["length"] as? Int == 0 })
                XCTAssertTrue(requests.contains { (($0["input"] as? [String: Any])?["length"] as? Int ?? 0) > 0 })
                XCTAssertTrue(requests.allSatisfy { $0["args"] as? [String] == ["agent", "history", "--host", "remote-node", "read"] })
            } else { XCTAssertTrue(requests.isEmpty, "Local history must stay in the Rust file importer") }
        }
    }
    func testUnchangedRefreshUsesOnlyRemoteMetadataAndPreservesMessageRevisions() async throws {
        for remote in [false, true] {
            let (store, execution, directory) = try await fixture(); defer { try? FileManager.default.removeItem(at: directory) }
            let (id, _) = try await seed(store, execution: execution, directory: directory, remote: remote)
            try? FileManager.default.removeItem(at: directory.appendingPathComponent("calls.jsonl"))
            let before: TranscriptPage = try await store.call(["op": "messages", "threadId": id])
            try assertWatching(try await execution.refresh(id))
            let after: TranscriptPage = try await store.call(["op": "messages", "threadId": id])
            XCTAssertEqual(before.items, after.items)
            let state = await execution.history
            XCTAssertFalse(state.changed)
            XCTAssertTrue(state.workers.isEmpty)
            let requests = try calls(directory)
            XCTAssertEqual(requests.count, remote ? 1 : 0)
            XCTAssertTrue(requests.allSatisfy { ($0["input"] as? [String: Any])?["length"] as? Int == 0 })
        }
    }
    func testSelectedBacklogYieldsBoundedSlicesAndEventuallyCatchesUp() async throws {
        for remote in [false, true] {
            let (store, execution, directory) = try await fixture(); defer { try? FileManager.default.removeItem(at: directory) }
            let (id, file) = try await seed(store, execution: execution, directory: directory, remote: remote)
            try append((0..<2200).map { "Backlog \($0)" }, to: file)
            try assertWatching(try await execution.refresh(id), more: true)
            let first: StoreStats = try await store.call(["op": "stats"])
            XCTAssertGreaterThan(first.messages, 1)
            XCTAssertLessThanOrEqual(first.messages, remote ? 1025 : 129)
            var complete = false
            for _ in 0..<25 {
                let snapshot = try await execution.refresh(id)
                if snapshot?.hasMore == false { complete = true; break }
            }
            XCTAssertTrue(complete)
            let final: StoreStats = try await store.call(["op": "stats"])
            XCTAssertEqual(final.messages, 2201)
            let requests = try calls(directory)
            XCTAssertTrue(requests.allSatisfy { ($0["args"] as? [String])?[1] == "history" })
            XCTAssertTrue(requests.allSatisfy { (($0["input"] as? [String: Any])?["length"] as? Int ?? 0) <= 1024 * 1024 })
        }
    }
    @MainActor func testSelectedChatsKeepPollingAfterUnchangedLocalAndRemoteHistory() async throws {
        let (store, execution, directory) = try await fixture(); defer { try? FileManager.default.removeItem(at: directory) }
        let (localID, localFile) = try await seed(store, execution: execution, directory: directory, remote: false)
        let (remoteID, remoteFile) = try await seed(store, execution: execution, directory: directory, remote: true)
        await execution.stopHistorySynchronization()
        let local = ConversationModel(store: store), remote = ConversationModel(store: store)
        defer { local.suspendExecutionPolling(); remote.suspendExecutionPolling() }
        await local.open(localID); local.connectExecution(execution)
        await remote.open(remoteID); remote.connectExecution(execution)
        try assertWatching(try await execution.refresh(localID)); try assertWatching(try await execution.refresh(remoteID))
        try await Task.sleep(for: .milliseconds(100))
        try append(["Local live append"], to: localFile); try append(["Remote live append"], to: remoteFile)
        let deadline = ContinuousClock.now.advanced(by: .seconds(8))
        while !local.items.contains(where: { $0.text == "Local live append" }) || !remote.items.contains(where: { $0.text == "Remote live append" }) {
            guard ContinuousClock.now < deadline else { XCTFail("Selected chats stopped watching their source after an unchanged refresh"); break }
            try await Task.sleep(for: .milliseconds(25))
        }
        XCTAssertFalse(local.active); XCTAssertFalse(remote.active)
        XCTAssertFalse(local.nativeGoalAvailable); XCTAssertFalse(remote.nativeGoalAvailable)
        let state = await execution.history
        XCTAssertTrue(state.workers.isEmpty, "Selected history must not depend on the global discovery loop")
        XCTAssertTrue(try calls(directory).allSatisfy { ($0["args"] as? [String])?[1] == "history" })
    }
    @MainActor func testSlowPreviousChatRefreshCannotReplaceSelectionOrDraft() async throws {
        let (store, execution, directory) = try await fixture(); defer { try? FileManager.default.removeItem(at: directory) }
        let (localID, _) = try await seed(store, execution: execution, directory: directory, remote: false)
        let (remoteID, remoteFile) = try await seed(store, execution: execution, directory: directory, remote: true, delay: 0.25)
        try append(["Late remote response"], to: remoteFile)
        try FileManager.default.removeItem(at: directory.appendingPathComponent("calls.jsonl"))
        let model = ConversationModel(store: store)
        defer { model.suspendExecutionPolling() }
        await model.open(remoteID); model.connectExecution(execution)
        for _ in 0..<100 {
            if !(try calls(directory)).isEmpty { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertFalse(try calls(directory).isEmpty)
        await model.open(localID); model.draft = "Draft in the new chat"
        for _ in 0..<150 {
            if await execution.history.sources.isEmpty { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertEqual(model.thread?.id, localID)
        XCTAssertEqual(model.draft, "Draft in the new chat")
        XCTAssertEqual(model.items.map(\.text), ["local saved history"])
        let remote: TranscriptPage = try await store.call(["op": "messages", "threadId": remoteID])
        XCTAssertEqual(remote.items.last?.text, "Late remote response")
        try await model.flushDrafts()
    }
}
