import Foundation
import CoreFoundation

struct HistoryOwner: Hashable {
    let node: String
    let provider: String
}
struct NativeHistoryState {
    var nodes: [String] = []
    var localNode: String?
    var attemptedLocalDiscovery = false
    var nextNode = 0
    var nextProvider: [String: Int] = [:]
    var cursors: [HistoryOwner: [String: Any]] = [:]
    var backfill: [HistoryOwner: [String: Any]] = [:]
    var nextScan: [HistoryOwner: ContinuousClock.Instant] = [:]
    var workers: [HistoryOwner: Task<Void, Never>] = [:]
    var sources: [String: Task<Bool, Error>] = [:]
    var changed = false
    var errors: [HistoryOwner: String] = [:]
    var failedScans: Set<HistoryOwner> = []
}
public struct HistorySynchronizationUpdate: Sendable {
    public let changed: Bool
    public let error: String?
}

extension NativeAgentExecution {
    func updateHistoryOwners(_ targets: [[String: Any]]) {
        if let local = targets.first(where: { $0["local"] as? Bool == true })?["node_id"] as? String { history.localNode = local }
        history.nodes = Array(Set(targets.filter { $0["available"] as? Bool != false && $0["local"] as? Bool != true }.compactMap { $0["node_id"] as? String })).sorted()
        let nodes = Set(history.nodes + ["local"])
        history.cursors = history.cursors.filter { nodes.contains($0.key.node) }
        history.backfill = history.backfill.filter { nodes.contains($0.key.node) }
        history.nextScan = history.nextScan.filter { nodes.contains($0.key.node) }
        history.nextProvider = history.nextProvider.filter { nodes.contains($0.key) }
        history.errors = history.errors.filter { nodes.contains($0.key.node) }
        history.failedScans = history.failedScans.filter { nodes.contains($0.node) }
        for (owner, task) in history.workers where !nodes.contains(owner.node) { task.cancel() }
    }

    /// Starts at most three independent owners; polling never waits for their network requests.
    public func synchronizeHistory() -> HistorySynchronizationUpdate {
        let errors = history.errors.values.sorted().prefix(3)
        let result = HistorySynchronizationUpdate(changed: history.changed, error: errors.isEmpty ? nil : errors.joined(separator: "\n"))
        history.changed = false
        scheduleHistoryWorkers()
        return result
    }
    private func scheduleHistoryWorkers() {
        // Discover the viewer's immutable node before indexing configured nodes, avoiding duplicates.
        let nodes = ["local"] + (history.localNode == nil && !history.attemptedLocalDiscovery ? [] : history.nodes.filter { $0 != history.localNode })
        let providers = ["codex", "claude"], start = history.nextNode % nodes.count
        for distance in nodes.indices {
            guard history.workers.count < 3 else { break }
            let index = (start + distance) % nodes.count, node = nodes[index]
            guard !history.workers.keys.contains(where: { $0.node == node }) else { continue }
            let firstProvider = history.nextProvider[node] ?? 0
            for offset in providers.indices {
                let provider = (firstProvider + offset) % providers.count, owner = HistoryOwner(node: node, provider: providers[provider])
                guard history.nextScan[owner].map({ $0 <= .now }) ?? true else { continue }
                history.nextNode = (index + 1) % nodes.count; history.nextProvider[node] = (provider + 1) % providers.count
                history.workers[owner] = Task { await self.synchronizeHistoryPage(owner) }
                break
            }
        }
    }
    public func stopHistorySynchronization() async {
        let workers = Array(history.workers.values), sources = Array(history.sources.values)
        for task in workers { task.cancel() }
        for task in sources { task.cancel() }
        for task in workers { await task.value }
        for task in sources { _ = try? await task.value }
    }
    private func historyError(_ error: Error, owner: HistoryOwner) {
        guard !(error is CancellationError), !Task.isCancelled else { return }
        history.errors[owner] = "\(owner.node) (\(owner.provider)): \(String(error.localizedDescription.prefix(1000)))"
    }
    private func synchronizeHistoryPage(_ owner: HistoryOwner) async {
        defer {
            history.workers[owner] = nil
            if !Task.isCancelled { scheduleHistoryWorkers() }
        }
        do {
            if history.cursors[owner] == nil { history.failedScans.remove(owner) }
            var input: [String: Any] = ["provider": owner.provider]
            input["cursor"] = history.cursors[owner]
            let response = try await run(["agent", "history", "--host", owner.node, "list"], input: input)
            try Task.checkCancellation()
            guard let node = response["node_id"] as? String, !node.isEmpty, owner.node == "local" || node == owner.node,
                  var sources = response["sources"] as? [[String: Any]], sources.count <= 64,
                  let more = response["has_more"] as? Bool,
                  let cursor = response["cursor"] as? [String: Any], cursor["scan"] is String, cursor["after"] is NSNumber else { throw CodeError(message: "The owner returned an invalid history page") }
            if owner.node == "local" { history.localNode = node; history.attemptedLocalDiscovery = true }
            for source in sources { try validateHistorySource(source, provider: owner.provider) }
            // Give every source one bounded slice, then release this owner slot for other machines.
            var unfinished = false
            while !sources.isEmpty {
                try Task.checkCancellation()
                var source = sources.removeFirst(); source["nodeId"] = owner.node == "local" ? "" : node
                do {
                    if try await importHistorySource(source, finish: false) { unfinished = true }
                } catch {
                    try Task.checkCancellation()
                    history.failedScans.insert(owner)
                    historyError(CodeError(message: "\(source["path"] as? String ?? "History file"): \(error.localizedDescription)"), owner: owner)
                }
            }
            try Task.checkCancellation()
            if unfinished && history.backfill[owner] == nil {
                history.backfill[owner] = ["scan": cursor["scan"]!, "after": (input["cursor"] as? [String: Any])?["after"] ?? 0]
            }
            // Reach later chats before revisiting the earliest unfinished page.
            // Reuse the owner's filename spool; retain no transcript/source queue here.
            history.cursors[owner] = more ? cursor : history.backfill.removeValue(forKey: owner)
            history.nextScan[owner] = history.cursors[owner] != nil ? .now : .now.advanced(by: .seconds(30))
            // Only a complete healthy pass verifies recovery, including sources on earlier pages.
            if history.cursors[owner] == nil && !history.failedScans.contains(owner) { history.errors[owner] = nil }
        } catch {
            if owner.node == "local" { history.attemptedLocalDiscovery = true }
            historyError(error, owner: owner)
            let expired = history.cursors[owner] != nil && error.localizedDescription.contains("History discovery expired or provider roots changed")
            if expired { history.cursors[owner] = nil; history.backfill[owner] = nil }
            history.nextScan[owner] = expired ? .now : .now.advanced(by: .seconds(30))
        }
    }
    private func validateHistorySource(_ source: [String: Any], provider: String) throws {
        guard ["codex", "claude"].contains(provider), source["provider"] as? String == provider,
              let path = source["path"] as? String, path.hasPrefix("/"), path.utf8.count <= 4096,
              ["device", "inode", "length", "modified", "nanos"].allSatisfy({ key in
                  guard let value = source[key] as? NSNumber else { return false }
                  return CFGetTypeID(value) != CFBooleanGetTypeID() && (["device", "inode", "length"].contains(key) ? source[key] is UInt64 : source[key] is Int64)
              }),
              (source["length"] as? NSNumber)?.int64Value ?? -1 >= 0 else { throw CodeError(message: "The owner returned invalid history source metadata") }
    }
    private func importHistorySource(_ source: [String: Any], finish: Bool, refreshMetadata: Bool = false) async throws -> Bool {
        let key = [source["nodeId"] as? String ?? "", source["provider"] as? String ?? "", source["path"] as? String ?? ""].joined(separator: "\0")
        while let task = history.sources[key] {
            do {
                let more = try await task.value
                if !finish { return more }
            } catch is CancellationError { try Task.checkCancellation() }
        }
        let task = Task {
            defer { self.history.sources[key] = nil }
            return try await self.importHistorySlice(source, finish: finish, refreshMetadata: refreshMetadata)
        }
        history.sources[key] = task
        return try await withTaskCancellationHandler { try await task.value } onCancel: { task.cancel() }
    }
    func finishImportedHistory(_ thread: String) async throws {
        let lookup = try await store.json(["op": "importSource", "threadId": thread])
        guard let source = lookup["source"] as? [String: Any] else { return }
        _ = try await importHistorySource(source, finish: true)
    }
    func refreshImportedHistory(_ thread: String) async throws -> Bool? {
        let lookup = try await store.json(["op": "importSource", "threadId": thread])
        guard let source = lookup["source"] as? [String: Any] else { return nil }
        return try await importHistorySource(source, finish: false, refreshMetadata: true)
    }
    private func importHistorySlice(_ original: [String: Any], finish: Bool, refreshMetadata: Bool) async throws -> Bool {
        guard let provider = original["provider"] as? String, let path = original["path"] as? String else { throw CodeError(message: "Saved history source is incomplete") }
        let node = original["nodeId"] as? String ?? ""
        if node.isEmpty {
            repeat {
                try Task.checkCancellation()
                var request: [String: Any] = ["op": "import", "provider": provider, "path": path]
                request["ownerNodeId"] = history.localNode
                let result = try await store.json(request)
                if result["changed"] as? Bool == true || (result["records"] as? Int ?? 0) > 0 || (result["bytesRead"] as? Int ?? 0) > 0 { history.changed = true }
                let more = result["hasMore"] as? Bool == true
                if !finish || !more { return more }
            } while true
        }
        var source = original
        if finish || refreshMetadata {
            let response = try await run(["agent", "history", "--host", node, "read"], input: ["provider": provider, "path": path, "offset": 0, "length": 0])
            guard response["node_id"] as? String == node, let metadata = response["source"] as? [String: Any], metadata["path"] as? String == path else { throw CodeError(message: "The owner returned an invalid history source") }
            try validateHistorySource(metadata, provider: provider)
            source = metadata; source["nodeId"] = node
        }
        var prepare = source; prepare["op"] = "prepareImport"
        let prepared = try await store.json(prepare)
        let reconcile = prepared["reconcile"] as? Bool == true
        if !reconcile && (prepared["stopped"] as? Bool == true || prepared["unchanged"] as? Bool == true && !finish) { return false }
        guard var offset = prepared["offset"] as? Int,
              let encoded = prepared["anchor"] as? String, var anchor = Data(base64Encoded: encoded), anchor.count <= 128,
              let minimum = prepared["minimumLength"] as? Int, let length = source["length"] as? Int else { throw CodeError(message: "The saved history cursor is invalid") }
        if reconcile || offset == length {
            // Reconciliation also verifies bound or unchanged sources without replaying provider output.
            let response = try await run(["agent", "history", "--host", node, "read"], input: ["provider": provider, "path": path, "device": source["device"]!, "inode": source["inode"]!, "offset": offset, "length": 0, "minimum_length": max(minimum, length), "anchor": anchor.base64EncodedString()])
            guard response["node_id"] as? String == node, response["offset"] as? Int == offset,
                  response["next_offset"] as? Int == offset, response["data"] as? String == "",
                  let metadata = response["source"] as? [String: Any], metadata["path"] as? String == path,
                  metadata["provider"] as? String == provider,
                  (metadata["device"] as? NSNumber) == (source["device"] as? NSNumber), (metadata["inode"] as? NSNumber) == (source["inode"] as? NSNumber),
                  let size = metadata["length"] as? Int, size >= length else { throw CodeError(message: "The owner returned an invalid history cursor check") }
        }
        if reconcile {
            var request = source
            request["op"] = "applyImport"; request["offset"] = offset; request["anchor"] = anchor.base64EncodedString()
            request["data"] = ""; request["observedLength"] = length; request["reconcile"] = true
            let result = try await store.json(request)
            if result["changed"] as? Bool == true { history.changed = true }
            guard result["offset"] as? Int == offset else { throw CodeError(message: "Project reconciliation changed the saved history cursor") }
            if result["stopped"] as? Bool == true { return false }
            let more = result["hasMore"] as? Bool == true
            if !finish || !more { return more }
        }
        var readOffset = offset, buffer = Data(), applications = 0, searched = 0
        while true {
            try Task.checkCancellation()
            // Complete records are assembled outside HistoryStore; neither network nor partial lines hold its actor.
            var batchLength = 0, records = 0
            for index in buffer.index(buffer.startIndex, offsetBy: searched)..<buffer.endIndex where buffer[index] == 10 {
                let end = buffer.distance(from: buffer.startIndex, to: index) + 1
                if end > 16 * 1024 * 1024 && records == 0 { throw CodeError(message: "History record exceeds 16 MiB") }
                if records > 0 && end > 8 * 1024 * 1024 { break }
                batchLength = end; records += 1
                if records == 128 || end >= 8 * 1024 * 1024 { break }
            }
            if batchLength > 0 || readOffset >= length {
                let batch = Data(buffer.prefix(batchLength))
                var request = source
                request["op"] = "applyImport"; request["offset"] = offset; request["anchor"] = anchor.base64EncodedString()
                request["data"] = batch.base64EncodedString(); request["observedLength"] = batchLength > 0 ? offset + batchLength : readOffset
                let result = try await store.json(request)
                if result["changed"] as? Bool == true { history.changed = true }
                if result["stopped"] as? Bool == true { return false }
                history.changed = true
                guard result["offset"] as? Int == offset + batchLength else { throw CodeError(message: "The history cursor did not advance as expected") }
                offset += batchLength; anchor.append(batch); anchor = Data(anchor.suffix(128)); buffer.removeFirst(batchLength); applications += 1; searched = 0
                if batchLength == 0 || offset == length {
                    if finish && offset < length { throw CodeError(message: "The provider history ends in an incomplete record. Wait for the owner to finish writing before resuming.") }
                    return false
                }
                if !finish && applications >= 8 { return true }
                continue
            }
            guard buffer.count <= 16 * 1024 * 1024 else { throw CodeError(message: "History record exceeds 16 MiB") }
            searched = buffer.count
            let readAnchor = buffer.count >= 128 ? Data(buffer.suffix(128)) : Data((anchor + buffer).suffix(128))
            var input: [String: Any] = ["provider": provider, "path": path, "device": source["device"]!, "inode": source["inode"]!, "offset": readOffset, "minimum_length": max(minimum, length), "anchor": readAnchor.base64EncodedString()]
            let requestedLength = min(1024 * 1024, length - readOffset, 16 * 1024 * 1024 + 1 - buffer.count)
            input["length"] = requestedLength
            let response = try await run(["agent", "history", "--host", node, "read"], input: input)
            guard response["node_id"] as? String == node, response["offset"] as? Int == readOffset,
                  let metadata = response["source"] as? [String: Any], metadata["path"] as? String == path,
                  metadata["provider"] as? String == provider,
                  (metadata["device"] as? NSNumber) == (source["device"] as? NSNumber), (metadata["inode"] as? NSNumber) == (source["inode"] as? NSNumber),
                  let size = metadata["length"] as? Int, size >= length,
                  let encoded = response["data"] as? String, encoded.utf8.count <= 1_398_104,
                  let bytes = Data(base64Encoded: encoded), !bytes.isEmpty, bytes.count <= requestedLength,
                  response["next_offset"] as? Int == readOffset + bytes.count, bytes.count <= length - readOffset else { throw CodeError(message: "The owner returned an invalid history chunk") }
            buffer.append(bytes); readOffset += bytes.count
        }
    }
}
