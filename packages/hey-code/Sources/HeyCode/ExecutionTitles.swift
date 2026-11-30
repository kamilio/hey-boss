import Foundation

extension NativeAgentExecution {
    /// Poll only queued names; transcripts never enter Swift for title generation.
    public func reconcileTitles() async throws -> [ThreadSummary] {
        guard !titlesClosed else { return [] }
        let updated = completedTitles
        var changed: [ThreadSummary] = []
        for id in updated {
            let detail: ThreadDetail = try await store.call(["op": "thread", "id": id])
            if let thread = detail.thread { changed.append(thread) }
            completedTitles.remove(id)
        }
        if titleTasks.count < 2 {
            let page = try await store.json(["op": "pendingExecutionTitles", "limit": 4])
            guard !titlesClosed, !Task.isCancelled else { return changed }
            for job in page["items"] as? [[String: Any]] ?? [] {
                guard titleTasks.count < 2 else { break }
                guard let id = job["threadId"] as? String, titleTasks[id] == nil,
                      let node = job["nodeId"] as? String, let host = job["host"] as? String,
                      let text = job["text"] as? String, let project = job["projectTitle"] as? String else { continue }
                titleTasks[id] = Task { await generateTitle(id, host: node.isEmpty ? host : node, node: node, text: text, project: project) }
            }
        }
        return changed
    }
    private func generateTitle(_ id: String, host: String, node: String, text: String, project: String) async {
        defer { titleTasks[id] = nil }
        do {
            let deadline = Date().addingTimeInterval(60)
            while true {
                try Task.checkCancellation()
                let result = try await run(["agent", "title", "--host", host], input: ["threadId": id, "text": text, "projectTitle": project])
                try Task.checkCancellation()
                guard let owner = result["node_id"] as? String, !owner.isEmpty, node.isEmpty || owner == node else { throw CodeError(message: "Title response belongs to a different machine") }
                guard let pending = result["pending"] as? Bool else { throw CodeError(message: "Missing title response state") }
                if pending {
                    guard Date() < deadline else { throw CodeError(message: "Title generation timed out") }
                    try await Task.sleep(for: .seconds(1)); continue
                }
                guard let title = result["title"] as? String, !title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { throw CodeError(message: "Title generation failed") }
                _ = try await store.json(["op": "completeExecutionTitle", "threadId": id, "title": title])
                completedTitles.insert(id); return
            }
        } catch {
            if !Task.isCancelled {
                // The first message is already a useful title. Preserve it on failure.
                _ = try? await store.json(["op": "completeExecutionTitle", "threadId": id])
            }
        }
    }
    public func shutdownTitles() async {
        titlesClosed = true
        let tasks = Array(titleTasks.values)
        for task in tasks { task.cancel() }
        for task in tasks { await task.value }
    }
}
