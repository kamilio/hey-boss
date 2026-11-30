import AppKit
import SwiftUI
import XCTest
@testable import HeyCode

final class ExecutionTests: XCTestCase {
    private func fixture() async throws -> (HistoryStore, NativeAgentExecution, URL) {
        let package = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let directory = package.appendingPathComponent(".build/execution-test-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let executable = directory.appendingPathComponent("hey-boss")
        try FileManager.default.copyItem(at: package.appendingPathComponent("Tests/Fixtures/native-agent.rb"), to: executable)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: executable.path)
        let store = try await HistoryStore(path: directory.appendingPathComponent("history.sqlite").path)
        _ = try await store.json(["op": "executionTargets", "items": [["id": "p", "host": "local", "node_id": "owner-node", "cwd": "/owner/project", "repository": "owner/repo", "title": "Orchestrator", "available": true, "local": false]]])
        try await store.write(["threads": [["id": "t", "projectId": "p", "title": "Native execution", "provider": "codex", "status": "idle"]]])
        _ = try await store.json(["op": "bindExecution", "threadId": "t", "session": "owned-session"])
        return (store, NativeAgentExecution(store: store, executable: executable), directory)
    }
    func testCancelledMetadataReadsReapLocalAndRemoteCLIsPromptly() async throws {
        let (_, execution, directory) = try await fixture(); defer { try? FileManager.default.removeItem(at: directory) }
        let script = #"""
        #!/usr/bin/ruby
        STDIN.read
        File.write(File.join(__dir__, 'pid'), Process.pid.to_s)
        sleep 1.5
        puts '{"ok":true}'
        """#
        try Data(script.utf8).write(to: directory.appendingPathComponent("hey-boss"))
        let commands = [["agent", "targets"]] + ["local", "remote-node"].flatMap { host in
            [["agent", "history", "--host", host, "list"], ["agent", "icon", "--host", host]]
        }
        let pidFile = directory.appendingPathComponent("pid")
        for arguments in commands {
            let read = Task { try await execution.run(arguments, input: [:]) }
            for _ in 0..<100 where !FileManager.default.fileExists(atPath: pidFile.path) { try await Task.sleep(for: .milliseconds(10)) }
            let pid = try XCTUnwrap(Int32(String(contentsOf: pidFile, encoding: .utf8)))
            let start = ContinuousClock.now
            read.cancel()
            do { _ = try await read.value; XCTFail("Canceled metadata read returned a stale result: \(arguments)") }
            catch is CancellationError {}
            XCTAssertLessThan(start.duration(to: .now), .milliseconds(500))
            let alive = kill(pid, 0), failure = errno
            XCTAssertEqual(alive, -1); XCTAssertEqual(failure, ESRCH)
            try FileManager.default.removeItem(at: pidFile)
        }
    }
    @MainActor func testTargetRefreshRecoversWithoutReloadingUnchangedSidebar() async throws {
        let (store, execution, directory) = try await fixture(); defer { try? FileManager.default.removeItem(at: directory) }
        let navigation = NavigationModel(store: store); await navigation.refresh()
        let originalGroup = try XCTUnwrap(navigation.groups.first), originalRevision = navigation.revision
        var target: [String: Any] = ["id": "p", "host": "local", "node_id": "owner-node", "cwd": "/owner/project", "repository": "owner/repo", "title": "Orchestrator", "available": false, "local": false]
        func publish(_ targets: [[String: Any]]) throws {
            try JSONSerialization.data(withJSONObject: ["ok": true, "targets": targets]).write(to: directory.appendingPathComponent("targets.json"))
        }
        try publish([target])
        if try await execution.synchronizeTargets() { await navigation.refresh() }
        do { _ = try await execution.newThread(project: "p"); XCTFail("The offline host must remain unavailable") }
        catch { XCTAssertTrue(error.localizedDescription.contains("available execution host")) }
        let failure = directory.appendingPathComponent("targets-failure")
        try Data().write(to: failure)
        do { _ = try await execution.synchronizeTargets(); XCTFail("Expected discovery failure") }
        catch { XCTAssertTrue(error.localizedDescription.contains("unavailable")) }
        try FileManager.default.removeItem(at: failure)
        target["available"] = true; try publish([target])
        if try await execution.synchronizeTargets() { await navigation.refresh() }
        let created = try await execution.newThread(project: "p")
        let detail: ThreadDetail = try await store.call(["op": "thread", "id": created])
        XCTAssertEqual(detail.thread?.projectId, "p")
        XCTAssertEqual(navigation.revision, originalRevision)
        XCTAssertTrue(navigation.groups.first === originalGroup, "Availability updates must not rebuild unchanged sidebar rows")
        var added = target; added["id"] = "new-project"; added["cwd"] = "/owner/new-project"; added["title"] = "New project"
        try publish([target, added])
        if try await execution.synchronizeTargets() { await navigation.refresh() }
        XCTAssertTrue(navigation.groups.contains { $0.project.id == "new-project" })
        let stableRevision = navigation.revision
        if try await execution.synchronizeTargets() { await navigation.refresh() }
        XCTAssertEqual(navigation.revision, stableRevision)
    }
    private func calls(_ directory: URL) throws -> [[String: Any]] {
        let data = try String(contentsOf: directory.appendingPathComponent("calls.jsonl"), encoding: .utf8)
        return try data.split(separator: "\n").map { try XCTUnwrap(JSONSerialization.jsonObject(with: Data($0.utf8)) as? [String: Any]) }
    }
    func testTargetInventoryRemovalAndEmptyInventoryPreserveBoundHistory() async throws {
        let (store, execution, directory) = try await fixture(); defer { try? FileManager.default.removeItem(at: directory) }
        try await state(store)
        try await store.write(["messages": [["threadId": "t", "id": "history", "kind": "assistant", "text": "Keep this conversation"]]])
        let original = try await store.json(["op": "threadExecution", "threadId": "t"])
        let remote: [String: Any] = ["id": "remote", "host": "devbox", "node_id": "remote-node", "cwd": "/remote/project", "title": "Remote", "available": true]
        try JSONSerialization.data(withJSONObject: ["ok": true, "targets": [remote]]).write(to: directory.appendingPathComponent("targets.json"))
        _ = try await execution.synchronizeTargets()
        let removed = try await store.json(["op": "executionTarget", "projectId": "p"])
        XCTAssertEqual((removed["target"] as? [String: Any])?["available"] as? Bool, false)
        do { _ = try await execution.newThread(project: "p"); XCTFail("Removed local checkout remained available") } catch {}
        _ = try await execution.newThread(project: "remote")
        try JSONSerialization.data(withJSONObject: ["ok": true, "targets": []]).write(to: directory.appendingPathComponent("targets.json"))
        _ = try await execution.synchronizeTargets()
        do { _ = try await execution.newThread(project: "remote"); XCTFail("Removed remote checkout remained available") } catch {}
        let preserved = try await store.json(["op": "threadExecution", "threadId": "t"])
        XCTAssertEqual(original as NSDictionary, preserved as NSDictionary)
        let history: TranscriptPage = try await store.call(["op": "messages", "threadId": "t"])
        XCTAssertEqual(history.items.first?.text, "Keep this conversation")
        let projects: Page<Project> = try await store.call(["op": "projects"])
        XCTAssertEqual(Set(projects.items.map(\.id)), ["p", "remote"])
        try await execution.send("t", text: "Continue the bound chat", mode: "send")
        let prompt = try XCTUnwrap(try calls(directory).first { ($0["args"] as? [String])?.last == "prompt" })
        XCTAssertEqual(prompt["args"] as? [String], ["agent", "session", "--host", "owner-node", "--session", "owned-session", "prompt"])
    }
    func testMalformedTargetInventoryDoesNotRemoveOrPartiallyWriteTargets() async throws {
        let (store, execution, directory) = try await fixture(); defer { try? FileManager.default.removeItem(at: directory) }
        let valid: [String: Any] = ["id": "new", "host": "devbox", "node_id": "remote-node", "cwd": "/remote/project", "available": true]
        var lateInvalid = (0..<1001).map { index -> [String: Any] in var row = valid; row["id"] = "new-\(index)"; return row }
        lateInvalid[1000]["cwd"] = "relative"
        let malformed: [[String: Any]] = [["ok": true], ["ok": true, "targets": NSNull()], ["ok": true, "targets": ["bad"]], ["ok": true, "targets": [], "errors": "bad"], ["ok": true, "targets": [valid, valid]], ["ok": true, "targets": lateInvalid]]
        for inventory in malformed {
            try JSONSerialization.data(withJSONObject: inventory).write(to: directory.appendingPathComponent("targets.json"))
            do { _ = try await execution.synchronizeTargets(); XCTFail("Malformed inventory was accepted") }
            catch { XCTAssertTrue(error.localizedDescription.contains("invalid")) }
            let target = try await store.json(["op": "executionTarget", "projectId": "p"])
            XCTAssertEqual((target["target"] as? [String: Any])?["available"] as? Bool, true)
            let stats: StoreStats = try await store.call(["op": "stats"])
            XCTAssertEqual(stats.projects, 1)
        }
    }
    @MainActor func testPartialTargetInventorySurfacesErrorsAndKeepsHealthyTargetsUsable() async throws {
        let (store, execution, directory) = try await fixture(); defer { try? FileManager.default.removeItem(at: directory) }
        let navigation = NavigationModel(store: store); await navigation.refresh()
        let healthy: [String: Any] = ["id": "healthy", "host": "devbox", "node_id": "healthy-node", "cwd": "/remote/healthy", "title": "Healthy", "available": true]
        try JSONSerialization.data(withJSONObject: ["ok": true, "targets": [healthy], "errors": [["host": "other", "error": "Checkout could not be resolved"]]]).write(to: directory.appendingPathComponent("targets.json"))
        do { _ = try await execution.synchronizeTargets(); XCTFail("Partial inventory omitted its error") }
        catch {
            await navigation.refresh(project: navigation.selectedProject)
            navigation.error = error.localizedDescription
        }
        XCTAssertEqual(navigation.error, "other: Checkout could not be resolved")
        XCTAssertTrue(navigation.groups.contains { $0.project.id == "healthy" })
        _ = try await execution.newThread(project: "healthy")
        do { _ = try await execution.newThread(project: "p"); XCTFail("Missing checkout remained available") } catch {}
    }
    func testTargetInventoryAcrossMultipleBatchesKeepsEveryCurrentTarget() async throws {
        let (store, execution, directory) = try await fixture(); defer { try? FileManager.default.removeItem(at: directory) }
        let targets = (0..<2001).map { index in ["id": "current-\(index)", "host": "devbox", "node_id": "remote-node", "cwd": "/remote/\(index)", "title": "Project \(index)", "available": true] as [String: Any] }
        try JSONSerialization.data(withJSONObject: ["ok": true, "targets": targets]).write(to: directory.appendingPathComponent("targets.json"))
        _ = try await execution.synchronizeTargets()
        for index in [0, 999, 1000, 1999, 2000] { _ = try await execution.newThread(project: "current-\(index)") }
        do { _ = try await execution.newThread(project: "p"); XCTFail("Final batch did not reconcile absent targets") } catch {}
        let stats: StoreStats = try await store.call(["op": "stats"])
        XCTAssertEqual(stats.projects, 2002)
    }
    func testProviderChoicePersistsAndLaunchesOnOwningNode() async throws {
        for host in ["local", "devbox"] {
            for provider in ["codex", "claude"] {
                let (store, execution, directory) = try await fixture()
                defer { try? FileManager.default.removeItem(at: directory) }
                let node = "\(host)-node", cwd = host == "local" ? "/Users/owner/project" : "/home/owner/project"
                _ = try await store.json(["op": "executionTargets", "items": [["id": "p", "host": host, "node_id": node, "cwd": cwd, "repository": "owner/repo", "title": "Orchestrator", "available": true]]])
                let id = try await execution.newThread(project: "p")
                try await store.write(["drafts": [["threadId": id, "text": "Keep this draft"]]])
                try await execution.configureProvider(id, provider: provider == "codex" ? "claude" : "codex")
                try await execution.configureProvider(id, provider: provider)
                let reopened = try await HistoryStore(path: directory.appendingPathComponent("history.sqlite").path)
                let selected: ThreadDetail = try await reopened.call(["op": "thread", "id": id])
                XCTAssertEqual(selected.thread?.provider, provider)
                XCTAssertEqual(selected.thread?.canConfigureProvider, true)
                let draft: DraftText = try await reopened.call(["op": "draft", "threadId": id])
                XCTAssertEqual(draft.text, "Keep this draft")
                XCTAssertFalse(FileManager.default.fileExists(atPath: directory.appendingPathComponent("calls.jsonl").path), "Choosing a provider must not launch a process or contact its host")
                let response: [String: Any] = ["state": ["provider": provider, "session": ["provider": provider, "id": "exact-\(provider)"], "turn": NSNull(), "pending_requests": [], "capabilities": ["native_goal": provider == "codex"]]]
                try JSONSerialization.data(withJSONObject: response).write(to: directory.appendingPathComponent("response.json"))
                try await execution.send(id, text: draft.text, mode: "send")
                let starts = try calls(directory).filter { ($0["args"] as? [String])?.last == "start" }
                XCTAssertEqual(starts.count, 1)
                let start = try XCTUnwrap(starts.first), args = try XCTUnwrap(start["args"] as? [String])
                XCTAssertEqual(Array(args.prefix(4)), ["agent", "session", "--host", node])
                let launch = try XCTUnwrap((start["input"] as? [String: Any])?["launch"] as? [String: Any])
                XCTAssertEqual(launch["provider"] as? String, provider)
                XCTAssertEqual(launch["cwd"] as? String, cwd)
                XCTAssertNil(launch["model"]); XCTAssertNil(launch["effort"])
                let bound: ThreadDetail = try await store.call(["op": "thread", "id": id])
                XCTAssertEqual(bound.thread?.canConfigureProvider, false)
                do {
                    try await execution.configureProvider(id, provider: provider == "codex" ? "claude" : "codex")
                    XCTFail("Sending must pin the selected provider")
                } catch {}
                let unchanged: ThreadDetail = try await store.call(["op": "thread", "id": id])
                XCTAssertEqual(unchanged.thread?.provider, provider)
            }
        }
    }
    private func state(_ store: HistoryStore, phase: String = "idle", uncertain: Bool = false) async throws {
        _ = try await store.json(["op": "applyExecutionEvents", "threadId": "t", "response": ["session": "owned-session", "events": [], "cursor": 0, "phase": phase, "state": ["provider": "codex", "session": ["provider": "codex", "id": "exact-id", "path": "/owner/session.jsonl", "model": ["id": "exact-model", "route": "private-route"]], "pending_requests": [], "capabilities": ["native_goal": true], "outcome_uncertain": uncertain]]])
    }
    func testRejectedStartupStopsPollingAndAllowsCorrectionWithoutLosingDraft() async throws {
        let (store, execution, directory) = try await fixture(); defer { try? FileManager.default.removeItem(at: directory) }
        try await store.write(["drafts": [["threadId": "t", "text": "Keep my prompt"]]])
        let rejection = directory.appendingPathComponent("reject-start.json")
        try Data("{}".utf8).write(to: rejection)
        do { try await execution.send("t", text: "Keep my prompt", mode: "send"); XCTFail("Expected a rejected startup") }
        catch { XCTAssertTrue(error.localizedDescription.contains("checkout is missing")) }
        let before = try calls(directory).count
        let snapshot = try await execution.refresh("t")
        XCTAssertEqual(snapshot?.active, false); XCTAssertEqual(snapshot?.canResume, false)
        XCTAssertEqual(snapshot?.error, "The checkout is missing")
        XCTAssertEqual(try calls(directory).count, before, "Confirmed rejection must not poll a nonexistent session")
        let detail: ThreadDetail = try await store.call(["op": "thread", "id": "t"])
        XCTAssertEqual(detail.thread?.canConfigureProvider, true)
        XCTAssertEqual(detail.thread?.status, "failed")
        try await execution.configureProvider("t", provider: "claude")
        let configured: ThreadDetail = try await store.call(["op": "thread", "id": "t"])
        XCTAssertEqual(configured.thread?.status, "idle")
        let draft = try await store.json(["op": "draft", "threadId": "t"])
        XCTAssertEqual(draft["text"] as? String, "Keep my prompt")
        let reset = try await execution.binding("t")
        XCTAssertNil(reset)
        try FileManager.default.removeItem(at: rejection)
        try await execution.send("t", text: "Keep my prompt", mode: "send")
        let starts = try calls(directory).filter { ($0["args"] as? [String])?.last == "start" }
        XCTAssertEqual(starts.count, 2)
        XCTAssertNotEqual((starts[0]["input"] as? [String: Any])?["request_id"] as? String, (starts[1]["input"] as? [String: Any])?["request_id"] as? String)
        XCTAssertNotEqual((starts[0]["args"] as? [String])?[5], (starts[1]["args"] as? [String])?[5])
        XCTAssertEqual(((starts[1]["input"] as? [String: Any])?["launch"] as? [String: Any])?["provider"] as? String, "claude")
    }
    func testLostStartupRejectionRecoversSameRequestWithoutSendingPrompt() async throws {
        let (store, execution, directory) = try await fixture(); defer { try? FileManager.default.removeItem(at: directory) }
        try Data("{}".utf8).write(to: directory.appendingPathComponent("reject-start.json"))
        try Data().write(to: directory.appendingPathComponent("lose-response"))
        do { try await execution.send("t", text: "Preserve this intent", mode: "send"); XCTFail("Expected lost rejection reply") }
        catch { XCTAssertTrue(error.localizedDescription.contains("Connection lost")) }
        let pending: ThreadDetail = try await store.call(["op": "thread", "id": "t"])
        XCTAssertEqual(pending.thread?.canConfigureProvider, false)
        let reopened = NativeAgentExecution(store: store, executable: directory.appendingPathComponent("hey-boss"))
        let changed = try await reopened.reconcilePending()
        XCTAssertEqual(changed.first?.id, "t")
        XCTAssertEqual(changed.first?.status, "failed", "A closed chat must show its rejected startup")
        let commands = try await store.json(["op": "executionCommands", "threadId": "t"])
        XCTAssertEqual((commands["commands"] as? [Any])?.count, 0)
        let recovered: ThreadDetail = try await store.call(["op": "thread", "id": "t"])
        XCTAssertEqual(recovered.thread?.canConfigureProvider, true)
        let log = try calls(directory), starts = log.filter { ($0["args"] as? [String])?.last == "start" }
        XCTAssertEqual(starts.count, 1)
        let inspection = try XCTUnwrap(log.first { ($0["args"] as? [String])?.last == "inspect" })
        XCTAssertEqual((starts[0]["input"] as? [String: Any])?["request_id"] as? String, (inspection["input"] as? [String: Any])?["request_id"] as? String)
        XCTAssertFalse(log.contains { ($0["args"] as? [String])?.last == "prompt" })
        let snapshot = try await reopened.refresh("t")
        XCTAssertEqual(snapshot?.active, false)
        let repeated = try await reopened.reconcilePending()
        XCTAssertTrue(repeated.isEmpty, "Settled rejection must not keep publishing the chat")
        XCTAssertEqual(try calls(directory).count, log.count)
    }
    func testLostStartupAndInterruptRejectionsRecoverTogetherWithoutReplay() async throws {
        for repliesLost in [true, false] {
            let (store, execution, directory) = try await fixture(); defer { try? FileManager.default.removeItem(at: directory) }
            try Data("{}".utf8).write(to: directory.appendingPathComponent("reject-start.json"))
            try JSONSerialization.data(withJSONObject: ["receipt": ["error": "Session is not started"]]).write(to: directory.appendingPathComponent("reject-interrupt.json"))
            if repliesLost {
                try Data().write(to: directory.appendingPathComponent("lose-response"))
                do { try await execution.send("t", text: "Keep the unsent prompt", mode: "send"); XCTFail("Expected lost startup rejection") }
                catch { XCTAssertTrue(error.localizedDescription.contains("Connection lost")) }
                try Data().write(to: directory.appendingPathComponent("lose-response"))
                do { try await execution.interrupt("t"); XCTFail("Expected lost interrupt rejection") }
                catch { XCTAssertTrue(error.localizedDescription.contains("Connection lost")) }
            } else {
                // Neither command reached the owner. Same-ID lifecycle controls may
                // be submitted after inspection, without replaying arbitrary text.
                _ = try await store.json(["op": "enqueueExecution", "threadId": "t", "requestId": "start", "action": "start", "payload": ["launch": ["provider": "codex", "cwd": "/owner/project"]]])
                _ = try await store.json(["op": "enqueueExecution", "threadId": "t", "requestId": "interrupt", "action": "interrupt", "payload": [:]])
                try Data().write(to: directory.appendingPathComponent("session-not-started"))
            }
            let pending = try await store.json(["op": "executionCommands", "threadId": "t"])
            let requests = (pending["commands"] as? [[String: Any]] ?? []).compactMap { $0["requestId"] as? String }
            XCTAssertEqual(requests.count, 2)
            let reopened = NativeAgentExecution(store: store, executable: directory.appendingPathComponent("hey-boss"))
            let changed = try await reopened.reconcilePending()
            XCTAssertEqual(changed.map(\.id), ["t"])
            XCTAssertEqual(changed.first?.status, "failed")
            let snapshot = try await reopened.refresh("t")
            XCTAssertEqual(snapshot?.active, false); XCTAssertEqual(snapshot?.error, "The checkout is missing")
            let settled = try await store.json(["op": "executionCommands", "threadId": "t"])
            XCTAssertEqual((settled["commands"] as? [Any])?.count, 0)
            let log = try calls(directory), mutations = log.filter { ["start", "interrupt"].contains(($0["args"] as? [String])?.last ?? "") }
            XCTAssertEqual(mutations.count, 2, "Each lifecycle request must be delivered at most once")
            XCTAssertEqual(Set(mutations.compactMap { ($0["input"] as? [String: Any])?["request_id"] as? String }), Set(requests))
            XCTAssertFalse(log.contains { ["prompt", "queue", "steer"].contains(($0["args"] as? [String])?.last ?? "") })
            let repeated = try await reopened.reconcilePending()
            XCTAssertTrue(repeated.isEmpty)
            XCTAssertEqual(try calls(directory).count, log.count)
        }
    }
    func testStartupRejectionWithWrongSessionOrRequestCannotUnlockConfiguration() async throws {
        let invalid: [[String: Any]] = [["session": "another-session"], ["session": NSNull()], ["receipt": ["request_id": "another-request"]], ["receipt": ["request_id": NSNull()]]]
        for override in invalid {
            let (store, execution, directory) = try await fixture(); defer { try? FileManager.default.removeItem(at: directory) }
            try JSONSerialization.data(withJSONObject: override).write(to: directory.appendingPathComponent("reject-start.json"))
            do { try await execution.send("t", text: "Do not authorize reset", mode: "send"); XCTFail("Expected mismatched rejection identity") }
            catch {}
            let detail: ThreadDetail = try await store.call(["op": "thread", "id": "t"])
            XCTAssertEqual(detail.thread?.canConfigureProvider, false)
            let commands = try await store.json(["op": "executionCommands", "threadId": "t"])
            XCTAssertEqual((commands["commands"] as? [[String: Any]])?.first?["status"] as? String, "pending")
        }
    }
    func testHistoricalStartupRejectionPreservesCurrentSessionAndContinuesPolling() async throws {
        let (store, execution, directory) = try await fixture(); defer { try? FileManager.default.removeItem(at: directory) }
        let rejection = directory.appendingPathComponent("reject-start.json")
        try Data("{}".utf8).write(to: rejection)
        try Data().write(to: directory.appendingPathComponent("lose-response"))
        do { try await execution.send("t", text: "Keep the prompt", mode: "send"); XCTFail("Expected lost initial rejection") }
        catch { XCTAssertTrue(error.localizedDescription.contains("Connection lost")) }
        // Another client started the same owner session after the rejected request.
        try FileManager.default.removeItem(at: rejection)
        try FileManager.default.removeItem(at: directory.appendingPathComponent("session-not-started"))
        let current: [String: Any] = ["provider": "codex", "session": ["provider": "codex", "id": "provider-b"], "turn": "current-turn", "pending_requests": []]
        let response: [String: Any] = ["phase": "ready", "state": current, "owner": ["alive": true], "events": [["sequence": 1, "event": ["Message": ["role": "assistant", "text": "Current session output"]]]]]
        try JSONSerialization.data(withJSONObject: response).write(to: directory.appendingPathComponent("response.json"))
        do { try await execution.send("t", text: "Keep the prompt", mode: "send"); XCTFail("The old startup receipt remains rejected") }
        catch { XCTAssertTrue(error.localizedDescription.contains("checkout is missing")) }
        let bound = try await execution.binding("t")
        XCTAssertEqual(bound?["phase"] as? String, "ready")
        XCTAssertEqual(bound?["state"] as? NSDictionary, current as NSDictionary)
        XCTAssertEqual(bound?["cursor"] as? Int, 0)
        let detail: ThreadDetail = try await store.call(["op": "thread", "id": "t"])
        XCTAssertEqual(detail.thread?.canConfigureProvider, false)
        do { try await execution.configureProvider("t", provider: "claude"); XCTFail("A current session must keep its binding") } catch {}
        let snapshot = try await execution.refresh("t")
        XCTAssertEqual(snapshot?.active, true)
        let messages = try await store.json(["op": "messages", "threadId": "t"])
        XCTAssertEqual((messages["items"] as? [[String: Any]])?.first?["text"] as? String, "Current session output")
        let log = try calls(directory)
        XCTAssertEqual(log.compactMap { ($0["args"] as? [String])?.last }, ["start", "start", "events"])
        XCTAssertEqual((log[0]["input"] as? [String: Any])?["request_id"] as? String, (log[1]["input"] as? [String: Any])?["request_id"] as? String)
    }
    func testMissingSessionControlInspectionErrorsDoNotReplay() async throws {
        for response: [String: Any] in [["session": "different-session"], ["session": NSNull()], ["inspect_error": "Connection unavailable"]] {
            let (store, execution, directory) = try await fixture(); defer { try? FileManager.default.removeItem(at: directory) }
            _ = try await store.json(["op": "enqueueExecution", "threadId": "t", "requestId": "start", "action": "start", "payload": ["launch": ["provider": "codex", "cwd": "/owner/project"]]])
            let receipt: [String: Any] = ["request_id": "start", "status": "failed", "result": ["rejected": true, "session_created": false], "error": "The checkout is missing"]
            try JSONSerialization.data(withJSONObject: ["receipts": ["start": receipt]]).write(to: directory.appendingPathComponent("state.json"))
            try JSONSerialization.data(withJSONObject: response).write(to: directory.appendingPathComponent("response.json"))
            try Data().write(to: directory.appendingPathComponent("session-not-started"))
            let changed = try await execution.reconcilePending()
            XCTAssertTrue(changed.isEmpty)
            let commands = try await store.json(["op": "executionCommands", "threadId": "t"])
            XCTAssertEqual((commands["commands"] as? [[String: Any]])?.first?["status"] as? String, "pending")
            XCTAssertEqual(try calls(directory).compactMap { ($0["args"] as? [String])?.last }, ["events", "inspect"])
        }
    }
    func testRoutingUsesImmutableNodeAndTransportRetryKeepsRequestAcrossRestart() async throws {
        let (store, execution, directory) = try await fixture(); defer { try? FileManager.default.removeItem(at: directory) }
        try await state(store)
        try await store.write(["drafts": [["threadId": "t", "text": "Keep exact whitespace\n  line"]]])
        try Data().write(to: directory.appendingPathComponent("lose-response"))
        do { try await execution.send("t", text: "Keep exact whitespace\n  line", mode: "send"); XCTFail("Expected lost response") }
        catch { XCTAssertTrue(error.localizedDescription.contains("Connection lost")) }
        let reopened = NativeAgentExecution(store: store, executable: directory.appendingPathComponent("hey-boss"))
        try await reopened.send("t", text: "Keep exact whitespace\n  line", mode: "send")
        let prompts = try calls(directory).filter { ($0["args"] as? [String])?.last == "prompt" }
        XCTAssertEqual(prompts.count, 2)
        XCTAssertEqual(prompts[0]["args"] as? [String], ["agent", "session", "--host", "owner-node", "--session", "owned-session", "prompt"])
        let first = try XCTUnwrap(prompts[0]["input"] as? NSDictionary), second = try XCTUnwrap(prompts[1]["input"] as? NSDictionary)
        XCTAssertEqual(first, second)
        let pending = try await store.json(["op": "executionCommands", "threadId": "t"])
        XCTAssertEqual((pending["commands"] as? [Any])?.count, 0)
    }
    func testDeliberateRepeatedAcceptedPromptGetsNewIdentity() async throws {
        let (store, execution, directory) = try await fixture(); defer { try? FileManager.default.removeItem(at: directory) }
        try await state(store); try Data().write(to: directory.appendingPathComponent("queue"))
        try await store.write(["drafts": [["threadId": "t", "text": "Again"]]])
        try await execution.send("t", text: "Again", mode: "send")
        try await execution.acknowledgeSend("t", text: "Again", clearDraft: true)
        try await store.write(["drafts": [["threadId": "t", "text": "Again"]]])
        try await execution.send("t", text: "Again", mode: "send")
        let prompts = try calls(directory).filter { ($0["args"] as? [String])?.last == "prompt" }
        XCTAssertEqual(prompts.count, 2)
        XCTAssertNotEqual((prompts[0]["input"] as? [String: Any])?["request_id"] as? String, (prompts[1]["input"] as? [String: Any])?["request_id"] as? String)
    }
    @MainActor func testRecoveredAcceptanceClearsRetainedDraftWithoutDuplicatingPrompt() async throws {
        let (store, execution, directory) = try await fixture(); defer { try? FileManager.default.removeItem(at: directory) }
        try await state(store)
        let model = ConversationModel(store: store); await model.open("t"); model.connectExecution(execution)
        defer { model.suspendExecutionPolling() }
        model.draft = "Exactly once"
        try Data().write(to: directory.appendingPathComponent("lose-response"))
        await model.send()
        XCTAssertEqual(model.draft, "Exactly once"); XCTAssertNotNil(model.error)
        try await execution.reconcilePending()
        await model.send()
        XCTAssertEqual(model.draft, ""); XCTAssertNil(model.error)
        let persisted: DraftText = try await store.call(["op": "draft", "threadId": "t"])
        XCTAssertEqual(persisted.text, "")
        XCTAssertEqual(try calls(directory).filter { ($0["args"] as? [String])?.last == "prompt" }.count, 1)
    }
    @MainActor func testAcceptedSendKeepsNewerEditedDraftDuringAcknowledgement() async throws {
        let (store, execution, directory) = try await fixture(); defer { try? FileManager.default.removeItem(at: directory) }
        try await state(store)
        let model = ConversationModel(store: store); await model.open("t"); model.connectExecution(execution)
        defer { model.suspendExecutionPolling() }
        var finish: CheckedContinuation<Void, Never>?
        model.actions.send = { id, text, mode in
            try await execution.send(id, text: text, mode: mode)
            await withCheckedContinuation { finish = $0 }
        }
        model.draft = "First message"
        let sending = Task { await model.send() }
        for _ in 0..<100 { if finish != nil { break }; try await Task.sleep(for: .milliseconds(20)) }
        let callback = try XCTUnwrap(finish)
        model.draft = "Newer unsent message"; callback.resume(); await sending.value
        XCTAssertEqual(model.draft, "Newer unsent message")
        let persisted: DraftText = try await store.call(["op": "draft", "threadId": "t"])
        XCTAssertEqual(persisted.text, "Newer unsent message")
        let saved = try await store.json(["op": "executionDraftCommand", "threadId": "t"])
        XCTAssertTrue(saved["command"] is NSNull)
    }
    func testExplicitResumePreservesExactReferenceAndNeverReplaysUncertainCommand() async throws {
        let (store, execution, directory) = try await fixture(); defer { try? FileManager.default.removeItem(at: directory) }
        try await state(store, phase: "uncertain", uncertain: true)
        _ = try await store.json(["op": "enqueueExecution", "threadId": "t", "requestId": "ambiguous-old-command", "action": "prompt", "payload": ["text": "Old message"]])
        _ = try await store.json(["op": "executionReceipt", "threadId": "t", "requestId": "ambiguous-old-command", "receipt": ["request_id": "ambiguous-old-command", "status": "uncertain"]])
        do { try await execution.send("t", text: "New message", mode: "send"); XCTFail("Uncertain outcome requires resume") }
        catch { XCTAssertTrue(error.localizedDescription.contains("Resume")) }
        try await execution.resume("t")
        try await execution.send("t", text: "New message", mode: "send")
        try await execution.reconcilePending()
        let log = try calls(directory), start = try XCTUnwrap(log.first { ($0["args"] as? [String])?.last == "start" })
        let launch = try XCTUnwrap((start["input"] as? [String: Any])?["launch"] as? [String: Any])
        XCTAssertEqual(launch["resume"] as? NSDictionary, ["provider": "codex", "id": "exact-id", "path": "/owner/session.jsonl", "model": ["id": "exact-model", "route": "private-route"]] as NSDictionary)
        XCTAssertFalse(log.contains { ($0["input"] as? [String: Any])?["request_id"] as? String == "ambiguous-old-command" })
        XCTAssertFalse(log.contains { ($0["args"] as? [String])?.last == "stop" })
    }
    func testFirstSendQueuesPromptWithoutWaitingForProviderStartup() async throws {
        let (_, execution, directory) = try await fixture(); defer { try? FileManager.default.removeItem(at: directory) }
        try Data().write(to: directory.appendingPathComponent("starting"))
        try await execution.send("t", text: "Start working", mode: "send")
        let actions = try calls(directory).compactMap { ($0["args"] as? [String])?.last }
        XCTAssertEqual(actions, ["start", "events", "prompt"])
    }
    func testConcurrentRefreshesShareOneBoundedPage() async throws {
        let (store, execution, directory) = try await fixture(); defer { try? FileManager.default.removeItem(at: directory) }
        try await state(store)
        async let first = execution.refresh("t")
        async let second = execution.refresh("t")
        _ = try await (first, second)
        let events = try calls(directory).filter { ($0["args"] as? [String])?.last == "events" }
        XCTAssertEqual(events.count, 1)
        XCTAssertEqual((events.first?["input"] as? [String: Any])?["limit"] as? Int, 200)
    }
    func testNativeQuestionAndPermissionCapabilitiesAreHonest() throws {
        let codex = try XCTUnwrap(AgentRequest.parse(["id": "q", "kind": "input", "payload": ["method": "tool/requestUserInput", "params": ["questions": [["id": "color-id", "question": "Choose a color", "options": [["label": "Blue"]]]]]]], provider: "codex"))
        XCTAssertTrue(codex.canAnswer); XCTAssertTrue(codex.canCancel); XCTAssertEqual(codex.questions.first?.id, "color-id")
        let claude = try XCTUnwrap(AgentRequest.parse(["id": "q", "kind": "input", "payload": ["request": ["subtype": "can_use_tool", "tool_name": "AskUserQuestion", "input": ["questions": [["question": "Choose a color", "options": [["label": "Blue"]]]]]]]], provider: "claude"))
        XCTAssertTrue(claude.canAnswer); XCTAssertEqual(claude.questions.first?.id, "Choose a color")
        let secret = try XCTUnwrap(AgentRequest.parse(["id": "q", "kind": "input", "payload": ["method": "tool/requestUserInput", "params": ["questions": [["id": "s", "question": "Secret", "isSecret": true]]]]], provider: "codex"))
        XCTAssertFalse(secret.canAnswer); XCTAssertTrue(secret.canCancel)
        let unknown = try XCTUnwrap(AgentRequest.parse(["id": "x", "kind": "input", "payload": ["method": "unknown/request"]], provider: "codex"))
        XCTAssertFalse(unknown.canAnswer); XCTAssertFalse(unknown.canCancel)
        let approval = try XCTUnwrap(AgentRequest.parse(["id": "a", "kind": "approval", "payload": ["method": "item/commandExecution/requestApproval", "params": ["command": "cargo test", "reason": "Run the native execution tests", "availableDecisions": ["decline"]]]], provider: "codex"))
        XCTAssertFalse(approval.canAllow); XCTAssertTrue(approval.canDecline); XCTAssertTrue(approval.detail.contains("Run the native execution tests"))
        let permission = try XCTUnwrap(AgentRequest.parse(["id": "a", "kind": "approval", "payload": ["method": "item/permissions/requestApproval", "params": ["permissions": ["network": ["enabled": true]], "grantRoot": "/owner/project"]]], provider: "codex"))
        XCTAssertTrue(permission.detail.contains("network")); XCTAssertTrue(permission.detail.contains("/owner/project"))
        let oversized = try XCTUnwrap(AgentRequest.parse(["id": "large", "kind": "approval", "payload": ["method": "item/commandExecution/requestApproval", "params": ["command": String(repeating: "x", count: 16001)]]], provider: "codex"))
        XCTAssertFalse(oversized.canAllow); XCTAssertTrue(oversized.detail.contains("too large to approve"))
    }
    func testRecoveryMovesPastUncertainPageAndFindsLaterPendingDelivery() async throws {
        let (store, execution, directory) = try await fixture(); defer { try? FileManager.default.removeItem(at: directory) }
        try await state(store)
        for index in 0..<80 {
            let id = "uncertain-\(index)"
            _ = try await store.json(["op": "enqueueExecution", "threadId": "t", "requestId": id, "action": "prompt", "payload": ["text": id]])
            _ = try await store.json(["op": "executionReceipt", "threadId": "t", "requestId": id, "receipt": ["request_id": id, "status": "uncertain"]])
        }
        _ = try await store.json(["op": "enqueueExecution", "threadId": "t", "requestId": "later-pending", "action": "prompt", "payload": ["text": "Recover this delivery"]])
        try await execution.reconcilePending(); try await execution.reconcilePending()
        let log = try calls(directory)
        XCTAssertEqual(log.filter { ($0["args"] as? [String])?.last == "prompt" }.count, 1)
        XCTAssertTrue(log.contains { ($0["input"] as? [String: Any])?["request_id"] as? String == "later-pending" })
        XCTAssertFalse(log.contains { (($0["input"] as? [String: Any])?["request_id"] as? String ?? "").hasPrefix("uncertain-") })
    }
    func testSameHostRecoveryRotatesPastMissingSessionWithinTwoPasses() async throws {
        let (store, execution, directory) = try await fixture(); defer { try? FileManager.default.removeItem(at: directory) }
        for id in ["z-bad", "z-healthy"] {
            try await store.write(["threads": [["id": id, "projectId": "p", "title": id, "provider": "codex"]]])
            _ = try await store.json(["op": "bindExecution", "threadId": id, "session": id])
            _ = try await store.json(["op": "enqueueExecution", "threadId": id, "requestId": id, "action": "prompt", "payload": ["text": id]])
        }
        try JSONSerialization.data(withJSONObject: ["z-bad": "Session is not started"]).write(to: directory.appendingPathComponent("session-errors.json"))
        try JSONSerialization.data(withJSONObject: ["receipts": ["z-healthy": ["request_id": "z-healthy", "status": "completed"]]]).write(to: directory.appendingPathComponent("state.json"))
        let first = try await execution.reconcilePending()
        XCTAssertTrue(first.isEmpty)
        XCTAssertEqual(try calls(directory).count, 1)
        let second = try await execution.reconcilePending()
        XCTAssertEqual(second.map(\.id), ["z-healthy"])
        let pending = try await store.json(["op": "executionCommands", "threadId": "z-healthy"])
        XCTAssertEqual((pending["commands"] as? [Any])?.count, 0)
        let log = try calls(directory)
        XCTAssertEqual(log.filter { ($0["args"] as? [String])?.contains("z-bad") == true }.count, 2)
        XCTAssertEqual(log.filter { ($0["args"] as? [String])?.last == "inspect" }.count, 1)
    }
    func testSameHostRecoveryKeepsOneFailedRequestPerOfflinePass() async throws {
        let (store, execution, directory) = try await fixture(); defer { try? FileManager.default.removeItem(at: directory) }
        var failures: [String: String] = [:]
        for index in 0..<80 {
            let id = String(format: "offline-%02d", index)
            try await store.write(["threads": [["id": id, "projectId": "p", "title": id, "provider": "codex"]]])
            _ = try await store.json(["op": "bindExecution", "threadId": id, "session": id])
            _ = try await store.json(["op": "enqueueExecution", "threadId": id, "requestId": id, "action": "prompt", "payload": ["text": id]])
            failures[id] = "Connection unavailable"
        }
        try JSONSerialization.data(withJSONObject: failures).write(to: directory.appendingPathComponent("session-errors.json"))
        _ = try await execution.reconcilePending()
        XCTAssertEqual(try calls(directory).count, 1)
        _ = try await execution.reconcilePending()
        let log = try calls(directory)
        XCTAssertEqual(log.count, 2)
        XCTAssertTrue(log.allSatisfy { ($0["args"] as? [String])?.last == "events" })
        XCTAssertNotEqual(log[0]["args"] as? [String], log[1]["args"] as? [String])
    }
    func testSameHostRecoveryRotationAdvancesAcrossRepeatedCommandPages() async throws {
        let (store, execution, directory) = try await fixture(); defer { try? FileManager.default.removeItem(at: directory) }
        for id in ["z-bad", "z-healthy"] {
            try await store.write(["threads": [["id": id, "projectId": "p", "title": id, "provider": "codex"]]])
            _ = try await store.json(["op": "bindExecution", "threadId": id, "session": id])
            _ = try await store.json(["op": "enqueueExecution", "threadId": id, "requestId": id, "action": "prompt", "payload": ["text": id]])
        }
        // The target batch recurs every two command pages. Advancing rotation
        // on every call would always begin at the same bad member of this pair.
        for index in 0..<79 {
            let request = "uncertain-\(index)"
            _ = try await store.json(["op": "enqueueExecution", "threadId": "z-bad", "requestId": request, "action": "prompt", "payload": ["text": request]])
            _ = try await store.json(["op": "executionReceipt", "threadId": "z-bad", "requestId": request, "receipt": ["request_id": request, "status": "uncertain"]])
        }
        _ = try await store.json(["op": "executionTargets", "items": [["id": "other", "host": "other", "node_id": "other-node", "cwd": "/other/project"]]])
        var failures = ["z-bad": "Session is not started"]
        // Keep the active cursor on other chats during those first two pages.
        for index in 0..<40 {
            let id = String(format: "a-other-%02d", index)
            try await store.write(["threads": [["id": id, "projectId": "other", "title": id, "provider": "codex"]]])
            _ = try await store.json(["op": "bindExecution", "threadId": id, "session": id])
            _ = try await store.json(["op": "applyExecutionEvents", "threadId": id, "response": ["session": id, "cursor": 0, "events": [], "phase": "ready", "state": ["provider": "codex", "turn": "active"]]])
            failures[id] = "Connection unavailable"
        }
        try JSONSerialization.data(withJSONObject: failures).write(to: directory.appendingPathComponent("session-errors.json"))
        try JSONSerialization.data(withJSONObject: ["receipts": ["z-healthy": ["request_id": "z-healthy", "status": "completed"]]]).write(to: directory.appendingPathComponent("state.json"))
        _ = try await execution.reconcilePending(); _ = try await execution.reconcilePending()
        XCTAssertEqual(try calls(directory).filter { ($0["args"] as? [String])?.contains("owner-node") == true }.count, 1)
        let recovered = try await execution.reconcilePending()
        XCTAssertTrue(recovered.contains { $0.id == "z-healthy" })
        let pending = try await store.json(["op": "executionCommands", "threadId": "z-healthy"])
        XCTAssertEqual((pending["commands"] as? [Any])?.count, 0)
    }
    func testQueuedRecoveryUsesOneEventPageInsteadOfInspectingEveryCommand() async throws {
        let (store, execution, directory) = try await fixture(); defer { try? FileManager.default.removeItem(at: directory) }
        try await state(store)
        var receipts: [String: Any] = [:], completions: [[String: Any]] = []
        for index in 0..<64 {
            let request = "queued-\(index)", receipt: [String: Any] = ["request_id": request, "status": "queued"]
            _ = try await store.json(["op": "enqueueExecution", "threadId": "t", "requestId": request, "action": "queue", "payload": ["text": "Message \(index)"]])
            _ = try await store.json(["op": "executionReceipt", "threadId": "t", "requestId": request, "receipt": receipt])
            receipts[request] = receipt
            completions.append(["sequence": 201 + index, "event": ["Command": ["request_id": request, "status": "completed"]]])
        }
        try JSONSerialization.data(withJSONObject: ["receipts": receipts]).write(to: directory.appendingPathComponent("state.json"))
        let start = ContinuousClock.now
        let queued = try await execution.reconcilePending()
        print("NATIVE_QUEUED_RECOVERY commands=64 duration=\(start.duration(to: .now)) calls=\(try calls(directory).count)")
        XCTAssertEqual(queued.first?.status, "queued")
        XCTAssertEqual(try calls(directory).compactMap { ($0["args"] as? [String])?.last }, ["events"])
        let deltas = (1...200).map { ["sequence": $0, "event": ["TextDelta": ["text": "stream "]]] as [String: Any] }
        try JSONSerialization.data(withJSONObject: ["events": deltas + completions]).write(to: directory.appendingPathComponent("response.json"))
        _ = try await execution.reconcilePending()
        let pending = try await store.json(["op": "executionCommands", "threadId": "t", "limit": 80])
        XCTAssertEqual((pending["commands"] as? [Any])?.count, 64, "Receipts beyond the first bounded page remain pending")
        let finished = try await execution.reconcilePending()
        XCTAssertEqual(finished.first?.status, "idle")
        let settled = try await store.json(["op": "executionCommands", "threadId": "t", "limit": 80])
        XCTAssertEqual((settled["commands"] as? [Any])?.count, 0)
        let log = try calls(directory)
        XCTAssertEqual(log.compactMap { ($0["args"] as? [String])?.last }, ["events", "events", "events"])
        XCTAssertEqual(log.compactMap { ($0["input"] as? [String: Any])?["after"] as? Int }, [0, 0, 200])
    }
    func testDeadOrUnknownOwnerStillInspectsAcknowledgedCommands() async throws {
        for owner: Any in [["alive": false], NSNull()] {
            let (store, execution, directory) = try await fixture(); defer { try? FileManager.default.removeItem(at: directory) }
            try await state(store)
            var receipts: [String: Any] = [:]
            for status in ["queued", "running"] {
                _ = try await store.json(["op": "enqueueExecution", "threadId": "t", "requestId": status, "action": "prompt", "payload": ["text": status]])
                _ = try await store.json(["op": "executionReceipt", "threadId": "t", "requestId": status, "receipt": ["request_id": status, "status": status]])
                receipts[status] = ["request_id": status, "status": "uncertain", "error": "Owner ended before acknowledgement"]
            }
            try JSONSerialization.data(withJSONObject: ["receipts": receipts]).write(to: directory.appendingPathComponent("state.json"))
            try JSONSerialization.data(withJSONObject: ["owner": owner]).write(to: directory.appendingPathComponent("response.json"))
            let changed = try await execution.reconcilePending()
            XCTAssertEqual(changed.first?.status, "idle", "The returned summary must include inspected receipts")
            let saved = try await store.json(["op": "executionCommands", "threadId": "t"])
            XCTAssertEqual((saved["commands"] as? [[String: Any]])?.compactMap { $0["status"] as? String }, ["uncertain", "uncertain"])
            _ = try await execution.reconcilePending()
            XCTAssertEqual(try calls(directory).compactMap { ($0["args"] as? [String])?.last }, ["events", "inspect", "inspect", "events"], "Uncertain deliveries must not be replayed")
        }
    }
    func testMissingOwnerRetriesSavedStartEvenWhenAnotherCommandPrecedesIt() async throws {
        let (store, execution, directory) = try await fixture(); defer { try? FileManager.default.removeItem(at: directory) }
        _ = try await store.json(["op": "enqueueExecution", "threadId": "t", "requestId": "message", "action": "prompt", "payload": ["text": "Keep this identity"]])
        _ = try await store.json(["op": "enqueueExecution", "threadId": "t", "requestId": "startup", "action": "start", "payload": ["launch": ["provider": "codex", "cwd": "/owner/project"]]])
        try Data().write(to: directory.appendingPathComponent("session-not-started"))
        _ = try await execution.reconcilePending()
        _ = try await execution.reconcilePending()
        let log = try calls(directory)
        XCTAssertEqual(log.compactMap { ($0["args"] as? [String])?.last }, ["events", "inspect", "start", "events", "inspect", "prompt", "events"])
        XCTAssertEqual(log.filter { ($0["args"] as? [String])?.last == "start" }.compactMap { ($0["input"] as? [String: Any])?["request_id"] as? String }, ["startup"])
        XCTAssertEqual(log.filter { ($0["args"] as? [String])?.last == "prompt" }.compactMap { ($0["input"] as? [String: Any])?["request_id"] as? String }, ["message"])
    }
    func testRecoveredDeliveryRefreshesStateAfterInspectOrResubmit() async throws {
        for delivery in ["inspect", "submit"] {
            let (store, execution, directory) = try await fixture(); defer { try? FileManager.default.removeItem(at: directory) }
            try await state(store)
            _ = try await store.json(["op": "enqueueExecution", "threadId": "t", "requestId": "recover", "action": "prompt", "payload": ["text": "Recover this turn"]])
            if delivery == "inspect" {
                try JSONSerialization.data(withJSONObject: ["receipts": ["recover": ["request_id": "recover", "status": "completed"]]]).write(to: directory.appendingPathComponent("state.json"))
            }
            // The initial event read is idle; inspecting or submitting the command sees a newer turn.
            try JSONSerialization.data(withJSONObject: ["phase": "ready", "state": ["provider": "codex", "turn": "recovered-turn", "pending_requests": []]]).write(to: directory.appendingPathComponent("after-recovery.json"))
            let changed = try await execution.reconcilePending()
            XCTAssertEqual(changed.first?.status, "running")
            let response: [String: Any] = ["phase": "idle", "state": ["provider": "codex", "turn": NSNull(), "pending_requests": []], "events": [["sequence": 1, "event": ["Message": ["role": "assistant", "text": "Recovered final output"]]]]]
            try JSONSerialization.data(withJSONObject: response).write(to: directory.appendingPathComponent("response.json"))
            _ = try await execution.reconcilePending()
            let messages = try await store.json(["op": "messages", "threadId": "t"])
            XCTAssertEqual((messages["items"] as? [[String: Any]])?.first?["text"] as? String, "Recovered final output")
            let expected = delivery == "inspect" ? ["events", "inspect", "events", "events"] : ["events", "inspect", "prompt", "events", "events"]
            XCTAssertEqual(try calls(directory).compactMap { ($0["args"] as? [String])?.last }, expected)
        }
    }
    func testFailedPostReceiptFetchRemainsRecoverableAfterRestart() async throws {
        let (store, execution, directory) = try await fixture(); defer { try? FileManager.default.removeItem(at: directory) }
        try await state(store)
        _ = try await store.json(["op": "enqueueExecution", "threadId": "t", "requestId": "recover", "action": "prompt", "payload": ["text": "Recover once"]])
        try JSONSerialization.data(withJSONObject: ["receipts": ["recover": ["request_id": "recover", "status": "completed"]]]).write(to: directory.appendingPathComponent("state.json"))
        try JSONSerialization.data(withJSONObject: ["phase": "ready", "state": ["provider": "codex", "turn": "recovered-turn", "pending_requests": []], "events_error": "Connection lost after inspection"]).write(to: directory.appendingPathComponent("after-recovery.json"))
        _ = try await execution.reconcilePending()
        let commands = try await store.json(["op": "executionCommands", "threadId": "t"])
        XCTAssertEqual((commands["commands"] as? [Any])?.count, 0, "The recovered receipt is already durable")
        let pending = try await store.json(["op": "executionActive"])
        XCTAssertEqual((pending["executions"] as? [Any])?.count, 1, "A failed follow-up read must not abandon the session")
        try JSONSerialization.data(withJSONObject: ["events": [["sequence": 1, "event": ["Message": ["role": "assistant", "text": "Output after reconnect"]]]]]).write(to: directory.appendingPathComponent("response.json"))
        let reopened = try await HistoryStore(path: directory.appendingPathComponent("history.sqlite").path)
        let restarted = NativeAgentExecution(store: reopened, executable: directory.appendingPathComponent("hey-boss"))
        _ = try await restarted.reconcilePending()
        let messages = try await reopened.json(["op": "messages", "threadId": "t"])
        XCTAssertEqual((messages["items"] as? [[String: Any]])?.first?["text"] as? String, "Output after reconnect")
        let finished = try await reopened.json(["op": "executionActive"])
        XCTAssertEqual((finished["executions"] as? [Any])?.count, 0)
        XCTAssertEqual(try calls(directory).compactMap { ($0["args"] as? [String])?.last }, ["events", "inspect", "events", "events"])
    }
    func testBackgroundRecoveryDrainsIdleTranscriptBacklogAfterRestart() async throws {
        let (store, execution, directory) = try await fixture(); defer { try? FileManager.default.removeItem(at: directory) }
        try await state(store)
        _ = try await store.json(["op": "enqueueExecution", "threadId": "t", "requestId": "accepted", "action": "prompt", "payload": ["text": "Finish the response"]])
        _ = try await store.json(["op": "executionReceipt", "threadId": "t", "requestId": "accepted", "receipt": ["request_id": "accepted", "status": "queued"]])
        var events: [[String: Any]] = [["sequence": 1, "event": ["Command": ["request_id": "accepted", "status": "completed"]]]]
        events += (2...200).map { ["sequence": $0, "event": ["TextDelta": ["text": "partial "]]] }
        events.append(["sequence": 201, "event": ["Message": ["role": "assistant", "text": "Complete persisted response"]]])
        try JSONSerialization.data(withJSONObject: ["events": events]).write(to: directory.appendingPathComponent("response.json"))
        let first = try await execution.reconcilePending()
        XCTAssertEqual(first.first?.status, "idle", "Unloaded history does not mean the provider is running")
        let commands = try await store.json(["op": "executionCommands", "threadId": "t"])
        XCTAssertEqual((commands["commands"] as? [Any])?.count, 0)
        let reopened = try await HistoryStore(path: directory.appendingPathComponent("history.sqlite").path)
        let restarted = NativeAgentExecution(store: reopened, executable: directory.appendingPathComponent("hey-boss"))
        _ = try await restarted.reconcilePending()
        let messages = try await reopened.json(["op": "messages", "threadId": "t"])
        XCTAssertEqual((messages["items"] as? [[String: Any]])?.first?["text"] as? String, "Complete persisted response")
        let active = try await reopened.json(["op": "executionActive"])
        XCTAssertEqual((active["executions"] as? [Any])?.count, 0)
        XCTAssertEqual(try calls(directory).compactMap { ($0["args"] as? [String])?.last }, ["events", "events"])
    }
    func testBackgroundActiveExecutionRefreshesAfterSendReceiptHasCompleted() async throws {
        let (store, execution, directory) = try await fixture(); defer { try? FileManager.default.removeItem(at: directory) }
        _ = try await store.json(["op": "applyExecutionEvents", "threadId": "t", "response": ["session": "owned-session", "events": [], "cursor": 0, "phase": "ready", "state": ["provider": "codex", "turn": "running-turn", "pending_requests": []]]])
        let changed = try await execution.reconcilePending()
        XCTAssertEqual(changed.first?.id, "t"); XCTAssertEqual(changed.first?.status, "idle")
        XCTAssertEqual(try calls(directory).filter { ($0["args"] as? [String])?.last == "events" }.count, 1)
    }
    @MainActor func testLiveSubagentFollowsRootWithoutExposingRootMutations() async throws {
        let (store, execution, directory) = try await fixture(); defer { try? FileManager.default.removeItem(at: directory) }
        let events: [[String: Any]] = [
            ["sequence": 1, "event": ["Session": ["provider": "codex", "id": "provider-root"]]],
            ["sequence": 2, "event": ["Subagent": ["id": "child-provider-id", "parent_id": "provider-root", "title": "Check native layout", "status": "running"]]],
        ]
        _ = try await store.json(["op": "applyExecutionEvents", "threadId": "t", "response": ["session": "owned-session", "events": events, "cursor": 2, "phase": "ready", "state": ["provider": "codex", "session": ["provider": "codex", "id": "provider-root"], "turn": "parent-turn", "pending_requests": []]]])
        let children: Page<ThreadSummary> = try await store.call(["op": "subagents", "parentId": "t"])
        let child = try XCTUnwrap(children.items.first)
        let model = ConversationModel(store: store); await model.open(child.id); model.connectExecution(execution)
        defer { model.suspendExecutionPolling() }
        XCTAssertFalse(model.canSend); XCTAssertFalse(model.canStop); XCTAssertFalse(model.canSetGoal)
        model.draft = "Do not send this to the parent"; await model.send(); await model.stop()
        for _ in 0..<30 {
            if FileManager.default.fileExists(atPath: directory.appendingPathComponent("calls.jsonl").path) { break }
            try await Task.sleep(for: .milliseconds(20))
        }
        let log = try calls(directory)
        XCTAssertTrue(log.contains { ($0["args"] as? [String]) == ["agent", "session", "--host", "owner-node", "--session", "owned-session", "events"] })
        XCTAssertFalse(log.contains { ["prompt", "interrupt", "start", "goal"].contains(($0["args"] as? [String])?.last ?? "") })
        try await model.flushDrafts()
    }
    @MainActor func testClosingNativePollingDoesNotStopOwnerOrClearDraft() async throws {
        let (store, execution, directory) = try await fixture(); defer { try? FileManager.default.removeItem(at: directory) }
        try await state(store)
        let model = ConversationModel(store: store); await model.open("t"); model.connectExecution(execution)
        model.draft = "Saved across reconnects"
        for _ in 0..<100 {
            if FileManager.default.fileExists(atPath: directory.appendingPathComponent("calls.jsonl").path) { break }
            try await Task.sleep(for: .milliseconds(50))
        }
        model.suspendExecutionPolling(); try await model.flushDrafts()
        XCTAssertEqual(model.draft, "Saved across reconnects")
        XCTAssertFalse(try calls(directory).contains { ["stop", "interrupt"].contains(($0["args"] as? [String])?.last ?? "") })
    }
    @MainActor func testNativeRequestAndRecoveryScreenshots() async throws {
        _ = NSApplication.shared
        NSApp.accessibilitySetValue(true, forAttribute: .init(rawValue: "AXEnhancedUserInterface"))
        defer { NSApp.accessibilitySetValue(false, forAttribute: .init(rawValue: "AXEnhancedUserInterface")) }
        let package = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let output = package.deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("out/hey-code-native/execution")
        try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
        let approval: [String: Any] = ["id": "approval", "kind": "command", "payload": ["method": "item/commandExecution/requestApproval", "params": ["command": "cargo test --package hey-code-core", "cwd": "/owner/project", "reason": "Verify the native history store before continuing", "availableDecisions": ["accept", "decline"]]]]
        let input: [String: Any] = ["id": "questions", "payload": ["method": "tool/requestUserInput", "params": ["questions": [
            ["id": "scope", "question": "Which conversations should this project include?", "options": [["label": "This checkout"], ["label": "All project checkouts"]]],
            ["id": "order", "question": "How should completed conversations appear?", "options": [["label": "Recent first"], ["label": "Keep grouped"]]],
            ["id": "title", "question": "What should we call the project?"]
        ]]]]
        let permission: [String: Any] = ["id": "permission", "kind": "permissions", "payload": ["method": "item/permissions/requestApproval", "params": ["reason": "Fetch the configured repository dependencies", "grantRoot": "/owner/project", "permissions": ["network": ["enabled": true], "fileSystem": ["read": ["/owner/project"], "write": ["/owner/project/.build"]]]]]]
        for (name, events, pending, uncertain) in [
            ("approval", [["sequence": 1, "event": ["Approval": approval]]] as [[String: Any]], ["approval"], false),
            ("questions", [["sequence": 1, "event": ["Input": input]], ["sequence": 2, "event": ["Approval": approval]]] as [[String: Any]], ["questions", "approval"], false),
            ("permissions", [["sequence": 1, "event": ["Approval": permission]]] as [[String: Any]], ["permission"], false),
            ("recovery", [] as [[String: Any]], [] as [String], true),
            ("failed", [["sequence": 1, "event": ["TurnCompleted": ["id": "turn-1", "status": "Failed", "output": "API Error: Repeated 529 Overloaded errors. The API is at capacity — this is usually temporary. Try again in a moment."]]]] as [[String: Any]], [] as [String], false),
        ] {
            let (store, execution, directory) = try await fixture()
            defer { try? FileManager.default.removeItem(at: directory) }
            let response: [String: Any] = ["phase": uncertain ? "uncertain" : "ready", "events": events,
                                          "state": ["provider": "codex", "session": ["provider": "codex", "id": "exact-session"], "turn": uncertain || name == "failed" ? NSNull() : "turn-1", "pending_requests": pending, "capabilities": ["native_goal": true], "outcome_uncertain": uncertain]]
            try JSONSerialization.data(withJSONObject: response).write(to: directory.appendingPathComponent("response.json"))
            try await store.write(["messages": [["threadId": "t", "id": "user", "kind": "user", "text": "Continue building the native orchestrator. Keep the project navigation responsive."], ["threadId": "t", "id": "assistant", "kind": "assistant", "text": "The native project index is ready. I need your input before continuing."]]])
            let navigation = NavigationModel(store: store), conversation = ConversationModel(store: store)
            await navigation.refresh(); await conversation.open("t"); conversation.connectExecution(execution)
            navigation.selectedThreadID = "t"
            let window = HeyCodeWindow(navigation: navigation, conversation: conversation)
            window.setContentSize(NSSize(width: 1100, height: 760)); window.center(); window.makeKeyAndOrderFront(nil)
            defer { conversation.suspendExecutionPolling(); window.close() }
            for _ in 0..<60 {
                if name == "failed" ? conversation.thread?.status == "failed" : uncertain ? conversation.canResumeExecution : !conversation.agentRequests.isEmpty { break }
                try await Task.sleep(for: .milliseconds(50))
            }
            XCTAssertEqual(conversation.agentRequests.count, pending.count)
            XCTAssertEqual(conversation.canResumeExecution, uncertain)
            if name == "failed" {
                XCTAssertEqual(conversation.thread?.status, "failed")
                XCTAssertTrue(conversation.canSend)
                XCTAssertTrue(conversation.items.contains { $0.text.contains("529 Overloaded") })
                navigation.updateExecutionThread(try XCTUnwrap(conversation.thread))
            }
            for (theme, appearance) in [("light", NSAppearance.Name.aqua), ("dark", .darkAqua)] {
                window.appearance = NSAppearance(named: appearance)
                try await Task.sleep(for: .milliseconds(250))
                try capture(window, to: output.appendingPathComponent("native-\(name)-\(theme).png"))
                if name == "questions" || name == "approval" {
                    let full = window.frame
                    window.setFrame(NSRect(x: full.minX, y: full.minY, width: 800, height: 550), display: true)
                    try await Task.sleep(for: .milliseconds(250))
                    func descendants(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap(descendants) }
                    let content = try XCTUnwrap(window.contentView)
                    let composer = try XCTUnwrap(descendants(content).compactMap { $0 as? NSTextView }.first { $0.accessibilityIdentifier() == "message-composer" })
                    let frame = content.convert(composer.bounds, from: composer)
                    XCTAssertGreaterThanOrEqual(frame.minY, 0); XCTAssertLessThanOrEqual(frame.maxY, content.bounds.maxY)
                    let label = name == "questions" ? "Continue" : "Allow"
                    func attribute(_ object: NSObject, _ key: String) -> Any? {
                        let selector = NSSelectorFromString(key)
                        return object.responds(to: selector) ? object.perform(selector)?.takeUnretainedValue() : nil
                    }
                    func button(_ value: Any) -> NSObject? {
                        guard let element = value as? NSObject else { return nil }
                        if attribute(element, "accessibilityRole") as? String == "AXButton", attribute(element, "accessibilityLabel") as? String == label { return element }
                        return (attribute(element, "accessibilityChildren") as? [Any] ?? []).lazy.compactMap(button).first
                    }
                    let action = try XCTUnwrap(button(window) as? NSAccessibilityElementProtocol)
                    let actionFrame = content.convert(window.convertFromScreen(action.accessibilityFrame()), from: nil)
                    if content.isFlipped { XCTAssertLessThan(actionFrame.maxY, frame.minY, "Request actions must stay visible above the composer") }
                    else { XCTAssertGreaterThan(actionFrame.minY, frame.maxY, "Request actions must stay visible above the composer") }
                    XCTAssertLessThanOrEqual(actionFrame.maxY, content.bounds.maxY)
                    try capture(window, to: output.appendingPathComponent("native-\(name)-minimum-\(theme).png"))
                    if name == "questions", let scroll = descendants(content).compactMap({ $0 as? NSScrollView }).first(where: { abs($0.bounds.height - 160) < 1 && ($0.documentView?.bounds.height ?? 0) > 200 }), let document = scroll.documentView {
                        scroll.contentView.scroll(to: NSPoint(x: 0, y: document.isFlipped ? document.bounds.height - scroll.contentView.bounds.height : 0)); scroll.reflectScrolledClipView(scroll.contentView)
                        try await Task.sleep(for: .milliseconds(150))
                        try capture(window, to: output.appendingPathComponent("native-questions-minimum-scrolled-\(theme).png"))
                    }
                    window.setFrame(full, display: true)
                }
            }
        }
    }
    @MainActor private func capture(_ window: NSWindow, to url: URL) throws {
        let frame = try XCTUnwrap(window.contentView?.superview)
        frame.layoutSubtreeIfNeeded(); window.displayIfNeeded()
        let bitmap = try XCTUnwrap(frame.bitmapImageRepForCachingDisplay(in: frame.bounds))
        frame.cacheDisplay(in: frame.bounds, to: bitmap)
        try XCTUnwrap(bitmap.representation(using: .png, properties: [:])).write(to: url)
    }

}
