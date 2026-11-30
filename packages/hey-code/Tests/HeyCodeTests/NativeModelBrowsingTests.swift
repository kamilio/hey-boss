import XCTest
@testable import HeyCode

final class NativeModelBrowsingTests: XCTestCase {
    @MainActor private func fixture(host: String = "local") async throws -> (ConversationModel, NativeAgentExecution, URL) {
        let package = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let directory = package.appendingPathComponent(".build/model-browsing-test-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        addTeardownBlock { try FileManager.default.removeItem(at: directory) }
        let executable = directory.appendingPathComponent("hey-boss")
        try FileManager.default.copyItem(at: package.appendingPathComponent("Tests/Fixtures/native-agent.rb"), to: executable)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: executable.path)
        let store = try await HistoryStore(path: ":memory:")
        _ = try await store.json(["op": "executionTargets", "items": [["id": "p", "host": host, "node_id": "owner-node", "cwd": "/owner/project", "title": "Project", "available": true]]])
        try await store.write(["threads": [["id": "a", "projectId": "p", "title": "Saved title", "provider": "codex", "model": "shared-model", "effort": "high", "updatedAt": 123]]])
        for provider in ["codex", "claude"] {
            try JSONSerialization.data(withJSONObject: ["catalog": ["provider": provider, "models": [["selection": ["id": "shared-model"], "label": "\(provider) saved label", "efforts": ["low", "high"]]]]]).write(to: directory.appendingPathComponent("models-\(provider).json"))
        }
        let execution = NativeAgentExecution(store: store, executable: executable)
        let model = ConversationModel(store: store)
        await model.open("a"); model.connectExecution(execution); model.suspendExecutionPolling()
        model.draft = "Keep the exact draft."
        try await model.flushDrafts()
        model.loadModels(); try await loaded(model)
        return (model, execution, directory)
    }
    @MainActor private func loaded(_ model: ConversationModel) async throws {
        for _ in 0..<120 where model.loadingModels { try await Task.sleep(for: .milliseconds(25)) }
        XCTAssertFalse(model.loadingModels)
    }
    private func calls(_ directory: URL) throws -> [[String]] {
        try String(contentsOf: directory.appendingPathComponent("calls.jsonl"), encoding: .utf8).split(separator: "\n").map {
            let call = try XCTUnwrap(JSONSerialization.jsonObject(with: Data($0.utf8)) as? [String: Any])
            return try XCTUnwrap(call["args"] as? [String])
        }
    }
    @MainActor func testBrowsingPreservesSelectionAndAppliesSameIDFromAnotherProviderAtomicallyOnEachHost() async throws {
        for host in ["local", "devbox"] {
            let (model, execution, directory) = try await fixture(host: host)
            var updates = 0
            model.executionDidChange = { _ in updates += 1 }
            let saved = try await model.store.json(["op": "thread", "id": "a"])
            model.browseModels(provider: "claude"); try await loaded(model)
            let browsed = try await model.store.json(["op": "thread", "id": "a"])
            XCTAssertEqual(saved as NSDictionary, browsed as NSDictionary)
            XCTAssertEqual(updates, 0)
            XCTAssertEqual(model.modelPickerProvider, "claude")
            XCTAssertEqual(model.modelPickerModels.first?.title, "claude saved label")
            XCTAssertEqual(model.availableModels.first?.title, "codex saved label")
            XCTAssertEqual(model.thread?.effort, "high")

            // Effort remains attached to the saved Codex model while browsing Claude.
            await model.configureModel(id: "shared-model", effort: "low")
            XCTAssertEqual(model.thread?.provider, "codex"); XCTAssertEqual(model.thread?.effort, "low")
            XCTAssertEqual(model.modelPickerProvider, "claude"); XCTAssertEqual(updates, 1)
            await model.configureModel(id: "shared-model", effort: nil, provider: "claude")
            XCTAssertNil(model.error); XCTAssertEqual(model.thread?.provider, "claude")
            XCTAssertEqual(model.thread?.model, "shared-model"); XCTAssertNil(model.thread?.effort)
            XCTAssertEqual(model.availableModels.first?.title, "claude saved label")
            XCTAssertEqual(model.thread?.title, "Saved title"); XCTAssertEqual(model.thread?.updatedAt, 123)
            XCTAssertEqual(model.draft, "Keep the exact draft."); XCTAssertEqual(updates, 2)
            let storedDraft = try await model.store.json(["op": "draft", "threadId": "a"])
            XCTAssertEqual(storedDraft["text"] as? String, model.draft)
            let found = try await execution.binding("a", create: true)
            let binding = try XCTUnwrap(found)
            XCTAssertEqual(binding["nodeId"] as? String, "owner-node")
            let launch = try XCTUnwrap(binding["launch"] as? [String: Any])
            XCTAssertEqual(launch["provider"] as? String, "claude")
            XCTAssertEqual((launch["model"] as? [String: Any])?["id"] as? String, "shared-model")
            XCTAssertNil(launch["effort"])
            XCTAssertEqual(try calls(directory).count, 2, "Browsing and selection only discover models, never start sessions")
            await execution.shutdownModelDiscovery()
        }
    }
    @MainActor func testFailedAndLateBrowsedCatalogsKeepSavedModelAndItsEffortUsable() async throws {
        let (model, execution, directory) = try await fixture()
        try Data("0.4".utf8).write(to: directory.appendingPathComponent("models-delay-codex"))
        try JSONSerialization.data(withJSONObject: ["catalog": ["provider": "claude", "models": [], "error": "Sign in on the owning host."]]).write(to: directory.appendingPathComponent("models-claude.json"))
        model.loadModels(refresh: true)
        for _ in 0..<60 where try calls(directory).count < 2 { try await Task.sleep(for: .milliseconds(10)) }
        model.browseModels(provider: "claude"); try await loaded(model)
        XCTAssertEqual(model.modelCatalogError, "Sign in on the owning host.")
        XCTAssertTrue(model.modelPickerModels.isEmpty)
        XCTAssertEqual(model.availableModels.first?.title, "codex saved label")
        XCTAssertEqual(model.availableModels.first?.efforts, ["low", "high"])
        await model.configureModel(id: "shared-model", effort: "low")
        XCTAssertNil(model.error); XCTAssertEqual(model.thread?.effort, "low")
        try await Task.sleep(for: .milliseconds(500))
        XCTAssertEqual(model.modelPickerProvider, "claude")
        XCTAssertEqual(model.modelCatalogError, "Sign in on the owning host.", "A delayed other-provider result cannot replace the browsed error")
        model.browseModels(provider: "codex"); try await loaded(model)
        XCTAssertNil(model.modelCatalogError)
        XCTAssertEqual(model.modelPickerModels.first?.title, "codex saved label")
        XCTAssertEqual(try calls(directory).count, 3, "Returning to a provider reuses the shared discovery cache")
        XCTAssertEqual(model.draft, "Keep the exact draft.")
        await execution.shutdownModelDiscovery()
    }
    @MainActor func testChangedOwnerRejectsCrossProviderChoiceWithoutClearingSavedSettings() async throws {
        let (model, execution, _) = try await fixture(host: "devbox")
        model.browseModels(provider: "claude"); try await loaded(model)
        _ = try await model.store.json(["op": "executionTargets", "items": [["id": "p", "host": "devbox", "node_id": "replacement-node", "cwd": "/replacement/project", "title": "Project", "available": true]]])
        await model.configureModel(id: "shared-model", effort: nil, provider: "claude")
        XCTAssertTrue(model.error?.contains("checkout changed") == true)
        let saved: ThreadDetail = try await model.store.call(["op": "thread", "id": "a"])
        XCTAssertEqual(saved.thread?.provider, "codex"); XCTAssertEqual(saved.thread?.model, "shared-model"); XCTAssertEqual(saved.thread?.effort, "high")
        XCTAssertEqual(model.thread?.provider, "codex"); XCTAssertEqual(model.draft, "Keep the exact draft.")
        await execution.shutdownModelDiscovery()
    }
    @MainActor func testBrowsingBeforeSavedCatalogArrivesStillLoadsSavedModelCapabilities() async throws {
        let (model, execution, directory) = try await fixture(host: "devbox")
        model.connectExecution(execution); model.suspendExecutionPolling()
        try Data("0.4".utf8).write(to: directory.appendingPathComponent("models-delay-codex"))
        model.loadModels(refresh: true)
        for _ in 0..<60 where try calls(directory).count < 2 { try await Task.sleep(for: .milliseconds(10)) }
        model.browseModels(provider: "claude")
        model.browseModels(provider: "codex")
        model.browseModels(provider: "claude"); try await loaded(model)
        XCTAssertEqual(model.modelPickerProvider, "claude")
        XCTAssertEqual(model.modelPickerModels.first?.title, "claude saved label")
        for _ in 0..<80 where model.availableModels.first?.title != "codex saved label" { try await Task.sleep(for: .milliseconds(25)) }
        XCTAssertEqual(model.availableModels.first?.title, "codex saved label")
        XCTAssertEqual(model.availableModels.first?.efforts, ["low", "high"])
        XCTAssertEqual(model.modelPickerProvider, "claude"); XCTAssertNil(model.modelCatalogError)
        XCTAssertEqual(model.thread?.provider, "codex"); XCTAssertEqual(model.thread?.effort, "high")
        XCTAssertEqual(try calls(directory).count, 3)
        await execution.shutdownModelDiscovery()
    }
}
