import Foundation
import HeyCodeCore

public struct ProjectIconSource: Codable, Hashable, Sendable {
    public var nodeId: String
    public var repository: String
    public var cwd: String
    public var icon: String?
}
public struct Project: Codable, Identifiable, Hashable, Sendable {
    public var id: String
    public var title: String
    public var path: String
    public var environment: String
    public var iconPath: String?
    public var localFilesAvailable: Bool?
    public var iconSource: ProjectIconSource?
    public var projectIds: [String]?
    public var scopeIDs: [String] { projectIds ?? [id] }
}
public struct Goal: Codable, Sendable, Equatable {
    public var objective: String
    public var status: String
    public var tokensUsed: Int?
}
public struct ThreadSummary: Codable, Identifiable, Sendable, Equatable {
    public var id: String
    public var projectId: String?
    public var title: String
    public var provider: String
    public var status: String
    public var updatedAt: Int64?
    public var sidebarAt: Int64?
    public var goal: Goal?
    public var goalStatus: String?
    public var parentId: String?
    public var sequence: Int64?
    public var model: String?
    public var effort: String?
    public var canExecute: Bool?
    public var canConfigureProvider: Bool?
}
public struct SidebarThread: Decodable {
    public let thread: ThreadSummary
    public let project: Project
}

public struct TranscriptItem: Codable, Identifiable, Sendable, Equatable {
    public var id: String
    public var sequence: Int64
    public var revision: Int64
    public var kind: String
    public var text: String
    public var status: String
    public var truncated: Bool
    public var createdAt: Int64?
    public var completedAt: Int64?
    public var turnId: String?
    public var toolName: String?
    public var toolInput: String?
}
public struct Page<T: Decodable>: Decodable { public let items: [T]; public let hasMore: Bool }
struct ProjectPage: Decodable { let items: [Project]; let hasMore: Bool; let revision: Int64 }
struct ProjectLookup: Decodable { let project: Project?; let revision: Int64 }
struct ProjectChange: Decodable { let project: Project; let revision: Int64; let matches: Bool; let beforeCursor: Bool }
struct ProjectChanges: Decodable { let items: [ProjectChange]; let hasMore: Bool; let revision: Int64 }
public struct WorkTurn: Decodable, Equatable {
    public let id: String
    public let startedAt: Int64?
    public let completedAt: Int64?
    public let status: String
}
public struct TranscriptPage: Decodable { public let items: [TranscriptItem]; public let order: [Int64]; public let hasOlder: Bool; public let hasNewer: Bool; public var turns: [WorkTurn]? }
public struct ThreadDetail: Decodable { public let thread: ThreadSummary?; public let project: Project?; public let parentTitle: String?; public let subagents: [ThreadSummary]; public let hasMoreSubagents: Bool }
public struct StoreStats: Decodable { public let projects: Int; public let threads: Int; public let messages: Int }
public struct ImportProgress: Decodable, Sendable {
    public let threadId: String?
    public let records: Int
    public let messages: Int
    public let bytesRead: Int64
    public let offset: Int64
    public let hasMore: Bool
}
public struct FullItem: Decodable { public struct Item: Decodable { public let text: String; public let truncated: Bool }; public let item: Item? }
private struct Envelope<T: Decodable>: Decodable { let ok: Bool; let result: T?; let error: String? }
public struct CodeError: LocalizedError {
    public let message: String
    public init(message: String) { self.message = message }
    public var errorDescription: String? { message }
}
struct DraftText: Decodable { let text: String }

/// Rust owns SQLite; this actor serializes its handle and keeps disk/query work off the UI thread.
public actor HistoryStore {
    private let handle: OpaquePointer
    public init(path: String) async throws {
        guard let handle = path.withCString({ hc_open($0) }) else { throw CodeError(message: "Could not open the conversation index at \(path)") }
        self.handle = handle
    }
    deinit { hc_close(handle) }
    private func response(_ request: [String: Any]) throws -> Data {
        try Task.checkCancellation()
        let data = try JSONSerialization.data(withJSONObject: request)
        guard let json = String(data: data, encoding: .utf8), let raw = json.withCString({ hc_call(handle, $0) }) else { throw CodeError(message: "The history core returned no response") }
        defer { hc_free(raw) }
        return Data(bytes: raw, count: strlen(raw))
    }
    public func json(_ request: [String: Any]) throws -> [String: Any] {
        let envelope = try JSONSerialization.jsonObject(with: response(request)) as? [String: Any] ?? [:]
        guard envelope["ok"] as? Bool == true, let result = envelope["result"] as? [String: Any] else { throw CodeError(message: envelope["error"] as? String ?? "The history operation failed") }
        return result
    }
    public func call<T: Decodable>(_ request: [String: Any], as type: T.Type = T.self) throws -> T {
        let envelope = try JSONDecoder().decode(Envelope<T>.self, from: response(request))
        guard envelope.ok, let result = envelope.result else { throw CodeError(message: envelope.error ?? "The history operation failed") }
        return result
    }
    public func write(_ request: [String: Any]) throws {
        struct Written: Decodable { let written: Int }
        var command = request; command["op"] = "write"
        let _: Written = try call(command)
    }
}
