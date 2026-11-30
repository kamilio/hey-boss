import Foundation
import CoreFoundation
import Darwin

public struct AgentQuestion: Identifiable, Equatable, Sendable {
    public let id: String
    public let text: String
    public let options: [String]
}
public struct AgentRequest: Identifiable, Equatable, Sendable {
    public let id: String
    public let kind: String
    public let title: String
    public let detail: String
    public let questions: [AgentQuestion]
    public let canAnswer: Bool
    public let canCancel: Bool
    public let canAllow: Bool
    public let canDecline: Bool

    static func parse(_ value: [String: Any], provider: String) -> AgentRequest? {
        guard let id = value["id"] as? String, let kind = value["kind"] as? String else { return nil }
        let payload = value["payload"] as? [String: Any] ?? [:]
        let request = payload["request"] as? [String: Any] ?? [:]
        let params = payload["params"] as? [String: Any] ?? [:]
        let input = request["input"] as? [String: Any] ?? [:]
        let raw = (provider == "claude" ? input["questions"] : params["questions"]) as? [[String: Any]] ?? []
        let questions = raw.compactMap { question -> AgentQuestion? in
            guard question["isSecret"] as? Bool != true,
                  let text = question["question"] as? String,
                  let key = provider == "claude" ? text : question["id"] as? String else { return nil }
            let options = (question["options"] as? [[String: Any]] ?? []).compactMap { $0["label"] as? String }
            return AgentQuestion(id: key, text: text, options: options)
        }
        let method = payload["method"] as? String ?? ""
        let questionMethod = provider == "claude" ? request["subtype"] as? String == "can_use_tool" && request["tool_name"] as? String == "AskUserQuestion" : ["tool/requestUserInput", "item/tool/requestUserInput"].contains(method)
        let decisions = params["availableDecisions"] as? [String]
        let approvalMethod = provider == "claude" ? request["subtype"] as? String == "can_use_tool" && request["tool_name"] as? String != "AskUserQuestion" : ["item/commandExecution/requestApproval", "item/fileChange/requestApproval", "item/permissions/requestApproval", "mcpServer/elicitation/request"].contains(method)
        var details = [params["command"], params["cwd"], params["reason"], params["message"], params["grantRoot"], params["serverName"], request["tool_name"], input["command"], input["file_path"], input["path"], input["url"], input["pattern"], payload["command"], payload["reason"]].compactMap { $0 as? String }
        for key in ["permissions", "networkAccess"] {
            if let value = params[key], JSONSerialization.isValidJSONObject(value), let data = try? JSONSerialization.data(withJSONObject: value, options: [.prettyPrinted, .sortedKeys]), let text = String(data: data, encoding: .utf8) { details.append(text) }
        }
        if let command = params["command"] as? [String] { details.insert(command.joined(separator: " "), at: 0) }
        let detail = details.joined(separator: "\n"), truncated = detail.count > 16000
        return AgentRequest(id: id, kind: kind, title: kind == "approval" ? "Approval requested" : "The agent has a question", detail: truncated ? String(detail.prefix(16000)) + "\nThis request is too large to approve here." : detail,
                            questions: questions, canAnswer: questionMethod && !raw.isEmpty && raw.count <= 20 && raw.count == questions.count && Set(questions.map(\.id)).count == questions.count,
                            canCancel: questionMethod || provider == "codex" && method == "mcpServer/elicitation/request",
                            canAllow: !truncated && approvalMethod && (decisions?.contains("accept") ?? true), canDecline: approvalMethod && (decisions?.contains("decline") ?? true))
    }
}
public struct ExecutionSnapshot: Sendable {
    public let requests: [AgentRequest]
    public let active: Bool
    public let hasMore: Bool
    let ownerAlive: Bool
    public let canSetGoal: Bool
    public let canResume: Bool
    public let error: String?
}

struct NativeModelCatalog: Sendable {
    let node: String
    let cwd: String
    let models: [ChatModel]
    let error: String?
}
private struct ModelCatalogOwner: Hashable {
    let node: String
    let cwd: String
    let provider: String
}

/// Detached provider owners live in Hey Boss. This actor only transports bounded pages and durable commands.
public actor NativeAgentExecution {
    let store: HistoryStore
    let executable: URL
    private var activeCursor: String?
    private var recoveryCursor: Int64 = 0
    private var recoveryRound = 0
    private var activeRound = 0
    private var recovering = false
    var titleTasks: [String: Task<Void, Never>] = [:]
    var completedTitles: Set<String> = []
    var titlesClosed = false
    private var readyTasks: [String: Task<[String: Any], Error>] = [:]
    private var refreshTasks: [String: Task<ExecutionSnapshot?, Error>] = [:]
    private var modelCatalogTasks: [ModelCatalogOwner: Task<NativeModelCatalog, Error>] = [:]
    private var modelDiscoveryClosed = false
    private var modelCatalogs: [ModelCatalogOwner: (loaded: Date, catalog: NativeModelCatalog)] = [:]
    var history = NativeHistoryState()
    public init(store: HistoryStore, executable: URL? = nil) {
        self.store = store
        let paths = (ProcessInfo.processInfo.environment["PATH"] ?? "").split(separator: ":").map(String.init) + [NSHomeDirectory() + "/.local/bin", NSHomeDirectory() + "/.cargo/bin", "/opt/homebrew/bin", "/usr/local/bin"]
        self.executable = executable ?? paths.map { URL(fileURLWithPath: $0).appendingPathComponent("hey-boss") }.first { FileManager.default.isExecutableFile(atPath: $0.path) } ?? URL(fileURLWithPath: "/opt/homebrew/bin/hey-boss")
    }
    public func connectProjectIcons() async { await ProjectIconCache.shared.connect(self) }
    public func disconnectProjectIcons() async { await ProjectIconCache.shared.disconnect(self) }
    struct ProjectIconPayload: Sendable {
        let data: Data
        let next: Int
    }
    func projectIcon(_ source: ProjectIconSource, after: Int) async throws -> ProjectIconPayload? {
        guard !source.nodeId.isEmpty else { throw CodeError(message: "Project icon owner is missing") }
        let result = try await run(["agent", "icon", "--host", source.nodeId], input: ["project": source.repository, "cwd": source.cwd, "after": after])
        if result["icon"] is NSNull { return nil }
        guard let icon = result["icon"] as? [String: Any] else { throw CodeError(message: "The owner returned an invalid project icon") }
        guard let encoded = icon["data"] as? String, encoded.utf8.count <= 2_796_204,
              let data = Data(base64Encoded: encoded), !data.isEmpty, data.count <= 2 * 1024 * 1024,
              icon["extension"] is String,
              let next = icon["next"] as? Int, next > after else { throw CodeError(message: "The owner returned an invalid project icon") }
        return ProjectIconPayload(data: data, next: next)
    }
    @discardableResult public func synchronizeTargets() async throws -> Bool {
        let before: ProjectPage = try await store.call(["op": "projects", "limit": 1])
        let result = try await run(["agent", "targets"], input: [:])
        guard let ok = result["ok"] as? NSNumber, CFGetTypeID(ok) == CFBooleanGetTypeID(), ok.boolValue,
              let targets = result["targets"] as? [[String: Any]] else { throw CodeError(message: "The host returned an invalid execution target inventory.") }
        var ids: [String] = [], seen = Set<String>(), failures: [String] = []
        // Validate the full response before any batch writes; malformed data is never an empty inventory.
        for target in targets {
            guard let id = target["id"] as? String, !id.isEmpty, seen.insert(id).inserted,
                  let host = target["host"] as? String, !host.isEmpty,
                  let node = target["node_id"] as? String, !node.isEmpty,
                  let cwd = target["cwd"] as? String, cwd.hasPrefix("/") else { throw CodeError(message: "The host returned an invalid execution target.") }
            for key in ["available", "local"] {
                if let value = target[key] {
                    guard let number = value as? NSNumber, CFGetTypeID(number) == CFBooleanGetTypeID() else { throw CodeError(message: "The host returned an invalid execution target \(key).") }
                }
            }
            for key in ["title", "repository"] where target[key] != nil {
                guard target[key] is String else { throw CodeError(message: "The host returned an invalid execution target \(key).") }
            }
            for key in ["icon", "error"] where target[key] != nil {
                guard target[key] is String || target[key] is NSNull else { throw CodeError(message: "The host returned an invalid execution target \(key).") }
            }
            ids.append(id)
        }
        if let raw = result["errors"] {
            guard let errors = raw as? [[String: Any]] else { throw CodeError(message: "The host returned invalid execution inventory errors.") }
            for error in errors {
                guard let message = error["error"] as? String, !message.isEmpty else { throw CodeError(message: "The host returned an invalid execution inventory error.") }
                failures.append(((error["host"] as? String).map { "\($0): " } ?? "") + message)
            }
        }
        for offset in stride(from: 0, to: max(1, targets.count), by: 1000) {
            let end = min(offset + 1000, targets.count)
            var batch: [String: Any] = ["op": "executionTargets", "items": Array(targets[offset..<end])]
            if end == targets.count { batch["currentIds"] = ids }
            _ = try await store.json(batch)
        }
        updateHistoryOwners(targets)
        if !failures.isEmpty {
            let details = failures.prefix(5).map { String($0.prefix(1000)) }.joined(separator: "\n")
            throw CodeError(message: details + (failures.count > 5 ? "\n\(failures.count - 5) more execution targets are unavailable." : ""))
        }
        let after: ProjectPage = try await store.call(["op": "projects", "limit": 1])
        return after.revision != before.revision
    }
    public func configureProvider(_ id: String, provider: String) async throws {
        let _: ThreadDetail = try await store.call(["op": "configureExecutionProvider", "threadId": id, "provider": provider])
    }
    public func configureModel(_ id: String, provider: String, model: String, effort: String? = nil, node: String, cwd: String, expectedProvider: String? = nil) async throws {
        let _: ThreadDetail = try await store.call(["op": "configureExecutionModel", "threadId": id, "provider": provider, "expectedProvider": expectedProvider ?? provider, "model": model, "effort": effort as Any? ?? NSNull(), "nodeId": node, "cwd": cwd])
    }
    private func modelCatalogOwner(project: String, provider: String) async throws -> ModelCatalogOwner {
        let result = try await store.json(["op": "executionTarget", "projectId": project])
        guard ["codex", "claude"].contains(provider),
              let target = result["target"] as? [String: Any], target["available"] as? Bool == true,
              let node = target["nodeId"] as? String, !node.isEmpty || target["host"] as? String == "local",
              let cwd = target["cwd"] as? String, cwd.hasPrefix("/") else {
            throw CodeError(message: "This project's execution host is unavailable.")
        }
        return ModelCatalogOwner(node: node, cwd: cwd, provider: provider)
    }
    func modelCatalog(project: String, provider: String, refresh: Bool = false) async throws -> NativeModelCatalog {
        let owner = try await modelCatalogOwner(project: project, provider: provider)
        if refresh { modelCatalogs.removeValue(forKey: owner) }
        let catalog = try await modelCatalog(owner, refresh: refresh)
        guard owner == (try await modelCatalogOwner(project: project, provider: provider)) else {
            throw CodeError(message: "The project's execution host changed. Reload its models.")
        }
        return catalog
    }
    private func modelCatalog(_ owner: ModelCatalogOwner, refresh: Bool) async throws -> NativeModelCatalog {
        try Task.checkCancellation()
        guard !modelDiscoveryClosed else { throw CancellationError() }
        if let saved = modelCatalogs[owner], Date().timeIntervalSince(saved.loaded) < (saved.catalog.error == nil ? 300 : 15) { return saved.catalog }
        if let task = modelCatalogTasks[owner] { return try await task.value }
        // Shared discovery outlives canceled UI waiters. One slow machine must not
        // occupy both slots when someone switches projects or searches providers.
        while modelCatalogTasks.count >= 2 || modelCatalogTasks.keys.contains(where: { $0.node == owner.node }) {
            try await Task.sleep(for: .milliseconds(50))
            guard !modelDiscoveryClosed else { throw CancellationError() }
            if let task = modelCatalogTasks[owner] { return try await task.value }
            if let saved = modelCatalogs[owner], Date().timeIntervalSince(saved.loaded) < (saved.catalog.error == nil ? 300 : 15) { return saved.catalog }
        }
        let task = Task { () throws -> NativeModelCatalog in
            defer { modelCatalogTasks.removeValue(forKey: owner) }
            let catalog = try await discoverModels(owner, refresh: refresh)
            modelCatalogs[owner] = (Date(), catalog)
            while modelCatalogs.count > 32, let oldest = modelCatalogs.min(by: { $0.value.loaded < $1.value.loaded })?.key { modelCatalogs.removeValue(forKey: oldest) }
            return catalog
        }
        modelCatalogTasks[owner] = task
        return try await task.value
    }
    public func shutdownModelDiscovery() async {
        modelDiscoveryClosed = true
        let tasks = Array(modelCatalogTasks.values)
        for task in tasks { task.cancel() }
        for task in tasks { _ = try? await task.value }
        modelCatalogs.removeAll()
    }
    private func discoverModels(_ owner: ModelCatalogOwner, refresh: Bool) async throws -> NativeModelCatalog {
        let deadline = Date().addingTimeInterval(60)
        var arguments = ["agent", "models", "--host", owner.node.isEmpty ? "local" : owner.node, "--cwd", owner.cwd, "--provider", owner.provider]
        if refresh { arguments.append("--refresh") }
        while true {
            let response = try await run(arguments, input: [:])
            if arguments.last == "--refresh" { arguments.removeLast() }
            guard let node = response["node_id"] as? String, !node.isEmpty, owner.node.isEmpty || node == owner.node,
                  response["provider"] as? String == owner.provider,
                  let cwd = response["cwd"] as? String, cwd.hasPrefix("/"),
                  let pending = response["pending"] as? NSNumber, CFGetTypeID(pending) == CFBooleanGetTypeID() else {
                throw CodeError(message: "The model catalog did not match its execution owner.")
            }
            if pending.boolValue {
                guard Date() < deadline else { throw CodeError(message: "Model discovery is still pending. Try again shortly.") }
                try await Task.sleep(for: .seconds(1))
                continue
            }
            guard let catalog = response["catalog"] as? [String: Any], catalog["provider"] as? String == owner.provider,
                  let choices = catalog["models"] as? [[String: Any]], choices.count <= 10000,
                  catalog["error"] == nil || catalog["error"] is NSNull || catalog["error"] is String else {
                throw CodeError(message: "The execution host returned an invalid model catalog.")
            }
            var seen = Set<String>()
            let models = try choices.map { choice -> ChatModel in
                let efforts = choice["efforts"] as? [String] ?? []
                let supported = owner.provider == "codex" ? ["none", "minimal", "low", "medium", "high", "xhigh", "max", "ultra"] : ["low", "medium", "high", "xhigh", "max"]
                guard let selection = choice["selection"] as? [String: Any], let id = selection["id"] as? String, !id.isEmpty,
                      selection["route"] == nil || selection["route"] is NSNull,
                      choice["efforts"] == nil || choice["efforts"] is [String],
                      efforts.count <= supported.count, Set(efforts).count == efforts.count, efforts.allSatisfy(supported.contains),
                      let title = choice["label"] as? String, seen.insert(id).inserted else {
                    throw CodeError(message: "The execution host returned an invalid model choice.")
                }
                return ChatModel(id: id, provider: owner.provider, title: title.isEmpty ? id : title, efforts: efforts)
            }
            return NativeModelCatalog(node: owner.node, cwd: owner.cwd, models: models, error: catalog["error"] as? String)
        }
    }
    public func newThread(project: String) async throws -> String {
        let id = UUID().uuidString
        _ = try await store.json(["op": "createExecutionThread", "threadId": id, "projectId": project, "updatedAt": Int(Date().timeIntervalSince1970)])
        return id
    }
    func binding(_ id: String, create: Bool = false) async throws -> [String: Any]? {
        let result = try await store.json(["op": "threadExecution", "threadId": id])
        if let execution = result["execution"] as? [String: Any] { return execution }
        guard create else { return nil }
        try await finishImportedHistory(id)
        return try await store.json(["op": "bindExecution", "threadId": id, "session": UUID().uuidString])["execution"] as? [String: Any]
    }
    static func route(_ execution: [String: Any]) throws -> String {
        if let node = execution["nodeId"] as? String, !node.isEmpty { return node }
        if execution["host"] as? String == "local" { return "local" }
        throw CodeError(message: "This chat has no immutable execution node. Its command was not sent.")
    }
    func call(_ execution: [String: Any], action: String, payload: [String: Any]) async throws -> [String: Any] {
        guard let session = execution["session"] as? String else { throw CodeError(message: "Execution session is missing") }
        return try await run(["agent", "session", "--host", Self.route(execution), "--session", session, action], input: payload)
    }
    func record(_ id: String, execution: [String: Any], request: String, response: [String: Any]) async throws -> [String: Any]? {
        guard let session = execution["session"] as? String, response["session"] as? String == session else { throw CodeError(message: "The command response belongs to a different execution session.") }
        guard let receipt = response["receipt"] as? [String: Any] else { return nil }
        var saved: [String: Any] = ["op": "executionReceipt", "threadId": id, "session": session, "requestId": request, "receipt": receipt]
        if let state = response["state"] {
            saved["state"] = state; saved["phase"] = response["phase"] ?? NSNull(); saved["error"] = response["error"] ?? NSNull()
        }
        _ = try await store.json(saved)
        return receipt
    }
    func submit(_ id: String, execution: [String: Any], command: [String: Any]) async throws -> [String: Any] {
        guard let request = command["requestId"] as? String, let action = command["action"] as? String, var payload = command["payload"] as? [String: Any] else { throw CodeError(message: "Saved command is incomplete") }
        if command["status"] as? String == "uncertain" { throw CodeError(message: "The previous command's outcome is uncertain. It has not been replayed.") }
        if let receipt = command["receipt"] as? [String: Any] {
            if ["completed", "queued", "running"].contains(command["status"] as? String ?? "") { return receipt }
            if ["failed", "cancelled"].contains(command["status"] as? String ?? "") { throw CodeError(message: receipt["error"] as? String ?? "The agent command failed") }
        }
        payload["request_id"] = request
        let response = try await call(execution, action: action, payload: payload)
        guard let receipt = try await record(id, execution: execution, request: request, response: response) else { throw CodeError(message: "The host returned no command receipt. Retry to reconcile this same request.") }
        if ["failed", "cancelled", "uncertain"].contains(receipt["status"] as? String ?? "") { throw CodeError(message: receipt["error"] as? String ?? "The agent command did not complete") }
        return receipt
    }
    @discardableResult func mutate(_ id: String, execution: [String: Any], action: String, payload: [String: Any]) async throws -> [String: Any] {
        // An unacknowledged delivery is retried with its durable identity, even after app restart.
        // Acknowledged queued/running deliveries do not consume a later deliberate repeated Send.
        let saved = try await store.json(["op": "executionCommands", "threadId": id, "limit": 80])
        if !["prompt", "queue", "steer"].contains(action), let existing = (saved["commands"] as? [[String: Any]])?.first(where: {
            $0["status"] as? String == "pending" && $0["action"] as? String == action &&
            ($0["payload"] as? NSDictionary)?.isEqual(to: payload) == true
        }) { return try await submit(id, execution: execution, command: existing) }
        let result = try await store.json(["op": "enqueueExecution", "threadId": id, "requestId": UUID().uuidString, "action": action, "payload": payload])
        guard let command = result["command"] as? [String: Any] else { throw CodeError(message: "Could not persist this command") }
        return try await submit(id, execution: execution, command: command)
    }
    func ready(_ id: String, resume: Bool = false) async throws -> [String: Any] {
        if let task = readyTasks[id] { return try await task.value }
        let task = Task { try await prepare(id, resume: resume) }
        readyTasks[id] = task
        defer { readyTasks[id] = nil }
        return try await task.value
    }
    public func resume(_ id: String) async throws { _ = try await ready(id, resume: true) }
    private func prepare(_ id: String, resume: Bool) async throws -> [String: Any] {
        guard let execution = try await binding(id, create: true) else { throw CodeError(message: "Could not bind this conversation") }
        let state = execution["state"] as? [String: Any] ?? [:], phase = execution["phase"] as? String ?? ""
        let uncertain = state["outcome_uncertain"] as? Bool == true || phase == "uncertain"
        if uncertain && !resume { throw CodeError(message: "The previous agent stopped with an uncertain outcome. Resume the session to send a new message; the old command will not be replayed.") }
        if state["provider"] != nil && phase != "stopped" && !uncertain { return execution }
        var launch = execution["launch"] as? [String: Any] ?? [:]
        if let session = state["session"] as? [String: Any] { launch["resume"] = session }
        try await mutate(id, execution: execution, action: "start", payload: ["launch": launch])
        // The owner durably queues the prompt behind startup; provider launch need not block the composer.
        _ = try await refresh(id)
        return try await binding(id) ?? execution
    }
    public func acknowledgeSend(_ id: String, text: String, clearDraft: Bool) async throws {
        let saved = try await store.json(["op": "executionDraftCommand", "threadId": id, "text": text])
        guard let command = saved["command"] as? [String: Any], let request = command["requestId"] as? String else { return }
        _ = try await store.json(["op": "acknowledgeExecution", "threadId": id, "requestId": request, "clearDraft": clearDraft])
    }
    public func send(_ id: String, text: String, mode: String) async throws {
        let saved = try await store.json(["op": "executionDraftCommand", "threadId": id, "text": text])
        if let command = saved["command"] as? [String: Any], let execution = try await binding(id) {
            _ = try await submit(id, execution: execution, command: command)
            return
        }
        let execution = try await ready(id)
        let state = execution["state"] as? [String: Any] ?? [:]
        var payload: [String: Any] = ["text": text]
        let action = mode == "send" ? "prompt" : mode
        if action == "steer" {
            guard let turn = state["turn"] as? String else { throw CodeError(message: "This turn has ended. Send your message again as a new turn.") }
            payload["expected_turn"] = turn
        }
        try await mutate(id, execution: execution, action: action, payload: payload)
    }
    public func interrupt(_ id: String) async throws {
        guard let execution = try await binding(id) else { throw CodeError(message: "This conversation has no running native session") }
        try await mutate(id, execution: execution, action: "interrupt", payload: [:])
    }
    public func goal(_ id: String, objective: String, status: String) async throws {
        let execution = try await ready(id)
        let state = execution["state"] as? [String: Any] ?? [:], capabilities = state["capabilities"] as? [String: Any] ?? [:]
        guard capabilities["native_goal"] as? Bool == true else { throw CodeError(message: "This provider does not support native goals") }
        try await mutate(id, execution: execution, action: "goal", payload: ["objective": objective, "status": status])
    }
    public func respond(_ id: String, request: String, allow: Bool? = nil, answer: String? = nil) async throws {
        guard let execution = try await binding(id) else { throw CodeError(message: "This conversation has no execution session") }
        if let allow { try await mutate(id, execution: execution, action: "decide", payload: ["approval_id": request, "allow": allow]) }
        else { try await mutate(id, execution: execution, action: "input", payload: ["input_id": request, "answer": answer as Any? ?? NSNull()]) }
    }
    public func refresh(_ id: String) async throws -> ExecutionSnapshot? {
        while let task = refreshTasks[id] {
            do { return try await task.value }
            catch is CancellationError { try Task.checkCancellation() }
        }
        let task = Task {
            defer { self.refreshTasks[id] = nil }
            return try await self.fetchPage(id)
        }
        refreshTasks[id] = task
        return try await withTaskCancellationHandler { try await task.value } onCancel: { task.cancel() }
    }
    private func fetchPage(_ id: String) async throws -> ExecutionSnapshot? {
        let lookup = try await store.json(["op": "threadExecution", "threadId": id])
        guard var execution = lookup["execution"] as? [String: Any] else {
            let more = try await refreshImportedHistory(id)
            if let root = lookup["ownerThreadId"] as? String, root != id, let snapshot = try await refresh(root) {
                return ExecutionSnapshot(requests: [], active: snapshot.active, hasMore: more == true || snapshot.hasMore, ownerAlive: snapshot.ownerAlive, canSetGoal: false, canResume: false, error: snapshot.error)
            }
            guard let more else { return nil }
            // Log growth establishes new history, not a running or controllable provider.
            return ExecutionSnapshot(requests: [], active: false, hasMore: more, ownerAlive: false, canSetGoal: false, canResume: false, error: nil)
        }
        if execution["phase"] as? String == "rejected" {
            return ExecutionSnapshot(requests: [], active: false, hasMore: false, ownerAlive: false, canSetGoal: false, canResume: false, error: execution["error"] as? String)
        }
        let response = try await call(execution, action: "events", payload: ["after": execution["cursor"] ?? 0, "limit": 200])
        let result = try await store.json(["op": "applyExecutionEvents", "threadId": id, "response": response, "receiptRevision": execution["receiptRevision"] ?? 0])
        execution = result["execution"] as? [String: Any] ?? execution
        let state = execution["state"] as? [String: Any] ?? [:], capabilities = state["capabilities"] as? [String: Any] ?? [:]
        let requests = (execution["requests"] as? [[String: Any]] ?? []).compactMap { AgentRequest.parse($0, provider: state["provider"] as? String ?? "") }
        let phase = execution["phase"] as? String ?? ""
        return ExecutionSnapshot(requests: requests, active: execution["active"] as? Bool == true, hasMore: execution["hasMore"] as? Bool == true,
                                 ownerAlive: (response["owner"] as? [String: Any])?["alive"] as? Bool == true,
                                 canSetGoal: capabilities["native_goal"] as? Bool == true, canResume: phase == "stopped" || state["outcome_uncertain"] as? Bool == true || phase == "uncertain", error: execution["error"] as? String ?? (state["outcome_uncertain"] as? Bool == true ? "The agent connection ended with an uncertain outcome." : nil))
    }
    @discardableResult public func reconcilePending() async throws -> [ThreadSummary] {
        guard !recovering else { return [] }
        recovering = true; defer { recovering = false }
        let commandRound = recoveryRound, activityRound = activeRound
        let result = try await store.json(["op": "executionCommands", "after": recoveryCursor, "limit": 80])
        let commands = result["commands"] as? [[String: Any]] ?? []
        recoveryCursor = result["hasMore"] as? Bool == true ? (commands.last?["sequence"] as? NSNumber)?.int64Value ?? 0 : 0
        if recoveryCursor == 0 { recoveryRound = recoveryRound == Int.max ? 0 : recoveryRound + 1 }
        var routes: [String: [(String, [String: Any], [String: Any])]] = [:]
        for command in commands {
            guard command["status"] as? String != "uncertain", let id = command["threadId"] as? String,
                  let execution = try await binding(id), let route = try? Self.route(execution) else { continue }
            routes[route, default: []].append((id, execution, command))
        }
        var activeQuery: [String: Any] = ["op": "executionActive", "limit": 20]
        if let activeCursor { activeQuery["afterThreadId"] = activeCursor }
        let activePage = try await store.json(activeQuery)
        let active = activePage["executions"] as? [[String: Any]] ?? []
        activeCursor = activePage["hasMore"] as? Bool == true ? active.last?["threadId"] as? String : nil
        if activeCursor == nil { activeRound = activeRound == Int.max ? 0 : activeRound + 1 }
        for execution in active {
            guard let id = execution["threadId"] as? String, let route = try? Self.route(execution) else { continue }
            if routes[route]?.contains(where: { $0.0 == id }) != true { routes[route, default: []].append((id, execution, [:])) }
        }
        // Rotate after a complete cursor sweep, so recurring pages cannot keep
        // the same failed chat first through a matching page/rotation period.
        let groups = routes.values.map { batch in
            (batch, batch.contains { $0.2["requestId"] != nil } ? commandRound : activityRound)
        }
        // One unreachable host cannot occupy every recovery worker.
        return await withTaskGroup(of: [ThreadSummary].self) { group in
            var changed: [ThreadSummary] = []
            var index = 0
            for _ in 0..<min(4, groups.count) {
                let (batch, round) = groups[index]; index += 1
                group.addTask { await self.reconcileHost(batch, round: round) }
            }
            while let threads = await group.next() {
                changed.append(contentsOf: threads)
                if index < groups.count {
                    let (batch, round) = groups[index]; index += 1
                    group.addTask { await self.reconcileHost(batch, round: round) }
                }
            }
            return changed
        }
    }
    private func reconcileHost(_ batch: [(String, [String: Any], [String: Any])], round: Int) async -> [ThreadSummary] {
        var changed: [ThreadSummary] = []
        let grouped = Dictionary(grouping: batch, by: { $0.0 }), ids = grouped.keys.sorted()
        let start = round % ids.count
        for offset in ids.indices {
            let id = ids[(start + offset) % ids.count], entries = grouped[id]!
            guard !Task.isCancelled else { return changed }
            let execution = entries[0].1
            do {
                guard let snapshot = try await refresh(id) else { continue }
                var inspected = false
                for (_, _, command) in entries {
                    guard !Task.isCancelled else { return changed }
                    // Live owners journal completed receipts. Unacknowledged deliveries and
                    // dead owners still need inspection: uncertainty may have no journal event.
                    guard let request = command["requestId"] as? String,
                          command["status"] as? String == "pending" || !snapshot.ownerAlive else { continue }
                    let response = try await call(execution, action: "inspect", payload: ["request_id": request])
                    if try await record(id, execution: execution, request: request, response: response) == nil { _ = try await submit(id, execution: execution, command: command) }
                    inspected = true
                }
                // A recovered receipt can describe a turn newer than the first event page.
                if inspected { _ = try await refresh(id) }
                let detail: ThreadDetail = try await store.call(["op": "thread", "id": id])
                if let thread = detail.thread { changed.append(thread) }
            } catch {
                // Startup and cancellation can both be rejected before a session exists.
                // Inspect their durable receipts without requiring a session snapshot first.
                if error.localizedDescription.contains("Session is not started") {
                    for (_, _, command) in entries {
                        guard command["status"] as? String == "pending", let request = command["requestId"] as? String,
                              ["start", "interrupt", "stop"].contains(command["action"] as? String ?? "") else { continue }
                        do {
                            let response = try await call(execution, action: "inspect", payload: ["request_id": request])
                            if try await record(id, execution: execution, request: request, response: response) != nil { continue }
                        } catch {
                            guard error.localizedDescription.contains("Session is not started") else { break }
                        }
                        let before = try? await binding(id)
                        do { _ = try await submit(id, execution: execution, command: command) }
                        catch {
                            // A failed receipt throws after persistence; keep recovering the
                            // next control. A transport failure leaves the revision unchanged.
                            let after = try? await binding(id)
                            guard let previous = (before?["receiptRevision"] as? NSNumber)?.int64Value,
                                  let current = (after?["receiptRevision"] as? NSNumber)?.int64Value, current != previous else { break }
                        }
                    }
                    if let recovered = try? await binding(id),
                       (recovered["receiptRevision"] as? NSNumber)?.int64Value != (execution["receiptRevision"] as? NSNumber)?.int64Value,
                       let detail: ThreadDetail = try? await store.call(["op": "thread", "id": id]), let thread = detail.thread {
                        changed.append(thread)
                    }
                }
                return changed
            }
        }
        return changed
    }
    func run(_ arguments: [String], input: [String: Any]) async throws -> [String: Any] {
        let data = try JSONSerialization.data(withJSONObject: input), executable = executable
        let modelDiscovery = arguments.starts(with: ["agent", "models"]) || arguments.starts(with: ["agent", "title"])
        let output = LockedProcessOutput(graceful: modelDiscovery)
        let readOnly = modelDiscovery || arguments == ["agent", "targets"] || arguments.starts(with: ["agent", "icon"])
            || arguments.starts(with: ["agent", "history"]) && ["list", "read"].contains(arguments.last ?? "")
            || arguments.starts(with: ["agent", "session"]) && ["events", "inspect"].contains(arguments.last ?? "")
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                DispatchQueue.global(qos: .utility).async {
                    do {
                        defer { output.finished() }
                        let process = Process(), stdin = Pipe(), stdout = Pipe(), stderr = Pipe()
                        process.executableURL = executable; process.arguments = arguments
                        process.standardInput = stdin; process.standardOutput = stdout; process.standardError = stderr
                        try output.start(process)
                        let timeout = DispatchWorkItem {
                            guard process.isRunning else { return }
                            process.terminate()
                            DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 2) {
                                if process.isRunning { kill(process.processIdentifier, SIGKILL) }
                            }
                        }
                        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + (modelDiscovery ? 60 : 30), execute: timeout)
                        defer {
                            timeout.cancel()
                            try? stdin.fileHandleForWriting.close()
                        }
                        let group = DispatchGroup()
                        for (pipe, isError) in [(stdout, false), (stderr, true)] {
                            group.enter(); DispatchQueue.global(qos: .utility).async {
                                var bytes = Data()
                                while let chunk = try? pipe.fileHandleForReading.read(upToCount: 65536), !chunk.isEmpty {
                                    if bytes.count < 16 * 1024 * 1024 { bytes.append(chunk) }
                                }
                                output.set(bytes, error: isError); group.leave()
                            }
                        }
                        try output.write(data, to: stdin.fileHandleForWriting)
                        process.waitUntilExit(); timeout.cancel(); group.wait()
                        try output.checkCancellation()
                        let (out, err) = output.get()
                        guard process.terminationStatus == 0 else { throw CodeError(message: String(data: err, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines).nonempty ?? "Could not contact the execution host; the saved request will be reconciled on reconnect.") }
                        guard let value = try JSONSerialization.jsonObject(with: out) as? [String: Any] else { throw CodeError(message: "The execution host returned invalid JSON") }
                        guard value["ok"] as? Bool != false else { throw CodeError(message: value["error"] as? String ?? "The execution host rejected this request") }
                        continuation.resume(returning: value)
                    } catch {
                        do { try output.checkCancellation(); continuation.resume(throwing: error) }
                        catch { continuation.resume(throwing: error) }
                    }
                }
            }
        } onCancel: {
            // Discovery and history/status reads have no durable mutation to acknowledge.
            if readOnly { output.cancel() }
        }
    }
}
private final class LockedProcessOutput: @unchecked Sendable {
    private let lock = NSLock()
    private var output = Data(), error = Data()
    private var process: Process?
    private var cancelled = false
    private let graceful: Bool
    init(graceful: Bool) { self.graceful = graceful }
    private func stop(_ process: Process) {
        guard process.isRunning else { return }
        kill(process.processIdentifier, graceful ? SIGTERM : SIGKILL)
        if graceful {
            DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 2) {
                if process.isRunning { kill(process.processIdentifier, SIGKILL) }
            }
        }
    }
    func start(_ process: Process) throws {
        lock.lock()
        if cancelled { lock.unlock(); throw CancellationError() }
        self.process = process
        lock.unlock()
        try process.run()
        // Cancellation must not make the UI wait for Process.run to spawn.
        lock.lock(); let cancelled = cancelled; lock.unlock()
        if cancelled { stop(process) }
    }
    func cancel() {
        lock.lock()
        cancelled = true
        let process = process
        lock.unlock()
        if let process { stop(process) }
    }
    func write(_ data: Data, to input: FileHandle) throws {
        lock.lock(); defer { lock.unlock() }
        if cancelled { throw CancellationError() }
        try input.write(contentsOf: data); try input.close()
    }
    func checkCancellation() throws { lock.lock(); defer { lock.unlock() }; if cancelled { throw CancellationError() } }
    func finished() {
        lock.lock(); let process = process; self.process = nil; lock.unlock()
        if let process, process.isRunning { stop(process); process.waitUntilExit() }
    }
    func set(_ data: Data, error: Bool) { lock.lock(); defer { lock.unlock() }; if error { self.error = data } else { output = data } }
    func get() -> (Data, Data) { lock.lock(); defer { lock.unlock() }; return (output, error) }
}
private extension String { var nonempty: String? { isEmpty ? nil : self } }
