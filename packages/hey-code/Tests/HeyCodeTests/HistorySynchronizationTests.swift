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
    private func seedRemote(_ file: URL, store: HistoryStore, execution: NativeAgentExecution) async throws -> String {
        let response = try await execution.run(["agent", "history", "--host", "remote-node", "read"], input: ["provider": "codex", "path": "/owner/shared.jsonl", "length": 0])
        var request = try XCTUnwrap(response["source"] as? [String: Any])
        let data = try Data(contentsOf: file)
        request["op"] = "applyImport"; request["nodeId"] = "remote-node"; request["offset"] = 0
        request["anchor"] = ""; request["data"] = data.base64EncodedString(); request["observedLength"] = data.count
        let result = try await store.json(request)
        return try XCTUnwrap(result["threadId"] as? String)
    }
    func testStoppingDiscoveryDrainsLocalAndRemoteListProcesses() async throws {
        let (_, execution, directory) = try await fixture(); defer { try? FileManager.default.removeItem(at: directory) }
        let delayed: [String: Any] = ["empty_pages": 2, "list_delay": 1.5]
        try publish(["local": delayed, "remote-node": delayed], to: directory)
        await execution.updateHistoryOwners([["node_id": "viewer-node", "local": true], ["node_id": "remote-node"]])
        _ = await execution.synchronizeHistory()
        for _ in 0..<100 where try calls(directory).count < 2 { try await Task.sleep(for: .milliseconds(10)) }
        let requests = try calls(directory)
        XCTAssertEqual(requests.count, 2)
        let pids = try requests.map { try XCTUnwrap($0["pid"] as? Int32) }
        let workers = await execution.history.workers
        let start = ContinuousClock.now
        await execution.stopHistorySynchronization()
        XCTAssertLessThan(start.duration(to: .now), .milliseconds(500))
        let stopped = await execution.history
        XCTAssertTrue(stopped.workers.isEmpty)
        XCTAssertTrue(stopped.sources.isEmpty)
        for pid in pids {
            let alive = kill(pid, 0), failure = errno
            XCTAssertEqual(alive, -1); XCTAssertEqual(failure, ESRCH)
        }
        for task in workers.values { await task.value }
        XCTAssertEqual(try calls(directory).count, 2, "Stopping must not schedule the next provider or discovery page")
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
    func testLocalDiscoveryRecognizesNativeOwnerWithoutMergingAnotherMachine() async throws {
        let (store, execution, directory) = try await fixture(); defer { try? FileManager.default.removeItem(at: directory) }
        _ = try await store.json(["op": "executionTargets", "items": [["id": "native", "host": "local", "node_id": "viewer-node", "cwd": "/project", "local": true]]])
        try await store.write(["threads": [["id": "native-chat", "projectId": "native", "provider": "codex", "title": "Native chat"]], "messages": [["threadId": "native-chat", "id": "journal-message", "kind": "assistant", "text": "Native journal reply"]]])
        _ = try await store.json(["op": "bindExecution", "threadId": "native-chat", "session": "native-owner"])
        _ = try await store.json(["op": "applyExecutionEvents", "threadId": "native-chat", "response": ["session": "native-owner", "events": [], "cursor": 0, "phase": "ready", "state": ["provider": "codex", "session": ["provider": "codex", "id": "same-provider-session"], "pending_requests": []]]])
        let local = try log(directory, name: "local.jsonl", id: "same-provider-session", messages: ["Local provider duplicate"])
        let remote = try log(directory, name: "remote.jsonl", id: "same-provider-session", messages: ["Remote distinct reply"])
        try publish(["local": ["sources": [source(local, path: local.path)]], "remote-node": ["sources": [source(remote)]]], to: directory)
        await execution.updateHistoryOwners([["node_id": "viewer-node", "local": true], ["node_id": "remote-node"]])
        try await pump(execution) {
            let state = await execution.history
            return state.nextScan.count == 4 && state.workers.isEmpty
        }
        await execution.stopHistorySynchronization()
        let stats: StoreStats = try await store.call(["op": "stats"])
        XCTAssertEqual(stats.threads, 2)
        XCTAssertEqual(stats.messages, 2)
        let native: TranscriptPage = try await store.call(["op": "messages", "threadId": "native-chat"])
        XCTAssertEqual(native.items.map(\.text), ["Native journal reply"])
        let remoteID = try await imported(store, execution: execution, node: "remote-node")
        let other: TranscriptPage = try await store.call(["op": "messages", "threadId": remoteID])
        XCTAssertEqual(other.items.map(\.text), ["Remote distinct reply"])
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
    func testLargeHistoryDoesNotBlockLaterDiscoveryPages() async throws {
        let (store, execution, directory) = try await fixture(); defer { try? FileManager.default.removeItem(at: directory) }
        let large = try log(directory, name: "large.jsonl", id: "large", messages: (0..<6000).map { "Backlog \($0)" })
        let empty = directory.appendingPathComponent("empty.jsonl"); try Data().write(to: empty)
        let last = try log(directory, name: "last.jsonl", id: "last", messages: ["Last page is visible"])
        let sources = [source(large)] + (1..<64).map { index -> [String: Any] in
            var item = source(empty, path: "/owner/empty-\(index).jsonl"); item["inode"] = index + 1000; return item
        } + [source(last, path: "/owner/last.jsonl")]
        try publish(["local": ["sources": []], "remote-node": ["sources": sources]], to: directory)
        await execution.updateHistoryOwners([["node_id": "viewer-node", "local": true], ["node_id": "remote-node"]])
        let start = ContinuousClock.now
        var visible: Duration?
        try await pump(execution) {
            let stats: StoreStats = try await store.call(["op": "stats"])
            if stats.threads == 2 && visible == nil { visible = start.duration(to: .now) }
            return stats.messages == 6001
        }
        try await settle(execution); await execution.stopHistorySynchronization()
        let reads = try calls(directory).filter { ($0["args"] as? [String])?.last == "read" }.compactMap { $0["input"] as? [String: Any] }
        let lastRead = try XCTUnwrap(reads.firstIndex { $0["path"] as? String == "/owner/last.jsonl" })
        XCTAssertTrue(reads.dropFirst(lastRead + 1).contains { $0["path"] as? String == "/owner/shared.jsonl" && ($0["length"] as? Int ?? 0) > 0 }, "Later discovery pages must become visible before the first large source finishes")
        print("NATIVE_HISTORY_BACKFILL last_page_visible=\(String(describing: visible)) total=\(start.duration(to: .now))")
    }
    func testLocalReconciliationNotifiesForUnchangedAndBoundHistory() async throws {
        for bound in [false, true] {
            let (store, execution, directory) = try await fixture(); defer { try? FileManager.default.removeItem(at: directory) }
            let file = try log(directory, name: "local.jsonl", id: "local-reconcile", messages: ["Saved local history"])
            let imported = try await store.json(["op": "import", "provider": "codex", "path": file.path, "ownerNodeId": "viewer-node"])
            let id = try XCTUnwrap(imported["threadId"] as? String)
            if bound { _ = try await store.json(["op": "bindExecution", "threadId": id, "session": "existing-local-binding"]) }
            let originalBinding = try await store.json(["op": "threadExecution", "threadId": id])
            let originalSource = try await store.json(["op": "importSource", "threadId": id])
            let target: [String: Any] = ["id": "configured-local", "host": "local", "node_id": "viewer-node", "cwd": "/project", "local": true, "available": true]
            _ = try await store.json(["op": "executionTargets", "items": [target]])
            await execution.updateHistoryOwners([target])
            let more = try await execution.refreshImportedHistory(id)
            XCTAssertEqual(more, false)
            let state = await execution.history
            XCTAssertTrue(state.changed, "Reconciliation must refresh the UI even with no new transcript records")
            let detail: ThreadDetail = try await store.call(["op": "thread", "id": id])
            XCTAssertEqual(detail.thread?.projectId, "configured-local")
            let binding = try await store.json(["op": "threadExecution", "threadId": id])
            let savedSource = try await store.json(["op": "importSource", "threadId": id])
            XCTAssertEqual(binding as NSDictionary, originalBinding as NSDictionary)
            XCTAssertEqual(savedSource as NSDictionary, originalSource as NSDictionary)
            let page: TranscriptPage = try await store.call(["op": "messages", "threadId": id])
            XCTAssertEqual(page.items.map(\.text), ["Saved local history"])
            XCTAssertTrue(try calls(directory).isEmpty, "Local verification stays in the Rust file importer")
        }
    }
    func testRemoteReconciliationVerifiesSavedAnchorWithoutReplayingBoundHistory() async throws {
        for bound in [false, true] {
            for changedAnchor in [false, true] {
                let (store, execution, directory) = try await fixture(); defer { try? FileManager.default.removeItem(at: directory) }
                let file = try log(directory, name: "remote.jsonl", id: "remote-reconcile", messages: ["Original history"])
                try publish(["remote-node": ["sources": [source(file)]]], to: directory)
                let id = try await seedRemote(file, store: store, execution: execution)
                if bound { _ = try await store.json(["op": "bindExecution", "threadId": id, "session": "existing-remote-binding"]) }
                let originalBinding = try await store.json(["op": "threadExecution", "threadId": id])
                let originalSource = try await store.json(["op": "importSource", "threadId": id])
                let before: ThreadDetail = try await store.call(["op": "thread", "id": id])
                let bytes = try Data(contentsOf: file)
                if changedAnchor {
                    let rewritten = Data(String(decoding: bytes, as: UTF8.self).replacingOccurrences(of: "Original history", with: "Modified history").utf8)
                    XCTAssertEqual(rewritten.count, bytes.count)
                    let handle = try FileHandle(forWritingTo: file); try handle.write(contentsOf: rewritten); try handle.close()
                } else if bound {
                    let append = try JSONSerialization.data(withJSONObject: ["type": "response_item", "payload": ["type": "message", "role": "assistant", "content": [["type": "output_text", "text": "Do not replay bound provider output"]]]]) + Data([10])
                    let handle = try FileHandle(forWritingTo: file); try handle.seekToEnd(); try handle.write(contentsOf: append); try handle.close()
                }
                _ = try await store.json(["op": "executionTargets", "items": [["id": "configured-remote", "host": "server", "node_id": "remote-node", "cwd": "/project", "local": false, "available": true]]])
                try FileManager.default.removeItem(at: directory.appendingPathComponent("calls.jsonl"))
                if changedAnchor {
                    do { _ = try await execution.refreshImportedHistory(id); XCTFail("Changed source must not reconcile") }
                    catch { XCTAssertTrue(error.localizedDescription.contains("Anchor changed")) }
                } else {
                    let more = try await execution.refreshImportedHistory(id)
                    XCTAssertEqual(more, false)
                }
                let state = await execution.history
                XCTAssertEqual(state.changed, !changedAnchor)
                let detail: ThreadDetail = try await store.call(["op": "thread", "id": id])
                XCTAssertEqual(detail.thread?.projectId, changedAnchor ? before.thread?.projectId : "configured-remote")
                let binding = try await store.json(["op": "threadExecution", "threadId": id])
                let savedSource = try await store.json(["op": "importSource", "threadId": id])
                XCTAssertEqual(binding as NSDictionary, originalBinding as NSDictionary)
                XCTAssertEqual(savedSource as NSDictionary, originalSource as NSDictionary)
                let page: TranscriptPage = try await store.call(["op": "messages", "threadId": id])
                XCTAssertEqual(page.items.map(\.text), ["Original history"])
                let requests = try calls(directory)
                XCTAssertEqual(requests.count, 2, "Only metadata and the saved cursor are read, never provider transcript bytes")
                let anchored = try XCTUnwrap(requests.last?["input"] as? [String: Any])
                XCTAssertEqual(anchored["offset"] as? Int, bytes.count)
                XCTAssertEqual(anchored["length"] as? Int, 0)
                XCTAssertEqual(anchored["anchor"] as? String, Data(bytes.suffix(128)).base64EncodedString())
                XCTAssertEqual(anchored["minimum_length"] as? Int, try Data(contentsOf: file).count)
                let savedCursor = try XCTUnwrap(originalSource["source"] as? [String: Any])
                XCTAssertEqual(anchored["device"] as? NSNumber, savedCursor["device"] as? NSNumber)
                XCTAssertEqual(anchored["inode"] as? NSNumber, savedCursor["inode"] as? NSNumber)
                XCTAssertTrue(requests.allSatisfy { ($0["input"] as? [String: Any])?["length"] as? Int == 0 })
                XCTAssertTrue(requests.allSatisfy { ($0["args"] as? [String]) == ["agent", "history", "--host", "remote-node", "read"] })
            }
        }
    }
    func testRemoteReconciliationKeepsUnreadAppendForNextImport() async throws {
        let (store, execution, directory) = try await fixture(); defer { try? FileManager.default.removeItem(at: directory) }
        let file = try log(directory, name: "append.jsonl", id: "append-reconcile", messages: ["Before append"])
        try publish(["remote-node": ["sources": [source(file)]]], to: directory)
        let id = try await seedRemote(file, store: store, execution: execution)
        let originalSource = try await store.json(["op": "importSource", "threadId": id])
        _ = try await store.json(["op": "executionTargets", "items": [["id": "configured-remote", "host": "server", "node_id": "remote-node", "cwd": "/project", "local": false, "available": true]]])
        let append = try JSONSerialization.data(withJSONObject: ["type": "response_item", "payload": ["type": "message", "role": "assistant", "content": [["type": "output_text", "text": "Unread append"]]]]) + Data([10])
        let handle = try FileHandle(forWritingTo: file); try handle.seekToEnd(); try handle.write(contentsOf: append); try handle.close()
        try FileManager.default.removeItem(at: directory.appendingPathComponent("calls.jsonl"))
        let more = try await execution.refreshImportedHistory(id)
        XCTAssertEqual(more, true, "Reconciliation must keep appended records eligible for the next bounded slice")
        let reconciledSource = try await store.json(["op": "importSource", "threadId": id])
        XCTAssertEqual(reconciledSource as NSDictionary, originalSource as NSDictionary)
        let firstPage: TranscriptPage = try await store.call(["op": "messages", "threadId": id])
        XCTAssertEqual(firstPage.items.map(\.text), ["Before append"])
        XCTAssertTrue(try calls(directory).allSatisfy { ($0["input"] as? [String: Any])?["length"] as? Int == 0 })
        try await execution.finishImportedHistory(id)
        let finalPage: TranscriptPage = try await store.call(["op": "messages", "threadId": id])
        XCTAssertEqual(finalPage.items.map(\.text), ["Before append", "Unread append"])
        let finalSource = try await store.json(["op": "importSource", "threadId": id])
        XCTAssertEqual((finalSource["source"] as? [String: Any])?["offset"] as? Int, try Data(contentsOf: file).count)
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
    func testErrorsSurvivePollingAndRecoverPerOwnerWithoutNewMessages() async throws {
        let (_, execution, directory) = try await fixture(); defer { try? FileManager.default.removeItem(at: directory) }
        let local = HistoryOwner(node: "local", provider: "codex")
        let remote = HistoryOwner(node: "remote-node", provider: "claude")
        let remoteFailure: [String: Any] = ["provider_errors": ["claude": "Remote history unavailable"]]
        try publish(["local": ["provider_errors": ["codex": "Local history unavailable"]], "remote-node": remoteFailure], to: directory)
        await execution.updateHistoryOwners([["node_id": "viewer-node", "local": true], ["node_id": "remote-node"]])
        try await pump(execution) {
            let state = await execution.history
            return state.errors.count == 2 && state.workers.isEmpty
        }
        for _ in 0..<3 {
            let update = await execution.synchronizeHistory()
            XCTAssertFalse(update.changed)
            XCTAssertTrue(update.error?.contains("local (codex)") == true)
            XCTAssertTrue(update.error?.contains("remote-node (claude)") == true)
        }
        try publish(["local": ["sources": []], "remote-node": remoteFailure], to: directory)
        await execution.retryHistoryForTest()
        try await pump(execution) {
            let state = await execution.history
            return state.errors[local] == nil && state.workers.isEmpty
        }
        let partial = await execution.synchronizeHistory()
        XCTAssertFalse(partial.changed)
        XCTAssertFalse(partial.error?.contains("local (codex)") == true)
        XCTAssertTrue(partial.error?.contains("remote-node (claude)") == true, "Healthy local and remote Codex scans must not clear the remote Claude failure")
        try publish(["local": ["sources": []], "remote-node": ["sources": []]], to: directory)
        await execution.retryHistoryForTest()
        try await pump(execution) {
            let state = await execution.history
            return state.errors[remote] == nil && state.workers.isEmpty
        }
        let recovered = await execution.synchronizeHistory()
        XCTAssertFalse(recovered.changed)
        XCTAssertNil(recovered.error, "Recovery must be observable even when no transcript or metadata changed")
        await execution.stopHistorySynchronization()
    }
    func testSourceErrorSurvivesHealthyLaterPagesUntilACompleteRecoveryScan() async throws {
        let (_, execution, directory) = try await fixture(); defer { try? FileManager.default.removeItem(at: directory) }
        let file = directory.appendingPathComponent("empty.jsonl"); try Data().write(to: file)
        var sources = (0..<65).map { index -> [String: Any] in
            var item = source(file, path: "/owner/\(index).jsonl"); item["inode"] = index + 1000; return item
        }
        sources[0]["error"] = "First page source unavailable"
        try publish(["local": ["sources": []], "remote-node": ["sources": sources]], to: directory)
        await execution.updateHistoryOwners([["node_id": "viewer-node", "local": true], ["node_id": "remote-node"]])
        let owner = HistoryOwner(node: "remote-node", provider: "codex")
        try await pump(execution) {
            let state = await execution.history
            return state.nextScan[owner].map { $0 > .now } == true && state.workers.isEmpty
        }
        let failed = await execution.synchronizeHistory()
        XCTAssertTrue(failed.error?.contains("First page source unavailable") == true, "A healthy last page cannot hide an earlier source failure")
        sources[0]["error"] = nil
        try publish(["local": ["sources": []], "remote-node": ["sources": sources]], to: directory)
        await execution.retryHistoryForTest()
        try await pump(execution) {
            let state = await execution.history
            return state.errors.isEmpty && state.workers.isEmpty
        }
        let recovered = await execution.synchronizeHistory()
        XCTAssertNil(recovered.error)
        await execution.stopHistorySynchronization()
    }
    func testRemovedHistoryOwnersReleaseTheirFailureState() async throws {
        let (_, execution, directory) = try await fixture(); defer { try? FileManager.default.removeItem(at: directory) }
        try publish(["local": ["sources": []], "remote-node": ["error": "Unavailable"]], to: directory)
        await execution.updateHistoryOwners([["node_id": "viewer-node", "local": true], ["node_id": "remote-node"]])
        try await pump(execution) {
            let state = await execution.history
            return state.errors.count == 2 && state.workers.isEmpty
        }
        await execution.updateHistoryOwners([["node_id": "viewer-node", "local": true]])
        let removed = await execution.synchronizeHistory()
        XCTAssertNil(removed.error)
        let state = await execution.history
        XCTAssertTrue(state.errors.isEmpty)
        XCTAssertTrue(state.failedScans.isEmpty)
        await execution.stopHistorySynchronization()
    }
    func testWorkerHandoffContinuesWithoutUIPollsAndSharesPagesBetweenProviders() async throws {
        let (store, execution, directory) = try await fixture(); defer { try? FileManager.default.removeItem(at: directory) }
        let file = directory.appendingPathComponent("unchanged.jsonl"); try Data().write(to: file)
        let sources = (0..<193).map { index -> [String: Any] in
            var item = source(file, path: "/owner/\(index).jsonl"); item["inode"] = index + 1000; return item
        }
        try publish(["local": ["sources": []], "remote-node": ["sources": sources]], to: directory)
        for after in stride(from: 0, to: sources.count, by: 64) {
            let page = try await execution.run(["agent", "history", "--host", "remote-node", "list"], input: ["provider": "codex", "cursor": ["scan": "fixture", "after": after]])
            for var item in try XCTUnwrap(page["sources"] as? [[String: Any]]) {
                item["op"] = "applyImport"; item["nodeId"] = "remote-node"; item["offset"] = 0
                item["anchor"] = ""; item["data"] = ""; item["observedLength"] = 0
                _ = try await store.json(item)
            }
        }
        try FileManager.default.removeItem(at: directory.appendingPathComponent("calls.jsonl"))
        await execution.updateHistoryOwners([["node_id": "viewer-node", "local": true], ["node_id": "remote-node"]])
        _ = await execution.synchronizeHistory()
        let owner = HistoryOwner(node: "remote-node", provider: "codex")
        var completed = false
        for _ in 0..<400 {
            let state = await execution.history
            XCTAssertLessThanOrEqual(state.workers.count, 3)
            XCTAssertLessThanOrEqual(state.sources.count, 3)
            if let next = state.nextScan[owner], next > .now, state.workers[owner] == nil { completed = true; break }
            try await Task.sleep(for: .milliseconds(10))
        }
        await execution.stopHistorySynchronization()
        XCTAssertTrue(completed, "Page handoff must continue without waiting for another UI notice poll")
        let requests = try calls(directory).filter { ($0["args"] as? [String]) == ["agent", "history", "--host", "remote-node", "list"] }.compactMap { $0["input"] as? [String: Any] }
        let providers = requests.compactMap { $0["provider"] as? String }
        XCTAssertEqual(providers.filter { $0 == "codex" }.count, 4)
        let claude = try XCTUnwrap(providers.firstIndex(of: "claude")), lastCodex = try XCTUnwrap(providers.lastIndex(of: "codex"))
        XCTAssertLessThan(claude, lastCodex, "A large Codex catalog must not postpone Claude discovery until the catalog finishes")
        XCTAssertFalse(try calls(directory).contains { ($0["args"] as? [String])?.last == "read" }, "Unchanged source pages must not download transcript bytes")
    }
    func testBusyNodesAlternateProvidersAndGiveWaitingNodesAWorker() async throws {
        let (_, execution, directory) = try await fixture(); defer { try? FileManager.default.removeItem(at: directory) }
        let nodes = ["a-busy", "b-busy", "c-waiting", "d-waiting"]
        var configuration: [String: Any] = ["local": ["sources": []]]
        for (index, node) in nodes.enumerated() { configuration[node] = ["empty_pages": 40, "list_delay": Double(index + 1) * 0.02, "sources": []] }
        try publish(configuration, to: directory)
        await execution.updateHistoryOwners([["node_id": "viewer-node", "local": true]] + nodes.map { ["node_id": $0] })
        _ = await execution.synchronizeHistory()
        var providers: [String: [String]] = [:]
        for _ in 0..<400 {
            let state = await execution.history
            XCTAssertLessThanOrEqual(state.workers.count, 3)
            XCTAssertEqual(Set(state.workers.keys.map(\.node)).count, state.workers.count)
            XCTAssertLessThanOrEqual(state.nextProvider.count, nodes.count + 1)
            providers = [:]
            for call in try calls(directory) {
                guard let args = call["args"] as? [String], args.count == 5, args.last == "list",
                      nodes.contains(args[3]), let input = call["input"] as? [String: Any], let provider = input["provider"] as? String else { continue }
                providers[args[3], default: []].append(provider)
            }
            if nodes.allSatisfy({ providers[$0]?.contains("claude") == true }) { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        await execution.stopHistorySynchronization()
        for node in nodes {
            XCTAssertEqual(Array((providers[node] ?? []).prefix(2)), ["codex", "claude"], "Each node must alternate due providers while other nodes still have more pages: \(node)")
            XCTAssertLessThan((providers[node] ?? []).filter { $0 == "codex" }.count, 40)
        }
        while !(await execution.history.workers.isEmpty) { try await Task.sleep(for: .milliseconds(10)) }
        await execution.updateHistoryOwners([["node_id": "viewer-node", "local": true], ["node_id": nodes[0]]])
        let retained = await execution.history.nextProvider
        XCTAssertTrue(Set(retained.keys).isSubset(of: ["local", nodes[0]]), "Removed nodes must not retain scheduler state")
    }
}

private extension NativeAgentExecution {
    func retryHistoryForTest() { history.nextScan.removeAll() }
}
