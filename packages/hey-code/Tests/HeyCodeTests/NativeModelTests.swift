import AppKit
import SwiftUI
import XCTest
@testable import HeyCode

final class NativeModelTests: XCTestCase {
    private func fixture(host: String = "local") async throws -> (HistoryStore, NativeAgentExecution, URL) {
        let package = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let directory = package.appendingPathComponent(".build/native-model-test-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        addTeardownBlock { try FileManager.default.removeItem(at: directory) }
        let executable = directory.appendingPathComponent("hey-boss")
        try FileManager.default.copyItem(at: package.appendingPathComponent("Tests/Fixtures/native-agent.rb"), to: executable)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: executable.path)
        let store = try await HistoryStore(path: ":memory:")
        _ = try await store.json(["op": "executionTargets", "items": [["id": "p", "host": host, "node_id": "owner-node", "cwd": "/requested/project", "title": "Project", "available": true]]])
        try await store.write(["threads": [["id": "a", "projectId": "p", "title": "New conversation", "provider": "codex"], ["id": "b", "projectId": "p", "title": "Another conversation", "provider": "claude"]]])
        return (store, NativeAgentExecution(store: store, executable: executable), directory)
    }
    private func calls(_ directory: URL) throws -> [[String]] {
        let file = directory.appendingPathComponent("calls.jsonl")
        guard FileManager.default.fileExists(atPath: file.path) else { return [] }
        return try String(contentsOf: file, encoding: .utf8).split(separator: "\n").map {
            let call = try XCTUnwrap(JSONSerialization.jsonObject(with: Data($0.utf8)) as? [String: Any])
            return try XCTUnwrap(call["args"] as? [String])
        }
    }
    private func response(_ value: [String: Any], at directory: URL, provider: String? = nil) throws {
        try JSONSerialization.data(withJSONObject: value).write(to: directory.appendingPathComponent(provider.map { "models-\($0).json" } ?? "models.json"), options: .atomic)
    }
    @MainActor private func finishLoading(_ model: ConversationModel) async throws {
        for _ in 0..<120 where model.loadingModels { try await Task.sleep(for: .milliseconds(25)) }
        XCTAssertFalse(model.loadingModels)
    }
    func testLocalAndRemoteCatalogsUseImmutableOwnerAndAcceptCanonicalCwd() async throws {
        for host in ["local", "devbox"] {
            let (_, execution, directory) = try await fixture(host: host)
            try response(["cwd": "/canonical/project"], at: directory)
            for provider in ["codex", "claude"] {
                let catalog = try await execution.modelCatalog(project: "p", provider: provider)
                XCTAssertEqual(catalog.models.map(\.id), ["\(provider)-model"])
                XCTAssertEqual(catalog.models.first?.efforts, [])
                XCTAssertEqual(catalog.cwd, "/requested/project")
                XCTAssertEqual(catalog.node, "owner-node")
                XCTAssertNil(catalog.error)
                _ = try await execution.modelCatalog(project: "p", provider: provider)
            }
            XCTAssertEqual(try calls(directory), ["codex", "claude"].map { ["agent", "models", "--host", "owner-node", "--cwd", "/requested/project", "--provider", $0] })
        }
    }
    func testImportedLocalProjectCanChooseModelsWithoutFleetConfiguration() async throws {
        let (store, execution, directory) = try await fixture()
        let source = directory.appendingPathComponent("local-session.jsonl")
        let record: [String: Any] = ["type": "session_meta", "payload": ["id": "local-session", "cwd": directory.path]]
        var data = try JSONSerialization.data(withJSONObject: record)
        data.append(10); try data.write(to: source)
        let imported = try await store.json(["op": "import", "provider": "codex", "path": source.path, "ownerNodeId": "owner-node"])
        let detail: ThreadDetail = try await store.call(["op": "thread", "id": try XCTUnwrap(imported["threadId"] as? String)])
        let project = try XCTUnwrap(detail.thread?.projectId)
        let id = try await execution.newThread(project: project)
        _ = try await execution.synchronizeTargets()
        try response(["node_id": "actual-local-node"], at: directory)
        for provider in ["codex", "claude"] {
            try await execution.configureProvider(id, provider: provider)
            let catalog = try await execution.modelCatalog(project: project, provider: provider)
            XCTAssertEqual(catalog.node, "", "Keep the local target's stored identity for the atomic selection guard")
            XCTAssertEqual(catalog.cwd, directory.path)
            XCTAssertEqual(catalog.models.map(\.id), ["\(provider)-model"])
            try await execution.configureModel(id, provider: provider, model: "\(provider)-model", node: catalog.node, cwd: catalog.cwd)
            let selected: ThreadDetail = try await store.call(["op": "thread", "id": id])
            XCTAssertEqual(selected.thread?.model, "\(provider)-model")
        }
        XCTAssertEqual(try calls(directory).filter { $0.starts(with: ["agent", "models"]) }, ["codex", "claude"].map {
            ["agent", "models", "--host", "local", "--cwd", directory.path, "--provider", $0]
        })
        XCTAssertFalse(try calls(directory).contains { $0.starts(with: ["agent", "session"]) })
        try response(["node_id": ""], at: directory)
        do { _ = try await execution.modelCatalog(project: project, provider: "codex", refresh: true); XCTFail("The local harness must report its machine identity") }
        catch { XCTAssertTrue(error.localizedDescription.contains("execution owner")) }
    }
    @MainActor func testAdvertisedEffortChoicesPersistAndReachLocalAndRemoteLaunches() async throws {
        for host in ["local", "devbox"] {
            let (store, execution, directory) = try await fixture(host: host)
            for (provider, id) in [("codex", "a"), ("claude", "b")] {
                try response(["catalog": ["provider": provider, "models": [["selection": ["id": "exact-model"], "label": "Exact model", "efforts": ["low", "high"]]]]], at: directory)
                let model = ConversationModel(store: store)
                await model.open(id); model.connectExecution(execution); model.suspendExecutionPolling()
                model.draft = "Keep my draft"
                model.loadModels(); try await finishLoading(model)
                XCTAssertEqual(model.availableModels.first?.efforts, ["low", "high"])
                await model.configureModel(id: "exact-model", effort: "high")
                XCTAssertEqual(model.thread?.effort, "high"); XCTAssertNil(model.error)
                await model.configureModel(id: "exact-model", effort: "ultra")
                XCTAssertEqual(model.thread?.effort, "high", "A valid provider level must still be advertised by this model")
                await model.configureModel(id: "exact-model", effort: nil)
                XCTAssertNil(model.thread?.effort, "Default clears an explicit effort without changing models")
                await model.configureModel(id: "exact-model", effort: "low")
                XCTAssertEqual(model.draft, "Keep my draft")
                let found = try await execution.binding(id, create: true)
                let binding = try XCTUnwrap(found)
                XCTAssertEqual((binding["launch"] as? [String: Any])?["effort"] as? String, "low")
                XCTAssertEqual(binding["nodeId"] as? String, "owner-node")
                XCTAssertEqual(try calls(directory).filter { $0.starts(with: ["agent", "session"]) }.count, 0, "Choosing effort must not start inference")
                try await model.flushDrafts()
            }
        }
    }
    func testMalformedEffortCapabilitiesRejectTheCatalog() async throws {
        let (_, execution, directory) = try await fixture()
        for efforts in ["high", ["high", "high"], [""], ["future-level"], [1]] as [Any] {
            try response(["catalog": ["provider": "codex", "models": [["selection": ["id": "model"], "label": "Model", "efforts": efforts]]]], at: directory)
            do { _ = try await execution.modelCatalog(project: "p", provider: "codex", refresh: true); XCTFail("Malformed effort metadata was accepted") }
            catch { XCTAssertTrue(error.localizedDescription.contains("model choice")) }
        }
    }
    func testSharedDiscoverySurvivesCancelledWaiterAndBoundsActiveProcesses() async throws {
        let (store, execution, directory) = try await fixture()
        try Data("0.8".utf8).write(to: directory.appendingPathComponent("models-delay-codex"))
        try Data("0.2".utf8).write(to: directory.appendingPathComponent("models-delay-claude"))
        let first = Task { try await execution.modelCatalog(project: "p", provider: "codex") }
        for _ in 0..<60 where try calls(directory).isEmpty { try await Task.sleep(for: .milliseconds(10)) }
        first.cancel()
        let same = Task { try await execution.modelCatalog(project: "p", provider: "codex") }
        let other = Task { try await execution.modelCatalog(project: "p", provider: "claude") }
        _ = try await store.json(["op": "executionTargets", "items": [
            ["id": "q", "node_id": "other-node", "host": "devbox", "cwd": "/other/project", "available": true],
            ["id": "r", "node_id": "third-node", "host": "another-devbox", "cwd": "/third/project", "available": true]
        ]])
        let third = Task { try await execution.modelCatalog(project: "q", provider: "codex") }
        for _ in 0..<60 where try calls(directory).count < 2 { try await Task.sleep(for: .milliseconds(10)) }
        let fourth = Task { try await execution.modelCatalog(project: "r", provider: "claude") }
        try await Task.sleep(for: .milliseconds(120))
        XCTAssertEqual(try calls(directory).count, 2, "Only two owner discoveries may run at once")
        XCTAssertTrue(try calls(directory).allSatisfy { $0.last == "codex" }, "A second provider waits behind its owning machine's lookup")
        let shared = try await same.value, second = try await other.value, last = try await third.value, another = try await fourth.value
        _ = try? await first.value
        XCTAssertEqual(shared.models.first?.id, "codex-model")
        XCTAssertEqual(second.models.first?.id, "claude-model")
        XCTAssertEqual(last.node, "other-node")
        XCTAssertEqual(another.node, "third-node")
        XCTAssertEqual(try calls(directory).count, 4, "Canceled UI waiters must reuse the shared discovery")
    }
    func testSearchingSlowRemoteProvidersDoesNotDelayLocalDiscovery() async throws {
        let (store, execution, directory) = try await fixture(host: "devbox")
        try Data("1.5".utf8).write(to: directory.appendingPathComponent("models-delay-codex"))
        try Data("0.1".utf8).write(to: directory.appendingPathComponent("models-delay-claude"))
        _ = try await store.json(["op": "executionTargets", "items": [["id": "local-project", "node_id": "local-node", "host": "local", "cwd": directory.path, "available": true]]])
        let remoteCodex = Task { try await execution.modelCatalog(project: "p", provider: "codex") }
        for _ in 0..<100 where try calls(directory).isEmpty { try await Task.sleep(for: .milliseconds(10)) }
        let remoteClaude = Task { try await execution.modelCatalog(project: "p", provider: "claude") }
        try await Task.sleep(for: .milliseconds(100))
        let start = ContinuousClock.now
        let local = try await execution.modelCatalog(project: "local-project", provider: "claude")
        XCTAssertLessThan(start.duration(to: .now), .milliseconds(700), "A healthy local catalog must not wait for the remote provider")
        XCTAssertEqual(local.node, "local-node")
        XCTAssertEqual(try calls(directory).map { $0[3] }, ["owner-node", "local-node"], "The second remote provider must leave capacity for another machine")
        _ = try await remoteCodex.value; _ = try await remoteClaude.value
        _ = try await execution.modelCatalog(project: "local-project", provider: "claude")
        XCTAssertEqual(try calls(directory).count, 3, "The admitted local catalog is cached normally")
    }
    func testCancellingOwnedModelCommandTerminatesItsCLIGracefully() async throws {
        let (_, execution, directory) = try await fixture()
        try Data().write(to: directory.appendingPathComponent("models-track-process"))
        try Data("1.5".utf8).write(to: directory.appendingPathComponent("models-delay"))
        let command = Task { try await execution.run(["agent", "models", "--host", "owner-node", "--cwd", "/requested/project", "--provider", "codex"], input: [:]) }
        let pidFile = directory.appendingPathComponent("models-pid-codex")
        for _ in 0..<100 where !FileManager.default.fileExists(atPath: pidFile.path) { try await Task.sleep(for: .milliseconds(10)) }
        let pid = try XCTUnwrap(Int32(String(contentsOf: pidFile, encoding: .utf8)))
        let start = ContinuousClock.now
        command.cancel()
        do { _ = try await command.value; XCTFail("The canceled lookup must not publish a catalog") }
        catch is CancellationError {}
        XCTAssertLessThan(start.duration(to: .now), .milliseconds(500))
        XCTAssertTrue(FileManager.default.fileExists(atPath: directory.appendingPathComponent("models-terminated-codex").path), "SIGTERM lets the CLI reap its owned provider process")
        let alive = kill(pid, 0), failure = errno
        XCTAssertEqual(alive, -1)
        XCTAssertEqual(failure, ESRCH)
    }
    func testShutdownDrainsSharedDiscoveriesAndRejectsQueuedAndNewLookups() async throws {
        for host in ["local", "devbox"] {
            let (store, execution, directory) = try await fixture(host: host)
            try Data().write(to: directory.appendingPathComponent("models-track-process"))
            try Data("5".utf8).write(to: directory.appendingPathComponent("models-delay"))
            _ = try await store.json(["op": "executionTargets", "items": [["id": "q", "node_id": "other-node", "host": host, "cwd": "/other/project", "available": true]]])
            let first = Task { try await execution.modelCatalog(project: "p", provider: "codex") }
            let second = Task { try await execution.modelCatalog(project: "q", provider: "claude") }
            let providers = ["codex", "claude"]
            for _ in 0..<100 where !providers.allSatisfy({ FileManager.default.fileExists(atPath: directory.appendingPathComponent("models-pid-\($0)").path) }) {
                try await Task.sleep(for: .milliseconds(10))
            }
            let pids = try providers.map { try XCTUnwrap(Int32(String(contentsOf: directory.appendingPathComponent("models-pid-\($0)"), encoding: .utf8))) }
            let shared = Task { try await execution.modelCatalog(project: "p", provider: "codex") }
            let queued = Task { try await execution.modelCatalog(project: "p", provider: "claude") }
            try await Task.sleep(for: .milliseconds(100))
            XCTAssertEqual(try calls(directory).count, 2)
            let start = ContinuousClock.now
            await execution.shutdownModelDiscovery()
            for task in [first, second, shared, queued] {
                do { _ = try await task.value; XCTFail("Shutdown must reject active and waiting lookups") }
                catch is CancellationError {}
            }
            XCTAssertLessThan(start.duration(to: .now), .milliseconds(500))
            for (provider, pid) in zip(providers, pids) {
                XCTAssertTrue(FileManager.default.fileExists(atPath: directory.appendingPathComponent("models-terminated-\(provider)").path))
                let alive = kill(pid, 0), failure = errno
                XCTAssertEqual(alive, -1); XCTAssertEqual(failure, ESRCH)
            }
            do { _ = try await execution.modelCatalog(project: "p", provider: "codex"); XCTFail("A closed execution client must not restart discovery") }
            catch is CancellationError {}
            await execution.shutdownModelDiscovery()
            XCTAssertEqual(try calls(directory).count, 2)
        }
    }
    func testShutdownKillsModelCLIThatIgnoresGracefulTermination() async throws {
        let (_, execution, directory) = try await fixture()
        for name in ["models-track-process", "models-ignore-term"] { try Data().write(to: directory.appendingPathComponent(name)) }
        try Data("10".utf8).write(to: directory.appendingPathComponent("models-delay"))
        let lookup = Task { try await execution.modelCatalog(project: "p", provider: "codex") }
        let pidFile = directory.appendingPathComponent("models-pid-codex")
        for _ in 0..<100 where !FileManager.default.fileExists(atPath: pidFile.path) { try await Task.sleep(for: .milliseconds(10)) }
        let pid = try XCTUnwrap(Int32(String(contentsOf: pidFile, encoding: .utf8)))
        let start = ContinuousClock.now
        await execution.shutdownModelDiscovery()
        do { _ = try await lookup.value; XCTFail("The canceled lookup must not publish a catalog") }
        catch is CancellationError {}
        XCTAssertGreaterThanOrEqual(start.duration(to: .now), .seconds(2))
        XCTAssertLessThan(start.duration(to: .now), .seconds(4))
        XCTAssertTrue(FileManager.default.fileExists(atPath: directory.appendingPathComponent("models-terminated-codex").path))
        let alive = kill(pid, 0), failure = errno
        XCTAssertEqual(alive, -1); XCTAssertEqual(failure, ESRCH)
    }
    func testPendingErrorRetryAndInvalidOwner() async throws {
        let (_, execution, directory) = try await fixture(host: "devbox")
        try Data().write(to: directory.appendingPathComponent("models-pending"))
        try response(["catalog": ["provider": "codex", "models": [], "error": "Sign in on the execution host."]], at: directory)
        let failed = try await execution.modelCatalog(project: "p", provider: "codex")
        XCTAssertEqual(failed.error, "Sign in on the execution host.")
        XCTAssertEqual(try calls(directory).count, 2)
        _ = try await execution.modelCatalog(project: "p", provider: "codex")
        XCTAssertEqual(try calls(directory).count, 2, "Errors have a short cache to prevent discovery loops")
        try FileManager.default.removeItem(at: directory.appendingPathComponent("models.json"))
        try Data().write(to: directory.appendingPathComponent("models-pending"))
        let recovered = try await execution.modelCatalog(project: "p", provider: "codex", refresh: true)
        XCTAssertEqual(recovered.models.first?.id, "codex-model")
        XCTAssertEqual(try calls(directory).filter { $0.contains("--refresh") }.count, 1, "Only the initial retry request invalidates the owner's cache; pending polls must coalesce")
        for wrong in [["node_id": "another-node"], ["provider": "claude"], ["cwd": "relative"]] {
            try response(wrong, at: directory)
            do { _ = try await execution.modelCatalog(project: "p", provider: "codex", refresh: true); XCTFail("Wrong owner accepted") }
            catch { XCTAssertTrue(error.localizedDescription.contains("execution owner")) }
        }
    }
    func testChangedInventoryRejectsArrivalAndModelMutation() async throws {
        let (store, execution, directory) = try await fixture()
        let catalog = try await execution.modelCatalog(project: "p", provider: "codex")
        try Data("0.3".utf8).write(to: directory.appendingPathComponent("models-delay"))
        let loading = Task { try await execution.modelCatalog(project: "p", provider: "codex", refresh: true) }
        for _ in 0..<60 where try calls(directory).count < 2 { try await Task.sleep(for: .milliseconds(10)) }
        _ = try await store.json(["op": "executionTargets", "items": [["id": "p", "host": "devbox", "node_id": "replacement-node", "cwd": "/replacement/project", "available": true]]])
        do { _ = try await loading.value; XCTFail("A stale owner catalog was displayed") }
        catch { XCTAssertTrue(error.localizedDescription.contains("host changed")) }
        do { try await execution.configureModel("a", provider: "codex", model: "codex-model", node: catalog.node, cwd: catalog.cwd); XCTFail("A stale owner model was selected") }
        catch { XCTAssertTrue(error.localizedDescription.contains("checkout changed")) }
        let detail: ThreadDetail = try await store.call(["op": "thread", "id": "a"])
        XCTAssertNil(detail.thread?.model)
    }
    @MainActor func testLazyLoadingSelectionChangesAndSavedPin() async throws {
        let (store, execution, directory) = try await fixture()
        try await store.write(["threads": [["id": "a", "projectId": "p", "title": "New conversation", "provider": "codex", "model": "saved-exact", "effort": "high"]]])
        let model = ConversationModel(store: store)
        model.connectExecution(execution); defer { model.suspendExecutionPolling() }
        await model.open("a"); model.suspendExecutionPolling(); model.draft = "Keep my draft"
        XCTAssertTrue(try calls(directory).isEmpty, "Opening a chat must not discover provider models")
        XCTAssertEqual(model.availableModels.map(\.id), ["saved-exact"])
        XCTAssertEqual(model.thread?.effort, "high")
        try Data("0.2".utf8).write(to: directory.appendingPathComponent("models-delay"))
        model.loadModels()
        await model.open("b"); model.suspendExecutionPolling(); model.loadModels()
        try await finishLoading(model)
        XCTAssertEqual(model.availableModels.map(\.id), ["claude-model"])
        await model.open("a"); model.suspendExecutionPolling(); model.loadModels()
        try await finishLoading(model)
        XCTAssertEqual(model.availableModels.map(\.id), ["saved-exact", "codex-model"])
        XCTAssertEqual(try calls(directory).count, 2)
        var changed: [String] = []
        model.executionDidChange = { changed.append($0.model ?? "") }
        await model.configureModel(id: "codex-model", effort: nil)
        XCTAssertEqual(model.thread?.model, "codex-model"); XCTAssertNil(model.thread?.effort)
        XCTAssertEqual(model.draft, "Keep my draft"); XCTAssertEqual(changed, ["codex-model"])
        XCTAssertEqual(try calls(directory).count, 2, "Selecting a model must not launch a provider session")
        _ = try await store.json(["op": "bindExecution", "threadId": "a", "session": "bound"])
        await model.refreshLatest()
        XCTAssertFalse(model.canChooseModel); XCTAssertTrue(model.availableModels.isEmpty)
        model.loadModels()
        await model.configureModel(id: "saved-exact", effort: nil)
        XCTAssertEqual(model.thread?.model, "codex-model")
        XCTAssertEqual(try calls(directory).count, 2)
        try await model.flushDrafts()
    }
    @MainActor func testBoundChatKeepsExactSavedModelAndEffortWithoutDiscovery() async throws {
        let (store, execution, directory) = try await fixture()
        try await store.write(["threads": [["id": "a", "projectId": "p", "title": "Existing conversation", "provider": "codex", "model": "saved-exact", "effort": "high"]]])
        _ = try await store.json(["op": "bindExecution", "threadId": "a", "session": "bound"])
        let model = ConversationModel(store: store)
        await model.open("a"); model.connectExecution(execution); model.suspendExecutionPolling()
        model.loadModels()
        XCTAssertFalse(model.canChooseModel); XCTAssertFalse(model.canChooseProvider)
        XCTAssertEqual(model.thread?.model, "saved-exact"); XCTAssertEqual(model.thread?.effort, "high")
        XCTAssertTrue(model.availableModels.isEmpty); XCTAssertFalse(model.loadingModels)
        XCTAssertTrue(try calls(directory).isEmpty)
    }
    @MainActor func testProviderRailKeyboardKeepsNavigationSeparateFromActivationAndPreservesEditing() async throws {
        _ = NSApplication.shared
        let (store, execution, directory) = try await fixture()
        try response(["catalog": ["provider": "codex", "models": [["selection": ["id": "codex-model"], "label": "Codex model", "efforts": ["low", "high"]]]]], at: directory, provider: "codex")
        try await store.write(["threads": [["id": "a", "projectId": "p", "title": "New conversation", "provider": "codex", "model": "codex-model", "effort": "high"]]])
        let model = ConversationModel(store: store), navigation = NavigationModel(store: store)
        model.connectExecution(execution); defer { model.suspendExecutionPolling() }
        await navigation.refresh(); await model.open("a"); model.suspendExecutionPolling(); model.draft = "Keep this draft and caret."
        var configured: [String] = []
        let configure = try XCTUnwrap(model.actions.configureProvider)
        model.actions.configureProvider = { id, provider in configured.append(provider); try await configure(id, provider) }
        let window = HeyCodeWindow(navigation: navigation, conversation: model)
        window.center(); window.makeKeyAndOrderFront(nil); NSApp.activate(ignoringOtherApps: true)
        defer { window.close() }
        func descendants(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap(descendants) }
        func settle() async throws { try await Task.sleep(for: .milliseconds(100)); window.contentView?.layoutSubtreeIfNeeded() }
        func key(_ target: NSWindow, _ text: String, code: UInt16, modifiers: NSEvent.ModifierFlags = []) async throws {
            let event = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: modifiers, timestamp: 0, windowNumber: target.windowNumber, context: nil, characters: text, charactersIgnoringModifiers: text.lowercased(), isARepeat: false, keyCode: code))
            if modifiers.contains(.command) { _ = target.performKeyEquivalent(with: event) }
            else {
                NSApp.postEvent(event, atStart: true)
                NSApp.sendEvent(try XCTUnwrap(NSApp.nextEvent(matching: .keyDown, until: Date(), inMode: .default, dequeue: true)))
            }
            try await settle()
        }
        try await settle()
        let composer = try XCTUnwrap(descendants(try XCTUnwrap(window.contentView)).compactMap { $0 as? NSTextView }.first { $0.accessibilityIdentifier() == "message-composer" })
        XCTAssertTrue(window.makeFirstResponder(composer)); composer.setSelectedRange(NSRange(location: 5, length: 4))
        try await key(window, "M", code: 46, modifiers: [.command, .shift])
        let panel = try XCTUnwrap(window.childWindows?.compactMap { $0 as? ModelPopover.Panel }.first { $0.isVisible })
        try await finishLoading(model)
        let search = try XCTUnwrap(panel.firstResponder as? NSTextView)
        try await key(panel, "\u{f702}", code: 123)
        XCTAssertFalse(panel.firstResponder === search, "Empty-query Left enters the selected provider")
        try response(["catalog": ["provider": "codex", "models": [["selection": ["id": "codex-model"], "label": "Codex model"]]]], at: directory, provider: "codex")
        model.loadModels(refresh: true); try await finishLoading(model); try await settle()
        XCTAssertEqual(panel.frame.width, 362, accuracy: 1)
        XCTAssertFalse(panel.firstResponder === search, "A late catalog removing effort must not take focus from the rail")
        try response(["catalog": ["provider": "codex", "models": [["selection": ["id": "codex-model"], "label": "Codex model", "efforts": ["low", "high"]]]]], at: directory, provider: "codex")
        model.loadModels(refresh: true); try await finishLoading(model); try await settle()
        XCTAssertFalse(panel.firstResponder === search, "Adding effort must retain rail focus too")
        try await key(panel, "E", code: 14, modifiers: [.command, .shift])
        XCTAssertFalse(panel.firstResponder === search)
        try await key(panel, "l", code: 37); try await key(panel, "\r", code: 36)
        XCTAssertEqual(model.thread?.effort, "low", "The effort shortcut must move focus out of the rail")
        guard model.thread?.effort == "low" else { return }
        try response(["catalog": ["provider": "codex", "models": [["selection": ["id": "codex-model"], "label": "Codex model"]]]], at: directory, provider: "codex")
        model.loadModels(refresh: true); try await finishLoading(model); try await settle()
        XCTAssertTrue(panel.firstResponder === search, "Removing the focused effort pane returns to search")
        guard panel.firstResponder === search else { return }
        try await key(panel, "\u{f702}", code: 123)
        try FileManager.default.removeItem(at: directory.appendingPathComponent("models-codex.json"))
        try await key(panel, "\u{f701}", code: 125)
        XCTAssertEqual(model.thread?.provider, "codex"); XCTAssertTrue(configured.isEmpty, "Arrows only move focus")
        try await key(panel, "\u{f703}", code: 124)
        XCTAssertTrue(panel.firstResponder === search); XCTAssertEqual(search.string, "")
        try await key(panel, "\u{f702}", code: 123)
        try await key(panel, "\u{f700}", code: 126)
        try await key(panel, "\r", code: 36)
        try await finishLoading(model); try await settle()
        XCTAssertEqual(model.modelPickerProvider, "claude", "Up wraps from the browsed Codex provider to Claude")
        XCTAssertEqual(model.modelPickerModels.map(\.id), ["claude-model"])
        XCTAssertEqual(model.availableModels.map(\.id), ["codex-model"])
        XCTAssertTrue(configured.isEmpty, "Browsing must not configure the chat's provider")
        XCTAssertEqual(model.thread?.provider, "codex"); XCTAssertEqual(model.thread?.model, "codex-model"); XCTAssertEqual(model.thread?.effort, "low")
        XCTAssertEqual(model.draft, "Keep this draft and caret.")
        XCTAssertTrue(panel.firstResponder === search, "Activation returns to search")
        search.insertText("model", replacementRange: NSRange(location: 0, length: 0)); search.setSelectedRange(NSRange(location: 0, length: 0))
        try await key(panel, "\u{f702}", code: 123)
        XCTAssertTrue(panel.firstResponder === search, "Left at the start of a nonempty query edits text")
        XCTAssertTrue(model.searchingModels, "A nonempty query hides the provider rail")
        search.insertText("   ", replacementRange: NSRange(location: 0, length: search.string.utf16.count))
        try await settle()
        XCTAssertFalse(model.searchingModels, "Whitespace retains the provider rail")
        search.setSelectedRange(NSRange(location: 1, length: 2))
        try await key(panel, "\t", code: 48, modifiers: .shift)
        XCTAssertFalse(panel.firstResponder === search, "Shift+Tab enters the visible rail with a whitespace query")
        try await key(panel, "\u{f703}", code: 124)
        XCTAssertTrue(panel.firstResponder === search); XCTAssertEqual(search.string, "   ")
        XCTAssertEqual(search.selectedRange(), NSRange(location: 1, length: 2), "Returning from the rail preserves the search selection")
        try await key(panel, "\t", code: 48, modifiers: .shift)
        for modifiers: NSEvent.ModifierFlags in [.shift, .option, .control, .command] {
            try await key(panel, "\u{f701}", code: 125, modifiers: modifiers)
        }
        try await key(panel, "\r", code: 36)
        XCTAssertTrue(panel.firstResponder === search); XCTAssertTrue(configured.isEmpty, "Activating the browsed provider is a no-op")
        XCTAssertEqual(model.modelPickerProvider, "claude")
        try await key(panel, "\t", code: 48, modifiers: .shift)
        try await key(panel, "\u{f701}", code: 125)
        try await key(panel, " ", code: 49)
        try await finishLoading(model); try await settle()
        XCTAssertEqual(model.modelPickerProvider, "codex", "Down wraps from Claude and Space browses Codex")
        XCTAssertTrue(configured.isEmpty)
        XCTAssertEqual(model.thread?.provider, "codex"); XCTAssertEqual(model.thread?.model, "codex-model"); XCTAssertEqual(model.thread?.effort, "low")
        XCTAssertTrue(panel.firstResponder === search); XCTAssertEqual(search.string, "   ")
        search.selectAll(nil); search.insertText("", replacementRange: NSRange(location: NSNotFound, length: 0))
        for modifiers: NSEvent.ModifierFlags in [.shift, .option, [.option, .shift], .control, .command] {
            try await key(panel, "\u{f702}", code: 123, modifiers: modifiers)
            XCTAssertTrue(panel.firstResponder === search, "Modified Left stays in the editor")
        }
        try await key(panel, "\u{f702}", code: 123)
        XCTAssertFalse(panel.firstResponder === search)
        var release: CheckedContinuation<Void, Never>?
        defer { release?.resume() }
        model.actions.configureProvider = { id, provider in
            configured.append(provider)
            await withCheckedContinuation { release = $0 }
            try await configure(id, provider)
        }
        let pendingChange = Task { await model.configureProvider("claude") }
        for _ in 0..<40 where release == nil { try await Task.sleep(for: .milliseconds(25)) }
        try await settle()
        XCTAssertTrue(model.configuringModel)
        XCTAssertTrue(panel.firstResponder === search, "Disabling a focused rail returns to search")
        try await key(panel, "\u{f702}", code: 123)
        XCTAssertTrue(panel.firstResponder === search, "Empty-query Left cannot enter a disabled rail")
        try await key(panel, "\r", code: 36); try await key(panel, " ", code: 49)
        XCTAssertEqual(configured, ["claude"], "Only the explicit pending change may configure a provider")
        search.insertText("model", replacementRange: NSRange(location: 0, length: search.string.utf16.count))
        try await key(panel, "\u{f701}", code: 125); try await key(panel, "\r", code: 36)
        XCTAssertEqual(model.thread?.provider, "codex", "Search keyboard activation is disabled while configuration is pending")
        XCTAssertEqual(configured, ["claude"])
        release?.resume(); release = nil; _ = await pendingChange.value
        try await finishLoading(model); try await settle()
        XCTAssertTrue(panel.firstResponder === search, "A configuration reply must not take focus back")
        search.selectAll(nil); search.insertText("", replacementRange: NSRange(location: NSNotFound, length: 0))
        search.setMarkedText("x", selectedRange: NSRange(location: 1, length: 0), replacementRange: NSRange(location: 0, length: 0))
        try await settle()
        XCTAssertTrue(model.searchingModels, "Marked nonempty text hides the rail without committing composition")
        try await key(panel, "\t", code: 48, modifiers: .shift)
        XCTAssertTrue(panel.firstResponder === search, "IME composition must not enter the provider rail")
        XCTAssertTrue(search.hasMarkedText())
        XCTAssertEqual(configured, ["claude"])
        search.setMarkedText("", selectedRange: NSRange(location: 0, length: 0), replacementRange: NSRange(location: NSNotFound, length: 0))
        try await settle()
        XCTAssertFalse(model.searchingModels, "Removing the candidate restores the rail")
        search.unmarkText()
        try await key(panel, "\u{1b}", code: 53)
        XCTAssertFalse(panel.isVisible); XCTAssertTrue(window.firstResponder === composer)
        XCTAssertEqual(model.draft, "Keep this draft and caret."); XCTAssertEqual(composer.selectedRange(), NSRange(location: 5, length: 4))
        try await model.flushDrafts()
    }

    @MainActor func testChangedCheckoutDismissesSearchAndPreservesComposerDraftAndCaret() async throws {
        _ = NSApplication.shared
        let (store, execution, _) = try await fixture(host: "devbox")
        addTeardownBlock { await execution.shutdownModelDiscovery() }
        var target: [String: Any] = ["id": "p", "host": "devbox", "node_id": "owner-node", "cwd": "/requested/project", "repository": "owner/project", "title": "Project", "available": true]
        _ = try await store.json(["op": "executionTargets", "items": [target]])
        let model = ConversationModel(store: store), navigation = NavigationModel(store: store)
        model.connectExecution(execution); defer { model.suspendExecutionPolling() }
        await navigation.refresh(); await model.open("a"); model.suspendExecutionPolling()
        model.draft = "Keep this draft and caret."
        let window = HeyCodeWindow(navigation: navigation, conversation: model)
        window.center(); window.makeKeyAndOrderFront(nil); NSApp.activate(ignoringOtherApps: true)
        defer { window.close() }
        func descendants(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap(descendants) }
        func settle() async throws { try await Task.sleep(for: .milliseconds(120)); window.contentView?.layoutSubtreeIfNeeded() }
        try await settle()
        let composer = try XCTUnwrap(descendants(try XCTUnwrap(window.contentView)).compactMap { $0 as? NSTextView }.first { $0.accessibilityIdentifier() == "message-composer" })
        for field in ["node_id", "cwd"] {
            XCTAssertTrue(window.makeFirstResponder(composer)); composer.setSelectedRange(NSRange(location: 5, length: 4))
            let key = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [.command, .shift], timestamp: 0, windowNumber: window.windowNumber, context: nil, characters: "M", charactersIgnoringModifiers: "m", isARepeat: false, keyCode: 46))
            XCTAssertTrue(window.performKeyEquivalent(with: key)); try await settle(); try await finishLoading(model)
            let panel = try XCTUnwrap(window.childWindows?.compactMap { $0 as? ModelPopover.Panel }.first { $0.isVisible })
            let search = try XCTUnwrap(panel.firstResponder as? NSTextView)
            XCTAssertEqual(search.string, "", "Reopening starts with an empty query on the current checkout")
            search.insertText("claude", replacementRange: NSRange(location: 0, length: 0))
            try await finishLoading(model); try await settle()
            XCTAssertTrue(model.searchingModels)
            target["title"] = "Renamed \(field)"; target["icon"] = "\(field).svg"
            _ = try await store.json(["op": "executionTargets", "items": [target]])
            await model.refreshLatest(); try await settle()
            XCTAssertTrue(panel.isVisible, "Cosmetic project metadata must preserve the open search")
            XCTAssertEqual(search.string, "claude"); XCTAssertTrue(model.searchingModels)
            target[field] = field == "node_id" ? "replacement-node" : "/replacement/project"
            _ = try await store.json(["op": "executionTargets", "items": [target]])
            await model.refreshLatest(); try await settle()
            XCTAssertFalse(panel.isVisible, "An execution owner or directory change dismisses stale search context")
            XCTAssertFalse(model.searchingModels)
            XCTAssertTrue(window.firstResponder === composer)
            XCTAssertEqual(composer.selectedRange(), NSRange(location: 5, length: 4))
            XCTAssertEqual(model.thread?.id, "a"); XCTAssertEqual(model.draft, "Keep this draft and caret.")
        }
        try await model.flushDrafts()
    }

    @MainActor func testNativePickerKeepsPanelSearchAndDraftAcrossLoadingAndRetry() async throws {
        _ = NSApplication.shared
        NSApp.accessibilitySetValue(true, forAttribute: .init(rawValue: "AXEnhancedUserInterface"))
        defer { NSApp.accessibilitySetValue(false, forAttribute: .init(rawValue: "AXEnhancedUserInterface")) }
        let (store, execution, directory) = try await fixture()
        let package = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let recordedCatalog = try JSONSerialization.jsonObject(with: Data(contentsOf: package.appendingPathComponent("Tests/Fixtures/native-model-catalog.json")))
        try response(["catalog": recordedCatalog], at: directory, provider: "codex")
        try response(["catalog": ["provider": "claude", "models": [], "error": "Sign in to Claude on this host."]], at: directory, provider: "claude")
        try Data("0.6".utf8).write(to: directory.appendingPathComponent("models-delay"))
        let model = ConversationModel(store: store), navigation = NavigationModel(store: store)
        model.connectExecution(execution); defer { model.suspendExecutionPolling() }
        await navigation.refresh(); await model.open("a"); model.suspendExecutionPolling(); model.draft = "Keep this draft and caret."
        var providerConfigurations = 0
        let configureProvider = try XCTUnwrap(model.actions.configureProvider)
        model.actions.configureProvider = { id, provider in providerConfigurations += 1; try await configureProvider(id, provider) }
        let window = HeyCodeWindow(navigation: navigation, conversation: model)
        window.center(); window.makeKeyAndOrderFront(nil); NSApp.activate(ignoringOtherApps: true)
        defer { window.close() }
        func descendants(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap(descendants) }
        func settle() async throws { try await Task.sleep(for: .milliseconds(120)); window.contentView?.layoutSubtreeIfNeeded(); window.displayIfNeeded() }
        func key(_ target: NSWindow, _ text: String, code: UInt16, modifiers: NSEvent.ModifierFlags = []) throws {
            let event = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: modifiers, timestamp: 0, windowNumber: target.windowNumber, context: nil, characters: text, charactersIgnoringModifiers: text.lowercased(), isARepeat: false, keyCode: code))
            if modifiers.contains(.command) { XCTAssertTrue(target.performKeyEquivalent(with: event)) } else { target.sendEvent(event) }
        }
        func press(_ identifier: String, in root: NSWindow) throws {
            func attribute(_ object: NSObject, _ name: String) -> Any? {
                let selector = NSSelectorFromString(name)
                return object.responds(to: selector) ? object.perform(selector)?.takeUnretainedValue() : nil
            }
            func find(_ element: NSObject) -> NSObject? {
                if attribute(element, "accessibilityIdentifier") as? String == identifier { return element }
                return (attribute(element, "accessibilityChildren") as? [NSObject] ?? []).lazy.compactMap(find).first
            }
            let frame = try XCTUnwrap(find(root) as? NSAccessibilityElementProtocol).accessibilityFrame()
            let point = root.convertPoint(fromScreen: NSPoint(x: frame.midX, y: frame.midY))
            func event(_ type: NSEvent.EventType) throws -> NSEvent {
                try XCTUnwrap(NSEvent.mouseEvent(with: type, location: point, modifierFlags: [], timestamp: 0, windowNumber: root.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1))
            }
            NSApp.postEvent(try event(.leftMouseUp), atStart: true)
            NSApp.sendEvent(try event(.leftMouseDown))
            if let up = NSApp.nextEvent(matching: .leftMouseUp, until: Date(), inMode: .default, dequeue: true) { NSApp.sendEvent(up) }
        }
        let output = package.deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("out/hey-code-native/models")
        try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
        func capture(_ panel: NSWindow, _ name: String) throws {
            let view = try XCTUnwrap(panel.contentView?.superview)
            view.layoutSubtreeIfNeeded(); panel.displayIfNeeded()
            let bitmap = try XCTUnwrap(view.bitmapImageRepForCachingDisplay(in: view.bounds))
            view.cacheDisplay(in: view.bounds, to: bitmap)
            try XCTUnwrap(bitmap.representation(using: .png, properties: [:])).write(to: output.appendingPathComponent(name + ".png"))
        }
        try await settle()
        let editor = try XCTUnwrap(descendants(try XCTUnwrap(window.contentView)).compactMap { $0 as? NSTextView }.first { $0.accessibilityIdentifier() == "message-composer" })
        XCTAssertTrue(window.makeFirstResponder(editor)); editor.setSelectedRange(NSRange(location: 5, length: 4))
        XCTAssertTrue(try calls(directory).isEmpty)
        try key(window, "M", code: 46, modifiers: [.command, .shift]); try await settle()
        let panel = try XCTUnwrap(window.childWindows?.compactMap { $0 as? ModelPopover.Panel }.first { $0.isVisible })
        XCTAssertEqual(panel.frame.size, NSSize(width: 362, height: 348))
        XCTAssertFalse(panel.isOpaque); XCTAssertEqual(panel.contentView?.layer?.cornerRadius, 8)
        XCTAssertTrue(model.loadingModels)
        let search = try XCTUnwrap(panel.firstResponder as? NSTextView)
        let searchField = try XCTUnwrap(descendants(try XCTUnwrap(panel.contentView)).compactMap { $0 as? NSTextField }.first { $0.accessibilityIdentifier() == "model-picker-search" })
        let searchWithRailX = searchField.convert(.zero, to: panel.contentView).x
        search.insertText("gpt", replacementRange: NSRange(location: NSNotFound, length: 0))
        try capture(panel, "native-model-loading")
        try await finishLoading(model); try await settle()
        XCTAssertTrue(panel.firstResponder === search); XCTAssertEqual(search.string, "gpt")
        XCTAssertEqual(model.availableModels.count, 14)
        XCTAssertEqual(searchField.convert(.zero, to: panel.contentView).x, searchWithRailX - 45, accuracy: 1, "Search uses the former rail width")
        for (name, appearance) in [("light", NSAppearance.Name.aqua), ("dark", .darkAqua)] {
            window.appearance = NSAppearance(named: appearance); try await settle()
            try capture(panel, "native-model-\(name)")
        }
        try key(panel, "\r", code: 36)
        for _ in 0..<60 where model.thread?.model != "gpt-6.2-sol" { try await Task.sleep(for: .milliseconds(25)) }
        XCTAssertEqual(model.thread?.model, "gpt-6.2-sol"); try await settle()
        XCTAssertEqual(panel.frame.size, NSSize(width: 554, height: 348))
        XCTAssertEqual(searchField.stringValue, "gpt", "Adding the effort pane must preserve the existing search field")
        XCTAssertTrue(descendants(try XCTUnwrap(panel.contentView)).contains { $0 === searchField })
        try key(panel, "h", code: 4); try key(panel, "\r", code: 36)
        for _ in 0..<60 where model.thread?.effort != "high" { try await Task.sleep(for: .milliseconds(25)) }
        XCTAssertEqual(model.thread?.effort, "high"); XCTAssertNil(model.error)
        XCTAssertEqual(model.draft, "Keep this draft and caret.")
        for (name, appearance) in [("light", NSAppearance.Name.aqua), ("dark", .darkAqua)] {
            window.appearance = NSAppearance(named: appearance); try await settle()
            try capture(panel, "native-model-effort-\(name)")
        }
        try key(panel, "\u{f702}", code: 123); try await settle()
        search.insertText("", replacementRange: NSRange(location: 0, length: search.string.utf16.count))
        try await settle()
        XCTAssertFalse(model.searchingModels)
        XCTAssertEqual(searchField.convert(.zero, to: panel.contentView).x, searchWithRailX, accuracy: 1)
        XCTAssertTrue(panel.firstResponder === search)
        XCTAssertTrue(descendants(try XCTUnwrap(panel.contentView)).contains { $0 === searchField })
        try press("provider-choice-claude", in: panel)
        try await settle(); try await finishLoading(model); try await settle()
        XCTAssertEqual(model.modelPickerProvider, "claude"); XCTAssertTrue(model.modelPickerModels.isEmpty); XCTAssertNotNil(model.modelCatalogError)
        XCTAssertEqual(model.thread?.provider, "codex"); XCTAssertEqual(model.thread?.model, "gpt-6.2-sol"); XCTAssertEqual(model.thread?.effort, "high")
        XCTAssertEqual(model.availableModels.count, 14); XCTAssertEqual(providerConfigurations, 0)
        XCTAssertEqual(panel.frame.size, NSSize(width: 554, height: 348), "The committed model's effort pane remains visible while browsing")
        XCTAssertNil(model.error); XCTAssertTrue(panel.isVisible)
        XCTAssertTrue(panel.firstResponder === search); XCTAssertEqual(search.string, "")
        try capture(panel, "native-model-error")
        search.insertText("gpt", replacementRange: NSRange(location: 0, length: 0)); try await settle()
        XCTAssertTrue(model.searchingModels)
        XCTAssertNotNil(model.modelCatalogError)
        XCTAssertEqual(model.availableModels.count, 14, "One provider failure retains the other provider’s search results and effort")
        XCTAssertEqual(panel.frame.size, NSSize(width: 554, height: 348))
        try key(panel, "E", code: 14, modifiers: [.command, .shift]); try await settle()
        try key(panel, "l", code: 37); try key(panel, "\r", code: 36)
        for _ in 0..<60 where model.thread?.effort != "low" { try await Task.sleep(for: .milliseconds(25)) }
        XCTAssertEqual(model.thread?.provider, "codex"); XCTAssertEqual(model.thread?.model, "gpt-6.2-sol"); XCTAssertEqual(model.thread?.effort, "low")
        XCTAssertEqual(model.modelPickerProvider, "claude", "Editing the saved model's effort must retain the browsed provider")
        XCTAssertNotNil(model.modelCatalogError); XCTAssertEqual(providerConfigurations, 0)
        try key(panel, "\u{f702}", code: 123); try await settle()
        XCTAssertTrue(panel.firstResponder === search); XCTAssertEqual(search.string, "gpt")
        search.insertText("", replacementRange: NSRange(location: 0, length: search.string.utf16.count)); try await settle()
        try FileManager.default.removeItem(at: directory.appendingPathComponent("models-claude.json"))
        try press("model-catalog-retry", in: panel); try await settle(); try await finishLoading(model); try await settle()
        XCTAssertNil(model.modelCatalogError); XCTAssertEqual(model.modelPickerModels.map(\.id), ["claude-model"])
        XCTAssertEqual(model.availableModels.count, 14)
        XCTAssertTrue(panel.firstResponder === search); XCTAssertEqual(search.string, "")
        let claudeCatalog = try JSONSerialization.jsonObject(with: Data(contentsOf: package.appendingPathComponent("Tests/Fixtures/native-claude-model-catalog.json")))
        try response(["catalog": claudeCatalog], at: directory, provider: "claude")
        model.loadModels(refresh: true); try await finishLoading(model); try await settle()
        search.insertText("", replacementRange: NSRange(location: 0, length: search.string.utf16.count))
        for (name, appearance) in [("light", NSAppearance.Name.aqua), ("dark", .darkAqua)] {
            window.appearance = NSAppearance(named: appearance); try await settle()
            try capture(panel, "native-provider-browse-\(name)")
        }
        search.insertText("o", replacementRange: NSRange(location: 0, length: search.string.utf16.count))
        search.setSelectedRange(NSRange(location: 0, length: 1))
        try await settle()
        XCTAssertTrue(model.searchingModels)
        XCTAssertEqual(Set(model.modelSearchModels.map(\.provider)), ["codex", "claude"])
        XCTAssertTrue(panel.firstResponder === search)
        XCTAssertTrue(descendants(try XCTUnwrap(panel.contentView)).contains { $0 === searchField })
        XCTAssertEqual(search.selectedRange(), NSRange(location: 0, length: 1), "Hiding the rail preserves search selection")
        for (name, appearance) in [("light", NSAppearance.Name.aqua), ("dark", .darkAqua)] {
            window.appearance = NSAppearance(named: appearance); try await settle()
            try capture(panel, "native-cross-provider-search-\(name)")
        }
        search.insertText("", replacementRange: NSRange(location: 0, length: search.string.utf16.count))
        try await settle()
        XCTAssertFalse(model.searchingModels)
        XCTAssertEqual(model.modelPickerProvider, "claude", "Clearing search restores the previously browsed provider")
        XCTAssertEqual(model.thread?.provider, "codex")
        XCTAssertTrue(panel.firstResponder === search)
        XCTAssertEqual(search.selectedRange(), NSRange(location: 0, length: 0))
        XCTAssertTrue(descendants(try XCTUnwrap(panel.contentView)).contains { $0 === searchField })
        for (name, appearance) in [("light", NSAppearance.Name.aqua), ("dark", .darkAqua)] {
            window.appearance = NSAppearance(named: appearance); try await settle()
            try capture(panel, "native-empty-filter-restore-\(name)")
        }
        try key(panel, "\r", code: 36); try await settle()
        XCTAssertEqual(model.thread?.provider, "codex", "Clearing to a provider without the committed model leaves no highlighted choice")
        try press("provider-choice-codex", in: panel); try await settle()
        search.insertText("opus", replacementRange: NSRange(location: 0, length: search.string.utf16.count))
        try await settle()
        XCTAssertEqual(model.modelPickerProvider, "codex", "Search does not replace the empty-query provider filter")
        try key(panel, "\r", code: 36)
        for _ in 0..<60 where model.thread?.model != "claude-opus-5-5" { try await Task.sleep(for: .milliseconds(25)) }
        try await settle()
        XCTAssertEqual(model.thread?.provider, "claude"); XCTAssertEqual(model.thread?.model, "claude-opus-5-5")
        XCTAssertNil(model.thread?.effort, "A different provider starts with its default effort")
        XCTAssertEqual(providerConfigurations, 0, "Model choice commits provider and model together")
        XCTAssertEqual(panel.frame.size, NSSize(width: 554, height: 348))
        try key(panel, "x", code: 7); try key(panel, "\r", code: 36)
        for _ in 0..<60 where model.thread?.effort != "xhigh" { try await Task.sleep(for: .milliseconds(25)) }
        XCTAssertEqual(model.thread?.effort, "xhigh"); XCTAssertNil(model.error)
        for (name, appearance) in [("light", NSAppearance.Name.aqua), ("dark", .darkAqua)] {
            window.appearance = NSAppearance(named: appearance); try await settle()
            try capture(panel, "native-claude-model-effort-\(name)")
        }
        XCTAssertEqual(model.draft, "Keep this draft and caret.")
        try key(panel, "\u{f702}", code: 123); try await settle()
        search.insertText("", replacementRange: NSRange(location: 0, length: search.string.utf16.count))
        try await settle()
        try press("provider-choice-codex", in: panel); try await settle(); try await finishLoading(model); try await settle()
        XCTAssertEqual(model.modelPickerProvider, "codex")
        XCTAssertEqual(model.thread?.provider, "claude"); XCTAssertEqual(model.thread?.model, "claude-opus-5-5"); XCTAssertEqual(model.thread?.effort, "xhigh")
        XCTAssertEqual(providerConfigurations, 0)
        try key(panel, "\u{1b}", code: 53); try await settle()
        XCTAssertFalse(panel.isVisible); XCTAssertTrue(window.firstResponder === editor)
        XCTAssertEqual(editor.selectedRange(), NSRange(location: 5, length: 4))
        let count = try calls(directory).count
        try key(window, "E", code: 14, modifiers: [.command, .shift]); try await settle()
        let reopened = try XCTUnwrap(window.childWindows?.compactMap { $0 as? ModelPopover.Panel }.first { $0.isVisible })
        XCTAssertEqual(model.modelPickerProvider, "claude", "Reopening discards the previous browse filter")
        let reopenedSearch = try XCTUnwrap(descendants(try XCTUnwrap(reopened.contentView)).compactMap { $0 as? NSTextField }.first { $0.accessibilityIdentifier() == "model-picker-search" })
        XCTAssertEqual(reopenedSearch.stringValue, "")
        try key(reopened, "l", code: 37); try key(reopened, "\r", code: 36)
        for _ in 0..<60 where model.thread?.effort != "low" { try await Task.sleep(for: .milliseconds(25)) }
        XCTAssertEqual(model.thread?.effort, "low", "Shift+Cmd+E must enter the native catalog's effort controls")
        XCTAssertEqual(try calls(directory).count, count, "Reopening uses the loaded catalog")
        try await model.flushDrafts()
    }
}
