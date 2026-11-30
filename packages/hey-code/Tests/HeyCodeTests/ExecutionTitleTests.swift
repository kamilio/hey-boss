import AppKit
import XCTest
@testable import HeyCode

final class ExecutionTitleTests: XCTestCase {
    func testFailedOrWrongOwnerTitleKeepsFirstMessage() async throws {
        let package = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        for response: [String: Any] in [
            ["ok": true, "node_id": "owner-node", "pending": false, "error": "Codex unavailable"],
            ["ok": true, "node_id": "wrong-node", "pending": false, "title": "Wrong owner's title"]
        ] {
            let directory = package.appendingPathComponent(".build/title-tests-\(UUID().uuidString)")
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: directory) }
            let executable = directory.appendingPathComponent("hey-boss")
            try FileManager.default.copyItem(at: package.appendingPathComponent("Tests/Fixtures/native-agent.rb"), to: executable)
            try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: executable.path)
            try JSONSerialization.data(withJSONObject: response).write(to: directory.appendingPathComponent("title.json"))
            let store = try await HistoryStore(path: ":memory:")
            _ = try await store.json(["op": "executionTargets", "items": [["id": "p", "host": "devbox", "node_id": "owner-node", "cwd": "/project", "title": "Project"]]])
            let execution = NativeAgentExecution(store: store, executable: executable)
            let id = try await execution.newThread(project: "p")
            try await execution.send(id, text: "Make long chats faster", mode: "send")
            _ = try await execution.reconcileTitles()
            var pending: [[String: Any]] = []
            for _ in 0..<100 {
                try await Task.sleep(for: .milliseconds(20))
                pending = try await store.json(["op": "pendingExecutionTitles"])["items"] as? [[String: Any]] ?? []
                if pending.isEmpty { break }
            }
            XCTAssertTrue(pending.isEmpty)
            let detail: ThreadDetail = try await store.call(["op": "thread", "id": id])
            XCTAssertEqual(detail.thread?.title, "Make long chats faster")
            await execution.shutdownTitles()
        }
    }

    @MainActor func testFirstSendReportsResolvedModelAndNamesInBackgroundLocallyAndRemotely() async throws {
        _ = NSApplication.shared
        let package = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        for host in ["local", "devbox"] {
            for provider in ["codex", "claude"] {
                let directory = package.appendingPathComponent(".build/title-tests-\(UUID().uuidString)")
                try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
                defer { try? FileManager.default.removeItem(at: directory) }
                let executable = directory.appendingPathComponent("hey-boss")
                try FileManager.default.copyItem(at: package.appendingPathComponent("Tests/Fixtures/native-agent.rb"), to: executable)
                try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: executable.path)
                let resolved = provider == "codex" ? "gpt-6-sol" : "claude-sonnet-4-6"
                let state: [String: Any] = ["provider": provider, "session": ["provider": provider, "id": "provider-session", "model": ["id": resolved]], "pending_requests": [], "turn": NSNull()]
                try JSONSerialization.data(withJSONObject: ["state": state]).write(to: directory.appendingPathComponent("response.json"))
                try Data("0.3".utf8).write(to: directory.appendingPathComponent("title-delay"))
                let store = try await HistoryStore(path: ":memory:")
                _ = try await store.json(["op": "executionTargets", "items": [["id": "p", "host": host, "node_id": "owner-node", "cwd": "/project", "title": "Project"]]])
                let execution = NativeAgentExecution(store: store, executable: executable)
                let id = try await execution.newThread(project: "p")
                if provider == "claude" { try await execution.configureProvider(id, provider: provider) }
                let model = ConversationModel(store: store)
                model.connectExecution(execution); await model.open(id); model.suspendExecutionPolling()
                model.draft = "Make long chats faster"
                await model.send(); await model.refreshLatest(); model.suspendExecutionPolling()
                XCTAssertNil(model.error)
                XCTAssertEqual(model.thread?.title, "Make long chats faster")
                XCTAssertEqual(model.thread?.model, resolved)
                model.draft = "Typing while the title is generated"
                let start = ContinuousClock.now
                _ = try await execution.reconcileTitles()
                XCTAssertLessThan(start.duration(to: .now), .milliseconds(200), "Naming must not block the caller")
                var changed: [ThreadSummary] = []
                for _ in 0..<100 where changed.isEmpty {
                    try await Task.sleep(for: .milliseconds(20))
                    changed = try await execution.reconcileTitles()
                }
                XCTAssertEqual(changed.first?.title, "Faster Long Conversations")
                await model.refreshLatest()
                XCTAssertEqual(model.thread?.title, "Faster Long Conversations")
                XCTAssertEqual(model.draft, "Typing while the title is generated")
                let calls = try String(contentsOf: directory.appendingPathComponent("calls.jsonl"), encoding: .utf8).split(separator: "\n").map { try JSONSerialization.jsonObject(with: Data($0.utf8)) as! [String: Any] }
                let names = calls.filter { ($0["args"] as? [String])?.prefix(2) == ["agent", "title"] }
                XCTAssertEqual(names.count, 1)
                XCTAssertEqual(names.first?["args"] as? [String], ["agent", "title", "--host", "owner-node"])
                XCTAssertEqual((names.first?["input"] as? [String: Any])?["text"] as? String, "Make long chats faster")
                if host == "local", provider == "codex" {
                    let navigation = NavigationModel(store: store); await navigation.refresh(); navigation.selectedThreadID = id
                    let window = HeyCodeWindow(navigation: navigation, conversation: model)
                    window.makeKeyAndOrderFront(nil)
                    try await Task.sleep(for: .milliseconds(150))
                    let view = try XCTUnwrap(window.contentView?.superview)
                    view.layoutSubtreeIfNeeded(); window.displayIfNeeded()
                    let bitmap = try XCTUnwrap(view.bitmapImageRepForCachingDisplay(in: view.bounds)); view.cacheDisplay(in: view.bounds, to: bitmap)
                    let output = package.deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("out/hey-code-native/models")
                    try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
                    try XCTUnwrap(bitmap.representation(using: .png, properties: [:])).write(to: output.appendingPathComponent("native-resolved-default-and-title.png"))
                    window.close()
                }
                try await model.flushDrafts(); await execution.shutdownTitles(); await execution.shutdownModelDiscovery()
            }
        }
    }
}
