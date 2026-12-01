import Foundation
import CoreFoundation

struct NativeHistoryState {
    var localNode: String?
    var sources: [String: Task<Bool, Error>] = [:]
}

extension NativeAgentExecution {
    func updateHistoryOwners(_ targets: [[String: Any]]) {
        if let local = targets.first(where: { $0["local"] as? Bool == true })?["node_id"] as? String { history.localNode = local }
    }
    public func stopHistorySynchronization() async {
        let sources = Array(history.sources.values)
        for task in sources { task.cancel() }
        for task in sources { _ = try? await task.value }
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
                if result["stopped"] as? Bool == true { return false }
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
