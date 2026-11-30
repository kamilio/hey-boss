import XCTest
@testable import HeyCode

final class HistorySynchronizationTests: XCTestCase {
    private func fixture() async throws -> (HistoryStore, NativeAgentExecution, URL) {
        let package = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let directory = package.appendingPathComponent(".build/history-sync-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        for (source, target) in [("history-agent.rb", "hey-boss"), ("native-agent.rb", "native-agent.rb")] {
            try FileManager.default.copyItem(at: package.appendingPathComponent("Tests/Fixtures/\(source)"), to: directory.appendingPathComponent(target))
        }
        let executable = directory.appendingPathComponent("hey-boss")
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: executable.path)
        let store = try await HistoryStore(path: directory.appendingPathComponent("history.sqlite").path)
        return (store, NativeAgentExecution(store: store, executable: executable), directory)
    }
    private func publish(_ value: [String: Any], to directory: URL) throws {
        try JSONSerialization.data(withJSONObject: value).write(to: directory.appendingPathComponent("history.json"))
    }
    private func log(_ directory: URL, name: String, id: String, messages: [String]) throws -> URL {
        let file = directory.appendingPathComponent(name)
        var records: [[String: Any]] = [["type": "session_meta", "payload": ["id": id, "cwd": "/project"]]]
        records += messages.map { ["type": "response_item", "payload": ["type": "message", "role": "assistant", "content": [["type": "output_text", "text": $0]]]] }
        var bytes = Data()
        for record in records { bytes.append(try JSONSerialization.data(withJSONObject: record)); bytes.append(10) }
        try bytes.write(to: file); return file
    }
    private func source(_ file: URL, path: String = "/owner/shared.jsonl") -> [String: Any] { ["provider": "codex", "path": path, "file": file.path] }
    private func calls(_ directory: URL) throws -> [[String: Any]] {
        let file = directory.appendingPathComponent("calls.jsonl")
        guard FileManager.default.fileExists(atPath: file.path) else { return [] }
        return try Data(contentsOf: file).split(separator: 10).map { try XCTUnwrap(JSONSerialization.jsonObject(with: Data($0)) as? [String: Any]) }
    }
    private func pump(_ execution: NativeAgentExecution, until condition: () async throws -> Bool) async throws {
        var lastError: String?
        for _ in 0..<1000 {
            let update = await execution.synchronizeHistory(); lastError = update.error ?? lastError
            if try await condition() { return }
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTFail("History synchronization did not finish: \(lastError ?? "no owner error")")
    }
    private func settle(_ execution: NativeAgentExecution) async throws {
        for _ in 0..<200 {
            if await execution.history.sources.isEmpty { return }
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTFail("History source did not settle")
    }
    private func imported(_ store: HistoryStore, execution: NativeAgentExecution, node: String, path: String = "/owner/shared.jsonl") async throws -> String {
        let response = try await execution.run(["agent", "history", "--host", node, "read"], input: ["provider": "codex", "path": path, "length": 0])
        var request = try XCTUnwrap(response["source"] as? [String: Any]); request["op"] = "prepareImport"; request["nodeId"] = node
        let result = try await store.json(request)
        return try XCTUnwrap(result["threadId"] as? String)
    }
    func testOwnerHistoryKeepsRemoteIdentityDistinctAndUsesLocalRustImporter() async throws {
        let (store, execution, directory) = try await fixture(); defer { try? FileManager.default.removeItem(at: directory) }
        let local = try log(directory, name: "local.jsonl", id: "same-provider-session", messages: ["Local history"])
        let remote = try log(directory, name: "remote.jsonl", id: "same-provider-session", messages: ["Remote history"])
        var remoteSource = source(remote); remoteSource["device"] = UInt64.max; remoteSource["inode"] = UInt64.max - 1
        try publish(["local": ["sources": [source(local, path: local.path)]], "remote-node": ["sources": [remoteSource]]], to: directory)
        await execution.updateHistoryOwners([["node_id": "viewer-node", "local": true, "available": true], ["node_id": "remote-node", "available": true], ["node_id": "offline-node", "available": false]])
        try await pump(execution) { let stats: StoreStats = try await store.call(["op": "stats"]); return stats.messages == 2 }
        try await settle(execution)
        await execution.stopHistorySynchronization()
        let remoteID = try await imported(store, execution: execution, node: "remote-node")
        XCTAssertNotEqual(remoteID, "codex:same-provider-session")
        let localPage: TranscriptPage = try await store.call(["op": "messages", "threadId": "codex:same-provider-session"])
        let remotePage: TranscriptPage = try await store.call(["op": "messages", "threadId": remoteID])
        XCTAssertEqual(localPage.items.map(\.text), ["Local history"])
        XCTAssertEqual(remotePage.items.map(\.text), ["Remote history"])
        let invocations = try calls(directory).compactMap { $0["args"] as? [String] }
        XCTAssertFalse(invocations.contains { $0.contains("viewer-node") })
        XCTAssertFalse(invocations.contains { $0.contains("offline-node") })
        XCTAssertFalse(invocations.contains { $0.contains("local") && $0.last == "read" }, "Local history should use the bounded Rust file importer")
    }
    func testLargeSplitRecordAndBacklogYieldToOtherSourcesWithoutLosingBytes() async throws {
        let (store, execution, directory) = try await fixture(); defer { try? FileManager.default.removeItem(at: directory) }
        let large = try log(directory, name: "large.jsonl", id: "large", messages: [String(repeating: "z", count: 2_300_000)] + (0..<2200).map { "Backlog \($0)" })
        let small = try log(directory, name: "small.jsonl", id: "small", messages: ["Small source is ready"])
        try publish(["local": ["sources": []], "remote-node": ["sources": [source(large), source(small, path: "/owner/small.jsonl")]]], to: directory)
        await execution.updateHistoryOwners([["node_id": "viewer-node", "local": true], ["node_id": "remote-node", "available": true]])
        try await pump(execution) { let stats: StoreStats = try await store.call(["op": "stats"]); return stats.messages == 2202 }
        try await settle(execution)
        await execution.stopHistorySynchronization()
        let id = try await imported(store, execution: execution, node: "remote-node")
        let lookup = try await store.json(["op": "importSource", "threadId": id])
        let saved = try XCTUnwrap(lookup["source"] as? [String: Any])
        XCTAssertEqual(saved["offset"] as? Int, try Data(contentsOf: large).count)
        let reads = try calls(directory).filter { ($0["args"] as? [String])?.last == "read" }.compactMap { $0["input"] as? [String: Any] }
        XCTAssertTrue(reads.allSatisfy { ($0["length"] as? Int ?? 0) <= 1024 * 1024 })
        let bigOffsets = reads.filter { $0["path"] as? String == "/owner/shared.jsonl" && ($0["length"] as? Int ?? 0) > 0 }.compactMap { $0["offset"] as? Int }
        XCTAssertEqual(Array(bigOffsets.prefix(3)), [0, 1024 * 1024, 2 * 1024 * 1024], "A split multi-megabyte record must not restart each chunk")
        let smallRead = try XCTUnwrap(reads.firstIndex { $0["path"] as? String == "/owner/small.jsonl" })
        XCTAssertTrue(reads.dropFirst(smallRead + 1).contains { $0["path"] as? String == "/owner/shared.jsonl" && ($0["length"] as? Int ?? 0) > 0 }, "Backfill must yield to the next source before completing")
    }
    func testFreshBindingFlushesRemoteAppendAndPreservesExactOwnerPath() async throws {
        let (store, execution, directory) = try await fixture(); defer { try? FileManager.default.removeItem(at: directory) }
        let file = try log(directory, name: "remote.jsonl", id: "bound-source", messages: ["Before append"])
        try publish(["local": ["sources": []], "remote-node": ["sources": [source(file)]]], to: directory)
        await execution.updateHistoryOwners([["node_id": "viewer-node", "local": true], ["node_id": "remote-node"]])
        try await pump(execution) { let stats: StoreStats = try await store.call(["op": "stats"]); return stats.messages == 1 }
        try await settle(execution)
        await execution.stopHistorySynchronization()
        let id = try await imported(store, execution: execution, node: "remote-node")
        let append = try JSONSerialization.data(withJSONObject: ["type": "response_item", "payload": ["type": "message", "role": "assistant", "content": [["type": "output_text", "text": "Before takeover"]]]]) + Data([10])
        let handle = try FileHandle(forWritingTo: file); try handle.seekToEnd(); try handle.write(contentsOf: append); try handle.close()
        let binding = try await execution.binding(id, create: true)
        XCTAssertEqual(binding?["nodeId"] as? String, "remote-node")
        let launch = binding?["launch"] as? [String: Any], resume = launch?["resume"] as? [String: Any]
        XCTAssertEqual(resume?["id"] as? String, "bound-source")
        let sourceLookup = try await store.json(["op": "importSource", "threadId": id])
        XCTAssertEqual((sourceLookup["source"] as? [String: Any])?["path"] as? String, "/owner/shared.jsonl")
        let page: TranscriptPage = try await store.call(["op": "messages", "threadId": id])
        XCTAssertEqual(page.items.map(\.text), ["Before append", "Before takeover"])
    }
    func testIncompleteRemoteRecordPreventsBindingAndPreservesCommittedHistory() async throws {
        let (store, execution, directory) = try await fixture(); defer { try? FileManager.default.removeItem(at: directory) }
        let file = try log(directory, name: "partial.jsonl", id: "partial", messages: ["Committed"])
        let handle = try FileHandle(forWritingTo: file); try handle.seekToEnd(); try handle.write(contentsOf: Data("{\"type\":".utf8)); try handle.close()
        try publish(["local": ["sources": []], "remote-node": ["sources": [source(file)]]], to: directory)
        await execution.updateHistoryOwners([["node_id": "viewer-node", "local": true], ["node_id": "remote-node"]])
        try await pump(execution) { let stats: StoreStats = try await store.call(["op": "stats"]); return stats.messages == 1 }
        try await settle(execution)
        await execution.stopHistorySynchronization()
        let id = try await imported(store, execution: execution, node: "remote-node")
        do { _ = try await execution.binding(id, create: true); XCTFail("An incomplete provider log must not be taken over") }
        catch { XCTAssertTrue(error.localizedDescription.contains("incomplete")) }
        let binding = try await store.json(["op": "threadExecution", "threadId": id])
        XCTAssertTrue(binding["execution"] is NSNull)
        let page: TranscriptPage = try await store.call(["op": "messages", "threadId": id])
        XCTAssertEqual(page.items.map(\.text), ["Committed"])
    }
    func testSameSizeRemoteRewriteChecksSavedAnchorBeforeBinding() async throws {
        let (store, execution, directory) = try await fixture(); defer { try? FileManager.default.removeItem(at: directory) }
        let file = try log(directory, name: "rewritten.jsonl", id: "rewritten", messages: ["Before append"])
        try publish(["local": ["sources": []], "remote-node": ["sources": [source(file)]]], to: directory)
        await execution.updateHistoryOwners([["node_id": "viewer-node", "local": true], ["node_id": "remote-node"]])
        try await pump(execution) { let stats: StoreStats = try await store.call(["op": "stats"]); return stats.messages == 1 }
        try await settle(execution); await execution.stopHistorySynchronization()
        let id = try await imported(store, execution: execution, node: "remote-node")
        let before = try Data(contentsOf: file)
        let changed = Data(String(decoding: before, as: UTF8.self).replacingOccurrences(of: "Before append", with: "Edited append").utf8)
        XCTAssertEqual(before.count, changed.count)
        let handle = try FileHandle(forWritingTo: file); try handle.write(contentsOf: changed); try handle.close()
        do { _ = try await execution.binding(id, create: true); XCTFail("A changed saved anchor must prevent takeover") }
        catch { XCTAssertTrue(error.localizedDescription.contains("Anchor changed")) }
        let page: TranscriptPage = try await store.call(["op": "messages", "threadId": id])
        XCTAssertEqual(page.items.map(\.text), ["Before append"])
        let reads = try calls(directory).filter { ($0["args"] as? [String])?.last == "read" }.compactMap { $0["input"] as? [String: Any] }
        XCTAssertTrue(reads.contains { $0["offset"] as? Int == before.count && $0["length"] as? Int == 0 && ($0["anchor"] as? String)?.isEmpty == false })
    }
    func testSlowOwnerDoesNotBlockHealthyHistoryOrNativeCommandRecovery() async throws {
        let (store, execution, directory) = try await fixture(); defer { try? FileManager.default.removeItem(at: directory) }
        let slow = try log(directory, name: "slow.jsonl", id: "slow", messages: ["Slow"])
        let healthy = try log(directory, name: "healthy.jsonl", id: "healthy", messages: ["Healthy"])
        try publish(["local": ["sources": []], "a-slow": ["read_delay": 2, "sources": [source(slow)]], "b-healthy": ["sources": [source(healthy)]]], to: directory)
        await execution.updateHistoryOwners([["node_id": "viewer-node", "local": true], ["node_id": "a-slow"], ["node_id": "b-healthy"]])
        _ = try await store.json(["op": "executionTargets", "items": [["id": "native", "host": "remote", "node_id": "b-healthy", "cwd": "/native"]]])
        try await store.write(["threads": [["id": "native", "projectId": "native", "provider": "codex", "title": "Native"]]])
        _ = try await store.json(["op": "bindExecution", "threadId": "native", "session": "native-owner"])
        _ = try await store.json(["op": "enqueueExecution", "threadId": "native", "requestId": "pending", "action": "prompt", "payload": ["text": "Recover while importing"]])
        let start = ContinuousClock.now
        try await pump(execution) { let stats: StoreStats = try await store.call(["op": "stats"]); return stats.messages > 0 }
        _ = try await execution.reconcilePending()
        XCTAssertLessThan(start.duration(to: .now), .seconds(2))
        let commands = try await store.json(["op": "executionCommands", "threadId": "native"])
        XCTAssertEqual((commands["commands"] as? [Any])?.count, 0)
        await execution.stopHistorySynchronization()
        // Let in-flight fixture processes exit before removing their files.
        try await Task.sleep(for: .seconds(2))
    }
    func testExpiredDiscoveryRestartsAndLocalDiscoveryFailureDoesNotHideRemoteHistory() async throws {
        let (store, execution, directory) = try await fixture(); defer { try? FileManager.default.removeItem(at: directory) }
        let file = try log(directory, name: "reconnected.jsonl", id: "reconnected", messages: ["History after reconnect"])
        try publish(["local": ["error": "Provider directory is inaccessible"], "remote-node": ["expire_once": true, "sources": [source(file)]]], to: directory)
        await execution.updateHistoryOwners([["node_id": "remote-node", "available": true]])
        try await pump(execution) { let stats: StoreStats = try await store.call(["op": "stats"]); return stats.messages == 1 }
        try await settle(execution); await execution.stopHistorySynchronization()
        let pages = try calls(directory).filter { ($0["args"] as? [String]) == ["agent", "history", "--host", "remote-node", "list"] }.compactMap { $0["input"] as? [String: Any] }.filter { $0["provider"] as? String == "codex" }
        XCTAssertGreaterThanOrEqual(pages.count, 3)
        XCTAssertNil(pages.first?["cursor"])
        XCTAssertNotNil(pages[1]["cursor"])
        XCTAssertNil(pages[2]["cursor"], "Expired discovery must restart without clearing saved transcript cursors")
    }
}
