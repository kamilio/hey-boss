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
        let execution = NativeAgentExecution(store: store, executable: executable)
        await execution.updateHistoryOwners([["node_id": "viewer-node", "local": true]])
        return (store, execution, directory)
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
    private func seed(_ store: HistoryStore, execution: NativeAgentExecution, directory: URL, remote: Bool, delay: Double = 0, name: String? = nil) async throws -> (String, URL) {
        let name = name ?? (remote ? "remote" : "local"), file = directory.appendingPathComponent("\(name).jsonl")
        try (JSONSerialization.data(withJSONObject: ["type": "session_meta", "payload": ["id": name, "cwd": "/project"]]) + Data([10])).write(to: file)
        try append(["\(name) saved history"], to: file)
        if !remote {
            let result = try await store.json(["op": "import", "provider": "codex", "path": file.path, "ownerNodeId": "viewer-node"])
            return (try XCTUnwrap(result["threadId"] as? String), file)
        }
        let path = "/owner/\(name).jsonl", configuration = directory.appendingPathComponent("history.json")
        var sources: [[String: Any]] = []
        if let data = try? Data(contentsOf: configuration), let config = try JSONSerialization.jsonObject(with: data) as? [String: [String: Any]] {
            sources = config["remote-node"]?["sources"] as? [[String: Any]] ?? []
        }
        sources.append(["provider": "codex", "path": path, "file": file.path])
        try JSONSerialization.data(withJSONObject: ["remote-node": ["read_delay": delay, "sources": sources]]).write(to: configuration)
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
    func testRefreshingConfiguredTargetsDoesNotDiscoverOrIndexOtherSessions() async throws {
        let (store, execution, directory) = try await fixture(); defer { try? FileManager.default.removeItem(at: directory) }
        try JSONSerialization.data(withJSONObject: ["ok": true, "targets": [
            ["id": "project", "host": "local", "node_id": "viewer-node", "cwd": "/project", "local": true]
        ]]).write(to: directory.appendingPathComponent("targets.json"))
        try JSONSerialization.data(withJSONObject: ["local": ["error": "History must not be scanned"]]).write(to: directory.appendingPathComponent("history.json"))
        _ = try await execution.synchronizeTargets()
        await execution.stopHistorySynchronization()
        let stats: StoreStats = try await store.call(["op": "stats"])
        XCTAssertEqual(stats.threads, 0); XCTAssertEqual(stats.messages, 0)
        XCTAssertEqual(try calls(directory).compactMap { $0["args"] as? [String] }, [["agent", "targets"]])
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
    func testNativeChildRefreshesItsImportedSourceAndKeepsParentControlsReadOnly() async throws {
        for remote in [false, true] {
            let (store, execution, directory) = try await fixture(); defer { try? FileManager.default.removeItem(at: directory) }
            let node = remote ? "remote-node" : "viewer-node"
            _ = try await store.json(["op": "executionTargets", "items": [["id": "project", "host": remote ? node : "local", "node_id": node, "cwd": "/project"]]])
            try await store.write(["threads": [["id": "parent", "projectId": "project", "title": "Parent", "provider": "codex"]]])
            _ = try await store.json(["op": "bindExecution", "threadId": "parent", "session": "native-parent"])
            let response: [String: Any] = ["session": "native-parent", "phase": "ready", "cursor": 2,
                "state": ["provider": "codex", "session": ["provider": "codex", "id": "provider-parent"], "turn": "parent-turn", "pending_requests": []],
                "events": [["sequence": 1, "event": ["Session": ["provider": "codex", "id": "provider-parent"]]], ["sequence": 2, "event": ["Subagent": ["id": "child", "parent_id": "provider-parent", "title": "Child", "status": "running"]]]]]
            _ = try await store.json(["op": "applyExecutionEvents", "threadId": "parent", "response": response])
            try JSONSerialization.data(withJSONObject: response).write(to: directory.appendingPathComponent("response.json"))
            let (id, file) = try await seed(store, execution: execution, directory: directory, remote: remote, name: "child")
            let owner = try await store.json(["op": "threadExecution", "threadId": id])
            XCTAssertEqual(owner["ownerThreadId"] as? String, "parent")
            try append((0..<1100).map { "Child append \($0)" }, to: file)
            let refreshed = try await execution.refresh(id), snapshot = try XCTUnwrap(refreshed)
            XCTAssertTrue(snapshot.hasMore, "The child backlog must continue even when the parent journal is caught up")
            XCTAssertFalse(snapshot.canSetGoal); XCTAssertFalse(snapshot.canResume); XCTAssertTrue(snapshot.requests.isEmpty)
            let page: TranscriptPage = try await store.call(["op": "messages", "threadId": id])
            XCTAssertTrue(page.items.contains { $0.text.hasPrefix("Child append") })
            XCTAssertTrue(try calls(directory).contains { $0["args"] as? [String] == ["agent", "session", "--host", node, "--session", "native-parent", "events"] })
            XCTAssertFalse(try calls(directory).contains { ["start", "prompt", "goal", "stop"].contains(($0["args"] as? [String])?.last ?? "") })
        }
    }
    @MainActor func testPollingRecoversWithoutNewMessagesAndPreservesOtherErrors() async throws {
        for remote in [false, true] {
            let (store, execution, directory) = try await fixture(); defer { try? FileManager.default.removeItem(at: directory) }
            let (id, file) = try await seed(store, execution: execution, directory: directory, remote: remote)
            let hidden = file.appendingPathExtension("offline")
            try FileManager.default.moveItem(at: file, to: hidden)
            let model = ConversationModel(store: store)
            defer { model.suspendExecutionPolling() }
            await model.open(id); model.connectExecution(execution)
            for _ in 0..<100 {
                if model.error != nil { break }
                try await Task.sleep(for: .milliseconds(20))
            }
            XCTAssertNotNil(model.error)
            try FileManager.default.moveItem(at: hidden, to: file)
            let deadline = ContinuousClock.now.advanced(by: .seconds(7))
            while model.error != nil && ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(25)) }
            XCTAssertNil(model.error, "A healthy unchanged source must clear its own polling failure")
            XCTAssertEqual(model.items.count, 1)
            model.error = "A different operation failed"
            let requestCount = try calls(directory).count
            if remote {
                let next = ContinuousClock.now.advanced(by: .seconds(7))
                while try calls(directory).count == requestCount && ContinuousClock.now < next { try await Task.sleep(for: .milliseconds(25)) }
                try await Task.sleep(for: .milliseconds(100))
            } else { try await Task.sleep(for: .milliseconds(5200)) }
            XCTAssertEqual(model.error, "A different operation failed", "Polling recovery must not dismiss unrelated errors")
        }
    }
    func testCancelledSelectedReadsDoNotAccumulateAndJoinedReadersStayIndependent() async throws {
        let (store, execution, directory) = try await fixture(); defer { try? FileManager.default.removeItem(at: directory) }
        var ids: [String] = []
        for index in 0..<6 {
            ids.append(try await seed(store, execution: execution, directory: directory, remote: true, name: "slow-\(index)").0)
        }
        let configuration = directory.appendingPathComponent("history.json")
        var config = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: configuration)) as? [String: [String: Any]])
        config["remote-node"]?["read_delay"] = 2
        try JSONSerialization.data(withJSONObject: config).write(to: configuration)
        try FileManager.default.removeItem(at: directory.appendingPathComponent("calls.jsonl"))
        var peak = 0, cancelled = 0, longest = Duration.zero
        for (index, id) in ids.enumerated() {
            let task = Task { try await execution.refresh(id) }
            for _ in 0..<100 {
                if try calls(directory).count > index { break }
                try await Task.sleep(for: .milliseconds(10))
            }
            XCTAssertGreaterThan(try calls(directory).count, index)
            peak = max(peak, await execution.history.sources.count)
            let start = ContinuousClock.now; task.cancel()
            do { _ = try await task.value; XCTFail("Canceled selected history kept reading") }
            catch is CancellationError { cancelled += 1 }
            longest = max(longest, start.duration(to: .now))
            let state = await execution.history
            XCTAssertTrue(state.sources.isEmpty)
        }
        XCTAssertEqual(cancelled, 6); XCTAssertLessThanOrEqual(peak, 1); XCTAssertLessThan(longest, .milliseconds(500))
        print("SELECTED_HISTORY_CANCELLATION peak_sources=\(peak) cancelled=\(cancelled) max_cancel_duration=\(longest)")
        config["remote-node"]?["read_delay"] = 0.2
        try JSONSerialization.data(withJSONObject: config).write(to: configuration)
        let first = Task { try await execution.refresh(ids[0]) }
        for _ in 0..<100 {
            if try calls(directory).count > 6 { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        let joined = Task { try await execution.refresh(ids[0]) }
        try await Task.sleep(for: .milliseconds(20)); joined.cancel()
        try assertWatching(try await first.value)
        _ = try await joined.value
        XCTAssertEqual(try calls(directory).count, 7, "Canceling a joined reader must not stop or repeat the creator's read")
    }
    func testCancellingBoundStatusReadLeavesDurablePromptDeliveryIntact() async throws {
        let (store, execution, directory) = try await fixture(); defer { try? FileManager.default.removeItem(at: directory) }
        let script = """
        #!/usr/bin/ruby
        if ['events', 'prompt'].include?(ARGV.last)
          File.write(File.join(__dir__, ARGV.last + '-started'), 'started')
          sleep 2
        end
        load File.join(__dir__, 'native-agent.rb')
        """
        try script.write(to: directory.appendingPathComponent("hey-boss"), atomically: false, encoding: .utf8)
        _ = try await store.json(["op": "executionTargets", "items": [["id": "project", "host": "local", "node_id": "viewer-node", "cwd": "/project"]]])
        try await store.write(["threads": [["id": "bound", "projectId": "project", "title": "Bound", "provider": "codex"]]])
        let result = try await store.json(["op": "bindExecution", "threadId": "bound", "session": "native-bound"])
        let binding = try XCTUnwrap(result["execution"] as? [String: Any])
        let read = Task { try await execution.refresh("bound") }
        for _ in 0..<100 {
            if FileManager.default.fileExists(atPath: directory.appendingPathComponent("events-started").path) { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertTrue(FileManager.default.fileExists(atPath: directory.appendingPathComponent("events-started").path))
        let start = ContinuousClock.now; read.cancel()
        do { _ = try await read.value; XCTFail("Canceled status read stayed alive") } catch is CancellationError {}
        XCTAssertLessThan(start.duration(to: .now), .milliseconds(500))
        let send = Task { try await execution.mutate("bound", execution: binding, action: "prompt", payload: ["text": "Keep durable delivery"]) }
        for _ in 0..<100 {
            if FileManager.default.fileExists(atPath: directory.appendingPathComponent("prompt-started").path) { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertTrue(FileManager.default.fileExists(atPath: directory.appendingPathComponent("prompt-started").path))
        send.cancel()
        do { _ = try await send.value; XCTFail("Canceled caller should leave receipt recording to recovery") } catch is CancellationError {}
        let pending = try await store.json(["op": "executionCommands", "threadId": "bound"])
        XCTAssertEqual((pending["commands"] as? [Any])?.count, 1)
        _ = try await execution.reconcilePending()
        let requests = try calls(directory)
        XCTAssertEqual(requests.filter { ($0["args"] as? [String])?.last == "prompt" }.count, 1)
        XCTAssertFalse(requests.contains { ["stop", "interrupt"].contains(($0["args"] as? [String])?.last ?? "") })
        let commands = try await store.json(["op": "executionCommands", "threadId": "bound"])
        XCTAssertEqual((commands["commands"] as? [Any])?.count, 0)
    }
    @MainActor func testRapidReturnToChatRetriesCancelledRefreshAndKeepsWatching() async throws {
        let (store, execution, directory) = try await fixture(); defer { try? FileManager.default.removeItem(at: directory) }
        let (remoteID, remoteFile) = try await seed(store, execution: execution, directory: directory, remote: true)
        let (localID, _) = try await seed(store, execution: execution, directory: directory, remote: false)
        let lookup = try await store.json(["op": "importSource", "threadId": remoteID])
        let source = try XCTUnwrap(lookup["source"] as? [String: Any])
        // A healthy caller must also retry a canceled source owned by background discovery.
        let background = await execution.delayedSourceForCancellationTest(source)
        background.cancel()
        try assertWatching(try await execution.refresh(remoteID))
        let delayed = await execution.delayedSourceForCancellationTest(source)
        let model = ConversationModel(store: store)
        defer { model.suspendExecutionPolling() }
        await model.open(remoteID); model.connectExecution(execution)
        try await Task.sleep(for: .milliseconds(20))
        delayed.cancel()
        await model.open(localID); await model.open(remoteID)
        model.draft = "Keep this chat selected"
        try await Task.sleep(for: .milliseconds(500))
        try append(["Arrived after returning"], to: remoteFile)
        let deadline = ContinuousClock.now.advanced(by: .seconds(7))
        while !model.items.contains(where: { $0.text == "Arrived after returning" }) && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(25))
        }
        XCTAssertEqual(model.thread?.id, remoteID)
        XCTAssertEqual(model.draft, "Keep this chat selected")
        XCTAssertTrue(model.items.contains { $0.text == "Arrived after returning" }, "Joining the canceled earlier refresh must not permanently stop the new selection's poll")
        XCTAssertNil(model.error)
        try await model.flushDrafts()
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
        XCTAssertEqual(remote.items.last?.text, "remote saved history", "Switching chats should cancel the old read and preserve committed history")
        try await model.flushDrafts()
    }
}

private extension NativeAgentExecution {
    func delayedSourceForCancellationTest(_ source: [String: Any]) -> Task<Bool, Error> {
        let key = [source["nodeId"] as? String ?? "", source["provider"] as? String ?? "", source["path"] as? String ?? ""].joined(separator: "\0")
        let task = Task<Bool, Error> {
            defer { self.history.sources[key] = nil }
            // Keep the canceled source in the map until its simulated transport unwinds.
            await withCheckedContinuation { continuation in
                DispatchQueue.global().asyncAfter(deadline: .now() + 0.3) { continuation.resume() }
            }
            try Task.checkCancellation()
            return false
        }
        history.sources[key] = task
        return task
    }
}
