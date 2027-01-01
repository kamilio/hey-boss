import os
import Vision
import AVFoundation
import CoreAudio
#if canImport(FoundationModels)
import FoundationModels
import NaturalLanguage
#endif
import AppKit
import CryptoKit
import UniformTypeIdentifiers
import Foundation
import SQLite3
import ImageIO
import WebKit
import Darwin
import QuartzCore
import Quartz
import Carbon
import CryptoKit

@_silgen_name("launch_activate_socket")
func launchActivateSocket(_ name: UnsafePointer<CChar>, _ fds: UnsafeMutablePointer<UnsafeMutablePointer<Int32>?>, _ count: UnsafeMutablePointer<Int>) -> Int32

func onMain(_ action: @escaping () -> Void) {
    RunLoop.main.perform(inModes: [.common], block: action)
    CFRunLoopWakeUp(CFRunLoopGetMain())
}

struct IssueReference: Codable, Equatable {
    let project: String
    let number: Int64
    let host: String?
    func validate() throws {
        guard !project.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, project.utf8.count <= 8192,
              !project.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }), number > 0 else { throw StorageError(description: "Invalid issue relationship") }
        if let host { guard !host.isEmpty, host.utf8.count <= 253, host.first != "-", host.unicodeScalars.allSatisfy({ $0.isASCII && CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789._-@:[]").contains($0) }) else { throw StorageError(description: "Invalid issue SSH host") } }
    }
}

struct ConversationFile: Codable, Equatable {
    let id: UUID
    let name, type: String
    let size: Int
    var payload: [String:Any] { ["id":id.uuidString,"name":name,"type":type,"size":size] }
}

struct PhoneRequest: Codable {
    let action: String
    let session, chat, message: UUID?
    let pcm, text: String?
    var orientation: String? = nil
    let generation, played, received, revision, before, input: Int?
    let playbackMilliseconds, voiceStamp: Int?
    let history: UUID?
    let stableEnd: Int?
    let controlsOnly: Bool?
    let media: UUID?
    var slide: Int? = nil
    let compactTools: Bool?
    let toolID: String?
    let preferSVG: Bool?
    let duplex, keepRecording, muted: Bool?
    let file: ConversationFile?
    let data: String?
    let files: [UUID]?
}

struct Request: Codable {
    struct Speech: Codable {
        var global: Bool?
        var voice: String?
        var reset: Bool?
    }
    var speech: Speech? = nil
    var control_source: String?
    var phone: PhoneRequest?
    let command: String
    let chat_id: UUID?
    let archived: Bool?
    let selection_chat: UUID?
    let selection_time: Double?
    let selection_text, selection_source: String?
    let pause_id: UUID?
    let issue: IssueReference?
    let question: String?
    let project: String?
    let title: String?
    let description: String?
    let options: [String]?
    let autoclose: Double?
    let link_url: String?
    let t3_update: String?
    let link_label: String?
    let task_id: String?
    let task_ids: [String]?
    let count_only: Bool?
    let document_name: String?
    let attachment: DocumentAttachment?
    let comments_enabled: Bool?
    let sync: Bool
    let bridge_generation: String?
    let bridge_host: String?
    let source_host: String?
    let origin: LaunchOrigin?
    let muted: Bool?
    let page: Bool?
    let severity: String?
    let icon: String?
    let icon_path: String?

    /// Only ordinary notification creation uses receipts; secrets never enter Store.
    func notificationReceipt() throws -> (source: String, id: String, fingerprint: String)? {
        guard let id = task_id else { return nil }
        let source = source_host ?? ""
        guard !id.isEmpty, id.utf8.count <= 256, source.utf8.count <= 1024,
              !id.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }),
              !source.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }) else {
            throw StorageError(description: "Invalid notification request identity")
        }
        var payload = try JSONSerialization.jsonObject(with: JSONEncoder().encode(self)) as! [String: Any]
        // Reconnecting or changing how a caller waits cannot change notification identity.
        for key in ["task_id", "source_host", "sync", "bridge_host", "bridge_generation"] { payload.removeValue(forKey: key) }
        let bytes = try JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys, .withoutEscapingSlashes])
        return (source, id, SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined())
    }
}

struct Launcher: Codable {
    let pid: UInt32
    let executable: String
}

struct GitContext: Codable {
    let root: String
    let branch: String?
    let revision: String?
}

struct LaunchOrigin: Codable {
    let cwd: String
    let pid: UInt32
    let executable: String
    let git: GitContext?
    let launchers: [Launcher]
    var agent: NotificationAgent?
}

struct NotificationAgent: Codable {
    let id: String
    let kind: String
    let machine: String
    let host: String
    let session_id: String?
    let source: String?
    let model: String?
    let creation_run: Run?
    let invocation: Invocation?
    struct Run: Codable { let id: String; let project_id: String; let number: Int64; let started_at: Int64; let title: String? }
    struct Invocation: Codable { let offset: UInt64; let call_id: String? }
    var key: String { machine + ":" + id }
    func webURL() -> URL? {
        guard let session_id else { return nil }
        var params = URLComponents()
        params.queryItems = [URLQueryItem(name: "host", value: host), URLQueryItem(name: "run", value: creation_run?.id ?? "session:" + session_id), URLQueryItem(name: "project", value: creation_run?.project_id ?? "")]
        if let invocation { params.queryItems!.append(URLQueryItem(name: "at", value: String(invocation.offset))) }
        var url = URLComponents(string: "http://hey-boss.test/agents/session")!
        url.percentEncodedFragment = params.percentEncodedQuery
        return url.url
    }
}

func notificationSenderURL(_ row: Record) -> URL {
    var params = URLComponents()
    params.queryItems = [URLQueryItem(name: "view", value: "inbox"), URLQueryItem(name: "notice", value: row.taskID), URLQueryItem(name: "sender", value: "mute")]
    var url = URLComponents(string: "http://hey-boss.test/")!
    url.percentEncodedFragment = params.percentEncodedQuery
    return url.url!
}

struct DocumentAttachment: Codable {
    let name: String
    let mime: String
    let data: String
    func validatedImage() throws -> Data {
        guard name.utf8.count <= 1024, data.utf8.count <= 6 * 1024 * 1024,
              ["image/png", "image/jpeg", "image/gif", "image/webp"].contains(mime),
              let bytes = Data(base64Encoded: data), bytes.count <= 4 * 1024 * 1024,
              let image = CGImageSourceCreateWithData(bytes as CFData, [kCGImageSourceShouldCache: false] as CFDictionary),
              let properties = CGImageSourceCopyPropertiesAtIndex(image, 0, nil) as? [CFString: Any],
              let width = properties[kCGImagePropertyPixelWidth] as? NSNumber, let height = properties[kCGImagePropertyPixelHeight] as? NSNumber,
              width.int64Value > 0, height.int64Value > 0, width.int64Value <= 16384, height.int64Value <= 16384,
              CGImageSourceGetCount(image) > 0, CGImageSourceGetCount(image) <= 200,
              width.int64Value * height.int64Value <= 16_777_216 / Int64(CGImageSourceGetCount(image)) else { throw StorageError(description: "Review image is invalid or exceeds image limits") }
        return bytes
    }
}

struct DocumentSelection: Codable {
    let line_start: Int
    let line_end: Int
    let source_text: String
    var json: [String: Any] { ["line_start": line_start, "line_end": line_end, "source_text": source_text] }
}
struct DocumentComment: Codable {
    let id: String
    let text: String
    let quote: String?
    let created_at: Double
    var selection: DocumentSelection? = nil
    var json: [String: Any] {
        var result: [String: Any] = ["id": id, "text": text, "created_at": created_at]
        if let quote { result["quote"] = quote }
        if let selection { result["selection"] = selection.json }
        return result
    }
}

struct NotificationQuietHours: Codable {
    var enabled = true
    var start = "22:00"
    var end = "07:00"
    var time_zone = TimeZone.current.identifier
    func active(at date: Date = Date()) -> Bool {
        guard enabled else { return false }
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: time_zone) ?? .current
        let parts = calendar.dateComponents([.hour, .minute], from: date)
        let time = String(format: "%02d:%02d", parts.hour ?? 0, parts.minute ?? 0)
        return start < end ? time >= start && time < end : time >= start || time < end
    }
    static func load(_ path: String) -> Self {
        var db: OpaquePointer?
        guard sqlite3_open_v2(path, &db, SQLITE_OPEN_READONLY | SQLITE_OPEN_NOMUTEX, nil) == SQLITE_OK else {
            if let db { sqlite3_close(db) }; return Self()
        }
        defer { sqlite3_close(db) }
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(db, "SELECT quiet_hours FROM global_settings WHERE id=1", -1, &statement, nil) == SQLITE_OK else { return Self() }
        defer { sqlite3_finalize(statement) }
        guard sqlite3_step(statement) == SQLITE_ROW, let raw = sqlite3_column_text(statement, 0),
              let value = try? JSONDecoder().decode(Self.self, from: Data(String(cString: raw).utf8)) else { return Self() }
        return value
    }
}

struct Record: Codable {
    let taskID: String
    let kind: String
    let question: String
    var project: String?
    var title: String?
    let description: String
    let options: [String]
    let autoclose: Double?
    let linkURL: String?
    let linkLabel: String?
    let createdAt: Double
    var presentedAt: Double?
    var expiresAt: Double?
    var status: String
    var result: String?
    var origin: LaunchOrigin?
    var documentName: String?
    var attachment: DocumentAttachment?
    var commentsEnabled: Bool?
    var comments: [DocumentComment]?
    var sourceKnown: Bool?
    var sourceHost: String?
    var completedAt: Double?
    var severity: String?
    var icon: String?
    var iconData: Data?
    var bannerHidden: Bool?
    var quietHoursMuted: Bool?
    var agentMuted: Bool?
    var page: Bool?
    var issue: IssueReference?
    var pressureHost: String?
    var pressureEpisode: String?
    var pressureResolved: Bool?

    var isLocalSource: Bool { sourceHost == "This Mac" }
    var sourceLabel: String {
        guard let host = sourceHost else { return sourceKnown == true ? "This Mac" : "Source unavailable" }
        let clean = String(host.unicodeScalars.filter { !CharacterSet.controlCharacters.contains($0) }.map(String.init).joined().prefix(80))
        return clean.isEmpty ? "Server" : clean
    }
    var heading: String { "\(project ?? "Notifications") · \(title ?? "Untitled")" }

    var response: [String: Any] {
        var response: [String: Any] = ["task_id": taskID, "status": status]
        if let issue, let data = try? JSONEncoder().encode(issue), let json = try? JSONSerialization.jsonObject(with: data) { response["issue"] = json }
        if let result { response["result"] = result }
        if let documentName { response["document_name"] = documentName }
        if commentsEnabled == true {
            response["review_status"] = status == "pending" ? "open" : (status == "cancelled" ? "cancelled" : "finished")
            if let comments, !comments.isEmpty { response["comments"] = comments.map(\.json) }
        }
        return response
    }
}

func readRequest(_ fd: Int32) throws -> Data {
    let started = DispatchTime.now().uptimeNanoseconds
    let budget: UInt64 = 10_000_000_000
    var data = Data()
    var buffer = [UInt8](repeating: 0, count: 8192)
    while true {
        let elapsed = DispatchTime.now().uptimeNanoseconds &- started
        guard elapsed < budget else { throw StorageError(description: "Request timed out") }
        let remainingMilliseconds = Int32((budget - elapsed) / 1_000_000 + 1)
        var descriptor = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
        let ready = poll(&descriptor, 1, remainingMilliseconds)
        if ready < 0 && errno == EINTR { continue }
        guard ready > 0 else { throw StorageError(description: "Request timed out or disconnected") }
        let count = Darwin.read(fd, &buffer, buffer.count)
        if count == 0 { return data }
        if count < 0 && errno == EINTR { continue }
        guard count > 0 else { throw StorageError(description: "Request read failed") }
        guard data.count + count <= 8 * 1024 * 1024 else { throw StorageError(description: "Request exceeds size limit") }
        data.append(contentsOf: buffer.prefix(count))
    }
}

final class Reply {
    let fd: Int32
    var isConnected: Bool {
        var descriptor = pollfd(fd: fd, events: Int16(POLLOUT), revents: 0)
        return poll(&descriptor, 1, 0) >= 0 && descriptor.revents & Int16(POLLHUP | POLLERR | POLLNVAL) == 0
    }
    let channel: DispatchIO
    init(_ fd: Int32) {
        self.fd = fd
        channel = DispatchIO(type: .stream, fileDescriptor: fd, queue: .global(qos: .userInitiated)) { _ in Darwin.close(fd) }
    }
    func event(_ response: [String: Any], final: Bool = false, completion: ((Int32) -> Void)? = nil) {
        guard var bytes = try? JSONSerialization.data(withJSONObject: response) else { channel.close(); return }
        bytes.append(10)
        let data = bytes.withUnsafeBytes { DispatchData(bytes: $0) }
        channel.write(offset: 0, data: data, queue: .global(qos: .userInitiated)) { [self] done, _, error in
            if done && (final || error != 0) { channel.close() }
            if done { completion?(error) }
        }
    }
    func send(_ response: [String: Any]) {

        guard let bytes = try? JSONSerialization.data(withJSONObject: response) else { channel.close(); return }
        let data = bytes.withUnsafeBytes { DispatchData(bytes: $0) }
        channel.write(offset: 0, data: data, queue: .global(qos: .userInitiated)) { [self] done, _, _ in
            if done { channel.close() }
        }
        // Start this deadline only when answering; questions can await user input.
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 10) { [weak self] in
            self?.channel.close(flags: .stop)
        }
    }
}

struct StorageError: Error, CustomStringConvertible, LocalizedError {
    let description: String
    var errorDescription: String? { description }
}

func readScannerOutput(_ handle: FileHandle) throws -> Data {
    var data = Data()
    while let chunk = try handle.read(upToCount: 64 * 1024), !chunk.isEmpty {
        guard data.count + chunk.count <= 8 * 1024 * 1024 else {
            throw StorageError(description: "Scanner output exceeds 8 MiB; local data may be stale.")
        }
        data.append(chunk)
    }
    return data
}

func reportFailure(_ error: Error) {
    fputs("hey-boss: \(error)\n", stderr)
}

final class Database {
    let db: OpaquePointer
    init(_ path: String) throws {
        var pointer: OpaquePointer?
        let code = sqlite3_open(path, &pointer)
        guard code == SQLITE_OK, let opened = pointer else {
            if let pointer { sqlite3_close(pointer) }
            throw StorageError(description: "Cannot open notification history (SQLite \(code))")
        }
        db = opened
        sqlite3_busy_timeout(db, 3000)
        try execute("PRAGMA journal_mode=WAL; PRAGMA synchronous=FULL; CREATE TABLE IF NOT EXISTS dialogs (id TEXT PRIMARY KEY, status TEXT NOT NULL, body TEXT NOT NULL); CREATE INDEX IF NOT EXISTS pending ON dialogs(status);")
        try execute("CREATE TABLE IF NOT EXISTS muted_agents (sender TEXT PRIMARY KEY)")
        try execute("CREATE TABLE IF NOT EXISTS notification_receipts (source TEXT NOT NULL, request_id TEXT NOT NULL, fingerprint TEXT NOT NULL, task_id TEXT NOT NULL REFERENCES dialogs(id), PRIMARY KEY(source, request_id)) WITHOUT ROWID")
        try execute("CREATE INDEX IF NOT EXISTS inbox_issue ON dialogs(json_extract(body,'$.issue.project'),json_extract(body,'$.issue.number'),coalesce(json_extract(body,'$.issue.host'),'')) WHERE json_valid(body)")
        try execute("CREATE INDEX IF NOT EXISTS inbox_summary ON dialogs(status,json_extract(body,'$.project')) WHERE json_valid(body)")
        try execute("UPDATE dialogs SET body=json_set(body, '$.title', json_extract(body, '$.description')) WHERE json_valid(body) AND json_extract(body, '$.kind')='update' AND json_extract(body, '$.title') IS NULL;")
        try execute("CREATE VIEW IF NOT EXISTS notifications AS SELECT id, json_extract(body, '$.project') AS project, json_extract(body, '$.title') AS title, json_extract(body, '$.kind') AS kind, json_extract(body, '$.question') AS message, json_extract(body, '$.description') AS summary, status, json_extract(body, '$.createdAt') AS created_at, json_extract(body, '$.presentedAt') AS presented_at, json_extract(body, '$.completedAt') AS completed_at FROM dialogs;")
    }
    deinit { sqlite3_close(db) }
    func failure() -> StorageError { StorageError(description: String(cString: sqlite3_errmsg(db))) }
    func execute(_ sql: String) throws {
        guard sqlite3_exec(db, sql, nil, nil, nil) == SQLITE_OK else { throw failure() }
    }
    func statement(_ sql: String) throws -> OpaquePointer {
        var pointer: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &pointer, nil) == SQLITE_OK, let pointer else { throw failure() }
        return pointer
    }
    func save(_ row: Record) throws {
        let body = String(decoding: try JSONEncoder().encode(row), as: UTF8.self)
        let stmt = try statement("INSERT INTO dialogs VALUES (?, ?, ?) ON CONFLICT(id) DO UPDATE SET status=excluded.status, body=excluded.body")
        defer { sqlite3_finalize(stmt) }
        let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
        for (index, value) in [row.taskID, row.status, body].enumerated() {
            guard sqlite3_bind_text(stmt, Int32(index + 1), value, -1, transient) == SQLITE_OK else { throw failure() }
        }
        guard sqlite3_step(stmt) == SQLITE_DONE else { throw failure() }
    }
    func agentMuted(_ agent: NotificationAgent?) throws -> Bool {
        guard let agent else { return false }
        let stmt = try statement("SELECT 1 FROM muted_agents WHERE sender=?")
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_text(stmt, 1, agent.key, -1, unsafeBitCast(-1, to: sqlite3_destructor_type.self))
        let result = sqlite3_step(stmt)
        guard [SQLITE_ROW, SQLITE_DONE].contains(result) else { throw failure() }
        return result == SQLITE_ROW
    }
    func replay(_ receipt: (source: String, id: String, fingerprint: String)) throws -> Record? {
        let stmt = try statement("SELECT fingerprint, task_id FROM notification_receipts WHERE source=? AND request_id=?")
        defer { sqlite3_finalize(stmt) }
        let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
        guard sqlite3_bind_text(stmt, 1, receipt.source, -1, transient) == SQLITE_OK,
              sqlite3_bind_text(stmt, 2, receipt.id, -1, transient) == SQLITE_OK else { throw failure() }
        let code = sqlite3_step(stmt)
        if code == SQLITE_DONE { return nil }
        guard code == SQLITE_ROW, let digest = sqlite3_column_text(stmt, 0), let id = sqlite3_column_text(stmt, 1) else { throw failure() }
        guard String(cString: digest) == receipt.fingerprint else { throw StorageError(description: "Notification request ID was already used with different content") }
        return try get(String(cString: id))
    }
    func saveReceipt(_ receipt: (source: String, id: String, fingerprint: String), taskID: String) throws {
        let stmt = try statement("INSERT INTO notification_receipts(source, request_id, fingerprint, task_id) VALUES (?, ?, ?, ?)")
        defer { sqlite3_finalize(stmt) }
        let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
        for (index, value) in [receipt.source, receipt.id, receipt.fingerprint, taskID].enumerated() {
            guard sqlite3_bind_text(stmt, Int32(index + 1), value, -1, transient) == SQLITE_OK else { throw failure() }
        }
        guard sqlite3_step(stmt) == SQLITE_DONE else { throw failure() }
    }
    func muteAgent(_ agent: NotificationAgent, muted: Bool) throws {
        let stmt = try statement(muted ? "INSERT OR IGNORE INTO muted_agents(sender) VALUES(?)" : "DELETE FROM muted_agents WHERE sender=?")
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_text(stmt, 1, agent.key, -1, unsafeBitCast(-1, to: sqlite3_destructor_type.self))
        guard sqlite3_step(stmt) == SQLITE_DONE else { throw failure() }
    }
    func get(_ id: String) throws -> Record {
        let stmt = try statement("SELECT body FROM dialogs WHERE id=?")
        defer { sqlite3_finalize(stmt) }
        let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
        guard sqlite3_bind_text(stmt, 1, id, -1, transient) == SQLITE_OK else { throw failure() }
        let code = sqlite3_step(stmt)
        guard code == SQLITE_ROW else {
            if code == SQLITE_DONE { throw StorageError(description: "Unknown task ID") }
            throw failure()
        }
        guard let body = sqlite3_column_text(stmt, 0) else { throw StorageError(description: "Missing history record") }
        return try JSONDecoder().decode(Record.self, from: Data(String(cString: body).utf8))
    }
    func pending() throws -> [Record] {
        let stmt = try statement("SELECT body FROM dialogs WHERE status='pending' ORDER BY rowid")
        defer { sqlite3_finalize(stmt) }
        var rows: [Record] = []
        while true {
            let code = sqlite3_step(stmt)
            if code == SQLITE_DONE { return rows }
            guard code == SQLITE_ROW else { throw failure() }
            guard let body = sqlite3_column_text(stmt, 0) else { continue }
            do { rows.append(try JSONDecoder().decode(Record.self, from: Data(String(cString: body).utf8))) }
            catch { reportFailure(StorageError(description: "Skipped damaged history record: \(error)")) }
        }
    }
    func status(_ id: String) throws -> String {
        let stmt = try statement("SELECT status FROM dialogs WHERE id=?")
        defer { sqlite3_finalize(stmt) }
        let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
        guard sqlite3_bind_text(stmt,1,id,-1,transient) == SQLITE_OK else { throw failure() }
        guard sqlite3_step(stmt) == SQLITE_ROW, let raw = sqlite3_column_text(stmt,0) else { throw StorageError(description:"Unknown task ID") }
        return String(cString:raw)
    }
    func pendingCount() throws -> Int {
        let stmt = try statement("SELECT count(*) FROM dialogs WHERE status='pending'")
        defer { sqlite3_finalize(stmt) }
        guard sqlite3_step(stmt) == SQLITE_ROW else { throw failure() }
        return Int(sqlite3_column_int64(stmt,0))
    }
    func inboxRows(unreadOnly: Bool = false) throws -> [[String: Any]] {
        // Project list metadata and bounded 128px icon snapshots, never document/attachment bodies.
        let stmt = try statement("SELECT json_object('taskID',id,'kind',json_extract(body,'$.kind'),'title',substr(coalesce(json_extract(body,'$.title'),json_extract(body,'$.question')),1,256),'project',json_extract(body,'$.project'),'summary',substr(CASE WHEN json_extract(body,'$.kind')='alert' THEN json_extract(body,'$.question') ELSE json_extract(body,'$.description') END,1,500),'createdAt',json_extract(body,'$.createdAt'),'completedAt',json_extract(body,'$.completedAt'),'sourceHost',json_extract(body,'$.sourceHost'),'agent',json_extract(body,'$.origin.agent'),'agentMuted',json_extract(body,'$.agentMuted'),'severity',json_extract(body,'$.severity'),'icon',json_extract(body,'$.icon'),'iconData',json_extract(body,'$.iconData'),'commentsEnabled',json_extract(body,'$.commentsEnabled'),'issue',json_extract(body,'$.issue'),'status',status) FROM dialogs WHERE json_valid(body) \(unreadOnly ? "AND status='pending'" : "") ORDER BY coalesce(json_extract(body,'$.createdAt'),0) DESC,id")
        defer { sqlite3_finalize(stmt) }
        var rows: [[String: Any]] = []
        while true {
            let code = sqlite3_step(stmt)
            if code == SQLITE_DONE { return rows }
            guard code == SQLITE_ROW else { throw failure() }
            if let raw = sqlite3_column_text(stmt,0), let row = try JSONSerialization.jsonObject(with: Data(String(cString:raw).utf8)) as? [String:Any] { rows.append(row) }
        }
    }
    func inboxUnreadCount() throws -> Int {
        // Match list visibility without projecting archived records or icons.
        let stmt = try statement("SELECT count(*) FROM dialogs WHERE status='pending' AND json_valid(body)")
        defer { sqlite3_finalize(stmt) }
        guard sqlite3_step(stmt) == SQLITE_ROW else { throw failure() }
        return Int(sqlite3_column_int64(stmt,0))
    }
    func inboxSummary() throws -> [String: Any] {
        // Read the small covering index, not archived document bodies or icons.
        let stmt = try statement("SELECT status,json_extract(body,'$.project'),count(*) FROM dialogs INDEXED BY inbox_summary WHERE json_valid(body) GROUP BY status,json_extract(body,'$.project')")
        defer { sqlite3_finalize(stmt) }
        var unread = 0, archived = 0, projects = Set<String>()
        while true {
            let code = sqlite3_step(stmt)
            if code == SQLITE_DONE { return ["unread":unread,"archived":archived,"projects":projects.sorted()] }
            guard code == SQLITE_ROW else { throw failure() }
            let count = Int(sqlite3_column_int64(stmt,2))
            if let status = sqlite3_column_text(stmt,0), String(cString:status) == "pending" { unread += count } else { archived += count }
            if let project = sqlite3_column_text(stmt,1), !String(cString:project).isEmpty { projects.insert(String(cString:project)) }
        }
    }
    func inboxRelatedRows(_ issue: IssueReference) throws -> [[String: Any]] {
        let stmt = try statement("SELECT json_object('taskID',id,'title',substr(coalesce(json_extract(body,'$.title'),json_extract(body,'$.question')),1,256),'kind',json_extract(body,'$.kind'),'status',status,'commentsEnabled',json_extract(body,'$.commentsEnabled'),'issue',json_extract(body,'$.issue')) FROM dialogs WHERE json_valid(body) AND json_extract(body,'$.issue.project')=?1 AND json_extract(body,'$.issue.number')=?2 AND coalesce(json_extract(body,'$.issue.host'),'')=?3 ORDER BY coalesce(json_extract(body,'$.createdAt'),0) DESC,id")
        defer { sqlite3_finalize(stmt) }
        let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
        guard sqlite3_bind_text(stmt,1,issue.project,-1,transient)==SQLITE_OK,
              sqlite3_bind_int64(stmt,2,issue.number)==SQLITE_OK,
              sqlite3_bind_text(stmt,3,issue.host ?? "",-1,transient)==SQLITE_OK else { throw failure() }
        var rows: [[String: Any]] = []
        while true {
            let code = sqlite3_step(stmt)
            if code == SQLITE_DONE { return rows }
            guard code == SQLITE_ROW else { throw failure() }
            if let raw = sqlite3_column_text(stmt,0), let row = try JSONSerialization.jsonObject(with: Data(String(cString:raw).utf8)) as? [String:Any] { rows.append(row) }
        }
    }
    func transaction(_ action: () throws -> Void) throws {
        try execute("BEGIN IMMEDIATE")
        do { try action(); try execute("COMMIT") }
        catch { try? execute("ROLLBACK"); throw error }
    }
}

func runPageHook(_ row: Record, executable: URL) throws {
    guard FileManager.default.fileExists(atPath: executable.path) else { return }
    let input = Pipe(), process = Process()
    process.executableURL = executable
    process.standardInput = input
    process.standardOutput = FileHandle.nullDevice
    _ = fcntl(input.fileHandleForWriting.fileDescriptor, F_SETNOSIGPIPE, 1)
    let data = try JSONEncoder().encode(row)
    try process.run()
    let timeout = DispatchWorkItem {
        if process.isRunning { kill(process.processIdentifier, SIGKILL) }
    }
    DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 30, execute: timeout)
    defer { input.fileHandleForWriting.closeFile(); process.waitUntilExit(); timeout.cancel() }
    try input.fileHandleForWriting.write(contentsOf: data)
    try input.fileHandleForWriting.close()
    process.waitUntilExit()
    guard process.terminationStatus == 0 else {
        throw StorageError(description: "Page hook failed for \(row.taskID) (exit \(process.terminationStatus))")
    }
}

final class Store {
    let queue = DispatchQueue(label: "hey-boss.store", qos: .userInitiated)
    let database: Database
    var waiters: [String: [Reply]] = [:]
    var feedbackWaiters: [String: [Reply]] = [:]
    var show: (Record) -> Void = { _ in }
    var remove: (String) -> Void = { _ in }
    var removeMany: ([String]) -> Void = { _ in }
    var pendingChanged: (Int) -> Void = { _ in }
    var page: (Record) -> Void = { _ in }
    func refreshPendingCount() { if let count = try? database.pendingCount() { pendingChanged(count) } }
    init(_ path: String) throws { database = try Database(path) }
    var notificationsMuted: () -> Bool = { false }
    var quietHoursWereActive = false
    func mutePendingNotifications() {
        let active = notificationsMuted()
        guard active != quietHoursWereActive else { return }
        quietHoursWereActive = active
        guard active else { return }
        do {
            let pending = try database.pending().filter { $0.page != true }
            try database.transaction {
                for var row in pending where row.quietHoursMuted != true { row.quietHoursMuted = true; try database.save(row) }
            }
            removeMany(pending.map(\.taskID))
        } catch { reportFailure(error) }
    }
    func restore() {
        defer { refreshPendingCount() }
        do {
            let muted = notificationsMuted()
            for var row in try database.pending() {
                // Live warnings are restored only after a fresh host sample.
                if row.pressureHost != nil { continue }
                if let expiry = row.expiresAt, expiry <= Date().timeIntervalSince1970 { complete(row.taskID, nil) }
                else {
                    if row.page != true {
                        if muted { row.quietHoursMuted = true; try database.save(row) }
                        if row.quietHoursMuted == true || row.agentMuted == true { continue }
                        if try database.agentMuted(row.origin?.agent) { continue }
                    }
                    if row.bannerHidden == true { row.bannerHidden = false; try database.save(row) }
                    show(row)
                }
            }
        } catch { reportFailure(error) }
    }
    func handle(_ request: Request, _ reply: Reply) {
        do { try process(request, reply) }
        catch { reply.send(["status": "error", "error": String(describing: error)]); reportFailure(error) }
    }
    func notifyQuota(_ id: String, title: String, message: String) throws {
        let receipt = (source: "subscription-quota", id: id, fingerprint: id)
        var created: Record?
        try database.transaction {
            guard try database.replay(receipt) == nil else { return }
            var row = Record(taskID: UUID().uuidString.lowercased(), kind: "alert", question: message, project: "Subscriptions", title: title, description: "", options: [], autoclose: nil, linkURL: nil, linkLabel: nil, createdAt: Date().timeIntervalSince1970, status: "pending")
            row.severity = "warning"; row.icon = "gauge.with.dots.needle.100percent"
            row.sourceKnown = true; row.sourceHost = "This Mac"
            row.quietHoursMuted = notificationsMuted()
            try database.save(row); try database.saveReceipt(receipt, taskID: row.taskID)
            created = row
        }
        if let row = created {
            refreshPendingCount()
            if row.quietHoursMuted != true { show(row) }
        }
    }
    var presentedPressure = Set<String>()
    var pressureWarning: (Record) -> Void = { _ in }
    func synchronizePressure(_ notices: [HostPressureNotice]) throws {
        let current = Dictionary(notices.map { ($0.host, $0) }, uniquingKeysWith: { first, _ in first })
        let pending = try database.pending().filter { $0.pressureHost != nil }
        presentedPressure.formIntersection(pending.map(\.taskID))
        if pending.isEmpty && current.isEmpty { return }
        var removed: [String] = [], shown: [Record] = [], warnings: [Record] = [], changed = false
        try database.transaction {
            for var row in pending where current[row.pressureHost!]?.episode != row.pressureEpisode {
                row.status = "ok"; row.completedAt = Date().timeIntervalSince1970
                row.pressureResolved = true
                try database.save(row); removed.append(row.taskID)
            }
            for notice in current.values.sorted(by: { $0.host < $1.host }) {
                let receipt = (source: "host-pressure", id: notice.episode, fingerprint: notice.episode)
                let row: Record
                if var saved = try database.replay(receipt) {
                    // Lost telemetry may hide a still-active episode. Reuse its card
                    // on reconnect, while preserving an explicit user dismissal.
                    if saved.pressureResolved == true {
                        saved.status = "pending"; saved.completedAt = nil; saved.pressureResolved = false
                        try database.save(saved)
                        changed = true
                    }
                    row = saved
                }
                else {
                    var created = Record(taskID: UUID().uuidString.lowercased(), kind: "alert", question: notice.message, project: notice.label, title: notice.title, description: "", options: [], autoclose: nil, linkURL: nil, linkLabel: nil, createdAt: Date().timeIntervalSince1970, status: "pending")
                    created.pressureHost = notice.host; created.pressureEpisode = notice.episode
                    created.sourceKnown = true; created.sourceHost = notice.label
                    created.severity = "warning"; created.icon = "desktopcomputer"
                    created.quietHoursMuted = notificationsMuted()
                    try database.save(created); try database.saveReceipt(receipt, taskID: created.taskID)
                    changed = true
                    row = created
                }
                if row.status == "pending", row.quietHoursMuted != true, !presentedPressure.contains(row.taskID) { shown.append(row) }
                warnings.append(row)
            }
        }
        presentedPressure.subtract(removed)
        // Commit the replacement first; remove the obsolete card before showing its successor.
        if !removed.isEmpty { removeMany(removed) }
        for row in shown { presentedPressure.insert(row.taskID); show(row) }
        for row in warnings { pressureWarning(row) }
        if changed || !removed.isEmpty { refreshPendingCount() }
    }
    func process(_ request: Request, _ reply: Reply) throws {
        func invalid(_ message: String) -> StorageError { StorageError(description: message) }
        if request.command.hasPrefix("inbox_") { try processInbox(request, reply); return }
        if ["alert", "update", "ask"].contains(request.command) {
            guard let project = request.project, !project.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                  let title = request.title, !title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                  let question = request.question else { throw invalid("Project, title and message are required") }
            if let seconds = request.autoclose, !seconds.isFinite || seconds <= 0 || seconds > 31_536_000 { throw invalid("Autoclose must be positive and at most 31536000 seconds") }
            guard (request.link_url == nil) == (request.link_label == nil) else { throw invalid("Link URL and label must be supplied together") }
            if let link = request.link_url {
                guard let url = URL(string: link), let scheme = url.scheme, ["https", "http", "file"].contains(scheme.lowercased()) else { throw invalid("Unsupported link URL") }
            }
            let options = request.options ?? []
            if request.command != "alert", request.description == nil { throw invalid("Description is required") }
            let receipt = try request.notificationReceipt()
            var stored: Record!, created = false
            // Receipt and native row commit together, before replying or showing.
            try database.transaction {
                if let receipt, let replay = try database.replay(receipt) { stored = replay; return }
                var row = Record(taskID: UUID().uuidString.lowercased(), kind: request.command == "update" ? "update" : (request.command == "alert" ? "alert" : (options.isEmpty ? "prompt" : "approval")), question: question, project: project, title: title, description: request.description ?? "", options: request.command == "ask" ? options : [], autoclose: request.autoclose, linkURL: request.link_url, linkLabel: request.link_label, createdAt: Date().timeIntervalSince1970, presentedAt: nil, expiresAt: nil, status: "pending", result: nil, origin: request.origin)
                try request.issue?.validate(); row.issue = request.issue
                row.documentName = request.document_name.map { String($0.prefix(256)) }
                if let attachment = request.attachment { _ = try attachment.validatedImage(); row.attachment = attachment }
                row.commentsEnabled = request.command == "update" && request.comments_enabled == true
                row.sourceKnown = request.source_host != nil
                row.sourceHost = request.source_host
                row.severity = request.severity; row.icon = request.icon
                row.iconData = request.icon_path.flatMap(snapshotIcon)
                row.page = request.page
                row.quietHoursMuted = row.page != true && notificationsMuted()
                row.agentMuted = try row.page != true && database.agentMuted(row.origin?.agent)
                try database.save(row)
                if let receipt { try database.saveReceipt(receipt, taskID: row.taskID) }
                stored = row; created = true
            }
            let row = stored!
            if created { refreshPendingCount() }
            if request.sync && row.status == "pending" { waiters[row.taskID, default: []].append(reply) }
            else { reply.send(created ? ["task_id": row.taskID] : row.response) }
            if created && row.quietHoursMuted != true && row.agentMuted != true { show(row) }
            if created && row.page == true { page(row) }
            return
        }
        guard ["status", "hide", "wait"].contains(request.command) else { throw invalid("Unknown command") }
        guard let id = request.task_id, !id.isEmpty else { throw invalid("Task ID is required") }
        let row = try database.get(id)
        switch request.command {
        case "status":
            if request.sync && row.status == "pending" {
                if row.commentsEnabled == true {
                    if row.comments?.isEmpty == false { reply.send(row.response) }
                    else { feedbackWaiters[row.taskID, default: []].append(reply) }
                } else if row.kind == "prompt" || row.kind == "approval" { waiters[row.taskID, default: []].append(reply) }
                else { throw invalid("Only questions or enabled document reviews can be waited on") }
            } else { reply.send(row.response) }
        case "hide":
            dismiss([row.taskID]) { result in
                do { try result.get(); reply.send(try self.database.get(row.taskID).response) }
                catch { reply.send(["status":"error", "error":String(describing:error)]) }
            }
        default:
            guard row.kind == "prompt" || row.kind == "approval" || row.commentsEnabled == true else { throw invalid("Only questions or enabled document reviews can be waited on") }
            if row.status != "pending" { reply.send(row.response) }
            else { waiters[row.taskID, default: []].append(reply) }
        }
    }
    func inboxReply(_ reply: Reply, task: Record? = nil, rows: [[String:Any]]? = nil, changed: Bool = false) throws {
        var value: [String:Any] = ["changed":changed]
        if let rows { value["tasks"] = rows; value["unread"] = rows.filter { $0["status"] as? String == "pending" }.count }
        if let task {
            var object = try JSONSerialization.jsonObject(with: JSONEncoder().encode(task)) as! [String: Any]
            object["senderMuted"] = try database.agentMuted(task.origin?.agent)
            value["task"] = object
        }
        let data = try JSONSerialization.data(withJSONObject:value)
        reply.send(["task_id":task?.taskID ?? "inbox", "status":"ok","result":String(decoding:data,as:UTF8.self)])
    }
    func processInbox(_ request: Request, _ reply: Reply) throws {
        if request.command == "inbox_unread" {
            var value = try database.inboxSummary()
            value["tasks"] = try database.inboxRows(unreadOnly:true)
            let data = try JSONSerialization.data(withJSONObject:value)
            reply.send(["task_id":"inbox", "status":"ok", "result":String(decoding:data,as:UTF8.self)])
            return
        }
        if request.command == "inbox_list", let issue = request.issue {
            try issue.validate()
            let data = try JSONSerialization.data(withJSONObject:["tasks":database.inboxRelatedRows(issue),"unread":database.inboxUnreadCount()])
            reply.send(["task_id":"inbox", "status":"ok", "result":String(decoding:data,as:UTF8.self)])
            return
        }
        if request.command == "inbox_list" && request.count_only == true {
            let data = try JSONSerialization.data(withJSONObject:["unread":database.inboxUnreadCount()])
            reply.send(["task_id":"inbox", "status":"ok", "result":String(decoding:data,as:UTF8.self)])
            return
        }
        if request.command == "inbox_list" { try inboxReply(reply,rows:database.inboxRows()); return }
        if request.command == "inbox_clear" {
            guard let ids = request.task_ids, !ids.isEmpty, ids.count <= 10000,
                  Set(ids).count == ids.count, ids.allSatisfy({ !$0.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty && $0.utf8.count <= 256 && !$0.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }) }) else { throw StorageError(description:"Select 1–10000 unique notice IDs") }
            // Validate the complete snapshot before changing any records.
            let pending = try ids.filter { try database.status($0) == "pending" }
            dismiss(pending) { result in
                do {
                    try result.get()
                    let cleared = try pending.filter { try self.database.status($0) != "pending" }.count
                    let data = try JSONSerialization.data(withJSONObject:["cleared":cleared,"changed":cleared>0])
                    reply.send(["task_id":"inbox","status":"ok","result":String(decoding:data,as:UTF8.self)])
                } catch { reply.send(["status":"error", "error":String(describing:error)]) }
            }
            return
        }
        guard let id = request.task_id, !id.isEmpty, id.utf8.count <= 256 else { throw StorageError(description:"Task ID is required") }
        var row = try database.get(id)
        let before = try JSONEncoder().encode(row)
        var senderChanged = false
        let completed: (Result<Record, Error>) -> Void = { result in
            do {
                let updated = try result.get()
                try self.inboxReply(reply, task:updated, changed:before != JSONEncoder().encode(updated))
            } catch { reply.send(["status":"error", "error":String(describing:error)]) }
        }
        switch request.command {
        case "inbox_mute_agent":
            guard let agent = row.origin?.agent, !agent.id.isEmpty, !agent.machine.isEmpty, let muted = request.muted else { throw StorageError(description: "This notice has no recorded sender identity") }
            senderChanged = try database.agentMuted(agent) != muted
            var hidden: [String] = []
            try database.transaction {
                try database.muteAgent(agent, muted: muted)
                if muted {
                    for var pending in try database.pending() where pending.origin?.agent?.key == agent.key && pending.page != true {
                        pending.agentMuted = true
                        try database.save(pending)
                        hidden.append(pending.taskID)
                    }
                }
            }
            removeMany(hidden)
        case "inbox_view": break
        case "inbox_read":
            if row.status == "pending" && ["alert","update"].contains(row.kind) && row.commentsEnabled != true { finishAsync(id,nil,completion:completed); return }
        case "inbox_respond":
            guard ["prompt","approval"].contains(row.kind), let answer = request.question, !answer.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty, answer.utf8.count <= 65536 else { throw StorageError(description:"A valid answer is required") }
            if row.status == "pending" { finishAsync(id,answer,completion:completed); return }
        case "inbox_dismiss":
            dismiss([id]) { result in
                completed(result.flatMap { _ in Result { try self.database.get(id) } })
            }
            return
        case "inbox_comment": _ = try addComment(id,text:request.question ?? "",quote:request.description)
        case "inbox_finish_review":
            guard row.kind == "update", row.commentsEnabled == true else { throw StorageError(description:"This is not a document review") }
            if row.status == "pending" { finishAsync(id,nil,completion:completed); return }
        case "inbox_link":
            try request.issue?.validate()
            if row.issue != request.issue {
                row.issue = request.issue
                try database.transaction { try database.save(row) }
            }
        case "inbox_open_link":
            guard let raw = row.linkURL, let url = URL(string:raw), ["https","http","file"].contains(url.scheme?.lowercased() ?? "") else { throw StorageError(description:"This notice has no supported destination") }
            onMain {
                let opened = NSWorkspace.shared.open(url)
                self.queue.async {
                    do {
                        guard opened else { throw StorageError(description:"Could not open the destination") }
                        if row.status == "pending", ["alert","update"].contains(row.kind), row.commentsEnabled != true { self.finishAsync(id,nil,completion:completed); return }
                        try self.inboxReply(reply,task:self.database.get(id),changed:opened)
                    } catch { reply.send(["status":"error","error":String(describing:error)]) }
                }
            }
            return
        default: throw StorageError(description:"Unknown Inbox command")
        }
        let updated = try database.get(id)
        try inboxReply(reply,task:updated,changed:senderChanged || before != JSONEncoder().encode(updated))
    }
    func addComment(_ id: String, text: String, quote: String?, commentID: String? = nil, selection: DocumentSelection? = nil) throws -> Record {
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, text.utf8.count <= 16 * 1024 else { throw StorageError(description: "Comment must contain 1–16384 bytes") }
        var row = try database.get(id)
        guard row.commentsEnabled == true, row.status == "pending" else { throw StorageError(description: "This document review is not open") }
        guard commentID != nil || (row.comments?.count ?? 0) < 200 else { throw StorageError(description: "Document review comment limit reached") }
        let quote = quote.map { String($0.prefix(2000)) }.flatMap { $0.isEmpty ? nil : $0 }
        if let commentID {
            guard let index = row.comments?.firstIndex(where: { $0.id == commentID }), let old = row.comments?[index] else { throw StorageError(description: "Comment no longer exists") }
            row.comments?[index] = DocumentComment(id: old.id, text: text, quote: quote, created_at: old.created_at, selection: selection ?? old.selection)
        } else {
            row.comments = (row.comments ?? []) + [DocumentComment(id: UUID().uuidString.lowercased(), text: text, quote: quote, created_at: Date().timeIntervalSince1970, selection: selection)]
        }
        guard try JSONEncoder().encode(row.comments).count <= 3 * 1024 * 1024 else { throw StorageError(description: "Document review comment storage limit reached") }
        try database.save(row)
        for reply in feedbackWaiters.removeValue(forKey: id) ?? [] { reply.send(row.response) }
        return row
    }
    func presented(_ id: String, _ timestamp: Double) {
        do {
            guard timestamp.isFinite else { return }
            var row = try database.get(id)
            guard row.status == "pending", row.presentedAt == nil else { return }
            row.presentedAt = timestamp
            if let seconds = row.autoclose { row.expiresAt = timestamp + seconds }
            try database.save(row)
        } catch { reportFailure(error) }
    }
    func complete(_ ids: [String]) { dismiss(ids) }
    func complete(_ id: String, _ result: String?) {
        finishAsync(id, result) { if case .failure(let error) = $0 { reportFailure(error) } }
    }
    func finish(_ id: String, _ result: String?) throws {
        defer { refreshPendingCount() }
        var row = try database.get(id)
        guard row.status == "pending" else { return }
        if row.kind == "approval", result == nil || !row.options.contains(result ?? "") { throw StorageError(description: "Invalid approval answer") }
        if row.kind == "prompt", result == nil { throw StorageError(description: "Missing prompt answer") }
        row.status = "ok"; row.completedAt = Date().timeIntervalSince1970; row.result = result
        try database.save(row)
        for reply in (waiters.removeValue(forKey: id) ?? []) + (feedbackWaiters.removeValue(forKey: id) ?? []) { reply.send(row.response) }
        remove(id)
    }
    // Completion commits locally before notifying the waiting command.
    func finishAsync(_ id: String, _ result: String?, completion: @escaping (Result<Record, Error>) -> Void) {
        do { try finish(id, result); completion(.success(try database.get(id))) }
        catch { completion(.failure(error)) }
    }
    func dismiss(_ ids: [String], completion: ((Result<Void, Error>) -> Void)? = nil) {
        do { try dismissRecords(ids); completion?(.success(())) }
        catch { reportFailure(error); completion?(.failure(error)) }
    }
    func dismissRecords(_ ids: [String]) throws {
        defer { refreshPendingCount() }
        var changed: [Record] = []
        try database.transaction {
            for id in Set(ids) {
                var row = try database.get(id)
                guard row.status == "pending" else { continue }
                row.status = row.kind == "prompt" || row.kind == "approval" || row.commentsEnabled == true ? "cancelled" : "ok"
                row.completedAt = Date().timeIntervalSince1970
                try database.save(row); changed.append(row)
            }
        }
        for row in changed {
            for reply in (waiters.removeValue(forKey: row.taskID) ?? []) + (feedbackWaiters.removeValue(forKey: row.taskID) ?? []) { reply.send(row.response) }
        }
        removeMany(ids)
    }
}

enum Severity: String {
    case neutral, info, success, warning, error

    var color: NSColor {
        switch self {
        case .neutral: return .secondaryLabelColor
        case .info: return .systemBlue
        case .success: return .systemGreen
        case .warning: return .systemOrange
        case .error: return .systemRed
        }
    }
    var textColor: NSColor {
        NSColor(name: nil) { appearance in
            if appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua { return self.color }
            switch self {
            case .neutral: return .secondaryLabelColor
            case .info: return NSColor(srgbRed: 0.02, green: 0.36, blue: 0.73, alpha: 1)
            case .success: return NSColor(srgbRed: 0.12, green: 0.43, blue: 0.22, alpha: 1)
            case .warning: return NSColor(srgbRed: 0.60, green: 0.32, blue: 0.02, alpha: 1)
            case .error: return NSColor(srgbRed: 0.78, green: 0.13, blue: 0.17, alpha: 1)
            }
        }
    }
    var label: String {
        switch self {
        case .neutral: return "Update"
        case .info: return "Information"
        case .success: return "Success"
        case .warning: return "Warning"
        case .error: return "Error"
        }
    }
    var symbol: String {
        switch self {
        case .neutral: return "bell"
        case .info: return "info.circle.fill"
        case .success: return "checkmark.circle.fill"
        case .warning: return "exclamationmark.triangle.fill"
        case .error: return "xmark.octagon.fill"
        }
    }
    var priority: Int {
        switch self {
        case .neutral: return 0
        case .info: return 1
        case .success: return 2
        case .warning: return 3
        case .error: return 4
        }
    }
}

let iconSymbols = [
    "info": "info.circle.fill", "success": "checkmark.circle.fill",
    "warning": "exclamationmark.triangle.fill", "error": "xmark.octagon.fill",
    "build": "hammer.fill", "code": "chevron.left.forwardslash.chevron.right",
    "test": "checklist", "review": "text.magnifyingglass", "deploy": "shippingbox.fill",
    "docs": "doc.text.fill", "folder": "folder.fill", "bell": "bell.fill",
    "question": "questionmark.bubble.fill"
]

extension Record {
    var visualSeverity: Severity { Severity(rawValue: severity ?? "neutral") ?? .neutral }
    var visualLabel: String {
        if visualSeverity != .neutral { return visualSeverity.label }
        return kind == "update" ? "Update" : (kind == "alert" ? "Notification" : "Question")
    }
    var defaultSymbol: String {
        if visualSeverity != .neutral { return visualSeverity.symbol }
        return kind == "update" ? "doc.text.fill" : (kind == "alert" ? "bell.fill" : "questionmark.bubble.fill")
    }
}

// Read raster dimensions without decoding full-resolution pixels. A tiny compressed
// file can otherwise expand to hundreds of megabytes on the app's main thread.
func boundedIconImage(_ data: Data, maximumPixelSize: Int = 128) -> NSImage? {
    // Some ImageIO sources recognize PDF but expose no raster properties.
    // Handle vector pages before trying the raster thumbnail path.
    if data.starts(with: Data("%PDF-".utf8)) {
        guard let page = NSPDFImageRep(data: data), page.pageCount > 0 else { return nil }
        page.currentPage = 0
        let image = NSImage(size: page.size)
        image.addRepresentation(page)
        return image
    }
    if let source = CGImageSourceCreateWithData(data as CFData, [kCGImageSourceShouldCache: false] as CFDictionary) {
        guard let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = properties[kCGImagePropertyPixelWidth] as? NSNumber,
              let height = properties[kCGImagePropertyPixelHeight] as? NSNumber else { return nil }
        let w = width.doubleValue, h = height.doubleValue
        guard w.isFinite, h.isFinite, w > 0, h > 0, w <= 16384, h <= 16384, w * h <= 16_777_216 else { return nil }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: maximumPixelSize,
            kCGImageSourceShouldCacheImmediately: true
        ]
        guard let thumbnail = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else { return nil }
        return NSImage(cgImage: thumbnail, size: .zero)
    }
    return nil
}

// Store a small, self-contained image in history so caller files can be moved or deleted.
func snapshotIcon(_ path: String) -> Data? {
    guard path.hasPrefix("/"),
          let attributes = try? FileManager.default.attributesOfItem(atPath: path),
          attributes[.type] as? FileAttributeType == .typeRegular,
          let size = attributes[.size] as? NSNumber, size.intValue <= 4 * 1024 * 1024,
          let data = try? Data(contentsOf: URL(fileURLWithPath: path)), data.count <= 4 * 1024 * 1024,
          let image = boundedIconImage(data),
          image.size.width > 0, image.size.height > 0,
          image.size.width <= 16384, image.size.height <= 16384,
          let bitmap = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 128, pixelsHigh: 128, bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0),
          let context = NSGraphicsContext(bitmapImageRep: bitmap) else { return nil }
    let scale = min(128 / image.size.width, 128 / image.size.height)
    let fitted = NSSize(width: image.size.width * scale, height: image.size.height * scale)
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = context
    image.draw(in: NSRect(x: (128 - fitted.width) / 2, y: (128 - fitted.height) / 2, width: fitted.width, height: fitted.height), from: .zero, operation: .copy, fraction: 1)
    NSGraphicsContext.restoreGraphicsState()
    return bitmap.representation(using: .png, properties: [:])
}

final class IconBadge: NSView {
    let imageView = NSImageView()
    let row: Record
    let usesCustomImage: Bool
    init(_ row: Record, frame: NSRect) {
        self.row = row
        let custom = row.iconData.flatMap(NSImage.init(data:))
        usesCustomImage = custom != nil
        super.init(frame: frame)
        let symbol = row.icon.map { iconSymbols[$0] ?? $0 } ?? row.defaultSymbol
        imageView.image = custom ?? NSImage(systemSymbolName: symbol, accessibilityDescription: nil) ?? NSImage(systemSymbolName: row.defaultSymbol, accessibilityDescription: nil)
        imageView.symbolConfiguration = NSImage.SymbolConfiguration(pointSize: frame.width * 0.66, weight: .medium)
        imageView.contentTintColor = custom == nil ? (row.visualSeverity == .neutral ? .labelColor : row.visualSeverity.textColor) : nil
        imageView.imageScaling = .scaleProportionallyUpOrDown
        imageView.frame = bounds.insetBy(dx: frame.width * 0.10, dy: frame.height * 0.10)
        imageView.autoresizingMask = [.width, .height]
        addSubview(imageView)
        if row.visualSeverity != .neutral && (custom != nil || symbol != row.visualSeverity.symbol) {
            let markSize = max(11, min(15, frame.width * 0.42))
            let mark = StatusMark(row.visualSeverity, frame: NSRect(x: frame.width - markSize + 1, y: 0, width: markSize, height: markSize))
            addSubview(mark)
        }
        setAccessibilityElement(true)
        setAccessibilityRole(.image)
        setAccessibilityLabel(row.visualLabel)
        toolTip = row.visualLabel
    }
    required init?(coder: NSCoder) { return nil }
    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        needsDisplay = true
    }
}

final class StatusMark: NSView {
    init(_ severity: Severity, frame: NSRect) {
        super.init(frame: frame)
        let image = NSImageView(frame: bounds.insetBy(dx: 1.5, dy: 1.5))
        image.image = NSImage(systemSymbolName: severity.symbol, accessibilityDescription: nil)
        image.symbolConfiguration = .init(pointSize: 12, weight: .semibold)
        image.contentTintColor = severity.textColor
        image.imageScaling = .scaleProportionallyUpOrDown
        addSubview(image)
    }
    required init?(coder: NSCoder) { return nil }
    override func draw(_ dirtyRect: NSRect) {
        NSColor.windowBackgroundColor.setFill()
        NSBezierPath(ovalIn: bounds).fill()
    }
}

func severityLabel(_ row: Record, frame: NSRect) -> PlainTextField {
    let label = PlainTextField(labelWithString: row.visualLabel)
    label.font = .systemFont(ofSize: 10, weight: .semibold)
    label.textColor = row.visualSeverity.textColor
    label.frame = frame
    label.setAccessibilityLabel(row.visualLabel)
    return label
}

func markdownLinkURL(_ link: URL) -> URL? {
    if let scheme = link.scheme {
        return ["https", "http", "file", "mailto"].contains(scheme.lowercased()) ? link : nil
    }
    // Agent reports commonly link directly to absolute workspace paths.
    // Relative links have no document base to resolve against.
    guard link.host == nil, link.path.hasPrefix("/") else { return nil }
    return URL(fileURLWithPath: link.path)
}

// Only parser-recognized HTML changes pronunciation; code and escaped examples stay literal.
let pronunciationAttribute = NSAttributedString.Key("HeyPronounce")
private let slideCuePattern = try! NSRegularExpression(pattern: #"^<(?:slide\s+index\s*=\s*(["'])([0-9]+)\1|highlight\s+target\s*=\s*(["'])([^"'<>\s]+)\3|point\s+target\s*=\s*(["'])([^"'<>\s]+)\5|clear)\s*/>$"#)
func slideCue(_ tag: String) -> [String: Any]? {
    let source = tag as NSString
    guard let match = slideCuePattern.firstMatch(in: tag, range: NSRange(location: 0, length: source.length)) else { return nil }
    if match.range(at: 2).location != NSNotFound {
        guard let index = Int(source.substring(with: match.range(at: 2))), index > 0 else { return nil }
        return ["index": index]
    }
    for (capture, key) in [(4, "highlight"), (6, "point")] where match.range(at: capture).location != NSNotFound {
        return [key: source.substring(with: match.range(at: capture))]
    }
    return ["clear": true]
}

// Keep source Markdown intact for the phone, including code and escaped examples.
func slideTags(_ source: String) -> [(range: NSRange, cue: [String: Any]?)] {
    guard source.contains("<") else { return [] }
    var tags: [(range: NSRange, cue: [String: Any]?)] = []
    var cursor = source.startIndex, ticks = 0
    while cursor < source.endIndex {
        if source[cursor] == "\\", ticks == 0 {
            cursor = source.index(after: cursor)
            if cursor < source.endIndex { cursor = source.index(after: cursor) }
            continue
        }
        if source[cursor] == "`" {
            let end = source[cursor...].firstIndex(where: { $0 != "`" }) ?? source.endIndex
            let count = source.distance(from: cursor, to: end)
            if ticks == 0 { ticks = count } else if ticks == count { ticks = 0 }
            cursor = end; continue
        }
        guard ticks == 0, source[cursor] == "<" else { cursor = source.index(after: cursor); continue }
        if source[cursor...].hasPrefix("<!--") {
            cursor = source.range(of: "-->", range: cursor..<source.endIndex)?.upperBound ?? source.endIndex
            continue
        }
        if let close = source[cursor...].firstIndex(of: ">") {
            let end = source.index(after: close)
            if let cue = slideCue(String(source[cursor..<end])) { tags.append((NSRange(cursor..<end, in: source), cue)) }
            cursor = end
        } else {
            let tail = String(source[cursor...])
            if ["<slide", "<highlight", "<point", "<clear"].contains(where: { name in
                if name.hasPrefix(tail) { return true }
                guard tail.hasPrefix(name), let next = tail.dropFirst(name.count).first else { return false }
                return next.isWhitespace || next == "/"
            }) {
                tags.append((NSRange(cursor..<source.endIndex, in: source), nil))
            }
            break
        }
    }
    return tags
}
func slideTranscript(_ source: String) -> String {
    let tags = slideTags(source)
    guard !tags.isEmpty else { return source }
    let result = NSMutableString(string: source)
    for tag in tags.reversed() { result.deleteCharacters(in: tag.range) }
    return result as String
}
func conversationMarkdown(_ source: String, size: CGFloat, color: NSColor, cue: @escaping (Int, [String: Any]) -> Void = { _, _ in }) -> NSAttributedString {
    let tags = slideTags(source)
    let complete = tags.last.flatMap { $0.cue == nil ? (source as NSString).substring(to: $0.range.location) : nil } ?? source
    return markdown(complete, size: size, color: color, slideCue: cue)
}

func pronunciationHTML(_ source: String, depth: inout Int, cue: ((Int, [String: Any]) -> Void)? = nil) -> String {
    var visible = "", start = source.startIndex
    while start < source.endIndex {
        guard source[start] == "<" else { visible.append(source[start]); start = source.index(after: start); continue }
        if source[start...].hasPrefix("<!--"), let end = source.range(of: "-->", range: start..<source.endIndex)?.upperBound {
            visible += source[start..<end]; start = end; continue
        }
        var end = source.index(after: start), quote: Character?
        while end < source.endIndex {
            let character = source[end]
            if character == quote { quote = nil }
            else if quote == nil {
                if character == "\"" || character == "'" { quote = character }
                else if character == ">" { break }
            }
            end = source.index(after: end)
        }
        guard end < source.endIndex else { visible += source[start...]; break }
        let tag = source[source.index(after: start)..<end].trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        end = source.index(after: end)
        if tag == "pronounce" { depth += 1 }
        else if tag == "/pronounce" { depth = max(0, depth - 1) }
        else if let cue, let value = slideCue(String(source[start..<end])) { cue(visible.utf16.count, value) }
        else { visible += source[start..<end] }
        start = end
    }
    return visible
}

func markdown(_ source: String, size: CGFloat, color: NSColor, slideCue: ((Int, [String: Any]) -> Void)? = nil) -> NSAttributedString {
    let output = NSMutableAttributedString(string: "")
    let lines = source.components(separatedBy: "\n")
    var fence: (ticks: Int, indent: Int)?
    var pronunciationDepth = 0
    for (index, original) in lines.enumerated() {
        let indent = original.prefix(while: { $0 == " " }).count
        let trimmed = original.dropFirst(indent)
        if trimmed.hasPrefix("```") {
            let ticks = trimmed.prefix(while: { $0 == "`" }).count, rest = trimmed.dropFirst(ticks)
            if let open = fence {
                if ticks >= open.ticks, indent <= max(3, open.indent), rest.allSatisfy(\.isWhitespace) { fence = nil; continue }
            } else if !rest.contains("`"), indent <= 3 ||
                        lines[..<index].last(where: { !$0.allSatisfy(\.isWhitespace) })?.range(of: #"^ *(?:[-+*]|\d+[.)])\s+"#, options: .regularExpression) != nil {
                fence = (ticks, indent); continue
            }
        }
        let fenced = fence != nil
        var line = fence.map { String(original.dropFirst(min($0.indent, indent))) } ?? original
        var font = NSFont.systemFont(ofSize: size)
        let hashes = line.prefix(while: { $0 == "#" }).count
        if !fenced && hashes > 0 && hashes <= 6 && line.dropFirst(hashes).hasPrefix(" ") {
            line = String(line.dropFirst(hashes + 1))
            font = .systemFont(ofSize: max(size + 1, 24 - CGFloat(hashes) * 2), weight: .semibold)
        } else if !fenced && (line.hasPrefix("- ") || line.hasPrefix("* ") || line.hasPrefix("+ ")) {
            line = "•  " + line.dropFirst(2)
        } else if !fenced && line.hasPrefix("> ") {
            line = "│  " + line.dropFirst(2)
        }
        let paragraph = NSMutableParagraphStyle()
        paragraph.lineSpacing = 3
        paragraph.paragraphSpacing = 3
        if fenced {
            output.append(NSAttributedString(string: line, attributes: [.font: NSFont.monospacedSystemFont(ofSize: size - 1, weight: .regular), .foregroundColor: color, .paragraphStyle: paragraph]))
        } else {
            let parsed = (try? AttributedString(markdown: line, options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace))) ?? AttributedString(line)
            for run in parsed.runs {
                let text = String(parsed[run.range].characters)
                if run.inlinePresentationIntent?.contains(.inlineHTML) == true {
                    let visible = pronunciationHTML(text, depth: &pronunciationDepth, cue: slideCue.map { callback in { offset, cue in callback(output.length + offset, cue) } })
                    output.append(NSAttributedString(string: visible, attributes: [.font: font, .foregroundColor: color, .paragraphStyle: paragraph]))
                    continue
                }
                var runFont = font
                if let intent = run.inlinePresentationIntent {
                    if intent.contains(.stronglyEmphasized) { runFont = .systemFont(ofSize: font.pointSize, weight: .bold) }
                    if intent.contains(.emphasized) { runFont = NSFont(descriptor: runFont.fontDescriptor.withSymbolicTraits(.italic), size: runFont.pointSize) ?? runFont }
                    if intent.contains(.code) { runFont = .monospacedSystemFont(ofSize: size - 1, weight: .regular) }
                }
                var attributes: [NSAttributedString.Key: Any] = [.font: runFont, .foregroundColor: color, .paragraphStyle: paragraph]
                if pronunciationDepth > 0, run.inlinePresentationIntent?.contains(.code) != true { attributes[pronunciationAttribute] = true }
                if let rawLink = run.link, let link = markdownLinkURL(rawLink) {
                    attributes[.link] = link
                    attributes[.foregroundColor] = NSColor.linkColor
                    attributes[.underlineStyle] = NSUnderlineStyle.single.rawValue
                }
                output.append(NSAttributedString(string: text, attributes: attributes))
            }
        }
        if index < lines.count - 1 { output.append(NSAttributedString(string: "\n", attributes: [.font: font, .paragraphStyle: paragraph])) }
    }
    return output
}

class PlainTextField: NSTextField {
    override var allowsVibrancy: Bool { false }
}

func secondaryTextColor() -> NSColor { .secondaryLabelColor }

func label(_ text: String, width: CGFloat, size: CGFloat, color: NSColor) -> NSTextField {
    let field = PlainTextField(wrappingLabelWithString: "")
    field.font = .systemFont(ofSize: size)
    field.attributedStringValue = markdown(text, size: size, color: color)
    field.isSelectable = true
    field.allowsEditingTextAttributes = true
    field.maximumNumberOfLines = 0
    field.frame = NSRect(x: 0, y: 0, width: width, height: ceil(field.sizeThatFits(NSSize(width: width, height: 100000)).height))
    return field
}

extension NSWindow {
    // Floating panels can receive keyboard events while another app owns the menu bar.
    func handleTextShortcut(_ event: NSEvent) -> Bool {
        guard let text = firstResponder as? NSTextView else { return false }
        let flags = event.modifierFlags.intersection([.command, .shift, .control, .option])
        switch (flags, event.charactersIgnoringModifiers?.lowercased()) {
        case (.command, "a"): text.selectAll(nil)
        case (.command, "c") where text.delegate is NSSecureTextField, (.command, "x") where text.delegate is NSSecureTextField: return true
        case (.command, "c"): text.copy(nil)
        case (.command, "v") where text.isEditable: if !event.isARepeat { text.paste(nil) }
        case (.command, "x") where text.isEditable: text.cut(nil)
        case (.command, "z") where text.isEditable: text.undoManager?.undo()
        case ([.command, .shift], "z") where text.isEditable: text.undoManager?.redo()
        default: return false
        }
        return true
    }
}

final class Panel: NSPanel, NSWindowDelegate {
    var dismissWindow: (() -> Void)?
    override func performClose(_ sender: Any?) {
        if let dismissWindow { dismissWindow() } else { super.performClose(sender) }
    }
    override func cancelOperation(_ sender: Any?) { performClose(sender) }
    var dragAnchor: NSPoint?
    var placing = false
    var dragStarted = false
    func windowDidMove(_ notification: Notification) {
        if dragStarted && !placing { rememberDrag() }
    }
    var visibleArea: NSRect {
        if dragAnchor != nil { return screen!.visibleFrame }
        return NSScreen.main!.visibleFrame
    }
    func rememberDrag() {
        dragAnchor = NSPoint(x: frame.minX, y: frame.maxY)
    }
    func place(_ proposed: NSRect, display: Bool, animated: Bool = false) {
        var target = proposed
        if let anchor = dragAnchor {
            let area = visibleArea
            target.origin = NSPoint(
                x: min(max(anchor.x, area.minX), area.maxX - target.width),
                y: min(max(anchor.y - target.height, area.minY), area.maxY - target.height)
            )
        }
        placing = true
        if animated {
            animator().setFrame(target, display: display)
        } else { setFrame(target, display: display) }
        placing = false
    }
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }
    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        let flags = event.modifierFlags.intersection([.command, .shift, .control, .option])
        if flags == .command && event.charactersIgnoringModifiers?.lowercased() == "w" { performClose(nil); return true }
        if handleTextShortcut(event) { return true }
        return super.performKeyEquivalent(with: event)
    }
    override func sendEvent(_ event: NSEvent) {
        if event.type == .keyDown && event.isARepeat && [36, 76].contains(event.keyCode) { return }
        if event.type == .keyDown && event.modifierFlags.contains(.command) && performKeyEquivalent(with: event) { return }
        super.sendEvent(event)
    }
}

final class DragHeader: PlainTextField {
    var dragStart: (mouse: NSPoint, topLeft: NSPoint)?
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override var mouseDownCanMoveWindow: Bool { false }
    override init(frame: NSRect) {
        super.init(frame: frame)
        let pan = NSPanGestureRecognizer(target: self, action: #selector(drag(_:)))
        pan.delaysPrimaryMouseButtonEvents = true
        addGestureRecognizer(pan)
    }
    required init?(coder: NSCoder) { return nil }
    @objc func drag(_ gesture: NSPanGestureRecognizer) {
        if gesture.state == .began {
            let panel = window as! Panel
            let mouse = NSEvent.mouseLocation
            let translation = gesture.translation(in: nil)
            panel.dragStarted = true
            dragStart = (NSPoint(x: mouse.x - translation.x, y: mouse.y - translation.y), NSPoint(x: panel.frame.minX, y: panel.frame.maxY))
        }
        if let dragStart, let panel = window as? Panel, [.began, .changed, .ended].contains(gesture.state) {
            let mouse = NSEvent.mouseLocation
            panel.setFrameOrigin(NSPoint(
                x: dragStart.topLeft.x + mouse.x - dragStart.mouse.x,
                y: dragStart.topLeft.y + mouse.y - dragStart.mouse.y - panel.frame.height
            ))
        }
        if [.ended, .cancelled, .failed].contains(gesture.state) { dragStart = nil }
    }
    override func resetCursorRects() {
        addCursorRect(bounds, cursor: .openHand)
    }
}

enum ButtonStyle { case primary, secondary, quiet, link }

class ActionButton: NSButton {
    var invoke: () -> Void = {}
    let style: ButtonStyle
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    init(_ title: String, frame: NSRect, style: ButtonStyle, action: @escaping () -> Void) {
        self.style = style
        super.init(frame: frame)
        self.title = title
        invoke = action
        target = self
        self.action = #selector(activate)
        bezelStyle = .push
        controlSize = style == .quiet || style == .link ? .regular : .large
        font = .systemFont(ofSize: 13, weight: .medium)
        imageHugsTitle = true
        switch style {
        case .primary:
            bezelColor = .controlAccentColor
        case .secondary:
            break
        case .quiet:
            bezelStyle = .accessoryBarAction
            showsBorderOnlyWhileMouseInside = true
            contentTintColor = .secondaryLabelColor
        case .link:
            bezelStyle = .accessoryBarAction
            showsBorderOnlyWhileMouseInside = true
            contentTintColor = .linkColor
        }
        #if compiler(>=6.2)
        if #available(macOS 26.0, *) {
            if style == .primary || style == .secondary { bezelStyle = .glass }
            borderShape = style == .link ? .roundedRectangle : style == .quiet && title.isEmpty ? .circle : .capsule
            tintProminence = style == .primary ? .primary : .none
        }
        #endif
        if style == .primary || style == .secondary {
            let height = intrinsicContentSize.height
            self.frame = NSRect(x: frame.minX, y: frame.midY - height / 2, width: frame.width, height: height)
        }
    }
    required init?(coder: NSCoder) { return nil }
    override func resetCursorRects() {
        super.resetCursorRects()
        if style == .link { addCursorRect(bounds, cursor: .pointingHand) }
    }
    @objc func activate() { invoke() }
}

func launcherChain(_ launchers: [Launcher]) -> String {
    var names: [String] = []
    for launcher in launchers.reversed() {
        let name = URL(fileURLWithPath: launcher.executable).lastPathComponent
        let lower = name.lowercased()
        if ["node", "nodejs", "zsh", "bash", "sh", "dash", "fish", "login", "env", "ruby", "python", "python3", "launchd", "hey-boss"].contains(lower) || lower.hasPrefix("itermserver-") { continue }
        let display: String
        switch lower {
        case "iterm2", "iterm": display = "iTerm"
        case "codex": display = "Codex"
        case "claude": display = "Claude"
        default: display = name
        }
        if names.last != display { names.append(display) }
    }
    return names.joined(separator: " → ")
}

func launchDetails(_ row: Record) -> NSAttributedString {
    let output = NSMutableAttributedString(string: "")
    func entry(_ title: String, _ value: String) {
        output.append(NSAttributedString(string: title + "\n", attributes: [.font: NSFont.systemFont(ofSize: 11, weight: .semibold), .foregroundColor: NSColor.secondaryLabelColor]))
        let paragraph = NSMutableParagraphStyle()
        paragraph.lineSpacing = 3
        output.append(NSAttributedString(string: value + "\n\n", attributes: [.font: NSFont.systemFont(ofSize: 13), .foregroundColor: NSColor.labelColor, .paragraphStyle: paragraph]))
    }
    entry("Source", row.isLocalSource || row.sourceHost == nil ? row.sourceLabel : "Server · \(row.sourceLabel)")
    if let origin = row.origin {
        if let agent = origin.agent {
            entry("Agent ID", agent.id)
            entry("Model", agent.model ?? "Model not recorded")
            entry("Machine", agent.host)
        }
        let chain = launcherChain(origin.launchers)
        if !chain.isEmpty { entry("Launched from", chain) }
        entry("Directory", (origin.cwd as NSString).abbreviatingWithTildeInPath)
        if let git = origin.git {
            if URL(fileURLWithPath: git.root).standardizedFileURL != URL(fileURLWithPath: origin.cwd).standardizedFileURL {
                entry("Repository", (git.root as NSString).abbreviatingWithTildeInPath)
            }
            if let branch = git.branch { entry("Git branch", branch) }
            if let revision = git.revision { entry("Detached HEAD", revision) }
        }
    } else { entry("Launch metadata", "Not recorded for this earlier item.") }
    output.append(NSAttributedString(string: "Task ID\n" + row.taskID, attributes: [.font: NSFont.systemFont(ofSize: 11), .foregroundColor: NSColor.secondaryLabelColor]))
    return output
}

func infoView(_ row: Record) -> NSViewController {
    let controller = NSViewController()
    let scroll = NSScrollView(frame: NSRect(x: 0, y: 0, width: 440, height: 500))
    scroll.hasVerticalScroller = true
    scroll.autohidesScrollers = true
    scroll.drawsBackground = true
    scroll.backgroundColor = .textBackgroundColor
    let text = NSTextView(frame: scroll.contentView.bounds)
    text.drawsBackground = true
    text.backgroundColor = .textBackgroundColor
    text.isEditable = false
    text.isSelectable = true
    text.isVerticallyResizable = true
    text.autoresizingMask = [.width]
    text.textContainerInset = NSSize(width: 20, height: 20)
    text.textContainer!.widthTracksTextView = true
    text.textContainer!.containerSize = NSSize(width: text.frame.width - 40, height: .greatestFiniteMagnitude)
    text.textStorage!.setAttributedString(launchDetails(row))
    scroll.documentView = text
    text.layoutManager!.ensureLayout(for: text.textContainer!)
    scroll.setFrameSize(NSSize(width: 440, height: min(500, text.layoutManager!.usedRect(for: text.textContainer!).height + 40)))
    controller.view = scroll
    return controller
}

final class InfoButton: ActionButton {
    let row: Record
    let openURL: (URL) -> Void
    var popover: NSPopover?
    init(_ row: Record, frame: NSRect, openURL: @escaping (URL) -> Void = { NSWorkspace.shared.open($0) }) {
        self.row = row
        self.openURL = openURL
        super.init("", frame: frame, style: .quiet, action: {})
        image = NSImage(systemSymbolName: "ellipsis", accessibilityDescription: "Notification actions")
        toolTip = row.origin?.agent.map { "\($0.id) · \($0.model ?? "Model not recorded")" } ?? "Notification actions"
        setAccessibilityLabel("Notification actions")
        let menu = NSMenu()
        menu.autoenablesItems = false
        if let agent = row.origin?.agent {
            for title in [agent.id, agent.model ?? "Model not recorded"] {
                let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
                item.isEnabled = false
                menu.addItem(item)
            }
            menu.addItem(.separator())
        }
        for (index, title) in ["Mute agent", "Open agent", "Sender trace…"].enumerated() {
            let item = NSMenuItem(title: title, action: #selector(selectAction(_:)), keyEquivalent: "")
            item.tag = index; item.target = self
            menu.addItem(item)
        }
        menu.addItem(.separator())
        menu.addItem(withTitle: "Copy Text", action: #selector(copyText(_:)), keyEquivalent: "").target = self
        self.menu = menu
        invoke = { [weak self] in
            guard let self, let menu = self.menu else { return }
            menu.popUp(positioning: nil, at: NSPoint(x: 0, y: self.bounds.minY), in: self)
        }
    }
    required init?(coder: NSCoder) { return nil }
    @objc func copyText(_ sender: Any?) {
        let parts = ([row.heading, row.question, row.description] + row.options).filter { !$0.isEmpty }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(parts.joined(separator: "\n\n"), forType: .string)
    }
    @objc func selectAction(_ item: NSMenuItem) {
        if item.tag == 2 { showInfo(); return }
        openURL(item.tag == 0 ? notificationSenderURL(row) : (row.origin?.agent?.webURL() ?? notificationSenderURL(row)))
    }
    func showInfo() {
        let popover = NSPopover()
        popover.behavior = .transient
        popover.contentViewController = infoView(row)
        self.popover = popover
        popover.show(relativeTo: bounds, of: self, preferredEdge: .minY)
    }
}

// Draw above the glass but below content so severity survives vibrancy.
final class SeverityWash: NSView {
    var severity: Severity = .neutral { didSet { needsDisplay = true } }
    var rounded = true { didSet { needsDisplay = true } }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
    override var allowsVibrancy: Bool { false }
    override func viewDidChangeEffectiveAppearance() { super.viewDidChangeEffectiveAppearance(); needsDisplay = true }
    override func draw(_ dirtyRect: NSRect) {
        guard severity != .neutral else { return }
        let dark = effectiveAppearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
        let radius: CGFloat = rounded ? 14 : 5
        let shape = NSBezierPath(roundedRect: bounds, xRadius: radius, yRadius: radius)
        severity.color.withAlphaComponent(dark ? 0.20 : 0.12).setFill()
        shape.fill()
        NSGraphicsContext.saveGraphicsState()
        shape.addClip()
        severity.color.withAlphaComponent(0.85).setFill()
        NSRect(x: 0, y: 0, width: 3, height: bounds.height).fill()
        NSGraphicsContext.restoreGraphicsState()
        severity.color.withAlphaComponent(dark ? 0.45 : 0.30).setStroke()
        let border = NSBezierPath(roundedRect: bounds.insetBy(dx: 0.5, dy: 0.5), xRadius: radius, yRadius: radius)
        border.lineWidth = 1
        border.stroke()
    }
}

// Keep the same content ownership on older SDKs and macOS versions.
protocol BackdropContent: AnyObject { var contentView: NSView? { get set } }
#if compiler(>=6.2)
@available(macOS 26.0, *)
extension NSGlassEffectView: BackdropContent {}
@available(macOS 26.0, *)
extension NSGlassEffectContainerView: BackdropContent {}
#endif
final class VibrantBackdrop: NSVisualEffectView, BackdropContent {
    var contentView: NSView? {
        didSet {
            oldValue?.removeFromSuperview()
            if let contentView {
                contentView.frame = bounds
                contentView.autoresizingMask = [.width, .height]
                addSubview(contentView)
            }
        }
    }
}
final class PlainBackdropContainer: NSView, BackdropContent {
    var contentView: NSView? {
        didSet {
            oldValue?.removeFromSuperview()
            if let contentView {
                contentView.frame = bounds
                contentView.autoresizingMask = [.width, .height]
                addSubview(contentView)
            }
        }
    }
}
func nativeBackdrop() -> NSView & BackdropContent {
    #if compiler(>=6.2)
    if #available(macOS 26.0, *) {
        let view = NSGlassEffectView(); view.cornerRadius = 14; view.style = .regular
        return view
    }
    #endif
    let view = VibrantBackdrop()
    view.material = .popover; view.blendingMode = .behindWindow; view.state = .active
    return view
}
func nativeBackdropContainer() -> NSView & BackdropContent {
    #if compiler(>=6.2)
    if #available(macOS 26.0, *) {
        let view = NSGlassEffectContainerView(); view.spacing = 0
        return view
    }
    #endif
    return PlainBackdropContainer()
}

final class Surface: NSView {
    let content = NSView()
    let glass = nativeBackdrop()
    let severityWash = SeverityWash()
    var severity: Severity {
        get { severityWash.severity }
        set { severityWash.severity = newValue }
    }
    var drawsSurface = true {
        didSet {
            if drawsSurface == oldValue { return }
            layer!.backgroundColor = (drawsSurface ? NSColor.black.withAlphaComponent(0.01) : .clear).cgColor
            if drawsSurface {
                content.removeFromSuperview()
                glass.contentView = content
                addSubview(glass)
            } else {
                glass.contentView = nil
                glass.removeFromSuperview()
                addSubview(content)
            }
            content.frame = bounds
            severityWash.rounded = drawsSurface
        }
    }
    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layer!.cornerRadius = 14
        layer!.cornerCurve = .continuous
        layer!.masksToBounds = true
        layer!.backgroundColor = NSColor.black.withAlphaComponent(0.01).cgColor
        glass.frame = bounds
        glass.autoresizingMask = [.width, .height]
        glass.wantsLayer = true
        glass.layer!.cornerRadius = 14
        glass.layer!.cornerCurve = .continuous
        glass.layer!.masksToBounds = true
        content.frame = bounds
        content.autoresizingMask = [.width, .height]
        severityWash.frame = content.bounds
        severityWash.autoresizingMask = [.width, .height]
        content.addSubview(severityWash)
        glass.contentView = content
        addSubview(glass)
    }
    required init?(coder: NSCoder) { return nil }
    override func resizeSubviews(withOldSize oldSize: NSSize) {
        super.resizeSubviews(withOldSize: oldSize)
        glass.frame = bounds
        content.frame = bounds
    }
}

func effect(_ frame: NSRect) -> Surface { Surface(frame: frame) }

func panel(_ title: String) -> Panel {
    let panel = Panel(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
    panel.title = title
    panel.delegate = panel
    panel.level = .statusBar
    panel.isFloatingPanel = true
    panel.becomesKeyOnlyIfNeeded = true
    panel.hidesOnDeactivate = false
    panel.isOpaque = false
    panel.backgroundColor = .clear
    panel.hasShadow = true
    panel.isReleasedWhenClosed = false
    panel.animationBehavior = .none
    panel.collectionBehavior = [.canJoinAllSpaces, .stationary, .fullScreenAuxiliary]
    return panel
}

/// One click-through glass panel for short-lived local status changes.
final class StatusToast {
    let window = panel("Status")
    let heading = NSTextField(labelWithString: "")
    let label = NSTextField(labelWithString: "")
    private let icon = NSImageView()
    private var expiry: Timer?
    private weak var sourceControl: NSButton?

    init() {
        let surface = nativeBackdrop()
        surface.wantsLayer = true
        surface.layer?.cornerRadius = 26
        surface.layer?.masksToBounds = true
        #if compiler(>=6.2)
        if #available(macOS 26, *), let glass = surface as? NSGlassEffectView { glass.cornerRadius = 26 }
        #endif
        let body = NSView()
        surface.contentView = body
        for field in [heading, label] {
            field.alignment = .center; field.lineBreakMode = .byTruncatingTail
            field.maximumNumberOfLines = 1
            body.addSubview(field)
        }
        heading.font = .systemFont(ofSize: 13, weight: .semibold)
        label.font = .systemFont(ofSize: 12); label.textColor = .secondaryLabelColor
        icon.contentTintColor = .systemTeal
        icon.symbolConfiguration = .init(pointSize: 22, weight: .semibold)
        body.addSubview(icon)
        window.ignoresMouseEvents = true
        window.contentView = surface
    }

    func show(_ title: String, _ message: String, symbol: String?, below button: NSStatusBarButton?, control: NSButton? = nil) {
        let anchor = button.flatMap { b in b.window?.convertToScreen(b.convert(b.bounds, to: nil)) }
        guard let area = (button?.window?.screen ?? NSScreen.main)?.visibleFrame else { return }
        expiry?.invalidate()
        sourceControl?.highlight(false)
        sourceControl = control
        control?.highlight(true)
        button?.highlight(true)
        heading.stringValue = title; label.stringValue = message
        icon.image = symbol.flatMap { NSImage(systemSymbolName: $0, accessibilityDescription: nil) }
            ?? NSImage(systemSymbolName: "bubble.left.and.bubble.right.fill", accessibilityDescription: nil)
        let width = min(max(220, max(heading.intrinsicContentSize.width, label.intrinsicContentSize.width) + 96), min(360, area.width - 16))
        let center = anchor?.midX ?? area.maxX
        let top = min(anchor?.minY ?? area.maxY, area.maxY) - 5
        let frame = NSRect(x: min(max(area.minX + 8, (center - width / 2).rounded()), area.maxX - width - 8),
                           y: top - 52, width: width, height: 52)
        icon.frame = NSRect(x: 15, y: 12, width: 28, height: 28)
        heading.frame = NSRect(x: 48, y: 26, width: width - 96, height: 17)
        label.frame = NSRect(x: 48, y: 10, width: width - 96, height: 16)
        let animate = !window.isVisible && !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        window.setFrame(animate ? frame.offsetBy(dx: 0, dy: 6) : frame, display: false)
        window.alphaValue = animate ? 0 : 1
        window.orderFrontRegardless()
        if animate {
            NSAnimationContext.runAnimationGroup { context in
                context.duration = 0.16
                window.animator().alphaValue = 1
                window.animator().setFrame(frame, display: true)
            }
        }
        let timer = Timer(timeInterval: 2, repeats: false) { [weak self, weak button] _ in
            self?.window.orderOut(nil)
            button?.highlight(false)
            self?.sourceControl?.highlight(false)
        }
        expiry = timer; RunLoop.main.add(timer, forMode: .common)
    }
}

// Native block model adapted from poe-code's toolcraft-design Markdown renderer.
// Keep one text storage for the document so selection crosses every block.
struct NativeMarkdownNode: Decodable {
    let type: String
    let lineStart: Int
    let lineEnd: Int
    var children: [NativeMarkdownNode]?
    var value: String?
    var url: String?
    var depth: Int?
    var start: Int?
    var checked: Bool?
    var lang: String?
    var align: [String]?
    var tokens: [NativeMarkdownToken]?
    var web: ArtifactHTMLDocument?
}
struct ArtifactHTMLDocument: Decodable {
    let document: String
    let frame: String
    let policy: String
}
struct NativeMarkdownToken: Decodable { let kind: String; let value: String }
extension NSAttributedString.Key {
    static let nativeHeading = NSAttributedString.Key("hey-boss.heading")
    static let sourceStart = NSAttributedString.Key("HeyBossSourceStart")
    static let sourceEnd = NSAttributedString.Key("HeyBossSourceEnd")
    static let nativeCode = NSAttributedString.Key("HeyBossCode")
    static let nativeTableRow = NSAttributedString.Key("HeyBossTableRow")
    static let nativeTableCell = NSAttributedString.Key("HeyBossTableCell")
    static let nativeImageURL = NSAttributedString.Key("HeyBossImageURL")
    static let nativeImageAlt = NSAttributedString.Key("HeyBossImageAlt")
    static let nativeAnchor = NSAttributedString.Key("HeyBossAnchor")
    static let nativeTaskLine = NSAttributedString.Key("HeyBossTaskLine")
    static let reviewComment = NSAttributedString.Key("HeyBossReviewComment")
}
final class NativeMarkdownRenderer {
    let output = NSMutableAttributedString(string: "")
    var tableID = 0
    var localImages = false
    static let cache = NSCache<NSString, NSData>()
    static let queue: OperationQueue = {
        let queue = OperationQueue(); queue.name = "hey-boss.markdown"; queue.maxConcurrentOperationCount = 2
        queue.qualityOfService = .userInitiated
        cache.totalCostLimit = 24 * 1024 * 1024
        return queue
    }()
    static func render(_ root: NativeMarkdownNode, localImages: Bool = false) -> NSAttributedString {
        let renderer = NativeMarkdownRenderer()
        renderer.localImages = localImages
        let paragraph = NSMutableParagraphStyle(); paragraph.lineSpacing = 6; paragraph.paragraphSpacing = 14
        renderer.node(root, [.font:NSFont.systemFont(ofSize:16), .foregroundColor:NSColor.textColor, .paragraphStyle:paragraph])
        return renderer.output
    }
    func append(_ text: String, _ attributes: [NSAttributedString.Key:Any], _ source: NativeMarkdownNode) {
        var attributes = attributes
        attributes[.sourceStart] = source.lineStart; attributes[.sourceEnd] = source.lineEnd
        output.append(NSAttributedString(string:text,attributes:attributes))
    }
    func newline(_ attributes: [NSAttributedString.Key:Any], _ source: NativeMarkdownNode) {
        if output.length > 0 && output.mutableString.character(at:output.length - 1) != 10 { append("\n",attributes,source) }
    }
    func children(_ node: NativeMarkdownNode, _ attributes: [NSAttributedString.Key:Any]) {
        for child in node.children ?? [] { self.node(child,attributes) }
    }
    func node(_ node: NativeMarkdownNode, _ inherited: [NSAttributedString.Key:Any]) {
        var attributes = inherited
        let paragraph = (inherited[.paragraphStyle] as? NSParagraphStyle)?.mutableCopy() as? NSMutableParagraphStyle ?? NSMutableParagraphStyle()
        attributes[.paragraphStyle] = paragraph
        switch node.type {
        case "frontmatter": return
        case "root", "container": children(node,attributes)
        case "heading":
            newline(attributes,node)
            let sizes: [CGFloat] = [32,24,20,18,16,16]
            attributes[.font] = NSFont.systemFont(ofSize:sizes[min(5,max(0,(node.depth ?? 1)-1))],weight:.semibold)
            attributes[.nativeHeading] = true
            paragraph.paragraphSpacingBefore = output.length == 0 ? 0 : 28; paragraph.paragraphSpacing = 12
            children(node,attributes); newline(attributes,node)
        case "paragraph": children(node,attributes); newline(attributes,node)
        case "strong", "emphasis":
            let font = attributes[.font] as? NSFont ?? .systemFont(ofSize:15)
            let trait: NSFontDescriptor.SymbolicTraits = node.type == "strong" ? .bold : .italic
            attributes[.font] = NSFont(descriptor:font.fontDescriptor.withSymbolicTraits(font.fontDescriptor.symbolicTraits.union(trait)),size:font.pointSize) ?? font
            children(node,attributes)
        case "strikethrough": attributes[.strikethroughStyle] = NSUnderlineStyle.single.rawValue; children(node,attributes)
        case "inlineCode":
            attributes[.font] = NSFont.monospacedSystemFont(ofSize:13,weight:.regular)
            attributes[.backgroundColor] = NSColor.quaternaryLabelColor
            append(node.value ?? "",attributes,node)
        case "link":
            if let raw = node.url, let url = URL(string:raw) {
                if raw.hasPrefix("#") { attributes[.link] = url }
                else if let destination = markdownLinkURL(url) { attributes[.link] = destination }
            }
            if attributes[.link] != nil { attributes[.foregroundColor] = NSColor.linkColor; attributes[.underlineStyle] = NSUnderlineStyle.single.rawValue }
            children(node,attributes)
        case "list":
            let depth = Int(paragraph.headIndent / 24)
            for (index,item) in (node.children ?? []).enumerated() {
                newline(attributes,item)
                let listParagraph = paragraph.mutableCopy() as! NSMutableParagraphStyle
                listParagraph.firstLineHeadIndent = CGFloat(depth) * 24
                listParagraph.headIndent = CGFloat(depth + 1) * 24
                listParagraph.tabStops = [NSTextTab(textAlignment:.left,location:listParagraph.headIndent)]
                listParagraph.paragraphSpacing = 5
                var itemAttributes = attributes; itemAttributes[.paragraphStyle] = listParagraph
                func task(_ node: NativeMarkdownNode) -> Bool? {
                    if node.type == "task" { return node.checked }
                    if node.type == "list" { return nil }
                    for child in node.children ?? [] { if let checked = task(child) { return checked } }
                    return nil
                }
                let checked = task(item)
                let marker = checked.map { $0 ? "☑" : "☐" } ?? node.start.map { "\($0 + index)." } ?? "•"
                var markerAttributes = itemAttributes
                if checked != nil { markerAttributes[.nativeTaskLine] = item.lineStart }
                append(marker,markerAttributes,item); append("\t",itemAttributes,item)
                children(item,itemAttributes); newline(itemAttributes,item)
            }
        case "listItem": children(node,attributes)
        case "task": break
        case "blockquote", "alert":
            newline(attributes,node)
            paragraph.headIndent += 16; paragraph.firstLineHeadIndent = paragraph.headIndent
            attributes[.foregroundColor] = NSColor.secondaryLabelColor
            let block = NSTextBlock(); block.setWidth(3,type:.absoluteValueType,for:.border,edge:.minX)
            block.setValue(100,type:.percentageValueType,for:.width)
            block.setBorderColor(node.type == "alert" ? .systemOrange : .separatorColor,for:.minX)
            block.setWidth(12,type:.absoluteValueType,for:.padding)
            paragraph.textBlocks += [block]
            if node.type == "alert" {
                var heading = attributes; heading[.font] = NSFont.systemFont(ofSize:15,weight:.semibold)
                append((node.value ?? "Note") + "\n",heading,node)
            }
            children(node,attributes); newline(attributes,node)
        case "code":
            newline(attributes,node)
            attributes[.font] = NSFont.monospacedSystemFont(ofSize:13,weight:.regular)
            attributes[.nativeCode] = true
            paragraph.lineSpacing = 3; paragraph.paragraphSpacing = 0; paragraph.lineBreakMode = .byCharWrapping
            let block = NSTextBlock(); block.backgroundColor = .controlBackgroundColor
            block.setValue(100,type:.percentageValueType,for:.width)
            block.setWidth(12,type:.absoluteValueType,for:.padding)
            paragraph.textBlocks += [block]
            var line = node.lineStart
            let tokens = node.tokens ?? [NativeMarkdownToken(kind:"plain",value:node.value ?? "")]
            for token in tokens {
                var styled = attributes
                switch token.kind {
                case "keyword": styled[.foregroundColor] = NSColor.systemPurple
                case "string": styled[.foregroundColor] = NSColor.systemRed
                case "number", "constant": styled[.foregroundColor] = NSColor.systemBlue
                case "type", "key": styled[.foregroundColor] = NSColor.systemIndigo
                case "comment": styled[.foregroundColor] = NSColor.secondaryLabelColor
                case "insert": styled[.foregroundColor] = NSColor.systemGreen
                case "delete": styled[.foregroundColor] = NSColor.systemRed
                default: break
                }
                let parts = token.value.components(separatedBy:"\n")
                for (index,part) in parts.enumerated() {
                    let value = part + (index < parts.count - 1 ? "\n" : "")
                    if !value.isEmpty {
                        styled[.sourceStart] = line; styled[.sourceEnd] = line
                        output.append(NSAttributedString(string:value,attributes:styled))
                    }
                    if index < parts.count - 1 { line += 1 }
                }
            }
            newline(attributes,node)
            append("\n",inherited,node)
        case "table":
            newline(attributes,node); tableID += 1
            let rows = node.children ?? []
            let table = NSTextTable(); table.numberOfColumns = max(1, node.align?.count ?? rows.map { $0.children?.count ?? 0 }.max() ?? 1)
            func length(_ node: NativeMarkdownNode) -> Int { (node.value?.utf16.count ?? 0) + (node.children ?? []).reduce(0) { $0 + length($1) } }
            let weights = (0..<table.numberOfColumns).map { column -> Double in
                let counts = rows.compactMap { row -> Int? in
                    guard let cells = row.children, cells.indices.contains(column) else { return nil }; return length(cells[column])
                }
                return Double(min(512, max(16, counts.reduce(0, +) / max(1, counts.count))))
            }
            let total = weights.reduce(0, +)
            table.layoutAlgorithm = .fixedLayoutAlgorithm; table.collapsesBorders = true
            table.setValue(100,type:.percentageValueType,for:.width)
            for (rowIndex,row) in rows.enumerated() {
                for (column,cell) in (row.children ?? []).enumerated() {
                    let block = NSTextTableBlock(table:table,startingRow:rowIndex,rowSpan:1,startingColumn:column,columnSpan:1)
                    let share = 0.35 / Double(table.numberOfColumns) + 0.65 * weights[min(column, weights.count - 1)] / total
                    block.setValue(100 * share,type:.percentageValueType,for:.width)
                    block.setWidth(10,type:.absoluteValueType,for:.padding); block.setWidth(0.5,type:.absoluteValueType,for:.border)
                    block.verticalAlignment = .topAlignment
                    block.setBorderColor(.separatorColor)
                    if row.checked == true { block.backgroundColor = .controlBackgroundColor }
                    let cellParagraph = paragraph.mutableCopy() as! NSMutableParagraphStyle
                    cellParagraph.paragraphSpacing = 0; cellParagraph.textBlocks = [block]
                    let alignment = (node.align ?? []).indices.contains(column) ? node.align![column] : "left"
                    cellParagraph.alignment = alignment == "right" ? .right : alignment == "center" ? .center : .left
                    var cellAttributes = attributes
                    cellAttributes[.paragraphStyle] = cellParagraph
                    cellAttributes[.nativeTableRow] = "\(tableID):\(rowIndex)"; cellAttributes[.nativeTableCell] = column
                    if row.checked == true { cellAttributes[.font] = NSFont.systemFont(ofSize:14,weight:.semibold) }
                    else { cellAttributes[.font] = NSFont.systemFont(ofSize:14) }
                    children(cell,cellAttributes); append("\n",cellAttributes,cell)
                }
            }
            append("\n",inherited,node)
        case "footnoteReference":
            attributes[.superscript] = 1; attributes[.font] = NSFont.systemFont(ofSize:11)
            attributes[.link] = URL(string:"#footnote-" + (node.value ?? ""))
            append("[" + (node.value ?? "") + "]",attributes,node)
        case "footnoteDefinition":
            newline(attributes,node); attributes[.nativeAnchor] = "footnote-" + (node.value ?? "")
            attributes[.font] = NSFont.systemFont(ofSize:13); attributes[.foregroundColor] = NSColor.secondaryLabelColor
            append("[" + (node.value ?? "") + "] ",attributes,node); children(node,attributes); newline(attributes,node)
        case "image":
            let alt = (node.children ?? []).compactMap(\.value).joined()
            if let raw = node.url, let url = URL(string:raw), ["https","http"].contains(url.scheme ?? "") || (localImages && ["file", ""].contains(url.scheme ?? "")) {
                let attachment = NSTextAttachment(); attachment.image = NSImage(systemSymbolName:"photo",accessibilityDescription:alt)
                attachment.bounds = NSRect(x:0,y:0,width:32,height:32)
                var imageAttributes = attributes; imageAttributes[.attachment] = attachment
                imageAttributes[.nativeImageURL] = url; imageAttributes[.nativeImageAlt] = alt
                append("\u{fffc}",imageAttributes,node)
            }
            else if !alt.isEmpty { append(alt,attributes,node) }
        case "thematicBreak":
            newline(attributes,node); attributes[.foregroundColor] = NSColor.separatorColor
            append("────────────────────────\n",attributes,node)
        default: append(node.value ?? "",attributes,node)
        }
    }
}

final class DocumentLoadingView: NSView {
    let spinner = NSProgressIndicator()
    override var isOpaque: Bool { true }
    override init(frame: NSRect) {
        super.init(frame:frame)
        autoresizingMask = [.width,.height]
        spinner.style = .spinning; spinner.controlSize = .small; spinner.isIndeterminate = true
        let title = NSTextField(labelWithString:"Opening document…")
        title.font = .systemFont(ofSize:14); title.textColor = .secondaryLabelColor
        let stack = NSStackView(views:[spinner,title]); stack.orientation = .horizontal; stack.spacing = 10
        stack.translatesAutoresizingMaskIntoConstraints = false; addSubview(stack)
        NSLayoutConstraint.activate([stack.centerXAnchor.constraint(equalTo:centerXAnchor),stack.centerYAnchor.constraint(equalTo:centerYAnchor)])
        spinner.startAnimation(nil)
    }
    required init?(coder:NSCoder) { nil }
    override func draw(_ dirtyRect:NSRect) { NSColor.textBackgroundColor.setFill(); bounds.fill() }
}

final class DocumentText: NSTextView {
    var onComment: (String) -> Void = { _ in }
    var copyPasteboard = NSPasteboard.general
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override func mouseDown(with event: NSEvent) {
        super.mouseDown(with:event)
        guard selectedRange().length == 0, event.clickCount == 1, let storage = textStorage else { return }
        let index = characterIndexForInsertion(at:convert(event.locationInWindow,from:nil))
        if index < storage.length, let id = storage.attribute(.reviewComment,at:index,effectiveRange:nil) as? String { onComment(id) }
    }
    override func copy(_ sender: Any?) {
        guard let storage = textStorage else { return }
        let range = selectedRange()
        guard range.length > 0, NSMaxRange(range) <= storage.length else { return }
        let selected = storage.attributedSubstring(from:range)
        let plain = NSMutableString(string:selected.string)
        // Native table cells are paragraphs; use TSV on the plain-text clipboard.
        for index in (0..<selected.length).reversed() where plain.character(at:index) == 10 && index + 1 < selected.length {
            if let row = selected.attribute(.nativeTableRow,at:index,effectiveRange:nil) as? String,
               row == selected.attribute(.nativeTableRow,at:index+1,effectiveRange:nil) as? String,
               selected.attribute(.nativeTableCell,at:index,effectiveRange:nil) as? Int != selected.attribute(.nativeTableCell,at:index+1,effectiveRange:nil) as? Int {
                plain.replaceCharacters(in:NSRange(location:index,length:1),with:"\t")
            }
        }
        selected.enumerateAttribute(.nativeImageAlt,in:NSRange(location:0,length:selected.length),options:.reverse) { value, range, _ in
            if let alt = value as? String { plain.replaceCharacters(in:range,with:alt) }
        }
        copyPasteboard.clearContents()
        copyPasteboard.setString(plain as String,forType:.string)
        if let rtf = try? selected.data(from:NSRange(location:0,length:selected.length),documentAttributes:[.documentType:NSAttributedString.DocumentType.rtf]) { copyPasteboard.setData(rtf,forType:.rtf) }
        if selected.containsAttachments, let rtfd = try? selected.data(from:NSRange(location:0,length:selected.length),documentAttributes:[.documentType:NSAttributedString.DocumentType.rtfd]) { copyPasteboard.setData(rtfd,forType:.rtfd) }
    }
}

final class ReviewSidebar: NSView {
    let heading = NSTextField(labelWithString: "Comments")
    let list = NSScrollView()
    let entries = NSView()
    let composer = NSTextView()
    let composerScroll = NSScrollView()
    let feedback = NSTextField(labelWithString: "Select text to attach a comment, or comment on the document.")
    let add: ActionButton
    let finish: ActionButton
    var comments: [DocumentComment] = []
    var completed = false
    var openComment: (String) -> Void = { _ in }
    var summaryButtons: [ActionButton] = []
    init(addComment: @escaping () -> Void, finishReview: @escaping () -> Void) {
        add = ActionButton("Add comment", frame: .zero, style: .secondary, action: addComment)
        finish = ActionButton("Finish review", frame: .zero, style: .primary, action: finishReview)
        super.init(frame: .zero)
        heading.font = .systemFont(ofSize: 14, weight: .semibold)
        feedback.font = .systemFont(ofSize: 11)
        feedback.textColor = .secondaryLabelColor
        feedback.lineBreakMode = .byTruncatingTail
        feedback.toolTip = feedback.stringValue
        composer.font = .systemFont(ofSize: 13)
        composer.isRichText = false
        composer.isAutomaticQuoteSubstitutionEnabled = false
        composer.textContainerInset = NSSize(width: 8, height: 8)
        composer.setAccessibilityLabel("Write a document comment")
        composerScroll.documentView = composer
        composerScroll.hasVerticalScroller = true
        composerScroll.borderType = .bezelBorder
        composerScroll.autohidesScrollers = true
        list.documentView = entries
        list.drawsBackground = false
        list.hasVerticalScroller = true
        list.autohidesScrollers = true
        for view in [heading, list] { addSubview(view) }
        add.isHidden = true
        finish.isHidden = true
        add.controlSize = .regular
        finish.controlSize = .regular
    }
    required init?(coder: NSCoder) { nil }
    override func resizeSubviews(withOldSize oldSize: NSSize) {
        super.resizeSubviews(withOldSize: oldSize)
        arrange()
    }
    func arrange() {
        let width = bounds.width
        heading.frame = NSRect(x: 18, y: bounds.height - 42, width: width - 36, height: 22)
        list.frame = NSRect(x: 0, y: 12, width: width, height: max(0, bounds.height - 66))
        heading.stringValue = comments.isEmpty ? "Comments" : "Comments · \(comments.count)"
        entries.subviews.forEach { $0.removeFromSuperview() }
        summaryButtons = []
        let textWidth = width - 36
        var rows: [(NSView, CGFloat)] = []
        for comment in comments {
            let container = NSView()
            let displayText = String(comment.text.prefix(240))
            let text = NSTextField(wrappingLabelWithString: displayText)
            text.font = .systemFont(ofSize: 13)
            text.isSelectable = true
            text.maximumNumberOfLines = 3
            text.lineBreakMode = .byTruncatingTail
            text.toolTip = comment.text
            let measured = ceil(text.sizeThatFits(NSSize(width: textWidth, height: .greatestFiniteMagnitude)).height)
            let textHeight = min(54, measured)
            var height = textHeight + 34
            if let quote = comment.quote {
                let quoteLabel = NSTextField(wrappingLabelWithString: comment.selection.map { "Lines \($0.line_start)–\($0.line_end) · " } .map { $0 + quote } ?? quote)
                quoteLabel.font = .systemFont(ofSize: 11)
                quoteLabel.textColor = .secondaryLabelColor
                quoteLabel.maximumNumberOfLines = 3
                quoteLabel.lineBreakMode = .byTruncatingTail
                quoteLabel.toolTip = quote
                let quoteHeight = min(45, ceil(quoteLabel.sizeThatFits(NSSize(width: textWidth - 10, height: .greatestFiniteMagnitude)).height))
                quoteLabel.frame = NSRect(x: 10, y: textHeight + 26, width: textWidth - 10, height: quoteHeight)
                let accent = NSBox(frame: NSRect(x: 0, y: textHeight + 26, width: 2, height: quoteHeight))
                accent.boxType = .custom; accent.fillColor = .separatorColor; accent.borderWidth = 0
                container.addSubview(accent); container.addSubview(quoteLabel)
                height += quoteHeight + 8
            }
            text.frame = NSRect(x: 0, y: 20, width: textWidth, height: textHeight)
            container.addSubview(text)
            let divider = NSBox(frame: NSRect(x: 0, y: 2, width: textWidth, height: 1))
            divider.boxType = .separator; container.addSubview(divider)
            let open = ActionButton("Open comment", frame: NSRect(x: 0, y: 8, width: 120, height: 22), style: .link) { [weak self] in self?.openComment(comment.id) }
            open.font = .systemFont(ofSize: 11)
            for child in container.subviews {
                if let box = child as? NSBox, box.boxType == .separator { continue }
                child.frame.origin.y += 22
            }
            height += 22; container.addSubview(open); summaryButtons.append(open)
            rows.append((container, height))
        }
        if comments.isEmpty {
            let empty = NSTextField(wrappingLabelWithString: "No comments yet.\nSelect text to start a comment. Saved notes will appear here.")
            empty.font = .systemFont(ofSize: 12)
            empty.textColor = .secondaryLabelColor
            empty.frame = NSRect(x: 0, y: 0, width: textWidth, height: 58)
            rows.append((empty, 66))
        }
        let total = rows.reduce(CGFloat(8)) { $0 + $1.1 }
        entries.frame = NSRect(x: 0, y: 0, width: width, height: max(list.contentSize.height, total))
        var top = entries.frame.height - 8
        for (view, height) in rows { top -= height; view.frame = NSRect(x: 18, y: top, width: textWidth, height: height); entries.addSubview(view) }
        list.contentView.scroll(to: NSPoint(x: 0, y: max(0, entries.frame.height - list.contentSize.height)))
        add.isEnabled = !completed
        finish.isEnabled = !completed
        composer.isEditable = !completed
        if completed { feedback.stringValue = "Comments saved." }
    }
}

final class OpaqueCommentSurface: NSView {
    override var isOpaque: Bool { true }
    override var allowsVibrancy: Bool { false }
    override func draw(_ dirtyRect: NSRect) { NSColor.windowBackgroundColor.setFill(); dirtyRect.fill() }
}
final class SelectionCommentButton: ActionButton {
    override var allowsVibrancy: Bool { false }
    override func draw(_ dirtyRect: NSRect) {
        NSColor.controlBackgroundColor.setFill()
        NSBezierPath(roundedRect: bounds.insetBy(dx: 0.5, dy: 0.5), xRadius: 8, yRadius: 8).fill()
        NSColor.separatorColor.setStroke()
        NSBezierPath(roundedRect: bounds.insetBy(dx: 0.5, dy: 0.5), xRadius: 8, yRadius: 8).stroke()
        super.draw(dirtyRect)
    }
}

final class FloatingCommentEditor: NSPanel, NSWindowDelegate {
    let quote = NSTextField(wrappingLabelWithString: "")
    let scroll: NSScrollView
    let status: NSTextField
    let sendButton: ActionButton
    var requestClose: () -> Void = {}
    var sendComment: () -> Void = {}
    init(scroll: NSScrollView, status: NSTextField) {
        self.scroll = scroll; self.status = status
        sendButton = ActionButton("Send", frame: NSRect(x: 242, y: 10, width: 76, height: 28), style: .primary, action: {})
        super.init(contentRect: NSRect(x: 0, y: 0, width: 336, height: 270), styleMask: [.titled, .closable], backing: .buffered, defer: false)
        title = "Comment"; level = .floating; hidesOnDeactivate = false
        isOpaque = true; backgroundColor = .windowBackgroundColor
        contentView = OpaqueCommentSurface(frame: NSRect(x: 0, y: 0, width: 336, height: 270))
        hasShadow = false
        isReleasedWhenClosed = false; delegate = self
        quote.font = .systemFont(ofSize: 12); quote.textColor = .secondaryLabelColor
        quote.maximumNumberOfLines = 3; quote.lineBreakMode = .byTruncatingTail
        quote.frame = NSRect(x: 18, y: 204, width: 300, height: 48)
        scroll.frame = NSRect(x: 18, y: 42, width: 300, height: 150)
        status.frame = NSRect(x: 18, y: 14, width: 212, height: 18)
        sendButton.controlSize = .regular
        sendButton.frame = NSRect(x: 242, y: 10, width: 76, height: 28)
        sendButton.toolTip = "Send comment (⌘Enter)"
        sendButton.invoke = { [weak self] in self?.sendComment() }
        for view in [quote, scroll, status, sendButton] { contentView?.addSubview(view) }
        if let composer = scroll.documentView as? NSTextView {
            composer.frame = NSRect(x: 0, y: 0, width: scroll.contentSize.width, height: 150)
            composer.isVerticallyResizable = true; composer.isHorizontallyResizable = false
            composer.autoresizingMask = [.width]
            composer.textContainer?.widthTracksTextView = true
        }
    }
    func windowShouldClose(_ sender: NSWindow) -> Bool { requestClose(); return false }
    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        let modifiers = event.modifierFlags.intersection([.command, .control, .option, .shift])
        if modifiers == .command && [36, 76].contains(event.keyCode) { sendComment(); return true }
        if event.keyCode == 53 { requestClose(); return true }
        if handleTextShortcut(event) { return true }
        return super.performKeyEquivalent(with: event)
    }
    override func sendEvent(_ event: NSEvent) {
        if event.type == .keyDown && performKeyEquivalent(with: event) { return }
        super.sendEvent(event)
    }
}

final class Preview: NSWindow, NSWindowDelegate, NSTextViewDelegate {
    let reviewID: String
    var reviewRecord: Record
    var reviewSidebar: ReviewSidebar?
    var commentEditor: FloatingCommentEditor?
    var editorCloseAfterSave = false
    var commentPosition: NSPoint?
    var saveComment: (String, String, String?, String?, DocumentSelection?, @escaping (Result<Record, Error>) -> Void) -> Void = { _, _, _, _, _, completion in completion(.failure(StorageError(description: "Review storage is unavailable"))) }
    var finishReview: (String, @escaping (Result<Record, Error>) -> Void) -> Void = { _, completion in completion(.failure(StorageError(description: "Review storage is unavailable"))) }
    var reviewConstraints: [NSLayoutConstraint] = []
    var sidebarCollapsed = true
    var selectedQuote: String?
    var selectedSource: DocumentSelection?
    var queuedSelection: NSRange?
    var queuedCommentID: String?
    var editingCommentID: String?
    var autosaveTimer: Timer?
    var saveInFlight = false
    var finishAfterSave = false
    var closeAfterSave = false
    var reviewClosing = false
    var finishInFlight = false
    var selectionAction: ActionButton?
    var commentsToggle: ActionButton?
    var selectionObserver: Any?
    var fallbackScroll: NSScrollView?
    var loadingView: DocumentLoadingView?
    var readerClosed = false
    var imageRequests: [URLSessionDataTask] = []
    var readerLoaded = false
    var onClose: () -> Void = {}
    let text = DocumentText()
    let openURL: (URL) -> Void
    init(_ row: Record, openURL: @escaping (URL) -> Void) {
        self.openURL = openURL
        self.reviewID = row.taskID
        self.reviewRecord = row
        super.init(contentRect: NSRect(x: 0, y: 0, width: 720, height: 640), styleMask: [.titled, .closable, .miniaturizable, .resizable], backing: .buffered, defer: false)
        title = (row.title ?? "Untitled")
        subtitle = (row.project ?? "Notifications") + (row.documentName.map { " · " + $0 } ?? "")
        level = .floating
        hidesOnDeactivate = false
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        isReleasedWhenClosed = false
        minSize = NSSize(width: 420, height: 320)
        delegate = self
        let scroll = NSScrollView(frame: contentView!.bounds)
        scroll.autoresizingMask = [.width, .height]
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        text.frame = scroll.contentView.bounds
        text.isEditable = false
        text.isSelectable = true
        text.delegate = self
        text.onComment = { [weak self] id in self?.openSavedComment(id) }
        text.isVerticallyResizable = true
        text.isHorizontallyResizable = false
        text.layoutManager?.allowsNonContiguousLayout = true
        text.autoresizingMask = [.width]
        text.textContainerInset = NSSize(width: 40, height: 32)
        text.textContainer!.widthTracksTextView = true
        text.textContainer!.containerSize = NSSize(width: text.frame.width - 80, height: .greatestFiniteMagnitude)
        text.linkTextAttributes = [.foregroundColor: NSColor.linkColor, .underlineStyle: NSUnderlineStyle.single.rawValue]
        scroll.documentView = text
        fallbackScroll = scroll
        contentView!.addSubview(scroll)
        scroll.isHidden = true
        let loading = DocumentLoadingView(frame:contentView!.bounds)
        contentView!.addSubview(loading); loadingView = loading
        initialFirstResponder = text
        let accessory = NSTitlebarAccessoryViewController()
        accessory.layoutAttribute = .right
        let contextWidth: CGFloat = row.visualSeverity == .neutral ? 66 : 154
        let context = NSView(frame: NSRect(x: 0, y: 0, width: contextWidth, height: 28))
        context.addSubview(IconBadge(row, frame: NSRect(x: 0, y: 2, width: 24, height: 24)))
        if row.visualSeverity != .neutral { context.addSubview(severityLabel(row, frame: NSRect(x: 32, y: 6, width: 84, height: 16))) }
        context.addSubview(InfoButton(row, frame: NSRect(x: contextWidth - 34, y: 0, width: 32, height: 28)))
        accessory.view = context
        addTitlebarAccessoryViewController(accessory)
        if row.commentsEnabled == true { setContentSize(NSSize(width: 960, height: 680)) }
        center()
        if row.commentsEnabled == true { installReviewSidebar() }
        if let attachment = row.attachment {
            NativeMarkdownRenderer.queue.addOperation { [weak self] in
                do {
                    let data = try attachment.validatedImage()
                    guard let image = NSImage(data:data) else { throw StorageError(description:"Invalid review image") }
                    let picture = NSTextAttachment(); picture.image = image
                    let document = NSMutableAttributedString(attachment:picture)
                    document.addAttribute(.nativeImageAlt,value:attachment.name,range:NSRange(location:0,length:document.length))
                    onMain { [weak self] in self?.showNativeDocument(document) }
                } catch { onMain { [weak self] in self?.showNativeDocument(NSAttributedString(string:"Unable to open image: \(error)")) } }
            }
        } else { prepareMarkdownReader(row.question) }
    }
    func prepareMarkdownReader(_ source: String) {
        let executable = ProcessInfo.processInfo.environment["HEY_BOSS_CLI_PATH"] ?? "/opt/homebrew/bin/hey-boss"
        NativeMarkdownRenderer.queue.addOperation { [weak self] in
            let directory = FileManager.default.temporaryDirectory.appendingPathComponent("hey-boss-reader-" + UUID().uuidString)
            defer { try? FileManager.default.removeItem(at: directory) }
            do {
                let data: Data
                if let cached = NativeMarkdownRenderer.cache.object(forKey:source as NSString) { data = cached as Data }
                else {
                    try FileManager.default.createDirectory(at:directory,withIntermediateDirectories:false,attributes:[.posixPermissions:0o700])
                    let input = directory.appendingPathComponent("document.md"), output = directory.appendingPathComponent("document.json")
                    try Data(source.utf8).write(to:input,options:.atomic)
                    let process = Process(); process.executableURL = URL(fileURLWithPath:executable)
                    process.arguments = ["render-markdown",input.path,output.path,"--native"]
                    process.standardOutput = FileHandle.nullDevice; process.standardError = FileHandle.nullDevice
                    let finished = DispatchSemaphore(value:0)
                    process.terminationHandler = { _ in finished.signal() }
                    try process.run()
                    if finished.wait(timeout:.now()+20) != .success {
                        process.terminate()
                        if finished.wait(timeout:.now()+2) != .success { kill(process.processIdentifier,SIGKILL); process.waitUntilExit() }
                        throw StorageError(description:"Markdown renderer timed out")
                    }
                    guard process.terminationStatus == 0 else { throw StorageError(description:"Markdown renderer failed") }
                    let size = try output.resourceValues(forKeys:[.fileSizeKey]).fileSize ?? Int.max
                    guard size <= 32 * 1024 * 1024 else { throw StorageError(description:"Rendered document is too large") }
                    data = try Data(contentsOf:output)
                    NativeMarkdownRenderer.cache.setObject(data as NSData,forKey:source as NSString,cost:data.count+source.utf8.count)
                }
                let document = try JSONDecoder().decode(NativeMarkdownNode.self,from:data)
                let rendered = NativeMarkdownRenderer.render(document)
                onMain { [weak self] in self?.showNativeDocument(rendered) }
            } catch {
                reportFailure(error)
                // Remain readable and copyable if the helper is unavailable.
                let plain = NativeMarkdownNode(type:"code",lineStart:1,lineEnd:source.components(separatedBy:"\n").count,value:source)
                let rendered = NativeMarkdownRenderer.render(plain)
                onMain { [weak self] in
                    self?.subtitle += " · Plain text"
                    self?.showNativeDocument(rendered)
                }
            }
        }
    }
    func showNativeDocument(_ document: NSAttributedString) {
        guard !readerClosed else { return }
        text.textStorage?.setAttributedString(document)
        readerLoaded = true
        loadingView?.removeFromSuperview(); loadingView = nil
        fallbackScroll?.isHidden = false
        initialFirstResponder = text
        if firstResponder === self || firstResponder == nil { makeFirstResponder(text) }
        if reviewRecord.commentsEnabled == true { installReviewSidebar() }
        highlightComments()
        loadDocumentImages()
    }
    func loadDocumentImages() {
        guard let storage = text.textStorage else { return }
        storage.enumerateAttribute(.nativeImageURL,in:NSRange(location:0,length:storage.length)) { value, range, _ in
            guard let url = value as? URL, let attachment = storage.attribute(.attachment,at:range.location,effectiveRange:nil) as? NSTextAttachment else { return }
            var request = URLRequest(url:url); request.timeoutInterval = 15
            let task = URLSession.shared.dataTask(with:request) { [weak self, weak attachment] data, _, _ in
                guard let data, data.count <= 4 * 1024 * 1024,
                      let image = boundedIconImage(data,maximumPixelSize:1600) else { return }
                onMain { [weak self, weak attachment] in
                    guard let self, !self.readerClosed, let attachment else { return }
                    attachment.image = image
                    self.resizeDocumentImages()
                }
            }
            imageRequests.append(task); task.resume()
        }
        resizeDocumentImages()
    }
    func resizeDocumentImages() {
        guard let storage = text.textStorage else { return }
        let width = max(80,(fallbackScroll?.contentSize.width ?? 720) - 80)
        storage.enumerateAttribute(.attachment,in:NSRange(location:0,length:storage.length)) { value, range, _ in
            guard let attachment = value as? NSTextAttachment, let image = attachment.image, image.size.width > 0 else { return }
            let scale = min(1,width/image.size.width)
            attachment.bounds = NSRect(x:0,y:0,width:image.size.width*scale,height:image.size.height*scale)
            text.layoutManager?.invalidateLayout(forCharacterRange:range,actualCharacterRange:nil)
            text.layoutManager?.invalidateDisplay(forCharacterRange:range)
        }
    }
    func windowDidResize(_ notification: Notification) { resizeDocumentImages() }
    func installReviewSidebar() {
        guard fallbackScroll != nil, let contentView else { return }
        minSize = NSSize(width: 720, height: 480)
        let sidebar = reviewSidebar ?? ReviewSidebar(addComment: { [weak self] in self?.submitComment() }, finishReview: { [weak self] in self?.submitReview() })
        reviewSidebar = sidebar
        if sidebar.superview == nil { contentView.addSubview(sidebar) }
        sidebar.composer.delegate = self
        sidebar.openComment = { [weak self] id in self?.openSavedComment(id) }
        sidebar.comments = reviewRecord.comments ?? []
        sidebar.completed = finishInFlight || reviewRecord.status != "pending"
        if commentsToggle == nil {
            let accessory = NSTitlebarAccessoryViewController()
            accessory.layoutAttribute = .right
            let controls = NSView(frame: NSRect(x: 0, y: 0, width: 116, height: 30))
            let toggle = ActionButton("Comments", frame: NSRect(x: 0, y: 1, width: 106, height: 28), style: .secondary) { [weak self] in
                guard let self else { return }
                self.sidebarCollapsed.toggle(); self.layoutReview()
            }
            toggle.image = NSImage(systemSymbolName: "sidebar.right", accessibilityDescription: nil)
            toggle.imagePosition = .imageLeading
            commentsToggle = toggle
            controls.addSubview(toggle)
            accessory.view = controls; addTitlebarAccessoryViewController(accessory)
            let action = SelectionCommentButton("Add comment", frame: NSRect(x: 0, y: 0, width: 132, height: 32), style: .link) { [weak self] in self?.beginSelectedComment() }
            action.isBordered = false; action.controlSize = .regular
            action.image = NSImage(systemSymbolName: "text.bubble", accessibilityDescription: nil)
            action.imagePosition = .imageLeading
            action.isHidden = true; contentView.addSubview(action); selectionAction = action
            selectionObserver = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseUp]) { [weak self] event in
                guard let self, event.window === self else { return event }
                let point = self.text.convert(event.locationInWindow, from:nil)
                if self.text.visibleRect.contains(point) { DispatchQueue.main.async { [weak self] in self?.inspectSelection() } }
                return event
            }
        }
        layoutReview()
    }
    func layoutReview() {
        guard let web = fallbackScroll, let sidebar = reviewSidebar, let contentView else { return }
        NSLayoutConstraint.deactivate(reviewConstraints)
        web.translatesAutoresizingMaskIntoConstraints = false
        sidebar.translatesAutoresizingMaskIntoConstraints = false
        sidebar.isHidden = sidebarCollapsed
        reviewConstraints = [web.leadingAnchor.constraint(equalTo: contentView.leadingAnchor), web.topAnchor.constraint(equalTo: contentView.topAnchor), web.bottomAnchor.constraint(equalTo: contentView.bottomAnchor)]
        if sidebarCollapsed { reviewConstraints.append(web.trailingAnchor.constraint(equalTo: contentView.trailingAnchor)) }
        else {
            reviewConstraints += [web.trailingAnchor.constraint(equalTo: sidebar.leadingAnchor, constant: -1), sidebar.trailingAnchor.constraint(equalTo: contentView.trailingAnchor), sidebar.topAnchor.constraint(equalTo: contentView.topAnchor), sidebar.bottomAnchor.constraint(equalTo: contentView.bottomAnchor), sidebar.widthAnchor.constraint(equalToConstant: 280)]
        }
        NSLayoutConstraint.activate(reviewConstraints)
        commentsToggle?.title = sidebarCollapsed ? "Comments" : "Hide comments"
        sidebar.arrange()
        contentView.layoutSubtreeIfNeeded()
    }
    func inspectSelection(beginEditor: Bool = false) {
        guard readerLoaded, !saveInFlight, let storage = text.textStorage else { return }
        let range = text.selectedRange()
        guard range.length > 0, NSMaxRange(range) <= storage.length, reviewRecord.status == "pending" else { selectionAction?.isHidden = true; return }
        let quote = (text.string as NSString).substring(with:range)
        guard !quote.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty else { selectionAction?.isHidden = true; return }
        if quote != selectedQuote, let sidebar = reviewSidebar, !sidebar.composer.string.isEmpty {
            let draft = sidebar.composer.string.trimmingCharacters(in:.whitespacesAndNewlines)
            guard let id = editingCommentID, reviewRecord.comments?.first(where: { $0.id == id })?.text == draft else {
                queuedSelection = range; submitComment(); return
            }
            sidebar.composer.string = ""; editingCommentID = nil; commentEditor?.orderOut(nil)
        }
        selectedQuote = String(quote.prefix(2000)); selectedSource = nil
        var first = Int.max, last = 0
        storage.enumerateAttributes(in:range) { attributes, selected, _ in
            let value = (storage.string as NSString).substring(with:selected)
            guard !value.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty else { return }
            if let start = attributes[.sourceStart] as? Int, let end = attributes[.sourceEnd] as? Int { first = min(first,start); last = max(last,end) }
        }
        if first <= last { selectedSource = sourceSelection(first:first,last:last) }
        let rect = text.firstRect(forCharacterRange:range,actualRange:nil)
        commentPosition = NSPoint(x:rect.maxX,y:rect.minY)
        if let button = selectionAction, let content = contentView {
            let point = content.convert(convertPoint(fromScreen:commentPosition!),from:nil)
            button.frame.origin = NSPoint(x:min(max(8,point.x-40),content.bounds.width-140),y:min(max(8,point.y-38),content.bounds.height-40))
            button.isHidden = false; content.addSubview(button,positioned:.above,relativeTo:nil)
        }
        if beginEditor { beginSelectedComment() }
    }
    func textViewDidChangeSelection(_ notification: Notification) {
        if notification.object as? NSTextView === text { inspectSelection() }
    }
    func rangeForComment(_ comment: DocumentComment) -> NSRange? {
        guard let storage = text.textStorage else { return nil }
        var result: NSRange?
        if let selection = comment.selection {
            let first = selection.line_start + sourceLineOffset, last = selection.line_end + sourceLineOffset
            storage.enumerateAttributes(in:NSRange(location:0,length:storage.length)) { attributes, range, _ in
                guard let start = attributes[.sourceStart] as? Int, let end = attributes[.sourceEnd] as? Int, start >= first, end <= last else { return }
                result = result.map { NSUnionRange($0,range) } ?? range
            }
        }
        if let quote = comment.quote, !quote.isEmpty {
            let range = (storage.string as NSString).range(of:quote,options:[],range:result ?? NSRange(location:0,length:storage.length))
            if range.location != NSNotFound { return range }
        }
        return result
    }
    func openSavedComment(_ id: String) {
        guard let comment = reviewRecord.comments?.first(where: { $0.id == id }), let sidebar = reviewSidebar else { return }
        let draft = sidebar.composer.string.trimmingCharacters(in:.whitespacesAndNewlines)
        if !draft.isEmpty {
            guard let oldID = editingCommentID, reviewRecord.comments?.first(where: { $0.id == oldID })?.text == draft, !saveInFlight else { queuedCommentID = id; submitComment(); return }
        }
        selectedQuote = comment.quote; selectedSource = comment.selection; editingCommentID = id
        sidebar.composer.string = comment.text
        if let range = rangeForComment(comment) {
            text.scrollRangeToVisible(range)
            let rect = text.firstRect(forCharacterRange:range,actualRange:nil)
            commentPosition = NSPoint(x:rect.maxX,y:rect.minY)
        }
        beginSelectedComment()
    }
    var sourceLineOffset: Int {
        let extensionName = (reviewRecord.documentName as NSString?)?.pathExtension.lowercased()
        return reviewRecord.documentName != nil && !["md", "markdown", "mdown"].contains(extensionName ?? "") && reviewRecord.attachment == nil ? 1 : 0
    }
    func sourceSelection(first: Int, last: Int) -> DocumentSelection? {
        let lines = reviewRecord.question.components(separatedBy: "\n"), offset = sourceLineOffset
        guard first > offset, last >= first, last <= lines.count else { return nil }
        // The source-file display fence adds a newline even when the file has none.
        let hasNewline = last < lines.count && !(offset == 1 && last == lines.count - 1)
        let source = lines[(first - 1)...(last - 1)].joined(separator: "\n") + (hasNewline ? "\n" : "")
        return DocumentSelection(line_start: first - offset, line_end: last - offset, source_text: source)
    }
    func beginSelectedComment() {
        guard let sidebar = reviewSidebar else { return }
        selectionAction?.isHidden = true
        if sidebar.composer.string.isEmpty { editingCommentID = nil }
        let editor = commentEditor ?? FloatingCommentEditor(scroll: sidebar.composerScroll, status: sidebar.feedback)
        if commentEditor == nil {
            commentEditor = editor; addChildWindow(editor, ordered: .above)
            editor.requestClose = { [weak self] in self?.closeCommentEditor() }
            editor.sendComment = { [weak self] in self?.closeCommentEditor() }
        }
        editor.quote.stringValue = (selectedSource.map { "Lines \($0.line_start)–\($0.line_end)\n" } ?? "") + (selectedQuote ?? "Document comment")
        editor.quote.toolTip = selectedQuote
        sidebar.feedback.stringValue = sidebar.composer.string.isEmpty ? "Auto-saves · ⌘Enter to send" : "Saved · ⌘Enter to send"
        let area = screen?.visibleFrame ?? frame
        let target = commentPosition ?? NSPoint(x: frame.maxX - 360, y: frame.maxY - 100)
        var sideX = target.x + 12
        if let scroll = fallbackScroll {
            let documentFrame = convertToScreen(scroll.convert(scroll.bounds,to:nil))
            if documentFrame.maxX + editor.frame.width + 24 <= area.maxX { sideX = documentFrame.maxX + 12 }
            else if documentFrame.minX - editor.frame.width - 24 >= area.minX { sideX = documentFrame.minX - editor.frame.width - 12 }
        }
        let origin = NSPoint(x: min(max(area.minX + 12, sideX), area.maxX - editor.frame.width - 12), y: min(max(area.minY + 12, target.y - editor.frame.height), area.maxY - editor.frame.height - 12))
        updateEditorState()
        editor.setFrameOrigin(origin); editor.makeKeyAndOrderFront(nil)
        editor.makeFirstResponder(sidebar.composer)
    }
    func updateEditorState() {
        guard let editor = commentEditor, let sidebar = reviewSidebar else { return }
        editor.sendButton.isEnabled = !sidebar.composer.string.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && !saveInFlight && !sidebar.completed
        editor.sendButton.title = saveInFlight && editorCloseAfterSave ? "Sending…" : "Send"
    }
    func closeCommentEditor() {
        guard let sidebar = reviewSidebar else { return }
        let draft = sidebar.composer.string.trimmingCharacters(in: .whitespacesAndNewlines)
        if !draft.isEmpty {
            if let id = editingCommentID, reviewRecord.comments?.first(where: { $0.id == id })?.text == draft, !saveInFlight { hideCommentEditor() }
            else { editorCloseAfterSave = true; submitComment() }
        } else if saveInFlight { editorCloseAfterSave = true }
        else { hideCommentEditor() }
        updateEditorState()
    }
    func hideCommentEditor() {
        commentEditor?.orderOut(nil)
        reviewSidebar?.composer.string = ""
        editingCommentID = nil; selectedQuote = nil; selectedSource = nil
        updateEditorState()
        makeFirstResponder(text)
    }
    func textDidChange(_ notification: Notification) {
        guard notification.object as? NSTextView === reviewSidebar?.composer else { return }
        autosaveTimer?.invalidate()
        reviewSidebar?.feedback.stringValue = "Saving…"
        updateEditorState()
        autosaveTimer = Timer.scheduledTimer(withTimeInterval: 0.8, repeats: false) { [weak self] _ in self?.submitComment() }
    }
    func submitComment() {
        autosaveTimer?.invalidate(); autosaveTimer = nil
        guard let sidebar = reviewSidebar, !saveInFlight, !sidebar.completed else { return }
        let draft = sidebar.composer.string.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !draft.isEmpty else { sidebar.feedback.stringValue = "Write a comment to save it."; return }
        saveInFlight = true
        if editorCloseAfterSave { commentEditor?.orderOut(nil) }
        updateEditorState()
        let quote = selectedQuote
        let oldID = editingCommentID
        saveComment(reviewID, draft, quote, oldID, selectedSource) { [weak self] result in
            guard let self, let sidebar = self.reviewSidebar else { return }
            self.saveInFlight = false
            self.updateEditorState()
            switch result {
            case .success(let row):
                self.reviewRecord = row; sidebar.comments = row.comments ?? []
                self.editingCommentID = oldID ?? row.comments?.last?.id
                sidebar.feedback.stringValue = "Saved"
                self.highlightComments()
            case .failure(let error):
                self.finishAfterSave = false; self.closeAfterSave = false; self.reviewClosing = false; self.editorCloseAfterSave = false
                sidebar.feedback.stringValue = "Couldn’t save. Keep this window open to retry."
                self.sidebarCollapsed = false; self.layoutReview()
                self.makeKeyAndOrderFront(nil)
                self.commentEditor?.makeKeyAndOrderFront(nil)
                sidebar.feedback.toolTip = String(describing: error)
                sidebar.arrange(); self.updateEditorState(); return
            }
            sidebar.arrange(); self.updateEditorState()
            if sidebar.composer.string.trimmingCharacters(in: .whitespacesAndNewlines) != draft { self.submitComment(); return }
            if let id = self.queuedCommentID {
                self.queuedCommentID = nil; self.openSavedComment(id)
            } else if let selection = self.queuedSelection {
                self.queuedSelection = nil; sidebar.composer.string = ""; self.editingCommentID = nil; self.commentEditor?.orderOut(nil)
                self.text.setSelectedRange(selection); self.inspectSelection()
            }
            if self.editorCloseAfterSave { self.editorCloseAfterSave = false; self.hideCommentEditor() }
            if self.finishAfterSave { self.finishAfterSave = false; self.completeReview() }
        }
    }
    func submitReview() {
        guard let sidebar = reviewSidebar, !sidebar.completed, !finishInFlight else { return }
        let draft = sidebar.composer.string.trimmingCharacters(in: .whitespacesAndNewlines)
        if !draft.isEmpty {
            if let id = editingCommentID, reviewRecord.comments?.first(where: { $0.id == id })?.text == draft, !saveInFlight { completeReview() }
            else { finishAfterSave = true; submitComment() }
        } else if saveInFlight { finishAfterSave = true }
        else { completeReview() }
    }
    func completeReview() {
        guard !finishInFlight, let sidebar = reviewSidebar else { return }
        finishInFlight = true
        sidebar.completed = true
        sidebar.arrange()
        finishReview(reviewID) { [weak self] result in
            guard let self, let sidebar = self.reviewSidebar else { return }
            self.finishInFlight = false
            switch result {
            case .success(let row):
                self.reviewRecord = row; sidebar.completed = true
                if self.closeAfterSave { self.closeAfterSave = false; self.close() }
            case .failure(let error):
                self.closeAfterSave = false; self.reviewClosing = false; sidebar.completed = false
                sidebar.feedback.stringValue = String(describing: error)
                self.sidebarCollapsed = false; self.layoutReview()
                self.makeKeyAndOrderFront(nil)
            }
            sidebar.arrange()
        }
    }
    func highlightComments() {
        guard readerLoaded, let storage = text.textStorage, let layout = text.layoutManager else { return }
        let whole = NSRange(location:0,length:storage.length)
        storage.enumerateAttribute(.reviewComment,in:whole) { value, range, _ in
            if value != nil { layout.removeTemporaryAttribute(.backgroundColor,forCharacterRange:range) }
        }
        storage.removeAttribute(.reviewComment,range:whole)
        for comment in reviewRecord.comments ?? [] {
            guard let range = rangeForComment(comment), range.length > 0 else { continue }
            storage.addAttribute(.reviewComment,value:comment.id,range:range)
            layout.addTemporaryAttribute(.backgroundColor,value:NSColor.systemYellow.withAlphaComponent(0.22),forCharacterRange:range)
        }
    }
    func windowShouldClose(_ sender: NSWindow) -> Bool {
        guard reviewRecord.commentsEnabled == true, reviewRecord.status == "pending" else { return true }
        if reviewClosing { return false }
        reviewClosing = true; closeAfterSave = true
        commentEditor?.orderOut(nil)
        orderOut(nil)
        submitReview()
        return false
    }
    func windowWillClose(_ notification: Notification) {
        readerClosed = true; imageRequests.forEach { $0.cancel() }; imageRequests.removeAll()
        autosaveTimer?.invalidate()
        if let commentEditor { removeChildWindow(commentEditor); commentEditor.close() }
        if let selectionObserver { NSEvent.removeMonitor(selectionObserver) }
        onClose()
    }
    func textView(_ textView: NSTextView, clickedOnLink link: Any, at charIndex: Int) -> Bool {
        guard let url = link as? URL else { return false }
        if url.scheme == nil, let anchor = url.fragment, let storage = text.textStorage {
            storage.enumerateAttribute(.nativeAnchor,in:NSRange(location:0,length:storage.length)) { value, range, stop in
                if value as? String == anchor { text.scrollRangeToVisible(range); stop.pointee = true }
            }
            return true
        }
        openURL(url)
        return true
    }
    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        let modifiers = event.modifierFlags.intersection([.control, .command, .option, .shift])
        let key = event.charactersIgnoringModifiers?.lowercased()
        if modifiers == [.command, .shift] && key == "m", reviewSidebar != nil {
            inspectSelection(beginEditor:true)
            return true
        }
        if (modifiers == .command || modifiers == .control) && key == "w" {
            performClose(nil)
            return true
        }
        if handleTextShortcut(event) { return true }
        return super.performKeyEquivalent(with: event)
    }
    override func sendEvent(_ event: NSEvent) {
        if event.type == .keyDown && performKeyEquivalent(with: event) { return }
        super.sendEvent(event)
    }
}

func connectNotificationActions(_ store: Store, _ ui: Interface) {
    store.show = { row in onMain { ui.add(row) } }
    store.remove = { id in onMain { ui.remove(id) } }
    store.removeMany = { ids in onMain { ui.remove(ids) } }
    ui.onComplete = { id, answer in store.queue.async {
        store.finishAsync(id, answer) { result in onMain {
            switch result {
            case .success: ui.remove(id)
            case .failure(let error): reportFailure(error); ui.retryCompletion([id], message: String(describing: error))
            }
        } }
    } }
    ui.saveComment = { id, text, quote, commentID, selection, completion in
        store.queue.async {
            do { let row = try store.addComment(id, text: text, quote: quote, commentID: commentID, selection: selection); onMain { completion(.success(row)) } }
            catch { onMain { completion(.failure(error)) } }
        }
    }
    ui.finishReview = { id, completion in
        _ = ui.stageCompletion([id])
        store.queue.async { store.finishAsync(id, nil) { result in onMain {
            switch result {
            case .success: ui.remove(id)
            case .failure(let error): ui.retryCompletion([id], message: String(describing: error))
            }
            completion(result)
        } } }
    }
    ui.onCompleteMany = { ids in store.queue.async { store.complete(ids) } }
    ui.onDismissMany = { ids in store.queue.async {
        store.dismiss(ids) { result in onMain {
            switch result {
            case .success: ui.remove(ids)
            case .failure(let error): ui.retryCompletion(ids, message: String(describing: error))
            }
        } }
    } }

    ui.onPresented = { id, time in store.queue.async { store.presented(id, time) } }
}

final class NotificationClick: NSObject, NSGestureRecognizerDelegate {
    let action: () -> Void
    weak var view: NSView?
    init(view: NSView, action: @escaping () -> Void) {
        self.view = view; self.action = action
        super.init()
        let click = NSClickGestureRecognizer(target: self, action: #selector(activate))
        click.delaysPrimaryMouseButtonEvents = false
        click.delegate = self
        view.addGestureRecognizer(click)
    }
    @objc func activate() { action() }
    func gestureRecognizer(_ gestureRecognizer: NSGestureRecognizer, shouldAttemptToRecognizeWith event: NSEvent) -> Bool {
        guard let view, let parent = view.superview else { return false }
        var hit = view.hitTest(parent.convert(event.locationInWindow, from: nil))
        while let target = hit, target !== view {
            if target is NSButton || target is Surface { return false }
            hit = target.superview
        }
        return true
    }
}

func relativeTime(_ timestamp: Double, now: Double = Date().timeIntervalSince1970) -> String {
    let elapsed = now - timestamp
    guard elapsed.isFinite else { return "" }
    let units: [(Double, String)] = [(31_536_000, "y"), (2_592_000, "mo"), (604_800, "w"), (86_400, "d"), (3_600, "h"), (60, "m")]
    for (seconds, unit) in units where elapsed >= seconds {
        return String(format: "%.0f", floor(elapsed / seconds)) + unit + " ago"
    }
    return "now"
}

final class Card {
    let row: Record
    let view: Surface
    let close: ActionButton
    let badge: IconBadge
    let header: DragHeader
    let headerRight: CGFloat
    let body: NSTextField
    let source = NSTextField(labelWithString: "")
    let age = NSTextField(labelWithString: "")
    var link: ActionButton?
    var imagePreview: NSImageView?
    var timer: Timer?
    var projectLabel: DragHeader!
    var info: InfoButton!
    var contentHeight: CGFloat!
    var contentClick: NotificationClick!
    var grouped: Bool?
    var pressureConversation: URL?
    init(_ row: Record, open: @escaping () -> Void, openURL: @escaping (URL) -> Void, fixPressure: @escaping (@escaping (URL?) -> Void) -> Void = { _ in }, complete: @escaping (String, String?) -> Void) {
        self.row = row
        if row.kind == "update" {
            body = PlainTextField(wrappingLabelWithString: row.description)
            body.font = .systemFont(ofSize: 12)
            body.textColor = .secondaryLabelColor
            body.maximumNumberOfLines = 2
            body.lineBreakMode = .byWordWrapping
            let measured = (row.description as NSString).boundingRect(with: NSSize(width: 308, height: 1000), options: [.usesLineFragmentOrigin, .usesFontLeading], attributes: [.font: body.font!]).height
            body.frame = NSRect(x: 0, y: 0, width: 312, height: row.description.isEmpty ? 0 : min(34, max(17, ceil(measured) + 2)))
        } else {
            body = label(row.question, width: 312, size: 12, color: .secondaryLabelColor)
        }
        body.toolTip = row.kind == "update" ? row.description : row.question
        let hasAction = row.pressureHost != nil || row.kind == "update" || row.linkURL != nil
        let actionTitle = row.pressureHost != nil ? "Sending…" : row.kind == "update" ? (row.attachment == nil ? "Read update" : "View image") : (row.linkLabel ?? "")
        let actionWidth: CGFloat = min(260, max(126, ceil(((row.pressureHost != nil ? "View conversation" : actionTitle) as NSString).size(withAttributes: [.font: NSFont.systemFont(ofSize: 12, weight: .medium)]).width) + 32))
        let actionSpace: CGFloat = hasAction ? 34 : 0
        headerRight = 280
        let imageSpace: CGFloat = row.attachment == nil ? 0 : 168
        let height = body.frame.height + 72 + actionSpace + imageSpace
        view = effect(NSRect(x: 0, y: 0, width: 344, height: height))
        view.severity = row.visualSeverity
        contentHeight = height
        body.setFrameOrigin(NSPoint(x: 16, y: 32 + actionSpace))
        view.content.addSubview(body)
        if let attachment = row.attachment {
            let preview = NSImageView(frame: NSRect(x: 16, y: body.frame.maxY + 10, width: 312, height: 152))
            preview.imageScaling = .scaleProportionallyUpOrDown
            preview.wantsLayer = true
            preview.layer?.cornerRadius = 8
            preview.layer?.masksToBounds = true
            preview.layer?.backgroundColor = NSColor.quaternaryLabelColor.cgColor
            preview.setAccessibilityLabel(attachment.name)
            preview.toolTip = attachment.name
            view.content.addSubview(preview); imagePreview = preview
            // Decode a bounded thumbnail off the UI thread; retain the original only in history.
            NativeMarkdownRenderer.queue.addOperation { [weak preview] in
                let data = try? attachment.validatedImage()
                let source = data.flatMap { CGImageSourceCreateWithData($0 as CFData, [kCGImageSourceShouldCache: false] as CFDictionary) }
                let thumbnail = source.flatMap { CGImageSourceCreateThumbnailAtIndex($0, 0, [kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceThumbnailMaxPixelSize: 624, kCGImageSourceCreateThumbnailWithTransform: true] as CFDictionary) }
                onMain { [weak preview] in
                    if let thumbnail { preview?.image = NSImage(cgImage: thumbnail, size: NSSize(width: thumbnail.width, height: thumbnail.height)) }
                    else { preview?.image = NSImage(systemSymbolName: "photo.badge.exclamationmark", accessibilityDescription: "Unable to display image") }
                }
            }
        }
        source.stringValue = row.origin?.agent.map { "\($0.model ?? $0.kind) · \($0.id.suffix(8)) · \(row.sourceLabel)" } ?? row.sourceLabel
        source.font = .systemFont(ofSize: 10, weight: .medium)
        source.textColor = .tertiaryLabelColor
        source.lineBreakMode = .byTruncatingTail
        source.frame = NSRect(x: 30, y: 12 + actionSpace, width: 298, height: 14)
        source.toolTip = row.origin?.agent.map { "\($0.id) · \($0.model ?? "Model not recorded") · \(row.sourceLabel)" } ?? (row.isLocalSource || row.sourceHost == nil ? row.sourceLabel : "Sent from server: \(row.sourceLabel)")
        source.setAccessibilityLabel(source.toolTip!)
        view.content.addSubview(source)
        age.font = .monospacedDigitSystemFont(ofSize: 10, weight: .medium)
        age.textColor = .tertiaryLabelColor
        age.alignment = .right
        view.content.addSubview(age)
        let sourceIcon = NSImageView(frame: NSRect(x: 16, y: 13 + actionSpace, width: 10, height: 10))
        sourceIcon.image = NSImage(systemSymbolName: row.isLocalSource ? "laptopcomputer" : (row.sourceHost == nil ? "questionmark.circle" : "server.rack"), accessibilityDescription: nil)
        sourceIcon.contentTintColor = .tertiaryLabelColor
        view.content.addSubview(sourceIcon)
        header = DragHeader(labelWithString: (row.title ?? "Untitled"))
        header.font = .systemFont(ofSize: 13, weight: .semibold)
        header.textColor = .labelColor
        header.lineBreakMode = .byTruncatingTail
        header.frame = NSRect(x: 46, y: height - 32, width: headerRight - 46, height: 20)
        header.toolTip = row.heading
        header.setAccessibilityLabel("\(row.visualLabel): \((row.title ?? "Untitled"))")
        view.content.addSubview(header)
        badge = IconBadge(row, frame: NSRect(x: 14, y: height - 36, width: 24, height: 24))
        view.content.addSubview(badge)
        projectLabel = DragHeader(labelWithString: (row.project ?? "Notifications") + " ·")
        projectLabel.font = .systemFont(ofSize: 11, weight: .medium)
        projectLabel.textColor = .secondaryLabelColor
        projectLabel.lineBreakMode = .byTruncatingTail
        projectLabel.toolTip = (row.project ?? "Notifications")
        let projectWidth = min(150, ceil((projectLabel.stringValue as NSString).size(withAttributes: [.font: projectLabel.font!]).width) + 4)
        projectLabel.frame = NSRect(x: 46, y: height - 31, width: projectWidth, height: 18)
        view.content.addSubview(projectLabel)
        close = ActionButton("", frame: NSRect(x: 312, y: height - 36, width: 24, height: 24), style: .quiet) { complete(row.taskID, nil) }
        close.image = NSImage(systemSymbolName: "xmark", accessibilityDescription: "Dismiss notification")
        close.image?.size = NSSize(width: 9, height: 9)
        close.setAccessibilityLabel("Dismiss \((row.project ?? "Notifications")) notification: \((row.title ?? "Untitled"))")
        view.content.addSubview(close)
        info = InfoButton(row, frame: NSRect(x: 284, y: height - 36, width: 24, height: 24), openURL: openURL)
        view.content.addSubview(info)
        let activate = {
            if row.kind == "update" || row.linkURL == nil { open() }
            else if let link = row.linkURL, let url = URL(string: link) { openURL(url) }
            if row.commentsEnabled != true { complete(row.taskID, nil) }
        }
        contentClick = NotificationClick(view: view, action: activate)
        body.isSelectable = false
        if hasAction {
            let button = ActionButton(actionTitle, frame: NSRect(x: 328 - actionWidth, y: 10, width: actionWidth, height: 28), style: row.pressureHost == nil ? .secondary : .link, action: activate)
            button.font = .systemFont(ofSize: 12, weight: .medium)
            button.controlSize = .regular
            button.frame = NSRect(x: 328 - actionWidth, y: 10, width: actionWidth, height: button.intrinsicContentSize.height)
            button.alignment = .center
            button.cell!.lineBreakMode = .byTruncatingTail
            button.toolTip = actionTitle
            button.setAccessibilityLabel("\(actionTitle) for \((row.project ?? "Notifications")): \((row.title ?? "Untitled"))")
            if row.pressureHost != nil {
                button.contentTintColor = .labelColor
                button.isEnabled = false
                button.invoke = { [weak self, weak button] in
                    guard let button, button.isEnabled else { return }
                    if let url = self?.pressureConversation { openURL(url); return }
                    button.isEnabled = false; button.title = "Sending…"
                    fixPressure { [weak self] success in self?.pressureDelivery(success) }
                }
            }
            view.content.addSubview(button)
            link = button
        }
        refreshAge()
    }
    func pressureDelivery(_ conversation: URL?) {
        guard row.pressureHost != nil, let link else { return }
        pressureConversation = conversation
        let title = conversation != nil ? "View conversation" : "Retry fix"
        if link.title != title { link.title = title }
        link.isEnabled = true
        link.toolTip = conversation != nil ? "Follow the repair agent’s progress" : "Retry sending this warning to the repair agent"
        link.setAccessibilityLabel(title + " for " + row.heading)
    }
    func refreshAge(now: Double = Date().timeIntervalSince1970) {
        let text = relativeTime(row.createdAt, now: now)
        guard age.stringValue != text else { return }
        age.stringValue = text
        let width = ceil(age.intrinsicContentSize.width)
        age.frame = NSRect(x: 328 - width, y: source.frame.minY, width: width, height: 14)
        source.frame.size.width = max(0, age.frame.minX - 8 - source.frame.minX)
    }
    func configure(grouped: Bool) {
        if self.grouped == grouped { return }
        self.grouped = grouped
        projectLabel.isHidden = grouped
        header.frame.origin.x = grouped ? 46 : projectLabel.frame.maxX + 5
        header.frame.size.width = max(0, headerRight - header.frame.minX)
        view.drawsSurface = !grouped
        view.isHidden = false
        view.needsDisplay = true
    }
    deinit { timer?.invalidate() }
}

final class ProjectGroup {
    let view = Surface(frame: .zero)
    let project: String
    let count = PlainTextField(labelWithString: "")
    let summary = DragHeader(labelWithString: "")
    let detail = DragHeader(labelWithString: "")
    let toggle: ActionButton
    let clear: ActionButton
    var dividers: [NSBox] = []
    var contentClick: NotificationClick!
    var badge: IconBadge?
    init(_ project: String, toggle: @escaping () -> Void, clear: @escaping () -> Void) {
        self.project = project
        count.font = .monospacedDigitSystemFont(ofSize: 11, weight: .semibold)
        count.textColor = secondaryTextColor()
        count.alignment = .right
        summary.font = .systemFont(ofSize: 13, weight: .semibold)
        summary.textColor = .labelColor
        summary.lineBreakMode = .byTruncatingTail
        detail.font = .systemFont(ofSize: 12)
        detail.textColor = secondaryTextColor()
        detail.lineBreakMode = .byTruncatingTail
        self.toggle = ActionButton(project, frame: .zero, style: .quiet, action: toggle)
        self.toggle.font = .systemFont(ofSize: 11, weight: .medium)
        self.toggle.contentTintColor = .secondaryLabelColor
        self.toggle.alignment = .left
        self.toggle.imagePosition = .imageLeading
        self.toggle.cell!.lineBreakMode = .byTruncatingTail
        self.clear = ActionButton("", frame: .zero, style: .quiet, action: clear)
        self.clear.image = NSImage(systemSymbolName: "xmark", accessibilityDescription: "Clear project notifications")
        self.clear.toolTip = "Clear all \(project) notifications"
        self.clear.setAccessibilityLabel("Clear all \(project) notifications")
        for child in [count, summary, detail, self.toggle, self.clear] { view.content.addSubview(child) }
        contentClick = NotificationClick(view: view, action: toggle)
    }
    func update(_ cards: [Card], expanded: Bool) {
        let height: CGFloat = expanded ? 30 + cards.reduce(CGFloat(0)) { $0 + $1.view.frame.height + 1 } : 66
        view.setFrameSize(NSSize(width: 344, height: height))
        count.stringValue = "\(cards.count)"
        count.frame = NSRect(x: 276, y: height - 24, width: 24, height: 18)
        toggle.frame = NSRect(x: 8, y: height - 28, width: 264, height: 24)
        toggle.image = NSImage(systemSymbolName: expanded ? "chevron.down" : "chevron.right", accessibilityDescription: expanded ? "Collapse project" : "Expand project")
        toggle.setAccessibilityLabel("\(expanded ? "Collapse" : "Expand") \(project), \(cards.count) notifications")
        toggle.toolTip = "\(expanded ? "Collapse" : "Expand") \(project)"
        clear.setAccessibilityLabel("Clear all \(cards.count) \(project) notifications")
        clear.frame = NSRect(x: 308, y: height - 28, width: 28, height: 24)
        let priority = cards.map { $0.row.visualSeverity.priority }.max() ?? 0
        guard let featured = cards.first(where: { $0.row.visualSeverity.priority == priority })?.row else { return }
        view.severity = expanded ? .neutral : featured.visualSeverity
        badge?.removeFromSuperview()
        let badge = IconBadge(featured, frame: NSRect(x: 12, y: 10, width: 22, height: 22))
        self.badge = badge
        badge.isHidden = expanded
        view.content.addSubview(badge)
        summary.stringValue = featured.visualSeverity == .neutral ? (featured.title ?? "Untitled") : "\(featured.visualLabel) · \((featured.title ?? "Untitled"))"
        summary.toolTip = summary.stringValue
        summary.frame = NSRect(x: 42, y: 22, width: 288, height: 18)
        summary.isHidden = expanded
        let sources = Array(Set(cards.map { $0.row.sourceLabel })).sorted().joined(separator: ", ")
        detail.stringValue = sources + " · " + (featured.kind == "update" ? featured.description : markdown(featured.question, size: 12, color: secondaryTextColor()).string.replacingOccurrences(of: "\n", with: " "))
        detail.toolTip = detail.stringValue
        detail.frame = NSRect(x: 42, y: 6, width: 288, height: 16)
        detail.isHidden = expanded
        while dividers.count > cards.count { dividers.removeLast().removeFromSuperview() }
        while dividers.count < cards.count {
            let divider = NSBox()
            divider.boxType = .separator
            view.content.addSubview(divider)
            dividers.append(divider)
        }
        var y = height - 30
        for (index, card) in cards.enumerated() {
            card.view.isHidden = !expanded
            if card.view.superview !== view.content { view.content.addSubview(card.view) }
            y -= card.view.frame.height + 1
            card.view.setFrameOrigin(NSPoint(x: 0, y: y))
            dividers[index].frame = NSRect(x: 18, y: y + card.view.frame.height, width: 308, height: 1)
            dividers[index].isHidden = !expanded
        }
    }
}

// Historical records can predate request validation. Never pass an unbounded
// or non-finite interval into AppKit's timer even when saved expiry is damaged.
func notificationTimerInterval(autoclose: Double?, expiry: Double?, now: Double = Date().timeIntervalSince1970) -> Double? {
    guard let seconds = autoclose, seconds.isFinite, seconds > 0, seconds <= 31_536_000,
          now.isFinite, now >= 0 else { return nil }
    guard let expiry, expiry.isFinite else { return seconds }
    return max(0.001, min(seconds, expiry - now))
}

final class Interface {
    var fixPressure: (Record, @escaping (URL?) -> Void) -> Void = { _, completion in completion(nil) }
    var coalescesArrivalLayout = false
    var arrivalLayoutPending = false
    var layoutPasses = 0
    func scheduleArrivalLayout() {
        guard coalescesArrivalLayout else { layout(); return }
        guard !arrivalLayoutPending else { return }
        arrivalLayoutPending = true
        onMain { [weak self] in guard let self else { return }; self.arrivalLayoutPending = false; self.layout() }
    }
    let present: Bool
    let stack = panel("Hey Boss notifications")
    let scroll = NSScrollView()
    let stackContent = NSView()
    let stackToolbar = Surface(frame: NSRect(x: 0, y: 0, width: 344, height: 34))
    let notificationCount = DragHeader(labelWithString: "Notifications")
    let closeAll = ActionButton("Close all", frame: NSRect(x: 244, y: 3, width: 88, height: 28), style: .secondary, action: {})
    let hideStack = ActionButton("", frame: NSRect(x: 310, y: 5, width: 28, height: 24), style: .quiet, action: {})
    var stackHiddenByUser = false
    let document = NSView()
    let glassContainer = nativeBackdropContainer()
    let question = panel("Hey Boss question")
    var cards: [Card] = []
    var dismissalAnimations = 0
    var pendingCompletions: [String: (row: Record, draft: String?)] = [:]
    var groupHeaders: [NSView] = []
    var projectGroups: [String: ProjectGroup] = [:]
    var expandedProjects: Set<String> = []
    var questions: [Record] = []
    var questionDrafts: [String: String] = [:]
    var current: Record?
    var field: GrowingTextInput?
    var buttons: [ActionButton] = []
    var onComplete: (String, String?) -> Void = { _, _ in }
    var onCompleteMany: ([String]) -> Void = { _ in }
    var onDismissMany: ([String]) -> Void = { _ in }
    var onPresented: (String, Double) -> Void = { _, _ in }
    var observer: NSObjectProtocol?
    var ageTimer: Timer?
    var saveComment: (String, String, String?, String?, DocumentSelection?, @escaping (Result<Record, Error>) -> Void) -> Void = { _, _, _, _, _, completion in completion(.failure(StorageError(description: "Review storage unavailable"))) }
    var finishReview: (String, @escaping (Result<Record, Error>) -> Void) -> Void = { _, completion in completion(.failure(StorageError(description: "Review storage unavailable"))) }
    var previews: [String: Preview] = [:]
    var openURL: (URL) -> Void = { url in
        NSWorkspace.shared.open(url, configuration: .init()) { _, error in
            if let error { reportFailure(error) }
        }
    }
    init(present: Bool) {
        self.present = present
        coalescesArrivalLayout = present
        scroll.drawsBackground = false
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        glassContainer.contentView = document
        scroll.documentView = glassContainer
        stack.contentView = stackContent
        stackContent.addSubview(scroll)
        stackContent.addSubview(stackToolbar)
        notificationCount.font = .systemFont(ofSize: 11, weight: .medium)
        notificationCount.textColor = .secondaryLabelColor
        notificationCount.frame = NSRect(x: 14, y: 8, width: 188, height: 18)
        notificationCount.toolTip = "Drag to move notifications"
        stackToolbar.content.addSubview(notificationCount)
        closeAll.controlSize = .regular
        closeAll.font = .systemFont(ofSize: 12, weight: .medium)
        closeAll.frame = NSRect(x: 210, y: 3, width: 88, height: 28)
        closeAll.toolTip = "Dismiss all notifications and cancel unanswered questions; history is kept"
        closeAll.setAccessibilityLabel("Close all notifications and cancel unanswered questions")
        closeAll.invoke = { [weak self] in
            guard let self else { return }
            let ids = self.cards.map { $0.row.taskID } + self.questions.map(\.taskID) + [self.current?.taskID].compactMap { $0 }
            if !ids.isEmpty { self.dismissNotifications(ids) }
        }
        stackToolbar.content.addSubview(closeAll)
        hideStack.image = NSImage(systemSymbolName: "xmark", accessibilityDescription: "Hide notifications")
        hideStack.toolTip = "Hide this window; unread items remain in Inbox"
        hideStack.setAccessibilityLabel("Hide notifications")
        stack.dismissWindow = { [weak self] in
            self?.stackHiddenByUser = true
            self?.stack.orderOut(nil)
        }
        hideStack.invoke = { [weak self] in self?.stack.performClose(nil) }
        stackToolbar.content.addSubview(hideStack)
        stack.hasShadow = false
        observer = NotificationCenter.default.addObserver(forName: NSApplication.didChangeScreenParametersNotification, object: nil, queue: .main) { [weak self] _ in self?.layout() }
        if present {
            let timer = Timer(timeInterval: 30, repeats: true) { [weak self] _ in
                guard let self, self.stack.isVisible else { return }
                let now = Date().timeIntervalSince1970
                for card in self.cards { card.refreshAge(now: now) }
            }
            timer.tolerance = 1
            RunLoop.main.add(timer, forMode: .common)
            ageTimer = timer
        }
    }
    deinit {
        ageTimer?.invalidate()
        if let observer { NotificationCenter.default.removeObserver(observer) }
    }
    // Use the regular card and reader, without writing debug selections to Inbox.
    private var selectionNoticeID: String?
    func showSelection(_ request: Request, number: Int? = nil) {
        if let id = selectionNoticeID { remove(id); selectionNoticeID = nil }
        guard let title = request.title, let summary = request.description, let content = request.question else { return }
        let id = UUID().uuidString
        selectionNoticeID = id
        let row = Record(taskID: id, kind: "update", question: content, project: "Selection Capture", title: number.map { "[\($0)] " + title } ?? title,
                         description: summary, options: [], autoclose: 8, linkURL: nil, linkLabel: nil,
                         createdAt: Date().timeIntervalSince1970, status: "pending", sourceHost: "This Mac", icon: "text.cursor")
        add(row)
    }
    func add(_ row: Record) {
        guard row.page == true || !notificationsMuted() else { return }
        guard pendingCompletions[row.taskID] == nil, !cards.contains(where: { $0.row.taskID == row.taskID }), !questions.contains(where: { $0.taskID == row.taskID }), current?.taskID != row.taskID else { return }
        stackHiddenByUser = false
        if row.kind == "alert" || row.kind == "update" {
            let card = Card(row, open: { [weak self] in self?.openPreview(row) }, openURL: openURL, fixPressure: { [weak self] completion in self?.fixPressure(row, completion) }) { [weak self] id, answer in
                if row.commentsEnabled == true { self?.dismissNotifications([id]) }
                else { self?.completeNotification(id, answer) }
            }
            // A pending dismissal freezes stack geometry. Keep arrivals hidden
            // until the final layout gives them their correct position.
            card.view.isHidden = dismissalAnimations > 0
            cards.append(card)
            document.addSubview(card.view)
            scheduleArrivalLayout()
            let now = Date().timeIntervalSince1970
            if row.taskID != selectionNoticeID { onPresented(row.taskID, now) }
            if let interval = notificationTimerInterval(autoclose: row.autoclose, expiry: row.expiresAt, now: now) {
                card.timer = Timer.scheduledTimer(withTimeInterval: interval, repeats: false) { [weak self] _ in self?.completeNotification(row.taskID, nil) }
            } else if row.autoclose != nil {
                reportFailure(StorageError(description: "Ignored invalid saved autoclose; the card can be dismissed manually"))
            }

        } else {
            questions.append(row)
            nextQuestion()
            scheduleArrivalLayout()
        }
    }
    func openPreview(_ row: Record) {
        if previews[row.taskID] == nil {
            let preview = Preview(row, openURL: openURL)
            preview.saveComment = saveComment
            preview.finishReview = finishReview
            preview.onClose = { [weak self] in self?.previews.removeValue(forKey: row.taskID) }
            previews[row.taskID] = preview
        }
        if present {
            previews[row.taskID]?.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
        }
    }
    func finishCardRemoval(_ removed: [Card], animated: Bool? = nil) {
        for card in removed { card.timer?.invalidate() }
        guard animated ?? (present && !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion), !removed.isEmpty else {
            for card in removed { card.view.removeFromSuperview() }
            layout()
            return
        }
        dismissalAnimations += 1
        NSAnimationContext.runAnimationGroup({ context in
            context.duration = 0.18
            context.timingFunction = CAMediaTimingFunction(name: .easeOut)
            for card in removed { card.view.animator().alphaValue = 0 }
        }, completionHandler: { [weak self] in
            for card in removed { card.view.removeFromSuperview() }
            guard let self else { return }
            self.dismissalAnimations -= 1
            if self.dismissalAnimations == 0 {
                NSAnimationContext.runAnimationGroup({ context in
                    context.duration = 0.20
                    context.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
                    context.allowsImplicitAnimation = true
                    self.layout(animated: true)
                })
            }
        })
    }
    func stageCompletion(_ ids: [String]) -> [String] {
        if let id = selectionNoticeID, ids.contains(id) { remove(id); selectionNoticeID = nil }
        let selected = Set(ids)
        var rows = cards.map(\.row) + questions
        if let current { rows.append(current) }
        var staged: [String] = []
        for row in rows where selected.contains(row.taskID) && pendingCompletions[row.taskID] == nil {
            let draft = current?.taskID == row.taskID ? field?.stringValue : questionDrafts[row.taskID]
            pendingCompletions[row.taskID] = (row, draft)
            staged.append(row.taskID)
        }
        removeVisible(staged)
        return staged
    }
    func completeNotification(_ id: String, _ result: String?) {
        guard !stageCompletion([id]).isEmpty else { return }
        onComplete(id, result)
    }
    func dismissNotifications(_ ids: [String]) {
        let staged = stageCompletion(ids)
        if !staged.isEmpty { onDismissMany(staged) }
    }
    func retryCompletion(_ ids: [String], message: String) {
        for id in ids {
            guard let saved = pendingCompletions.removeValue(forKey: id) else { continue }
            if let draft = saved.draft { questionDrafts[id] = draft }
            add(saved.row)
        }
        retryAnswer(ids.first ?? "", message: message)
    }
    func remove(_ ids: [String]) {
        for id in ids { pendingCompletions.removeValue(forKey: id) }
        removeVisible(ids)
    }
    private func removeVisible(_ ids: [String]) {
        guard !ids.isEmpty else { return }
        let removedIDs = Set(ids)
        for id in ids { questionDrafts.removeValue(forKey: id) }
        let removedCards = cards.filter { removedIDs.contains($0.row.taskID) }
        cards.removeAll { removedIDs.contains($0.row.taskID) }
        questions.removeAll { removedIDs.contains($0.taskID) }
        if let current, removedIDs.contains(current.taskID) {
            self.current = nil
            question.orderOut(nil)
            question.contentView = nil
            buttons = []
            field = nil
            nextQuestion()
        }
        if !removedCards.isEmpty { finishCardRemoval(removedCards) } else if !ids.isEmpty { layout() }
    }
    func remove(_ id: String) { remove([id]) }
    func layout(animated: Bool = false) {
        layoutPasses += 1
        if dismissalAnimations > 0 { return }
        func position(_ view: NSView, _ point: NSPoint) {
            if animated && present { view.animator().setFrameOrigin(point) } else { view.setFrameOrigin(point) }
        }
        let screen = stack.visibleArea
        groupHeaders = []
        let groupedProjects = Set(Dictionary(grouping: cards, by: { ($0.row.project ?? "Notifications") }).filter { $0.value.count >= 3 }.keys)
        for project in Array(projectGroups.keys) where !groupedProjects.contains(project) {
            projectGroups.removeValue(forKey: project)?.view.removeFromSuperview()
        }
        let count = cards.count + questions.count + (current == nil ? 0 : 1)
        if count == 0 { stack.orderOut(nil); return }
        notificationCount.stringValue = "\(count) \(count == 1 ? "notification" : "notifications")"
        let groups = Dictionary(grouping: cards, by: { ($0.row.project ?? "Notifications") }).map { project, cards in
            (project: project, cards: cards.sorted { $0.row.createdAt > $1.row.createdAt })
        }.sorted {
            if $0.cards[0].row.createdAt == $1.cards[0].row.createdAt { return $0.project < $1.project }
            return $0.cards[0].row.createdAt > $1.cards[0].row.createdAt
        }
        for group in groups {
            for card in group.cards { card.refreshAge(); card.configure(grouped: group.cards.count >= 3) }
            if group.cards.count < 3 { expandedProjects.remove(group.project) }
        }
        let total = groups.reduce(CGFloat(0)) { total, group in
            if group.cards.count < 3 {
                return total + group.cards.reduce(CGFloat(0)) { $0 + $1.view.frame.height + 8 }
            }
            return total + (expandedProjects.contains(group.project) ? 30 + group.cards.reduce(CGFloat(0)) { $0 + $1.view.frame.height + 1 } : 66) + 8
        }
        let toolbarHeight: CGFloat = 42
        let height = min(total, screen.height - 24 - toolbarHeight)
        let gutter = total > height && scroll.scrollerStyle == .legacy ? NSScroller.scrollerWidth(for: .regular, scrollerStyle: .legacy) : 0
        let oldTop = document.frame.height - scroll.contentView.bounds.maxY
        stack.place(NSRect(x: screen.minX + 12, y: screen.maxY - height - toolbarHeight - 12, width: 344 + gutter, height: height + toolbarHeight), display: present, animated: animated)
        stackToolbar.frame = NSRect(x: 0, y: height + 8, width: 344, height: 34)
        scroll.frame = NSRect(x: 0, y: 0, width: 344 + gutter, height: height)
        glassContainer.frame = NSRect(x: 0, y: 0, width: 344, height: total)
        document.frame = glassContainer.bounds
        var y = total
        for group in groups {
            if group.cards.count < 3 {
                for card in group.cards {
                    if card.view.superview !== document { document.addSubview(card.view) }
                    y -= card.view.frame.height
                    position(card.view, NSPoint(x: 0, y: y))
                    y -= 8
                }
                continue
            }
            let expanded = expandedProjects.contains(group.project)
            let project = group.project
            if projectGroups[project] == nil {
                projectGroups[project] = ProjectGroup(project, toggle: { [weak self] in
                    guard let self else { return }
                    if self.expandedProjects.contains(project) { self.expandedProjects.remove(project) }
                    else { self.expandedProjects.insert(project) }
                    self.layout()
                }, clear: { [weak self] in
                    guard let self else { return }
                    self.dismissNotifications(self.cards.filter { ($0.row.project ?? "Notifications") == project }.map { $0.row.taskID })
                })
            }
            guard let projectView = projectGroups[group.project] else { continue }
            projectView.update(group.cards, expanded: expanded)
            y -= projectView.view.frame.height
            if projectView.view.superview !== document { document.addSubview(projectView.view) }
            position(projectView.view, NSPoint(x: 0, y: y))
            groupHeaders.append(projectView.view)
            y -= 8
        }
        scroll.contentView.scroll(to: NSPoint(x: 0, y: max(0, total - height - max(0, oldTop))))
        scroll.reflectScrolledClipView(scroll.contentView)
        if present && !stackHiddenByUser && (cards.contains { $0.row.page == true } || !notificationsMuted()) { stack.orderFrontRegardless() }
    }
    func presentQuestion(_ row: Record) {
        add(row)
        if current?.taskID != row.taskID {
            if let current {
                if let field { questionDrafts[current.taskID] = field.stringValue }
                questions.insert(current, at: 0)
            }
            current = nil
            questions.removeAll { $0.taskID == row.taskID }
            questions.insert(row, at: 0)
            nextQuestion()
        }
        if present { question.makeKeyAndOrderFront(nil); NSApp.activate(ignoringOtherApps: true) }
    }
    var notificationsMuted: () -> Bool = { false }
    func nextQuestion() {
        if current != nil || questions.isEmpty { return }
        let index: Int
        if notificationsMuted() {
            guard let paged = questions.firstIndex(where: { $0.page == true }) else { return }
            index = paged
        } else { index = 0 }
        let row = questions.remove(at: index)
        current = row
        question.title = row.heading
        buttons = []
        field = nil
        let title = label(row.question, width: 432, size: 15, color: .labelColor)
        let description = label(row.description, width: 432, size: 12, color: secondaryTextColor())
        if row.description.isEmpty { description.frame.size.height = 0 }
        let optionWidths = row.options.map { max(88, ($0 as NSString).size(withAttributes: [.font: NSFont.systemFont(ofSize: 13, weight: .medium)]).width + 32) }
        let optionsWidth = optionWidths.reduce(0, +) + CGFloat(max(0, row.options.count - 1)) * 8
        let inlineOptions = optionsWidth <= 432
        let optionHeights = row.options.map {
            max(44, ceil(($0 as NSString).boundingRect(with: NSSize(width: 384, height: CGFloat.greatestFiniteMagnitude), options: [.usesLineFragmentOrigin, .usesFontLeading], attributes: [.font: NSFont.systemFont(ofSize: 13, weight: .medium)]).height) + 20)
        }
        let inputHeight: CGFloat = row.kind == "prompt" ? 120 : inlineOptions ? 48 : optionHeights.reduce(CGFloat(0)) { $0 + $1 + 8 }
        let natural = 68 + title.frame.height + description.frame.height + inputHeight
        let screen = question.visibleArea
        let height = min(natural, screen.height - 80)
        let view = effect(NSRect(x: 0, y: 0, width: 480, height: height))
        let body = NSView(frame: NSRect(x: 0, y: 0, width: 480, height: natural))
        let bodyScroll = NSScrollView(frame: NSRect(x: 0, y: 0, width: 480, height: height))
        bodyScroll.drawsBackground = false
        bodyScroll.hasVerticalScroller = true
        bodyScroll.scrollerStyle = .overlay
        bodyScroll.autohidesScrollers = true
        bodyScroll.documentView = body
        view.content.addSubview(bodyScroll)
        let header = DragHeader(labelWithString: row.heading)
        header.toolTip = row.heading
        header.lineBreakMode = .byTruncatingTail
        header.font = .systemFont(ofSize: 11, weight: .medium)
        header.textColor = secondaryTextColor()
        header.frame = NSRect(x: 54, y: natural - 26, width: 368, height: 18)
        header.setAccessibilityLabel("\(row.visualLabel): \(row.heading)")
        body.addSubview(header)
        body.addSubview(IconBadge(row, frame: NSRect(x: 24, y: natural - 29, width: 22, height: 22)))
        body.addSubview(InfoButton(row, frame: NSRect(x: 430, y: natural - 30, width: 26, height: 24), openURL: { [weak self] in self?.openURL($0) }))
        title.setFrameOrigin(NSPoint(x: 24, y: natural - 36 - title.frame.height))
        body.addSubview(title)
        description.setFrameOrigin(NSPoint(x: 24, y: title.frame.minY - 6 - description.frame.height))
        body.addSubview(description)
        if row.kind == "prompt" {
            let input = GrowingTextInput(frame: NSRect(x: 24, y: 72, width: 432, height: 64))
            input.text.setAccessibilityLabel(row.question)
            body.addSubview(input); field = input
            let submit = ActionButton("Submit", frame: NSRect(x: 350, y: 22, width: 106, height: 40), style: .primary) { [weak self, weak input] in guard let input else { return }; self?.answer(input.stringValue) }
            submit.keyEquivalent = "\r"; submit.keyEquivalentModifierMask = .command
            input.submit = { [weak self, weak input] in guard let input else { return }; self?.answer(input.stringValue) }
            input.heightChanged = { [weak self, weak input, weak body, weak bodyScroll] height in
                guard let self, let input, let body, let bodyScroll else { return }
                let delta = height - input.frame.height
                guard abs(delta) > 0.5 else { return }
                input.frame.size.height = height; body.frame.size.height += delta
                for child in body.subviews where child !== input && child !== submit { child.frame.origin.y += delta }
                let nextHeight = min(body.frame.height, screen.height - 80)
                var rect = self.question.frame; rect.origin.y -= (nextHeight - rect.height) / 2; rect.size.height = nextHeight
                self.question.place(rect, display: self.present)
                bodyScroll.frame.size.height = nextHeight
                input.resizeEditor()
            }
            input.stringValue = questionDrafts[row.taskID] ?? ""
            body.addSubview(submit); buttons = [submit]
        } else {
            var x = 456 - optionsWidth
            var optionY = 20 + inputHeight
            for (index, option) in row.options.enumerated() {
                optionY -= optionHeights[index] + 8
                let frame = inlineOptions ? NSRect(x: x, y: 22, width: optionWidths[index], height: 44) : NSRect(x: 24, y: optionY, width: 432, height: optionHeights[index])
                let button = ActionButton(option, frame: frame, style: .secondary) { [weak self] in self?.answer(option) }
                button.toolTip = option
                if !inlineOptions {
                    button.bezelStyle = .flexiblePush
                    #if compiler(>=6.2)
                    if #available(macOS 26.0, *) { button.bezelStyle = .glass; button.borderShape = .roundedRectangle }
                    #endif
                    button.controlSize = .large
                    button.alignment = .left
                    button.cell!.wraps = true
                    button.cell!.usesSingleLineMode = false
                    button.cell!.lineBreakMode = .byWordWrapping
                    button.frame = frame
                }
                body.addSubview(button)
                buttons.append(button)
                x += optionWidths[index] + 8
            }
        }
        let finalHeight = min(body.frame.height, screen.height - 80)
        view.frame.size.height = finalHeight
        bodyScroll.frame = NSRect(x: 0, y: 0, width: 480, height: finalHeight)
        question.contentView = view
        question.place(NSRect(x: screen.midX - 240, y: screen.midY - finalHeight / 2, width: 480, height: finalHeight), display: present)
        bodyScroll.contentView.scroll(to: NSPoint(x: 0, y: max(0, body.frame.height - bodyScroll.frame.height)))
        bodyScroll.reflectScrolledClipView(bodyScroll.contentView)
        if present {
            question.makeKeyAndOrderFront(nil)
            if let field { question.makeFirstResponder(field.text) }
        }
        onPresented(row.taskID, Date().timeIntervalSince1970)
    }
    func retryAnswer(_ id: String, message: String) {
        guard current?.taskID == id else { return }
        for button in buttons { button.isEnabled = true }; field?.isEnabled = true
        if present { let alert = NSAlert(); alert.messageText = "Answer not sent"; alert.informativeText = message; alert.addButton(withTitle: "OK"); alert.beginSheetModal(for: question) }
    }
    func answer(_ text: String) {
        guard let current else { return }
        for button in buttons { button.isEnabled = false }
        field?.isEnabled = false
        completeNotification(current.taskID, text)
    }
}

struct AgentInfo: Codable, Equatable {
    let id: String
    let pid: UInt32
    let kind: String
    let cwd: String?
    var cwdSource: String? = nil
    let sessionId: String?
    let task: String?
    var title: String? = nil
    let activity: String?
    let state: String
    let updatedAt: Double?
    let evidence: String
    let update: String?
    let activityAt: Double?
    let git: AgentGit?
}
struct AgentGit: Codable, Equatable {
    let repositoryRoot: String
    let commonDir: String
    let worktree: String
    let branch: String?
    let repositoryId: String
    let origin: String?
}
struct AgentSnapshot: Codable {
    let host: String
    let observedAt: Double
    let agents: [AgentInfo]
    let warnings: [String]
    static func decode(_ data: Data, allowClockSkew: Bool = false) -> AgentSnapshot? {
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        guard let snapshot = try? decoder.decode(AgentSnapshot.self, from: data),
              snapshot.observedAt.isFinite, snapshot.observedAt >= 0,
              (allowClockSkew || snapshot.observedAt <= Date().timeIntervalSince1970 + 300) else { return nil }
        return snapshot
    }
}
// Read only the host inventory; upstream credentials never leave hey-proxy's config.
func overviewSSHHosts(_ data: Data, excluding connectedHost: String?) -> [String] {
    guard data.count <= 1024 * 1024,
          let config = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
          let entries = config["ssh_hosts"] as? [Any] else { return [] }
    var hosts: [String] = []
    for entry in entries {
        if (entry as? [String: Any])?["enabled"] as? Bool == false { continue }
        guard let host = (entry as? String) ?? (entry as? [String: Any])?["host"] as? String,
              !host.isEmpty, host.count <= 253, !host.hasPrefix("-"),
              !host.contains(where: { $0.isWhitespace || $0.isNewline || $0.asciiValue == 0 }),
              host != connectedHost, !hosts.contains(host) else { continue }
        hosts.append(host)
        if hosts.count == 32 { break }
    }
    return hosts
}
func overviewRetryDelay(_ failures: Int) -> TimeInterval {
    min(900, 60 * pow(2, Double(min(4, max(0, failures - 1)))))
}
func agentRelativeTime(_ timestamp: Double?) -> String? {
    guard let timestamp, timestamp.isFinite, timestamp >= 0 else { return nil }
    let now = Date().timeIntervalSince1970
    if timestamp > now + 300 { return "Clock ahead" }
    let age = Int(max(0, now - timestamp))
    if age < 60 { return "\(age)s ago" }
    if age < 3600 { return "\(age / 60)m ago" }
    if age < 86400 { return "\(age / 3600)h ago" }
    return "\(age / 86400)d ago"
}
func agentUpdatedTime(_ timestamp: Double?) -> String {
    guard let timestamp, timestamp.isFinite, timestamp >= 0,
          timestamp <= Date().timeIntervalSince1970 + 300 else { return "unavailable" }
    return Date(timeIntervalSince1970: timestamp).formatted(date: .abbreviated, time: .standard)
}

// Display paths can belong to a remote host. Never stat them on the UI thread.
func agentPathName(_ path: String) -> String {
    path.split(separator: "/", omittingEmptySubsequences: true).last.map(String.init) ?? path
}
struct OverviewRow: Encodable, Equatable {
    let agent: AgentInfo
    let host: String
    let local: Bool
    let stale: Bool
    var key: String { "\(host):\(agent.id)" }
    var project: String { agent.cwd.map(agentPathName).flatMap { $0.isEmpty ? nil : $0 } ?? "Unknown project" }
    enum CodingKeys: String, CodingKey { case agent, host, local, stale, unattributed, stateLabel }
    func encode(to encoder: Encoder) throws {
        var values = encoder.container(keyedBy: CodingKeys.self)
        try values.encode(agent, forKey: .agent)
        try values.encode(host, forKey: .host)
        try values.encode(local, forKey: .local)
        try values.encode(stale, forKey: .stale)
        try values.encode(unattributed, forKey: .unattributed)
        try values.encode(stateLabel, forKey: .stateLabel)
    }

    var unattributed: Bool {
        agent.sessionId == nil && [agent.task, agent.activity, agent.update].allSatisfy { $0?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty != false }
    }
    var chatLabel: String { agent.title ?? taskLabel }
    var taskLabel: String { agent.task ?? (unattributed ? "Unattributed process" : "No task recorded") }
    var stateLabel: String { stale ? (local ? "Discovery stale" : "Offline / stale") : (unattributed ? "No session details" : agent.state) }
}

struct OverviewState: Encodable {
    let observedAt: Double
    let grouping: String
    let search: String
    let filter: String
    let summary: String
    let connection: String
    let scanning: Bool
    let scanError: String?
    let local: AgentSnapshot?
    let servers: [AgentSnapshot]
    let rows: [OverviewRow]
    let collapsedGroups: [String]
    let expandedAgents: [String]
    let performance: [String: Double]
    let selectedRow: String?
}

enum OverviewItem: Equatable {
    case group(key: String, title: String, subtitle: String, count: Int)
    case agent(OverviewRow)
}
final class OverviewDisclosureButton: NSButton {
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
}
final class OverviewCanvas: NSView {
    override func draw(_ dirtyRect: NSRect) { NSColor.windowBackgroundColor.setFill(); dirtyRect.fill() }
}

final class AgentDetailView: NSTextView {
    var stringValue: String {
        get { string }
        set { string = newValue }
    }
}

final class OverviewCell: NSTableCellView {
    var rowButtons: [NSButton] = []
    var labels: [(NSTextField, NSColor, NSAttributedString)] = []
    func track(_ field: NSTextField) {
        labels.append((field, field.textColor ?? .labelColor, field.attributedStringValue))
        applySelection()
    }
    override var backgroundStyle: NSView.BackgroundStyle { didSet { applySelection() } }
    private func applySelection() {
        for (field, color, original) in labels {
            if backgroundStyle == .emphasized {
                let selected = NSMutableAttributedString(attributedString: original)
                selected.addAttribute(.foregroundColor, value: NSColor.alternateSelectedControlTextColor, range: NSRange(location: 0, length: selected.length))
                field.attributedStringValue = selected
                field.textColor = .alternateSelectedControlTextColor
            } else {
                field.attributedStringValue = original
                field.textColor = color
            }
        }
    }
}

struct ConnectionPreferences: Codable {
    var host: String
    var vpnDomain: String
    var enabled: Bool
    static func load() -> ConnectionPreferences? {
        let path = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".local/share/hey-boss/companion.json")
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        guard let data = try? Data(contentsOf: path) else { return nil }
        return try? decoder.decode(ConnectionPreferences.self, from: data)
    }
    var validationError: String? {
        if host.isEmpty || host.hasPrefix("-") || host.contains(where: { $0.isWhitespace }) { return "Enter an SSH host or alias, such as devbox or user@host." }
        let domain = vpnDomain.hasSuffix(".") ? String(vpnDomain.dropLast()) : vpnDomain
        let labels = domain.split(separator: ".", omittingEmptySubsequences: false)
        if domain.isEmpty || domain.utf8.count > 253 || labels.contains(where: { label in
            label.isEmpty || label.utf8.count > 63 || label.first == "-" || label.last == "-" || !label.utf8.allSatisfy { byte in (48...57).contains(byte) || (65...90).contains(byte) || (97...122).contains(byte) || byte == 45 }
        }) { return "Enter a VPN DNS domain, such as example.net." }
        return nil
    }
}

func connectionStateDescription(_ state: [String: Any]?, host: String) -> String {
    switch state?["state"] as? String {
    case "connected": return "Connected to \(host)"
    case "connecting": return "Connecting to \(host)…"
    case "waiting-for-vpn": return "Waiting for VPN"
    case "waiting-for-stable-vpn": return "VPN detected · waiting for a stable connection"
    case "backoff":
        if let retry = state?["retry_at"] as? Double, retry.isFinite, retry >= Date().timeIntervalSince1970, retry <= Date().timeIntervalSince1970 + 86400 {
            return "Connection unavailable · retrying at \(Date(timeIntervalSince1970: retry).formatted(date: .omitted, time: .shortened))"
        }
        return "Connection unavailable · waiting to retry"
    case "config-error": return "Connection settings are invalid · repair or save settings to retry"
    case "disabled": return "Automatic connection off"
    case "stopped": return "Automatic connection paused"
    default: return "Automatic connection not configured"
    }
}

final class ConnectionSettingsController: NSObject, NSWindowDelegate {
    let window: NSWindow
    let host = NSTextField(string: "")
    let vpnDomain = NSTextField(string: "")
    let automatic = NSButton(checkboxWithTitle: "Connect automatically when VPN is available", target: nil, action: nil)
    let feedback = NSTextField(wrappingLabelWithString: "")
    let statusLabel = NSTextField(labelWithString: "")
    let saveButton = NSButton(title: "Save", target: nil, action: nil)
    let cancelButton = NSButton(title: "Cancel", target: nil, action: nil)
    let preview: Bool
    var saving = false
    var saveGeneration = 0
    var onClose: () -> Void = {}
    let apply: (ConnectionPreferences, @escaping (String?) -> Void) -> Void
    init(preferences: ConnectionPreferences, status: String, preview: Bool = false, apply: @escaping (ConnectionPreferences, @escaping (String?) -> Void) -> Void) {
        self.preview = preview
        self.apply = apply
        window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 580, height: 380), styleMask: [.titled, .closable], backing: .buffered, defer: false)
        super.init()
        window.title = "Server connection"
        window.isReleasedWhenClosed = false
        window.delegate = self
        let content = OverviewCanvas(frame: NSRect(x: 0, y: 0, width: 580, height: 380))
        window.contentView = content
        let title = NSTextField(labelWithString: "Server connection")
        title.font = .systemFont(ofSize: 20, weight: .semibold)
        let introduction = NSTextField(wrappingLabelWithString: "Receive queued notifications and share agent activity whenever your server is connected.")
        introduction.font = .systemFont(ofSize: 13)
        introduction.textColor = .secondaryLabelColor
        let hostLabel = NSTextField(labelWithString: "SSH host")
        let vpnLabel = NSTextField(labelWithString: "VPN domain")
        for label in [hostLabel, vpnLabel] { label.font = .systemFont(ofSize: 13); label.alignment = .right }
        host.stringValue = preferences.host
        vpnDomain.stringValue = preferences.vpnDomain
        host.placeholderString = "devbox or user@host"
        vpnDomain.placeholderString = "example.net"
        for field in [host, vpnDomain] { field.font = .systemFont(ofSize: 13); field.bezelStyle = .roundedBezel }
        host.setAccessibilityLabel("SSH host")
        vpnDomain.setAccessibilityLabel("VPN domain")
        automatic.state = preferences.enabled ? .on : .off
        let explanation = NSTextField(wrappingLabelWithString: "Waits for VPN DNS before connecting with SSH. Retries slow down after connection failures.")
        explanation.font = .systemFont(ofSize: 12)
        explanation.textColor = .secondaryLabelColor
        let currentStatus = statusLabel
        currentStatus.stringValue = status
        currentStatus.font = .systemFont(ofSize: 12, weight: .medium)
        currentStatus.textColor = .secondaryLabelColor
        currentStatus.lineBreakMode = .byTruncatingTail
        feedback.font = .systemFont(ofSize: 12)
        feedback.maximumNumberOfLines = 2
        feedback.textColor = .secondaryLabelColor
        if preview { feedback.stringValue = "Preview · settings are not applied." }
        saveButton.target = self; saveButton.action = #selector(save)
        saveButton.keyEquivalent = "\r"
        cancelButton.target = self; cancelButton.action = #selector(cancel)
        cancelButton.keyEquivalent = "\u{1b}"
        for view in [title, introduction, hostLabel, host, vpnLabel, vpnDomain, automatic, explanation, currentStatus, feedback, saveButton, cancelButton] {
            view.translatesAutoresizingMaskIntoConstraints = false
            content.addSubview(view)
        }
        NSLayoutConstraint.activate([
            title.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 24), title.topAnchor.constraint(equalTo: content.topAnchor, constant: 20),
            introduction.leadingAnchor.constraint(equalTo: title.leadingAnchor), introduction.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -24), introduction.topAnchor.constraint(equalTo: title.bottomAnchor, constant: 8),
            hostLabel.leadingAnchor.constraint(equalTo: title.leadingAnchor), hostLabel.widthAnchor.constraint(equalToConstant: 92), hostLabel.centerYAnchor.constraint(equalTo: host.centerYAnchor),
            host.leadingAnchor.constraint(equalTo: hostLabel.trailingAnchor, constant: 16), host.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -24), host.topAnchor.constraint(equalTo: introduction.bottomAnchor, constant: 22), host.heightAnchor.constraint(equalToConstant: 26),
            vpnLabel.leadingAnchor.constraint(equalTo: hostLabel.leadingAnchor), vpnLabel.widthAnchor.constraint(equalTo: hostLabel.widthAnchor), vpnLabel.centerYAnchor.constraint(equalTo: vpnDomain.centerYAnchor),
            vpnDomain.leadingAnchor.constraint(equalTo: host.leadingAnchor), vpnDomain.trailingAnchor.constraint(equalTo: host.trailingAnchor), vpnDomain.topAnchor.constraint(equalTo: host.bottomAnchor, constant: 16), vpnDomain.heightAnchor.constraint(equalToConstant: 26),
            automatic.leadingAnchor.constraint(equalTo: host.leadingAnchor), automatic.topAnchor.constraint(equalTo: vpnDomain.bottomAnchor, constant: 18), automatic.trailingAnchor.constraint(lessThanOrEqualTo: host.trailingAnchor),
            explanation.leadingAnchor.constraint(equalTo: automatic.leadingAnchor), explanation.trailingAnchor.constraint(equalTo: host.trailingAnchor), explanation.topAnchor.constraint(equalTo: automatic.bottomAnchor, constant: 7),
            currentStatus.leadingAnchor.constraint(equalTo: title.leadingAnchor), currentStatus.trailingAnchor.constraint(equalTo: introduction.trailingAnchor), currentStatus.topAnchor.constraint(equalTo: explanation.bottomAnchor, constant: 18),
            feedback.leadingAnchor.constraint(equalTo: title.leadingAnchor), feedback.trailingAnchor.constraint(equalTo: introduction.trailingAnchor), feedback.topAnchor.constraint(equalTo: currentStatus.bottomAnchor, constant: 7),
            saveButton.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -24), saveButton.bottomAnchor.constraint(equalTo: content.bottomAnchor, constant: -18), saveButton.widthAnchor.constraint(greaterThanOrEqualToConstant: 76),
            cancelButton.trailingAnchor.constraint(equalTo: saveButton.leadingAnchor, constant: -10), cancelButton.centerYAnchor.constraint(equalTo: saveButton.centerYAnchor)
        ])
        window.initialFirstResponder = host
    }
    func show(on parent: NSWindow) { parent.beginSheet(window) }
    @objc func save() {
        guard !saving else { return }
        let preferences = ConnectionPreferences(host: host.stringValue.trimmingCharacters(in: .whitespacesAndNewlines), vpnDomain: vpnDomain.stringValue.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(), enabled: automatic.state == .on)
        if let error = preferences.validationError { feedback.stringValue = error; feedback.textColor = .systemRed; return }
        saving = true
        saveGeneration += 1
        let generation = saveGeneration
        saveButton.isEnabled = false; cancelButton.isEnabled = false
        host.isEnabled = false; vpnDomain.isEnabled = false; automatic.isEnabled = false
        feedback.stringValue = "Saving…"; feedback.textColor = .secondaryLabelColor
        apply(preferences) { [weak self] error in self?.receiveSave(error, generation: generation) }
    }
    func receiveSave(_ error: String?, generation: Int) {
        if !Thread.isMainThread { onMain { [weak self] in self?.receiveSave(error, generation: generation) }; return }
        guard saving, generation == saveGeneration else { return }
        saving = false
        saveButton.isEnabled = true; cancelButton.isEnabled = true
        host.isEnabled = true; vpnDomain.isEnabled = true; automatic.isEnabled = true
        if let error { feedback.stringValue = error; feedback.textColor = .systemRed }
        else if preview { feedback.stringValue = "Preview settings validated · no changes applied."; feedback.textColor = .secondaryLabelColor }
        else { cancel() }
    }
    @objc func cancel() {
        guard !saving else { return }
        if let parent = window.sheetParent { parent.endSheet(window) }
        window.orderOut(nil)
        onClose()
    }
    func windowShouldClose(_ sender: NSWindow) -> Bool { cancel(); return false }
}

// Shared wrapping editor: long uninterrupted values wrap, grow, then scroll.
final class GrowingTextInput: NSScrollView, NSTextViewDelegate {
    let text = NSTextView()
    var changed: (() -> Void)?
    var submit: (() -> Void)?
    var heightChanged: ((CGFloat) -> Void)?
    var stringValue: String { get { text.string } set { text.string = newValue; resizeEditor() } }
    var isEnabled: Bool { get { text.isEditable } set { text.isEditable = newValue } }
    override init(frame: NSRect) {
        super.init(frame: frame)
        borderType = .noBorder; hasVerticalScroller = true; autohidesScrollers = true; scrollerStyle = .overlay
        drawsBackground = false; text.drawsBackground = false
        text.isRichText = false; text.importsGraphics = false; text.font = .systemFont(ofSize: 14)
        text.isAutomaticQuoteSubstitutionEnabled = false; text.isAutomaticDashSubstitutionEnabled = false
        text.isAutomaticTextReplacementEnabled = false; text.isAutomaticSpellingCorrectionEnabled = false
        text.isContinuousSpellCheckingEnabled = false; text.isGrammarCheckingEnabled = false
        text.isAutomaticLinkDetectionEnabled = false; text.isAutomaticDataDetectionEnabled = false
        text.allowsUndo = true; text.textContainerInset = NSSize(width: 8, height: 8)
        text.minSize = .zero; text.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        text.isVerticallyResizable = true; text.isHorizontallyResizable = false
        text.autoresizingMask = [.width]; text.textContainer?.widthTracksTextView = true
        text.textContainer?.lineBreakMode = .byCharWrapping
        text.delegate = self; documentView = text; resizeEditor()
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        let shape = NSBezierPath(roundedRect: bounds.insetBy(dx: 0.5, dy: 0.5), xRadius: 12, yRadius: 12)
        NSColor.labelColor.withAlphaComponent(0.055).setFill(); shape.fill()
        NSColor.separatorColor.setStroke(); shape.stroke()
    }
    func textDidChange(_ notification: Notification) { resizeEditor(); changed?() }
    func textView(_ view: NSTextView, doCommandBy selector: Selector) -> Bool {
        if selector == #selector(NSResponder.insertNewline(_:)), NSApp.currentEvent?.modifierFlags.contains(.command) == true { submit?(); return true }
        return false
    }
    func resizeEditor() {
        text.frame.size.width = max(40, contentSize.width)
        text.textContainer?.containerSize = NSSize(width: text.frame.width - 16, height: .greatestFiniteMagnitude)
        guard let container = text.textContainer, let manager = text.layoutManager else { return }
        manager.ensureLayout(for: container)
        let used = ceil(manager.usedRect(for: container).height) + 20
        text.frame.size.height = max(contentSize.height, used)
        heightChanged?(min(220, max(64, used)))
    }
    func clear() { text.string = ""; text.undoManager?.removeAllActions() }
}

struct SecretForm: Decodable {
    var fields: [String]
    var login: Bool
    var destination: String
    var reply: Bool? = nil
    static func decode(_ request: Request) -> SecretForm? {
        guard request.sync, let project = request.project, !project.isEmpty, project.utf8.count <= 200,
              let title = request.title, !title.isEmpty, title.utf8.count <= 300,
              let raw = request.question, let value = try? JSONDecoder().decode(Self.self, from: Data(raw.utf8)),
              (1...2).contains(value.fields.count), Set(value.fields).count == value.fields.count,
              !value.login || value.fields.count == 2, value.destination.utf8.count <= 2048,
              value.fields.allSatisfy({ $0.range(of: "^[A-Za-z_][A-Za-z0-9_]{0,127}$", options: .regularExpression) != nil }) else { return nil }
        return value
    }
}
final class SecretEntry: NSObject, NSTextFieldDelegate {
    let view = NSStackView()
    let masked = NSSecureTextField()
    let revealed = GrowingTextInput(frame: NSRect(x: 0, y: 0, width: 590, height: 64))
    let toggle = NSButton(checkboxWithTitle: "Show", target: nil, action: nil)
    let count = NSTextField(labelWithString: "0 characters")
    var maskedMode: Bool
    let editorHeight: NSLayoutConstraint
    var changed: (() -> Void)?
    var value: String { maskedMode ? masked.stringValue : revealed.stringValue }
    init(name: String, secret: Bool) {
        maskedMode = secret
        editorHeight = revealed.heightAnchor.constraint(equalToConstant: 64)
        super.init()
        view.orientation = .vertical; view.alignment = .leading; view.spacing = 8
        let header = NSStackView(views: [NSTextField(labelWithString: name), toggle, count]); header.spacing = 12
        count.textColor = .secondaryLabelColor; count.font = .systemFont(ofSize: 11)
        masked.font = .monospacedSystemFont(ofSize: 14, weight: .regular)
        masked.usesSingleLineMode = true; masked.cell?.isScrollable = true; masked.lineBreakMode = .byClipping
        masked.delegate = self; masked.setAccessibilityLabel(name)
        revealed.text.font = masked.font; revealed.text.setAccessibilityLabel(name)
        revealed.text.allowsUndo = false
        toggle.target = self; toggle.action = #selector(toggleVisibility); toggle.isHidden = !secret
        view.addArrangedSubview(header); view.addArrangedSubview(masked); view.addArrangedSubview(revealed)
        masked.translatesAutoresizingMaskIntoConstraints = false; revealed.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([masked.widthAnchor.constraint(equalTo: view.widthAnchor), revealed.widthAnchor.constraint(equalTo: view.widthAnchor), masked.heightAnchor.constraint(equalToConstant: 36), editorHeight])
        masked.isHidden = !secret; revealed.isHidden = secret
        revealed.heightChanged = { [weak self] height in self?.editorHeight.constant = height }
        revealed.changed = { [weak self] in self?.updateCount() }
    }
    @objc func toggleVisibility() {
        let current = value; maskedMode = toggle.state != .on
        if maskedMode { masked.stringValue = current; revealed.clear() }
        else { revealed.stringValue = current; masked.stringValue = "" }
        masked.isHidden = !maskedMode; revealed.isHidden = maskedMode
        view.window?.makeFirstResponder(maskedMode ? masked : revealed.text)
        updateCount()
    }
    func updateCount() { count.stringValue = "\(value.count) characters"; changed?() }
    func controlTextDidChange(_ obj: Notification) { updateCount() }
    func clear() { masked.stringValue = ""; revealed.clear(); count.stringValue = "0 characters" }
}

final class FlippedStack: NSStackView { override var isFlipped: Bool { true } }
final class FlippedClip: NSClipView { override var isFlipped: Bool { true } }
enum SecretOutcome: Equatable {
    case submitted([String]), replied(String), cancelled, expired
}
final class SecretPrompt: NSObject, NSWindowDelegate {
    let window = CopyableWindow(contentRect: NSRect(x: 0, y: 0, width: 680, height: 560), styleMask: [.titled, .closable, .resizable], backing: .buffered, defer: false)
    let entries: [SecretEntry]
    let submit = NSButton(title: "Use credentials", target: nil, action: nil)
    let message = NSTextField(wrappingLabelWithString: "")
    let mode = NSSegmentedControl(labels: ["Credentials", "Reply to agent"], trackingMode: .selectOne, target: nil, action: nil)
    let replyInput = GrowingTextInput(frame: NSRect(x: 0, y: 0, width: 590, height: 128))
    let credentialContent = NSStackView()
    let replyContent = NSStackView()
    var replying: Bool { !mode.isHidden && mode.selectedSegment == 1 }
    var completion: ((SecretOutcome) -> Void)?
    var timer: Timer?
    init(request: Request, form: SecretForm, completion: @escaping (SecretOutcome) -> Void) {
        entries = form.fields.enumerated().map { SecretEntry(name: $0.element, secret: !(form.login && $0.offset == 0)) }
        self.completion = completion
        super.init()
        window.title = "\(request.project ?? "Hey Boss") · \(request.title ?? "Credentials")"
        window.isReleasedWhenClosed = false; window.delegate = self
        window.sharingType = .none; window.minSize = NSSize(width: 600, height: 420)
        let content = window.contentView!
        let heading = NSTextField(wrappingLabelWithString: request.title ?? "Enter credentials"); heading.font = .systemFont(ofSize: 22, weight: .semibold)
        let destination = NSTextField(wrappingLabelWithString: form.destination + "\nRequested on " + (request.source_host ?? "This Mac"))
        let note = NSTextField(wrappingLabelWithString: "Sent once to the requesting command. Not saved in Hey Boss history. Show reveals a value only in this window.")
        note.textColor = .secondaryLabelColor; note.font = .systemFont(ofSize: 12)
        mode.selectedSegment = 0; mode.target = self; mode.action = #selector(changeMode); mode.isHidden = form.reply != true
        mode.setAccessibilityLabel("Response type")
        for view in [note] + entries.map(\.view) { credentialContent.addArrangedSubview(view) }
        let replyLabel = NSTextField(labelWithString: "Message to agent"); replyLabel.font = .systemFont(ofSize: 13, weight: .semibold)
        let replyNote = NSTextField(wrappingLabelWithString: "Visible to the agent in command output. Do not include credentials. Sending ends this request without using any credentials.")
        replyNote.textColor = .secondaryLabelColor; replyNote.font = .systemFont(ofSize: 12)
        replyInput.text.font = .systemFont(ofSize: 14); replyInput.text.setAccessibilityLabel("Message to agent"); replyInput.text.allowsUndo = false
        for view in [replyLabel, replyNote, replyInput] { replyContent.addArrangedSubview(view) }
        for section in [credentialContent, replyContent] { section.orientation = .vertical; section.alignment = .leading; section.spacing = 12 }
        replyContent.isHidden = true
        let stack = FlippedStack(views: [heading, destination, mode, credentialContent, replyContent, message]); stack.orientation = .vertical; stack.alignment = .leading; stack.spacing = 16
        message.textColor = .secondaryLabelColor; message.font = .systemFont(ofSize: 12)
        let scroll = NSScrollView(); scroll.contentView = FlippedClip(); scroll.documentView = stack; scroll.hasVerticalScroller = true; scroll.drawsBackground = false
        let cancel = NSButton(title: "Cancel", target: self, action: #selector(cancel)); cancel.keyEquivalent = "\u{1b}"
        submit.target = self; submit.action = #selector(finish); submit.keyEquivalent = "\r"; submit.keyEquivalentModifierMask = .command
        for v in [scroll, submit, cancel] { v.translatesAutoresizingMaskIntoConstraints = false; content.addSubview(v) }
        stack.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            scroll.topAnchor.constraint(equalTo: content.topAnchor, constant: 24), scroll.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 24), scroll.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -24), scroll.bottomAnchor.constraint(equalTo: submit.topAnchor, constant: -20),
            stack.leadingAnchor.constraint(equalTo: scroll.contentView.leadingAnchor), stack.topAnchor.constraint(equalTo: scroll.contentView.topAnchor), stack.widthAnchor.constraint(equalTo: scroll.widthAnchor, constant: -16),
            submit.bottomAnchor.constraint(equalTo: content.bottomAnchor, constant: -20), submit.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -24), cancel.trailingAnchor.constraint(equalTo: submit.leadingAnchor, constant: -12), cancel.centerYAnchor.constraint(equalTo: submit.centerYAnchor)
        ])
        for view in [heading, destination, credentialContent, replyContent, message] { view.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true }
        note.widthAnchor.constraint(equalTo: credentialContent.widthAnchor).isActive = true
        replyNote.widthAnchor.constraint(equalTo: replyContent.widthAnchor).isActive = true
        replyInput.widthAnchor.constraint(equalTo: replyContent.widthAnchor).isActive = true
        let replyHeight = replyInput.heightAnchor.constraint(equalToConstant: 128); replyHeight.isActive = true
        replyInput.heightChanged = { height in replyHeight.constant = max(128, height) }
        replyInput.changed = { [weak self] in self?.validate() }
        replyInput.submit = { [weak self] in self?.finish() }
        for entry in entries { entry.view.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true; entry.changed = { [weak self] in self?.validate() }; entry.revealed.submit = { [weak self] in self?.finish() } }
        validate()
    }
    func validate() {
        if replying {
            let value = replyInput.stringValue
            let invalid = value.utf8.count > 8192 || value.unicodeScalars.contains { CharacterSet.controlCharacters.contains($0) && $0 != "\n" && $0 != "\t" }
            submit.isEnabled = !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && !invalid
            message.stringValue = invalid ? "Keep your reply under 8 KiB and remove control characters." : "⌘Return sends your reply. Cancel discards it."
            return
        }
        submit.isEnabled = entries.allSatisfy { !$0.value.isEmpty && $0.value.utf8.count <= 65536 && !$0.value.contains("\0") }
        message.stringValue = entries.contains { $0.value.utf8.count > 65536 || $0.value.contains("\0") } ? "Each value must be at most 64 KiB and cannot contain NUL." : "⌘Return submits. Cancel or closing discards all values."
    }
    @objc func changeMode() {
        window.makeFirstResponder(nil)
        credentialContent.isHidden = replying; replyContent.isHidden = !replying
        submit.title = replying ? "Send reply" : "Use credentials"
        validate(); window.contentView?.layoutSubtreeIfNeeded()
        if replying { window.makeFirstResponder(replyInput.text) }
        else if let first = entries.first { window.makeFirstResponder(first.maskedMode ? first.masked : first.revealed.text) }
    }
    func show() { NSApp.setActivationPolicy(.regular); window.center(); window.makeKeyAndOrderFront(nil); NSApp.activate(ignoringOtherApps: true); if let first = entries.first { window.makeFirstResponder(first.maskedMode ? first.masked : first.revealed.text) } }
    @objc func finish() { validate(); guard submit.isEnabled else { return }; complete(replying ? .replied(replyInput.stringValue) : .submitted(entries.map(\.value))) }
    @objc func cancel() { complete(.cancelled) }
    func windowWillClose(_ notification: Notification) { complete(.cancelled) }
    func complete(_ outcome: SecretOutcome) {
        guard let done = completion else { return }; completion = nil; timer?.invalidate(); timer = nil
        window.makeFirstResponder(nil); entries.forEach { $0.clear() }; replyInput.clear(); window.orderOut(nil); done(outcome)
    }
}
final class SecretPrompts {
    var active: [UUID: SecretPrompt] = [:]
    let present: Bool
    init(present: Bool = true) { self.present = present }
    func handle(_ request: Request, _ reply: Reply) {
        guard let form = SecretForm.decode(request) else { reply.send(["task_id":"secret", "status":"rejected"]); return }
        guard active.count < 4 else { reply.send(["task_id":"secret", "status":"busy"]); return }
        let id = UUID()
        let prompt = SecretPrompt(request: request, form: form) { [weak self] outcome in
            self?.active.removeValue(forKey: id)
            switch outcome {
            case .submitted(let values):
                guard let data = try? JSONSerialization.data(withJSONObject: values) else { reply.send(["task_id":"secret", "status":"error"]); return }
                reply.send(["task_id":"secret", "status":"ok", "result":String(decoding:data,as:UTF8.self)])
            case .cancelled: reply.send(["task_id":"secret", "status":"cancelled"])
            case .replied(let text): reply.send(["task_id":"secret", "status":"replied", "result":text])
            case .expired: reply.send(["task_id":"secret", "status":"expired"])
            }
        }
        active[id] = prompt
        let expires = Date().addingTimeInterval(900)
        prompt.timer = Timer.scheduledTimer(withTimeInterval: 0.25, repeats: true) { [weak prompt] _ in
            if !reply.isConnected { prompt?.cancel() }
            else if Date() >= expires { prompt?.complete(.expired) }
        }
        if present { prompt.show() }
    }
}

final class CopyableWindow: NSWindow {
    var copySelection: (() -> Bool)?
    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if handleTextShortcut(event) { return true }
        if event.modifierFlags.intersection([.command, .shift, .control, .option]) == .command {
            switch event.charactersIgnoringModifiers?.lowercased() {
            case "w": performClose(nil); return true
            case "c" where copySelection?() == true: return true
            default: break
            }
        }
        return super.performKeyEquivalent(with: event)
    }
    override func sendEvent(_ event: NSEvent) {
        if event.type == .keyDown && performKeyEquivalent(with: event) { return }
        super.sendEvent(event)
    }
}

final class AgentOverviewWindow: NSWindow {
    var eventAgeSamples: [Double] = []
    override func sendEvent(_ event: NSEvent) {
        if event.type == .leftMouseDown {
            eventAgeSamples.append(max(0, (ProcessInfo.processInfo.systemUptime - event.timestamp) * 1000))
            if eventAgeSamples.count > 60 { eventAgeSamples.removeFirst() }
        }
        super.sendEvent(event)
    }
    var onFind: (() -> Void)?
    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if event.modifierFlags.intersection([.command, .shift, .control, .option]) == .command,
           event.charactersIgnoringModifiers?.lowercased() == "f", let onFind {
            onFind()
            return true
        }
        return super.performKeyEquivalent(with: event)
    }
}

final class AgentControlPanel: NSStackView {
    let status = NSTextField(wrappingLabelWithString: "Connect to manage the saved goal.")
    let objective = NSTextField(wrappingLabelWithString: "")
    let goalButton = NSButton(title: "Re-enable goal", target: nil, action: nil)
    let refreshButton = NSButton(title: "Connect controls", target: nil, action: nil)
    var perform: ((String, [String: Any], @escaping ([String: Any]) -> Void) -> Void)?
    var goalStatus: String?
    var busy = false
    init() {
        super.init(frame: .zero)
        orientation = .vertical; alignment = .leading; spacing = 6
        status.font = .systemFont(ofSize: 11); status.textColor = .secondaryLabelColor; status.maximumNumberOfLines = 3
        objective.font = .systemFont(ofSize: 11); objective.maximumNumberOfLines = 2; objective.isSelectable = true
        goalButton.target = self; goalButton.action = #selector(toggleGoal); goalButton.isEnabled = false
        refreshButton.target = self; refreshButton.action = #selector(connect)
        let actions = NSStackView(views: [goalButton, refreshButton]); actions.orientation = .horizontal; actions.spacing = 8
        for view in [status, objective, actions] { addArrangedSubview(view) }
        for view in [status, objective] { view.widthAnchor.constraint(equalTo: widthAnchor).isActive = true }
    }
    required init?(coder: NSCoder) { nil }
    @objc func connect() { request("inspect") }
    @objc func toggleGoal() { request(goalStatus == "active" ? "disable-goal" : "enable-goal") }
    func request(_ action: String, input: [String: Any] = [:]) {
        guard !busy, let perform else { return }
        busy = true; goalButton.isEnabled = false; refreshButton.isEnabled = false
        status.stringValue = action == "inspect" ? "Checking session connection…" : "Waiting for Codex acknowledgement…"
        status.textColor = .secondaryLabelColor
        perform(action, input) { [weak self] response in
            guard let self else { return }
            self.busy = false; self.refreshButton.isEnabled = true
            self.refreshButton.title = "Refresh controls"
            if response["ok"] as? Bool == true {
                let goal = response["goal"] as? [String: Any]
                self.goalStatus = goal?["status"] as? String
                self.goalButton.title = self.goalStatus == "active" ? "Pause goal" : "Re-enable goal"
                self.goalButton.isEnabled = goal != nil
                self.objective.stringValue = goal?["objective"] as? String ?? "No saved goal in this session."
                self.objective.toolTip = self.objective.stringValue
                self.status.stringValue = "Goal: \(self.goalStatus ?? "none")"
            } else {
                self.status.stringValue = response["error"] as? String ?? "Unable to control this session."
                self.status.textColor = .systemOrange
                self.goalButton.isEnabled = false
            }
        }
    }
}

struct QuickIssueProject: Codable, Equatable {
    let id: String
    let name: String
}

/// Shared semantics with web Quick Add: whole @tokens, quoted names, escaped
/// literal @, exact IDs before names, and only one destination per issue.
enum QuickIssueText {
    struct Mention { let start: Int; let end: Int; let name: String; let closed: Bool }
    static func fold(_ value: String) -> String { value.precomposedStringWithCanonicalMapping.lowercased() }
    static func token(_ c: Character) -> Bool {
        c.unicodeScalars.allSatisfy { CharacterSet.alphanumerics.contains($0) || "_:/.-".unicodeScalars.contains($0) }
    }
    static func preceding(_ c: Character) -> Bool { token(c) && c != ":" && c != "/" || c == "+" || c == "@" }
    static func mentions(_ text: String) -> [Mention] {
        let chars = Array(text); var result: [Mention] = []; var i = 0
        while i < chars.count {
            if chars[i] == "\\", i + 1 < chars.count, chars[i + 1] == "@" { i += 2; continue }
            guard chars[i] == "@", i == 0 || !preceding(chars[i - 1]) else { i += 1; continue }
            let start = i; i += 1; var name = ""; var closed = true
            if i < chars.count, chars[i] == "\"" || chars[i] == "'" {
                let quote = chars[i]; i += 1
                while i < chars.count, chars[i] != quote {
                    if chars[i] == "\\", i + 1 < chars.count, chars[i + 1] == quote || chars[i + 1] == "\\" { i += 1 }
                    name.append(chars[i]); i += 1
                }
                closed = i < chars.count
                if closed { i += 1 }
            } else {
                while i < chars.count, token(chars[i]) { name.append(chars[i]); i += 1 }
                while name.last == "." { name.removeLast(); i -= 1 }
            }
            result.append(Mention(start: start, end: i, name: name, closed: closed))
        }
        return result
    }
    static func parse(_ text: String, projects: [QuickIssueProject], current: QuickIssueProject?) throws -> (title: String, body: String, project: QuickIssueProject) {
        let chars = Array(text); var selected: QuickIssueProject?; var title = ""; var start = 0
        for mention in mentions(text) {
            guard mention.closed else { throw StorageError(description: "Close the quote around the project name.") }
            guard !mention.name.isEmpty else { throw StorageError(description: "Enter a project after @, or use \\@ for literal text.") }
            if mention.end < chars.count, token(chars[mention.end]), chars[mention.end] != "." {
                throw StorageError(description: "Separate the project mention from the title.")
            }
            let exact = projects.filter { $0.id == mention.name }
            let matches = exact.isEmpty ? projects.filter { fold($0.name) == fold(mention.name) || fold($0.id) == fold(mention.name) } : exact
            guard let project = matches.first else { throw StorageError(description: "Unknown project @\(mention.name). Use a known name or full project ID.") }
            guard matches.count == 1 else { throw StorageError(description: "Project @\(mention.name) is ambiguous. Use its full project ID.") }
            guard selected == nil || selected?.id == project.id else { throw StorageError(description: "Use mentions for only one project per issue.") }
            selected = project; title += String(chars[start..<mention.start]); start = mention.end
        }
        title += String(chars[start...]); title = title.replacingOccurrences(of: "\\@", with: "@")
        title = title.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let lines = title.split(separator: "\n", maxSplits: 1, omittingEmptySubsequences: false)
        let body = lines.count > 1 ? String(lines[1]).trimmingCharacters(in: .newlines) : ""
        title = (lines.first.map(String.init) ?? "").split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
        guard !title.isEmpty else { throw StorageError(description: "Enter an issue title.") }
        guard let project = selected ?? current else { throw StorageError(description: "Choose a project with @project.") }
        return (title, body, project)
    }
    static func suggestions(_ projects: [QuickIssueProject], query: String) -> [QuickIssueProject] {
        let q = fold(query)
        func rank(_ p: QuickIssueProject) -> Int { fold(p.name) == q ? 0 : fold(p.name).hasPrefix(q) ? 1 : fold(p.id).hasPrefix(q) ? 2 : 3 }
        return Array(projects.enumerated().filter { fold($0.element.name).contains(q) || fold($0.element.id).contains(q) }.sorted {
            rank($0.element) != rank($1.element) ? rank($0.element) < rank($1.element) : $0.offset < $1.offset
        }.prefix(8).map(\.element))
    }
    static func completion(_ project: QuickIssueProject, projects: [QuickIssueProject]) -> String {
        let matches = projects.filter { fold($0.name) == fold(project.name) || fold($0.id) == fold(project.name) }
        let name = matches.count == 1 && matches[0].id == project.id ? project.name : project.id
        return "@" + (name.allSatisfy(token) && !name.hasSuffix(".") ? name : "\"" + name.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"") + "\"")
    }
}

struct QuickIssueImage {
    let id = UUID().uuidString
    let name: String
    let data: Data
    let thumbnail: NSImage
}

final class QuickIssuePanel: NSPanel {
    var cycleProject: ((Int) -> Void)?
    var commandChanged: ((Bool) -> Void)?
    var toggleBottom: (() -> Void)?
    var submitIssue: (() -> Void)?
    var pasteImage: (() -> Bool)?
    var cancel: (() -> Void)?
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }
    override func cancelOperation(_ sender: Any?) { cancel?() }
    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        let modifiers = event.modifierFlags.intersection([.command, .shift, .control, .option])
        if modifiers == [.command, .option], event.keyCode == 126 || event.keyCode == 125 {
            if (firstResponder as? NSTextView)?.hasMarkedText() != true { cycleProject?(event.keyCode == 126 ? -1 : 1) }
            return true
        }
        // Hey Talk tags its paste/submit events. Physical Return still edits a new line.
        if modifiers.isEmpty, event.keyCode == 36,
           event.cgEvent?.getIntegerValueField(.eventSourceUserData) == 0x48544C4B {
            if (firstResponder as? NSTextView)?.hasMarkedText() != true, !event.isARepeat { submitIssue?() }
            return true
        }
        if event.modifierFlags.intersection([.command, .shift, .control, .option]) == .command,
           event.keyCode == 36 || event.keyCode == 76 {
            if (firstResponder as? NSTextView)?.hasMarkedText() != true, !event.isARepeat { submitIssue?() }
            return true
        }
        if event.modifierFlags.intersection([.command, .shift, .control, .option]) == .command,
           event.charactersIgnoringModifiers?.lowercased() == "v", !event.isARepeat,
           pasteImage?() == true { return true }
        if handleTextShortcut(event) { return true }
        if event.modifierFlags.intersection([.command, .shift, .control, .option]) == [.command, .shift], event.charactersIgnoringModifiers?.lowercased() == "b" {
            if (firstResponder as? NSTextView)?.hasMarkedText() != true, !event.isARepeat { toggleBottom?() }; return true
        }
        return super.performKeyEquivalent(with: event)
    }
    override func sendEvent(_ event: NSEvent) {
        if event.type == .flagsChanged { commandChanged?(event.modifierFlags.contains(.command)) }
        if event.type == .keyDown && performKeyEquivalent(with: event) { return }
        super.sendEvent(event)
    }
}

/// Use the app's native capsule buttons, with shortcuts inside their action.
/// Fixed button widths keep the footer still while Command is held.
final class QuickIssueButton: ActionButton {
    let shortcut: String
    var label: String
    var showsShortcut = false { didSet { refreshTitle() } }
    init(_ label: String, shortcut: String, style: ButtonStyle) {
        self.label = label; self.shortcut = shortcut
        super.init(label, frame: .zero, style: style, action: {})
        controlSize = .large
        refreshTitle()
    }
    required init?(coder: NSCoder) { nil }
    override var isEnabled: Bool { didSet { refreshTitle() } }
    override var state: NSControl.StateValue { didSet { refreshTitle() } }
    func setLabel(_ value: String) { label = value; refreshTitle() }
    func refreshTitle() {
        // A disabled action belongs to the neutral surface, not a faded blue pill.
        bezelColor = style == .primary && isEnabled ? .controlAccentColor : nil
        #if compiler(>=6.2)
        if #available(macOS 26.0, *) { tintProminence = style == .primary && isEnabled ? .primary : .none }
        #endif
        // AppKit chooses text contrast for active, inactive and disabled bezels.
        let value = NSMutableAttributedString(string: state == .on ? "✓ \(label)" : label, attributes: [.font: NSFont.systemFont(ofSize: 12, weight: .medium)])
        if showsShortcut {
            value.append(NSAttributedString(string: "  \(shortcut)", attributes: [.font: NSFont.systemFont(ofSize: 11)]))
        }
        attributedTitle = value
        setAccessibilityLabel(label)
    }
}

struct QuickIssueRequestError: LocalizedError {
    let message: String
    let rejected: Bool
    var errorDescription: String? { message }
}

/// Plain text with a lightweight placeholder; editing and undo remain native.
final class QuickIssueEditor: NSTextView {
    override func paste(_ sender: Any?) { pasteAsPlainText(sender) }
    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        if string.isEmpty {
            ("Issue title… @project to switch" as NSString).draw(at: NSPoint(x: 0, y: textContainerInset.height),
                withAttributes: [.font: font ?? NSFont.systemFont(ofSize: 22), .foregroundColor: NSColor.placeholderTextColor])
        }
    }
}

/// AppKit-only Spotlight panel. All store access goes through the installed Rust
/// CLI, so durable replicas and request-ID retries follow ordinary issue rules.
final class NativeQuickIssue: NSObject, NSTextViewDelegate, NSTableViewDataSource, NSTableViewDelegate, NSWindowDelegate {
    let window = QuickIssuePanel(contentRect: NSRect(x: 0, y: 0, width: 680, height: 142), styleMask: [.borderless], backing: .buffered, defer: false)
    let input = QuickIssueEditor()
    let inputScroll = NSScrollView()
    let context = NSTextField(labelWithString: "Loading projects…")
    let overflowNote = NSTextField(wrappingLabelWithString: "")
    let error = NSTextField(wrappingLabelWithString: "")
    let bottom = QuickIssueButton("Add to bottom", shortcut: "⌘⇧B", style: .secondary)
    let submit = QuickIssueButton("Create", shortcut: "⌘↵", style: .primary)
    let closeButton = NSButton(image: NSImage(systemSymbolName: "xmark", accessibilityDescription: "Close quick add")!, target: nil, action: nil)
    let table = NSTableView()
    let picker = NSScrollView()
    let heading = NSTextField(labelWithString: "Switch project")
    let hint = NSTextField(labelWithString: "↑↓ to browse · Enter or Tab to select")
    let canvas = NSView()
    let footer = NSView()
    let icon = NSImageView()
    let confirmation = NSTextField(labelWithString: "Issue created")
    let progress = NSProgressIndicator()
    let mediaHint = NSTextField(labelWithString: "⌘V Attach image")
    let imageStrip = NSScrollView()
    let imageCanvas = NSView()
    var images: [QuickIssueImage] = []
    // Once creation begins, preserve an immutable snapshot through all retries.
    // The CLI commits the regular task and all its images in one transaction.
    struct MediaSubmission {
        let project: QuickIssueProject
        let arguments: [String]
        let id: String
        let directory: URL
    }
    var mediaSubmission: MediaSubmission?
    var projects: [QuickIssueProject] = []
    var current: QuickIssueProject?
    var matches: [QuickIssueProject] = []
    var mention: QuickIssueText.Mention?
    var ready = false
    var saving = false
    var succeeded = false
    var pending: (key: [String], id: String)?
    var generation = 0
    let present: Bool
    let preferences: UserDefaults
    var cli: String?
    var runner: (([String], @escaping (Result<Data, Error>) -> Void) -> Void)?
    var voiceRunner: ((String, @escaping (Result<Data, Error>) -> Void) -> Void)?
    var voiceBusy = false
    var voiceOnOpen = false
    private var selectionObserver: NSObjectProtocol?
    init(present: Bool = true, preferences: UserDefaults = .standard) {
        self.present = present; self.preferences = preferences
        super.init()
        window.title = "Quick add issue · Hey Boss"; window.delegate = self
        window.isReleasedWhenClosed = false; window.level = .floating
        window.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        window.backgroundColor = .clear; window.isOpaque = false; window.hasShadow = true
        // Reuse the notification surface, including its outer layer clipping:
        // clipping only a blur view leaves the window's backing corners visible.
        let material = Surface(frame: window.contentLayoutRect)
        window.contentView = material
        canvas.frame = material.content.bounds; canvas.autoresizingMask = [.width, .height]; material.content.addSubview(canvas)
        icon.image = NSImage(systemSymbolName: "circle.dashed", accessibilityDescription: "Issue"); icon.contentTintColor = .controlAccentColor
        input.drawsBackground = false; input.font = .systemFont(ofSize: 22); input.delegate = self
        input.textColor = .labelColor; input.insertionPointColor = .labelColor
        input.isRichText = false; input.importsGraphics = false; input.allowsUndo = true
        input.isAutomaticQuoteSubstitutionEnabled = false; input.isAutomaticDashSubstitutionEnabled = false
        input.isHorizontallyResizable = false; input.isVerticallyResizable = true
        input.minSize = .zero; input.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        input.textContainerInset = NSSize(width: 0, height: 3)
        input.textContainer?.lineFragmentPadding = 0; input.textContainer?.widthTracksTextView = true
        input.setAccessibilityLabel("Issue title and description")
        input.setAccessibilityHelp("First line is the title. Enter adds a line; Command Enter creates the issue.")
        inputScroll.documentView = input; inputScroll.drawsBackground = false
        inputScroll.hasVerticalScroller = true; inputScroll.autohidesScrollers = true; inputScroll.scrollerStyle = .overlay
        inputScroll.automaticallyAdjustsContentInsets = false
        closeButton.bezelStyle = .circular; closeButton.controlSize = .small; closeButton.imageScaling = .scaleProportionallyDown
        closeButton.target = self; closeButton.action = #selector(dismiss)
        closeButton.toolTip = "Close quick add (Esc)"
        context.font = .systemFont(ofSize: 12); context.textColor = .secondaryLabelColor; context.lineBreakMode = .byTruncatingMiddle
        context.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        overflowNote.font = .systemFont(ofSize: 12); overflowNote.textColor = .secondaryLabelColor
        bottom.setButtonType(.pushOnPushOff)
        bottom.invoke = { [weak self] in self?.bottom.refreshTitle() }
        bottom.font = .systemFont(ofSize: 12); bottom.toolTip = "Toggle add to bottom (⌘⇧B)"
        bottom.setAccessibilityLabel("Add issue to bottom of queue")
        submit.font = .systemFont(ofSize: 13, weight: .semibold); submit.target = self; submit.action = #selector(create); submit.isEnabled = false
        submit.toolTip = "Create issue (⌘Enter)"
        confirmation.font = .systemFont(ofSize: 22, weight: .medium); confirmation.isHidden = true
        progress.style = .spinning; progress.controlSize = .small; progress.isDisplayedWhenStopped = false
        progress.setAccessibilityLabel("Quick Add is loading")
        error.font = .systemFont(ofSize: 12); error.textColor = .systemOrange; error.maximumNumberOfLines = 3
        heading.font = .systemFont(ofSize: 12, weight: .semibold); heading.textColor = .secondaryLabelColor
        hint.font = .systemFont(ofSize: 11); hint.textColor = .tertiaryLabelColor
        let column = NSTableColumn(identifier: .init("project")); table.addTableColumn(column); table.headerView = nil
        table.rowHeight = 60; table.intercellSpacing = NSSize(width: 0, height: 4); table.backgroundColor = .clear
        table.dataSource = self; table.delegate = self; table.target = self; table.action = #selector(chooseProject)
        table.setAccessibilityLabel("Matching projects"); table.selectionHighlightStyle = .regular
        picker.documentView = table; picker.hasVerticalScroller = true; picker.drawsBackground = false
        mediaHint.font = .systemFont(ofSize: 11); mediaHint.textColor = .secondaryLabelColor
        imageStrip.documentView = imageCanvas; imageStrip.hasHorizontalScroller = true; imageStrip.drawsBackground = false
        imageStrip.setAccessibilityLabel("Attached images")
        for view in [icon, inputScroll, confirmation, closeButton, heading, picker, hint, error, overflowNote, footer, mediaHint, imageStrip] { canvas.addSubview(view) }
        for view in [progress, context, bottom, submit] { footer.addSubview(view) }
        window.commandChanged = { [weak self] held in self?.showShortcuts(held) }
        window.submitIssue = { [weak self] in self?.create() }
        window.cycleProject = { [weak self] in self?.cycleProject($0) }
        window.pasteImage = { [weak self] in self?.pasteImages(.general) ?? false }
        window.cancel = { [weak self] in self?.dismiss() }
        window.toggleBottom = { [weak self] in guard let self, !self.saving, self.mediaSubmission == nil else { return }; self.bottom.state = self.bottom.state == .on ? .off : .on }
        selectionObserver = NotificationCenter.default.addObserver(forName: NSTextView.didChangeSelectionNotification, object: nil, queue: .main) { [weak self] notice in
            guard let self, let editor = notice.object as? NSTextView, editor === self.input else { return }
            self.updatePicker()
        }
        layout()
    }
    deinit {
        if let selectionObserver { NotificationCenter.default.removeObserver(selectionObserver) }
        if let mediaSubmission { try? FileManager.default.removeItem(at: mediaSubmission.directory) }
    }
    func layout() {
        let width = window.frame.width
        let expanded = !matches.isEmpty || mention != nil
        let errorHeight: CGFloat = error.stringValue.isEmpty ? 0 : 56
        let overflowHeight: CGFloat = overflowNote.stringValue.isEmpty || saving || succeeded ? 0 : 36
        let mediaHeight: CGFloat = succeeded ? 0 : 24 + (images.isEmpty ? 0 : 100)
        let bounds = window.screen?.visibleFrame ?? NSScreen.main?.visibleFrame
        let available = (bounds?.height ?? 900) - 24
        let chrome = 142 + (expanded ? 68 : 0) + errorHeight + overflowHeight + mediaHeight
        let rows = min(matches.count, 5, max(1, Int((available - chrome - 96) / 64)))
        let listHeight = expanded ? CGFloat(rows) * 64 : 0
        let editorWidth = width - 118
        input.setFrameSize(NSSize(width: editorWidth, height: input.frame.height))
        input.textContainer?.containerSize = NSSize(width: editorWidth, height: .greatestFiniteMagnitude)
        let manager = input.layoutManager!
        manager.ensureLayout(for: input.textContainer!)
        let textHeight = ceil(max(manager.usedRect(for: input.textContainer!).maxY, manager.extraLineFragmentRect.maxY) + 6)
        let editorHeight = succeeded ? 34 : min(max(34, textHeight), min(240, max(34, available - chrome - listHeight + 34)))
        let growth = editorHeight - 34
        let height = chrome + listHeight + growth
        var frame = window.frame; frame.origin.y += frame.height - height; frame.size.height = height
        if present, let bounds { frame.origin.y = max(bounds.minY + 12, min(frame.origin.y, bounds.maxY - height - 12)) }
        window.setFrame(frame, display: present)
        canvas.layoutSubtreeIfNeeded()
        inputScroll.frame = NSRect(x: 60, y: height - 34 - editorHeight, width: editorWidth, height: editorHeight)
        input.setFrameSize(NSSize(width: editorWidth, height: max(editorHeight, textHeight)))
        if textHeight <= editorHeight { inputScroll.contentView.scroll(to: .zero) }
        input.needsDisplay = true
        confirmation.frame = NSRect(x: 60, y: height - 68, width: editorWidth, height: 34)
        icon.frame = NSRect(x: 24, y: height - 61, width: 24, height: 24)
        closeButton.frame = NSRect(x: width - 44, y: height - 60, width: 24, height: 24)
        heading.isHidden = !expanded; picker.isHidden = !expanded; hint.isHidden = !expanded
        heading.frame = NSRect(x: 24, y: height - growth - 102, width: width - 48, height: 18)
        picker.frame = NSRect(x: 20, y: height - growth - 110 - listHeight, width: width - 40, height: listHeight)
        table.tableColumns[0].width = width - 40
        hint.frame = NSRect(x: 24, y: 68 + errorHeight + overflowHeight + mediaHeight, width: width - 48, height: 18)
        let mediaY = 68 + errorHeight + overflowHeight
        mediaHint.frame = NSRect(x: 24, y: mediaY, width: width - 48, height: 18)
        imageStrip.frame = NSRect(x: 24, y: mediaY + 22, width: width - 48, height: 96)
        imageCanvas.frame = NSRect(x: 0, y: 0, width: max(width - 48, CGFloat(images.count) * 152), height: 80)
        imageStrip.isHidden = images.isEmpty || succeeded
        overflowNote.isHidden = overflowHeight == 0
        overflowNote.frame = NSRect(x: 24, y: 60 + errorHeight, width: width - 48, height: overflowHeight)
        error.isHidden = errorHeight == 0; error.frame = NSRect(x: 24, y: 60, width: width - 48, height: errorHeight)
        footer.frame = NSRect(x: 0, y: 0, width: width, height: 60)
        let busy = saving || (!ready && error.stringValue.isEmpty)
        progress.frame = NSRect(x: 24, y: 23, width: 16, height: 16)
        let contextX: CGFloat = busy ? 48 : 24
        context.frame = NSRect(x: contextX, y: 22, width: succeeded ? width - contextX - 24 : width - contextX - 310, height: 17)
        bottom.frame = NSRect(x: width - 302, y: 14, width: 162, height: 32)
        submit.frame = NSRect(x: width - 132, y: 14, width: 108, height: 32)
    }
    func showShortcuts(_ held: Bool) {
        bottom.showsShortcut = held; submit.showsShortcut = held
    }
    func open(cli: String?, voice: Bool = false) {
        self.cli = cli
        if voice { voiceOnOpen = true }
        showShortcuts(NSEvent.modifierFlags.contains(.command))
        func bringForward() {
            guard present else { return }
            window.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
            if !saving { window.makeFirstResponder(input) }
        }
        if window.isVisible {
            if succeeded { generation += 1; succeeded = false; changed() }
            bringForward()
            if voice, ready {
                voiceOnOpen = false
                if current == nil, let first = projects.first { selectProject(first); changed() }
                toggleVoice()
            }; return
        }
        generation += 1; let sequence = generation
        ready = false; succeeded = false; error.stringValue = ""; overflowNote.stringValue = ""; context.stringValue = "Loading projects…"; matches = []; mention = nil; updateEnabled(); layout()
        let screen = NSScreen.screens.first { NSMouseInRect(NSEvent.mouseLocation, $0.frame, false) } ?? NSScreen.main
        if let bounds = screen?.visibleFrame {
            let width = min(680, bounds.width - 48); window.setContentSize(NSSize(width: width, height: window.frame.height)); layout()
            window.setFrameOrigin(NSPoint(x: bounds.midX - width / 2, y: bounds.maxY - bounds.height * 0.28 - window.frame.height))
        }
        bringForward()
        request(["projects", "--all", "--json"]) { [weak self] result in
            guard let self, sequence == self.generation else { return }
            do {
                let data = try result.get()
                struct Bootstrap: Decodable { let projects: [QuickIssueProject] }
                self.projects = try JSONDecoder().decode(Bootstrap.self, from: data).projects
                let uses = self.preferences.dictionary(forKey: "quickIssueProjectUses") as? [String: Int] ?? [:]
                self.projects.sort {
                    let a = uses[$0.id, default: 0], b = uses[$1.id, default: 0]
                    return a != b ? a > b : $0.name == $1.name ? $0.id < $1.id : $0.name.localizedStandardCompare($1.name) == .orderedAscending
                }
                self.current = self.projects.first { $0.name == self.preferences.string(forKey: "quickIssueProject") || $0.id == self.preferences.string(forKey: "quickIssueProject") }
                // Never derive the destination from the daemon's working directory.
                self.ready = true; self.changed()
                if self.voiceOnOpen {
                    self.voiceOnOpen = false
                    if self.current == nil, let first = self.projects.first { self.selectProject(first); self.changed() }
                    self.toggleVoice("start")
                }
            } catch { self.context.stringValue = "Unable to load projects · close and retry"; self.fail(error.localizedDescription) }
        }
    }
    func selectProject(_ project: QuickIssueProject) {
        current = project; preferences.set(project.id, forKey: "quickIssueProject")
    }
    func cycleProject(_ delta: Int) {
        guard ready, !saving, !succeeded, mediaSubmission == nil, !projects.isEmpty, !input.hasMarkedText() else { return }
        let parsed = try? QuickIssueText.parse(input.string, projects: projects, current: current)
        let index = projects.firstIndex { $0.id == (parsed?.project ?? current)?.id }
        let next = index.map { ($0 + delta + projects.count) % projects.count } ?? 0
        let project = projects[next]
        // Keep typed destinations consistent with the controller without rewriting the draft.
        if parsed != nil {
            var chars = Array(input.string)
            for mention in QuickIssueText.mentions(input.string).reversed() {
                chars.replaceSubrange(mention.start..<mention.end, with: QuickIssueText.completion(project, projects: projects))
            }
            if input.string != String(chars) { input.string = String(chars) }
        }
        selectProject(project); changed()
        NSAccessibility.post(element: context, notification: .announcementRequested, userInfo: [.announcement: context.stringValue, .priority: NSAccessibilityPriorityLevel.high.rawValue])
    }
    func toggleVoice(_ command: String = "toggle") {
        guard ready, current != nil, !saving, !succeeded, mediaSubmission == nil, !voiceBusy,
              !present || window.isKeyWindow else { return }
        voiceBusy = true
        let sequence = generation
        let reply: (Result<Data, Error>) -> Void = { [weak self] result in
            guard let self else { return }
            self.voiceBusy = false
            guard sequence == self.generation, !self.succeeded else { return }
            do {
                let data = try result.get()
                let value = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
                guard value?["ok"] as? Bool == true else {
                    throw StorageError(description: value?["error"] as? String ?? "Could not control dictation. Check Hey Talk; your draft is kept.")
                }
            } catch { self.fail(error.localizedDescription) }
        }
        if let voiceRunner { voiceRunner(command, reply); return }
        DispatchQueue.global(qos: .userInitiated).async {
            let paths = [FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".local/bin/hey-talk").path,
                         "/Applications/Hey Talk.app/Contents/MacOS/hey-talk"]
            guard let path = paths.first(where: { FileManager.default.isExecutableFile(atPath: $0) }) else {
                onMain { reply(.failure(StorageError(description: "Install Hey Talk to record. You can still type your issue."))) }; return
            }
            let process = Process(); process.executableURL = URL(fileURLWithPath: path)
            process.arguments = [command, "--submit", "--json"]
            let pipe = Pipe(); process.standardOutput = pipe; process.standardError = pipe
            defer { try? pipe.fileHandleForReading.close() }
            do {
                try process.run()
                let data = try readScannerOutput(pipe.fileHandleForReading); process.waitUntilExit()
                if process.terminationStatus != 0 {
                    throw StorageError(description: String(data: data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? "Could not control dictation. Check Hey Talk.")
                }
                onMain { reply(.success(data)) }
            } catch { onMain { reply(.failure(error)) } }
        }
    }
    func updateEnabled() {
        let editable = !saving && !succeeded && mediaSubmission == nil
        input.isEditable = editable; bottom.isEnabled = editable; closeButton.isEnabled = !saving
        mediaHint.isHidden = succeeded
        for button in imageCanvas.subviews.compactMap({ $0 as? NSButton }) { button.isEnabled = editable }
        input.isHidden = succeeded; inputScroll.isHidden = succeeded; confirmation.isHidden = !succeeded
        bottom.isHidden = succeeded; submit.isHidden = succeeded
        submit.setLabel(saving ? "Creating…" : mediaSubmission == nil ? "Create" : "Retry")
        icon.image = NSImage(systemSymbolName: succeeded ? "checkmark.circle.fill" : "circle.dashed", accessibilityDescription: succeeded ? "Issue created" : "Issue")
        icon.contentTintColor = succeeded ? .systemGreen : .controlAccentColor
        if saving || (!ready && error.stringValue.isEmpty) { progress.startAnimation(nil) } else { progress.stopAnimation(nil) }
        submit.isEnabled = ready && !saving && !succeeded && !input.string.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }
    func fail(_ message: String) {
        error.stringValue = message
        if ready { context.stringValue = images.isEmpty ? "Your text is kept" : "Your text and images are kept" }
        updateEnabled(); layout()
    }
    func changed() {
        succeeded = false
        overflowNote.stringValue = ""
        error.stringValue = ""; updateEnabled()
        if ready {
            if let value = try? QuickIssueText.parse(input.string, projects: projects, current: current) {
                showDestination(value.project)
                if value.title.utf8.count > 512 { overflowNote.stringValue = "Long title · Extra text will move to the description." }
            }
            else if let current { showDestination(current) }
            else { context.stringValue = "@project to choose a project"; context.toolTip = context.stringValue }
        }
        updatePicker()
    }
    func showDestination(_ project: QuickIssueProject) {
        let value = NSMutableAttributedString(string: "Create in ", attributes: [.font: NSFont.systemFont(ofSize: 12), .foregroundColor: NSColor.secondaryLabelColor])
        value.append(NSAttributedString(string: project.name, attributes: [.font: NSFont.systemFont(ofSize: 12, weight: .bold), .foregroundColor: NSColor.labelColor]))
        context.attributedStringValue = value
        context.toolTip = "Create in \(project.name) · @project or ⌘⌥↑↓ to switch · Most-used projects first"
    }
    func textDidChange(_ obj: Notification) { changed(); input.scrollRangeToVisible(input.selectedRange()) }
    func updatePicker() {
        matches = []; mention = nil
        let editor = input
        if ready && !saving && mediaSubmission == nil, !editor.hasMarkedText(), editor.selectedRange().length == 0 {
            let ns = input.string as NSString
            let caret = ns.substring(to: min(editor.selectedRange().location, ns.length)).count
            if let active = QuickIssueText.mentions(input.string).first(where: {
                let quote = Array(input.string)[$0.start + 1..<$0.end].first
                return caret > $0.start && caret <= $0.end && !((quote == "\"" || quote == "'") && $0.closed && caret == $0.end)
            }) {
                mention = active
                let chars = Array(input.string)
                var query = String(chars[(active.start + 1)..<min(caret, active.end)])
                if query.first == "\"" || query.first == "'" { query.removeFirst() }
                matches = QuickIssueText.suggestions(projects, query: query)
                hint.stringValue = matches.isEmpty ? "No matching projects · try a name or full ID" : "↑↓ to browse · Enter or Tab to select"
            }
        }
        table.reloadData(); if !matches.isEmpty { table.selectRowIndexes(IndexSet(integer: 0), byExtendingSelection: false) }; layout()
    }
    func numberOfRows(in tableView: NSTableView) -> Int { matches.count }
    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        guard matches.indices.contains(row) else { return nil }
        let project = matches[row]; let view = NSTableCellView()
        let symbol = NSTextField(labelWithString: "@"); symbol.font = .systemFont(ofSize: 22, weight: .medium); symbol.textColor = .controlAccentColor
        let name = NSTextField(labelWithString: project.name + (project.id == current?.id ? "   · Current" : "")); name.font = .systemFont(ofSize: 13, weight: .semibold)
        let id = NSTextField(labelWithString: "Project name"); id.font = .systemFont(ofSize: 11); id.textColor = .secondaryLabelColor
        for label in [name, id] { label.lineBreakMode = .byTruncatingMiddle }
        symbol.frame = NSRect(x: 12, y: 15, width: 28, height: 28)
        name.frame = NSRect(x: 52, y: 32, width: window.frame.width - 112, height: 18)
        id.frame = NSRect(x: 52, y: 12, width: window.frame.width - 112, height: 16)
        for label in [symbol, name, id] { view.addSubview(label) }; view.textField = name; return view
    }
    @objc func chooseProject() {
        guard let mention, matches.indices.contains(table.selectedRow), !saving else { return }
        let project = matches[table.selectedRow]; let chars = Array(input.string)
        selectProject(project)
        let suffix = String(chars[mention.end...]); let completion = QuickIssueText.completion(project, projects: projects)
        let space = suffix.isEmpty || suffix.first.map(QuickIssueText.token) == true ? " " : ""
        let prefix = String(chars[..<mention.start]) + completion + space
        input.string = prefix + suffix; window.makeFirstResponder(input)
        input.setSelectedRange(NSRange(location: prefix.utf16.count + (suffix.first?.isWhitespace == true ? 1 : 0), length: 0))
        changed()
    }
    func textView(_ textView: NSTextView, doCommandBy command: Selector) -> Bool {
        guard !textView.hasMarkedText() else { return false }
        if NSApp.currentEvent?.isARepeat == true && command == #selector(NSResponder.insertNewline(_:)) { return true }
        if command == #selector(NSResponder.cancelOperation(_:)) {
            if mention != nil { matches = []; mention = nil; layout() } else { dismiss() }; return true
        }
        if command == #selector(NSResponder.moveDown(_:)) || command == #selector(NSResponder.moveUp(_:)), !matches.isEmpty {
            let delta = command == #selector(NSResponder.moveDown(_:)) ? 1 : -1
            let row = (max(0, table.selectedRow) + delta + matches.count) % matches.count
            table.selectRowIndexes(IndexSet(integer: row), byExtendingSelection: false); table.scrollRowToVisible(row); return true
        }
        if command == #selector(NSResponder.insertNewline(_:)), !matches.isEmpty { chooseProject(); return true }
        if command == #selector(NSResponder.insertTab(_:)), !matches.isEmpty { chooseProject(); return true }
        return false
    }
    @discardableResult func pasteImages(_ board: NSPasteboard) -> Bool {
        guard !saving, !succeeded, mediaSubmission == nil else { return false }
        guard ArtifactImageInput.containsImages(board) else { return false }
        do {
            let inputs = ArtifactImageInput.read(board)
            guard !inputs.isEmpty, images.count + inputs.count <= 8 else { throw StorageError(description: "Attach up to 8 images per issue.") }
            let added = try inputs.map { input -> QuickIssueImage in
                let value = try input.contents()
                guard let source = CGImageSourceCreateWithData(value.data as CFData, nil),
                      let thumbnail = CGImageSourceCreateThumbnailAtIndex(source, 0, [kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceThumbnailMaxPixelSize: 280, kCGImageSourceCreateThumbnailWithTransform: true] as CFDictionary) else { throw StorageError(description: "Could not preview this image.") }
                return QuickIssueImage(name: value.name, data: value.data, thumbnail: NSImage(cgImage: thumbnail, size: .zero))
            }
            guard (images + added).reduce(0, { $0 + $1.data.count }) <= 10 * 1024 * 1024 else {
                throw StorageError(description: "Images can total up to 10 MiB. Remove an image or choose smaller files.")
            }
            images += added; rebuildImages(); changed()
        } catch { fail(error.localizedDescription) }
        return true
    }
    func rebuildImages() {
        imageCanvas.subviews.forEach { $0.removeFromSuperview() }
        for (index, image) in images.enumerated() {
            let x = CGFloat(index) * 152
            let preview = NSImageView(frame: NSRect(x: x, y: 22, width: 140, height: 58))
            preview.image = image.thumbnail; preview.imageScaling = .scaleProportionallyUpOrDown
            preview.wantsLayer = true; preview.layer?.backgroundColor = NSColor.quaternaryLabelColor.cgColor; preview.layer?.cornerRadius = 8
            preview.setAccessibilityLabel(image.name)
            let name = NSTextField(labelWithString: image.name); name.font = .systemFont(ofSize: 10); name.lineBreakMode = .byTruncatingMiddle
            name.frame = NSRect(x: x, y: 2, width: 116, height: 16); name.toolTip = image.name
            let remove = NSButton(image: NSImage(systemSymbolName: "xmark.circle.fill", accessibilityDescription: "Remove \(image.name)")!, target: self, action: #selector(removeImage(_:)))
            remove.tag = index; remove.isBordered = false; remove.frame = NSRect(x: x + 118, y: 0, width: 22, height: 20)
            remove.toolTip = "Remove \(image.name)"
            for view in [preview, name, remove] { imageCanvas.addSubview(view) }
        }
    }
    @objc func removeImage(_ sender: NSButton) {
        guard !saving, mediaSubmission == nil, images.indices.contains(sender.tag) else { return }
        images.remove(at: sender.tag); rebuildImages(); changed()
    }
    @objc func dismiss() {
        guard !saving else { return }
        voiceOnOpen = false
        showShortcuts(false)
        updateEnabled()
        generation += 1; window.orderOut(nil)
    }
    func windowDidResignKey(_ notification: Notification) {
        showShortcuts(false)
        if !saving { dismiss() }
    }
    @objc func create() {
        guard ready, !saving, !succeeded, !input.hasMarkedText() else { return }
        if mediaSubmission != nil { saveMedia(); return }
        do {
            let parsed = try QuickIssueText.parse(input.string, projects: projects, current: current)
            var args = ["create", "--json", "--agent", "human:boss", "--project", parsed.project.name, "--title", parsed.title]
            if !parsed.body.isEmpty { args += ["--body", parsed.body] }
            args.append(bottom.state == .on ? "--at-bottom" : "--at-top")
            if !images.isEmpty {
                let directory = FileManager.default.temporaryDirectory.appendingPathComponent("hb-quick-images-" + UUID().uuidString)
                try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
                do {
                    for image in images {
                        let folder = directory.appendingPathComponent(image.id)
                        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
                        try image.data.write(to: folder.appendingPathComponent(image.name), options: .atomic)
                        args += ["--attachment", folder.appendingPathComponent(image.name).path]
                    }
                } catch { try? FileManager.default.removeItem(at: directory); throw error }
                mediaSubmission = MediaSubmission(project: parsed.project, arguments: args, id: UUID().uuidString, directory: directory)
                saveMedia(); return
            }
            if pending?.key != args { pending = (args, UUID().uuidString) }
            let requestID = pending!.id; saving = true; error.stringValue = ""; context.stringValue = "Creating in \(parsed.project.name)…"
            matches = []; mention = nil; updateEnabled(); layout()
            request(args + ["--request-id", requestID]) { [weak self] result in
                guard let self else { return }
                self.saving = false
                do {
                    let data = try result.get()
                    guard let value = try JSONSerialization.jsonObject(with: data) as? [String: Any], let issue = value["issue"] as? [String: Any], let number = issue["number"] as? Int else { throw StorageError(description: "Could not confirm the task. Retry to check the same submission.") }
                    self.complete(number: number, project: parsed.project)
                } catch { self.fail(error.localizedDescription) }
            }
        } catch { fail(error.localizedDescription) }
    }
    func saveMedia() {
        guard let saved = mediaSubmission else { return }
        saving = true; error.stringValue = ""; matches = []; mention = nil
        context.stringValue = "Saving task and images…"
        updateEnabled(); layout()
        request(saved.arguments + ["--request-id", saved.id]) { [weak self] result in
            guard let self else { return }
            self.saving = false
            do {
                let data = try result.get()
                guard let value = try JSONSerialization.jsonObject(with: data) as? [String: Any],
                      let issue = value["issue"] as? [String: Any], let number = issue["number"] as? Int else {
                    throw StorageError(description: "Could not confirm the task. Retry to check the same submission.")
                }
                try? FileManager.default.removeItem(at: saved.directory)
                self.mediaSubmission = nil; self.images = []; self.rebuildImages()
                self.complete(number: number, project: saved.project)
            } catch {
                if (error as? QuickIssueRequestError)?.rejected == true {
                    try? FileManager.default.removeItem(at: saved.directory)
                    self.mediaSubmission = nil
                    self.fail(error.localizedDescription + " Nothing was created. You can edit and try again.")
                    if self.present { self.window.makeFirstResponder(self.input) }
                } else {
                    self.fail("Couldn’t confirm the save. Retry safely; your task won’t be duplicated.")
                    self.error.toolTip = error.localizedDescription
                }
            }
        }
    }
    func complete(number: Int, project: QuickIssueProject) {
        selectProject(project)
        var uses = preferences.dictionary(forKey: "quickIssueProjectUses") as? [String: Int] ?? [:]
        uses[project.id, default: 0] += 1; preferences.set(uses, forKey: "quickIssueProjectUses")
        pending = nil; input.string = ""; input.undoManager?.removeAllActions(); bottom.state = .off; succeeded = true
        context.stringValue = "Created #\(number) in \(project.name)"; updateEnabled(); layout(); window.makeFirstResponder(nil)
        NSAccessibility.post(element: confirmation, notification: .announcementRequested, userInfo: [.announcement: context.stringValue, .priority: NSAccessibilityPriorityLevel.high.rawValue])
        let sequence = generation
        if present { DispatchQueue.main.asyncAfter(deadline: .now() + 1.8) { [weak self] in
            guard let self, sequence == self.generation, self.succeeded, !self.saving else { return }; self.dismiss()
        } }
    }
    func request(_ args: [String], completion: @escaping (Result<Data, Error>) -> Void) {
        if let runner { runner(args, completion); return }
        let candidates = [cli, ProcessInfo.processInfo.environment["HEY_BOSS_CLI_PATH"], "/opt/homebrew/bin/hey-boss", "/usr/local/bin/hey-boss"].compactMap { $0 }
        guard let path = candidates.first(where: { FileManager.default.isExecutableFile(atPath: $0) }) else { completion(.failure(StorageError(description: "Install the updated hey-boss CLI."))); return }
        DispatchQueue.global(qos: .userInitiated).async {
            let process = Process(); process.executableURL = URL(fileURLWithPath: path)
            process.arguments = args.first == "attachment" ? args : ["issue"] + args
            // Home-directory reads do not register a phantom project.
            process.currentDirectoryURL = FileManager.default.homeDirectoryForCurrentUser
            var env = ProcessInfo.processInfo.environment
            // A desktop action belongs to Boss and this device, not an agent's
            // inherited worker session or an accidentally configured SSH host.
            for key in ["HEY_BOSS_ISSUE_HOST", "HEY_BOSS_ISSUE_PROJECT", "HEY_BOSS_AGENT_ID", "CODEX_THREAD_ID"] { env.removeValue(forKey: key) }
            process.environment = env
            let pipe = Pipe(); process.standardOutput = pipe; process.standardError = pipe
            defer { try? pipe.fileHandleForReading.close() }
            do {
                try process.run()
                DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 15) { if process.isRunning { process.terminate(); DispatchQueue.global().asyncAfter(deadline: .now() + 2) { if process.isRunning { Darwin.kill(process.processIdentifier, SIGKILL) } } } }
                let data = try readScannerOutput(pipe.fileHandleForReading); process.waitUntilExit()
                guard process.terminationStatus == 0 else {
                    let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
                    let detail = (json?["error"] as? [String: Any])?["message"] as? String
                    let code = (json?["error"] as? [String: Any])?["code"] as? String
                    throw QuickIssueRequestError(message: detail ?? "Could not save the task. Please try again.", rejected: ["invalid_input", "not_found"].contains(code ?? ""))
                }
                onMain { completion(.success(data)) }
            } catch { if process.isRunning { process.terminate() }; onMain { completion(.failure(error)) } }
        }
    }
}

final class GlobalShortcut {
    private var hotKey: EventHotKeyRef?
    private var handler: EventHandlerRef?
    private let signature: OSType
    let open: () -> Void
    init(key: Int, modifiers: Int, signature: OSType, open: @escaping () -> Void) {
        self.signature = signature; self.open = open
        var event = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
        let context = Unmanaged.passUnretained(self).toOpaque()
        let installed = InstallEventHandler(GetApplicationEventTarget(), { _, event, context in
            guard let event, let context else { return OSStatus(eventNotHandledErr) }
            let shortcut = Unmanaged<GlobalShortcut>.fromOpaque(context).takeUnretainedValue()
            var identity = EventHotKeyID()
            guard GetEventParameter(event, EventParamName(kEventParamDirectObject), EventParamType(typeEventHotKeyID), nil, MemoryLayout<EventHotKeyID>.size, nil, &identity) == noErr,
                  identity.signature == shortcut.signature, identity.id == 1 else { return OSStatus(eventNotHandledErr) }
            shortcut.open()
            return noErr
        }, 1, &event, context, &handler)
        guard installed == noErr else { NSLog("Hey Boss global shortcut handler unavailable (%d).", installed); return }
        let status = RegisterEventHotKey(UInt32(key), UInt32(modifiers), EventHotKeyID(signature: signature, id: 1), GetApplicationEventTarget(), 0, &hotKey)
        if status != noErr { NSLog("Hey Boss global shortcut unavailable (%d).", status) }
    }
    deinit {
        if let hotKey { UnregisterEventHotKey(hotKey) }
        if let handler { RemoveEventHandler(handler) }
    }
}

/// Opens the normal browser, reusing or starting the local issue service.
final class IssuesLauncher {
    enum Page: String {
        case issues = "/#view=issues"
        case inbox = "/#view=inbox"
        case quickIssue = "/#quick-issue=1"
    }
    let url = URL(string: "http://hey-boss.test/")!
    var destination = URL(string: "http://hey-boss.test/")!
    var launching = false
    var child: Process?
    var openURL: (URL) -> Bool = { NSWorkspace.shared.open($0) }
    var report: (String) -> Void = { message in
        let alert = NSAlert(); alert.messageText = "Could not open Issues"; alert.informativeText = message
        alert.addButton(withTitle: "OK"); NSApp.activate(ignoringOtherApps: true); alert.runModal()
    }
    var probe: (@escaping (Bool) -> Void) -> Void = { done in
        var request = URLRequest(url: URL(string: "http://hey-boss.test/api/bootstrap")!)
        request.timeoutInterval = 3
        request.setValue("close", forHTTPHeaderField: "Connection")
        URLSession.shared.dataTask(with: request) { data, response, _ in
            let value = data.flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }
            let valid = (response as? HTTPURLResponse)?.statusCode == 200 && value?["ok"] as? Bool == true && value?["projects"] is [[String: Any]] && value?["csrf"] is String
            onMain { done(valid) }
        }.resume()
    }
    var start: ((String) throws -> Void)?
    func open(cli: String?, page: Page = .issues) {
        destination = URL(string: page.rawValue, relativeTo: url)!.absoluteURL
        guard !launching else { return }
        launching = true
        probe { [weak self] ready in
            guard let self else { return }
            if ready { self.finish(); return }
            guard let cli, FileManager.default.isExecutableFile(atPath: cli) else { self.fail("Install the updated hey-boss CLI, then try again."); return }
            do {
                if let start = self.start { try start(cli) }
                else {
                    let process = Process()
                    process.executableURL = URL(fileURLWithPath: cli)
                    process.arguments = ["issue", "web", "--port", "4781", "--json"]
                    process.currentDirectoryURL = FileManager.default.homeDirectoryForCurrentUser
                    process.standardOutput = FileHandle.nullDevice
                    process.standardError = FileHandle.standardError
                    try process.run()
                    self.child = process
                }
                self.waitForServer(remaining: 30)
            } catch { self.fail(String(describing: error)) }
        }
    }
    func waitForServer(remaining: Int) {
        probe { [weak self] ready in
            guard let self else { return }
            if ready { self.finish() }
            else if remaining == 0 || self.child.map({ !$0.isRunning }) == true {
                self.fail("The issue service is not available at http://hey-boss.test/. Check the local hostname and port 80 setup in docs/local-http.md.")
            } else { DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) { self.waitForServer(remaining: remaining - 1) } }
        }
    }
    func finish() { launching = false; if !openURL(destination) { report("Open \(destination.absoluteString) in your browser.") } }
    func fail(_ message: String) { launching = false; report(message) }
}

// Subscription data comes only from the proxy's versioned CLI, never OAuth stores.
struct SubscriptionQuotaAccount: Codable, Equatable {
    let provider: String
    let id: String
    var title: String { provider == "codex" ? "Codex" : provider == "claude" ? "Claude" : provider.capitalized }
}
struct SubscriptionQuotaAccounts: Decodable {
    let schema_version: Int
    let accounts: [SubscriptionQuotaAccount]
}
struct SubscriptionQuotaWindow: Codable {
    let id: String?
    let label: String
    let remaining_percent: Double?
    let resets_at: String?
    var remaining: Double? {
        guard let value = remaining_percent, value.isFinite, (0...100).contains(value) else { return nil }
        return value
    }
    var reset: Date? {
        guard let resets_at else { return nil }
        let format = ISO8601DateFormatter()
        if let date = format.date(from: resets_at) { return date }
        format.formatOptions.insert(.withFractionalSeconds)
        return format.date(from: resets_at)
    }
    func resetLabel(now: Date = Date()) -> String {
        guard let reset else { return "Reset time unavailable" }
        let seconds = reset.timeIntervalSince(now)
        guard seconds > 0 else { return "Reset reached · refresh to update" }
        let minutes = max(1, Int(ceil(seconds / 60)))
        if minutes < 60 { return "Resets in \(minutes)m" }
        if minutes < 1440 { return "Resets in \(minutes / 60)h \(minutes % 60)m" }
        return "Resets in \(minutes / 1440)d \((minutes % 1440) / 60)h"
    }
}
struct SubscriptionQuotaReset: Codable {
    let id: String
    let label: String
    let remaining: Int
    let expires_at: String?
    let usable: Bool
    var expiry: Date? {
        guard let expires_at else { return nil }
        let format = ISO8601DateFormatter()
        if let date = format.date(from: expires_at) { return date }
        format.formatOptions.insert(.withFractionalSeconds)
        return format.date(from: expires_at)
    }
    var available: Bool { usable && remaining > 0 && (expires_at == nil || expiry.map { $0 > Date() } == true) }
}
struct SubscriptionQuotaReading: Codable {
    struct ExtraUsage: Codable {
        struct Spend: Codable {
            let used: Double?
            let currency: String
            let period: String

            var monthlyUsed: Double? {
                guard period == "monthly", let used, used.isFinite, used >= 0 else { return nil }
                return used
            }
        }
        let spend: Spend?
    }
    struct Usage: Codable {
        let monthly_on_demand_credits: Double?
        let extra_usage: ExtraUsage?
        let windows: [SubscriptionQuotaWindow]
        let availability_unknown: Bool?
        let resets: [SubscriptionQuotaReset]?
    }
    let schema_version: Int
    let account: SubscriptionQuotaAccount
    var state: String
    let updated_at: Double?
    let data: Usage?
    let error: String?
    func isFresh(now: Double = Date().timeIntervalSince1970) -> Bool {
        guard state == "ok", let updated_at, updated_at.isFinite,
              updated_at <= now + 60, now - updated_at < 300,
              let data, !data.windows.isEmpty, data.availability_unknown != true else { return false }
        return !data.windows.contains { $0.reset.map { $0.timeIntervalSince1970 <= now } ?? false }
    }
}
struct SubscriptionQuotaRow: Codable {
    let account: SubscriptionQuotaAccount
    var reading: SubscriptionQuotaReading?
    var message: String = "Checking quota…"
    var notified: [String: String]? = nil
}
final class QuotaCanvas: NSView {
    override var isFlipped: Bool { true }
}
final class QuotaMeter: NSView {
    let remaining: Double?
    let fresh: Bool
    init(frame: NSRect, remaining: Double?, fresh: Bool) { self.remaining = remaining; self.fresh = fresh; super.init(frame: frame) }
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
    var tint: NSColor {
        guard fresh, let remaining else { return .tertiaryLabelColor }
        return remaining <= 10 ? .systemRed : remaining <= 25 ? .systemOrange : .systemTeal
    }
    override func draw(_ dirtyRect: NSRect) {
        NSColor.quaternaryLabelColor.setFill()
        NSBezierPath(roundedRect: bounds, xRadius: 3, yRadius: 3).fill()
        if let remaining, remaining > 0 {
            tint.setFill()
            NSBezierPath(roundedRect: NSRect(x: 0, y: 0, width: bounds.width * remaining / 100, height: bounds.height), xRadius: 3, yRadius: 3).fill()
        }
    }
}
final class QuotaCard: NSView {
    override var isFlipped: Bool { true }
    override func draw(_ dirtyRect: NSRect) {
        NSColor.controlBackgroundColor.setFill()
        let shape = NSBezierPath(roundedRect: bounds.insetBy(dx: 0.5, dy: 0.5), xRadius: 14, yRadius: 14)
        shape.fill(); NSColor.separatorColor.withAlphaComponent(0.4).setStroke(); shape.stroke()
    }
}
final class SubscriptionQuotaController: NSObject {
    static let cacheURL = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".local/share/hey-boss/subscription-quota.json")
    let cacheURL: URL?
    let content = QuotaCanvas(frame: NSRect(x: 0, y: 0, width: 340, height: 128))
    let scroll = NSScrollView()
    let body = QuotaCanvas()
    let refreshButton = NSButton(title: "", target: nil, action: nil)
    let subtitle = NSTextField(labelWithString: "Subscription quota")
    var cli: String?
    var rows: [SubscriptionQuotaRow] = []
    var message = "Checking subscriptions…"
    var signingIn: SubscriptionQuotaAccount?
    var failedSignIn: SubscriptionQuotaAccount?
    var loading = false
    var resetting = false
    var notifying: Set<String> = []
    var notify: ((String, String, String, @escaping (Bool) -> Void) -> Void)?
    var confirmReset: ((SubscriptionQuotaAccount, SubscriptionQuotaReset) -> Bool)?
    var reportReset: ((String) -> Void)?
    var lastLoaded: Date?
    var timer: Timer?
    var runner: (([String], @escaping (Result<Data, Error>) -> Void) -> Void)?
    let queue: OperationQueue = {
        let queue = OperationQueue(); queue.name = "hey-boss.subscription-quota"; queue.qualityOfService = .userInitiated; queue.maxConcurrentOperationCount = 2; return queue
    }()
    init(cacheURL: URL? = nil) {
        self.cacheURL = cacheURL
        super.init()
        if let cacheURL, let data = try? Data(contentsOf: cacheURL), data.count <= 1024 * 1024,
           let saved = try? JSONDecoder().decode([SubscriptionQuotaRow].self, from: data),
           saved.allSatisfy({ row in row.reading.map { $0.schema_version == 1 && $0.account == row.account } ?? true }) {
            rows = saved.filter { $0.reading != nil }
        }
        subtitle.font = .systemFont(ofSize: 12, weight: .semibold)
        subtitle.textColor = .secondaryLabelColor
        subtitle.frame = NSRect(x: 18, y: 9, width: 250, height: 18)
        content.addSubview(subtitle)
        refreshButton.target = self; refreshButton.action = #selector(refresh)
        refreshButton.bezelStyle = .rounded; refreshButton.isBordered = false
        refreshButton.image = NSImage(systemSymbolName: "arrow.clockwise", accessibilityDescription: "Refresh subscription quota")
        refreshButton.toolTip = "Refresh subscription quota"
        refreshButton.frame = NSRect(x: 298, y: 4, width: 28, height: 28)
        content.addSubview(refreshButton)
        scroll.hasVerticalScroller = true; scroll.autohidesScrollers = true
        scroll.drawsBackground = false; scroll.documentView = body
        content.addSubview(scroll)
        render()
    }
    func label(_ text: String, size: CGFloat = 12, weight: NSFont.Weight = .regular, color: NSColor = .labelColor) -> NSTextField {
        let view = NSTextField(labelWithString: text)
        view.font = .systemFont(ofSize: size, weight: weight); view.textColor = color
        view.lineBreakMode = .byTruncatingTail; view.toolTip = text
        return view
    }
    func open(cli: String?) {
        self.cli = cli
        render() // Re-evaluate freshness and reset times when reopening cached data.
        if lastLoaded.map({ Date().timeIntervalSince($0) < 30 }) != true { refresh() }
        if timer == nil {
            let timer = Timer(timeInterval: 60, repeats: true) { [weak self] _ in self?.refresh() }
            // Native menus use event-tracking mode; updates must arrive while open.
            RunLoop.main.add(timer, forMode: .common)
            self.timer = timer
        }
    }
    func close() {} // Keep the cache warm while the menu is closed.
    deinit { timer?.invalidate() }
    @objc func refresh() {
        guard !loading && !resetting, signingIn == nil else { return }
        loading = true; message = "Checking subscriptions…"; render()
        request(["--accounts"]) { [weak self] result in
            guard let self else { return }
            do {
                let accounts = try JSONDecoder().decode(SubscriptionQuotaAccounts.self, from: result.get())
                guard accounts.schema_version == 1 else { throw StorageError(description: "Unsupported quota schema") }
                var unique: [SubscriptionQuotaAccount] = []
                for account in accounts.accounts where !unique.contains(account) { unique.append(account) }
                self.rows = unique.map { account in self.rows.first { $0.account == account } ?? SubscriptionQuotaRow(account: account) }
                if unique.isEmpty { self.message = "No subscriptions connected"; self.finish(); return }
                self.render()
                var pending = unique.count
                for (index, account) in unique.enumerated() {
                    self.request(["--provider", account.provider, "--account", account.id]) { [weak self] result in
                        guard let self else { return }
                        do {
                            let reading = try JSONDecoder().decode(SubscriptionQuotaReading.self, from: result.get())
                            guard reading.schema_version == 1, reading.account == account else { throw StorageError(description: "Invalid quota account") }
                            if reading.data?.windows.isEmpty != false, ["error", "stale"].contains(reading.state), self.rows[index].reading != nil {
                                self.rows[index].reading?.state = "stale"
                            } else { self.rows[index].reading = reading }
                            self.rows[index].message = ["error", "stale"].contains(reading.state) ? reading.error ?? "Quota unavailable. Try refreshing." : ""
                        } catch { self.rows[index].reading?.state = "stale"; self.rows[index].message = "Quota unavailable. Try refreshing." }
                        pending -= 1
                        if pending == 0 { self.finish() } else { self.render() }
                    }
                }
            } catch {
                for index in self.rows.indices {
                    self.rows[index].reading?.state = "stale"
                    self.rows[index].message = "Could not load subscriptions"
                }
                self.message = "Could not load subscriptions"; self.finish()
            }
        }
    }
    func finish() {
        loading = false; lastLoaded = Date()
        checkNotifications()
        saveCache()
        render()
    }
    func saveCache() {
        if let cacheURL, let data = try? JSONEncoder().encode(rows), data.count <= 1024 * 1024 {
            try? FileManager.default.createDirectory(at: cacheURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            try? data.write(to: cacheURL, options: [.atomic, .completeFileProtectionUnlessOpen])
            try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: cacheURL.path)
        }
    }
    func checkNotifications(now: Double = Date().timeIntervalSince1970) {
        guard let notify else { return }
        for row in rows {
            guard let reading = row.reading, reading.isFresh(now: now) else { continue }
            for limit in reading.data?.windows ?? [] {
                let name = limit.id.map { $0.hasPrefix("limit_") ? limit.label : $0 } ?? limit.label
                if name == "codex_included_limit", reading.data?.windows.contains(where: { $0.id != "codex_included_limit" && $0.remaining == 0 }) == true { continue }
                // Reset estimates can move between polls; they are not new quota periods.
                let period = limit.reset.map { String(Int($0.timeIntervalSince1970)) } ?? "exhausted"
                let key = row.account.provider + "/" + row.account.id + "/" + name
                if let remaining = limit.remaining, remaining > 0,
                   let index = rows.firstIndex(where: { $0.account == row.account }) {
                    rows[index].notified?.removeValue(forKey: name)
                }
                if let previous = row.notified?[name],
                   previous == "exhausted" || (Double(previous).map { $0 > now } ?? false) { continue }
                guard limit.remaining == 0, row.notified?[name] != period, !notifying.contains(key) else { continue }
                notifying.insert(key)
                let receiptPeriod = limit.reset == nil ? String(reading.updated_at ?? now) : period
                let receipt = SHA256.hash(data: Data((key + "/" + receiptPeriod).utf8)).map { String(format: "%02x", $0) }.joined()
                let title = row.account.title + " limit reached"
                let message = row.account.title + " · " + row.account.id + "\n" + limit.label + " is fully used." + (limit.reset.map { " Resets " + $0.formatted(date: .abbreviated, time: .shortened) + "." } ?? "")
                notify(receipt, title, message) { [weak self] success in
                    guard let self else { return }
                    self.notifying.remove(key)
                    if success, let index = self.rows.firstIndex(where: { $0.account == row.account }) {
                        if self.rows[index].notified == nil { self.rows[index].notified = [:] }
                        self.rows[index].notified?[name] = period
                        self.saveCache()
                    }
                }
            }
        }
    }
    func useReset(_ grant: SubscriptionQuotaReset, account: SubscriptionQuotaAccount) {
        guard !loading && !resetting, signingIn == nil, grant.available,
              rows.contains(where: { $0.account == account && $0.reading?.isFresh() == true }) else { return }
        resetting = true; render()
        content.enclosingMenuItem?.menu?.cancelTracking()
        onMain { [weak self] in
            guard let self else { return }
            let confirmed: Bool
            if let confirm = self.confirmReset { confirmed = confirm(account, grant) }
            else {
                let alert = NSAlert()
                alert.messageText = "Use this \(account.title) reset?"
                alert.informativeText = "\(account.id)\n\(grant.label)\n\nThis spends one of your remaining resets and cannot be undone."
                alert.addButton(withTitle: "Cancel"); alert.addButton(withTitle: "Use reset")
                NSApp.activate(ignoringOtherApps: true)
                confirmed = alert.runModal() == .alertSecondButtonReturn
            }
            guard confirmed else { self.resetting = false; self.render(); return }
            self.request(["--provider", account.provider, "--account", account.id, "--reset", grant.id, "--confirm-reset"]) { result in
                struct ResetResult: Decodable { let schema_version: Int; let success: Bool; let message: String }
                let response = try? JSONDecoder().decode(ResetResult.self, from: result.get())
                let message = response?.schema_version == 1 ? response!.message : "Reset could not be confirmed. Refresh usage before trying again."
                if let index = self.rows.firstIndex(where: { $0.account == account }) { self.rows[index].reading?.state = "stale" }
                self.resetting = false; self.refresh()
                if let report = self.reportReset { report(message) }
                else { let alert = NSAlert(); alert.messageText = message; alert.runModal() }
            }
        }
    }
    var executable: String? {
        let paths = [cli, ProcessInfo.processInfo.environment["HEY_BOSS_CLI_PATH"], FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".local/bin/hey-boss").path, "/opt/homebrew/bin/hey-boss", "/usr/local/bin/hey-boss"].compactMap { $0 }
        return paths.first(where: { FileManager.default.isExecutableFile(atPath: $0) })
    }
    func signIn(_ account: SubscriptionQuotaAccount) {
        guard signingIn == nil, !loading && !resetting else { return }
        guard let executable else { failedSignIn = account; render(); return }
        signingIn = account; failedSignIn = nil; render()
        content.enclosingMenuItem?.menu?.cancelTracking()
        queue.addOperation {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: executable)
            process.arguments = ["proxy", "claude-login"] + (account.id == "default" ? [] : ["--account", account.id])
            process.standardOutput = FileHandle.nullDevice; process.standardError = FileHandle.nullDevice
            let success: Bool
            do { try process.run(); process.waitUntilExit(); success = process.terminationStatus == 0 }
            catch { success = false }
            onMain {
                self.signingIn = nil
                if success { self.refresh() }
                else { self.failedSignIn = account; self.render() }
            }
        }
    }
    func request(_ args: [String], completion: @escaping (Result<Data, Error>) -> Void) {
        if let runner { runner(args, completion); return }
        guard let executable else {
            completion(.failure(StorageError(description: "CLI unavailable"))); return
        }
        queue.addOperation {
            let result: Result<Data, Error> = Result {
                let process = Process(); process.executableURL = URL(fileURLWithPath: executable)
                process.arguments = ["proxy", "usage", "--json", "--timeout-seconds", args.contains("--reset") ? "30" : "8"] + args
                process.currentDirectoryURL = FileManager.default.homeDirectoryForCurrentUser
                let pipe = Pipe(); process.standardOutput = pipe; process.standardError = FileHandle.nullDevice
                defer { try? pipe.fileHandleForReading.close() }
                try process.run()
                let timeout = DispatchWorkItem { if process.isRunning { Darwin.kill(process.processIdentifier, SIGKILL) } }
                DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + (args.contains("--reset") ? 35 : 12), execute: timeout)
                defer { timeout.cancel(); if process.isRunning { process.terminate() } }
                let bytes = try readScannerOutput(pipe.fileHandleForReading); process.waitUntilExit()
                // The CLI deliberately exits nonzero for stale/disabled readings;
                // retain their structured state instead of mixing in stderr.
                guard bytes.count <= 1024 * 1024, !bytes.isEmpty else { throw StorageError(description: "Quota unavailable") }
                return bytes
            }
            onMain { completion(result) }
        }
    }
    func render() {
        refreshButton.isEnabled = !loading && !resetting && signingIn == nil
        subtitle.stringValue = "Subscription quota"
        let origin = scroll.contentView.bounds.origin
        body.subviews.forEach { $0.removeFromSuperview() }
        let width: CGFloat = 340, cardWidth: CGFloat = 316
        var y: CGFloat = 0
        if rows.isEmpty {
            let title = label(message, size: 12, weight: .medium, color: .secondaryLabelColor)
            title.frame = NSRect(x: 18, y: 12, width: 304, height: 18); body.addSubview(title)
            let hint = label(loading ? "Your limits will appear here automatically." : message == "No subscriptions connected" ? "Connect a subscription with hey-proxy." : "Refresh to try again.", size: 11, color: .secondaryLabelColor)
            hint.frame = NSRect(x: 18, y: 36, width: 304, height: 18); body.addSubview(hint)
            y = 72
        }
        for row in rows {
            let reading = row.reading
            let fresh = reading?.isFresh() == true
            let windows = reading?.data?.windows ?? []
            let paid = reading?.data?.monthly_on_demand_credits
            let showSpend = reading?.data != nil && reading?.state != "disabled"
            let resets = (reading?.data?.resets ?? []).filter { $0.remaining > 0 && ($0.expiry.map { $0 > Date() } ?? true) }
            let card = QuotaCard(frame: NSRect(x: 12, y: y, width: cardWidth, height: 62 + CGFloat(windows.count) * 60 + CGFloat(resets.count) * 48 + (showSpend ? 24 : 0)))
            body.addSubview(card)
            let accountTitle = row.account.title + (row.account.id == "default" ? "" : " · " + row.account.id)
            let name = label(accountTitle, size: 13, weight: .semibold)
            name.frame = NSRect(x: 12, y: 10, width: cardWidth - 108, height: 19); card.addSubview(name)
            let failed = !loading && !row.message.isEmpty
            let signIn = failed && row.message.contains("authorization rejected") && row.message.contains("claude-login")
            if signIn {
                let button = ActionButton(signingIn == row.account ? "Signing in…" : "Sign in…", frame: NSRect(x: cardWidth - 100, y: 6, width: 88, height: 25), style: .link) { [weak self] in self?.signIn(row.account) }
                button.isEnabled = signingIn == nil && !resetting
                button.toolTip = "Sign in to Claude in your browser"
                card.addSubview(button)
            } else {
                let statusText = failed ? "Refresh failed" : reading == nil ? (loading ? "Checking" : "Unavailable") : fresh ? "Current" : reading?.state == "disabled" ? "Not connected" : windows.isEmpty ? "Unavailable" : "Last known"
                let status = label(statusText, size: 10, weight: .medium, color: failed ? .systemOrange : fresh ? .systemTeal : .secondaryLabelColor)
                if failed { status.toolTip = row.message }
                status.alignment = .right; status.frame = NSRect(x: cardWidth - 96, y: 12, width: 84, height: 16); card.addSubview(status)
            }
            var rowY: CGFloat = 38
            if showSpend {
                let spend = reading?.data?.extra_usage?.spend
                let codex = row.account.provider == "codex"
                let credits = codex ? paid ?? (spend?.currency == "Credits" ? spend?.monthlyUsed : nil) : nil
                let title = paid != nil ? "Est. on demand this month" : codex ? "Est. monthly usage" : "Monthly extra usage"
                let name = label(title, size: 11, weight: .medium)
                name.frame = NSRect(x: 12, y: rowY, width: 145, height: 16); card.addSubview(name)
                let value = credits.map { "≈" + ($0 * 0.04).formatted(.currency(code: "USD")) }
                    ?? spend.flatMap { spend in spend.monthlyUsed.map { $0.formatted(.currency(code: spend.currency)) } }
                let amount = label(value ?? "Not reported", size: 11, weight: .semibold, color: fresh && value != nil ? .labelColor : .secondaryLabelColor)
                amount.alignment = .right; amount.frame = NSRect(x: 160, y: rowY, width: cardWidth - 172, height: 16); card.addSubview(amount)
                if let credits {
                    let basis = credits.formatted(.number.precision(.fractionLength(0...2))) + " credits at 4 US¢/credit."
                    let explanation = paid != nil ? "Actual charges depend on your billing terms." : "Includes usage covered by your plan."
                    name.toolTip = basis + " " + explanation
                    amount.toolTip = name.toolTip
                }
                rowY += 24
            }
            for limit in windows {
                let name = label(limit.label, size: 11, weight: .medium)
                name.frame = NSRect(x: 12, y: rowY, width: cardWidth - 106, height: 16); card.addSubview(name)
                let value = limit.remaining.map { String(format: $0 > 0 && $0 < 1 ? "%.1f%% left" : "%.0f%% left", $0) } ?? "Unknown"
                let amount = label(value, size: 11, weight: .semibold, color: fresh ? .labelColor : .secondaryLabelColor)
                if fresh, let remaining = limit.remaining, remaining <= 25 { amount.textColor = remaining <= 10 ? .systemRed : .systemOrange }
                amount.font = .monospacedDigitSystemFont(ofSize: 11, weight: .semibold)
                amount.alignment = .right; amount.frame = NSRect(x: cardWidth - 92, y: rowY, width: 80, height: 16); card.addSubview(amount)
                let meter = QuotaMeter(frame: NSRect(x: 12, y: rowY + 21, width: cardWidth - 24, height: 4), remaining: limit.remaining, fresh: fresh)
                meter.setAccessibilityElement(true); meter.setAccessibilityRole(.progressIndicator)
                meter.setAccessibilityLabel(limit.label); meter.setAccessibilityValue(value + (fresh ? "" : ", last known")); card.addSubview(meter)
                let reset = label(limit.resetLabel(), size: 10, color: .secondaryLabelColor)
                reset.toolTip = limit.reset?.formatted(date: .complete, time: .shortened) ?? "Provider did not report a reset time"
                reset.frame = NSRect(x: 12, y: rowY + 30, width: cardWidth - 24, height: 16); card.addSubview(reset)
                rowY += 60
            }
            let footnote: String
            for grant in resets {
                let name = label(grant.label, size: 11, weight: .medium)
                name.frame = NSRect(x: 12, y: rowY, width: cardWidth - 90, height: 16); card.addSubview(name)
                let expiry = grant.expiry.map { " · Expires " + $0.formatted(date: .abbreviated, time: .omitted) } ?? ""
                let detail = label("\(grant.remaining) left" + expiry, size: 10, color: .secondaryLabelColor)
                detail.frame = NSRect(x: 12, y: rowY + 18, width: cardWidth - 90, height: 16); card.addSubview(detail)
                let button = ActionButton("Reset", frame: NSRect(x: cardWidth - 72, y: rowY + 3, width: 60, height: 28), style: .link) { [weak self] in self?.useReset(grant, account: row.account) }
                button.isEnabled = fresh && grant.available && !loading && !resetting
                button.toolTip = "Use one reset: " + grant.label
                card.addSubview(button); rowY += 48
            }
            if signIn {
                footnote = signingIn == row.account ? "Finish signing in with your browser." : failedSignIn == row.account ? "Sign-in didn’t finish. Try again." : "Sign in to update your Claude quota."
            } else if let reading {
                if windows.isEmpty { footnote = reading.state == "disabled" ? "Connect this account with hey-proxy." : "Provider has not reported limits." }
                else if reading.data?.availability_unknown == true { footnote = "Availability uncertain · last known limits" }
                else { footnote = (fresh ? "Updated " : "Last reading · ") + (agentRelativeTime(reading.updated_at) ?? "time unavailable") }
            } else { footnote = row.message }
            let foot = label(footnote, size: 10, color: .secondaryLabelColor)
            foot.frame = NSRect(x: 12, y: rowY, width: cardWidth - 24, height: 16); card.addSubview(foot)
            y += card.frame.height + 8
        }
        // Bound the dropdown even for many accounts; scrolling preserves all limits.
        let height = min(380, y)
        body.frame = NSRect(x: 0, y: 0, width: width, height: y)
        scroll.frame = NSRect(x: 0, y: 36, width: width, height: height)
        content.setFrameSize(NSSize(width: width, height: height + 40))
        scroll.contentView.scroll(to: NSPoint(x: 0, y: min(origin.y, max(0, y - height))))
        scroll.reflectScrolledClipView(scroll.contentView)
        content.enclosingMenuItem?.menu?.update()
    }
}

final class FleetSyncController {
    let content = QuotaCanvas(frame: NSRect(x: 0, y: 0, width: 340, height: 104))
    let title = NSTextField(labelWithString: "Checking sync…")
    let detail = NSTextField(labelWithString: "")
    let exchanged = NSTextField(labelWithString: "")
    var timer: Timer?
    var loading = false
    var cli: String?
    init() {
        let heading = NSTextField(labelWithString: "This Mac · Sync")
        heading.font = .systemFont(ofSize: 12, weight: .semibold); heading.textColor = .secondaryLabelColor
        for (label, y) in [(heading, 8.0), (title, 30.0), (detail, 52.0), (exchanged, 73.0)] {
            label.frame = NSRect(x: 18, y: y, width: 306, height: 19)
            label.lineBreakMode = .byTruncatingTail
            content.addSubview(label)
        }
        title.font = .systemFont(ofSize: 13, weight: .medium)
        for label in [detail, exchanged] { label.font = .systemFont(ofSize: 11); label.textColor = .secondaryLabelColor }
    }
    func open(cli: String?) {
        self.cli = cli
        refresh()
        guard timer == nil else { return }
        let timer = Timer(timeInterval: 2, repeats: true) { [weak self] _ in self?.refresh() }
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
    }
    func close() { timer?.invalidate(); timer = nil }
    deinit { timer?.invalidate() }
    func update(_ value: [String: Any]?) {
        let health = value?["health"] as? [String: Any] ?? [:]
        let state = health["state"] as? String ?? "unknown"
        switch state {
        case "healthy": title.stringValue = "Up to date"; title.textColor = .systemTeal
        case "catching_up":
            title.stringValue = (health["exchange_age_ms"] as? NSNumber).map { $0.doubleValue > 30_000 } == true ? "Sync incomplete · waiting for a machine" : "Syncing…"
            title.textColor = .labelColor
        case "disconnected": title.stringValue = "Offline · changes kept on this Mac"; title.textColor = .secondaryLabelColor
        case "error", "rejected", "shadow": title.stringValue = "Sync needs attention"; title.textColor = .systemOrange
        case "waiting": title.stringValue = "Sync waiting · retrying automatically"; title.textColor = .secondaryLabelColor
        default: title.stringValue = "Sync status unavailable"; title.textColor = .secondaryLabelColor
        }
        let formatter = NumberFormatter(); formatter.numberStyle = .decimal; formatter.locale = Locale(identifier: "en_US")
        let counts = [("outgoing_pending", "to send"), ("pending_projection", "to apply"), ("pending_local", "to prepare"), ("pending_archives", "archives"), ("conflicts", "rejected")].compactMap { key, label -> String? in
            guard let count = health[key] as? NSNumber, count.int64Value > 0 else { return nil }
            return "\(formatter.string(from: count) ?? count.stringValue) \(label)"
        }
        detail.stringValue = state == "error" || counts.isEmpty ? (health["message"] as? String ?? "Open the menu to check again") : counts.joined(separator: " · ")
        detail.toolTip = [detail.stringValue, health["message"] as? String, counts.isEmpty ? nil : counts.joined(separator: " · ")].compactMap { $0 }.joined(separator: "\n")
        if let seconds = health["last_exchange"] as? Double, seconds.isFinite {
            let date = Date(timeIntervalSince1970: seconds)
            exchanged.stringValue = "Last exchange \(DateFormatter.localizedString(from: date, dateStyle: .short, timeStyle: .medium))"
        } else { exchanged.stringValue = "No completed exchange reported" }
        exchanged.toolTip = exchanged.stringValue
    }
    func refresh() {
        guard !loading else { return }
        let paths = [cli, ProcessInfo.processInfo.environment["HEY_BOSS_CLI_PATH"], FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".local/bin/hey-boss").path, "/opt/homebrew/bin/hey-boss", "/usr/local/bin/hey-boss"].compactMap { $0 }
        guard let executable = paths.first(where: { FileManager.default.isExecutableFile(atPath: $0) }) else { update(nil); return }
        loading = true
        DispatchQueue.global(qos: .utility).async { [weak self] in
            let value: [String: Any]? = try? {
                let process = Process(); process.executableURL = URL(fileURLWithPath: executable)
                process.arguments = ["fleet", "sync-status"]
                process.currentDirectoryURL = FileManager.default.homeDirectoryForCurrentUser
                let pipe = Pipe(); process.standardOutput = pipe; process.standardError = FileHandle.nullDevice
                defer { try? pipe.fileHandleForReading.close() }
                try process.run()
                let timeout = DispatchWorkItem { if process.isRunning { Darwin.kill(process.processIdentifier, SIGKILL) } }
                DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 8, execute: timeout)
                defer { timeout.cancel(); if process.isRunning { process.terminate() } }
                let bytes = try readScannerOutput(pipe.fileHandleForReading); process.waitUntilExit()
                guard process.terminationStatus == 0, bytes.count <= 1024 * 1024 else { throw StorageError(description: "Sync status unavailable") }
                return try JSONSerialization.jsonObject(with: bytes) as? [String: Any]
            }()
            onMain { self?.loading = false; self?.update(value) }
        }
    }
}

struct HostPressureNotice {
    let host: String
    let label: String
    let kinds: [String]
    let since: Double
    var episode: String { "\(host):\(since):\(kinds.joined(separator: ","))" }
    var title: String {
        if kinds.contains("memory") { return "Memory pressure" }
        if kinds.contains("disk") { return "Low disk space" }
        return "Overloaded"
    }
    var message: String {
        kinds.map {
            switch $0 {
            case "memory": return "Work is waiting for memory. Closing unused apps or stopping a large job can help."
            case "disk": return "Disk space is critically low. Remove files or worktrees you no longer need."
            case "io": return "Work is waiting on disk reads and writes."
            default: return "Work is waiting for a free CPU, so agents and builds run slowly."
            }
        }.joined(separator: " ")
    }
}

final class HostPressureRepair {
    let queue = DispatchQueue(label: "hey-boss.pressure-repair", qos: .utility)
    let cli: String
    var forwarded: [String: URL] = [:]
    init(cli: String) { self.cli = cli }
    func send(_ row: Record, completion: @escaping (URL?) -> Void = { _ in }) {
        queue.async { [self] in
            guard let episode = row.pressureEpisode, let host = row.pressureHost, !host.isEmpty else { onMain { completion(nil) }; return }
            if let url = forwarded[episode] { onMain { completion(url) }; return }
            do {
                let process = Process(); process.executableURL = URL(fileURLWithPath: cli)
                process.arguments = ["health", "repair"]
                process.currentDirectoryURL = FileManager.default.homeDirectoryForCurrentUser
                let input = Pipe(), output = Pipe()
                process.standardInput = input; process.standardOutput = output; process.standardError = output
                defer { try? input.fileHandleForWriting.close(); try? output.fileHandleForReading.close() }
                try process.run()
                let timeout = DispatchWorkItem { if process.isRunning { Darwin.kill(process.processIdentifier, SIGKILL) } }
                DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 15, execute: timeout)
                defer { timeout.cancel() }
                try input.fileHandleForWriting.write(contentsOf: JSONSerialization.data(withJSONObject: ["host": host, "request_id": episode, "heading": row.heading, "message": row.question]))
                try input.fileHandleForWriting.close()
                let bytes = try readScannerOutput(output.fileHandleForReading); process.waitUntilExit()
                guard process.terminationStatus == 0 else { throw StorageError(description: String(decoding: bytes.prefix(1000), as: UTF8.self)) }
                let result = try JSONSerialization.jsonObject(with: bytes) as? [String: Any]
                guard result?["ok"] as? Bool == true, result?["host"] as? String == host, let session = result?["session"] as? String, !session.isEmpty else { throw StorageError(description: "Repair conversation is missing or belongs to another machine") }
                var params = URLComponents()
                params.queryItems = [URLQueryItem(name: "host", value: host), URLQueryItem(name: "run", value: "native:" + session)]
                var url = URLComponents(string: "http://hey-boss.test/agents/session")!
                url.percentEncodedFragment = params.percentEncodedQuery
                let conversation = url.url!
                forwarded[episode] = conversation
                onMain { completion(conversation) }
            } catch {
                NSLog("Pressure repair: %@", String(describing: error))
                onMain { completion(nil) }
            }
        }
    }
}

final class HostPressureNotifications {
    let queue = DispatchQueue(label: "hey-boss.host-pressure", qos: .utility)
    var timer: DispatchSourceTimer?
    var latest: [String: (notice: HostPressureNotice, received: Double)] = [:]
    let started = ProcessInfo.processInfo.systemUptime
    var update: ([HostPressureNotice]) -> Void = { _ in }

    func receive(_ value: [String: Any]?, now: Double = ProcessInfo.processInfo.systemUptime, wallTime: Double = Date().timeIntervalSince1970) {
        for machine in value?["machines"] as? [[String: Any]] ?? [] {
            guard machine["state"] as? String == "connected",
                  let host = machine["node"] as? String,
                  let pressure = machine["pressure"] as? [String: Any],
                  let observed = pressure["observed_at"] as? Double, observed.isFinite,
                  abs(wallTime - observed) <= 30,
                  let since = pressure["since"] as? Double, since.isFinite,
                  let kinds = pressure["kinds"] as? [String] else { continue }
            let known = ["memory", "cpu", "io", "disk"].filter { kinds.contains($0) }
            if known.isEmpty { latest.removeValue(forKey: host); continue }
            let label = machine["hostname"] as? String ?? machine["host"] as? String ?? host
            latest[host] = (HostPressureNotice(host: host, label: label, kinds: known, since: since), now - max(0, wallTime - observed))
        }
        latest = latest.filter { now - $0.value.received < 30 }
        // Allow the first connection to recover before retiring saved warnings.
        if value != nil || now - started >= 30 { update(latest.values.map(\.notice)) }
    }

    func start(cli: String) {
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now(), repeating: 5, leeway: .seconds(1))
        timer.setEventHandler { [weak self] in
            guard let self else { return }
            let value: [String: Any]? = try? {
                let process = Process(); process.executableURL = URL(fileURLWithPath: cli)
                process.arguments = ["fleet", "status", "--json", "--limit", "100"]
                process.currentDirectoryURL = FileManager.default.homeDirectoryForCurrentUser
                let pipe = Pipe(); process.standardOutput = pipe; process.standardError = FileHandle.nullDevice
                defer { try? pipe.fileHandleForReading.close() }
                try process.run()
                let timeout = DispatchWorkItem { if process.isRunning { Darwin.kill(process.processIdentifier, SIGKILL) } }
                DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 4, execute: timeout)
                defer { timeout.cancel(); if process.isRunning { process.terminate() } }
                let data = try readScannerOutput(pipe.fileHandleForReading); process.waitUntilExit()
                guard process.terminationStatus == 0 else { throw StorageError(description: "Host pressure unavailable") }
                return try JSONSerialization.jsonObject(with: data) as? [String: Any]
            }()
            self.receive(value)
        }
        self.timer = timer; timer.resume()
    }
    deinit { timer?.cancel() }
}

final class AgentsOverview: NSObject, NSTableViewDataSource, NSTableViewDelegate, NSSearchFieldDelegate, NSMenuItemValidation, NSWindowDelegate, NSMenuDelegate, NSApplicationDelegate {
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows: Bool) -> Bool {
        if !hasVisibleWindows { show() }
        return true
    }
    lazy var issuesShortcut = GlobalShortcut(key: kVK_ANSI_O, modifiers: cmdKey | controlKey | optionKey | shiftKey, signature: 0x4842494F) { [weak self] in self?.showIssues() }
    lazy var quickIssueShortcut = GlobalShortcut(key: kVK_ANSI_I, modifiers: cmdKey | controlKey | optionKey | shiftKey, signature: 0x48425149) { [weak self] in
        guard let self else { return }; self.quickIssue.open(cli: self.cli, voice: true)
    }
    lazy var quickIssue = NativeQuickIssue(present: present)
    @objc func showQuickIssue() { quickIssue.open(cli: cli) }
    var openInbox: (() -> Void)?
    @objc func showInbox() { if let openInbox { openInbox() } else { issuesLauncher.open(cli:cli,page:.inbox) } }
    var openIssues: (() -> Void)?
    lazy var issuesLauncher = IssuesLauncher()
    @objc func showIssues() { if let openIssues { openIssues() } else { issuesLauncher.open(cli: cli) } }
    let inboxMenuItem = NSMenuItem(title: "Inbox…", action: nil, keyEquivalent: "")
    let issuesMenuItem = NSMenuItem(title: "Issues…", action: nil, keyEquivalent: "o")
    let subscriptionQuota: SubscriptionQuotaController
    let fleetSync = FleetSyncController()
    func menuWillOpen(_ menu: NSMenu) { subscriptionQuota.open(cli: cli); fleetSync.open(cli: cli) }
    func menuDidClose(_ menu: NSMenu) { subscriptionQuota.close(); fleetSync.close() }
    let statusMenu = NSMenu()
    var inboxCount = 0
    func updateInboxCount(_ count: Int) {
        inboxCount = max(0, count)
        inboxMenuItem.title = inboxCount == 0 ? "Inbox…" : "Inbox · \(inboxCount) unread…"
        let description = inboxCount == 0 ? "Hey Boss" : "Hey Boss · \(inboxCount) unread"
        statusItem?.button?.toolTip = description
        statusItem?.button?.setAccessibilityLabel(description)
    }
    let window: AgentOverviewWindow
    let table = NSTableView()
    let search = NSSearchField()
    let activeOnly = NSButton(checkboxWithTitle: "Active only", target: nil, action: nil)
    let filter = NSSegmentedControl(labels: ["All agents", "Codex", "Claude", "Unattributed"], trackingMode: .selectOne, target: nil, action: nil)
    let grouping = NSSegmentedControl(labels: ["Repository", "Worktree", "Ungrouped"], trackingMode: .selectOne, target: nil, action: nil)
    let summary = NSTextField(labelWithString: "Discovering agents…")
    let connection = NSTextField(labelWithString: "")
    let detail = AgentDetailView(frame: NSRect(x: 0, y: 0, width: 1192, height: 26))
    let detailScroll = NSScrollView()
    var inspectorKey: String?
    var settingsController: ConnectionSettingsController?
    var connectionState: [String: Any]?
    var readingConnectionState = false
    var readingHostInventory = false
    let hostScanQueue: OperationQueue = {
        let queue = OperationQueue(); queue.name = "hey-boss.host-scans"; queue.qualityOfService = .utility; queue.maxConcurrentOperationCount = 2; return queue
    }()
    let openProject = NSButton(title: "Open project", target: nil, action: nil)
    let copySession = NSButton(title: "Copy session ID", target: nil, action: nil)
    let emptyTitle = NSTextField(labelWithString: "No agents running")
    let emptyHint = NSTextField(wrappingLabelWithString: "Start a Claude or Codex session, then reopen or refresh this overview.")
    let emptyState = NSStackView()
    let toast = StatusToast()
    let statusItem: NSStatusItem?
    var detailBottomConstraint: NSLayoutConstraint?
    var detailHeightConstraint: NSLayoutConstraint?
    var agentGeneration = 0
    var cachedAgentGeneration = -1
    var cachedStale: [Bool] = []
    var orderedRows: [OverviewRow] = []
    var searchCorpus: [String] = []
    var local: AgentSnapshot? { didSet { agentGeneration &+= 1 } }
    var remote: [String: AgentSnapshot] = [:] { didSet { agentGeneration &+= 1 } }
    var rows: [OverviewRow] = []
    var items: [OverviewItem] = []
    var renderedItems: [OverviewItem] = []
    var renderedExpandedAgents: Set<String> = []
    var collapsedGroups: Set<String> = []
    var knownGroups: Set<String> = []
    var savedExpandedGroups: Set<String> = []
    let expansionDefaults: UserDefaults?
    var expandedAgents: Set<String> = []
    var rowCells: [String: OverviewCell] = [:]
    var rowCellModels: [String: OverviewRow] = [:]
    var rowCellExpanded: [String: Bool] = [:]
    var controlPanels: [String: AgentControlPanel] = [:]
    var rebuildSamples: [Double] = []
    var clickSamples: [Double] = []
    var tableUpdateSamples: [Double] = []
    var fullReloads = 0
    var incrementalUpdates = 0
    let expansionPersistenceQueue = DispatchQueue(label: "hey-boss.expansion-preferences", qos: .utility)
    var scanMilliseconds: Double = 0
    let performanceLabel = NSTextField(labelWithString: "")
    let heading = NSTextField(labelWithString: "Agents")
    var filterDebounce: Timer?
    var timer: Timer?
    var scanning = false
    var scanError: String?
    var hostScans: Set<String> = []
    var hostNextScan: [String: Date] = [:]
    var hostFailures: [String: Int] = [:]
    var cli: String?
    let present: Bool
    init(present: Bool = true, cli: String? = ProcessInfo.processInfo.environment["HEY_BOSS_CLI_PATH"], preferences: UserDefaults? = nil) {
        self.present = present
        self.cli = cli
        subscriptionQuota = SubscriptionQuotaController(cacheURL: present ? SubscriptionQuotaController.cacheURL : nil)
        expansionDefaults = preferences ?? (present ? UserDefaults(suiteName: "local.hey-boss.overview") : nil)
        savedExpandedGroups = Set(expansionDefaults?.stringArray(forKey: "expandedRepositories") ?? [])
        expandedAgents = Set(expansionDefaults?.stringArray(forKey: "expandedAgents") ?? [])
        window = AgentOverviewWindow(contentRect: NSRect(x: 0, y: 0, width: 1240, height: 760), styleMask: [.titled, .closable, .miniaturizable, .resizable], backing: .buffered, defer: false)
        window.title = "hey-boss · Agents"
        window.isReleasedWhenClosed = false
        window.minSize = NSSize(width: 1000, height: 560)
        statusItem = present ? NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength) : nil
        super.init()
        window.delegate = self
        window.onFind = { [weak self] in
            guard let self else { return }
            self.window.makeFirstResponder(self.search)
            self.search.selectText(nil)
        }
        let content = OverviewCanvas(frame: window.contentView!.bounds)
        window.contentView = content
        let title = heading
        title.font = .systemFont(ofSize: 22, weight: .semibold)
        summary.font = .systemFont(ofSize: 13)
        summary.textColor = .secondaryLabelColor
        connection.font = .systemFont(ofSize: 12)
        connection.textColor = .secondaryLabelColor
        search.placeholderString = "Search agents, tasks, repositories, hosts…"
        search.delegate = self
        activeOnly.state = .on
        activeOnly.target = self
        activeOnly.action = #selector(filtersChanged)
        activeOnly.toolTip = "Show working agents and agents waiting for input. Turn off to include idle and stale sessions."
        filter.selectedSegment = 0
        filter.target = self
        filter.action = #selector(filtersChanged)
        grouping.selectedSegment = 0
        let refresh = NSButton(title: "Refresh", target: self, action: #selector(refreshNow))
        let settings = NSButton(title: "Machines…", target: self, action: #selector(openSettings))
        openProject.target = self
        openProject.action = #selector(openSelectedProject)
        copySession.target = self
        copySession.action = #selector(copySelectedSession)
        let scroll = NSScrollView()
        scroll.hasVerticalScroller = true
        scroll.hasHorizontalScroller = false
        scroll.autohidesScrollers = true
        scroll.borderType = .noBorder
        table.usesAlternatingRowBackgroundColors = false
        table.style = .inset
        table.rowHeight = 78
        table.autoresizingMask = [.width]
        table.columnAutoresizingStyle = .uniformColumnAutoresizingStyle
        table.floatsGroupRows = false
        table.dataSource = self
        table.delegate = self
        table.headerView = nil
        let column = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("overview"))
        column.width = 1150
        column.minWidth = 400
        column.resizingMask = .autoresizingMask
        table.addTableColumn(column)
        scroll.documentView = table
        emptyTitle.font = .systemFont(ofSize: 18, weight: .semibold)
        emptyHint.font = .systemFont(ofSize: 13)
        emptyHint.textColor = .secondaryLabelColor
        emptyHint.alignment = .center
        emptyHint.maximumNumberOfLines = 3
        emptyState.orientation = .vertical
        emptyState.alignment = .centerX
        emptyState.spacing = 9
        emptyState.addArrangedSubview(emptyTitle)
        emptyState.addArrangedSubview(emptyHint)
        emptyState.isHidden = true
        performanceLabel.font = .monospacedDigitSystemFont(ofSize: 10, weight: .regular)
        performanceLabel.textColor = .tertiaryLabelColor
        for view in [title, connection, search, activeOnly, refresh, settings, scroll, emptyState, performanceLabel] {
            view.translatesAutoresizingMaskIntoConstraints = false
            content.addSubview(view)
        }
        NSLayoutConstraint.activate([
            title.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 24), title.topAnchor.constraint(equalTo: content.topAnchor, constant: 22),
            performanceLabel.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -24), performanceLabel.centerYAnchor.constraint(equalTo: search.centerYAnchor),
            connection.leadingAnchor.constraint(equalTo: title.leadingAnchor), connection.topAnchor.constraint(equalTo: title.bottomAnchor, constant: 8), connection.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -24),
            refresh.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -24), refresh.centerYAnchor.constraint(equalTo: title.centerYAnchor),
            settings.trailingAnchor.constraint(equalTo: refresh.leadingAnchor, constant: -10), settings.centerYAnchor.constraint(equalTo: refresh.centerYAnchor),
            search.leadingAnchor.constraint(equalTo: title.leadingAnchor), search.topAnchor.constraint(equalTo: connection.bottomAnchor, constant: 18), search.widthAnchor.constraint(equalToConstant: 300),
            activeOnly.leadingAnchor.constraint(equalTo: search.trailingAnchor, constant: 16), activeOnly.centerYAnchor.constraint(equalTo: search.centerYAnchor),
            activeOnly.trailingAnchor.constraint(lessThanOrEqualTo: performanceLabel.leadingAnchor, constant: -18),
            scroll.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 16), scroll.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -16), scroll.topAnchor.constraint(equalTo: search.bottomAnchor, constant: 14), scroll.bottomAnchor.constraint(equalTo: content.bottomAnchor, constant: -16),
            emptyState.centerXAnchor.constraint(equalTo: scroll.centerXAnchor), emptyState.centerYAnchor.constraint(equalTo: scroll.centerYAnchor), emptyState.widthAnchor.constraint(lessThanOrEqualTo: scroll.widthAnchor, multiplier: 0.8)
        ])
        openProject.isEnabled = false
        copySession.isEnabled = false
        openProject.isHidden = true
        copySession.isHidden = true
        window.center()
        if let button = statusItem?.button {
            button.image = NSImage(systemSymbolName: "bubble.left.and.bubble.right", accessibilityDescription: "hey-boss · Agent overview")
            button.image?.isTemplate = true
            button.title = ""
            button.imagePosition = .imageLeading
            button.toolTip = "hey-boss · Agent overview"
        }
        let menu = statusMenu
        let quickAdd = NSMenuItem(title: "Quick add issue…", action: #selector(showQuickIssue), keyEquivalent: "i")
        quickAdd.keyEquivalentModifierMask = [.command, .control, .option, .shift]
        quickAdd.target = self
        menu.addItem(quickAdd)
        menu.addItem(.separator())
        inboxMenuItem.action = #selector(showInbox)
        inboxMenuItem.target = self
        menu.addItem(inboxMenuItem)
        issuesMenuItem.action = #selector(showIssues)
        issuesMenuItem.target = self
        issuesMenuItem.keyEquivalentModifierMask = [.command, .control, .option, .shift]
        menu.addItem(issuesMenuItem)
        let codeItem = NSMenuItem(title: "Hey Code…", action: #selector(showHeyCode), keyEquivalent: "")
        codeItem.target = self
        codeItem.image = NSImage(systemSymbolName: "chevron.left.forwardslash.chevron.right", accessibilityDescription: "Hey Code")
        menu.addItem(codeItem)
        let talkItem = NSMenuItem(title: "Hey Talk…", action: #selector(showHeyTalk), keyEquivalent: "")
        talkItem.target = self
        talkItem.image = NSImage(systemSymbolName: "waveform", accessibilityDescription: "Hey Talk")
        menu.addItem(talkItem)
        #if canImport(FoundationModels)
        if #available(macOS 26, *) {
            let voice = NSMenuItem(title: "Voice conversation…", action: #selector(showConversation), keyEquivalent: "")
            voice.target = self; voice.image = NSImage(systemSymbolName: "bubble.left.and.waveform.bubble.right", accessibilityDescription: nil)
            menu.addItem(voice)
        }
        #endif
        menu.addItem(.separator())
        let syncItem = NSMenuItem()
        syncItem.view = fleetSync.content
        menu.addItem(syncItem)
        menu.addItem(.separator())
        let quotaItem = NSMenuItem()
        quotaItem.view = subscriptionQuota.content
        menu.addItem(quotaItem)
        menu.addItem(.separator())
        menu.delegate = self
        menu.addItem(withTitle: "Agent overview…", action: #selector(show), keyEquivalent: "").target = self
        menu.addItem(withTitle: "Harvester (Terminal)…", action: #selector(showHealth), keyEquivalent: "").target = self
        menu.addItem(withTitle: "Refresh agents", action: #selector(refreshNow), keyEquivalent: "").target = self
        menu.addItem(.separator())
        menu.addItem(withTitle: "Machines…", action: #selector(openSettings), keyEquivalent: "").target = self
        statusItem?.menu = menu
        rebuild()
        if present { subscriptionQuota.open(cli: cli) }
    }
    func snapshotJSON() throws -> String {
        let state = OverviewState(observedAt: Date().timeIntervalSince1970,
            grouping: "repository",
            search: search.stringValue,
            filter: activeOnly.state == .on ? "active" : "all",
            summary: summary.stringValue, connection: connection.stringValue, scanning: scanning || !hostScans.isEmpty,
            scanError: scanError, local: local, servers: remote.values.sorted { $0.host < $1.host },
            rows: rows, collapsedGroups: collapsedGroups.sorted(), expandedAgents: expandedAgents.sorted(), performance: performanceMetrics(), selectedRow: selectedRow()?.key)
        let encoder = JSONEncoder()
        encoder.keyEncodingStrategy = .convertToSnakeCase
        encoder.outputFormatting = [.sortedKeys]
        let data = try encoder.encode(state)
        guard data.count <= 3 * 1024 * 1024 else { throw StorageError(description: "Overview snapshot is too large") }
        return String(decoding: data, as: UTF8.self)
    }
    func presentWindow() {
        if present { NSApplication.shared.setActivationPolicy(.regular) }
        window.makeKeyAndOrderFront(nil)
        NSApplication.shared.activate(ignoringOtherApps: true)
    }
    @objc func show() {
        presentWindow()
        for host in Array(hostNextScan.keys) where hostFailures[host] == nil { hostNextScan.removeValue(forKey: host) }
        refreshNow()
    }
    @objc func openSettings() {
        let config = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".hey-boss/config.yaml")
        if !NSWorkspace.shared.open(config) { NSLog("Could not open machine config") }
    }
    #if canImport(FoundationModels)
    private var conversationWindow: NSObject?
    @available(macOS 26, *)
    @objc func showConversation() {
        guard DesktopApplication.current == .chats else { DesktopApplication.chats.open(background: false); return }
        currentConversation().show()
    }
    @available(macOS 26, *)
    var conversationStatus: [String: Any] { (conversationWindow as? VoiceConversation.Sessions)?.current.voiceStatus ?? ["active": false] }
    @available(macOS 26, *)
    func controlConversation(_ action: String?, source: String = "Hey Boss") -> Bool {
        if action == "show" { currentConversation().show(); return true }
        guard let chat = (conversationWindow as? VoiceConversation.Sessions)?.current, chat.voiceStatus["active"] as? Bool == true else { return false }
        if chat.window.attachedSheet != nil, action != "stop" { chat.show(); return true }
        if action == "dictation_busy" { chat.stop("Finish dictating before starting voice chat.") }
        else if action == "stop" { chat.stop("Microphone off") }
        else if action == "pause_listening" || action == "resume_listening" { chat.setListeningPaused(action == "pause_listening", source: source) }
        else if action == "pause_reply" || action == "resume_reply" { chat.setPlaybackPaused(action == "pause_reply", source: source) }
        else if action == "interrupt" { chat.listenForNextTurn() }
        else { chat.toggle() }
        return true
    }
    @available(macOS 26, *)
    func handleConversation(_ request: Request, _ reply: Reply, ui: Interface) {
        if request.command == "conversation_start" || request.command == "conversation_context" {
            // Accept before UI and microphone startup. Queue first so a subsequent Stop stays behind Start.
            onMain {
                if request.command == "conversation_start" { self.currentConversation().startFromPill() }
                else { self.currentConversation().openWithContext(source: request.title, text: request.description, t3: request.link_url, t3Update: request.t3_update) }
            }
            reply.send(["status": "ok"]); return
        }
        onMain { [self] in
            if request.command == "selection_notice" || request.command == "selection_insert" {
                var number: Int?
                if let time = request.selection_time, let source = request.selection_source, let text = request.selection_text {
                    number = currentConversation().addSelection(chat: request.selection_chat, time: time, source: source, text: text)
                }
                if request.command == "selection_insert", number == nil { reply.send(["status": "error"]); return }
                ui.showSelection(request, number: number); reply.send(["status": "ok"]); return
            }
            if request.command.hasPrefix("chat_") {
                // The owner-private socket also serves authenticated SSH companions.
                currentConversation().handleChat(request, reply); return
            }
            if request.command == "conversation_pause" || request.command == "conversation_resume" {
                reply.send(currentConversation().handleSessionRequest(request)); return
            }
            if request.command == "conversation_status" {
                reply.send(["status": "ok", "conversation": conversationStatus]); return
            }
            if request.command == "conversation_control" {
                reply.send(["status": controlConversation(request.title, source: request.control_source ?? "Hey Boss") ? "ok" : "unhandled", "conversation": conversationStatus]); return
            }
            reply.send(["status": "error", "error": "Unknown conversation command"])
        }
    }
    @available(macOS 26, *)
    func closeConversations() -> Bool {
        guard let sessions = conversationWindow as? VoiceConversation.Sessions else { return true }
        return sessions.close()
    }
    @available(macOS 26, *)
    func currentConversation() -> VoiceConversation {
        let sessions = conversationWindow as? VoiceConversation.Sessions ?? VoiceConversation.Sessions(VoiceConversation(cli: cli ?? "/opt/homebrew/bin/hey-boss"))
        let conversation = sessions.current
        DesktopRolloutGuard.shared.prepare = { [weak sessions] in sessions?.prepareForRollout() ?? true }
        conversation.showControlToast = { [weak self] source, message, symbol, control in
            guard let self else { return }
            self.toast.show(source, message, symbol: symbol, below: self.statusItem?.button, control: control)
        }
        conversationWindow = sessions; return conversation
    }
    #endif
    @objc func showHeyCode() {
        let candidates = [FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Applications/Hey Code.app"),
                          URL(fileURLWithPath: "/Applications/Hey Code.app")]
        guard let app = candidates.first(where: { FileManager.default.fileExists(atPath: $0.appendingPathComponent("Contents/Info.plist").path) }) else {
            let alert = NSAlert(); alert.messageText = "Hey Code is not installed"
            alert.informativeText = "Install Hey Code on this Mac to open your coding conversations."
            alert.runModal(); return
        }
        NSWorkspace.shared.openApplication(at: app, configuration: .init()) { _, error in
            if let error { DispatchQueue.main.async { NSAlert(error: error).runModal() } }
        }
    }
    @objc func showHeyTalk() {
        let candidates = [FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Applications/Hey Talk.app"),
                          URL(fileURLWithPath: "/Applications/Hey Talk.app")]
        guard let app = candidates.first(where: { FileManager.default.fileExists(atPath: $0.appendingPathComponent("Contents/Info.plist").path) }) else {
            let alert = NSAlert(); alert.messageText = "Hey Talk is not installed"
            alert.informativeText = "Install Hey Talk on this Mac to use local dictation."
            alert.runModal(); return
        }
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.arguments = ["--serve", "--show-history"]
        NSWorkspace.shared.openApplication(at: app, configuration: configuration) { _, error in
            if let error { DispatchQueue.main.async { NSAlert(error: error).runModal() } }
        }
    }
    @objc func showHealth() {
        // Maintenance belongs to the standalone CLI; the menu is only a launcher.
        let script = "tell application \"Terminal\"\nactivate\ndo script \"export PATH=\\\"$HOME/.local/bin:$HOME/.cargo/bin:/opt/homebrew/bin:/usr/local/bin:$PATH\\\"; hey-harvester\"\nend tell"
        var error: NSDictionary?
        NSAppleScript(source: script)?.executeAndReturnError(&error)
        if let error { NSLog("Could not launch hey-harvester: %@", error) }
    }
    func applyConnectionSettings(_ preferences: ConnectionPreferences, completion: @escaping (String?) -> Void) {
        let candidates = [cli, "/opt/homebrew/bin/hey-boss", "/usr/local/bin/hey-boss"].compactMap { $0 }
        guard let path = candidates.first(where: { FileManager.default.isExecutableFile(atPath: $0) }) else { completion("Install the updated hey-boss CLI to save connection settings."); return }
        DispatchQueue.global(qos: .utility).async {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: path)
            process.arguments = ["companion", "configure", preferences.host, "--vpn-domain", preferences.vpnDomain]
            if !preferences.enabled { process.arguments?.append("--disable") }
            let pipe = Pipe()
            process.standardOutput = pipe; process.standardError = pipe
            var error: String?
            do {
                try process.run()
                DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 30) {
                    if process.isRunning {
                        process.terminate()
                        onMain { completion("Connection setup timed out. Check the connection state before retrying.") }
                        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 2) { if process.isRunning { Darwin.kill(process.processIdentifier, SIGKILL) } }
                    }
                }
                let output = try pipe.fileHandleForReading.readToEnd() ?? Data()
                process.waitUntilExit()
                if process.terminationStatus != 0 {
                    let message = String(decoding: output.prefix(500), as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
                    error = message.isEmpty ? "Couldn’t apply connection settings. Please try again." : message
                }
            } catch let failure { error = failure.localizedDescription }
            let result = error
            onMain { completion(result) }
        }
    }
    @objc func filtersChanged() { rebuild() }
    @objc func groupingChanged() { grouping.selectedSegment = 0; rebuild() }
    @objc func toggleGroup(_ sender: NSButton) {
        let started = ProcessInfo.processInfo.systemUptime
        defer { recordClick(started) }
        guard items.indices.contains(sender.tag), case let .group(key, _, _, _) = items[sender.tag] else { return }
        if collapsedGroups.contains(key) {
            collapsedGroups.remove(key); savedExpandedGroups.insert(key)
        } else {
            collapsedGroups.insert(key); savedExpandedGroups.remove(key)
        }
        persistExpansion()
        rebuild()
    }
    func recordClick(_ started: Double) {
        clickSamples.append((ProcessInfo.processInfo.systemUptime - started) * 1000)
        if clickSamples.count > 60 { clickSamples.removeFirst() }
    }
    func persistExpansion() {
        guard let preferences = expansionDefaults else { return }
        let groups = savedExpandedGroups.sorted(), agents = expandedAgents.sorted()
        expansionPersistenceQueue.async {
            preferences.set(groups, forKey: "expandedRepositories")
            preferences.set(agents, forKey: "expandedAgents")
        }
    }
    func groupIdentity(_ row: OverviewRow) -> (String, String, String) {
        if let git = row.agent.git {
            let key = git.origin == nil ? "repo:\(row.host):\(git.commonDir)" : "repo:\(git.repositoryId)"
            return (key, agentPathName(git.repositoryRoot), git.origin ?? git.repositoryRoot)
        }
        let path = row.agent.cwd ?? "Unknown directory"
        return ("directory:\(row.host):\(path)", agentPathName(path), row.host + " · " + path)
    }
    func performanceMetrics() -> [String: Double] {
        func p95(_ samples: [Double]) -> Double { let sorted = samples.sorted(); return sorted.isEmpty ? 0 : sorted[min(sorted.count - 1, Int(Double(sorted.count) * 0.95))] }
        return ["rebuild_ms": rebuildSamples.last ?? 0, "p95_rebuild_ms": p95(rebuildSamples), "scan_ms": scanMilliseconds, "row_count": Double(rows.count),
                "p95_click_handler_ms": p95(clickSamples), "p95_table_update_ms": p95(tableUpdateSamples),
                "p95_mouse_event_age_ms": p95(window.eventAgeSamples),
                "full_table_reloads": Double(fullReloads), "incremental_table_updates": Double(incrementalUpdates)]
    }
    func displayIndex(for key: String) -> Int? { items.firstIndex { if case let .agent(row) = $0 { return row.key == key }; return false } }
    func controlTextDidChange(_ obj: Notification) {
        filterDebounce?.invalidate()
        filterDebounce = Timer.scheduledTimer(withTimeInterval: 0.12, repeats: false) { [weak self] _ in self?.rebuild() }
    }
    func validateMenuItem(_ menuItem: NSMenuItem) -> Bool {
        menuItem.action != #selector(refreshNow) || window.isVisible
    }
    @objc func refreshNow() {
        rebuild()
        if present && window.isVisible { loadConnectionState(); scanLocal(); scanConfiguredHosts() }
    }
    func loadConnectionState() {
        guard !readingConnectionState else { return }
        readingConnectionState = true
        DispatchQueue.global(qos: .utility).async { [weak self] in
            let path = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".local/share/hey-boss/connections.json")
            let state = (try? Data(contentsOf: path)).flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }
            onMain { guard let self else { return }; self.readingConnectionState = false; self.connectionState = state; self.rebuild() }
        }
    }
    func scanConfiguredHosts() {
        guard !readingHostInventory else { return }
        readingHostInventory = true
        DispatchQueue.global(qos: .utility).async { [weak self] in
            let process = Process()
            process.executableURL = URL(fileURLWithPath: self?.cli ?? "/opt/homebrew/bin/hey-boss")
            process.arguments = ["companion", "inventory"]
            let pipe = Pipe()
            process.standardOutput = pipe
            process.standardError = FileHandle.nullDevice
            var hosts: [String] = []
            do {
                try process.run()
                let data = pipe.fileHandleForReading.readDataToEndOfFile()
                process.waitUntilExit()
                if process.terminationStatus == 0 { hosts = overviewSSHHosts(data, excluding: nil) }
            } catch { NSLog("Could not read machine inventory: %@", error.localizedDescription) }
            onMain {
                guard let self else { return }; self.readingHostInventory = false
                guard self.present && self.window.isVisible else { return }
                self.scanHosts(hosts)
            }
        }
    }
    func scanHosts(_ hosts: [String]) {
        for host in hosts {
            guard !hostScans.contains(host), (hostNextScan[host] ?? .distantPast) <= Date() else { continue }
            hostScans.insert(host)
            hostScanQueue.addOperation { [weak self] in
                let process = Process()
                process.executableURL = URL(fileURLWithPath: "/usr/bin/ssh")
                process.arguments = ["-o", "BatchMode=yes", "-o", "ConnectTimeout=5", "-o", "ConnectionAttempts=1", "-o", "ServerAliveInterval=5", "-o", "ServerAliveCountMax=1", host,
                    "for scanner in ~/.local/bin/hey-boss-scanner ~/.local/bin/hey-boss /opt/homebrew/bin/hey-boss /usr/local/bin/hey-boss; do if test -x \"$scanner\"; then exec \"$scanner\" agents --json; fi; done; exit 127"]
                let pipe = Pipe()
                process.standardOutput = pipe
                process.standardError = FileHandle.nullDevice
                var snapshot: AgentSnapshot?
                defer { try? pipe.fileHandleForReading.close() }
                do {
                    try process.run()
                    DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 25) {
                        if process.isRunning {
                            process.terminate()
                            DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 2) { if process.isRunning { Darwin.kill(process.processIdentifier, SIGKILL) } }
                        }
                    }
                    let output = try readScannerOutput(pipe.fileHandleForReading)
                    process.waitUntilExit()
                    if process.terminationStatus == 0 { snapshot = AgentSnapshot.decode(output, allowClockSkew: true) }
                } catch {
                    if process.isRunning {
                        process.terminate()
                        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 2) { if process.isRunning { Darwin.kill(process.processIdentifier, SIGKILL) } }
                    }
                }
                onMain {
                    guard let self else { return }
                    self.hostScans.remove(host)
                    if let snapshot {
                        self.hostFailures.removeValue(forKey: host)
                        self.hostNextScan[host] = Date().addingTimeInterval(20)
                        self.receive(AgentSnapshot(host: host, observedAt: snapshot.observedAt, agents: snapshot.agents, warnings: snapshot.warnings))
                    } else {
                        let failures = (self.hostFailures[host] ?? 0) + 1
                        self.hostFailures[host] = failures
                        self.hostNextScan[host] = Date().addingTimeInterval(overviewRetryDelay(failures))
                        self.rebuild()
                    }
                }
            }
        }
        rebuild()
    }
    func scanLocal() {
        guard !scanning else { return }
        let candidates = [cli, "/opt/homebrew/bin/hey-boss", "/usr/local/bin/hey-boss", FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("bin/hey-boss").path].compactMap { $0 }
        guard let path = candidates.first(where: { FileManager.default.isExecutableFile(atPath: $0) }) else {
            scanError = "Agent scanner unavailable; install the updated CLI."
            rebuild()
            return
        }
        scanning = true
        let scanStart = ProcessInfo.processInfo.systemUptime
        rebuild()
        DispatchQueue.global(qos: .utility).async { [weak self] in
            let process = Process()
            process.executableURL = URL(fileURLWithPath: path)
            process.arguments = ["agents", "--json"]
            let pipe = Pipe()
            process.standardOutput = pipe
            process.standardError = FileHandle.nullDevice
            var snapshot: AgentSnapshot?
            var failure: String?
            defer { try? pipe.fileHandleForReading.close() }
            do {
                try process.run()
                DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 20) {
                    if process.isRunning {
                        process.terminate()
                        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 2) { if process.isRunning { Darwin.kill(process.processIdentifier, SIGKILL) } }
                    }
                }
                let data = try readScannerOutput(pipe.fileHandleForReading)
                process.waitUntilExit()
                if process.terminationStatus == 0 { snapshot = AgentSnapshot.decode(data) }
            } catch {
                failure = (error as? StorageError)?.description
                try? pipe.fileHandleForReading.close()
                if process.isRunning {
                    process.terminate()
                    DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 2) { if process.isRunning { Darwin.kill(process.processIdentifier, SIGKILL) } }
                    process.waitUntilExit()
                }
            }
            onMain {
                guard let self else { return }
                self.scanning = false
                self.scanMilliseconds = (ProcessInfo.processInfo.systemUptime - scanStart) * 1000
                if let snapshot { self.local = snapshot; self.scanError = snapshot.warnings.first }
                else { self.scanError = failure ?? "Scanner failed; local data may be stale." }
                self.rebuild()
            }
        }
    }
    func receive(_ snapshot: AgentSnapshot) {
        // Receipt time comes from the Mac; server clock skew cannot hide a disconnect.
        remote[snapshot.host] = AgentSnapshot(host: snapshot.host, observedAt: Date().timeIntervalSince1970, agents: Array(snapshot.agents.prefix(500)), warnings: snapshot.warnings)
        rebuild()
    }
    func rebuild() {
        let started = ProcessInfo.processInfo.systemUptime
        defer {
            let elapsed = (ProcessInfo.processInfo.systemUptime - started) * 1000
            rebuildSamples.append(elapsed)
            if rebuildSamples.count > 60 { rebuildSamples.removeFirst() }
            performanceLabel.stringValue = String(format: "View %.1f ms · scan %.2f s", elapsed, scanMilliseconds / 1000)
        }
        let selected = selectedRow()?.key
        let now = Date().timeIntervalSince1970
        let servers = remote.values.sorted { $0.host < $1.host }
        let stale = [(local.map { now - $0.observedAt > 30 } ?? false)] + servers.map { now - $0.observedAt > 35 }
        if cachedAgentGeneration != agentGeneration || stale != cachedStale {
            var all: [OverviewRow] = []
            if let local { all += local.agents.map { OverviewRow(agent: $0, host: "This Mac", local: true, stale: stale[0]) } }
            for (index, snapshot) in servers.enumerated() { all += snapshot.agents.map { OverviewRow(agent: $0, host: snapshot.host, local: false, stale: stale[index + 1]) } }
            all.removeAll { $0.unattributed }
            // Decorate once: path parsing and localized comparisons are expensive on every keystroke.
            orderedRows = all.map { (row: $0, project: $0.project, working: !$0.stale && $0.agent.state == "Working") }.sorted {
                if $0.working != $1.working { return $0.working }
                let project = $0.project.localizedStandardCompare($1.project)
                if project != .orderedSame { return project == .orderedAscending }
                let host = $0.row.host.localizedStandardCompare($1.row.host)
                if host != .orderedSame { return host == .orderedAscending }
                return ($0.row.agent.pid, $0.row.key) < ($1.row.agent.pid, $1.row.key)
            }.map { $0.row }
            searchCorpus = orderedRows.map { row in
                [row.agent.kind, row.agent.cwd ?? "", row.agent.task ?? "", row.agent.title ?? "", row.agent.activity ?? "", row.agent.update ?? "", row.agent.git?.origin ?? "", row.agent.git?.branch ?? "", row.agent.git?.worktree ?? "", row.host].joined(separator: " ").lowercased()
            }
            cachedAgentGeneration = agentGeneration; cachedStale = stale
        }
        let all = orderedRows
        statusItem?.button?.title = ""
        let state = connectionState
        let machines = state?["machines"] as? [[String: Any]] ?? []
        connection.stringValue = machines.isEmpty ? "No machines connected · Edit Machines… to configure hosts" : machines.compactMap { machine in
            guard let host = machine["host"] as? String else { return nil }
            let phase = machine["state"] as? String ?? "starting"
            let description: String
            switch phase {
            case "connected": description = "connected"
            case "waiting-for-vpn", "waiting-for-stable-vpn": description = host.hasSuffix(".local") ? "waiting for network" : "waiting for VPN"
            case "cooldown": description = "retrying later"
            default: description = phase.replacingOccurrences(of: "-", with: " ")
            }
            return "\(host) · \(description)"
        }.joined(separator: "     ")
        if let error = state?["config_error"] as? String { connection.stringValue += " · Config error: " + error }
        if !hostScans.isEmpty { connection.stringValue += " · Collecting: " + hostScans.sorted().joined(separator: ", ") }
        if !hostFailures.isEmpty {
            connection.stringValue += " · " + hostFailures.keys.sorted().map { host in
                let seconds = max(0, Int((hostNextScan[host] ?? Date()).timeIntervalSinceNow.rounded(.up)))
                return "\(host) unavailable; refresh again in \(seconds)s"
            }.joined(separator: " · ")
        }

        let query = search.stringValue.lowercased()
        rows = query.isEmpty ? all : zip(all, searchCorpus).compactMap { row, text in text.contains(query) ? row : nil }
        if activeOnly.state == .on {
            rows.removeAll { $0.stale || !["Working", "Waiting for input"].contains($0.agent.state) }
        }
        summary.stringValue = "\(rows.count) sessions"
        heading.stringValue = "Agents · \(rows.count)"
        window.title = "Agent overview · \(rows.count) sessions"
        items = []
        do {
            var groups: [String: [OverviewRow]] = [:]
            for row in rows { groups[groupIdentity(row).0, default: []].append(row) }
            let orderedGroups = groups.compactMap { key, group -> (key: String, rows: [OverviewRow], identity: (String, String, String), working: Bool)? in
                guard let first = group.first else { return nil }
                return (key: key, rows: group, identity: groupIdentity(first), working: group.contains { !$0.stale && $0.agent.state == "Working" })
            }.sorted {
                if $0.working != $1.working { return $0.working }
                let order = $0.identity.1.localizedStandardCompare($1.identity.1)
                return order == .orderedSame ? $0.key < $1.key : order == .orderedAscending
            }
            for entry in orderedGroups {
                let key = entry.key
                let group = entry.rows
                let identity = entry.identity
                if knownGroups.insert(key).inserted && !savedExpandedGroups.contains(key) { collapsedGroups.insert(key) }
                items.append(.group(key: key, title: identity.1, subtitle: identity.2, count: group.count))
                if !collapsedGroups.contains(key) { items += group.map(OverviewItem.agent) }
            }
        }
        emptyState.isHidden = !rows.isEmpty
        emptyTitle.stringValue = all.isEmpty ? (scanning ? "Looking for agents…" : "No agents running") : "No matching agents"
        emptyHint.stringValue = all.isEmpty ? "Start a Claude or Codex session, then reopen or refresh this overview." : (activeOnly.state == .on ? "Try a different search or turn off Active only to include idle and stale sessions." : "Try a different search.")
        if items != renderedItems || expandedAgents != renderedExpandedAgents {
            let updateStarted = ProcessInfo.processInfo.systemUptime
            let old = renderedItems
            if old.isEmpty || table.numberOfRows != old.count {
                table.reloadData(); fullReloads += 1
            } else if items != old {
                var prefix = 0, suffix = 0
                while prefix < min(old.count, items.count), old[prefix] == items[prefix] { prefix += 1 }
                while suffix < min(old.count, items.count) - prefix,
                      old[old.count - suffix - 1] == items[items.count - suffix - 1] { suffix += 1 }
                NSAnimationContext.runAnimationGroup { context in
                    context.duration = 0; context.allowsImplicitAnimation = false
                    table.beginUpdates()
                    if old.count - suffix > prefix { table.removeRows(at: IndexSet(integersIn: prefix..<(old.count - suffix)), withAnimation: []) }
                    if items.count - suffix > prefix { table.insertRows(at: IndexSet(integersIn: prefix..<(items.count - suffix)), withAnimation: []) }
                    table.endUpdates()
                }
                if prefix > 0, items.indices.contains(prefix - 1), case .group = items[prefix - 1] {
                    table.reloadData(forRowIndexes: IndexSet(integer: prefix - 1), columnIndexes: IndexSet(integer: 0))
                }
                incrementalUpdates += 1
            } else {
                let changed = expandedAgents.symmetricDifference(renderedExpandedAgents)
                let indexes = IndexSet(items.indices.filter { if case let .agent(row) = items[$0] { return changed.contains(row.key) }; return false })
                table.noteHeightOfRows(withIndexesChanged: indexes)
                table.reloadData(forRowIndexes: indexes, columnIndexes: IndexSet(integer: 0))
                incrementalUpdates += 1
            }
            renderedItems = items; renderedExpandedAgents = expandedAgents
            let visible = table.rows(in: table.visibleRect)
            if visible.location != NSNotFound, visible.length > 0 {
                for index in visible.location..<NSMaxRange(visible) {
                    if let cell = table.view(atColumn: 0, row: index, makeIfNecessary: false) as? OverviewCell {
                        for button in cell.rowButtons { button.tag = index }
                    }
                }
            }
            tableUpdateSamples.append((ProcessInfo.processInfo.systemUptime - updateStarted) * 1000)
            if tableUpdateSamples.count > 60 { tableUpdateSamples.removeFirst() }
        }
        if let selected, let index = displayIndex(for: selected) { table.selectRowIndexes(IndexSet(integer: index), byExtendingSelection: false) }
        updateSelection()
    }
    func selectedRow() -> OverviewRow? {
        if items.indices.contains(table.selectedRow), case let .agent(row) = items[table.selectedRow] { return row }
        return nil
    }
    func numberOfRows(in tableView: NSTableView) -> Int { items.count }
    func tableView(_ tableView: NSTableView, isGroupRow row: Int) -> Bool { guard items.indices.contains(row) else { return false }; if case .group = items[row] { return true }; return false }
    func tableView(_ tableView: NSTableView, shouldSelectRow row: Int) -> Bool { guard items.indices.contains(row) else { return false }; if case .group = items[row] { return false }; return true }
    func tableView(_ tableView: NSTableView, heightOfRow row: Int) -> CGFloat {
        guard items.indices.contains(row) else { return 112 }
        if case .group = items[row] { return 42 }
        if case let .agent(agent) = items[row], expandedAgents.contains(agent.key) { return agent.agent.kind.lowercased() == "codex" && agent.agent.sessionId != nil ? 390 : 252 }
        return 112
    }
    @objc func toggleAgent(_ sender: NSButton) {
        let started = ProcessInfo.processInfo.systemUptime
        defer { recordClick(started) }
        guard items.indices.contains(sender.tag), case let .agent(row) = items[sender.tag] else { return }
        if expandedAgents.contains(row.key) { expandedAgents.remove(row.key) } else { expandedAgents.insert(row.key) }
        persistExpansion()
        rebuild()
    }
    @objc func openRowProject(_ sender: NSButton) {
        guard items.indices.contains(sender.tag), case let .agent(row) = items[sender.tag], row.local, let cwd = row.agent.cwd else { return }
        NSWorkspace.shared.open(URL(fileURLWithPath: cwd))
    }
    @objc func copyRowSession(_ sender: NSButton) {
        guard items.indices.contains(sender.tag), case let .agent(row) = items[sender.tag], let id = row.agent.sessionId else { return }
        NSPasteboard.general.clearContents(); NSPasteboard.general.setString(id, forType: .string)
    }
    func controlPanel(for row: OverviewRow) -> AgentControlPanel {
        if let panel = controlPanels[row.key] { return panel }
        let panel = AgentControlPanel()
        panel.perform = { [weak self] action, input, completion in
            guard let self, let session = row.agent.sessionId,
                  session.count == 36, session.allSatisfy({ $0.isHexDigit || $0 == "-" }) else {
                completion(["ok": false, "error": "Session identity unavailable."]); return
            }
            let cliPath = self.cli ?? "/opt/homebrew/opt/hey-boss/libexec/bin/hey-boss"
            DispatchQueue.global(qos: .userInitiated).async {
                let process = Process(), output = Pipe(), stdin = Pipe()
                process.standardOutput = output; process.standardInput = stdin; process.standardError = FileHandle.nullDevice
                if row.local {
                    process.executableURL = URL(fileURLWithPath: cliPath)
                    process.arguments = ["agent-control", "--thread", session, action]
                } else {
                    process.executableURL = URL(fileURLWithPath: "/usr/bin/ssh")
                    process.arguments = ["-o", "BatchMode=yes", "-o", "ConnectTimeout=5", "-o", "ConnectionAttempts=1", "-o", "ServerAliveInterval=5", "-o", "ServerAliveCountMax=1", row.host,
                        "for controller in ~/.local/bin/hey-boss-scanner ~/.local/bin/hey-boss /opt/homebrew/opt/hey-boss/libexec/bin/hey-boss /opt/homebrew/bin/hey-boss /usr/local/bin/hey-boss; do if test -x \"$controller\"; then exec \"$controller\" agent-control --thread \(session) \(action); fi; done; exit 127"]
                }
                var response: [String: Any] = ["ok": false, "error": "Control connection unavailable. The remote machine may need the updated CLI and owning-server configuration."]
                defer { try? output.fileHandleForReading.close(); try? stdin.fileHandleForWriting.close() }
                do {
                    let data = try JSONSerialization.data(withJSONObject: input)
                    try process.run()
                    DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 48) {
                        if process.isRunning { Darwin.kill(process.processIdentifier, SIGKILL) }
                    }
                    try stdin.fileHandleForWriting.write(contentsOf: data); try stdin.fileHandleForWriting.close()
                    let bytes = try readScannerOutput(output.fileHandleForReading)
                    process.waitUntilExit()
                    if process.terminationStatus == 0, let result = try JSONSerialization.jsonObject(with: bytes) as? [String: Any] { response = result }
                } catch {
                    response = ["ok": false, "error": "Control connection failed. Check its state before retrying a pending action."]
                    if process.isRunning { Darwin.kill(process.processIdentifier, SIGKILL); process.waitUntilExit() }
                }
                let result = response
                onMain { completion(result) }
            }
        }
        if controlPanels.count >= 200,
           let key = controlPanels.first(where: { !$0.value.busy && !expandedAgents.contains($0.key) })?.key {
            controlPanels.removeValue(forKey: key)
        }
        controlPanels[row.key] = panel
        return panel
    }
    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row index: Int) -> NSView? {
        guard items.indices.contains(index) else { return nil }
        if case let .group(key, title, subtitle, count) = items[index] {
            let cell = OverviewCell()
            let disclosure = OverviewDisclosureButton(image: NSImage(systemSymbolName: collapsedGroups.contains(key) ? "chevron.right" : "chevron.down", accessibilityDescription: "Collapse or expand group") ?? NSImage(size: NSSize(width: 16, height: 16)), target: self, action: #selector(toggleGroup))
            disclosure.isBordered = false
            disclosure.tag = index
            let label = NSTextField(labelWithString: "\(title)  ·  \(count) \(count == 1 ? "agent" : "agents")")
            label.font = .systemFont(ofSize: 17, weight: .semibold)
            let location = NSTextField(labelWithString: subtitle)
            location.font = .systemFont(ofSize: 11)
            location.textColor = .secondaryLabelColor
            location.lineBreakMode = .byTruncatingMiddle
            location.toolTip = subtitle
            for view in [disclosure, label, location] { view.translatesAutoresizingMaskIntoConstraints = false; cell.addSubview(view) }
            NSLayoutConstraint.activate([
                disclosure.leadingAnchor.constraint(equalTo: cell.leadingAnchor, constant: 6), disclosure.centerYAnchor.constraint(equalTo: cell.centerYAnchor), disclosure.widthAnchor.constraint(equalToConstant: 16),
                label.leadingAnchor.constraint(equalTo: disclosure.trailingAnchor, constant: 8), label.centerYAnchor.constraint(equalTo: cell.centerYAnchor),
                location.leadingAnchor.constraint(equalTo: label.trailingAnchor, constant: 14), location.centerYAnchor.constraint(equalTo: cell.centerYAnchor), location.trailingAnchor.constraint(lessThanOrEqualTo: cell.trailingAnchor, constant: -12)
            ])
            let hitTarget = OverviewDisclosureButton(title: "", target: self, action: #selector(toggleGroup))
            hitTarget.isBordered = false
            hitTarget.tag = index
            hitTarget.toolTip = collapsedGroups.contains(key) ? "Expand repository" : "Collapse repository"
            hitTarget.setAccessibilityLabel("\(title), \(count) agents, \(collapsedGroups.contains(key) ? "collapsed" : "expanded")")
            disclosure.setAccessibilityElement(false)
            hitTarget.translatesAutoresizingMaskIntoConstraints = false
            cell.addSubview(hitTarget)
            cell.rowButtons.append(hitTarget)
            NSLayoutConstraint.activate([
                hitTarget.leadingAnchor.constraint(equalTo: cell.leadingAnchor), hitTarget.trailingAnchor.constraint(equalTo: cell.trailingAnchor),
                hitTarget.topAnchor.constraint(equalTo: cell.topAnchor), hitTarget.bottomAnchor.constraint(equalTo: cell.bottomAnchor)
            ])
            return cell
        }
        guard case let .agent(row) = items[index] else { return nil }
        let expanded = expandedAgents.contains(row.key)
        if let cell = rowCells[row.key], rowCellModels[row.key] == row, rowCellExpanded[row.key] == expanded {
            for button in cell.rowButtons { button.tag = index }
            return cell
        }
        let cell = OverviewCell()
        let toggle = OverviewDisclosureButton(image: NSImage(systemSymbolName: expanded ? "chevron.down" : "chevron.right", accessibilityDescription: expanded ? "Collapse agent" : "Expand agent") ?? NSImage(), target: self, action: #selector(toggleAgent))
        toggle.isBordered = false
        toggle.tag = index
        toggle.toolTip = expanded ? "Hide details" : "Show session, PID and discovery details"
        cell.rowButtons.append(toggle)
        func badge(_ text: String, color: NSColor = .secondaryLabelColor) -> NSTextField {
            let field = NSTextField(labelWithString: " " + text + " ")
            field.font = .systemFont(ofSize: 10, weight: .medium)
            field.textColor = color
            field.drawsBackground = true
            field.backgroundColor = color.withAlphaComponent(0.09)
            field.wantsLayer = true
            field.layer?.cornerRadius = 4
            field.layer?.masksToBounds = true
            return field
        }
        var badges: [NSView] = [badge(row.agent.kind), badge(row.host)]
        if let branch = row.agent.git?.branch { badges.append(badge(branch)) }
        badges.append(badge(row.stateLabel, color: !row.stale && row.agent.state == "Working" ? .systemGreen : .secondaryLabelColor))
        let badgeLine = NSStackView(views: badges)
        badgeLine.orientation = .horizontal; badgeLine.spacing = 6; badgeLine.alignment = .centerY
        func label(_ text: String, font: NSFont, color: NSColor, lines: Int) -> NSTextField {
            let field = NSTextField(wrappingLabelWithString: text)
            field.font = font; field.textColor = color; field.maximumNumberOfLines = lines
            field.lineBreakMode = .byWordWrapping
            (field.cell as? NSTextFieldCell)?.truncatesLastVisibleLine = true
            cell.track(field)
            return field
        }
        let title = label(row.chatLabel, font: .systemFont(ofSize: 13, weight: .semibold), color: .labelColor, lines: 1)
        let progressText = row.agent.update ?? row.agent.task ?? (row.unattributed ? "Live process; no usable session metadata." : "No public progress message yet.")
        let progress = label(progressText, font: .systemFont(ofSize: 12), color: .secondaryLabelColor, lines: expanded ? 3 : 2)
        let activity = label([row.agent.activity ?? "Activity unavailable", agentRelativeTime(row.agent.activityAt)].compactMap { $0 }.joined(separator: " · "), font: .systemFont(ofSize: 11), color: .tertiaryLabelColor, lines: 1)
        var lines: [NSView] = [badgeLine, title, progress, activity]
        if expanded {
            let directorySource = row.agent.cwdSource == "turn_context" ? "Current turn" : "Saved / process directory"
            let details = ["Task: \(row.taskLabel)", "\(directorySource): \(row.agent.cwd ?? "unavailable")", "Worktree: \(row.agent.git?.worktree ?? row.agent.cwd ?? "unavailable")", "Session: \(row.agent.sessionId ?? "unavailable") · PID: \(row.agent.pid)", "Discovery: \(row.agent.evidence)"].joined(separator: "\n")
            let field = label(details, font: .systemFont(ofSize: 11), color: .secondaryLabelColor, lines: 7)
            field.isSelectable = true
            lines.append(field)
            var actions: [NSView] = []
            if row.local, row.agent.cwd != nil {
                let button = NSButton(title: "Open folder", target: self, action: #selector(openRowProject)); button.controlSize = .small; button.tag = index
                cell.rowButtons.append(button); actions.append(button)
            }
            if row.agent.sessionId != nil {
                let button = NSButton(title: "Copy session", target: self, action: #selector(copyRowSession)); button.controlSize = .small; button.tag = index
                cell.rowButtons.append(button); actions.append(button)
            }
            if !actions.isEmpty { let bar = NSStackView(views: actions); bar.orientation = .horizontal; bar.spacing = 8; lines.append(bar) }
            if row.agent.kind.lowercased() == "codex", row.agent.sessionId != nil {
                let panel = controlPanel(for: row)
                panel.removeFromSuperview()
                lines.append(panel)
            }
        }
        let body = NSStackView(views: lines)
        body.orientation = .vertical; body.alignment = .leading; body.spacing = 4
        for view in [toggle, body] { view.translatesAutoresizingMaskIntoConstraints = false; cell.addSubview(view) }
        NSLayoutConstraint.activate([
            toggle.leadingAnchor.constraint(equalTo: cell.leadingAnchor, constant: 8), toggle.topAnchor.constraint(equalTo: cell.topAnchor, constant: 9), toggle.widthAnchor.constraint(equalToConstant: 18), toggle.heightAnchor.constraint(equalToConstant: 18),
            body.leadingAnchor.constraint(equalTo: toggle.trailingAnchor, constant: 10), body.trailingAnchor.constraint(equalTo: cell.trailingAnchor, constant: -14), body.topAnchor.constraint(equalTo: cell.topAnchor, constant: 9), body.bottomAnchor.constraint(lessThanOrEqualTo: cell.bottomAnchor, constant: -8),
            title.widthAnchor.constraint(equalTo: body.widthAnchor), progress.widthAnchor.constraint(equalTo: body.widthAnchor), activity.widthAnchor.constraint(equalTo: body.widthAnchor)
        ])
        if let panel = lines.compactMap({ $0 as? AgentControlPanel }).first { panel.widthAnchor.constraint(equalTo: body.widthAnchor).isActive = true }
        for field in lines.compactMap({ $0 as? NSTextField }) { field.widthAnchor.constraint(equalTo: body.widthAnchor).isActive = true }
        if rowCells.count >= 200, let key = rowCells.keys.first { rowCells.removeValue(forKey: key); rowCellModels.removeValue(forKey: key); rowCellExpanded.removeValue(forKey: key) }
        rowCells[row.key] = cell; rowCellModels[row.key] = row; rowCellExpanded[row.key] = expanded
        return cell
    }
    func tableViewSelectionDidChange(_ notification: Notification) { updateSelection() }
    func updateSelection() {
        openProject.isEnabled = false
        copySession.isEnabled = false
        openProject.isHidden = true
        copySession.isHidden = true
    }
    @objc func openSelectedProject() { if let row = selectedRow(), row.local, let cwd = row.agent.cwd { NSWorkspace.shared.open(URL(fileURLWithPath: cwd)) } }
    @objc func copySelectedSession() { if let id = selectedRow()?.agent.sessionId { NSPasteboard.general.clearContents(); NSPasteboard.general.setString(id, forType: .string) } }
}

// Versioned request/reply actions share the authenticated notification transport.
// Only enumerated actions run; websites are opened in the user's normal browser.
final class ActionHTTP: NSObject, URLSessionDataDelegate, URLSessionTaskDelegate {
    var bytes = Data()
    var response: HTTPURLResponse?
    var session: URLSession?
    var done = false
    let completion: (Result<[String: Any], Error>) -> Void
    init(_ request: URLRequest, completion: @escaping (Result<[String: Any], Error>) -> Void) {
        self.completion = completion
        super.init()
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 5
        config.timeoutIntervalForResource = 6
        session = URLSession(configuration: config, delegate: self, delegateQueue: nil)
        session?.dataTask(with: request).resume()
    }
    func finish(_ result: Result<[String: Any], Error>) {
        guard !done else { return }; done = true
        completion(result)
        session?.invalidateAndCancel(); session = nil
    }
    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse, completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
        guard let http = response as? HTTPURLResponse, response.expectedContentLength <= 131072 else {
            completionHandler(.cancel); finish(.failure(StorageError(description: "Website response exceeds 128 KiB"))); return
        }
        self.response = http; completionHandler(.allow)
    }
    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        guard bytes.count + data.count <= 131072 else { finish(.failure(StorageError(description: "Website response exceeds 128 KiB"))); return }
        bytes.append(data)
    }
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil) // Return redirect headers; never escape the selected origin.
    }
    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        if let error { finish(.failure(error)); return }
        guard let response else { finish(.failure(StorageError(description: "Website did not return HTTP"))); return }
        var result: [String: Any] = ["status": response.statusCode, "headers": response.allHeaderFields.reduce(into: [String: String]()) { $0[String(describing: $1.key)] = String(describing: $1.value) }]
        if let text = String(data: bytes, encoding: .utf8) { result["body"] = text; result["encoding"] = "utf-8" }
        else { result["body"] = bytes.base64EncodedString(); result["encoding"] = "base64" }
        finish(.success(result))
    }
}

final class DesktopActions {
    static let clipboardByteLimit = 128 * 1024
    struct Site { let generation: String?; let owner: String; let url: URL; let host: String?; let remotePort: Int?; let localPort: Int? }
    let queue = DispatchQueue(label: "hey-boss.desktop-actions")
    var sites: [String: Site] = [:]
    var completed: [String: (String, [String: Any], Bool)] = [:]
    var completionOrder: [String] = []
    var inFlight: Set<String> = []
    var requests: [String: ActionHTTP] = [:]
    var pasteboard: () -> NSPasteboard = { .general }
    var openWebsite: (URL, @escaping (Bool) -> Void) -> Void = { url, completion in onMain { completion(NSWorkspace.shared.open(url)) } }
    var forward: (String, Int, Int?) throws -> Int
    var cancel: (String, Int, Int) -> Void
    init(cli: String?) {
        forward = { host, port, local in
            guard let cli else { throw StorageError(description: "Companion CLI unavailable") }
            var arguments = ["companion", "forward", host, String(port)]
            if let local { arguments += ["--local-port", String(local)] }
            let value = try DesktopActions.command(cli, arguments)
            guard let number = Int(value.trimmingCharacters(in: .whitespacesAndNewlines)), number > 0, number <= 65535 else { throw StorageError(description: "Invalid browser forward") }
            return number
        }
        cancel = { host, local, remote in if let cli { _ = try? DesktopActions.command(cli, ["companion", "cancel-forward", host, String(local), String(remote)]) } }
    }
    static func command(_ executable: String, _ args: [String]) throws -> String {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("hey-boss-action-" + UUID().uuidString)
        guard FileManager.default.createFile(atPath: file.path, contents: nil) else { throw StorageError(description: "Cannot capture companion reply") }
        defer { try? FileManager.default.removeItem(at: file) }
        let output = try FileHandle(forWritingTo: file); defer { try? output.close() }
        let process = Process(); process.executableURL = URL(fileURLWithPath: executable); process.arguments = args
        process.standardOutput = output; process.standardError = FileHandle.nullDevice
        let ended = DispatchSemaphore(value: 0); process.terminationHandler = { _ in ended.signal() }
        try process.run()
        if ended.wait(timeout: .now() + 3) == .timedOut { Darwin.kill(process.processIdentifier, SIGKILL); throw StorageError(description: "Companion action timed out") }
        guard process.terminationStatus == 0 else { throw StorageError(description: "Browser tunnel unavailable; reconnect the companion") }
        let input = try FileHandle(forReadingFrom: file); defer { try? input.close() }
        return String(decoding: try input.read(upToCount: 1024) ?? Data(), as: UTF8.self)
    }
    func handle(_ request: Request, send: @escaping ([String: Any]) -> Void) {
        queue.async { self.route(request, send: send) }
    }
    func route(_ request: Request, send: @escaping ([String: Any]) -> Void) {
        let payload = request.question ?? ""
        guard payload.utf8.count <= 262144, let data = payload.data(using: .utf8),
              let envelope = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let id = envelope["id"] as? String, !id.isEmpty, id.utf8.count <= 128,
              let method = envelope["method"] as? String, let params = envelope["params"] as? [String: Any],
              let version = envelope["version"] as? Int, version == 1 else {
            send(["task_id":"action", "status":"error", "result":"{\"version\":1,\"error\":{\"code\":-32600,\"message\":\"Invalid action envelope or unsupported version\"}}"]); return
        }
        let owner = request.bridge_host ?? request.source_host ?? "This Mac"
        let key = owner + ":" + (request.bridge_generation ?? "local") + ":" + id
        let isClipboard = method == "clipboard.copy" || method == "clipboard.paste"
        if request.bridge_host != nil {
            let stale = sites.filter { $0.value.owner == owner && $0.value.generation != request.bridge_generation }.map { $0.key }
            for id in stale { release(id) }
        }
        func emit(_ result: Result<[String: Any], Error>) {
            self.queue.async {
                let body: [String: Any]; let success: Bool
                switch result {
                case .success(let value): body = ["version":1,"id":id,"result":value]; success = true
                case .failure(let error): body = ["version":1,"id":id,"error":["code":-32000,"message":(error as? StorageError)?.description ?? error.localizedDescription]]; success = false
                }
                self.inFlight.remove(key); self.requests.removeValue(forKey: key)
                // Clipboard requests and results are transient, never replayed or retained.
                if success && !isClipboard {
                    self.completed[key] = (payload, body, success); self.completionOrder.append(key)
                    while self.completionOrder.count > 32 { self.completed.removeValue(forKey: self.completionOrder.removeFirst()) }
                }
                self.send(body, id: id, success: success, reply: send)
            }
        }
        if !isClipboard, let cached = completed[key] {
            if cached.0 == payload { self.send(cached.1, id: id, success: cached.2, reply: send) }
            else { self.send(["version":1,"id":id,"error":["code":-32600,"message":"Request ID reused with different payload"]], id: id, success: false, reply: send) }
            return
        }
        guard inFlight.count < 16, !inFlight.contains(key) else {
            self.send(["version":1,"id":id,"error":["code":-32002,"message":"Action already running or action limit reached"]], id: id, success: false, reply: send); return
        }
        inFlight.insert(key)
        do {
            switch method {
            case "capabilities": emit(.success(["methods":["capabilities","browser.open","browser.authorize","browser.request","browser.close","clipboard.copy","clipboard.paste"],"protocol":1,"http_response_limit":131072,"clipboard_byte_limit":Self.clipboardByteLimit,"browser":"system default","requests":"HTTP to selected website origin"] ))
            case "clipboard.copy":
                guard params.count == 1, let base64 = params["base64"] as? String,
                      base64.utf8.count <= ((Self.clipboardByteLimit + 2) / 3) * 4,
                      let bytes = Data(base64Encoded: base64), bytes.count <= Self.clipboardByteLimit,
                      bytes.base64EncodedString() == base64, let text = String(data: bytes, encoding: .utf8) else {
                    throw StorageError(description: "Expected only base64 containing UTF-8 text of at most 128 KiB")
                }
                onMain {
                    let pasteboard = self.pasteboard()
                    pasteboard.clearContents()
                    guard pasteboard.setString(text, forType: .string) else {
                        emit(.failure(StorageError(description: "Cannot write clipboard text"))); return
                    }
                    emit(.success(["copied":true]))
                }
            case "clipboard.paste":
                guard params.isEmpty else { throw StorageError(description: "Clipboard paste expects empty params") }
                onMain {
                    let text = self.pasteboard().string(forType: .string) ?? ""
                    guard text.utf8.count <= Self.clipboardByteLimit else {
                        emit(.failure(StorageError(description: "Clipboard text exceeds 128 KiB"))); return
                    }
                    emit(.success(["base64":Data(text.utf8).base64EncodedString()]))
                }
            case "browser.open", "browser.authorize":
                guard sites.count < 32, let raw = params["url"] as? String, raw.utf8.count <= 8192,
                      var url = URLComponents(string: raw), ["http","https"].contains(url.scheme?.lowercased() ?? ""),
                      let hostname = url.host, !hostname.isEmpty, url.user == nil, url.password == nil, url.url != nil else { throw StorageError(description: "Expected an HTTP(S) website URL; 32 sessions maximum") }
                var port: Int?; var local: Int?; var host: String?
                var callback: URL?
                if method == "browser.authorize" {
                    let redirects = url.queryItems?.filter { $0.name == "redirect_uri" } ?? []
                    guard url.scheme?.lowercased() == "https", redirects.count == 1,
                          let value = redirects.first?.value, let redirect = URLComponents(string: value),
                          redirect.scheme == "http", let hostname = redirect.host,
                          ["localhost", "127.0.0.1"].contains(hostname.lowercased()),
                          redirect.user == nil, redirect.password == nil, redirect.fragment == nil,
                          let remote = redirect.port, remote > 0, remote <= 65535, let target = redirect.url else {
                        throw StorageError(description: "Expected an HTTPS authorization URL with one HTTP loopback redirect_uri and an explicit port")
                    }
                    callback = target
                    if let bridge = request.bridge_host {
                        guard !sites.values.contains(where: { $0.localPort == remote }) else {
                            throw StorageError(description: "Callback port is already forwarded; finish the existing login first")
                        }
                        let forwarded = try forward(bridge, remote, remote)
                        guard forwarded == remote else {
                            cancel(bridge, forwarded, remote)
                            throw StorageError(description: "Callback forwarding must preserve the redirect port")
                        }
                        host = bridge; port = remote; local = forwarded
                    }
                } else if ["localhost","127.0.0.1","::1"].contains(hostname.lowercased()), let bridge = request.bridge_host {
                    let remote = url.port ?? (url.scheme == "https" ? 443 : 80)
                    guard remote > 0, remote <= 65535 else { throw StorageError(description: "Invalid website port") }
                    let forwarded = try forward(bridge, remote, nil)
                    host = bridge; port = remote; local = forwarded; url.host = "127.0.0.1"; url.port = forwarded
                }
                guard let target = url.url else { throw StorageError(description: "Invalid website URL") }
                let session = UUID().uuidString.lowercased()
                let site = Site(generation: request.bridge_generation, owner: owner, url: callback ?? target, host: host, remotePort: port, localPort: local)
                sites[session] = site // Reserve capacity while the browser opens.
                if callback != nil {
                    queue.asyncAfter(deadline: .now() + 300) { [weak self] in self?.release(session) }
                }
                openWebsite(target) { opened in self.queue.async {
                    guard self.sites[session] != nil else { emit(.failure(StorageError(description: "Connection changed while opening website; open again"))); return }
                    if opened { self.sites[session] = site; emit(.success(["session":session,"url":target.absoluteString,"source_url":raw,"opened":true])) }
                    else { self.release(session); emit(.failure(StorageError(description: "Default browser could not open website"))) }
                } }
            case "browser.request", "browser.close":
                guard let session = params["session"] as? String, let site = sites[session], site.owner == owner, site.generation == request.bridge_generation else { throw StorageError(description: "Unknown website session for this connection; reopen after app restart") }
                if method == "browser.close" {
                    release(session)
                    emit(.success(["released":true,"session":session])); return
                }
                for field in ["path", "method", "body"] { if let value = params[field], !(value is NSNull), !(value is String) { throw StorageError(description: field + " must be a string") } }
                let path = params["path"] as? String ?? "/"
                let verb = (params["method"] as? String ?? "GET").uppercased()
                guard path.hasPrefix("/"), !path.hasPrefix("//"), path.utf8.count <= 8192,
                      ["GET","POST","PUT","PATCH","DELETE","HEAD","OPTIONS"].contains(verb),
                      var origin = URLComponents(url: site.url, resolvingAgainstBaseURL: false) else { throw StorageError(description: "Expected an origin-relative path and supported HTTP method") }
                origin.path = ""; origin.query = nil; origin.fragment = nil
                guard let base = origin.url, let target = URL(string: path, relativeTo: base)?.absoluteURL,
                      target.host == base.host, target.port == base.port, target.scheme == base.scheme else { throw StorageError(description: "Requests must stay within the selected website origin") }
                var http = URLRequest(url: target); http.httpMethod = verb
                if let body = params["body"] as? String { guard body.utf8.count <= 131072 else { throw StorageError(description: "Request body exceeds 128 KiB") }; http.httpBody = body.data(using: .utf8) }
                if let rawHeaders = params["headers"] {
                    guard let headers = rawHeaders as? [String: String] else { throw StorageError(description: "Headers must be a string-valued object") }
                    let tokens = CharacterSet(charactersIn: "!#$%&'*+-.^_`|~").union(.alphanumerics)
                    guard headers.count <= 32, headers.allSatisfy({ !$0.key.isEmpty && $0.key.utf8.count <= 256 && $0.key.unicodeScalars.allSatisfy { $0.isASCII && tokens.contains($0) } && $0.value.utf8.count <= 8192 && !$0.value.contains(where: { $0.isNewline || $0.isASCII && $0.asciiValue.map { $0 < 32 || $0 == 127 } == true }) && !["host","connection","content-length","transfer-encoding"].contains($0.key.lowercased()) }) else { throw StorageError(description: "Invalid request headers") }
                    for (name,value) in headers { http.setValue(value, forHTTPHeaderField: name) }
                }
                requests[key] = ActionHTTP(http, completion: emit)
            default: throw StorageError(description: "Unsupported desktop action: " + method)
            }
        } catch { emit(.failure(error)) }
    }
    func release(_ session: String) {
        guard let site = sites.removeValue(forKey: session) else { return }
        if let host = site.host, let local = site.localPort, let remote = site.remotePort { cancel(host, local, remote) }
        let keys = completed.filter { ($0.value.1["result"] as? [String: Any])?["session"] as? String == session }.map { $0.key }
        for key in keys { completed.removeValue(forKey: key) }
        completionOrder.removeAll { keys.contains($0) }
    }
    func send(_ body: [String: Any], id: String, success: Bool, reply: ([String: Any]) -> Void) {
        do { let data = try JSONSerialization.data(withJSONObject: body, options: [.sortedKeys]); reply(["task_id":id,"status":success ? "ok" : "error","result":String(decoding:data,as:UTF8.self)]) }
        catch { reply(["task_id":id,"status":"error","result":"{\"error\":{\"message\":\"Cannot encode action response\"}}"] ) }
    }
}

// Match the bundled desktop icon for direct development/audit runs.
// Installed builds use Hey Boss.app and its persistent Launch Services identity.
func applicationIcon() -> NSImage {
    let size = NSSize(width: 512, height: 512)
    let image = NSImage(size: size, flipped: false) { _ in
        NSColor(srgbRed: 0.24, green: 0.29, blue: 0.72, alpha: 1).setFill()
        let tile = NSRect(x: 32, y: 32, width: 448, height: 448)
        NSBezierPath(roundedRect: tile, xRadius: 100, yRadius: 100).fill()
        if let symbol = NSImage(systemSymbolName: "doc.text.fill", accessibilityDescription: nil)?
            .withSymbolConfiguration(.init(pointSize: 266, weight: .medium))?
            .withSymbolConfiguration(.init(paletteColors: [.white])) {
            let height: CGFloat = 302
            let width = height * symbol.size.width / symbol.size.height
            symbol.draw(in: NSRect(x: (512 - width) / 2, y: (512 - height) / 2, width: width, height: height))
        }
        return true
    }
    image.isTemplate = false
    image.accessibilityDescription = "Markdown Editor"
    return image
}

// MARK: - Artifact and Markdown editor

/// Watch the file and its directory: editors commonly save by replacing the inode.
final class LocalFileWatch {
    let url: URL
    let changed: () -> Void
    private var file: DispatchSourceFileSystemObject?
    private var directory: DispatchSourceFileSystemObject?
    private var pending: DispatchWorkItem?
    init(_ url: URL, changed: @escaping () -> Void) {
        self.url = url; self.changed = changed
        let descriptor = Darwin.open(url.deletingLastPathComponent().path, O_EVTONLY)
        if descriptor >= 0 {
            let source = DispatchSource.makeFileSystemObjectSource(fileDescriptor: descriptor, eventMask: [.write, .rename, .delete], queue: .main)
            source.setEventHandler { [weak self] in
                guard let self, self.watchFile() else { return }
                self.schedule()
            }
            source.setCancelHandler { Darwin.close(descriptor) }
            directory = source; source.resume()
        }
        _ = watchFile()
    }
    @discardableResult private func watchFile() -> Bool {
        let descriptor = Darwin.open(url.path, O_EVTONLY)
        if descriptor >= 0, let file {
            var previous = stat(), current = stat()
            if fstat(file.handle, &previous) == 0, fstat(descriptor, &current) == 0,
               previous.st_dev == current.st_dev, previous.st_ino == current.st_ino {
                Darwin.close(descriptor); return false
            }
        }
        let existed = file != nil
        file?.cancel(); file = nil
        guard descriptor >= 0 else { return existed }
        let source = DispatchSource.makeFileSystemObjectSource(fileDescriptor: descriptor, eventMask: [.write, .extend, .rename, .delete, .revoke], queue: .main)
        source.setEventHandler { [weak self] in self?.schedule() }
        source.setCancelHandler { Darwin.close(descriptor) }
        file = source; source.resume()
        return true
    }
    private func schedule() {
        pending?.cancel()
        let work = DispatchWorkItem { [weak self] in self?.changed() }
        pending = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.08, execute: work)
    }
    deinit { pending?.cancel(); file?.cancel(); directory?.cancel() }
}

final class QuickFilePreview: NSObject, NSWindowDelegate {
    static var windows: [URL: QuickFilePreview] = [:]
    let window: NSWindow
    let preview: QLPreviewView
    var circuit: ConversationMediaView?
    let url: URL
    var watcher: LocalFileWatch?
    static func open(_ url: URL) {
        if let existing = windows[url] { existing.window.makeKeyAndOrderFront(nil); NSApp.activate(ignoringOtherApps: true); return }
        let viewer = QuickFilePreview(url); windows[url] = viewer
        viewer.window.makeKeyAndOrderFront(nil); NSApp.activate(ignoringOtherApps: true)
    }
    init(_ url: URL) {
        self.url = url
        window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 960, height: 740), styleMask: [.titled, .closable, .miniaturizable, .resizable], backing: .buffered, defer: false)
        preview = QLPreviewView(frame: .zero, style: .normal)!
        super.init()
        window.title = url.lastPathComponent; window.representedURL = url
        window.isReleasedWhenClosed = false; window.delegate = self; window.center()
        preview.autoresizingMask = [.width, .height]; preview.autostarts = true
        window.contentView = preview; preview.previewItem = url as NSURL
        if ["falstad", "circuit"].contains(url.pathExtension.lowercased()) {
            let view = ConversationMediaView(); circuit = view; view.close.isHidden = true
            window.contentView = view; reloadCircuit()
        }
        watcher = LocalFileWatch(url) { [weak self] in
            guard let self, FileManager.default.fileExists(atPath: self.url.path) else { return }
            if self.circuit != nil { self.reloadCircuit() } else { self.preview.refreshPreviewItem() }
        }
    }
    private func reloadCircuit() {
        guard let circuit else { return }
        do {
            let size = try url.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0
            guard size <= 1024 * 1024 else { throw StorageError(description: "Circuit exceeds the size limit.") }
            let data = try Data(contentsOf: url)
            guard String(data: data, encoding: .utf8) != nil else { throw StorageError(description: "Expected UTF-8 Falstad text.") }
            circuit.displayCircuit(data, title: url.lastPathComponent)
        } catch { circuit.clear(); circuit.title.stringValue = error.localizedDescription; circuit.isHidden = false }
    }
    func windowDidBecomeKey(_ notification: Notification) { NativeArtifactEditor.installMenu() }
    func windowWillClose(_ notification: Notification) { watcher = nil; circuit?.clear(); preview.close(); Self.windows.removeValue(forKey: url) }
}

struct ArtifactLaunch: Codable {
    var project: String
    var id: String? = nil
    var host: String? = nil
    var title: String? = nil
    var body: String? = nil
    var issue: Int? = nil
    var file: String? = nil
    var skillSession: String? = nil
    var recoveryID: String? = nil
}
struct ArtifactDocument: Codable {
    var id: String
    var title: String
    var body: String
    var version: Int
}
struct ArtifactSave: Codable {
    var title: String
    var body: String
    var version: Int
    var requestID = UUID().uuidString
}
struct ArtifactWriteFailure: LocalizedError {
    let code: String
    let message: String
    var errorDescription: String? { message }
}
struct ArtifactRecovery: Codable {
    var launch: ArtifactLaunch
    var title: String
    var body: String
    var savedTitle: String
    var savedBody: String
    var version: Int
    var pending: ArtifactSave?
}

/// All transitions run on the main queue. A durable pending snapshot is written
/// before an RPC; an uncertain reply retries exactly that snapshot and request ID.
final class ArtifactEditingSession {
    var launch: ArtifactLaunch
    let journal: URL
    var title = "Untitled artifact"
    var body = ""
    var savedTitle = ""
    var savedBody = ""
    var version = 0
    var pending: ArtifactSave?
    var saving = false
    var ready = false
    var timer: Timer?
    var failure: String?
    var changed: () -> Void = {}
    var writer: ((ArtifactSave, @escaping (Result<ArtifactDocument, Error>) -> Void) -> Void)?
    var dirty: Bool { ready && (title != savedTitle || body != savedBody || pending != nil) }
    init(launch: ArtifactLaunch, journalRoot: URL) {
        self.launch = launch
        // Stable, filesystem-safe key without exposing document titles in filenames.
        let key = [launch.project, launch.host ?? "", launch.file ?? launch.id ?? UUID().uuidString].joined(separator: "\0")
        let digest = SHA256.hash(data: Data(key.utf8)).map { String(format: "%02x", $0) }.joined()
        let recoveryID = launch.recoveryID ?? digest
        self.launch.recoveryID = recoveryID
        journal = journalRoot.appendingPathComponent(recoveryID + ".json")
        if let data = try? Data(contentsOf: journal), let recovery = try? JSONDecoder().decode(ArtifactRecovery.self, from: data) {
            self.launch = recovery.launch; title = recovery.title; body = recovery.body
            savedTitle = recovery.savedTitle; savedBody = recovery.savedBody; version = recovery.version; pending = recovery.pending
            // Only unsent work takes precedence over the current server/file revision.
            ready = pending != nil || title != savedTitle || body != savedBody
        }
    }
    func adopt(_ document: ArtifactDocument) {
        launch.id = document.id; title = document.title; body = document.body
        savedTitle = title; savedBody = body; version = document.version; ready = true; failure = nil
        do { try persist() } catch { failure = error.localizedDescription }
        changed()
    }
    func change(title: String, body: String) {
        guard ready else { return }
        self.title = title; self.body = body; failure = nil
        timer?.invalidate()
        timer = Timer.scheduledTimer(withTimeInterval: 0.35, repeats: false) { [weak self] _ in self?.flush() }
        changed()
    }
    func persist() throws {
        let root = journal.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let record = ArtifactRecovery(launch: launch, title: title, body: body, savedTitle: savedTitle, savedBody: savedBody, version: version, pending: pending)
        try JSONEncoder().encode(record).write(to: journal, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: journal.path)
    }
    func flush() {
        timer?.invalidate(); timer = nil
        guard ready, dirty else { return }
        if !saving, writer != nil, pending == nil { pending = ArtifactSave(title: title, body: body, version: version) }
        do { try persist() } catch { failure = "Cannot preserve draft: " + error.localizedDescription; changed(); return }
        guard !saving, let writer else { return }
        let request = pending!
        saving = true; failure = nil; changed()
        writer(request) { [weak self] result in
            guard let self else { return }
            self.saving = false
            switch result {
            case .success(let document):
                self.launch.id = document.id; self.version = document.version
                self.savedTitle = request.title; self.savedBody = request.body; self.pending = nil
                do { try self.persist() } catch { self.failure = error.localizedDescription }
                if self.dirty { self.flush() }
            case .failure(let error):
                self.failure = error.localizedDescription
                if let rejection = error as? ArtifactWriteFailure, rejection.code == "invalid_input" {
                    // A definite validation rejection was never committed. Let corrected
                    // text form a new request rather than replaying an invalid snapshot.
                    self.pending = nil
                    do { try self.persist() } catch { self.failure = error.localizedDescription }
                    if self.title != request.title || self.body != request.body { self.flush() }
                } else if let rejection = error as? ArtifactWriteFailure, ["conflict", "not_found"].contains(rejection.code) {
                    self.timer?.invalidate(); self.timer = nil
                } else {
                    self.timer = Timer.scheduledTimer(withTimeInterval: 5, repeats: false) { [weak self] _ in self?.flush() }
                }
            }
            self.changed()
        }
    }
}

final class ArtifactBackend {
    let launch: ArtifactLaunch
    let cli: String
    init(_ launch: ArtifactLaunch, cli: String? = nil) {
        self.launch = launch
        self.cli = cli ?? ProcessInfo.processInfo.environment["HEY_BOSS_CLI_PATH"] ?? "/opt/homebrew/bin/hey-boss"
    }
    func request(_ arguments: [String], body: String? = nil, command: String = "artifact", completion: @escaping (Result<Data, Error>) -> Void) {
        let executable = cli, context = launch
        DispatchQueue.global(qos: .userInitiated).async {
            let root = FileManager.default.temporaryDirectory.appendingPathComponent("hb-artifact-" + UUID().uuidString)
            defer { try? FileManager.default.removeItem(at: root) }
            do {
                try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
                let input = root.appendingPathComponent("input.md"), output = root.appendingPathComponent("output.json")
                try Data((body ?? "").utf8).write(to: input)
                FileManager.default.createFile(atPath: output.path, contents: nil, attributes: [.posixPermissions: 0o600])
                let stdin = try FileHandle(forReadingFrom: input), stdout = try FileHandle(forWritingTo: output)
                defer { try? stdin.close(); try? stdout.close() }
                let process = Process(); process.executableURL = URL(fileURLWithPath: executable)
                process.arguments = command == "skill" ? ["skill", "--json"] + arguments : [command, "--json", "--agent", "human:boss", "--project", context.project] + (context.host.map { ["--host", $0] } ?? []) + arguments
                process.currentDirectoryURL = root
                var env = ProcessInfo.processInfo.environment
                for key in ["HEY_BOSS_ISSUE_HOST", "HEY_BOSS_ISSUE_PROJECT", "HEY_BOSS_AGENT_ID", "CODEX_THREAD_ID"] { env.removeValue(forKey: key) }
                process.environment = env; process.standardInput = stdin; process.standardOutput = stdout; process.standardError = FileHandle.nullDevice
                let done = DispatchSemaphore(value: 0); process.terminationHandler = { _ in done.signal() }
                try process.run()
                if done.wait(timeout: .now() + (command == "skill" ? 660 : command == "artifact" && arguments.first == "sync" ? 310 : 30)) != .success {
                    process.terminate()
                    if done.wait(timeout: .now() + 2) != .success { kill(process.processIdentifier, SIGKILL); process.waitUntilExit() }
                    throw StorageError(description: "Connection timed out. Draft is preserved; retrying…")
                }
                let data = try Data(contentsOf: output)
                if process.terminationStatus != 0 {
                    let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
                    if let error = json?["error"] as? [String: Any], let code = error["code"] as? String, let message = error["message"] as? String {
                        throw ArtifactWriteFailure(code: code, message: message)
                    }
                    throw StorageError(description: "Could not save. Draft is preserved; retrying…")
                }
                onMain { completion(.success(data)) }
            } catch { onMain { completion(.failure(error)) } }
        }
    }
    static func document(_ data: Data) throws -> ArtifactDocument {
        struct Response: Decodable { let artifact: ArtifactDocument }
        return try JSONDecoder().decode(Response.self, from: data).artifact
    }
}

struct ArtifactImageInput {
    let url: URL?
    let bytes: Data?
    let name: String
    static func containsImages(_ pasteboard: NSPasteboard) -> Bool {
        if pasteboard.availableType(from: [.png, .tiff]) != nil { return true }
        return (pasteboard.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL] ?? [])
            .contains { UTType(filenameExtension: $0.pathExtension)?.conforms(to: .image) == true }
    }
    static func read(_ pasteboard: NSPasteboard) -> [ArtifactImageInput] {
        let files = (pasteboard.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL] ?? [])
        if !files.isEmpty {
            return files.filter { UTType(filenameExtension: $0.pathExtension)?.conforms(to: .image) == true }
                .map { ArtifactImageInput(url: $0, bytes: nil, name: $0.lastPathComponent) }
        }
        for (type, name) in [(NSPasteboard.PasteboardType.png, "Pasted image.png"), (.tiff, "Pasted image.tiff")] {
            if let data = pasteboard.data(forType: type) { return [ArtifactImageInput(url: nil, bytes: data, name: name)] }
        }
        return []
    }
    func contents() throws -> (data: Data, name: String) {
        if let url {
            let values = try url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey])
            guard values.isRegularFile == true, (values.fileSize ?? Int.max) <= 10 * 1024 * 1024 else { throw StorageError(description: "Choose an image up to 10 MiB.") }
        }
        let data = try bytes ?? Data(contentsOf: url!)
        guard data.count <= 10 * 1024 * 1024, let source = CGImageSourceCreateWithData(data as CFData, nil), CGImageSourceGetCount(source) > 0 else { throw StorageError(description: "Cannot read this image. Choose an image up to 10 MiB.") }
        if let type = CGImageSourceGetType(source) as String?, ![UTType.png.identifier, UTType.jpeg.identifier, UTType.gif.identifier, UTType.webP.identifier].contains(type) {
            let options: [CFString: Any] = [kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceThumbnailMaxPixelSize: 4096, kCGImageSourceCreateThumbnailWithTransform: true]
            guard let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else { throw StorageError(description: "Cannot decode image") }
            let output = NSMutableData()
            guard let destination = CGImageDestinationCreateWithData(output, UTType.png.identifier as CFString, 1, nil) else { throw StorageError(description: "Cannot convert image") }
            CGImageDestinationAddImage(destination, image, nil)
            guard CGImageDestinationFinalize(destination), output.length <= 10 * 1024 * 1024 else { throw StorageError(description: "Choose an image up to 10 MiB.") }
            return (output as Data, (name as NSString).deletingPathExtension + ".png")
        }
        return (data, name)
    }
    func copy(beside document: URL) throws -> String {
        let image = try contents(), directory = document.deletingPathExtension().appendingPathExtension("assets")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let digest = SHA256.hash(data: image.data).map { String(format: "%02x", $0) }.joined()
        let file = directory.appendingPathComponent(String(digest.prefix(16)) + "-" + image.name)
        if !FileManager.default.fileExists(atPath: file.path) { try image.data.write(to: file, options: .atomic) }
        return (directory.lastPathComponent + "/" + file.lastPathComponent).addingPercentEncoding(withAllowedCharacters: .urlPathAllowed)!
    }
}

class ArtifactDocumentText: NSTextView {
    override func setFrameSize(_ newSize: NSSize) {
        let widthChanged = abs(newSize.width - frame.width) > 0.5
        super.setFrameSize(newSize)
        guard widthChanged else { return }
        let inset = NSSize(width: max(32, (newSize.width - 720) / 2), height: 40)
        if textContainerInset != inset { textContainerInset = inset }
    }
}

final class ArtifactMarkdownText: ArtifactDocumentText {
    var importImages: (([ArtifactImageInput], Int) -> Void)?
    var prepareMarkdown: ((NSRect) -> Void)?
    static let ruleAttribute = NSAttributedString.Key("artifactHorizontalRule")
    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        guard let manager = layoutManager, let container = textContainer else { return }
        let origin = textContainerOrigin
        let glyphs = manager.glyphRange(forBoundingRect: dirtyRect.offsetBy(dx: -origin.x, dy: -origin.y), in: container)
        NSColor.separatorColor.setStroke()
        manager.enumerateLineFragments(forGlyphRange: glyphs) { rect, _, _, range, _ in
            let offset = manager.characterIndexForGlyph(at: range.location)
            guard manager.temporaryAttribute(Self.ruleAttribute, atCharacterIndex: offset, effectiveRange: nil) != nil else { return }
            let path = NSBezierPath(); path.lineWidth = 1
            path.move(to: NSPoint(x: origin.x + rect.minX + container.lineFragmentPadding, y: origin.y + rect.midY))
            path.line(to: NSPoint(x: origin.x + rect.maxX - container.lineFragmentPadding, y: origin.y + rect.midY))
            path.stroke()
        }
    }
    override func prepareContent(in rect: NSRect) {
        prepareMarkdown?(rect)
        super.prepareContent(in: rect)
    }
    static let taskPattern = try! NSRegularExpression(pattern: #"^[ \t]*(?:>[ \t]*)*(?:[-*+]|[0-9]+[.)])[ \t]+(\[[ xX]\])(?=[ \t\r\n]|$)"#)
    func taskMarker(at offset: Int) -> NSRange? {
        let source = string as NSString
        guard offset >= 0, offset <= source.length else { return nil }
        let line = source.lineRange(for: NSRange(location: offset, length: 0))
        let value = source.substring(with: line)
        guard let match = Self.taskPattern.firstMatch(in: value, range: NSRange(location: 0, length: (value as NSString).length)) else { return nil }
        // A task-looking line inside a fenced code example is still plain text.
        guard !insideCodeFence(at: line.location) else { return nil }
        return NSRange(location: line.location + match.range(at: 1).location, length: 3)
    }
    func insideCodeFence(at offset: Int) -> Bool {
        var fence: (Character, Int)?
        (string as NSString).substring(to: offset).enumerateLines { value, _ in
            let trimmed = value.trimmingCharacters(in: .whitespaces)
            guard let first = trimmed.first, first == "`" || first == "~" else { return }
            let count = trimmed.prefix(while: { $0 == first }).count
            guard count >= 3 else { return }
            if let current = fence {
                if first == current.0, count >= current.1, trimmed.dropFirst(count).trimmingCharacters(in: .whitespaces).isEmpty { fence = nil }
            } else { fence = (first, count) }
        }
        return fence != nil
    }
    @discardableResult func toggleTask(at offset: Int) -> Bool {
        guard isEditable, let marker = taskMarker(at: offset) else { return false }
        let state = NSRange(location: marker.location + 1, length: 1)
        let checked = (string as NSString).substring(with: state) != " "
        replace(state, with: checked ? " " : "x", selection: selectedRange())
        return true
    }
    override func mouseDown(with event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)
        let offset = characterIndexForInsertion(at: point)
        if event.clickCount == 1, event.modifierFlags.intersection([.shift, .command, .option, .control]).isEmpty,
           isEditable, let marker = taskMarker(at: offset), let manager = layoutManager, let container = textContainer {
            let glyphs = manager.glyphRange(forCharacterRange: marker, actualCharacterRange: nil)
            let rect = manager.boundingRect(forGlyphRange: glyphs, in: container).offsetBy(dx: textContainerOrigin.x, dy: textContainerOrigin.y)
            if rect.contains(point) { window?.makeFirstResponder(self); toggleTask(at: offset); return }
        }
        super.mouseDown(with: event)
    }
    static func escapedLabel(_ label: String) -> String {
        label.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "[", with: "\\[").replacingOccurrences(of: "]", with: "\\]").replacingOccurrences(of: "\n", with: " ")
    }
    static func markdownLink(_ label: String, _ destination: String) -> String {
        let allowed = CharacterSet.urlFragmentAllowed.union(CharacterSet(charactersIn: "%#[]")).subtracting(CharacterSet(charactersIn: "<>\\\"\n\r\t "))
        return "[" + escapedLabel(label) + "](<" + (destination.addingPercentEncoding(withAllowedCharacters: allowed) ?? destination) + ">)"
    }
    func linkSelection() -> (range: NSRange, label: String, destination: String) {
        let selection = selectedRange(), source = string as NSString
        let regex = try! NSRegularExpression(pattern: #"(?<!!)\[((?:\\.|[^\]\\])*)\]\((?:<([^>\n]*)>|([^\s\n]*))\)"#)
        let line = source.lineRange(for: selection)
        if let match = regex.matches(in: string, range: line).first(where: { $0.range.location <= selection.location && NSMaxRange($0.range) >= NSMaxRange(selection) }) {
            let label = source.substring(with: match.range(at: 1)).replacingOccurrences(of: "\\[", with: "[").replacingOccurrences(of: "\\]", with: "]").replacingOccurrences(of: "\\\\", with: "\\")
            let destination = source.substring(with: match.range(at: match.range(at: 2).location == NSNotFound ? 3 : 2))
            return (match.range, label, destination)
        }
        return (selection, source.substring(with: selection), "")
    }
    override func paste(_ sender: Any?) {
        let images = ArtifactImageInput.read(.general)
        if isEditable, !images.isEmpty, let importImages { importImages(images, selectedRange().location) }
        else { pasteAsPlainText(sender) }
    }
    override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation {
        if isEditable, ArtifactImageInput.containsImages(sender.draggingPasteboard) { return .copy }
        return super.draggingEntered(sender)
    }
    override func draggingUpdated(_ sender: NSDraggingInfo) -> NSDragOperation {
        if isEditable, ArtifactImageInput.containsImages(sender.draggingPasteboard) { return .copy }
        return super.draggingUpdated(sender)
    }
    override func prepareForDragOperation(_ sender: NSDraggingInfo) -> Bool {
        if isEditable, ArtifactImageInput.containsImages(sender.draggingPasteboard) { return true }
        return super.prepareForDragOperation(sender)
    }
    override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        let images = ArtifactImageInput.read(sender.draggingPasteboard)
        if isEditable, !images.isEmpty, let importImages {
            importImages(images, characterIndexForInsertion(at: convert(sender.draggingLocation, from: nil))); return true
        }
        return super.performDragOperation(sender)
    }
    func replace(_ range: NSRange, with replacement: String, selection: NSRange) {
        breakUndoCoalescing()
        guard isEditable, shouldChangeText(in: range, replacementString: replacement) else { return }
        textStorage?.replaceCharacters(in: range, with: replacement)
        didChangeText(); setSelectedRange(selection); scrollRangeToVisible(selection)
        breakUndoCoalescing()
    }
    func wrap(_ marker: String) {
        let selection = selectedRange(), source = string as NSString, width = (marker as NSString).length
        // A pair of stars is bold, not two independently toggled italics.
        var starRun = 0
        if marker == "*" {
            var cursor = selection.location
            while cursor > 0 && source.substring(with: NSRange(location: cursor - 1, length: 1)) == "*" { starRun += 1; cursor -= 1 }
        }
        if (marker != "*" || starRun % 2 == 1), selection.location >= width, NSMaxRange(selection) + width <= source.length,
           source.substring(with: NSRange(location: selection.location - width, length: width)) == marker,
           source.substring(with: NSRange(location: NSMaxRange(selection), length: width)) == marker {
            replace(NSRange(location: selection.location - width, length: selection.length + 2 * width), with: source.substring(with: selection), selection: NSRange(location: selection.location - width, length: selection.length))
        } else {
            replace(selection, with: marker + source.substring(with: selection) + marker, selection: NSRange(location: selection.location + width, length: selection.length))
        }
    }
    func prefixLines(_ prefix: String) {
        let source = string as NSString, selection = selectedRange()
        let effective = NSRange(location: selection.location, length: max(0, selection.length - (selection.length > 0 ? 1 : 0)))
        let range = source.lineRange(for: effective)
        let value = source.substring(with: range), trailing = value.hasSuffix("\n")
        var lines = value.components(separatedBy: "\n")
        if trailing { lines.removeLast() }
        let heading = prefix.hasPrefix("#"), numbered = prefix == "1. ", task = prefix == "- [ ] "
        let pattern = heading ? "^#{1,6} " : "^(?:[-*+] |[0-9]+\\. )(?:\\[[ xX]\\] )?"
        let regex = try! NSRegularExpression(pattern: pattern)
        let markers = lines.map { line -> String in
            guard let match = regex.firstMatch(in: line, range: NSRange(location: 0, length: (line as NSString).length)) else { return "" }
            return (line as NSString).substring(with: match.range)
        }
        let removing = markers.allSatisfy { marker in
            if heading { return marker == prefix }
            if task { return marker.contains("[") }
            if numbered { return marker.first?.isNumber == true && !marker.contains("[") }
            return ["- ", "* ", "+ "].contains(marker)
        }
        let replacements = lines.enumerated().map { index, line -> String in
            let marker = removing ? "" : numbered ? "\(index + 1). " : prefix
            return marker + String(line.dropFirst(markers[index].count))
        }
        let result = replacements.joined(separator: "\n") + (trailing ? "\n" : "")
        let nextSelection: NSRange
        if selection.length == 0 {
            let oldWidth = (markers[0] as NSString).length
            let newWidth = (replacements[0] as NSString).length - (lines[0] as NSString).length + oldWidth
            nextSelection = NSRange(location: range.location + max(newWidth, selection.location - range.location - oldWidth + newWidth), length: 0)
        } else { nextSelection = NSRange(location: range.location, length: (result as NSString).length) }
        replace(range, with: result, selection: nextSelection)
    }
    override func insertTab(_ sender: Any?) {
        if !indentLines(outdent: false) { super.insertTab(sender) }
    }
    override func insertBacktab(_ sender: Any?) {
        if !indentLines(outdent: true) { super.insertBacktab(sender) }
    }
    private func indentLines(outdent: Bool) -> Bool {
        guard isEditable, !hasMarkedText() else { return false }
        let source = string as NSString, selection = selectedRange()
        let effective = NSRange(location: selection.location, length: max(0, selection.length - 1))
        let range = source.lineRange(for: effective)
        let prefix = try! NSRegularExpression(pattern: #"^((?:[ \t]*>[ \t]?)*)([ \t]*)"#)
        let list = try! NSRegularExpression(pattern: #"^(?:[-*+]|([0-9]+)[.)])(?:[ \t]+|$)"#)
        var edits: [(range: NSRange, value: String)] = []
        var offset = range.location
        repeat {
            let lineRange = source.lineRange(for: NSRange(location: offset, length: 0))
            let line = source.substring(with: lineRange) as NSString
            let match = prefix.firstMatch(in: line as String, range: NSRange(location: 0, length: line.length))!
            let whitespace = match.range(at: 2)
            let marker = list.firstMatch(in: line.substring(from: NSMaxRange(whitespace)), range: NSRange(location: 0, length: line.length - NSMaxRange(whitespace)))
            if !outdent, selection.length == 0, marker == nil { return false }
            let indent = line.substring(with: whitespace)
            let removed = outdent ? (indent.hasPrefix("\t") ? 1 : indent.prefix(while: { $0 == " " }).prefix(2).count) : 0
            if !outdent || removed > 0 {
                edits.append((NSRange(location: offset + whitespace.location, length: removed), outdent ? "" : "  "))
            }
            // CommonMark only allows a list starting at 1 to interrupt a paragraph.
            if !outdent, let number = marker?.range(at: 1), number.location != NSNotFound {
                let numberRange = NSRange(location: offset + NSMaxRange(whitespace) + number.location, length: number.length)
                if source.substring(with: numberRange) != "1" { edits.append((numberRange, "1")) }
            }
            offset = NSMaxRange(lineRange)
        } while offset < NSMaxRange(range)
        guard !edits.isEmpty else { return true }
        func mapped(_ position: Int) -> Int {
            position + edits.reduce(0) { delta, edit in
                guard edit.range.location <= position else { return delta }
                return delta + (edit.value as NSString).length - min(edit.range.length, position - edit.range.location)
            }
        }
        let replacement = NSMutableString(string: source.substring(with: range))
        for edit in edits.reversed() {
            replacement.replaceCharacters(in: NSRange(location: edit.range.location - range.location, length: edit.range.length), with: edit.value)
        }
        let start = mapped(selection.location), end = mapped(NSMaxRange(selection))
        replace(range, with: replacement as String, selection: NSRange(location: start, length: end - start))
        return true
    }
    override func insertNewline(_ sender: Any?) {
        guard !hasMarkedText(), selectedRange().length == 0 else { super.insertNewline(sender); return }
        let source = string as NSString, selection = selectedRange()
        let line = source.substring(with: source.lineRange(for: selection))
        let regex = try! NSRegularExpression(pattern: "^(\\s*)([-*+] |[0-9]+\\. )(\\[[ xX]\\] )?")
        guard let match = regex.firstMatch(in: line, range: NSRange(location: 0, length: (line as NSString).length)) else { super.insertNewline(sender); return }
        let prefix = (line as NSString).substring(with: match.range)
        if line.trimmingCharacters(in: .whitespacesAndNewlines) == prefix.trimmingCharacters(in: .whitespacesAndNewlines) {
            let start = source.lineRange(for: selection).location
            replace(NSRange(location: start, length: selection.location - start), with: "", selection: NSRange(location: start, length: 0)); return
        }
        var next = prefix.replacingOccurrences(of: "[x]", with: "[ ]").replacingOccurrences(of: "[X]", with: "[ ]")
        let marker = (line as NSString).substring(with: match.range(at: 2))
        if let number = Int(marker.dropLast(2)) { next = (line as NSString).substring(with: match.range(at: 1)) + "\(number + 1). " + (match.range(at: 3).location == NSNotFound ? "" : "[ ] ") }
        replace(selection, with: "\n" + next, selection: NSRange(location: selection.location + 1 + (next as NSString).length, length: 0))
    }
}

final class ArtifactEditorWindow: NSWindow {
    var command: ((String, Bool) -> Bool)?
    var lastScroll: TimeInterval = 0
    weak var webScrollView: WKWebView?
    private var smoothingWheel = false
    override func sendEvent(_ event: NSEvent) {
        if event.type == .leftMouseDown || event.type == .keyDown { cancelWheel() }
        if event.type == .scrollWheel {
            lastScroll = ProcessInfo.processInfo.systemUptime
            if let view = webScrollView, !view.isHiddenOrHasHiddenAncestor,
               view.bounds.contains(view.convert(event.locationInWindow, from: nil)),
               !event.hasPreciseScrollingDeltas, event.momentumPhase.isEmpty,
               event.scrollingDeltaX == 0, event.modifierFlags.intersection([.shift, .control, .option, .command]).isEmpty,
               !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion, let cg = event.cgEvent {
                let pixels = cg.getIntegerValueField(.scrollWheelEventPointDeltaAxis1)
                if pixels != 0 {
                    let point = view.convert(event.locationInWindow, from: nil)
                    smoothingWheel = true
                    view.callAsyncJavaScript("HeyBossHTML.wheel(delta, x, y)", arguments: ["delta": -Double(pixels), "x": point.x, "y": view.isFlipped ? point.y : view.bounds.height - point.y], in: nil, in: .page) { [weak self] result in
                        if case .failure = result { self?.sendUnsmoothedWheel(event) }
                    }
                    return
                }
            }
            cancelWheel()
        }
        super.sendEvent(event)
    }
    private func sendUnsmoothedWheel(_ event: NSEvent) { super.sendEvent(event) }
    private func cancelWheel() {
        guard smoothingWheel else { return }
        smoothingWheel = false
        webScrollView?.evaluateJavaScript("HeyBossHTML.cancelWheel()", completionHandler: nil)
    }
    override func orderOut(_ sender: Any?) { cancelWheel(); super.orderOut(sender) }
    override func resignKey() { cancelWheel(); super.resignKey() }
    override func newWindowForTab(_ sender: Any?) { _ = command?("n", false) }
    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        if flags.contains(.command), !flags.contains(.option), !flags.contains(.control),
           let key = event.charactersIgnoringModifiers?.lowercased() {
            if command?(key, flags.contains(.shift)) == true { return true }
        }
        if handleTextShortcut(event) { return true }
        return super.performKeyEquivalent(with: event)
    }
}

final class LibraryRow: NSTableCellView {
    let detail = NSTextField(labelWithString: "")
    override init(frame: NSRect) {
        super.init(frame: frame)
        let title = NSTextField(labelWithString: "")
        title.font = .systemFont(ofSize: 13, weight: .medium)
        detail.font = .systemFont(ofSize: 11); detail.textColor = .secondaryLabelColor
        for label in [title, detail] {
            label.lineBreakMode = .byTruncatingTail; label.translatesAutoresizingMaskIntoConstraints = false; addSubview(label)
            label.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 7).isActive = true
            label.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -7).isActive = true
        }
        title.bottomAnchor.constraint(equalTo: centerYAnchor).isActive = true
        detail.topAnchor.constraint(equalTo: centerYAnchor, constant: 2).isActive = true
        textField = title
    }
    required init?(coder: NSCoder) { fatalError() }
}

struct ArtifactLibraryDocument: Decodable {
    let id: String
    let title: String
    let preview: String?
    let updated_at: Double?
    var updatedDate: Date? { updated_at.map { Date(timeIntervalSince1970: $0 / 1_000) } }
}

final class ArtifactDocumentRow: NSTableCellView {
    var document: ArtifactLibraryDocument? { didSet {
        let date = document?.updatedDate.map { $0.formatted(date: .abbreviated, time: .omitted) } ?? ""
        let excerpt = (document?.preview ?? "").components(separatedBy: .newlines).filter { !$0.isEmpty }.joined(separator: " ")
        detail = [date, excerpt].filter { !$0.isEmpty }.joined(separator: "  ·  ")
        toolTip = document?.title; setAccessibilityLabel(document?.title); needsDisplay = true
    } }
    private var detail = ""
    override var isFlipped: Bool { true }
    override func draw(_ dirtyRect: NSRect) {
        guard let document else { return }
        let icon = NSImage(systemSymbolName: "doc.text", accessibilityDescription: nil)!
            .withSymbolConfiguration(.init(paletteColors: [.labelColor.withAlphaComponent(0.65)]))!
        icon.draw(in: NSRect(x: 12, y: 18, width: 18, height: 22), from: .zero, operation: .sourceOver, fraction: 1, respectFlipped: true, hints: nil)
        func label(_ value: String, _ rect: NSRect, _ font: NSFont, _ color: NSColor) {
            let style = NSMutableParagraphStyle(); style.lineBreakMode = .byTruncatingTail
            (value as NSString).draw(in: rect, withAttributes: [.font: font, .foregroundColor: color, .paragraphStyle: style])
        }
        label(document.title, NSRect(x: 46, y: 10, width: bounds.width - 62, height: 20), .systemFont(ofSize: 14, weight: .medium), .labelColor)
        label(detail, NSRect(x: 46, y: 33, width: bounds.width - 62, height: 18), .systemFont(ofSize: 12), .secondaryLabelColor)
    }
}

final class ArtifactLibraryView: NSView, NSTableViewDataSource, NSTableViewDelegate {
    let heading = NSTextField(labelWithString: "Documents")
    let subtitle = NSTextField(labelWithString: "")
    let scroll = NSScrollView()
    let list = NSTableView()
    let message = NSTextField(labelWithString: "Loading documents…")
    let detail = NSTextField(wrappingLabelWithString: "")
    let retry = NSButton(title: "Try again", target: nil, action: nil)
    let more = NSButton(title: "Load more documents", target: nil, action: nil)
    var documents: [ArtifactLibraryDocument] = []
    var open: (String) -> Void = { _ in }
    override var isFlipped: Bool { true }
    override init(frame: NSRect) {
        super.init(frame: frame)
        heading.font = .systemFont(ofSize: 24, weight: .semibold)
        subtitle.font = .systemFont(ofSize: 12); subtitle.textColor = .secondaryLabelColor
        let column = NSTableColumn(identifier: .init("document")); list.addTableColumn(column)
        list.headerView = nil; list.rowHeight = 64; list.intercellSpacing = .zero
        list.style = .plain; list.backgroundColor = .clear; list.focusRingType = .none
        list.dataSource = self; list.delegate = self; list.target = self; list.action = #selector(activate)
        list.setAccessibilityLabel("Documents"); list.columnAutoresizingStyle = .lastColumnOnlyAutoresizingStyle
        scroll.documentView = list; scroll.hasVerticalScroller = true; scroll.autohidesScrollers = true; scroll.drawsBackground = false
        scroll.scrollerStyle = .overlay; scroll.wantsLayer = true
        message.font = .systemFont(ofSize: 17, weight: .medium); message.alignment = .center
        detail.font = .systemFont(ofSize: 13); detail.textColor = .secondaryLabelColor; detail.alignment = .center
        retry.bezelStyle = .rounded; retry.isHidden = true
        more.bezelStyle = .inline; more.isBordered = false; more.isHidden = true
        [heading, subtitle, scroll, message, detail, retry, more].forEach { addSubview($0) }
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
    override func draw(_ dirtyRect: NSRect) { NSColor.textBackgroundColor.setFill(); bounds.fill() }
    func numberOfRows(in tableView: NSTableView) -> Int { documents.count }
    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        let id = NSUserInterfaceItemIdentifier("document")
        let cell = list.makeView(withIdentifier: id, owner: self) as? ArtifactDocumentRow ?? ArtifactDocumentRow(frame: .zero)
        cell.identifier = id; cell.document = documents[row]; return cell
    }
    @objc func activate() { if documents.indices.contains(list.selectedRow) { open(documents[list.selectedRow].id) } }
    func update(_ documents: [ArtifactLibraryDocument], project: String, query: String, loading: Bool, failed: Bool, hasMore: Bool, open: @escaping (String) -> Void) {
        let position = scroll.contentView.bounds.origin
        self.documents = documents; self.open = open; list.reloadData()
        scroll.contentView.scroll(to: position)
        heading.stringValue = project.isEmpty ? "Documents" : project
        subtitle.stringValue = loading ? "Loading…" : failed || project.isEmpty ? "" : "\(documents.count)\(hasMore ? "+" : "") \(documents.count == 1 ? "document" : "documents")"
        let empty = documents.isEmpty
        message.isHidden = !empty; detail.isHidden = !empty; scroll.isHidden = empty; retry.isHidden = !failed || !empty
        more.isHidden = !hasMore || empty; more.isEnabled = !loading
        more.title = failed ? "Couldn’t load more · Try again" : loading ? "Loading…" : "Load more documents"
        message.stringValue = failed ? "Couldn’t load documents" : loading ? "Loading documents…" : !query.isEmpty ? "No matching documents" : "No documents yet"
        detail.stringValue = failed ? "Try again, or choose another project." : loading ? "" : !query.isEmpty ? "Try a different title or a phrase from the document." : "Create a document or open a Markdown file."
        if project.isEmpty && !failed { message.stringValue = "Choose a project"; detail.stringValue = "Select a project in the sidebar to see its documents." }
        needsLayout = true
    }
    override func layout() {
        super.layout()
        let margin = max(24, (bounds.width - 800) / 2), width = max(1, bounds.width - margin * 2)
        heading.frame = NSRect(x: margin + 12, y: 24, width: width - 24, height: 32)
        subtitle.frame = NSRect(x: margin + 12, y: 63, width: width - 24, height: 18)
        scroll.frame = NSRect(x: margin, y: 100, width: width, height: max(0, bounds.height - 116 - (more.isHidden ? 0 : 36)))
        more.frame = NSRect(x: (bounds.width - 220) / 2, y: bounds.height - 44, width: 220, height: 28)
        let top = min(270, max(155, bounds.height * 0.4))
        message.frame = NSRect(x: margin, y: top, width: width, height: 30)
        detail.frame = NSRect(x: margin + 12, y: top + 44, width: width - 24, height: 48)
        retry.frame = NSRect(x: (bounds.width - 100) / 2, y: top + 104, width: 100, height: 32)
    }
}

/// Persist only navigation metadata. Drafts and document bodies stay in their own store.
final class ArtifactRecentDocuments {
    static let changed = Notification.Name("ArtifactRecentDocumentsChanged")
    let file: URL
    init(root: URL) { file = root.appendingPathComponent("recent-documents.json") }
    func read() -> [ArtifactLaunch] {
        guard let data = try? Data(contentsOf: file), let entries = try? JSONDecoder().decode([ArtifactLaunch].self, from: data) else { return [] }
        return entries
    }
    static func same(_ lhs: ArtifactLaunch, _ rhs: ArtifactLaunch) -> Bool {
        if let file = lhs.file { return file == rhs.file }
        return rhs.file == nil && lhs.id == rhs.id && lhs.project == rhs.project && lhs.host == rhs.host
    }
    func record(_ launch: ArtifactLaunch, title: String) {
        guard launch.file != nil || !(launch.id ?? "").isEmpty else { return }
        let entry = ArtifactLaunch(project: launch.project, id: launch.file == nil ? launch.id : nil, host: launch.file == nil ? launch.host : nil, title: title, file: launch.file)
        var entries = read(); entries.removeAll { Self.same($0, entry) }; entries.insert(entry, at: 0)
        do {
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            try JSONEncoder().encode(Array(entries.prefix(100))).write(to: file, options: .atomic)
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
            NotificationCenter.default.post(name: Self.changed, object: file)
        } catch { NSLog("Could not save recent documents: %@", error.localizedDescription) }
    }
}

/// One web-backed reading surface for HTML documents. The editing surface stays
/// native. Author scripts live in the same opaque-origin frame used on the web.
final class ArtifactHTMLScheme: NSObject, WKURLSchemeHandler, WKScriptMessageHandler {
    weak var reader: ArtifactHTMLReader?
    init(_ reader: ArtifactHTMLReader) { self.reader = reader }
    func webView(_ webView: WKWebView, start task: WKURLSchemeTask) {
        guard let reader else { task.didFailWithError(URLError(.cancelled)); return }
        reader.webView(webView, start: task)
    }
    func webView(_ webView: WKWebView, stop task: WKURLSchemeTask) { reader?.webView(webView, stop: task) }
    func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
        guard message.frameInfo.isMainFrame, message.frameInfo.request.url?.scheme == "hey-boss-preview",
              message.frameInfo.request.url?.host == "reader", let body = message.body as? [String: Any],
              let line = body["line"] as? Int, line > 0, let checked = body["checked"] as? Bool else { return }
        reader?.toggleTask(line, checked)
    }
}
final class ArtifactHTMLReader: NSObject, WKNavigationDelegate, WKUIDelegate, NSSearchFieldDelegate {
    let container = NSView()
    let search = NSSearchField()
    let searchBar = NSStackView()
    var document: ArtifactHTMLDocument?
    var loaded = false
    var imageLoader: (String, @escaping (Data?) -> Void) -> Void = { _, reply in reply(nil) }
    var failed: () -> Void = {}
    var toggleTask: (Int, Bool) -> Void = { _, _ in }
    var previewFrame: WKFrameInfo?
    private var tasks = Set<ObjectIdentifier>()
    private var built = false
    private var revision = 0
    private var embedWatches: [String: (watcher: LocalFileWatch, sources: Set<String>, data: Data?)] = [:]
    private var embedRevisions: [String: Int] = [:]
    lazy var view: WKWebView = {
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .nonPersistent()
        let bridge = ArtifactHTMLScheme(self)
        configuration.setURLSchemeHandler(bridge, forURLScheme: "hey-boss-preview")
        configuration.userContentController.add(bridge, name: "artifactTask")
        let view = WKWebView(frame: .zero, configuration: configuration)
        view.navigationDelegate = self; view.uiDelegate = self
        view.setValue(false, forKey: "drawsBackground")
        return view
    }()
    func load(_ document: ArtifactHTMLDocument) {
        let refresh = loaded && self.document != nil
        self.document = document; revision += 1
        if refresh {
            let current = revision
            view.callAsyncJavaScript("HeyBossHTML.reload(html)", arguments: ["html": document.document], in: nil, in: .page) { [weak self] result in
                guard let self, current == self.revision else { return }
                if case .failure = result { self.failed(); return }
                self.pruneEmbedWatches()
            }
            return
        }
        clearEmbedWatches()
        loaded = false; previewFrame = nil
        if !built {
            built = true
            search.placeholderString = "Find in document"; search.delegate = self; search.target = self; search.action = #selector(findNext)
            let previous = NSButton(title: "Previous", target: self, action: #selector(findPrevious))
            let next = NSButton(title: "Next", target: self, action: #selector(findNext))
            let close = NSButton(title: "Done", target: self, action: #selector(closeFind))
            searchBar.orientation = .horizontal; searchBar.spacing = 8
            searchBar.edgeInsets = NSEdgeInsets(top: 8, left: 16, bottom: 8, right: 16)
            [search, previous, next, close].forEach { searchBar.addArrangedSubview($0) }
            search.setContentHuggingPriority(.defaultLow, for: .horizontal)
            let stack = NSStackView(views: [searchBar, view]); stack.orientation = .vertical; stack.spacing = 0
            stack.translatesAutoresizingMaskIntoConstraints = false; container.addSubview(stack)
            NSLayoutConstraint.activate([
                stack.leadingAnchor.constraint(equalTo: container.leadingAnchor), stack.trailingAnchor.constraint(equalTo: container.trailingAnchor),
                stack.topAnchor.constraint(equalTo: container.topAnchor), stack.bottomAnchor.constraint(equalTo: container.bottomAnchor),
                view.widthAnchor.constraint(equalTo: stack.widthAnchor), searchBar.widthAnchor.constraint(equalTo: stack.widthAnchor)
            ])
            searchBar.isHidden = true
        }
        view.load(URLRequest(url: URL(string: "hey-boss-preview://reader/document?revision=" + UUID().uuidString)!))
    }
    func clear() {
        clearEmbedWatches()
        document = nil; loaded = false; previewFrame = nil; container.isHidden = true; revision += 1
        if built { view.stopLoading(); view.loadHTMLString("", baseURL: nil) }
    }
    private func clearEmbedWatches() {
        embedWatches.removeAll(); embedRevisions.removeAll()
    }
    private func watchEmbed(_ file: URL, source: String, data: Data?) {
        let path = file.standardizedFileURL.path
        if var existing = embedWatches[path] {
            existing.sources.insert(source)
            existing.data = data
            embedWatches[path] = existing
            return
        }
        let watcher = LocalFileWatch(file) { [weak self] in self?.refreshEmbed(at: path) }
        embedWatches[path] = (watcher: watcher, sources: [source], data: data)
    }
    private func refreshEmbed(at path: String) {
        guard loaded, document != nil, embedWatches[path] != nil else { return }
        let next = (embedRevisions[path] ?? 0) + 1
        embedRevisions[path] = next
        let file = URL(fileURLWithPath: path)
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let values = try? file.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey])
            let data: Data?
            if values?.isRegularFile == true, let size = values?.fileSize, size <= 1024 * 1024 {
                data = try? Data(contentsOf: file)
            } else { data = nil }
            let bounded = data.flatMap { $0.count <= 1024 * 1024 ? $0 : nil }
            onMain {
                guard let self, self.loaded, self.document != nil, self.embedRevisions[path] == next,
                      var entry = self.embedWatches[path] else { return }
                guard let bounded else { return }
                guard bounded != entry.data else { return }
                entry.data = bounded
                self.embedWatches[path] = entry
                let sources = Array(entry.sources)
                self.view.callAsyncJavaScript("HeyBossHTML.reloadLocalEmbeds(sources)", arguments: ["sources": sources], in: nil, in: .page, completionHandler: nil)
            }
        }
    }
    private func pruneEmbedWatches() {
        guard !embedWatches.isEmpty, loaded, document != nil else { return }
        let current = revision
        view.evaluateJavaScript("Array.from(document.querySelectorAll('.markdown iframe[data-local-html]'), f => f.dataset.localHtml)") { [weak self] result, _ in
            guard let self, current == self.revision, let active = result as? [String] else { return }
            let activeSet = Set(active)
            for (path, var entry) in self.embedWatches {
                entry.sources = entry.sources.intersection(activeSet)
                if entry.sources.isEmpty { self.embedWatches.removeValue(forKey: path); self.embedRevisions.removeValue(forKey: path) }
                else { self.embedWatches[path] = entry }
            }
        }
    }
    func find(backwards: Bool = false, show: Bool = false) {
        if show || search.stringValue.isEmpty { searchBar.isHidden = false; container.window?.makeFirstResponder(search); search.selectText(nil); return }
        let configuration = WKFindConfiguration(); configuration.backwards = backwards; configuration.wraps = true
        view.find(search.stringValue, configuration: configuration) { [weak self] result in
            self?.search.toolTip = result.matchFound ? nil : "No matches"
        }
    }
    @objc func findNext() { find() }
    @objc func findPrevious() { find(backwards: true) }
    @objc func closeFind() { searchBar.isHidden = true; container.window?.makeFirstResponder(view) }
    func controlTextDidChange(_ notification: Notification) { if !search.stringValue.isEmpty { find() } }
    func webView(_ webView: WKWebView, start task: WKURLSchemeTask) {
        guard let url = task.request.url, url.host == "reader", let document else { task.didFailWithError(URLError(.resourceUnavailable)); return }
        let key = ObjectIdentifier(task as AnyObject); tasks.insert(key)
        func reply(_ data: Data?, _ type: String, _ policy: String? = nil) {
            guard tasks.remove(key) != nil else { return }
            guard let data else { task.didFailWithError(URLError(.resourceUnavailable)); return }
            var headers = ["Content-Type": type, "Cache-Control": "no-store", "X-Content-Type-Options": "nosniff", "Referrer-Policy": "no-referrer"]
            if let policy { headers["Content-Security-Policy"] = policy }
            task.didReceive(HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: headers)!)
            task.didReceive(data); task.didFinish()
        }
        switch url.path {
        case "/document": reply(Data(document.document.utf8), "text/html; charset=utf-8")
        case "/html-preview": reply(Data(document.frame.utf8), "text/html; charset=utf-8", document.policy)
        case "/html-file":
            guard let source = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.first(where: { $0.name == "source" })?.value,
                  let file = URL(string: source), file.isFileURL, file.host == nil || file.host == "" || file.host == "localhost",
                  ["html", "htm"].contains(file.pathExtension.lowercased()) else { reply(nil, "text/html"); return }
            let current = revision
            DispatchQueue.global(qos: .userInitiated).async { [weak self] in
                let values = try? file.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey])
                let data: Data?
                if values?.isRegularFile == true, let size = values?.fileSize, size <= 1024 * 1024 {
                    data = try? Data(contentsOf: file)
                } else { data = nil }
                let bounded = data.flatMap { $0.count <= 1024 * 1024 ? $0 : nil }
                let content = bounded
                    ?? Data("<!doctype html><p>This local HTML file is unavailable or exceeds 1 MiB.</p>".utf8)
                onMain {
                    if let self, current == self.revision, self.document != nil { self.watchEmbed(file, source: source, data: bounded) }
                    reply(content, "text/html; charset=utf-8", document.policy)
                }
            }
        case "/image":
            guard let source = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.first(where: { $0.name == "source" })?.value else { reply(nil, "image/png"); return }
            imageLoader(source) { data in onMain { reply(data, "image/png") } }
        default: reply(nil, "text/plain")
        }
    }
    func webView(_ webView: WKWebView, stop task: WKURLSchemeTask) { tasks.remove(ObjectIdentifier(task as AnyObject)) }
    func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction, decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
        guard let url = action.request.url else { decisionHandler(.cancel); return }
        let internalURL = url.scheme == "hey-boss-preview" && url.host == "reader"
        if action.targetFrame?.isMainFrame == false {
            if (internalURL && url.path == "/html-preview") || (action.sourceFrame.isMainFrame && ((internalURL && url.path == "/html-file") || ["http", "https"].contains(url.scheme ?? ""))) { previewFrame = action.targetFrame; decisionHandler(.allow) }
            else { decisionHandler(.cancel) }
        } else if internalURL && url.path == "/document" || url.absoluteString == "about:blank" {
            decisionHandler(.allow)
        } else {
            if action.navigationType == .linkActivated && ["http", "https", "mailto"].contains(url.scheme ?? "") { NSWorkspace.shared.open(url) }
            decisionHandler(.cancel)
        }
    }
    func webView(_ webView: WKWebView, createWebViewWith configuration: WKWebViewConfiguration, for action: WKNavigationAction, windowFeatures: WKWindowFeatures) -> WKWebView? {
        if let url = action.request.url, ["http", "https"].contains(url.scheme ?? "") { NSWorkspace.shared.open(url) }
        return nil
    }
    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) { loaded = document != nil }
    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) { failed() }
    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        if (error as NSError).code != NSURLErrorCancelled { failed() }
    }
}

// Hey Talk's local inference helper returns mono PCM and word timestamps.
// Keep one model warm for the document; playback stays on the echo-cancelled graph.
final class ReaderVoice {
    private static var application: URL? {
        let files = FileManager.default, home = files.homeDirectoryForCurrentUser
        return [home.appendingPathComponent("Applications/Hey Talk.app"), URL(fileURLWithPath: "/Applications/Hey Talk.app")]
            .first { files.isExecutableFile(atPath: $0.appendingPathComponent("Contents/Helpers/hey-talk-inference").path) }
    }
    static func configuration() throws -> (name: String, voice: String, directory: URL, voices: [String]) {
        guard let app = application,
              let manifest = try JSONSerialization.jsonObject(with: Data(contentsOf: app.appendingPathComponent("Contents/Resources/speech-model.json"))) as? [String:Any],
              let name = manifest["name"] as? String, let voice = manifest["voice"] as? String else {
            throw StorageError(description: "Install Hey Talk to configure its speech synthesizer.")
        }
        let directory = FileManager.default.homeDirectoryForCurrentUser.appending(path: "Library/Application Support/hey-talk/models/" + name)
        let voices = try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
            .filter { $0.pathExtension == "safetensors" && $0.lastPathComponent != "model.safetensors" }
            .map { $0.deletingPathExtension().lastPathComponent }.sorted()
        return (name, voice, directory, voices)
    }
    private let child = Process(), input = Pipe(), output = Pipe()
    private let queue = DispatchQueue(label: "reader.speech", qos: .userInitiated)
    private let state = OSAllocatedUnfairLock(initialState: (stopped: false, failed: false, generation: 0, pending: 0))
    private var ready = false
    #if HEY_BOSS_AUDIT
    private(set) var auditVoice: String?
    static var auditExecutable: URL?
    var auditDelivery: ((@escaping () -> Void) -> Void)?
    var auditPID: Int32? { child.isRunning ? child.processIdentifier : nil }
    var auditStopped: Bool { state.withLock { $0.stopped } }
    var auditPending: Int { state.withLock { $0.pending } }
    #endif
    init?(voice: String? = nil) {
        var executable = Self.application?.appendingPathComponent("Contents/Helpers/hey-talk-inference")
        #if HEY_BOSS_AUDIT
        executable = Self.auditExecutable ?? executable
        #endif
        guard let executable else { return nil }
        child.executableURL = executable
        child.arguments = ["--speech-worker"] + (voice.map { ["--voice", $0] } ?? [])
        child.standardInput = input; child.standardOutput = output; child.standardError = FileHandle.nullDevice
        _ = fcntl(input.fileHandleForWriting.fileDescriptor, F_SETNOSIGPIPE, 1)
        do { try child.run() } catch { return nil }
    }
    func stop() {
        guard state.withLock({ state in
            state.generation += 1; state.failed = false
            guard !state.stopped else { return false }
            state.stopped = true
            return true
        }) else { return }
        closeWorker()
    }
    private func closeWorker() {
        if child.isRunning { child.terminate() }
        let writer = input.fileHandleForWriting, reader = output.fileHandleForReading
        queue.async { try? writer.close(); try? reader.close() }
    }
    @discardableResult func cancel() -> Bool {
        let busy = state.withLock { state in
            state.generation += 1
            return state.stopped || state.pending > 0
        }
        if busy { stop() }
        return busy
    }
    deinit { stop() }
    private func current(_ generation: Int) -> Bool { state.withLock { $0.generation == generation } }
    private func deliver(_ generation: Int, _ action: @escaping () -> Void) {
        let delivery = { [self] in guard current(generation) else { return }; action() }
        onMain {
            #if HEY_BOSS_AUDIT
            if let intercept = self.auditDelivery { intercept(delivery); return }
            #endif
            delivery()
        }
    }
    private func fail(_ generation: Int, _ action: @escaping () -> Void) {
        onMain { [self] in
            guard current(generation) else { return }
            // A failed worker still owes queued passages their fallback callback.
            // Explicit cancellation invalidates those callbacks instead.
            if state.withLock({ state in
                guard !state.stopped else { return false }
                state.stopped = true; state.failed = true; return true
            }) { closeWorker() }
            action()
        }
    }
    private var pending = Data()
    private func refill() throws {
        guard !state.withLock({ $0.stopped }) else { throw CancellationError() }
        let data = output.fileHandleForReading.availableData
        guard !data.isEmpty else { throw CocoaError(.fileReadUnknown) }
        pending.append(data)
    }
    private func message() throws -> [String: Any] {
        while !pending.contains(10), pending.count < 65_536 { try refill() }
        guard let end = pending.firstIndex(of: 10), end - pending.startIndex < 65_536,
              let value = try JSONSerialization.jsonObject(with: pending[..<end]) as? [String: Any] else { throw CocoaError(.fileReadCorruptFile) }
        pending.removeSubrange(...end); return value
    }
    private static let measuredFraction = try! NSRegularExpression(pattern: #"""
        (?ix) (?<![\w./⁄"'“])
        (?:(\d+)(?:\h+|(?=[¼½¾⅐-⅞])))? (\d+[/⁄]\d+|[¼½¾⅐-⅞]) \h*-?\h*
        (inch(?:es)?\b | in\b(?=\h*(?:[),;×=]|\.?$)) | cups?\b | tsp\b | tbsp\b | teaspoons?\b | tablespoons?\b | ["″])
        """#)
    static func spokenMeasurements(_ text: String) -> (text: String, fractions: [NSRange]) {
        let source = text as NSString
        let matches = measuredFraction.matches(in: text, range: NSRange(location: 0, length: source.length))
        guard !matches.isEmpty else { return (text, []) }
        let result = NSMutableString(string: text)
        var fractions: [NSRange] = []
        for match in matches.reversed() {
            let parts = source.substring(with: match.range(at: 2)).decomposedStringWithCompatibilityMapping.split { $0 == "/" || $0 == "⁄" }
            guard parts.count == 2, let n = Int(parts[0]), let d = Int(parts[1]), n > 0, d > 0 else { continue }
            let unit = source.substring(with: match.range(at: 3)).lowercased()
            if unit == "\"" || unit == "″" {
                if let language = NLLanguageRecognizer.dominantLanguage(for: text), language != .english { continue }
                // A closing quote after a date is not an inch mark.
                if unit == "\"", source.substring(to: match.range.location).range(of: #"(?:^|[\s(])["“][^"”]*$"#, options: .regularExpression) != nil { continue }
            }
            let whole = match.range(at: 1)
            let name = [2: n == 1 ? "half" : "halves", 3: n == 1 ? "third" : "thirds",
                        4: n == 1 ? "quarter" : "quarters", 8: n == 1 ? "eighth" : "eighths"][d]
            let numerator = n == 1 ? (whole.location == NSNotFound ? "one" : "a") : String(n)
            var quantity = name.map { numerator + " " + $0 } ?? "\(n) over \(d)"
            if whole.location != NSNotFound { quantity = source.substring(with: whole) + " and " + quantity }
            let suffix = ["\"": "inch", "″": "inch", "in": "inch", "tsp": whole.location == NSNotFound ? "teaspoon" : "teaspoons",
                          "tbsp": whole.location == NSNotFound ? "tablespoon" : "tablespoons"][unit] ?? unit
            result.replaceCharacters(in: match.range, with: quantity + " " + suffix)
            fractions.append(match.range(at: 2))
        }
        return (result as String, fractions)
    }
    static func wordTimings(_ text: String, _ spoken: [(String, Int)], frames: Int, fractions: [NSRange]) -> [(Int, NSRange)] {
        var ranges: [NSRange] = []
        text.enumerateSubstrings(in: text.startIndex..<text.endIndex, options: [.byWords, .substringNotRequired]) { _, range, _, _ in
            ranges.append(NSRange(range, in: text))
        }
        // The word tokenizer splits 1/4 and skips ¼. Highlight either as one quantity.
        if !fractions.isEmpty {
            ranges.removeAll { word in fractions.contains { NSIntersectionRange(word, $0).length > 0 } }
            ranges.append(contentsOf: fractions); ranges.sort { $0.location < $1.location }
        }
        let source = text as NSString, written = ranges.map { source.substring(with: $0).lowercased() }
        // Match the whole passage: a missing word must not consume a later repetition.
        let heard = spoken.map { $0.0.trimmingCharacters(in: .punctuationCharacters) }
        var missing = IndexSet(), extra = IndexSet()
        for edit in heard.difference(from: written) {
            switch edit {
            case .remove(let i, _, _): missing.insert(i)
            case .insert(let i, _, _): extra.insert(i)
            }
        }
        let native = written.indices.filter { !missing.contains($0) }
        let audio = heard.indices.filter { !extra.contains($0) }
        var result: [(Int, NSRange)] = [], next = 0, previousOffset = 0, previousFrame = 0
        // Pace words the helper missed between their measured neighbors.
        func fill(to index: Int, at offset: Int, frame: Int) {
            for i in next..<index {
                let position = ranges[i].location - previousOffset
                result.append((previousFrame + (frame - previousFrame) * position / max(1, offset - previousOffset), ranges[i]))
            }
        }
        for (i, j) in zip(native, audio) {
            let frame = min(frames - 1, max(0, spoken[j].1)), offset = ranges[i].location
            fill(to: i, at: offset, frame: frame)
            result.append((frame, ranges[i]))
            next = i + 1; previousOffset = offset; previousFrame = frame
        }
        fill(to: ranges.count, at: text.utf16.count, frame: frames)
        return result
    }
    func generate(_ text: String, audio: @escaping (AVAudioPCMBuffer?, [(Int, NSRange)], Bool) -> Void,
                  timing: @escaping ([(Int, NSRange)]) -> Void) {
        guard let generation = state.withLock({ state -> Int? in
            guard !state.stopped || state.failed else { return nil }
            state.pending += 1
            return state.generation
        }) else { return }
        queue.async { [self] in
            defer { state.withLock { $0.pending -= 1 } }
            guard current(generation) else { return }
            let timeout = DispatchWorkItem { [weak self] in
                self?.fail(generation) {}
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 30, execute: timeout)
            var finishedAudio = false
            defer { timeout.cancel() }
            do {
                guard !state.withLock({ $0.stopped }) else { throw CocoaError(.fileReadUnknown) }
                if !ready {
                    let status = try message()
                    guard status["ready"] as? Bool == true else { throw CocoaError(.fileReadCorruptFile) }
                    #if HEY_BOSS_AUDIT
                    auditVoice = status["voice"] as? String
                    #endif
                    ReviewAudio.log.info("Speech helper ready: \(status["engine"] as? String ?? "local", privacy: .public), voice \(status["voice"] as? String ?? "default", privacy: .public)")
                    ready = true
                }
                guard current(generation) else { return }
                let reading = Self.spokenMeasurements(text)
                var request = try JSONSerialization.data(withJSONObject: ["text": reading.text, "stream": true]); request.append(10)
                try input.fileHandleForWriting.write(contentsOf: request)
                var rate = 0, count = 0, frames = 0, estimates: [(Int, NSRange)] = []
                while true {
                    guard current(generation) else { return }
                    let header = try message()
                    guard let hz = header["rate"] as? Int, (8_000...96_000).contains(hz), rate == 0 || rate == hz,
                          let n = header["count"] as? Int, n > 0, n <= hz * 120 - count,
                          let format = AVAudioFormat(standardFormatWithSampleRate: Double(hz), channels: 1),
                          let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(n)) else { throw CocoaError(.fileReadCorruptFile) }
                    let opening = count == 0, final = header["more"] as? Bool != true
                    rate = hz; count += n
                    let samples = buffer.floatChannelData![0], pcm = UnsafeMutableRawPointer(samples)
                    var offset = 0
                    while offset < n * 4 {
                        guard current(generation) else { return }
                        if pending.isEmpty { try refill() }
                        let size = min(pending.count, n * 4 - offset)
                        pending.copyBytes(to: pcm.advanced(by: offset).assumingMemoryBound(to: UInt8.self), count: size)
                        pending.removeFirst(size); offset += size
                    }
                    buffer.frameLength = AVAudioFrameCount(n); frames += n
                    var words: [(Int, NSRange)] = []
                    if opening || final {
                        let expected = Double(text.split(whereSeparator: \.isWhitespace).count) / 2.7 * Double(hz)
                        words = Self.wordTimings(text, [], frames: final ? frames : max(frames, Int(expected)), fractions: reading.fractions)
                        estimates = words
                    }
                    deliver(generation) { audio(buffer, words, final) }
                    if final { finishedAudio = true; break }
                }
                guard current(generation) else { return }
                let alignment = try message(), tokens = alignment["tokens"] as? [String] ?? [], times = alignment["timestamps"] as? [Double] ?? []
                guard current(generation) else { return }
                var spoken: [(String, Int)] = []
                let subwords = tokens.contains { $0.hasPrefix("▁") || $0.hasPrefix(" ") }
                for (token, seconds) in zip(tokens, times) where seconds >= 0 && seconds < Double(count) / Double(rate) {
                    if token.hasPrefix("▁") || token.hasPrefix(" ") || !subwords || spoken.isEmpty { spoken.append(("", Int(seconds * Double(rate)))) }
                    spoken[spoken.count-1].0 += token.trimmingCharacters(in: CharacterSet(charactersIn: "▁ ")).lowercased()
                }
                let words = spoken.isEmpty ? estimates : Self.wordTimings(text, spoken.map { ($0.0, $0.1) }, frames: frames, fractions: reading.fractions)
                deliver(generation) { timing(words) }
            } catch {
                fail(generation) {
                    if !finishedAudio { audio(nil, [], true) }
                }
            }
        }
    }
}

// Utterances are separate from the short rolling stereo diagnostic archive.
// One background child, suspended while any chat records/transcribes, bounds CPU
// and isolates model failures from the microphone and conversation process.
enum ConversationPronunciation {
    #if HEY_BOSS_AUDIT
    static let root = URL(fileURLWithPath: ProcessInfo.processInfo.environment["HEY_PRONOUNCE_TEST_HOME"]!).appendingPathComponent("Library/Application Support/Hey Pronounce")
    #else
    static let root = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support/Hey Pronounce")
    #endif
    static let queue = DispatchQueue(label: "local.hey-boss.pronunciation-files", qos: .utility)
    private static var busy: Set<UUID> = []
    private static var pending: [(UUID, UUID)] = []
    private static var worker: Process?
    #if HEY_BOSS_AUDIT
    static var analyzerPID: Int32? { worker?.processIdentifier }
    #endif
    private static var workingChat: UUID?
    private static var deleted: Set<UUID> = []
    static func folder(_ chat: UUID) -> URL { root.appending(path: "Recordings/" + chat.uuidString) }
    static func voice() -> AVSpeechSynthesisVoice? {
        let data = try? Data(contentsOf: root.appendingPathComponent("config.json"))
        let settings = data.flatMap { (try? JSONSerialization.jsonObject(with: $0)) as? [String:Any] }
        let name = settings?["voice"] as? String ?? "Samantha"
        // say qualifies multilingual names ("Eddy (English (US))"); AVSpeech uses "Eddy".
        let nativeName = name == "Pocket Cosette" ? "Samantha" : name.components(separatedBy: " (").first ?? name
        return AVSpeechSynthesisVoice.speechVoices().first { $0.name == nativeName && $0.language == "en-US" } ?? AVSpeechSynthesisVoice(language: "en-US")
    }
    static func transcribing(_ chat: UUID, _ active: Bool) {
        if active { busy.insert(chat) } else { busy.remove(chat) }
        if let worker, worker.isRunning { kill(worker.processIdentifier, busy.isEmpty ? SIGCONT : SIGSTOP) }
        if busy.isEmpty { next() }
    }
    static func retain(_ samples: Data, chat: UUID, start: TimeInterval) -> UUID {
        let id = UUID(), directory = folder(chat)
        queue.async {
            do {
                let fm = FileManager.default
                try fm.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
                try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: root.path)
                let path = directory.appendingPathComponent(id.uuidString + ".wav")
                var wav = Data("RIFF".utf8)
                func number<T: FixedWidthInteger>(_ n: T) { var value = n.littleEndian; withUnsafeBytes(of: &value) { wav.append(contentsOf: $0) } }
                number(UInt32(samples.count + 36)); wav.append(Data("WAVEfmt ".utf8)); number(UInt32(16)); number(UInt16(1)); number(UInt16(1))
                number(UInt32(16000)); number(UInt32(32000)); number(UInt16(2)); number(UInt16(16)); wav.append(Data("data".utf8)); number(UInt32(samples.count)); wav.append(samples)
                try wav.write(to: path, options: .atomic)
                try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: path.path)
                let metadata: [String:Any] = ["id":id.uuidString, "chat_id":chat.uuidString, "path":path.path, "recorded_at":start, "duration_seconds":Double(samples.count)/32000, "transcript":NSNull(), "transcription_status":"pending"]
                let file = directory.appendingPathComponent(id.uuidString + ".json")
                try JSONSerialization.data(withJSONObject: metadata).write(to: file, options: .atomic)
                try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
                let archive = root.appendingPathComponent("Recordings")
                let chats = try fm.contentsOfDirectory(at: archive, includingPropertiesForKeys: nil)
                let files = try chats.flatMap { try fm.contentsOfDirectory(at: $0, includingPropertiesForKeys: [.creationDateKey]) }.filter { $0.pathExtension == "wav" }
                let ordered = try files.map { ($0, try $0.resourceValues(forKeys: [.creationDateKey]).creationDate ?? .distantPast) }.sorted { $0.1 > $1.1 }
                for (old, _) in ordered.dropFirst(500) {
                    for file in [old, old.deletingPathExtension().appendingPathExtension("json"), old.deletingPathExtension().appendingPathExtension("feedback.json"), old.deletingPathExtension().appendingPathExtension("analysis.lock")] { try? fm.removeItem(at: file) }
                }
            } catch { ReviewAudio.log.error("Pronunciation recording could not be saved: \(error.localizedDescription, privacy: .public)") }
        }
        return id
    }
    static func finish(_ id: UUID, chat: UUID, transcript: String?, status: String, recognition: Transcript? = nil) {
        let file = folder(chat).appendingPathComponent(id.uuidString + ".json")
        queue.async {
            do {
                guard var metadata = try JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? [String:Any] else { throw CocoaError(.fileReadCorruptFile) }
                metadata["transcript"] = transcript as Any? ?? NSNull(); metadata["transcription_status"] = status
                if let recognition { metadata["recognition_model"] = recognition.model; metadata["recognition_runtime"] = recognition.runtime }
                try JSONSerialization.data(withJSONObject: metadata).write(to: file, options: .atomic)
                try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
                onMain { guard !deleted.contains(chat) else { return }; pending.append((chat, id)); next() }
            } catch { ReviewAudio.log.error("Pronunciation transcript could not be saved: \(error.localizedDescription, privacy: .public)") }
        }
    }
    static func remove(_ chat: UUID) throws {
        deleted.insert(chat); pending.removeAll { $0.0 == chat }; busy.remove(chat)
        if workingChat == chat, let worker, worker.isRunning { kill(worker.processIdentifier, SIGCONT); worker.terminate() }
        try queue.sync {
            let directory = folder(chat)
            if FileManager.default.fileExists(atPath: directory.path) { try FileManager.default.removeItem(at: directory) }
        }
    }
    private static func next() {
        guard worker == nil, busy.isEmpty else { return }
        let executable = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".local/bin/hey-pronounce")
        guard FileManager.default.isExecutableFile(atPath: executable.path) else { pending.removeAll(); return }
        while !pending.isEmpty {
            let (chat, id) = pending.removeFirst()
            guard !deleted.contains(chat), FileManager.default.fileExists(atPath: folder(chat).appendingPathComponent(id.uuidString + ".json").path) else { continue }
            let child = Process(); child.executableURL = executable; child.arguments = ["--chat", chat.uuidString, "analyze", id.uuidString]
            #if HEY_BOSS_AUDIT
            child.environment = ProcessInfo.processInfo.environment.merging(["HOME":ProcessInfo.processInfo.environment["HEY_PRONOUNCE_TEST_HOME"]!]) { _, value in value }
            #endif
            child.qualityOfService = .userInitiated
            child.standardOutput = FileHandle.nullDevice; child.standardError = FileHandle.nullDevice
            child.terminationHandler = { child in onMain {
                guard worker === child else { return }
                if child.terminationStatus != 0 { ReviewAudio.log.error("Pronunciation analysis failed for recording \(id.uuidString, privacy: .public)") }
                worker = nil; workingChat = nil; next()
            } }
            do { try child.run(); worker = child; workingChat = chat; return }
            catch { ReviewAudio.log.error("Pronunciation analyzer could not start: \(error.localizedDescription, privacy: .public)") }
        }
    }
}

// Local, bounded diagnostics: left is the active mic, right is the assistant mixer.
// A slow disk may drop diagnostic frames; it must never delay the speech detector.
final class ConversationRecording: @unchecked Sendable {
    private static let queue = DispatchQueue(label: "local.hey-boss.voice-recordings", qos: .utility)
    private let slots = DispatchSemaphore(value: 8)
    private let folder: URL
    private var file: AVAudioFile?
    private var disabled = false
    private let dropped = OSAllocatedUnfairLock(initialState: 0)
    let chat: UUID
    init(root: URL, chat: UUID) { self.chat = chat; folder = root.appendingPathComponent(chat.uuidString) }

    private func prune(_ directory: URL, keeping: Int, matching: (URL) -> Bool) throws {
        let entries = try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: [.contentModificationDateKey])
        let ordered = try entries.filter(matching).map { ($0, try $0.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate ?? .distantPast) }
            .sorted { $0.1 > $1.1 }
        for (old, _) in ordered.dropFirst(keeping) { try FileManager.default.removeItem(at: old) }
    }
    func append(_ stereo: [Int16]) {
        guard slots.wait(timeout: .now()) == .success else { dropped.withLock { $0 += 1 }; return }
        Self.queue.async {
            defer { self.slots.signal() }
            guard !self.disabled else { return }
            do {
                let fm = FileManager.default
                if self.file == nil || self.file!.length + Int64(stereo.count / 2) > 16000 * 30 {
                    self.file = nil
                    try fm.createDirectory(at: self.folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
                    let root = self.folder.deletingLastPathComponent()
                    try self.prune(root, keeping: 49) { $0.lastPathComponent != self.folder.lastPathComponent && UUID(uuidString: $0.lastPathComponent) != nil }
                    try self.prune(self.folder, keeping: 11) { $0.pathExtension == "wav" }
                    let stamp = UInt64(Date().timeIntervalSince1970 * 1000)
                    let path = self.folder.appendingPathComponent("\(stamp).wav")
                    let format = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: 16000, channels: 2, interleaved: true)!
                    self.file = try AVAudioFile(forWriting: path, settings: format.settings, commonFormat: .pcmFormatInt16, interleaved: true)
                    try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: path.path)
                    ReviewAudio.log.notice("Chat \(self.folder.lastPathComponent, privacy: .public): recording segment \(stamp)")
                }
                guard let file = self.file, let buffer = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: AVAudioFrameCount(stereo.count / 2)) else { return }
                buffer.frameLength = buffer.frameCapacity
                stereo.withUnsafeBufferPointer { buffer.int16ChannelData![0].update(from: $0.baseAddress!, count: $0.count) }
                try file.write(from: buffer)
            } catch {
                self.disabled = true; self.file = nil
                ReviewAudio.log.error("Voice recording unavailable: \(error.localizedDescription, privacy: .public)")
            }
        }
    }
    func finish() {
        Self.queue.async {
            self.file = nil
            let count = self.dropped.withLock { $0 }
            if count > 0 { ReviewAudio.log.notice("Chat \(self.folder.lastPathComponent, privacy: .public): dropped \(count) diagnostic buffers") }
        }
    }
}

// The player and microphone share a voice-processing graph: narration is the
// echo canceller's reference rather than a second voice in the transcript.
// Delegate and detector callbacks hand off to the main run loop before touching session state.
final class ReviewAudio: NSObject, AVSpeechSynthesizerDelegate, @unchecked Sendable {
    let engine = AVAudioEngine()
    let player = AVAudioPlayerNode()
    private var synth: AVSpeechSynthesizer?
    private var worker: Process?
    private let detectorInput = OSAllocatedUnfairLock(initialState: Optional<FileHandle>.none)
    private(set) var suspended = false
    private var restartEngine = false
    private var detectorLog: FileHandle?
    private var tapped = false
    private var micWatch: Timer?
    let inputSince = OSAllocatedUnfairLock(initialState: UInt64(0))
    func acceptsInput(at hostTime: UInt64) -> Bool { inputSince.withLock { hostTime >= $0 } }
    func muteInput(_ muted: Bool) {
        inputSince.withLock { $0 = mach_absolute_time() }
        reference.withLock { $0.muted = muted }
        if tapped, engine.inputNode.isVoiceProcessingEnabled { engine.inputNode.isVoiceProcessingInputMuted = muted }
    }
    static let log = Logger(subsystem: "local.hey-boss.desktop", category: "voice")
    // Audio can be rendered before its turn, but only the playing passage
    // publishes word offsets or advances the document.
    private final class Passage {
        let utterance: AVSpeechUtterance
        let pronunciation: Bool
        var buffers: [AVAudioPCMBuffer] = []
        var words: [(Int, NSRange)] = []
        var frames = 0
        var complete = false
        var deliver: ((AVAudioPCMBuffer?) -> Void)?
        init(_ text: String, pronunciation: Bool) {
            self.pronunciation = pronunciation
            utterance = AVSpeechUtterance(string: text)
            if pronunciation { utterance.voice = ConversationPronunciation.voice() }
        }
        func append(_ buffer: AVAudioPCMBuffer) {
            frames += Int(buffer.frameLength)
            buffers.append(buffer)
            deliver?(buffer)
        }
    }
    // Safari acknowledges frames actually heard. Keep using the desktop passage
    // queue and word timings, but never open the Mac's input or output device.
    var phoneSession: UUID?
    var phoneDuplex = false
    var phoneKeepRecording = false
    static let phoneInputBytes = 32768
    private var phoneActivity: NSObjectProtocol?
    private var phoneHeartbeat = ProcessInfo.processInfo.systemUptime
    var canHearProgress: Bool { phoneSession == nil || ProcessInfo.processInfo.systemUptime - phoneHeartbeat < 3 }
    private var phoneWatchdog: Timer?
    private var phoneGeneration = 0
    private var phonePlayed = 0
    private var phoneSent = 0
    private var phoneInputSequence = 0, phoneInputOffset = 0, phoneInputAcknowledged = 0
    #if HEY_BOSS_AUDIT
    func auditPhoneInput(_ writer: FileHandle) { detectorInput.withLock { $0 = writer } }
    var auditPhoneActive: Bool { phoneActivity != nil }
    func auditPhoneAway(_ seconds: TimeInterval) {
        phoneHeartbeat = ProcessInfo.processInfo.systemUptime - seconds
        checkPhoneHeartbeat()
    }
    func auditPhonePlayback(_ buffer: AVAudioPCMBuffer) {
        phonePassage = Passage("", pronunciation: false)
        phonePassage?.append(buffer)
    }
    #endif
    private var phonePassage: Passage?
    private var phoneFinish: (() -> Void)?
    private var phoneProgress: (() -> Void)?
    private var audioPending = false
    private func notifyPhone() {
        guard let phoneSession, !audioPending, !stopped else { return }
        audioPending = true
        if #available(macOS 26, *) { VoiceConversation.phoneAudioChanged(phoneSession) }
    }
    private func phoneConnected() {
        guard phoneSession != nil, !stopped else { return }
        phoneHeartbeat = ProcessInfo.processInfo.systemUptime
        if let phoneWatchdog, phoneWatchdog.isValid {
            phoneWatchdog.fireDate = Date(timeIntervalSinceNow: 120)
        } else {
            phoneWatchdog = Timer.scheduledTimer(withTimeInterval: 120, repeats: false) { [weak self] _ in
                self?.checkPhoneHeartbeat()
            }
        }
        if phoneActivity == nil {
            phoneActivity = ProcessInfo.processInfo.beginActivity(options: .idleSystemSleepDisabled, reason: "Hey Boss phone conversation")
        }
    }
    private func checkPhoneHeartbeat() {
        guard !stopped, ProcessInfo.processInfo.systemUptime - phoneHeartbeat >= 120 else { return }
        if phoneKeepRecording {
            // Leave the detector pipe and playback cursors intact while offline.
            if let phoneActivity { ProcessInfo.processInfo.endActivity(phoneActivity); self.phoneActivity = nil }
        } else {
            phoneWatchdog?.invalidate()
            failed("Phone disconnected. Start voice again to reconnect.")
        }
    }
    func exchange(_ request: PhoneRequest, capture: Bool = true) throws -> [String: Any] {
        guard !stopped else { throw StorageError(description: "Voice session ended.") }
        phoneConnected()
        if let encoded = request.pcm {
            guard let bytes = Data(base64Encoded: encoded), bytes.count <= Self.phoneInputBytes, bytes.count % (phoneDuplex ? 4 : 2) == 0 else {
                throw StorageError(description: "Invalid microphone audio.")
            }
            if let sequence = request.input {
                guard sequence > 0 else { throw StorageError(description: "Invalid microphone sequence.") }
                if sequence > phoneInputSequence { phoneInputSequence = sequence; phoneInputOffset = 0 }
            }
            let fresh = request.input == nil || (request.input == phoneInputSequence && phoneInputAcknowledged < phoneInputSequence)
            if fresh && capture && !suspended && !inputMuted && !bytes.isEmpty {
                let offset = request.input == nil ? 0 : phoneInputOffset
                guard offset <= bytes.count else { throw StorageError(description: "Invalid microphone retry.") }
                let written = detectorInput.withLock { writer -> Int in
                    guard let writer else { return -1 }
                    return bytes.withUnsafeBytes { raw in
                        var count = 0
                        while offset + count < bytes.count {
                            // Atomic pipe writes prevent a partial frame on backpressure.
                            let size = min(Int(PIPE_BUF), bytes.count - offset - count)
                            let next = Darwin.write(writer.fileDescriptor, raw.baseAddress! + offset + count, size)
                            if next < 0 && (errno == EAGAIN || errno == EINTR) { break }
                            guard next == size else { return -1 }
                            count += next
                        }
                        return count
                    }
                }
                guard written >= 0 else { throw StorageError(description: "Microphone stream interrupted.") }
                if request.input != nil { phoneInputOffset += written }
                else if written != bytes.count { throw StorageError(description: "Microphone stream interrupted.") }
                bytes.subdata(in: offset..<offset + written).withUnsafeBytes { raw in
                    let samples = raw.bindMemory(to: Int16.self)
                    if phoneDuplex { let pcm = Array(samples); reference.withLock { $0.archive?.append(pcm) } }
                    else { _ = microphoneFrame(samples) }
                }
                if request.input != nil && phoneInputOffset == bytes.count { phoneInputAcknowledged = phoneInputSequence }
            } else if fresh && request.input != nil {
                // Muting or changing chats intentionally discards old capture.
                phoneInputAcknowledged = phoneInputSequence
            }
        }
        audioPending = false
        if request.generation == phoneGeneration {
            phonePlayed = max(phonePlayed, min(phoneSent, request.played ?? 0))
            phoneProgress?()
            if let passage = phonePassage, passage.complete && phonePlayed >= passage.frames { phoneFinish?() }
        }
        var result: [String: Any] = ["generation":phoneGeneration, "paused":paused || suspended, "volume":player.volume, "input":phoneInputAcknowledged]
        guard let passage = phonePassage, !paused, !suspended else { return result }
        let start = request.generation == phoneGeneration ? min(phoneSent, max(phonePlayed, request.received ?? 0)) : 0
        // Keep the first response small. Subsequent exchanges can build a reserve
        // across network stalls without advancing the heard-frame cursor.
        let window = min(1500, max(500, request.playbackMilliseconds ?? 500))
        var offset = 0, bytes = Data()
        for buffer in passage.buffers {
            let rate = Int(buffer.format.sampleRate)
            let end = offset + Int(buffer.frameLength)
            defer { offset = end }
            let from = max(0, start - offset)
            let limit = min(phonePlayed + rate * window / 1000, start + (start == 0 ? rate / 2 : rate * 3 / 4))
            let count = min(end - offset - from, limit - max(start, offset))
            if count <= 0 { if end <= start { continue }; break }
            if let samples = buffer.floatChannelData {
                let pcm = (from..<from+count).map { Int16(max(-1, min(1, samples[0][$0])) * 32767) }
                pcm.withUnsafeBytes { bytes.append(contentsOf: $0) }
            } else if let samples = buffer.int16ChannelData {
                bytes.append(Data(bytes: samples[0] + from, count: count * 2))
            } else { throw StorageError(description: "Unsupported reply audio format.") }
            result["rate"] = rate
        }
        if !bytes.isEmpty {
            result["offset"] = start; result["pcm"] = bytes.base64EncodedString()
            let through = start + bytes.count / 2
            phoneSent = max(phoneSent, through)
            if let rate = result["rate"] as? Int, through < min(passage.frames, phonePlayed + rate * window / 1000) {
                result["moreAudio"] = true
            }
        }
        return result
    }
    private var passages: [Passage] = []
    #if HEY_BOSS_AUDIT
    var pronunciationVoices: [(Bool, String?)] { passages.map { ($0.pronunciation, $0.utterance.voice?.name) } }
    #endif
    // Absolute PCM frame in the current passage. A route change can invalidate
    // AVAudioPlayerNode's timeline while another app has the device.
    private var playbackBase = 0, playedThrough = 0, scheduleGeneration = 0
    private var parkedFrame: Int?
    private var schedulePassage: (() -> Void)?
    var playbackFrame: Int {
        if let parkedFrame { return parkedFrame }
        guard player.engine != nil, let rendered = player.lastRenderTime, let time = player.playerTime(forNodeTime: rendered) else { return playedThrough }
        return max(playedThrough, playbackBase + Int(time.sampleTime))
    }
    private var rendering: Passage?
    func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, willSpeakRangeOfSpeechString range: NSRange, utterance: AVSpeechUtterance) {
        onMain { [weak self] in
            guard let passage = self?.rendering, passage.utterance === utterance else { return }
            passage.words.append((passage.frames, range))
        }
    }
    private var timer: Timer?
    let format = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: 16000, channels: 1, interleaved: false)!
    enum Event { case candidate, began, ended, pcm(Data) }
    var event: (Event) -> Void = { _ in }
    var failed: (String) -> Void = { _ in }
    private(set) var stopped = false

    func microphoneConverter(from source: AVAudioFormat) -> AVAudioConverter? {
        let converter = AVAudioConverter(from: source, to: format)
        // VoiceProcessingIO can expose discrete channels with no mono mix.
        // Channel zero carries the processed microphone, including on USB inputs.
        converter?.channelMap = [0]
        return converter
    }

    private let reference = OSAllocatedUnfairLock(initialState: (headphones: false, muted: false, pcm: [Int16](), archive: Optional<ConversationRecording>.none))
    private var outputChanged: AudioObjectPropertyListenerBlock?
    private var defaultOutput = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyDefaultOutputDevice, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)

    @objc private func engineRouteChanged(_ notification: Notification) { updatePlaybackRoute() }
    private func updatePlaybackRoute() {
        func values(_ object: AudioObjectID, _ selector: AudioObjectPropertySelector, _ scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal) -> [UInt32] {
            var address = AudioObjectPropertyAddress(mSelector: selector, mScope: scope, mElement: kAudioObjectPropertyElementMain), size: UInt32 = 0
            guard AudioObjectGetPropertyDataSize(object, &address, 0, nil, &size) == noErr, size >= 4 else { return [] }
            var result = [UInt32](repeating: 0, count: Int(size) / 4)
            guard AudioObjectGetPropertyData(object, &address, 0, nil, &size, &result) == noErr else { return [] }
            return Array(result.prefix(Int(size) / 4))
        }
        let system = AudioObjectID(kAudioObjectSystemObject)
        let device = values(system, kAudioHardwarePropertyDefaultOutputDevice).first
        let streams = device.map { values($0, kAudioDevicePropertyStreams, kAudioObjectPropertyScopeOutput) } ?? []
        let headphones = !streams.isEmpty && streams.allSatisfy { values($0, kAudioStreamPropertyTerminalType).first == kAudioStreamTerminalTypeHeadphones }
        setHeadphoneOutput(headphones)
    }
    var inputMuted: Bool { reference.withLock { $0.muted } }
    var headphoneOutput: Bool { reference.withLock { $0.headphones } }
    func recordConversation(_ archive: ConversationRecording) { reference.withLock { $0.archive = archive } }
    func setHeadphoneOutput(_ headphones: Bool) {
        reference.withLock {
            if $0.headphones != headphones { $0.pcm.removeAll(); $0.headphones = headphones }
        }
    }
    func bufferPlayback(_ samples: UnsafeBufferPointer<Int16>) {
        reference.withLockUnchecked { ref in
            // Headphones don't play into the room. Treating their output as mic echo suppresses short interruptions.
            guard !ref.headphones || ref.archive != nil else { return }
            ref.pcm.append(contentsOf: samples)
            if ref.pcm.count > 3200 { ref.pcm.removeFirst(ref.pcm.count - 3200) }
        }
    }
    func microphoneFrame(_ mic: UnsafeBufferPointer<Int16>) -> [Int16] {
        var stereo = [Int16](repeating: 0, count: 2 * mic.count)
        let (archive, headphones) = reference.withLockUnchecked { ref in
            if !ref.muted { for i in mic.indices { stereo[2*i] = mic[i] } }
            let used = min(mic.count, ref.pcm.count)
            for i in 0..<used { stereo[2*i+1] = ref.pcm[i] }
            ref.pcm.removeFirst(used)
            return (ref.archive, ref.headphones)
        }
        archive?.append(stereo)
        if headphones && archive != nil {
            for i in mic.indices { stereo[2*i+1] = 0 }
        }
        return stereo
    }
    func start(cli: String, ready: @escaping () -> Void) throws {
        let lastInput = OSAllocatedUnfairLock(initialState: TimeInterval.zero)
        engine.attach(player)
        engine.connect(player, to: engine.mainMixerNode, format: nil)
        _ = try listen(cli: cli, duplex: true)
        let changed: AudioObjectPropertyListenerBlock = { [weak self] _, _ in self?.updatePlaybackRoute() }
        if AudioObjectAddPropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &defaultOutput, .main, changed) == noErr { outputChanged = changed }
        NotificationCenter.default.addObserver(self, selector: #selector(engineRouteChanged(_:)), name: .AVAudioEngineConfigurationChange, object: engine)
        try openMicrophone(lastInput, ready)
        var attempted = ProcessInfo.processInfo.systemUptime, recovering = false
        micWatch = Timer.scheduledTimer(withTimeInterval: 0.1, repeats: true) { [weak self] _ in
            guard let self, !self.stopped, !self.suspended else { return }
            let now = ProcessInfo.processInfo.systemUptime, last = lastInput.withLock { $0 }
            let wrongRoute = self.conversation && self.engine.inputNode.isVoiceProcessingEnabled == self.headphoneOutput
            if self.engine.isRunning && !wrongRoute && last >= attempted && now - last < 1 {
                if recovering { Self.log.notice("Microphone reconnected"); recovering = false }
            } else if (wrongRoute && !recovering) || now - attempted >= 1 {
                if !recovering { Self.log.notice("Microphone interrupted; reconnecting"); recovering = true }
                attempted = now
                self.engine.stop()
                self.removeTaps()
                do {
                    try self.openMicrophone(lastInput, ready)
                    if !self.paused && self.passages.first?.deliver != nil { self.player.play() }
                } catch { /* A device can be absent while macOS switches routes. */ }
            }
        }
    }

    private func removeTaps() {
        if tapped { engine.inputNode.removeTap(onBus: 0); engine.mainMixerNode.removeTap(onBus: 0); tapped = false }
    }

    private func openMicrophone(_ lastInput: OSAllocatedUnfairLock<TimeInterval>, _ ready: @escaping () -> Void) throws {
        let mic = engine.inputNode
        updatePlaybackRoute()
        let cancelEcho = !conversation || !headphoneOutput
        if mic.isVoiceProcessingEnabled != cancelEcho { try mic.setVoiceProcessingEnabled(cancelEcho) }
        if cancelEcho {
            mic.isVoiceProcessingInputMuted = inputMuted
            mic.voiceProcessingOtherAudioDuckingConfiguration = .init(enableAdvancedDucking: false, duckingLevel: .min)
        }
        let source = mic.outputFormat(forBus: 0)
        guard source.sampleRate > 0, source.channelCount > 0, let converter = microphoneConverter(from: source) else {
            throw StorageError(description: "No microphone available. Check Sound settings.")
        }
        // VoiceProcessingIO requires both client buses to agree, including with a USB input and built-in speakers.
        // After disabling it, nil retains its discrete multichannel format, which can downmix to silence on a headset.
        let playback = cancelEcho ? source : engine.outputNode.outputFormat(forBus: 0)
        guard playback.sampleRate > 0, playback.channelCount > 0 else { throw StorageError(description: "No audio output available. Check Sound settings.") }
        engine.connect(engine.mainMixerNode, to: engine.outputNode, format: playback)
        let target = format
        let renderFormat = engine.mainMixerNode.outputFormat(forBus: 0)
        guard let renderConverter = microphoneConverter(from: renderFormat) else { throw StorageError(description: "Cannot read playback audio.") }
        @Sendable func mono(_ buffer: AVAudioPCMBuffer, _ converter: AVAudioConverter) -> AVAudioPCMBuffer? {
            let capacity = AVAudioFrameCount(ceil(Double(buffer.frameLength) * target.sampleRate / buffer.format.sampleRate)) + 32
            guard let pcm = AVAudioPCMBuffer(pcmFormat: target, frameCapacity: capacity) else { return nil }
            var fed = false, error: NSError?
            converter.convert(to: pcm, error: &error) { _, status in
                if fed { status.pointee = .noDataNow; return nil }
                fed = true; status.pointee = .haveData; return buffer
            }
            return error == nil ? pcm : nil
        }
        engine.mainMixerNode.installTap(onBus: 0, bufferSize: 960, format: renderFormat) { [weak self] buffer, _ in
            guard let pcm = mono(buffer, renderConverter) else { return }
            self?.bufferPlayback(UnsafeBufferPointer(start: pcm.int16ChannelData![0], count: Int(pcm.frameLength)))
        }
        mic.installTap(onBus: 0, bufferSize: 960, format: source) { [weak self] buffer, time in
            guard buffer.frameLength > 0 else { return }
            let first = lastInput.withLock { last in
                defer { last = ProcessInfo.processInfo.systemUptime }
                return last == 0
            }
            if first { onMain { [weak self] in guard self?.stopped == false else { return }; ready() } }
            guard let self, self.acceptsInput(at: time.hostTime), let pcm = mono(buffer, converter) else { return }
            let n = Int(pcm.frameLength)
            guard n > 0 else { return }
            let stereo = self.microphoneFrame(UnsafeBufferPointer(start: pcm.int16ChannelData![0], count: n))
            let failed = self.detectorInput.withLock { writer in
                guard let writer else { return false }
                return stereo.withUnsafeBytes { Darwin.write(writer.fileDescriptor, $0.baseAddress, $0.count) != $0.count }
            }
            if failed {
                onMain { [weak self] in guard let self, !self.stopped else { return }; self.failed("Microphone audio was interrupted. Start again.") }
            }
        }
        tapped = true
        try engine.start()
    }

    var conversation = false
    func listen(cli: String, duplex: Bool = false) throws -> FileHandle {
        let worker = Process(), input = Pipe(), output = Pipe()
        self.worker = worker
        worker.executableURL = URL(fileURLWithPath: cli); worker.arguments = ["review-audio"] + (duplex ? ["--duplex"] : []) + (conversation ? ["--conversation"] : [])
        worker.standardInput = input; worker.standardOutput = output; worker.standardError = FileHandle.nullDevice
        if conversation, let resources = DesktopApplication.resources.resourceURL {
            worker.environment = ProcessInfo.processInfo.environment.merging(["HEY_BOSS_TURN_RESOURCES": resources.path]) { _, new in new }
        }
        if conversation {
            let diagnostics = Pipe()
            worker.standardError = diagnostics
            detectorLog = diagnostics.fileHandleForReading
            detectorLog?.readabilityHandler = { [weak self] handle in
                let data = handle.availableData
                guard !data.isEmpty else { handle.readabilityHandler = nil; return }
                let chat = self?.reference.withLock { $0.archive?.chat.uuidString } ?? "starting"
                Self.log.notice("Chat \(chat, privacy: .public): detector \(String(decoding: data.prefix(1024), as: UTF8.self), privacy: .public)")
            }
        }
        try worker.run()
        phoneConnected()
        let writer = input.fileHandleForWriting, reader = output.fileHandleForReading
        _ = fcntl(writer.fileDescriptor, F_SETNOSIGPIPE, 1)
        // Never wait on a child process in the audio callback.
        detectorInput.withLock { $0 = writer }
        let flags = fcntl(writer.fileDescriptor, F_GETFL)
        _ = fcntl(writer.fileDescriptor, F_SETFL, flags | O_NONBLOCK)
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            defer { try? reader.close() }
            func read(_ count: Int) throws -> Data {
                var bytes = Data()
                while bytes.count < count {
                    guard let part = try reader.read(upToCount: count - bytes.count), !part.isEmpty else { throw CocoaError(.fileReadUnknown) }
                    bytes.append(part)
                }
                return bytes
            }
            do {
                while true {
                    let header = try read(2)
                    let count = Int(header[0]) + Int(header[1]) * 256
                    let event: Event
                    switch count {
                    case 0: event = .began
                    case 1: event = .ended
                    case 2: event = .candidate
                    case 640: event = .pcm(try read(count))
                    default: throw CocoaError(.fileReadCorruptFile)
                    }
                    onMain { [weak self] in guard let self, !self.stopped, !self.suspended, self.worker === worker else { return }; self.event(event) }
                }
            } catch { onMain { [weak self] in guard let self, !self.stopped, !self.suspended, self.worker === worker else { return }; self.failed("Speech detector disconnected.") } }
        }
        return writer
    }

    var readerVoice: ReaderVoice?
    private var speechVoice: String?
    private var pronunciationReader: ReaderVoice?
    var playbackStarted: () -> Void = {}
    private func renderNextPassage() {
        guard !stopped, rendering == nil, let passage = passages.first(where: { !$0.complete }) else { return }
        rendering = passage
        func complete() {
            passage.complete = true; rendering = nil
            passage.deliver?(nil)
            renderNextPassage()
        }
        func systemVoice() {
            let synth = self.synth ?? AVSpeechSynthesizer()
            self.synth = synth; synth.delegate = self
            synth.write(passage.utterance) { [weak self] audio in
                guard let buffer = audio as? AVAudioPCMBuffer else { return }
                onMain {
                    guard let self, !self.stopped, self.rendering === passage else { return }
                    if buffer.frameLength > 0 { passage.append(buffer) } else { complete() }
                }
            }
        }
        if passage.pronunciation {
            let data = try? Data(contentsOf: ConversationPronunciation.root.appendingPathComponent("config.json"))
            let settings = data.flatMap { (try? JSONSerialization.jsonObject(with: $0)) as? [String:Any] }
            if settings?["voice"] as? String == "Pocket Cosette" {
                if pronunciationReader == nil { pronunciationReader = ReaderVoice(voice: ConversationPronunciation.root.appendingPathComponent("cosette.safetensors").path) }
            } else { pronunciationReader?.stop(); pronunciationReader = nil }
        }
        if let readerVoice = passage.pronunciation ? pronunciationReader : readerVoice {
            readerVoice.generate(passage.utterance.speechString, audio: { [weak self] buffer, words, final in
                guard let self, !self.stopped, self.rendering === passage else { return }
                guard let buffer else {
                    readerVoice.stop(); if passage.pronunciation { self.pronunciationReader = nil } else { self.readerVoice = nil }
                    if !passage.pronunciation, self.speechVoice != nil {
                        self.failed("The configured speech voice could not be loaded. Choose an installed voice with hey-boss chat speech, or use --reset.")
                    } else if passage.frames == 0 { systemVoice() } else { complete() }
                    return
                }
                if !words.isEmpty { passage.words = words }
                passage.append(buffer)
                if final { complete() }
            }, timing: { [weak self, weak passage] words in
                guard let self, let passage, self.passages.contains(where: { $0 === passage }) else { return }
                passage.words = words
            })
        } else if !passage.pronunciation, speechVoice != nil {
            failed("The configured speech voice is unavailable. Install Hey Talk or use hey-boss chat speech --reset.")
        } else { systemVoice() }
    }
    func prepareVoice(_ voice: String?) {
        if speechVoice != voice {
            stopPlayback()
            readerVoice?.stop(); readerVoice = nil
            speechVoice = voice
        }
        if readerVoice == nil { readerVoice = ReaderVoice(voice: voice) }
    }
    func speak(_ text: String, pronunciation: Bool = false, voice: String? = nil, following: [(text: String, pronunciation: Bool)] = [], highlight: @escaping (NSRange) -> Void, finished: @escaping () -> Void) {
        guard !stopped else { return }
        if let first = passages.first, first.utterance.speechString != text || first.pronunciation != pronunciation {
            stopPlayback()
        }
        if speechVoice != voice || readerVoice == nil { prepareVoice(voice) }
        let window = [(text: text, pronunciation: pronunciation)] + following
        passages.append(contentsOf: window.dropFirst(passages.count).map { Passage($0.text, pronunciation: $0.pronunciation) })
        let passage = passages[0]
        if phoneSession != nil {
            phoneGeneration += 1; phonePlayed = 0; phoneSent = 0; phonePassage = passage
            passage.deliver = { [weak self] _ in self?.notifyPhone() }
            notifyPhone()
            var nextWord = 0, announced = false
            phoneFinish = { [weak self] in
                guard let self else { return }
                self.phoneProgress = nil; self.phonePassage = nil; self.phoneFinish = nil
                self.passages.removeFirst(); finished()
            }
            phoneProgress = { [weak self] in
                guard let self, !self.paused, self.phonePlayed > 0 else { return }
                if !announced { announced = true; self.playbackStarted() }
                while nextWord < passage.words.count, passage.words[nextWord].0 <= self.phonePlayed {
                    highlight(passage.words[nextWord].1); nextWord += 1
                }
            }
            renderNextPassage()
            return
        }
        playbackBase = 0; playedThrough = 0
        var nextWord = 0, outstanding = 0, scheduledThrough = 0, started = false, announced = false
        func checkEnd() {
            guard !self.suspended, passage.complete, outstanding == 0, self.passages.first === passage else { return }
            self.schedulePassage = nil; passage.deliver = nil; self.passages.removeFirst()
            self.timer?.invalidate(); self.player.stop(); finished()
        }
        func enqueue(_ buffer: AVAudioPCMBuffer?) {
            guard !self.stopped, !self.suspended, self.passages.first === passage else { return }
            guard var buffer else { checkEnd(); return }
            let skip = max(0, self.playbackBase - scheduledThrough)
            scheduledThrough += Int(buffer.frameLength)
            let end = scheduledThrough, generation = self.scheduleGeneration
            guard skip < Int(buffer.frameLength) else { return }
            if skip > 0 {
                let length = buffer.frameLength - AVAudioFrameCount(skip)
                let tail = AVAudioPCMBuffer(pcmFormat: buffer.format, frameCapacity: length)!
                tail.frameLength = length
                let stride = Int(buffer.format.streamDescription.pointee.mBytesPerFrame)
                for (source, destination) in zip(UnsafeMutableAudioBufferListPointer(buffer.mutableAudioBufferList), UnsafeMutableAudioBufferListPointer(tail.mutableAudioBufferList)) {
                    memcpy(destination.mData!, source.mData!.advanced(by: skip * stride), Int(length) * stride)
                }
                buffer = tail
            }
            if !started && self.player.outputFormat(forBus: 0) != buffer.format {
                self.engine.connect(self.player, to: self.engine.mainMixerNode, format: buffer.format)
            }
            started = true; outstanding += 1
            self.player.scheduleBuffer(buffer, completionCallbackType: .dataPlayedBack) { _ in
                onMain { [weak self] in
                    guard let self, !self.stopped, self.scheduleGeneration == generation, self.passages.first === passage else { return }
                    self.playedThrough = max(self.playedThrough, end)
                    outstanding -= 1; checkEnd()
                }
            }
            if self.engine.isRunning && !self.paused && !self.player.isPlaying { self.player.play() }
            if !announced { announced = true; self.playbackStarted() }
        }
        timer = Timer.scheduledTimer(withTimeInterval: 0.035, repeats: true) { [weak self] _ in
            guard let self, !self.paused, self.player.isPlaying else { return }
            let frame = self.playbackFrame
            var current: NSRange?
            while nextWord < passage.words.count, passage.words[nextWord].0 <= frame {
                current = passage.words[nextWord].1; nextWord += 1
            }
            if let current { highlight(current) }
        }
        passage.deliver = enqueue
        schedulePassage = {
            outstanding = 0; scheduledThrough = 0; started = false
            for buffer in passage.buffers { enqueue(buffer) }
            if passage.complete { checkEnd() }
        }
        schedulePassage?()
        renderNextPassage()
    }
    private var paused = false
    var isDucked: Bool { player.volume < 1 && !paused }
    private var tentativeDuck: Timer?
    func anticipateSpeech() {
        guard !paused, !stopped, tentativeDuck == nil, player.volume == 1 else { return }
        // An unconfirmed onset may soften a word, but never stop the passage.
        player.volume = 0.48; notifyPhone()
        tentativeDuck = Timer.scheduledTimer(withTimeInterval: 0.28, repeats: false) { [weak self] _ in
            self?.duck(false)
        }
    }
    func duck(_ quiet: Bool) {
        tentativeDuck?.invalidate(); tentativeDuck = nil
        let volume: Float = quiet ? 0.22 : 1
        if player.volume != volume { player.volume = volume; notifyPhone() }
    }
    func pause() {
        guard !paused else { return }
        // The native player's reported time can reset briefly when paused.
        if schedulePassage != nil { parkedFrame = playbackFrame }
        paused = true; notifyPhone()
        if player.engine != nil { player.pause() }
    }
    func resume() {
        guard paused else { return }
        if let parkedFrame { playedThrough = max(playedThrough, parkedFrame); self.parkedFrame = nil }
        paused = false; notifyPhone()
        if engine.isRunning && passages.first?.deliver != nil { player.play() }
    }
    func suspend() {
        guard !suspended else { return }
        restartEngine = engine.isRunning
        let cursor = schedulePassage == nil ? nil : playbackFrame
        suspended = true
        pause()
        if let cursor { parkedFrame = max(cursor, playbackFrame) }
        scheduleGeneration += 1
        if player.engine != nil { player.stop() }
        if restartEngine { engine.pause() }
        inputSince.withLock { $0 = .max }
        reference.withLock { $0.pcm.removeAll() }
        closeDetector()
    }
    func reactivate(cli: String, play: Bool) throws {
        guard suspended else { return }
        if tapped || phoneSession != nil { _ = try listen(cli: cli, duplex: tapped || phoneDuplex) }
        inputSince.withLock { $0 = mach_absolute_time() }
        if restartEngine { try engine.start() }
        suspended = false
        if let parkedFrame {
            playbackBase = parkedFrame; playedThrough = parkedFrame; self.parkedFrame = nil
            schedulePassage?()
        }
        if play { resume() }
    }
    private func closeDetector() {
        detectorInput.withLock { try? $0?.close(); $0 = nil }
        detectorLog?.readabilityHandler = nil; detectorLog = nil
        if let worker, worker.isRunning { worker.terminate() }
        worker = nil
    }
    func resetInput(cli: String) throws {
        inputSince.withLock { $0 = .max }
        closeDetector()
        _ = try listen(cli: cli, duplex: tapped || phoneDuplex)
        inputSince.withLock { $0 = mach_absolute_time() }
    }
    func stopPlayback() {
        duck(false)
        phoneGeneration += 1; phonePassage = nil; phoneFinish = nil; phonePlayed = 0; phoneSent = 0
        phoneProgress = nil; notifyPhone()
        parkedFrame = nil; schedulePassage = nil; scheduleGeneration += 1
        paused = false
        passages.forEach { $0.deliver = nil }; passages.removeAll(); rendering = nil
        timer?.invalidate(); synth?.stopSpeaking(at: .immediate)
        // A final PCM chunk can leave alignment or the next prefetched passage in flight.
        // Invalidate their callbacks too, while retaining an idle, warm model.
        if readerVoice?.cancel() == true { readerVoice = nil }
        if pronunciationReader?.cancel() == true { pronunciationReader = nil }
        if player.engine != nil { player.stop() }
    }
    func stop() {
        guard !stopped else { return }; stopped = true
        if let phoneActivity { ProcessInfo.processInfo.endActivity(phoneActivity); self.phoneActivity = nil }
        phoneWatchdog?.invalidate(); phoneWatchdog = nil
        if let outputChanged {
            AudioObjectRemovePropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &defaultOutput, .main, outputChanged)
            self.outputChanged = nil
        }
        NotificationCenter.default.removeObserver(self, name: .AVAudioEngineConfigurationChange, object: engine)
        stopPlayback(); readerVoice?.stop(); readerVoice = nil; pronunciationReader?.stop(); pronunciationReader = nil; micWatch?.invalidate()
        engine.stop()
        removeTaps()
        reference.withLock { $0.archive?.finish(); $0.archive = nil }
        closeDetector()
    }
}

struct SpokenComment: Codable {
    let requestID: String
    let id: String
    let line: Int?
    let version: Int
    let quote: String?
    let text: String
    var operation: String {
        get throws {
            var payload = ["command": "comment", "id": id, "body": line.map { "Line \($0) · revision \(version)\n\n\(text)" } ?? text]
            payload["quote"] = quote
            return String(decoding: try JSONEncoder().encode(payload), as: UTF8.self)
        }
    }
}

#if canImport(FoundationModels)
@available(macOS 26, *)
@Generable
struct ConversationTitle { var title: String }

@available(macOS 26, *)
final class ConversationMeter: NSButton {
    private(set) var phase = VoiceConversation.Phase.idle
    private var paused = false, muted = false, microphone = false, processing = false
    private var heights = Array(repeating: CGFloat(4), count: 11)
    private var lastSample: TimeInterval = 0
    private lazy var width = widthAnchor.constraint(equalToConstant: 36)
    private let glass = NSGlassEffectView()
    private let face = NSView()
    private let mark = CAShapeLayer(), wave = CAShapeLayer(), rim = CAShapeLayer(), reply = CALayer(), divider = CALayer()
    override init(frame: NSRect) {
        super.init(frame: frame)
        title = ""; isBordered = false; focusRingType = .exterior
        glass.style = .clear; glass.cornerRadius = 8; glass.contentView = face
        glass.frame = bounds; glass.autoresizingMask = [.width, .height]; addSubview(glass)
        face.wantsLayer = true
        for layer in [mark, wave, rim, reply, divider] { face.layer?.addSublayer(layer) }
        rim.fillColor = nil; rim.lineWidth = 2; rim.lineCap = .round
        glass.layer?.masksToBounds = true
        width.isActive = true
        setAccessibilityElement(true); setAccessibilityRole(.button)
    }
    required init?(coder: NSCoder) { fatalError("ConversationMeter is not archived") }
    override func hitTest(_ point: NSPoint) -> NSView? { super.hitTest(point) == nil ? nil : self }
    override func highlight(_ flag: Bool) {
        super.highlight(flag); glass.alphaValue = flag ? 0.65 : 1
    }
    func show(_ next: VoiceConversation.Phase, microphone: Bool, processing: Bool, paused: Bool = false, muted: Bool = false) {
        guard next != phase || self.paused != paused || self.muted != muted || self.microphone != microphone || self.processing != processing else { return }
        if self.microphone != microphone || self.muted != muted { heights = Array(repeating: 4, count: 11) }
        self.paused = paused; self.muted = muted; self.microphone = microphone; self.processing = processing
        phase = next
        let responding = processing || next == .speaking || paused
        let motion = !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        NSAnimationContext.runAnimationGroup { context in
            context.duration = motion ? 0.18 : 0
            context.timingFunction = CAMediaTimingFunction(controlPoints: 0.2, 0, 0, 1)
            width.animator().constant = microphone ? (responding ? 146 : 104) : 36
        }
        glass.cornerRadius = microphone ? 18 : 8
        if processing && motion {
            if rim.animation(forKey: "thinking") == nil {
                let spin = CABasicAnimation(keyPath: "transform.rotation.z")
                spin.fromValue = 0; spin.toValue = Double.pi * 2; spin.duration = 1.1; spin.repeatCount = .infinity
                rim.add(spin, forKey: "thinking")
            }
        } else {
            rim.removeAnimation(forKey: "thinking")
        }
        needsLayout = true
    }
    func capture(_ pcm: Data) {
        let now = ProcessInfo.processInfo.systemUptime
        guard now - lastSample >= 0.078 else { return }; lastSample = now
        let rms = pcm.withUnsafeBytes { bytes -> Double in
            let samples = bytes.bindMemory(to: Int16.self)
            return sqrt(samples.reduce(0) { let v = Double($1)/32768; return $0 + v*v } / Double(max(1, samples.count)))
        }
        heights.removeFirst(); heights.append(4 + 18 * pow(min(1, rms * 8), 0.75)); needsLayout = true
        if ["local.hey-boss.desktop", "local.hey-boss.chats"].contains(Bundle.main.bundleIdentifier ?? "") {
            DistributedNotificationCenter.default().postNotificationName(.init("local.hey-boss.conversation"), object: "local.hey-boss.desktop", userInfo: ["level": rms], deliverImmediately: true)
        }
    }
    override func viewDidChangeEffectiveAppearance() { super.viewDidChangeEffectiveAppearance(); needsLayout = true }
    override func layout() {
        super.layout()
        let dark = effectiveAppearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
        let rgb = microphone && !muted ? (dark ? 0x80cfca : 0x168179) : (dark ? 0xa1afff : 0x4655b5)
        let ink = NSColor(srgbRed: CGFloat(rgb >> 16)/255, green: CGFloat(rgb >> 8 & 255)/255, blue: CGFloat(rgb & 255)/255, alpha: 1)
        let mid = bounds.midY, x = microphone ? CGFloat(20) : bounds.midX
        let logo = CGMutablePath(), bars = CGMutablePath()
        let symbol = microphone ? (muted ? "mic.slash" : "mic.fill") : paused ? "pause.fill" : phase == .speaking ? "speaker.wave.2.fill" : nil
        if let symbol, let speaker = NSImage(systemSymbolName: symbol, accessibilityDescription: nil) {
            mark.contents = speaker.withSymbolConfiguration(.init(paletteColors: [ink]))?.cgImage(forProposedRect: nil, context: nil, hints: nil)
            mark.contentsGravity = .resizeAspect
        } else if !processing {
            mark.contents = nil
            for (dx, h): (CGFloat, CGFloat) in [(-5, 6), (0, 14), (5, 9)] {
                logo.addRoundedRect(in: CGRect(x: x + dx - 1, y: mid - h/2, width: 2, height: h), cornerWidth: 1, cornerHeight: 1)
            }
        }
        if microphone {
            for (i,h) in heights.enumerated() {
                let height = muted ? 4 : h
                bars.addRoundedRect(in: CGRect(x: 40 + CGFloat(i)*5, y: mid-height/2, width: 2, height: height), cornerWidth: 1, cornerHeight: 1)
            }
        }
        CATransaction.begin(); CATransaction.setDisableActions(true)
        if symbol == nil { mark.contents = nil }
        mark.frame = symbol != nil ? CGRect(x: x-9, y: mid-9, width: 18, height: 18) : bounds
        mark.path = logo; mark.fillColor = ink.cgColor
        wave.path = bars; wave.fillColor = ink.withAlphaComponent(muted ? 0.35 : 1).cgColor
        let responding = processing || phase == .speaking || paused
        divider.isHidden = !microphone || !responding
        divider.frame = CGRect(x: 104, y: mid-10, width: 1, height: 20)
        divider.backgroundColor = NSColor.separatorColor.cgColor
        let replyX = microphone ? bounds.width - 21 : bounds.midX
        reply.frame = CGRect(x: replyX-9, y: mid-9, width: 18, height: 18)
        reply.isHidden = !microphone || processing || !responding
        reply.contents = NSImage(systemSymbolName: paused ? "pause.fill" : "speaker.wave.2.fill", accessibilityDescription: nil)?.withSymbolConfiguration(.init(paletteColors: [.labelColor]))?.cgImage(forProposedRect: nil, context: nil, hints: nil)
        reply.contentsGravity = .resizeAspect
        rim.isHidden = !processing
        rim.bounds = CGRect(x: 0, y: 0, width: 18, height: 18); rim.position = CGPoint(x: replyX, y: mid)
        let arc = CGMutablePath(); arc.addArc(center: CGPoint(x: 9, y: 9), radius: 7, startAngle: 0, endAngle: .pi * 1.5, clockwise: false)
        rim.path = arc; rim.strokeColor = NSColor.labelColor.cgColor
        CATransaction.commit()
    }
}

@available(macOS 26, *)
final class ConversationWaiting: NSView {
    private let bars = (0..<3).map { _ in CALayer() }
    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        for (index, bar) in bars.enumerated() {
            bar.frame = CGRect(x: 3 + CGFloat(index) * 7, y: 6, width: 3, height: 12)
            bar.cornerRadius = 1.5
            layer?.addSublayer(bar)
        }
        NSLayoutConstraint.activate([widthAnchor.constraint(equalToConstant: 26), heightAnchor.constraint(equalToConstant: 24)])
        setAccessibilityElement(true); setAccessibilityRole(.image); setAccessibilityLabel("Waiting for reply")
    }
    required init?(coder: NSCoder) { fatalError("ConversationWaiting is not archived") }
    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        for (index, bar) in bars.enumerated() {
            bar.removeAllAnimations()
            guard window != nil, !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion else { continue }
            let pulse = CAKeyframeAnimation(keyPath: "transform.scale.y")
            pulse.values = [0.35, 1, 0.35]; pulse.keyTimes = [0, 0.5, 1]
            pulse.duration = 1.2; pulse.beginTime = CACurrentMediaTime() + Double(index) * 0.14
            pulse.repeatCount = .infinity
            pulse.timingFunctions = [CAMediaTimingFunction(name: .easeInEaseOut), CAMediaTimingFunction(name: .easeInEaseOut)]
            bar.add(pulse, forKey: "waiting")
        }
        needsLayout = true
    }
    override func viewDidChangeEffectiveAppearance() { super.viewDidChangeEffectiveAppearance(); needsLayout = true }
    override func layout() {
        super.layout()
        let dark = effectiveAppearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
        let ink = dark ? NSColor(srgbRed: 0.63, green: 0.69, blue: 1, alpha: 1) : NSColor(srgbRed: 0.27, green: 0.33, blue: 0.71, alpha: 1)
        CATransaction.begin(); CATransaction.setDisableActions(true)
        for bar in bars { bar.backgroundColor = ink.cgColor }
        CATransaction.commit()
    }
}

@available(macOS 26, *)
final class ConversationStatus: NSTextField {
    override var stringValue: String { didSet { toolTip = stringValue; setAccessibilityLabel(stringValue); needsDisplay = true } }
    override var intrinsicContentSize: NSSize { NSSize(width: 24, height: 32) }
    override func draw(_ dirtyRect: NSRect) {
        NSImage(systemSymbolName: "exclamationmark.circle", accessibilityDescription: nil)?
            .withSymbolConfiguration(.init(paletteColors: [.secondaryLabelColor]))?
            .draw(in: NSRect(x: (bounds.width - 16)/2, y: (bounds.height - 16)/2, width: 16, height: 16))
    }
}

@available(macOS 26, *)
final class ConversationComposer: NSTextField {
    override var intrinsicContentSize: NSSize {
        var size = super.intrinsicContentSize
        if bounds.width > 0, let cell {
            // Editable fields otherwise report a single line even when the draft wraps.
            size.height = cell.cellSize(forBounds: NSRect(x: 0, y: 0, width: bounds.width, height: .greatestFiniteMagnitude)).height
        }
        return size
    }
    override func setFrameSize(_ newSize: NSSize) {
        let old = frame.size
        super.setFrameSize(newSize)
        if old.width != newSize.width { invalidateIntrinsicContentSize() }
        if old != newSize, let editor = currentEditor() as? NSTextView, editor.selectedRange().length == 0 {
            editor.scrollRangeToVisible(editor.selectedRange())
        }
    }
}

@available(macOS 26, *)
final class ConversationText: NSTextField {
    private var paintingWord = false
    func paintWord(_ styled: NSAttributedString) {
        paintingWord = true; attributedStringValue = styled; paintingWord = false
    }
    override func invalidateIntrinsicContentSize() {
        // A background color change does not change line breaks or height.
        if !paintingWord { super.invalidateIntrinsicContentSize() }
    }
}

@available(macOS 26, *)
final class ConversationCaption: NSPanel {
    let line = NSTextField(labelWithString: "")
    private let font = NSFont.systemFont(ofSize: 20, weight: .medium)
    private var passage = "", typesetter: CTTypesetter?, page = NSRange()
    let media = ConversationMediaView()
    lazy var imagePanel: NSPanel = {
        let panel = NSPanel(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        panel.title = "Reply image"; panel.level = level; panel.hidesOnDeactivate = false
        panel.collectionBehavior = collectionBehavior
        panel.isOpaque = false; panel.backgroundColor = .clear; panel.hasShadow = true
        panel.isMovableByWindowBackground = true
        panel.appearance = NSAppearance(named: .darkAqua); panel.contentView = media
        return panel
    }()
    private var currentWord = NSRange()
    static func style(_ face: NSView) {
        face.wantsLayer = true
        face.layer?.cornerRadius = 24; face.layer?.cornerCurve = .continuous
        face.layer?.backgroundColor = NSColor(srgbRed: 0.11, green: 0.12, blue: 0.16, alpha: 1).cgColor
        face.layer?.borderWidth = 1
        face.layer?.borderColor = NSColor(srgbRed: 0.36, green: 0.38, blue: 0.51, alpha: 1).cgColor
    }
    init() {
        super.init(contentRect: NSRect(x: 0, y: 0, width: 464, height: 54), styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        title = "Spoken reply"; level = .floating; hidesOnDeactivate = false
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]
        ignoresMouseEvents = true; isOpaque = false; backgroundColor = .clear
        let face = NSView(frame: NSRect(origin: .zero, size: frame.size))
        Self.style(face)
        line.font = font; line.alignment = .center; line.maximumNumberOfLines = 1
        line.frame = NSRect(x: 18, y: 14, width: frame.width - 36, height: 26)
        face.addSubview(line); contentView = face
        NotificationCenter.default.addObserver(self, selector: #selector(arrange), name: NSApplication.didChangeScreenParametersNotification, object: nil)
    }
    // Keep the same caption baseline between passages; the image never chases the words.
    @objc private func arrange() {
        let screens = NSScreen.screens
        guard let screen = (media.isHidden || !imagePanel.isVisible ? nil : imagePanel.screen).flatMap({ screens.contains($0) ? $0 : nil })
                ?? (isVisible ? self.screen : nil)
                ?? screens.first(where: { $0.frame.contains(NSEvent.mouseLocation) }) ?? NSScreen.main else { return }
        let area = screen.visibleFrame, drawing = media.drawingSize
        let width = min(area.width - 24, max(464, (drawing?.width ?? 0) + 56))
        let y = area.minY + min(80, area.height * 0.12)
        let rect = NSRect(x: (area.midX - width / 2).rounded(), y: y.rounded(), width: width, height: 54)
        if frame != rect { setFrame(rect, display: true) }
        let textWidth = min(width - 36, 720)
        let textRect = NSRect(x: (width - textWidth) / 2, y: 14, width: textWidth, height: 26)
        if line.frame != textRect {
            line.frame = textRect
            page = NSRange()
            if isVisible { display(passage, word: currentWord) }
        }
        if let drawing {
            let bottom = rect.maxY + 8
            let height = min(max(170, ceil(drawing.height) + 100), area.height * 0.62, max(1, area.maxY - bottom - 12))
            imagePanel.setFrame(NSRect(x: rect.minX, y: bottom, width: width, height: height), display: true)
        }
    }
    func showMedia(_ image: NSImage, title: String, kind: String) {
        _ = imagePanel
        media.display(image, title: title, kind: kind, svg: nil)
        arrange(); imagePanel.orderFrontRegardless()
    }
    func showSlides(_ deck: ConversationSlideView, title: String) {
        _ = imagePanel
        media.displaySlides(deck, title: title)
        arrange(); imagePanel.orderFrontRegardless()
    }
    func showCircuit(_ bytes: Data, title: String, drawingStyle: DrawingStyle? = nil) {
        _ = imagePanel
        media.displayCircuit(bytes, title: title, drawingStyle:drawingStyle)
        arrange(); imagePanel.orderFrontRegardless(); media.updateCircuitVisibility()
    }
    func hideMedia() {
        imagePanel.orderOut(nil); media.clear(); media.isHidden = true; arrange()
    }
    func display(_ text: String, word: NSRange) {
        guard word.length > 0, NSMaxRange(word) <= text.utf16.count else { return }
        if !isVisible { arrange() }
        currentWord = word
        if passage != text || typesetter == nil {
            passage = text; page = NSRange()
            typesetter = CTTypesetterCreateWithAttributedString(NSAttributedString(string: text, attributes: [.font: font]))
        }
        guard let typesetter else { return }
        if word.location < page.location { page = NSRange() }
        while NSMaxRange(page) <= word.location {
            let start = NSMaxRange(page)
            page = NSRange(location: start, length: max(1, CTTypesetterSuggestLineBreak(typesetter, start, line.bounds.width - 6)))
        }
        let style = NSMutableParagraphStyle(); style.alignment = .center
        let styled = NSMutableAttributedString(string: (text as NSString).substring(with: page).trimmingCharacters(in: .newlines),
            attributes: [.font: font, .foregroundColor: NSColor(white: 0.94, alpha: 1), .paragraphStyle: style])
        let local = NSIntersectionRange(word, page)
        let relative = NSRange(location: local.location - page.location, length: local.length)
        if NSMaxRange(relative) <= styled.length {
            styled.addAttributes([.backgroundColor: NSColor(srgbRed: 0.30, green: 0.28, blue: 0.53, alpha: 1), .foregroundColor: NSColor.white, .underlineStyle: NSUnderlineStyle.single.rawValue], range: relative)
        }
        line.attributedStringValue = styled
        if !isVisible { orderFrontRegardless() }
    }
}
@available(macOS 26, *)
final class ConversationWindow: NSWindow {
    override func sendEvent(_ event: NSEvent) {
        if event.type == .keyDown, [36, 76].contains(event.keyCode),
           event.modifierFlags.intersection([.command, .option, .control, .shift]) == .shift,
           let chat = delegate as? VoiceConversation, let editor = chat.input.currentEditor() as? NSTextView,
           firstResponder === editor, !editor.hasMarkedText() {
            editor.insertNewlineIgnoringFieldEditor(nil)
            return
        }
        if event.type == .keyDown, event.keyCode == 53, event.modifierFlags.intersection([.command, .option, .control, .shift]).isEmpty,
           attachedSheet == nil, let chat = delegate as? VoiceConversation,
           chat.phase != .idle, (firstResponder as? NSTextView)?.hasMarkedText() != true {
            chat.stop(chat.audio == nil ? "Reply stopped" : "Voice off")
            return
        }
        super.sendEvent(event)
    }
}


func circuitTargets(_ source: String) -> [[String: Any]] {
    guard source.utf8.count <= 1_048_576 else { return [] }
    let names = [
        "w": "Wire", "g": "Ground", "r": "Resistor", "c": "Capacitor", "l": "Inductor",
        "v": "Voltage source", "R": "Voltage rail", "i": "Current source", "s": "Switch",
        "O": "Probe", "p": "Probe", "d": "Diode", "162": "LED", "a": "Op amp",
        "L": "Logic input", "M": "Logic output", "I": "Inverter", "150": "AND gate",
        "151": "NAND gate", "152": "OR gate", "153": "NOR gate", "154": "XOR gate",
        "165": "555 timer", "163": "Decade counter", "x": "Text"
    ]
    var targets: [[String: Any]] = [], counts: [String: Int] = [:]
    var component = 0
    for line in source.components(separatedBy: "\n") {
        // Match the circuit engine's ASCII whitespace tokenizer.
        let words = line.split { $0.unicodeScalars.allSatisfy { $0.value <= 32 } }
        guard let type = words.first else { continue }
        if type.hasPrefix("#") || ["$", "o", "h", "&", "%", "?", "B"].contains(type) { continue }
        guard let name = names[String(type)], words.count >= 6, component < 1024 else { return [] }
        // Text consumes an engine index but renders without a data-element group.
        defer { component += 1 }
        if type == "x" { continue }
        counts[name, default: 0] += 1
        var label = "\(name) \(counts[name]!)"
        if words.count > 6, let unit = ["r": "Ω", "c": "F", "l": "H"][String(type)] {
            label += " (\(words[6]) \(unit))"
        }
        targets.append(["label": label, "component": component])
    }
    return targets
}

func imageTargets(_ data: Data) -> [[String: Any]] {
    guard data.count <= 32 * 1024 * 1024,
          let source = CGImageSourceCreateWithData(data as CFData, [kCGImageSourceShouldCache: false] as CFDictionary),
          let identifier = CGImageSourceGetType(source), let type = UTType(identifier as String),
          type.conforms(to: .image), !type.conforms(to: .svg),
          let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
          let width = properties[kCGImagePropertyPixelWidth] as? NSNumber,
          let height = properties[kCGImagePropertyPixelHeight] as? NSNumber else { return [] }
    let w = width.doubleValue, h = height.doubleValue
    guard w.isFinite, h.isFinite, w > 0, h > 0, w <= 16384, h <= 16384, w * h <= 16_777_216 else { return [] }
    let options: [CFString: Any] = [
        kCGImageSourceCreateThumbnailFromImageAlways: true,
        kCGImageSourceCreateThumbnailWithTransform: true,
        kCGImageSourceThumbnailMaxPixelSize: 2048,
        kCGImageSourceShouldCacheImmediately: true
    ]
    guard let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else { return [] }
    let request = VNRecognizeTextRequest()
    request.recognitionLevel = .fast
    request.usesLanguageCorrection = false
    do { try VNImageRequestHandler(cgImage: image).perform([request]) }
    catch { return [] }
    return (request.results ?? []).prefix(256).compactMap { observation in
        guard let text = observation.topCandidates(1).first?.string.trimmingCharacters(in: .whitespacesAndNewlines),
              !text.isEmpty else { return nil }
        let box = observation.boundingBox
        return ["label": text, "x": Double(box.minX), "y": Double(1 - box.maxY),
                "w": Double(box.width), "h": Double(box.height)]
    }
}


// Coordinates use the SVG viewBox, with a top-left origin, normalized to 0...1.
func svgTargets(_ data: Data) -> [[String: Any]] {
    guard data.count <= 8_000_000, let source = String(data: data, encoding: .utf8),
          !source.contains("<!ENTITY") else { return [] }
    let reader = SVGTargetReader()
    let parser = XMLParser(data: data)
    parser.shouldResolveExternalEntities = false
    parser.externalEntityResolvingPolicy = .never
    parser.delegate = reader
    guard parser.parse(), let root = reader.root, root.name == "svg" else { return [] }
    let vb = SVGTargetReader.numbers(root.attributes["viewBox"] ?? "")
    let viewport: CGRect
    if vb.count == 4 { viewport = CGRect(x: vb[0], y: vb[1], width: vb[2], height: vb[3]) }
    else { viewport = CGRect(x: 0, y: 0, width: SVGTargetReader.number(root.attributes["width"]), height: SVGTargetReader.number(root.attributes["height"])) }
    guard viewport.width > 0, viewport.height > 0, viewport.width.isFinite, viewport.height.isFinite else { return [] }
    let result = reader.targets(reader.measure(root, transform: .identity, inherited: [:]).targets)
    return result.prefix(2_000).compactMap { target in
        let rect = target.bounds.intersection(viewport)
        guard !rect.isNull, rect.width > 0, rect.height > 0 else { return nil }
        return ["x": Double((rect.minX - viewport.minX) / viewport.width),
                "y": Double((rect.minY - viewport.minY) / viewport.height),
                "w": Double(rect.width / viewport.width), "h": Double(rect.height / viewport.height),
                "label": String(target.label.prefix(512))]
    }
}

private final class SVGTargetReader: NSObject, XMLParserDelegate {
    final class Element {
        let name: String
        let attributes: [String: String]
        var children = [Element]()
        let classes: Set<String>
        init(_ name: String, _ attributes: [String: String]) {
            self.name = name; self.attributes = attributes
            classes = Set((attributes["class"] ?? "").split(whereSeparator: \.isWhitespace).map(String.init))
        }
        var content = ""
        var path: CGPath?
        var slice: Int?
    }
    typealias Target = (element: Element, bounds: CGRect, label: String)
    var root: Element?
    private var stack = [Element]()
    private var count = 0
    private var slices = 0
    private static let transforms = try! NSRegularExpression(pattern: #"([A-Za-z]+)\s*\(([^)]*)\)"#)
    private static let numeric = try! NSRegularExpression(pattern: #"[-+]?(?:\d*\.\d+|\d+\.?\d*)(?:[eE][-+]?\d+)?"#)
    static func numbers(_ text: String) -> [Double] {
        numeric.matches(in: text, range: NSRange(text.startIndex..., in: text)).compactMap {
            guard let range = Range($0.range, in: text), let value = Double(text[range]), value.isFinite, abs(value) <= 1e9 else { return nil }
            return value
        }
    }
    static func number(_ text: String?, _ fallback: Double = 0) -> Double { numbers(text ?? "").first ?? fallback }
    func parser(_ parser: XMLParser, didStartElement name: String, namespaceURI: String?, qualifiedName: String?, attributes: [String: String]) {
        count += 1
        guard count <= 20_000, stack.count < 128 else { parser.abortParsing(); return }
        let element = Element(name.components(separatedBy: ":").last ?? name, attributes)
        // Zero-valued slices still occupy a legend entry even when they have no bounds.
        if element.classes.contains("mmdc-pie-slice") { element.slice = slices; slices += 1 }
        if let parent = stack.last { parent.children.append(element) } else { root = element }
        stack.append(element)
    }
    func parser(_ parser: XMLParser, foundCharacters string: String) {
        for element in stack where ["text", "tspan", "title", "desc"].contains(element.name) { element.content += string }
    }
    func parser(_ parser: XMLParser, foundCDATA data: Data) { self.parser(parser, foundCharacters:String(data:data, encoding:.utf8) ?? "") }
    func parser(_ parser: XMLParser, didEndElement name: String, namespaceURI: String?, qualifiedName: String?) {
        _ = stack.popLast()
    }
    func parser(_ parser: XMLParser, resolveExternalEntityName name: String, systemID: String?) -> Data? { nil }

    // Nearest geometry searches prune whole branches instead of comparing every edge to every node.
    private final class GeometryIndex {
        let bounds: CGRect
        let indices: [Int]
        let left: GeometryIndex?
        let right: GeometryIndex?
        init(_ boxes: [CGRect], _ indices: [Int]) {
            bounds = indices.reduce(CGRect.null) { $0.union(boxes[$1]) }
            if indices.count <= 8 {
                self.indices = indices; left = nil; right = nil
            } else {
                let horizontal = bounds.width >= bounds.height
                let sorted = indices.sorted { horizontal ? boxes[$0].midX < boxes[$1].midX : boxes[$0].midY < boxes[$1].midY }
                let middle = sorted.count / 2
                self.indices = []
                left = GeometryIndex(boxes, Array(sorted[..<middle]))
                right = GeometryIndex(boxes, Array(sorted[middle...]))
            }
        }
        static func distance(_ point: CGPoint, _ box: CGRect) -> CGFloat {
            let dx = max(box.minX - point.x, 0, point.x - box.maxX)
            let dy = max(box.minY - point.y, 0, point.y - box.maxY)
            return dx*dx + dy*dy
        }
        func nearest(_ point: CGPoint, distance: (Int) -> CGFloat) -> Int? {
            var best: Int?, limit = CGFloat.infinity
            func visit(_ branch: GeometryIndex) {
                guard !branch.bounds.isNull, Self.distance(point, branch.bounds) <= limit else { return }
                for index in branch.indices {
                    let value = distance(index)
                    if value < limit || (value == limit && index < (best ?? Int.max)) { best = index; limit = value }
                }
                if let left = branch.left, let right = branch.right {
                    if Self.distance(point, left.bounds) <= Self.distance(point, right.bounds) { visit(left); visit(right) }
                    else { visit(right); visit(left) }
                }
            }
            visit(self)
            return best
        }
    }

    func targets(_ measured: [Target]) -> [Target] {
        guard measured.contains(where: { !$0.element.classes.isDisjoint(with: ["mmdc-node", "mmdc-edge", "mmdc-group", "mmdc-note", "mmdc-pie-slice"]) }) else { return measured }
        var result = measured
        let nodes = result.indices.filter { result[$0].element.classes.contains("mmdc-node") }
        let edges = result.indices.filter { result[$0].element.classes.contains("mmdc-edge") }
        let pills = result.indices.filter { result[$0].element.classes.contains("mmdc-label-pill") }
        var byID = [String: Int](), counts = [String: Int](), consumed = Set<Int>()
        for index in nodes {
            let id = result[index].element.attributes["data-id"] ?? ""
            if !id.isEmpty { byID[id] = index }
        }
        // Gantt bars have their text in a separate label_<task id> group.
        for index in nodes {
            let id = result[index].element.attributes["data-id"] ?? ""
            if let label = byID["label_" + id], let schedule = byID["schedule_" + id] {
                result[index].label = result[label].label + ": " + result[schedule].label
                result[index].bounds = result[index].bounds.union(result[label].bounds).union(result[schedule].bounds)
                consumed.formUnion([label, schedule])
            }
            if !id.hasSuffix("__footer") { counts[result[index].label, default: 0] += 1 }
        }
        for index in nodes where counts[result[index].label, default: 0] > 1 {
            if let id = result[index].element.attributes["data-id"], !id.isEmpty { result[index].label += " (\(id))" }
        }
        for index in nodes {
            if let id = result[index].element.attributes["data-id"], id.hasSuffix("__footer"), let header = byID[String(id.dropLast(8))] {
                result[index].label = result[header].label + " (footer)"
            }
        }
        for index in result.indices where result[index].element.classes.contains("mmdc-pie-slice") {
            if let slice = result[index].element.slice, let legend = byID["legend_\(slice)"] { result[index].label = "Slice: " + result[legend].label }
        }
        let nodeBoxes = nodes.map { result[$0].bounds }
        let nodeIndex = GeometryIndex(nodeBoxes, Array(nodeBoxes.indices))
        func nearbyNode(_ point: CGPoint) -> String? {
            guard let match = nodeIndex.nearest(point, distance: { GeometryIndex.distance(point, nodeBoxes[$0]) }) else { return nil }
            let node = result[nodes[match]]
            // Sequence participants appear at both ends of their lifeline.
            if let id = node.element.attributes["data-id"], id.hasSuffix("__footer"), let header = byID[String(id.dropLast(8))] {
                return result[header].label
            }
            return node.label
        }
        var segments = [(start: CGPoint, end: CGPoint, edge: Int)]()
        for index in edges {
            guard let path = result[index].element.children.first(where: { $0.path != nil })?.path else { continue }
            let firstSegment = segments.count
            var point = CGPoint.zero, start = CGPoint.zero
            func line(_ end: CGPoint) { segments.append((point, end, index)); point = end }
            path.applyWithBlock { item in
                let p = item.pointee.points
                switch item.pointee.type {
                case .moveToPoint: point = p[0]; start = point
                case .addLineToPoint: line(p[0])
                case .addQuadCurveToPoint:
                    let from = point
                    for step in 1...8 {
                        let t = CGFloat(step)/8, u = 1-t
                        line(CGPoint(x:u*u*from.x+2*u*t*p[0].x+t*t*p[1].x, y:u*u*from.y+2*u*t*p[0].y+t*t*p[1].y))
                    }
                case .addCurveToPoint:
                    let from = point
                    for step in 1...8 {
                        let t = CGFloat(step)/8, u = 1-t
                        line(CGPoint(x:u*u*u*from.x+3*u*u*t*p[0].x+3*u*t*t*p[1].x+t*t*t*p[2].x,
                                     y:u*u*u*from.y+3*u*u*t*p[0].y+3*u*t*t*p[1].y+t*t*t*p[2].y))
                    }
                case .closeSubpath: line(start)
                @unknown default: break
                }
            }
            let id = result[index].element.attributes["data-id"] ?? "arrow"
            if segments.count > firstSegment, let from = nearbyNode(segments[firstSegment].start), let to = nearbyNode(point) {
                result[index].label = "\(from) → \(to)"
            } else { result[index].label = id }
        }
        let segmentBoxes = segments.map { CGRect(x:min($0.start.x,$0.end.x), y:min($0.start.y,$0.end.y), width:abs($0.end.x-$0.start.x), height:abs($0.end.y-$0.start.y)) }
        let edgeIndex = GeometryIndex(segmentBoxes, Array(segmentBoxes.indices))
        for index in pills {
            let point = CGPoint(x:result[index].bounds.midX, y:result[index].bounds.midY)
            let match = edgeIndex.nearest(point) { i in
                let segment = segments[i], dx = segment.end.x-segment.start.x, dy = segment.end.y-segment.start.y
                let length = dx*dx + dy*dy
                let t = length > 0 ? max(0, min(1, ((point.x-segment.start.x)*dx + (point.y-segment.start.y)*dy)/length)) : 0
                let x = point.x-segment.start.x-t*dx, y = point.y-segment.start.y-t*dy
                return x*x + y*y
            }
            if let match {
                let edge = segments[match].edge
                result[edge].label += ": " + result[index].label
                result[edge].bounds = result[edge].bounds.union(result[index].bounds)
            }
        }
        counts.removeAll(keepingCapacity: true)
        for index in edges { counts[result[index].label, default: 0] += 1 }
        for index in edges where counts[result[index].label, default: 0] > 1 {
            if let id = result[index].element.attributes["data-id"] { result[index].label += " (\(id))" }
        }
        // Keep one target per semantic object, omitting the canvas and its decorative primitives.
        return result.indices.filter { !consumed.contains($0) && !result[$0].element.classes.isDisjoint(with: ["mmdc-node", "mmdc-edge", "mmdc-group", "mmdc-note", "mmdc-pie-slice"]) }.map { result[$0] }
    }

    // Apply local SVG transforms before the inherited transform (SVG's column-vector order).
    private func transform(_ source: String) -> CGAffineTransform {
        var result = CGAffineTransform.identity
        for match in Self.transforms.matches(in: source, range: NSRange(source.startIndex..., in: source)) {
            let name = String(source[Range(match.range(at: 1), in: source)!])
            let v = Self.numbers(String(source[Range(match.range(at: 2), in: source)!]))
            var t = CGAffineTransform.identity
            switch name {
            case "matrix" where v.count == 6: t = CGAffineTransform(a:v[0], b:v[1], c:v[2], d:v[3], tx:v[4], ty:v[5])
            case "translate" where !v.isEmpty: t = CGAffineTransform(translationX:v[0], y:v.count > 1 ? v[1] : 0)
            case "scale" where !v.isEmpty: t = CGAffineTransform(scaleX:v[0], y:v.count > 1 ? v[1] : v[0])
            case "rotate" where !v.isEmpty:
                t = CGAffineTransform(rotationAngle:v[0] * .pi / 180)
                if v.count == 3 { t = CGAffineTransform(translationX:-v[1], y:-v[2]).concatenating(t).concatenating(CGAffineTransform(translationX:v[1], y:v[2])) }
            case "skewX" where v.count == 1: t.c = tan(v[0] * .pi / 180)
            case "skewY" where v.count == 1: t.b = tan(v[0] * .pi / 180)
            default: continue
            }
            result = t.concatenating(result)
        }
        return result
    }

    func measure(_ element: Element, transform parent: CGAffineTransform, inherited: [String: String]) -> (bounds: CGRect, targets: [Target]) {
        let a = element.attributes
        // A zero-value Safe Bash slice has only a radius, even when its bounding box is nonempty.
        if element.slice != nil, element.name == "path", a["d"]?.contains("A") != true { return (.null, []) }
        var style = inherited
        for key in ["fill", "stroke", "stroke-width", "font-size", "font-family", "font-weight", "text-anchor", "visibility"] {
            if let value = a[key] { style[key] = value }
        }
        for declaration in (a["style"] ?? "").split(separator: ";") {
            let pair = declaration.split(separator: ":", maxSplits: 1).map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            if pair.count == 2 { style[pair[0]] = pair[1] }
        }
        let excluded = ["defs", "symbol", "clipPath", "mask", "marker", "pattern", "script", "style", "metadata", "title", "desc", "foreignObject"]
        guard !excluded.contains(element.name), a["display"] != "none", style["display"] != "none",
              Self.number(a["opacity"] ?? style["opacity"], 1) > 0 else { return (.null, []) }
        var t = transform(a["transform"] ?? "").concatenating(parent)
        guard [t.a,t.b,t.c,t.d,t.tx,t.ty].allSatisfy({ $0.isFinite && abs($0) <= 1e12 }) else { return (.null, []) }
        var bounds = CGRect.null
        var targets = [Target]()
        let path = CGMutablePath()
        func n(_ key: String, _ fallback: Double = 0) -> Double { Self.number(a[key], fallback) }
        let visible = style["visibility"] != "hidden" && style["visibility"] != "collapse"
        let stroked = !["none", "transparent"].contains(style["stroke"] ?? "none") && Self.number(style["stroke-width"], 1) > 0
        let painted = !["none", "transparent"].contains(style["fill"] ?? "black") || stroked
        if visible && painted {
            switch element.name {
            case "rect", "image":
                if n("width") > 0 && n("height") > 0 { path.addRect(CGRect(x:n("x"), y:n("y"), width:n("width"), height:n("height"))) }
            case "circle", "ellipse":
                let rx = element.name == "circle" ? n("r") : n("rx"), ry = element.name == "circle" ? n("r") : n("ry")
                if rx > 0 && ry > 0 { path.addEllipse(in:CGRect(x:n("cx")-rx, y:n("cy")-ry, width:2*rx, height:2*ry)) }
            case "line" where stroked: path.move(to:CGPoint(x:n("x1"), y:n("y1"))); path.addLine(to:CGPoint(x:n("x2"), y:n("y2")))
            case "polyline", "polygon":
                let points = Self.numbers(a["points"] ?? "")
                for i in stride(from:0, to:points.count - points.count % 2, by:2) {
                    let point = CGPoint(x:points[i], y:points[i+1])
                    if i == 0 { path.move(to:point) } else { path.addLine(to:point) }
                }
                if element.name == "polygon" { path.closeSubpath() }
            case "path": if let parsed = Self.path(a["d"] ?? "") { path.addPath(parsed) }
            case "text":
                let text = element.content.trimmingCharacters(in:.whitespacesAndNewlines)
                let size = max(1, min(1_000, Self.number(style["font-size"], 16)))
                let font = NSFont(name:style["font-family"] ?? "Helvetica", size:size) ?? NSFont.systemFont(ofSize:size)
                let width = a["textLength"] == nil ? (text as NSString).size(withAttributes:[.font:font]).width : n("textLength")
                let anchor = style["text-anchor"] ?? "start"
                let x = n("x") + n("dx") - (anchor == "middle" ? width/2 : anchor == "end" ? width : 0)
                if !text.isEmpty { path.addRect(CGRect(x:x, y:n("y") + n("dy") - font.ascender, width:width, height:font.ascender-font.descender)) }
            default: break
            }
        }
        if !path.isEmpty, let transformed = path.copy(using:&t) {
            bounds = transformed.boundingBoxOfPath
            if element.name == "path" { element.path = transformed }
        }
        // Give horizontal and vertical strokes a selectable area as well.
        if !bounds.isNull, stroked {
            let padding = max(0.5, Self.number(style["stroke-width"], 1) * max(hypot(t.a,t.b), hypot(t.c,t.d)) / 2)
            bounds = bounds.insetBy(dx:-padding, dy:-padding)
        }
        if element.name != "text" {
            for child in element.children {
                let measured = measure(child, transform:t, inherited:style)
                bounds = bounds.union(measured.bounds)
                targets.append(contentsOf:measured.targets)
            }
        }
        let title = element.children.first { $0.name == "title" }?.content ?? ""
        let texts = element.children.filter { $0.name == "text" }.map(\.content).joined(separator:" ")
        let label = [a["aria-label"] ?? "", texts, title, a["id"] ?? a["data-id"] ?? ""].first { !$0.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty } ?? ""
        let classes = element.classes
        let semantic = !classes.isDisjoint(with:["node", "edge", "cluster", "mmdc-node", "mmdc-edge", "mmdc-group", "mmdc-note", "mmdc-label-pill"])
        let namedGroup = element.name == "g" && !classes.contains("graph") && (!label.isEmpty || semantic)
        let isShape = ["rect", "circle", "ellipse", "line", "polyline", "polygon", "path", "text", "image"].contains(element.name)
        if !bounds.isNull, bounds.width > 0, bounds.height > 0, namedGroup || isShape {
            let name = element.name == "text" ? element.content : label.isEmpty ? element.name : label
            targets = [(element, bounds, name.trimmingCharacters(in:.whitespacesAndNewlines))]
        }
        // Graphviz's graph-level rectangle is a background, not a target.
        if classes.contains("graph") {
            targets.removeAll { ["rect", "polygon"].contains($0.element.name) && $0.bounds.contains(bounds.insetBy(dx:1, dy:1)) }
        }
        return (bounds, targets)
    }

    private static let pathTokens = try! NSRegularExpression(pattern:#"[A-Za-z]|[-+]?(?:\d*\.\d+|\d+\.?\d*)(?:[eE][-+]?\d+)?"#)
    private static func path(_ source: String) -> CGPath? {
        guard source.utf8.count <= 200_000 else { return nil }
        let tokens = pathTokens.matches(in:source, range:NSRange(source.startIndex..., in:source)).map { String(source[Range($0.range, in:source)!]) }
        let path = CGMutablePath()
        var i = 0, command = "", previous = ""
        var point = CGPoint.zero, start = CGPoint.zero, control = CGPoint.zero
        while i < tokens.count {
            if tokens[i].first?.isLetter == true { command = tokens[i]; i += 1 }
            let upper = command.uppercased(), relative = command != upper
            if upper == "Z" { path.closeSubpath(); point = start; previous = upper; command = ""; continue }
            let counts = ["M":2, "L":2, "H":1, "V":1, "C":6, "S":4, "Q":4, "T":2, "A":7]
            guard let count = counts[upper], i + count <= tokens.count else { return nil }
            let v = tokens[i..<i+count].compactMap(Double.init)
            guard v.count == count, v.allSatisfy({ $0.isFinite && abs($0) <= 1e9 }) else { return nil }
            i += count
            func p(_ index: Int) -> CGPoint { CGPoint(x:v[index] + (relative ? point.x : 0), y:v[index+1] + (relative ? point.y : 0)) }
            switch upper {
            case "M": point = p(0); path.move(to:point); start = point; command = relative ? "l" : "L"
            case "L": point = p(0); path.addLine(to:point)
            case "H": point.x = v[0] + (relative ? point.x : 0); path.addLine(to:point)
            case "V": point.y = v[0] + (relative ? point.y : 0); path.addLine(to:point)
            case "C": let c1 = p(0), c2 = p(2), end = p(4); path.addCurve(to:end, control1:c1, control2:c2); control = c2; point = end
            case "S":
                let c1 = ["C", "S"].contains(previous) ? CGPoint(x:2*point.x-control.x, y:2*point.y-control.y) : point
                let c2 = p(0), end = p(2); path.addCurve(to:end, control1:c1, control2:c2); control = c2; point = end
            case "Q": let c = p(0), end = p(2); path.addQuadCurve(to:end, control:c); control = c; point = end
            case "T":
                let c = ["Q", "T"].contains(previous) ? CGPoint(x:2*point.x-control.x, y:2*point.y-control.y) : point
                let end = p(0); path.addQuadCurve(to:end, control:c); control = c; point = end
            case "A":
                let end = p(5)
                arc(path, from:point, to:end, rx:abs(v[0]), ry:abs(v[1]), rotation:v[2], large:v[3] != 0, sweep:v[4] != 0)
                point = end
            default: return nil
            }
            previous = upper
        }
        return path
    }

    private static func arc(_ path: CGMutablePath, from: CGPoint, to: CGPoint, rx: Double, ry: Double, rotation: Double, large: Bool, sweep: Bool) {
        guard rx > 0, ry > 0 else { path.addLine(to:to); return }
        guard from != to else { return }
        let phi = rotation * .pi / 180, c = cos(phi), s = sin(phi)
        let dx = (from.x-to.x)/2, dy = (from.y-to.y)/2
        let x = c*dx+s*dy, y = -s*dx+c*dy
        let scale = max(1, sqrt(x*x/(rx*rx)+y*y/(ry*ry)))
        guard scale.isFinite else { path.addLine(to:to); return }
        let rx = rx*scale, ry = ry*scale
        guard rx <= 1e12, ry <= 1e12 else { path.addLine(to:to); return }
        let denominator = rx*rx*y*y+ry*ry*x*x
        guard denominator > 0 else { path.addLine(to:to); return }
        let factor = (large == sweep ? -1.0 : 1.0) * sqrt(max(0, (rx*rx*ry*ry-denominator)/denominator))
        let cx = factor*rx*y/ry, cy = -factor*ry*x/rx
        let center = CGPoint(x:c*cx-s*cy+(from.x+to.x)/2, y:s*cx+c*cy+(from.y+to.y)/2)
        let start = atan2((y-cy)/ry, (x-cx)/rx)
        var delta = atan2((-y-cy)/ry, (-x-cx)/rx)-start
        if sweep && delta < 0 { delta += 2 * .pi }
        if !sweep && delta > 0 { delta -= 2 * .pi }
        let steps = max(1, Int(ceil(abs(delta)/(.pi/2))))
        func p(_ angle: Double) -> CGPoint { CGPoint(x:center.x+c*rx*cos(angle)-s*ry*sin(angle), y:center.y+s*rx*cos(angle)+c*ry*sin(angle)) }
        func tangent(_ angle: Double) -> CGPoint { CGPoint(x:-c*rx*sin(angle)-s*ry*cos(angle), y:-s*rx*sin(angle)+c*ry*cos(angle)) }
        for step in 0..<steps {
            let a = start+delta*Double(step)/Double(steps), b = start+delta*Double(step+1)/Double(steps)
            let k = 4/3 * tan((b-a)/4), pa = p(a), pb = p(b), ta = tangent(a), tb = tangent(b)
            path.addCurve(to:pb, control1:CGPoint(x:pa.x+k*ta.x, y:pa.y+k*ta.y), control2:CGPoint(x:pb.x-k*tb.x, y:pb.y-k*tb.y))
        }
    }
}

struct DrawingStyle: Codable, Equatable {
    let fontFamily: String?
    let ink: String?
    let fill: String?
    let paper: String?
    let strokeWidth: Double?
    let roughness: Double?
    let seed: Double?

    init?(_ value: Any?) {
        guard let value = value as? [String:Any] else { return nil }
        func text(_ key: String, _ pattern: String) -> String? {
            guard let text = value[key] as? String, text.utf8.count <= 256,
                  text.range(of:pattern, options:.regularExpression) != nil else { return nil }
            return text
        }
        func number(_ key: String, _ range: ClosedRange<Double>) -> Double? {
            guard let n = value[key] as? NSNumber, CFGetTypeID(n) != CFBooleanGetTypeID(), n.doubleValue.isFinite,
                  range.contains(n.doubleValue) else { return nil }
            return n.doubleValue
        }
        fontFamily = text("fontFamily", #"\A[A-Za-z0-9 -]+(?:,[A-Za-z0-9 -]+)*\z"#)
        ink = text("ink", #"\A#[0-9a-fA-F]{6}\z"#)
        fill = text("fill", #"\A#[0-9a-fA-F]{6}\z"#)
        paper = text("paper", #"\A#[0-9a-fA-F]{6}\z"#)
        strokeWidth = number("strokeWidth", 0...100)
        roughness = number("roughness", 0...10)
        seed = number("seed", 0...4294967295)
    }
    var payload: [String:Any] {
        var value: [String:Any] = [:]
        value["fontFamily"] = fontFamily; value["ink"] = ink; value["fill"] = fill; value["paper"] = paper
        value["strokeWidth"] = strokeWidth; value["roughness"] = roughness; value["seed"] = seed
        return value
    }
    private enum CodingKeys: String, CodingKey { case fontFamily, ink, fill, paper, strokeWidth, roughness, seed }
    init(from decoder: Decoder) throws {
        let fields = try decoder.container(keyedBy:CodingKeys.self)
        var value: [String:Any] = [:]
        for key in [CodingKeys.fontFamily, .ink, .fill, .paper] { value[key.rawValue] = try? fields.decode(String.self, forKey:key) }
        for key in [CodingKeys.strokeWidth, .roughness, .seed] { value[key.rawValue] = try? fields.decode(Double.self, forKey:key) }
        self = DrawingStyle(value)!
    }
    static func color(_ hex: String?) -> NSColor? {
        guard let hex, let rgb = UInt32(hex.dropFirst(), radix:16) else { return nil }
        return NSColor(srgbRed:CGFloat((rgb >> 16) & 255)/255, green:CGFloat((rgb >> 8) & 255)/255, blue:CGFloat(rgb & 255)/255, alpha:1)
    }
}

private struct VisualIndex {
    var elements: [[String]]
    var boxes: [String:[String:Any]] = [:]
    var snapshot: String

    init(_ text: String = "", _ blocks: [[String]] = [], _ targets: [String:[[String:Any]]] = [:]) {
        elements = blocks
        snapshot = text
        for (i, page) in blocks.enumerated() {
            for j in page.indices {
                let parent = "s\(i+1)-e\(j+1)"
                guard let children = targets[parent] else { continue }
                for (k, var box) in children.enumerated() {
                    let id = "\(parent)-t\(k+1)"
                    let label = box.removeValue(forKey:"label") as? String ?? ""
                    let line = "[\(id)] " + label.prefix(120).split(whereSeparator: \.isWhitespace).joined(separator:" ")
                    box["ref"] = parent
                    boxes[id] = box
                    elements[i].append(line)
                    snapshot += "\n" + line
                }
            }
        }
    }

    func description(page: Int) -> String {
        guard page > 0, page <= elements.count else { return snapshot }
        let lines = elements[page - 1]
        var cues = elements.count > 1 ? ["<slide index=\"\(page)\"/>"] : []
        if let line = lines.first(where: { $0.prefix(while: { $0 != "]" }).hasSuffix("-t1") }) ?? lines.dropFirst().first ?? lines.first,
           let end = line.firstIndex(of:"]") {
            let ref = line[line.index(after:line.startIndex)..<end]
            cues += ["<highlight target=\"\(ref)\"/>", "<point target=\"\(ref)\"/>", "<clear/>"]
        }
        return snapshot + "\nReply cues: " + cues.joined(separator:" ")
    }

    func applyBoxes(_ state: inout [String:Any]) {
        for key in ["highlight","point"] {
            state[key + "Box"] = (state[key] as? String).flatMap { boxes[$0] }
        }
    }
}

final class ConversationSlideView: NSView {
    // Run on the agent's reader queue, before forwarding the event to AppKit.
    nonisolated static func targets(_ media: [String:Any]) -> [String:[[String:Any]]] {
        guard let encoded = media["data"] as? String, let data = Data(base64Encoded:encoded) else { return [:] }
        var result: [String:[[String:Any]]] = [:]
        var remaining = 512
        func add(_ ref: String, _ bytes: Data, _ type: String) {
            guard remaining > 0 else { return }
            let targets: [[String:Any]]
            if type == "Falstad" || type.hasPrefix("application/x-falstad") {
                targets = circuitTargets(String(decoding:bytes, as:UTF8.self))
            } else if type == "Image" || (type.hasPrefix("image/") && !type.hasPrefix("image/svg+xml")) {
                targets = Thread.isMainThread ? [] : imageTargets(bytes)
            } else {
                targets = svgTargets(bytes)
            }
            if !targets.isEmpty {
                result[ref] = Array(targets.prefix(remaining))
                remaining -= targets.count
            }
        }
        if media["kind"] as? String == "Slides" {
            guard let bundle = try? JSONSerialization.jsonObject(with:data) as? [String:Any],
                  let source = bundle["markdown"] as? String, source.contains("![") else { return [:] }
            let assets = bundle["assets"] as? [String:String] ?? [:]
            var seen: [String:String] = [:]
            for (i,slide) in parse(source).enumerated() {
                for (j,block) in slide.blocks.enumerated() {
                    guard let path = block.destination, remaining > 0 else { continue }
                    let ref = "s\(i+1)-e\(j+1)"
                    if let previous = seen[path] {
                        if let targets = result[previous] {
                            result[ref] = Array(targets.prefix(remaining))
                            remaining -= targets.count
                        }
                    } else if let (bytes,type) = asset(path, assets) {
                        seen[path] = ref
                        add(ref,bytes,type)
                    }
                }
            }
        } else {
            add("s1-e1",data,media["kind"] as? String ?? "Image")
        }
        return result
    }

    private struct Block {
        var kind: String
        var source: String
        var level = 0
        var destination: String?
    }
    private struct Slide {
        var blocks: [Block]
        var notes: String
    }
    private struct Item {
        var ref: String
        var text: NSAttributedString?
        var image: NSImage?
        var media: ConversationMediaView?
        var rect: NSRect
        var vectorPending = false
    }
    private var slides: [Slide] = []
    private var assets: [String: String] = [:]
    private var items: [Item] = []
    private var current = 0
    private var highlighted: String?
    private var pointed: String?
    private var highlightBox: [String: Any]?
    private var pointBox: [String: Any]?
    private var generation = 0
    private var contentScale: CGFloat = 1
    private var contentOrigin = NSPoint(x: 64, y: 64)
    private let previous = NSButton(title: "Previous", target: nil, action: nil)
    private let next = NSButton(title: "Next", target: nil, action: nil)
    private let position = NSTextField(labelWithString: "")
    private var drawingStyle: DrawingStyle?
    private var ink: NSColor { DrawingStyle.color(drawingStyle?.ink) ?? NSColor(srgbRed: 23 / 255, green: 34 / 255, blue: 57 / 255, alpha: 1) }
    private let accent = NSColor(srgbRed: 79 / 255, green: 70 / 255, blue: 206 / 255, alpha: 1)
    var onSlide: ((Int) -> Void)?
    var slideCount: Int { slides.count }
    override var isFlipped: Bool { true }
    override var acceptsFirstResponder: Bool { true }
    override var mouseDownCanMoveWindow: Bool { false }

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layer?.cornerRadius = 12
        layer?.masksToBounds = true
        previous.target = self; previous.action = #selector(goBack)
        next.target = self; next.action = #selector(goNext)
        for button in [previous, next] {
            button.bezelStyle = .recessed
            button.isBordered = false
            button.font = .systemFont(ofSize: 24, weight: .medium)
            button.contentTintColor = accent
            button.controlSize = .small
            addSubview(button)
        }
        previous.title = "‹"; next.title = "›"
        previous.setAccessibilityLabel("Previous slide"); next.setAccessibilityLabel("Next slide")
        position.font = .monospacedDigitSystemFont(ofSize: 12, weight: .medium)
        position.textColor = .secondaryLabelColor
        position.alignment = .center
        addSubview(position)
        setAccessibilityElement(true)
        setAccessibilityRole(.group)
        setAccessibilityLabel("Slide presentation")
    }
    required init?(coder: NSCoder) { nil }

    func load(_ bytes: Data) throws -> String {
        guard let payload = try JSONSerialization.jsonObject(with: bytes) as? [String: Any],
              let source = payload["markdown"] as? String else {
            throw StorageError(description: "Expected a slide deck with markdown and assets.")
        }
        let parsed = Self.parse(source)
        guard !parsed.isEmpty else { throw StorageError(description: "The slide deck is empty.") }
        drawingStyle = DrawingStyle(payload["drawingStyle"])
        slides = parsed
        assets = payload["assets"] as? [String: String] ?? [:]
        current = 0; highlighted = nil; pointed = nil
        renderSlide()
        return snapshot()
    }

    func cue(_ cue: [String: Any]) {
        let ref = (cue["highlightBox"] as? [String: Any])?["ref"] as? String ?? (cue["pointBox"] as? [String: Any])?["ref"] as? String ?? (cue["highlight"] as? String) ?? (cue["point"] as? String)
        let referencedIndex = ref.flatMap { Int($0.dropFirst().prefix(while: { $0.isNumber })) }
        if let index = (cue["index"] as? Int) ?? referencedIndex, slides.indices.contains(index - 1), current != index - 1 {
            current = index - 1; highlighted = nil; pointed = nil
            renderSlide()
        }
        if cue["clear"] as? Bool == true { highlighted = nil; pointed = nil; highlightBox = nil; pointBox = nil }
        if cue["highlight"] != nil || cue["highlightBox"] != nil { highlighted = cue["highlight"] as? String; highlightBox = cue["highlightBox"] as? [String: Any] }
        if cue["point"] != nil || cue["pointBox"] != nil { pointed = cue["point"] as? String; pointBox = cue["pointBox"] as? [String: Any] }
        for item in items where item.image == nil { item.media?.cue(cue) }
        needsDisplay = true
    }

    private(set) var elements: [[String]] = []
    private func snapshot() -> String {
        elements = []
        return slides.enumerated().map { index, slide in
            var lines = ["Slide \(index + 1) of \(slides.count)"]
            for (number, block) in slide.blocks.enumerated() {
                let text = plainText(block)
                lines.append("[s\(index + 1)-e\(number + 1)] " + text.split(whereSeparator: \.isWhitespace).joined(separator: " "))
            }
            elements.append(Array(lines.dropFirst()))
            if !slide.notes.isEmpty { lines.append("Notes: " + markdown(slide.notes, size: 26, color: ink).string) }
            return lines.joined(separator: "\n")
        }.joined(separator: "\n\n")
    }

    private func plainText(_ block: Block) -> String {
        if block.kind == "code" || block.kind == "image" { return block.source }
        let source = block.kind == "listitem" ? block.source.replacingOccurrences(of: #"(?m)^\s*(?:[-+*]|\d+[.)])\s+"#, with: "", options: .regularExpression) : block.source
        return markdown(source, size: 26, color: ink).string
    }

    // Parse slide boundaries before blocks so separators inside code stay literal.
    nonisolated private static func parse(_ source: String) -> [Slide] {
        var chunks: [(body: [String], notes: [String])] = []
        var body: [String] = [], notes: [String] = []
        var inNotes = false
        var fence: Character?, fenceLength = 0
        for line in source.replacingOccurrences(of: "\r\n", with: "\n").components(separatedBy: "\n") {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if let marker = trimmed.first, marker == "`" || marker == "~" {
                let length = trimmed.prefix(while: { $0 == marker }).count
                if length >= 3 {
                    if fence == nil { fence = marker; fenceLength = length }
                    else if fence == marker && length >= fenceLength && trimmed.dropFirst(length).allSatisfy(\.isWhitespace) { fence = nil }
                    if inNotes { notes.append(line) } else { body.append(line) }
                    continue
                }
            }
            if fence == nil && (trimmed == "---" || trimmed == "--") {
                chunks.append((body, notes)); body = []; notes = []; inNotes = false
            } else if fence == nil, let match = trimmed.range(of: #"^Notes?:\s*"#, options: [.regularExpression, .caseInsensitive]) {
                inNotes = true
                notes.append(String(trimmed[match.upperBound...]))
            } else if inNotes { notes.append(line) }
            else { body.append(line) }
        }
        chunks.append((body, notes))
        return chunks.compactMap { chunk in
            let blocks = parseBlocks(chunk.body)
            let notes = chunk.notes.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
            return blocks.isEmpty && notes.isEmpty ? nil : Slide(blocks: blocks, notes: notes)
        }
    }

    nonisolated private static func parseBlocks(_ lines: [String]) -> [Block] {
        var blocks: [Block] = []
        var i = 0
        let heading = try! NSRegularExpression(pattern: #"^(#{1,6})\s+(.*)$"#)
        let list = try! NSRegularExpression(pattern: #"^ {0,3}(?:[-+*]|\d+[.)])\s+"#)
        let image = try! NSRegularExpression(pattern: #"^!\[([^\]]*)\]\(\s*(?:<([^>]+)>|([^\s]+?))(?:\s+[\"'][^\"']*[\"'])?\s*\)$"#)
        func matches(_ regex: NSRegularExpression, _ line: String) -> Bool {
            regex.firstMatch(in: line, range: NSRange(line.startIndex..., in: line)) != nil
        }
        func special(_ line: String) -> Bool {
            let value = line.trimmingCharacters(in: .whitespaces)
            return value.isEmpty || matches(heading, value) || matches(list, line) || value.hasPrefix(">") || value.hasPrefix("```") || value.hasPrefix("~~~") || value.hasPrefix("<")
        }
        while i < lines.count {
            let line = lines[i], value = line.trimmingCharacters(in: .whitespaces)
            if value.isEmpty { i += 1; continue }
            if value.hasPrefix("<!--") {
                repeat { let done = lines[i].contains("-->"); i += 1; if done { break } } while i < lines.count
                continue
            }
            if value.hasPrefix("<") { i += 1; continue }
            if value.hasPrefix("```") || value.hasPrefix("~~~") {
                let marker = value.first!, count = value.prefix(while: { $0 == marker }).count
                i += 1; var code: [String] = []
                while i < lines.count {
                    let end = lines[i].trimmingCharacters(in: .whitespaces)
                    if end.prefix(while: { $0 == marker }).count >= count && end.dropFirst(count).allSatisfy(\.isWhitespace) { i += 1; break }
                    code.append(lines[i]); i += 1
                }
                blocks.append(Block(kind: "code", source: code.joined(separator: "\n"))); continue
            }
            if let match = heading.firstMatch(in: value, range: NSRange(value.startIndex..., in: value)) {
                blocks.append(Block(kind: "heading", source: (value as NSString).substring(with: match.range(at: 2)), level: match.range(at: 1).length)); i += 1; continue
            }
            if matches(list, line) {
                let indent = line.prefix(while: { $0 == " " }).count
                var item = [line]; i += 1
                while i < lines.count {
                    if (matches(list, lines[i]) && lines[i].prefix(while: { $0 == " " }).count <= indent) || (!lines[i].hasPrefix(" ") && !lines[i].isEmpty) { break }
                    if lines[i].isEmpty && (i + 1 >= lines.count || !lines[i + 1].hasPrefix(" ")) { break }
                    item.append(lines[i]); i += 1
                }
                blocks.append(Block(kind: "listitem", source: item.joined(separator: "\n"))); continue
            }
            if value.hasPrefix(">") {
                var quote: [String] = []
                while i < lines.count && lines[i].trimmingCharacters(in: .whitespaces).hasPrefix(">") {
                    quote.append(lines[i].trimmingCharacters(in: .whitespaces).dropFirst().trimmingCharacters(in: .whitespaces)); i += 1
                }
                blocks.append(Block(kind: "blockquote", source: quote.joined(separator: "\n"))); continue
            }
            var paragraph = [line]; i += 1
            while i < lines.count && !special(lines[i]) { paragraph.append(lines[i]); i += 1 }
            let source = paragraph.joined(separator: "\n")
            if let match = image.firstMatch(in: source, range: NSRange(source.startIndex..., in: source)) {
                let pathRange = match.range(at: 2).location == NSNotFound ? match.range(at: 3) : match.range(at: 2)
                blocks.append(Block(kind: "image", source: (source as NSString).substring(with: match.range(at: 1)), destination: (source as NSString).substring(with: pathRange)))
            } else {
                let table = paragraph.count > 1 && paragraph[1].range(of: #"^\s*\|?\s*:?-{3,}"#, options: .regularExpression) != nil
                blocks.append(Block(kind: table ? "table" : "paragraph", source: source))
            }
        }
        return blocks
    }

    private func attributed(_ block: Block) -> NSAttributedString {
        let cover = slides[current].blocks.count <= 2 && slides[current].blocks.allSatisfy { $0.kind == "heading" || $0.kind == "paragraph" }
        let size: CGFloat = block.kind == "heading" ? (cover && block.level == 1 ? 64 : block.level == 1 ? 44 : block.level == 2 ? 36 : block.level == 3 ? 30 : 26) : 26
        let value: NSMutableAttributedString
        if block.kind == "code" || block.kind == "table" {
            value = NSMutableAttributedString(string: block.source, attributes: [.font: NSFont.monospacedSystemFont(ofSize: 22, weight: .regular), .foregroundColor: ink])
        } else {
            let source = block.kind == "listitem" ? block.source.replacingOccurrences(of: #"(?m)^( +)[-+*]\s+"#, with: "$1◦  ", options: .regularExpression) : block.source
            value = NSMutableAttributedString(attributedString: markdown(source, size: size, color: ink))
            if block.kind == "heading" { value.addAttribute(.font, value: NSFont.systemFont(ofSize: size, weight: .bold), range: NSRange(location: 0, length: value.length)) }
        }
        if let family = drawingStyle?.fontFamily, block.kind != "code", block.kind != "table" {
            let families = family.split(separator:",").map { $0.trimmingCharacters(in:.whitespaces) }
            value.enumerateAttribute(.font, in:NSRange(location:0, length:value.length)) { attribute, range, _ in
                guard let original = attribute as? NSFont,
                      !original.fontDescriptor.symbolicTraits.contains(.monoSpace),
                      let font = families.lazy.compactMap({ NSFont(name:$0, size:original.pointSize) }).first else { return }
                let traits = NSFontManager.shared.traits(of:original).intersection([.boldFontMask, .italicFontMask])
                value.addAttribute(.font, value:NSFontManager.shared.convert(font, toHaveTrait:traits), range:range)
            }
        }
        let paragraph = NSMutableParagraphStyle()
        paragraph.minimumLineHeight = size * (block.kind == "heading" ? (cover && block.level == 1 ? 1.05 : 1.15) : 1.4)
        if drawingStyle?.fontFamily != nil {
            let layout = NSLayoutManager()
            value.enumerateAttribute(.font, in: NSRange(location: 0, length: value.length)) { attribute, _, _ in
                guard let font = attribute as? NSFont else { return }
                paragraph.minimumLineHeight = max(paragraph.minimumLineHeight, layout.defaultLineHeight(for: font))
            }
        }
        paragraph.maximumLineHeight = paragraph.minimumLineHeight
        paragraph.lineBreakMode = .byWordWrapping
        if block.kind == "listitem" { paragraph.headIndent = 28 }
        value.addAttribute(.paragraphStyle, value: paragraph, range: NSRange(location: 0, length: value.length))
        return value
    }

    nonisolated private static func asset(_ destination: String, _ assets: [String:String]) -> (Data, String)? {
        let source = assets[destination] ?? assets[destination.removingPercentEncoding ?? destination] ?? assets[destination.hasPrefix("./") ? String(destination.dropFirst(2)) : destination] ?? destination
        guard source.hasPrefix("data:"), let comma = source.firstIndex(of: ",") else { return nil }
        let header = String(source[source.index(source.startIndex, offsetBy: 5)..<comma])
        let body = String(source[source.index(after: comma)...])
        let data = header.contains(";base64") ? Data(base64Encoded: body, options: .ignoreUnknownCharacters) : body.removingPercentEncoding?.data(using: .utf8)
        return data.map { ($0, header) }
    }

    private var pageSize = NSSize(width:960, height:540)
    private var portraitImage = false
    private var contentWidth: CGFloat { pageSize.width - 128 }
    private func renderSlide() {
        generation += 1
        highlightBox = nil; pointBox = nil
        for item in items { item.media?.clear(); item.media?.removeFromSuperview() }
        items = []
        guard slides.indices.contains(current) else { return }
        let token = generation
        portraitImage = false
        for (index, block) in slides[current].blocks.enumerated() {
            let ref = "s\(current + 1)-e\(index + 1)"
            var item = Item(ref: ref, rect: NSRect(x: 64, y: 64, width: contentWidth, height: 0))
            if block.kind == "image", let destination = block.destination, let (bytes, type) = Self.asset(destination, assets) {
                if type.hasPrefix("application/x-falstad") {
                    let media = ConversationMediaView(frame: .zero)
                    media.cueRef = ref
                    media.close.isHidden = true; media.title.isHidden = true; media.kind.isHidden = true
                    media.displayCircuit(bytes, title: block.source, drawingStyle:drawingStyle)
                    item.media = media
                    addSubview(media)
                } else if let image = NSImage(data: bytes), image.size.width > 0, image.size.height > 0 {
                    item.image = image
                    portraitImage = image.size.height > image.size.width && slides[current].blocks.filter { $0.kind == "image" }.count == 1
                    if type.hasPrefix("image/svg+xml") {
                        let media = ConversationMediaView(frame: NSRect(origin: .zero, size: image.size))
                        item.media = media; item.vectorPending = true
                        media.didRenderVector = { [weak self] image in
                            guard let self, self.generation == token, self.items.indices.contains(index) else { return }
                            self.items[index].image = image
                            self.items[index].vectorPending = false
                            self.needsDisplay = true
                        }
                        media.display(image, title: block.source, kind: "SVG", svg: bytes.base64EncodedString())
                    }
                }
            }
            if item.image == nil && item.media == nil {
                item.text = attributed(block.kind == "image" ? Block(kind: "paragraph", source: "Image: \(block.source)") : block)
            }
            items.append(item)
        }
        reflow()
        previous.isEnabled = current > 0
        next.isEnabled = current + 1 < slides.count
        position.stringValue = "\(current + 1) / \(slides.count)"
        setAccessibilityValue(snapshotForCurrentSlide())
        needsLayout = true; needsDisplay = true
    }

    private func snapshotForCurrentSlide() -> String {
        guard slides.indices.contains(current) else { return "" }
        return "Slide \(current + 1) of \(slides.count). " + slides[current].blocks.map { plainText($0) }.joined(separator: ". ")
    }
    private var preferredSize: NSSize {
        if portraitImage { return NSSize(width:540, height:960) }
        let ratio = max(1, bounds.width) / max(1, bounds.height - 44)
        let width = min(960, max(540, (ratio * 540).rounded()))
        return NSSize(width:width, height:min(960, max(540, (width / ratio).rounded())))
    }
    private func reflow() {
        pageSize = preferredSize
        var y: CGFloat = 64
        let available = pageSize.height - (items.count == 1 ? 96 : 204)
        for index in items.indices {
            let block = slides[current].blocks[index]
            var rect = NSRect(x:64, y:y, width:contentWidth, height:available)
            if let image = items[index].image {
                let scale = min(contentWidth / image.size.width, available / image.size.height)
                rect.size = NSSize(width:image.size.width * scale, height:image.size.height * scale)
                rect.origin.x = (pageSize.width - rect.width) / 2
            } else if let text = items[index].text {
                let inset: CGFloat = block.kind == "code" || block.kind == "blockquote" ? 24 : 0
                let size = text.boundingRect(with:NSSize(width:contentWidth - inset, height:.greatestFiniteMagnitude), options:[.usesLineFragmentOrigin,.usesFontLeading])
                rect.size.height = ceil(size.height) + inset
            }
            items[index].rect = rect
            y += rect.height + (block.kind == "listitem" ? 10 : block.kind == "heading" ? 24 : 20)
        }
        let height = max(1, (items.last?.rect.maxY ?? 64) - 64)
        contentScale = min(1, (pageSize.height - 96) / height)
        contentOrigin = NSPoint(x:(pageSize.width - contentWidth * contentScale) / 2, y:(pageSize.height - height * contentScale) / 2)
    }
    private var canvas: NSRect {
        let scale = max(0, min(bounds.width / pageSize.width, (bounds.height - 44) / pageSize.height))
        return NSRect(x: (bounds.width - pageSize.width * scale) / 2, y: max(0, (bounds.height - 44 - pageSize.height * scale) / 2), width: pageSize.width * scale, height: pageSize.height * scale)
    }
    private func contentRect(_ rect: NSRect) -> NSRect {
        NSRect(x: contentOrigin.x + (rect.minX - 64) * contentScale, y: contentOrigin.y + (rect.minY - 64) * contentScale, width: rect.width * contentScale, height: rect.height * contentScale)
    }
    override func layout() {
        super.layout()
        if !items.isEmpty, preferredSize != pageSize { reflow() }
        previous.frame = NSRect(x: max(8, bounds.midX - 150), y: bounds.height - 36, width: 90, height: 28)
        position.frame = NSRect(x: bounds.midX - 45, y: bounds.height - 31, width: 90, height: 20)
        next.frame = NSRect(x: bounds.midX + 60, y: bounds.height - 36, width: 90, height: 28)
        let stage = canvas, scale = stage.width / pageSize.width
        for item in items where item.image == nil {
            guard let media = item.media else { continue }
            let rect = contentRect(item.rect)
            media.frame = NSRect(x: stage.minX + rect.minX * scale, y: stage.minY + rect.minY * scale, width: rect.width * scale, height: rect.height * scale)
            media.layoutSubtreeIfNeeded()
        }
    }
    override func draw(_ dirtyRect: NSRect) {
        NSColor.controlBackgroundColor.setFill(); bounds.fill()
        let stage = canvas
        guard stage.width > 0 else { return }
        NSGraphicsContext.saveGraphicsState()
        let transform = AffineTransform(translationByX: stage.minX, byY: stage.minY)
        (transform as NSAffineTransform).concat()
        let scaling = NSAffineTransform(); scaling.scale(by: stage.width / pageSize.width); scaling.concat()
        drawSlide()
        NSGraphicsContext.restoreGraphicsState()
    }
    private func drawSlide(_ circuits: [String: NSImage] = [:]) {
        (DrawingStyle.color(drawingStyle?.paper) ?? NSColor(srgbRed: 250 / 255, green: 249 / 255, blue: 245 / 255, alpha: 1)).setFill(); NSRect(origin:.zero, size:pageSize).fill()
        if slides.indices.contains(current), slides[current].blocks.first?.kind == "heading" {
            accent.setFill(); NSBezierPath(roundedRect: NSRect(x: contentOrigin.x, y: contentOrigin.y - 22, width: 42, height: 4), xRadius: 2, yRadius: 2).fill()
        }
        NSGraphicsContext.saveGraphicsState()
        let transform = NSAffineTransform()
        transform.translateX(by: contentOrigin.x, yBy: contentOrigin.y); transform.scale(by: contentScale); transform.translateX(by: -64, yBy: -64); transform.concat()
        for (index, item) in items.enumerated() {
            let block = slides[current].blocks[index]
            let isHighlighted = item.ref == (highlightBox?["ref"] as? String ?? highlighted)
            let isPointed = item.ref == (pointBox?["ref"] as? String ?? pointed)
            if isHighlighted && highlightBox == nil {
                NSColor(srgbRed: 238 / 255, green: 236 / 255, blue: 1, alpha: 1).setFill()
                let shape = NSBezierPath(roundedRect: item.rect.insetBy(dx: -8, dy: -5), xRadius: 8, yRadius: 8)
                shape.fill(); NSColor(srgbRed: 155 / 255, green: 148 / 255, blue: 235 / 255, alpha: 1).setStroke(); shape.lineWidth = 2; shape.stroke()
            } else if block.kind == "code" || block.kind == "blockquote" {
                (DrawingStyle.color(drawingStyle?.fill) ?? NSColor(srgbRed: 0.95, green: 0.96, blue: 0.98, alpha: 1)).setFill()
                NSBezierPath(roundedRect: item.rect, xRadius: 8, yRadius: 8).fill()
            }
            if let image = item.image ?? circuits[item.ref] {
                NSGraphicsContext.saveGraphicsState()
                NSBezierPath(roundedRect: item.rect, xRadius: 10, yRadius: 10).addClip()
                image.draw(in: item.rect, from: .zero, operation: .sourceOver, fraction: 1, respectFlipped: true, hints: [.interpolation: NSImageInterpolation.high])
                NSGraphicsContext.restoreGraphicsState()
            } else if let text = item.text {
                let rect = block.kind == "code" || block.kind == "blockquote" ? item.rect.insetBy(dx: 12, dy: 12) : item.rect
                text.draw(with: rect, options: [.usesLineFragmentOrigin, .usesFontLeading])
                if block.kind == "blockquote" { accent.withAlphaComponent(0.45).setFill(); NSRect(x: item.rect.minX, y: item.rect.minY, width: 4, height: item.rect.height).fill() }
            }
            let highlight = isHighlighted && highlightBox != nil ? ConversationMediaView.Marks.rect(highlightBox, in: item.rect) : nil
            let point = isPointed ? ConversationMediaView.Marks.rect(pointBox, in: item.rect) : nil
            ConversationMediaView.Marks.draw(highlight: highlight, point: point.map {
                NSPoint(x: $0.minX - (pointBox == nil ? 18 : 8), y: pointBox == nil ? $0.minY + 16 : $0.midY)
            })
        }
        NSGraphicsContext.restoreGraphicsState()
    }

    @objc private func goBack() { navigate(current - 1) }
    @objc private func goNext() { navigate(current + 1) }
    private func navigate(_ index: Int) {
        guard slides.indices.contains(index), index != current else { return }
        current = index; highlighted = nil; pointed = nil
        renderSlide(); onSlide?(current + 1)
        NSAccessibility.post(element: self, notification: .valueChanged)
    }
    override func mouseDown(with event: NSEvent) { window?.makeFirstResponder(self) }
    override func keyDown(with event: NSEvent) {
        switch event.keyCode {
        case 123, 126, 116: goBack()
        case 124, 125, 121: goNext()
        case 49: event.modifierFlags.contains(.shift) ? goBack() : goNext()
        case 115: navigate(0)
        case 119: navigate(slides.count - 1)
        default: super.keyDown(with: event)
        }
    }
    override func accessibilityPerformIncrement() -> Bool { guard current + 1 < slideCount else { return false }; goNext(); return true }
    override func accessibilityPerformDecrement() -> Bool { guard current > 0 else { return false }; goBack(); return true }

    func png() async throws -> Data {
        guard !slides.isEmpty else { throw StorageError(description: "No slide deck is loaded.") }
        let token = generation
        layoutSubtreeIfNeeded()
        for _ in 0..<100 {
            let loading = items.contains { $0.vectorPending || ($0.image == nil && $0.media?.subviews.compactMap { $0 as? WKWebView }.first?.isLoading == true) }
            if !loading { break }
            try await Task.sleep(nanoseconds: 50_000_000)
            guard generation == token else { throw StorageError(description: "Slide changed during snapshot.") }
        }
        guard !items.contains(where: \.vectorPending) else { throw StorageError(description: "SVG is still rendering.") }
        var circuits: [String: NSImage] = [:]
        for item in items where item.image == nil {
            guard let media = item.media, let web = media.subviews.compactMap({ $0 as? WKWebView }).first else { continue }
            guard !web.isLoading else { throw StorageError(description: "Circuit is still rendering.") }
            let image: NSImage = try await withCheckedThrowingContinuation { continuation in
                let configuration = WKSnapshotConfiguration(); configuration.snapshotWidth = NSNumber(value: Double(item.rect.width * 2))
                web.takeSnapshot(with: configuration) { image, error in
                    if let image { continuation.resume(returning: image) }
                    else { continuation.resume(throwing: error ?? StorageError(description: "Could not capture circuit.")) }
                }
            }
            circuits[item.ref] = image
        }
        guard generation == token else { throw StorageError(description: "Slide changed during snapshot.") }
        guard let bitmap = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(pageSize.width * 2), pixelsHigh: Int(pageSize.height * 2), bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0),
              let context = NSGraphicsContext(bitmapImageRep: bitmap) else { throw StorageError(description: "Could not create slide snapshot.") }
        NSGraphicsContext.saveGraphicsState()
        context.cgContext.translateBy(x: 0, y: pageSize.height * 2)
        context.cgContext.scaleBy(x: 2, y: -2)
        NSGraphicsContext.current = NSGraphicsContext(cgContext: context.cgContext, flipped: true)
        drawSlide(circuits)
        NSGraphicsContext.restoreGraphicsState()
        guard let data = bitmap.representation(using: .png, properties: [:]) else { throw StorageError(description: "Could not encode slide snapshot.") }
        return data
    }
}

/// The canvas keeps a diagram at reading size; Fit gives an overview of the whole drawing.
final class ConversationMediaView: NSView, WKNavigationDelegate {
    final class Marks: NSView {
        var highlight: NSRect?
        var point: NSPoint?
        override var isFlipped: Bool { true }
        override func hitTest(_ point: NSPoint) -> NSView? { nil }
        override func draw(_ dirtyRect: NSRect) { Self.draw(highlight: highlight, point: point) }
        static func rect(_ box: [String: Any]?, in image: NSRect) -> NSRect? {
            guard let box else { return image }
            guard let x = box["x"] as? Double, let y = box["y"] as? Double,
                  let w = box["w"] as? Double, let h = box["h"] as? Double,
                  x.isFinite, y.isFinite, w.isFinite, h.isFinite, w > 0, h > 0 else { return nil }
            return NSRect(x: image.minX + x * image.width, y: image.minY + y * image.height, width: w * image.width, height: h * image.height)
        }
        static func draw(highlight: NSRect?, point: NSPoint?) {
            if let highlight {
                let shape = NSBezierPath(roundedRect: highlight.insetBy(dx: -4, dy: -4), xRadius: 6, yRadius: 6)
                NSColor(srgbRed: 155 / 255, green: 148 / 255, blue: 235 / 255, alpha: 0.10).setFill(); shape.fill()
                NSColor(srgbRed: 155 / 255, green: 148 / 255, blue: 235 / 255, alpha: 1).setStroke(); shape.lineWidth = 2; shape.stroke()
            }
            if let point {
                let accent = NSColor(srgbRed: 79 / 255, green: 70 / 255, blue: 206 / 255, alpha: 1)
                let dot = NSRect(x: point.x - 6, y: point.y - 6, width: 12, height: 12)
                accent.withAlphaComponent(0.12).setFill(); NSBezierPath(ovalIn: dot.insetBy(dx: -5, dy: -5)).fill()
                accent.setFill(); NSBezierPath(ovalIn: dot).fill()
            }
        }
    }
    let title = NSTextField(labelWithString: "")
    let kind = NSTextField(labelWithString: "")
    let zoom = NSButton(), close = NSButton()
    let viewport = NSScrollView()
    let picture = NSImageView()
    private final class Paper: NSView { override var isFlipped: Bool { true } }
    private let paper = Paper()
    private let marks = Marks()
    var cueRef = "s1-e1"
    private var highlighted: String?
    private var pointed: String?
    private var highlightBox: [String: Any]?
    private var pointBox: [String: Any]?
    private var vector: WKWebView?
    var loadOnDisplay: (() -> Void)?
    var didRenderVector: ((NSImage) -> Void)?
    private var drawing: WKNavigation?
    private var fit = false
    private var circuit: WKWebView?
    private var circuitActive: Bool?
    private(set) var deck: ConversationSlideView?
    func displaySlides(_ view: ConversationSlideView, title: String) {
        clear()
        self.title.stringValue = title; kind.stringValue = "SLIDES"
        deck = view; addSubview(view); viewport.isHidden = true
        isHidden = false; needsLayout = true
    }
    var drawingSize: NSSize? { deck != nil ? NSSize(width: 1080, height: 608) : circuit == nil ? picture.image?.size : NSSize(width: 640, height: 340) }

    func cue(_ cue: [String: Any]) {
        if let deck { deck.cue(cue); return }
        layoutSubtreeIfNeeded()
        let previousHighlight = marks.highlight, previousPoint = marks.point
        if cue["clear"] as? Bool == true { highlighted = nil; pointed = nil; highlightBox = nil; pointBox = nil }
        if cue["highlight"] != nil || cue["highlightBox"] != nil { highlighted = cue["highlight"] as? String; highlightBox = cue["highlightBox"] as? [String: Any] }
        if cue["point"] != nil || cue["pointBox"] != nil { pointed = cue["point"] as? String; pointBox = cue["pointBox"] as? [String: Any] }
        updateMarks(); updateCircuitMarks()
        guard circuit == nil, picture.image != nil else { return }
        var target = marks.highlight != previousHighlight ? marks.highlight : nil
        if let point = marks.point, point != previousPoint {
            target = NSRect(x: point.x - 11, y: point.y - 11, width: 22, height: 22)
        }
        guard let target else { return }
        let rect = marks.convert(target, to: paper).insetBy(dx: -16, dy: -16)
        let visible = viewport.documentVisibleRect
        guard visible.width > 0, visible.height > 0, !visible.contains(rect) else { return }
        // Keep the user's zoom and pan only far enough to reveal the new cue.
        let width = min(rect.width, visible.width), height = min(rect.height, visible.height)
        paper.scrollToVisible(NSRect(x: rect.midX - width / 2, y: rect.midY - height / 2, width: width, height: height))
    }
    private func updateMarks() {
        marks.frame = (circuit?.frame ?? picture.frame).insetBy(dx: -28, dy: -12)
        let image = marks.bounds.insetBy(dx: 28, dy: 12)
        marks.highlight = (!title.isHidden || highlightBox != nil) && cueRef == (highlightBox?["ref"] as? String ?? highlighted) ? Marks.rect(highlightBox, in: image) : nil
        let point = (!title.isHidden || pointBox != nil) && cueRef == (pointBox?["ref"] as? String ?? pointed) ? Marks.rect(pointBox, in: image) : nil
        marks.point = point.map { NSPoint(x: $0.minX - 8, y: $0.midY) }
        marks.needsDisplay = true
    }
    private func updateCircuitMarks() {
        guard let circuit else { return }
        let highlight = highlightBox?["ref"] as? String == cueRef ? highlightBox?["component"] as? Int : nil
        let point = pointBox?["ref"] as? String == cueRef ? pointBox?["component"] as? Int : nil
        circuit.evaluateJavaScript("window.circuitPreview?.mark({highlight:\(highlight.map(String.init) ?? "null"),point:\(point.map(String.init) ?? "null")})")
    }

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true; layer?.cornerRadius = 12; layer?.masksToBounds = true; layer?.borderWidth = 1
        kind.font = .systemFont(ofSize: 10, weight: .bold); kind.textColor = .secondaryLabelColor
        title.font = .systemFont(ofSize: 15, weight: .semibold); title.lineBreakMode = .byTruncatingTail
        zoom.bezelStyle = .accessoryBarAction; zoom.controlSize = .small; zoom.target = self; zoom.action = #selector(toggleFit)
        close.bezelStyle = .accessoryBarAction; close.isBordered = false
        close.image = NSImage(systemSymbolName: "xmark.circle.fill", accessibilityDescription: "Hide media")
        close.contentTintColor = .secondaryLabelColor; close.toolTip = "Hide media"
        viewport.contentView = FlippedClip(); viewport.backgroundColor = .white
        viewport.hasVerticalScroller = true; viewport.hasHorizontalScroller = true; viewport.autohidesScrollers = true
        viewport.scrollerStyle = .overlay; viewport.documentView = paper
        picture.imageScaling = .scaleAxesIndependently; paper.addSubview(picture)
        for view in [kind, title, zoom, close, viewport] { addSubview(view) }
        isHidden = true
        NotificationCenter.default.addObserver(self, selector: #selector(updateCircuitVisibility), name: NSWindow.didChangeOcclusionStateNotification, object: nil)
    }
    required init?(coder: NSCoder) { fatalError() }
    override func updateLayer() {
        if #available(macOS 26, *), window is NSPanel { ConversationCaption.style(self) }
        else {
            layer?.backgroundColor = NSColor.controlBackgroundColor.cgColor
            layer?.borderColor = NSColor.separatorColor.cgColor
        }
    }
    override var wantsUpdateLayer: Bool { true }
    override func layout() {
        super.layout()
        let w = bounds.width, h = bounds.height
        close.frame = NSRect(x: w - 40, y: h - 42, width: 28, height: 28)
        zoom.sizeToFit(); zoom.setFrameOrigin(NSPoint(x: close.frame.minX - zoom.frame.width - 6, y: h - 28 - zoom.frame.height / 2))
        let width = max(0, zoom.frame.minX - 30)
        kind.frame = NSRect(x: 16, y: h - 23, width: width, height: 14)
        title.frame = NSRect(x: 16, y: h - 45, width: width, height: 21)
        let inset: CGFloat = window is NSPanel ? 8 : 1
        viewport.frame = NSRect(x: inset, y: inset, width: max(0, w - 2 * inset), height: max(0, h - 56 - inset))
        if window is NSPanel { viewport.wantsLayer = true; viewport.layer?.cornerRadius = 16; viewport.layer?.masksToBounds = true }
        if let deck { deck.frame = viewport.frame; zoom.isHidden = true; return }
        if let circuit {
            circuit.frame = close.isHidden && title.isHidden && kind.isHidden ? bounds : viewport.frame
            zoom.isHidden = true; updateMarks(); updateCircuitVisibility(); return
        }
        guard let size = picture.image?.size, size.width > 0, size.height > 0 else { return }
        let area = viewport.contentSize
        let fitScale = max(0, min(1, (area.width - 32) / size.width, (area.height - 32) / size.height))
        // A small width adjustment is easier to read than a clipped final label.
        zoom.isHidden = fitScale >= 0.90
        let scale = fit || zoom.isHidden ? fitScale : 1
        let image = NSSize(width: size.width * scale, height: size.height * scale)
        paper.setFrameSize(NSSize(width: max(image.width + 32, area.width), height: max(image.height + 32, area.height)))
        picture.frame = NSRect(x: (paper.frame.width - image.width) / 2, y: (paper.frame.height - image.height) / 2, width: image.width, height: image.height)
        updateMarks()
    }
    func clear() {
        highlighted = nil; pointed = nil; highlightBox = nil; pointBox = nil
        marks.removeFromSuperview(); marks.highlight = nil; marks.point = nil
        deck?.removeFromSuperview(); deck = nil
        circuit?.evaluateJavaScript("window.circuitPreview?.dispose()"); circuit?.stopLoading(); circuit?.removeFromSuperview(); circuit = nil; circuitActive = nil
        viewport.isHidden = false
        vector?.stopLoading(); vector = nil; drawing = nil; picture.image = nil
    }
    override func viewDidMoveToWindow() { super.viewDidMoveToWindow(); updateCircuitVisibility() }
    override func viewDidHide() { super.viewDidHide(); updateCircuitVisibility() }
    override func viewDidUnhide() { super.viewDidUnhide(); updateCircuitVisibility() }
    @objc func updateCircuitVisibility() {
        guard let circuit else { return }
        let active = window?.isVisible == true && window?.occlusionState.contains(.visible) == true && !isHiddenOrHasHiddenAncestor && !visibleRect.isEmpty
        guard circuitActive != active else { return }; circuitActive = active
        circuit.evaluateJavaScript("window.circuitPreview?.setActive(\(active))")
    }
    func displayCircuit(_ bytes: Data, title: String, drawingStyle: DrawingStyle? = nil) {
        clear()
        self.title.stringValue = title; self.title.toolTip = title; kind.stringValue = "FALSTAD  /  CIRCUIT"
        guard let url = DesktopApplication.resources.url(forResource: "circuits", withExtension: "js"),
              let script = try? String(contentsOf: url, encoding: .utf8) else {
            self.title.stringValue = "Circuit renderer unavailable"; isHidden = false; return
        }
        let web = WKWebView(); circuit = web; web.navigationDelegate = self
        web.setValue(false, forKey: "drawsBackground"); addSubview(web); viewport.isHidden = true
        addSubview(marks)
        let safeScript = script.replacingOccurrences(of: "</script", with: "<\\/script", options: .caseInsensitive)
        let styleJSON = drawingStyle.flatMap { try? JSONSerialization.data(withJSONObject:$0.payload) }.map { String(decoding:$0, as:UTF8.self) } ?? "null"
        web.loadHTMLString("""
            <meta name="viewport" content="width=device-width,initial-scale=1">
            <meta http-equiv="Content-Security-Policy" content="default-src 'none'; script-src 'unsafe-inline'; style-src 'unsafe-inline'; img-src data:; base-uri 'none'; form-action 'none'">
            <style>html,body{margin:0;background:transparent}#circuit{padding:8px}</style><div id="circuit"></div>
            <script>window.circuitSource='\(bytes.base64EncodedString())';window.circuitDrawingStyle=\(styleJSON);</script><script>\(safeScript)</script>
            """, baseURL: nil)
        isHidden = false; needsLayout = true
    }
    @objc func toggleFit() { fit.toggle(); updateZoom() }
    private func updateZoom() {
        zoom.title = fit ? "Actual Size" : "Fit"; zoom.toolTip = fit ? "View at actual size" : "Fit entire image"
        needsLayout = true; layoutSubtreeIfNeeded()
        viewport.contentView.scroll(to: .init(x: 0, y: 0)); viewport.reflectScrolledClipView(viewport.contentView)
    }
    func display(_ image: NSImage, title: String, kind: String, svg: String?) {
        clear()
        picture.image = image; picture.setAccessibilityLabel(title)
        paper.addSubview(marks)
        // AppKit omits SVG arrow markers. WebKit draws them (and text) at any scale.
        if let svg {
            let web = vector ?? WKWebView(); vector = web
            web.frame = NSRect(origin: .zero, size: image.size); web.navigationDelegate = self
            drawing = web.loadHTMLString("""
                <meta http-equiv="Content-Security-Policy" content="default-src 'none'; img-src data:; style-src 'unsafe-inline'">
                <style>*{margin:0}html,body,img{width:100%;height:100%;overflow:hidden;display:block}</style>
                <img draggable="false" src="data:image/svg+xml;base64,\(svg)">
                """, baseURL: nil)
        } else { vector?.stopLoading(); vector = nil; drawing = nil }
        self.title.stringValue = title; self.title.toolTip = title
        self.kind.stringValue = kind == "Image" ? "IMAGE" : kind.uppercased() + "  /  DIAGRAM"
        isHidden = false; fit = kind == "Image" || kind == "Mermaid"; updateZoom()
    }
    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        if webView === circuit { circuitActive = nil; updateCircuitVisibility(); updateCircuitMarks(); return }
        guard webView === vector, navigation === drawing else { return }
        // Keep a native vector image: a background chat must not depend on a live web surface.
        let config = WKPDFConfiguration(); config.rect = webView.bounds
        webView.createPDF(configuration: config) { [weak self] result in
            guard let self, webView === self.vector, navigation === self.drawing else { return }
            if case .success(let pdf) = result, let image = NSImage(data: pdf) { self.picture.image = image; self.didRenderVector?(image) }
            self.vector = nil; self.drawing = nil
        }
    }
}

@available(macOS 26, *)
final class VoiceConversation: NSObject, NSWindowDelegate, NSToolbarDelegate, NSTextFieldDelegate {
    enum Phase: String { case idle, starting, listening, recording, decoding, thinking, speaking }
    private(set) var window = ConversationWindow(contentRect: NSRect(x: 0, y: 0, width: 960, height: 740), styleMask: [.titled, .closable, .resizable, .miniaturizable, .fullSizeContentView], backing: .buffered, defer: false)
    private var titleField = NSTextField(labelWithString: "New Conversation")
    private(set) var media = ConversationMediaView()
    private struct Visual: Codable, Equatable { let id: UUID; let afterMessage: Int; let title: String; let kind: String; var cardHeight: CGFloat? = nil; var targets: Data? = nil; var drawingStyle: DrawingStyle? = nil }
    // Keep at most one write and one set of invalidations per subscriber.
    private final class PhoneWatch {
        let chat, session: UUID?
        let reply: Reply
        var pending: [String: Any] = [:]
        var writing = false
        var scheduled = false
        init(_ request: PhoneRequest, _ reply: Reply) {
            chat = request.chat; session = request.session; self.reply = reply
        }
        func changed(_ key: String) {
            pending[key] = true
            guard !writing, !scheduled else { return }
            scheduled = true
            DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(20)) { [weak self] in
                self?.scheduled = false
                self?.flush()
            }
        }
        func flush(keepalive: Bool = false) {
            guard !writing, keepalive || !pending.isEmpty else { return }
            writing = true
            reply.event(pending) { [weak self] error in
                DispatchQueue.main.async {
                    guard let self else { return }
                    if error != 0 { self.close(); return }
                    self.writing = false
                    self.flush()
                }
            }
            pending.removeAll()
        }
        func close() {
            reply.channel.close(flags: .stop)
            phoneWatches.removeAll { $0 === self }
        }
    }
    private static var phoneWatches: [PhoneWatch] = []
    private static var heartbeat: Timer?
    private static func watch(_ request: PhoneRequest, _ reply: Reply) {
        guard phoneWatches.count < 32 else {
            reply.event(["status":"error","error":"Too many connected clients."], final:true); return
        }
        let watch = PhoneWatch(request, reply)
        phoneWatches.append(watch)
        watch.pending = ["status":"ok","ready":true,"state":true,"list":true]
        watch.flush()
        if heartbeat == nil {
            heartbeat = Timer.scheduledTimer(withTimeInterval:15, repeats:true) { timer in
                for watch in phoneWatches {
                    if !watch.reply.isConnected { watch.close() }
                    else { watch.flush(keepalive:true) }
                }
                if phoneWatches.isEmpty { timer.invalidate(); heartbeat = nil }
            }
        }
    }
    static func phoneAudioChanged(_ session: UUID?) {
        guard let session else { return }
        for watch in phoneWatches where watch.session == session { watch.changed("audio") }
    }
    private func phoneChanged() {
        guard sessions != nil else { return }
        for watch in Self.phoneWatches where watch.chat == nil || watch.chat == selected { watch.changed("state") }
    }
    private var phoneRevision = Int.random(in: 0..<Int(Int32.max)) { didSet { phoneChanged() } }
    private static let models = [(id: "gpt-6.2-sol", name: "GPT-6.2 Sol"), (id: "poe/Gemini-4-Neon", name: "Gemini 4 Neon")]
    private var model = "poe/Gemini-4-Neon"
    private var modelName: String { Self.models.first { $0.id == model }?.name ?? model }
    private var visuals: [Visual] = [] { didSet { phoneRevision += 1 } }
    private var pendingVisuals: [ConversationMediaView] = []
    private var visibilityQueued = false
    private var compactFrame: NSRect?
    lazy var caption = ConversationCaption()
    final class History: NSTableView, NSTableViewDataSource, NSTableViewDelegate {
        weak var chat: VoiceConversation?
        func numberOfRows(in tableView: NSTableView) -> Int { chat?.numberOfRows(in: tableView) ?? 0 }
        func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
            chat?.tableView(tableView, viewFor: tableColumn, row: row)
        }
        func tableViewSelectionDidChange(_ notification: Notification) { chat?.tableViewSelectionDidChange(notification) }
    }
    private(set) var historyList = History()
    private var split = NSSplitViewController()
    private let content = NSSplitViewItem(viewController: NSViewController())
    private var emptyHistory = NSTextField(wrappingLabelWithString: "Your conversations appear here.")
    private struct Chat: Codable, Equatable {
        let id: UUID
        var title: String
        let workspace: String
        let updated: Date
        var generatedTitle: Bool?
        var archived: Bool?
    }
    private final class Library: Codable {
        var speechVoice: String? { didSet { dirty = true } }
        var speechVoices: [String: String]? { didSet { dirty = true } }
        var endedPhoneSessions: Set<UUID>? { didSet { dirty = true } }
        var selected = UUID() { didSet { dirty = true } }
        var draftDirectory: URL?
        var draftSelections: [Selection]?
        var draftCapture: Capture?
        var draftText: String?
        var chats: [Chat] = [] {
            didSet {
                dirty = true
                for watch in phoneWatches {
                    watch.changed("list")
                    if let id = watch.chat, !chats.contains(where: { $0.id == id && $0.archived != true }) { watch.changed("state") }
                }
            }
        }
        var dirty = true
        enum CodingKeys: String, CodingKey { case selected, draftDirectory, draftSelections, draftCapture, draftText, chats, speechVoice, speechVoices, endedPhoneSessions }
    }
    private var library = Library()
    private var chatID: UUID?
    private var selected: UUID {
        get { chatID ?? library.selected }
        set { chatID = newValue; if sessions == nil || sessions?.current === self { library.selected = newValue } }
    }
    private weak var sessions: Sessions?
    private var foreground: Bool { sessions == nil || sessions?.current === self }
    final class Sessions: NSObject {
        private(set) var current: VoiceConversation
        fileprivate var chats: [UUID: VoiceConversation] = [:]
        private var recent: [UUID] = []
        init(_ chat: VoiceConversation) {
            current = chat
            super.init()
            chat.chatID = chat.selected; chat.sessions = self; chats[chat.selected] = chat
            recent = [chat.selected]
        }
        var active: [VoiceConversation] { chats.values.filter { $0.sessionLock != nil }.sorted { $0.selected.uuidString < $1.selected.uuidString } }
        func close() -> Bool {
            for chat in chats.values { chat.stop("Voice off") }
            return chats.values.allSatisfy { $0.save() }
        }
        func prepareForRollout() -> Bool {
            guard chats.values.allSatisfy({ chat in
                chat.phase == .idle && chat.sessionLock == nil && chat.recording == nil && chat.transcriptionID == nil
                    && chat.recordedClips.isEmpty && chat.queuedMessages.isEmpty && chat.approvals.isEmpty
                    && chat.delegateResults.isEmpty && !chat.activities.contains(where: { $0.state == "Running" })
                    && chat.t3Watcher == nil && chat.pauseID == nil
            }) else { return false }
            return chats.values.allSatisfy { $0.save() }
        }
        func phone(_ request: PhoneRequest) throws -> [String:Any] {
            if request.action == "start", let session = request.session,
               current.library.endedPhoneSessions?.contains(session) == true { return ["ended":true] }
            let source = request.session.flatMap { id in chats.values.first { $0.audio?.phoneSession == id } }
            if request.action == "stop" { return try (source ?? current).phone(request) }
            if request.action == "exchange" {
                guard let source else { return ["ended":true] }
                return try source.phone(request)
            }
            let fresh = request.action == "new"
            let id = fresh ? request.message ?? UUID() : request.chat ?? current.selected
            let creating = fresh && !current.library.chats.contains(where: { $0.id == id })
            let target: VoiceConversation
            if let existing = chats[id] { target = existing }
            else {
                guard fresh || current.library.chats.contains(where: { $0.id == id && $0.archived != true }) else { throw StorageError(description:"Chat not found.") }
                target = VoiceConversation(cli:current.cli, saveURL:current.saveURL, chat:id)
                if creating {
                    let legacy = target.chatURL(id), notebook = legacy.deletingPathExtension().appendingPathExtension("jsonl")
                    if FileManager.default.fileExists(atPath: legacy.path) || FileManager.default.fileExists(atPath: notebook.path) {
                        let loaded = try target.readChat(id); target.checkpoint = loaded; target.apply(loaded.saved)
                    } else {
                        target.restoreError = nil; target.clearTurns(); target.input.stringValue = ""
                        target.directory = nil; target.selections = []; target.pendingCapture = nil; target.refreshScope()
                    }
                }
                guard target.restoreError == nil else { throw StorageError(description:target.restoreError!) }
                target.library = current.library; target.sessions = self; chats[id] = target
                if creating {
                    target.library.chats.insert(Chat(id:id,title:"New chat",workspace:target.modelName,updated:Date()), at:0)
                    guard target.save() else {
                        target.library.chats.removeAll { $0.id == id }; chats.removeValue(forKey:id)
                        throw StorageError(description:target.status.stringValue)
                    }
                }
            }
            if fresh || request.action == "open" {
                if let source, source !== target, let audio = source.audio {
                    guard target.pauseID == nil, target.terminal == nil else { return ["pending":true] }
                    guard target.beginSession() else { throw StorageError(description:target.status.stringValue) }
                    do { try audio.resetInput(cli:source.cli) }
                    catch { if target.phase == .idle { target.sessionLock = nil }; throw error }
                    if source.recording != nil { source.endRecording("conversation switch") }
                    source.audio = nil; source.heldReply = false; source.reading = false; source.playbackPaused = false; source.speech.removeAll()
                    if let (label, _) = source.lit { source.highlight(label,nil) }
                    audio.stopPlayback()
                    if target.recording != nil { target.endRecording("microphone handoff") }
                    let phase = target.phase
                    target.interruptPlayback(); target.heldReply = false
                    target.audio?.stop(); target.playbackPaused = false
                    target.phoneOrientation = source.phoneOrientation
                    target.connect(audio)
                    if phase == .decoding { target.state(.decoding,"Transcribing…") }
                    else if phase == .thinking || (phase == .speaking && !target.turnDone) { target.state(.thinking,"Thinking…") }
                    if source.phase == .listening || (source.phase == .speaking && source.turnDone) { source.state(.idle,"Voice off") }
                    retire(source)
                }
                if let session = request.session, target.audio?.phoneSession == session,
                   let orientation = request.orientation, orientation == "portrait" || orientation == "landscape" {
                    target.phoneOrientation = orientation
                }
                return ["chat":id.uuidString]
            }
            return try target.phone(request)
        }
        @discardableResult func select(_ id: UUID?, folder: URL? = nil, capture: Capture? = nil) throws -> VoiceConversation {
            let old = current, targetID = id ?? UUID()
            if targetID == old.selected { return old }
            let switchStart = ProcessInfo.processInfo.systemUptime
            guard old.pauseID == nil, old.terminal == nil else { throw StorageError(description: "Finish the active dictation or CLI conversation first.") }
            guard old.restoreError != nil || old.save() else { throw StorageError(description: old.status.stringValue) }
            let cached = chats[targetID]
            defer { ReviewAudio.log.notice("Chat switch: \((ProcessInfo.processInfo.systemUptime - switchStart) * 1000, privacy: .public) ms; cached=\(cached != nil, privacy: .public)") }
            let target = cached ?? VoiceConversation(cli: old.cli, saveURL: old.saveURL, chat: targetID)
            guard id == nil || target.restoreError == nil else { throw StorageError(description: target.restoreError!) }
            target.library = old.library; target.sessions = self; target.showControlToast = old.showControlToast
            if id == nil {
                target.restoreError = nil
                target.clearTurns(); target.input.stringValue = ""; target.directory = folder
                target.selections = []; target.pendingCapture = capture; target.refreshScope()
            }
            let movingAudio = old.audio?.phoneSession == nil ? old.audio : nil
            if movingAudio != nil, target.audio != nil { throw StorageError(description:"Voice is already active in this conversation.") }
            if movingAudio != nil, !target.beginSession() { throw StorageError(description: target.status.stringValue) }
            // A failed handoff must not leave an idle, retained chat blocking upgrades.
            defer { if current !== target && target.phase == .idle { target.sessionLock = nil } }
            if let audio = movingAudio {
                do { try audio.resetInput(cli: old.cli) }
                catch { old.voiceFailed(error.localizedDescription); throw error }
            }
            current = target; chats[targetID] = target; target.library.selected = targetID
            recent.removeAll { $0 == targetID }; recent.append(targetID)
            let evicted = recent.count > 8 ? recent.removeFirst() : nil
            if movingAudio != nil, old.recording != nil { old.endRecording("conversation switch") }
            let audio = movingAudio
            if audio != nil { old.audio = nil; old.heldReply = false; old.reading = false; old.playbackPaused = false; old.speech.removeAll() }
            if let (label, _) = old.lit { old.highlight(label, nil) }
            if let sheet = old.approvalSheet, sheet.window.sheetParent != nil {
                old.approvalSheet = nil; old.window.endSheet(sheet.window)
            }
            old.caption.orderOut(nil); old.caption.imagePanel.orderOut(nil); old.backgroundEscape = nil
            if let audio {
                audio.stopPlayback()
                let phase = target.phase
                target.connect(audio)
                if phase == .thinking || phase == .decoding { target.state(phase, phase == .thinking ? "Thinking…" : "Transcribing…") }
            }
            target.takeWindow(from: old)
            if target.audio == nil {
                target.releaseStandby()
                target.standby = old.standby; old.standby = nil
                if let mic = target.standby {
                    mic.failed = { [weak target, weak mic] _ in
                        if let target, let mic, target.standby === mic { target.releaseStandby() }
                    }
                }
            } else { old.releaseStandby() }
            if target.window.isVisible {
                if cached == nil { target.revealLatest() }
                target.scheduleVisibleMedia()
            }
            target.updateBackgroundEscape(); target.publishVoiceStatus()
            guard target.save() else { throw StorageError(description: target.status.stringValue) }
            if old.audio == nil, old.phase == .listening || (old.phase == .speaking && old.turnDone) { old.state(.idle, "Voice off") }
            retire(old)
            if let evicted, let chat = chats[evicted] { retire(chat) }
            if !target.approvals.isEmpty { target.presentApproval() }
            return target
        }
        fileprivate func retire(_ chat: VoiceConversation) {
            guard chat !== current, chat.phase == .idle, chat.recording == nil, chat.transcriptionID == nil,
                  chat.recordedClips.isEmpty, chat.queuedMessages.isEmpty, chat.approvals.isEmpty,
                  chat.delegateResults.isEmpty, !chat.activities.contains(where: { $0.state == "Running" }),
                  chat.t3Watcher == nil, chat.input.stringValue.isEmpty, chat.pendingCapture == nil, chat.selections.isEmpty else { return }
            chat.closeWorkspace()
            // Keep recent desktop transcripts laid out, but release idle agent processes.
            guard !recent.contains(chat.selected) else { return }
            if chat.closingWorkspaces.isEmpty {
                chats.removeValue(forKey: chat.selected); return
            }
            Task { @MainActor [weak self] in
                for closing in chat.closingWorkspaces.values { await closing.value }
                guard let self, chat !== self.current, chat.phase == .idle, chat.process == nil,
                      !self.recent.contains(chat.selected), self.chats[chat.selected] === chat else { return }
                self.chats.removeValue(forKey: chat.selected)
            }
        }
    }
    private static let pageSize = 30
    private var pageStart = 0
    private var pageChats: [Chat] = []
    private var historyScope = NSPopUpButton(frame: .zero, pullsDown: false)
    private var previousPage = NSButton(), nextPage = NSButton(), newChat = NSButton()
    private var terminal: Reply? { didSet { phoneChanged() } }

    var titleTask: Task<Void, Never>?
    private var refreshingHistory = false
    let status = ConversationStatus(labelWithString: "")
    let meter = ConversationMeter()
    let listenNext = NSButton()
    let muteMic = NSButton()
    let pauseReply = NSButton()
    let endVoice = NSButton()
    var showControlToast: ((String, String, String, NSButton) -> Void)?
    private var playbackPaused = false
    private var micMuted: Bool { audio?.inputMuted == true }
    private var sessionLock: FileHandle?
    private var phonePresentation = false
    private var phoneOrientation = "portrait"
    private var displayOrientation: String {
        if phonePresentation { return phoneOrientation }
        let screen = (caption.imagePanel.isVisible ? caption.imagePanel.screen : nil)
            ?? (window.isVisible ? window.screen : nil)
            ?? NSScreen.screens.first { $0.frame.contains(NSEvent.mouseLocation) } ?? NSScreen.main
        let size = screen?.frame.size ?? window.frame.size
        return size.height > size.width ? "portrait" : "landscape"
    }
    let welcome = NSStackView()
    let headline = NSTextField(labelWithString: "")
    let hint = NSTextField(wrappingLabelWithString: "")
    private(set) var settings = NSMenuToolbarItem(itemIdentifier: .init("conversation-settings"))
    let input = ConversationComposer()
    let send = NSButton()
    let stopReply = NSButton(title: "Stop", target: nil, action: nil)
    let queueMenu = NSPopUpButton(frame: .zero, pullsDown: true)
    let scroll = NSScrollView()
    let turns = FlippedStack()
    private let waiting = ConversationWaiting()
    private var firstRendered = 0
    private var insertion: Int?
    private lazy var earlier = NSButton(title: "Show earlier messages", target: self, action: #selector(showEarlier))
    var rows: [ConversationText] = []
    var tools: [String: NSButton] = [:]
    var details: [NSButton: String] = [:]
    private struct ToolActivity: Codable, Equatable {
        let id: String
        let afterMessage: Int
        let description: String
        let command: String?
        var output: String
        var state: String
        var provider: String?
        var request: String?
        var link: String?
    }
    private var activities: [ToolActivity] = [] { didSet { phoneRevision += 1 } }
    struct Capture: Codable, Equatable { let source: String; let text: String? }
    private struct PlaybackInterruption: Codable, Equatable {
        let spoken: String
        let unconfirmedUserTurn: String?
        let unfinishedReply: String?
    }
    private struct Message: Codable, Equatable {
        var text: String
        let speaker: String
        var capture: Capture?
        var interruptedAfter: PlaybackInterruption?
        var phoneID: UUID?
        var files: [ConversationFile]?
        var content: String {
            var playback = ""
            if let cutoff = interruptedAfter {
                if let previous = cutoff.unconfirmedUserTurn { playback += "Previous user turn:\n" + previous + "\n\n" }
                if let draft = cutoff.unfinishedReply { playback += "Unfinished reply draft:\n" + draft + "\n\n" }
                playback += "Interrupted assistant audio (played through):\n" + (cutoff.spoken.isEmpty ? "[no words played]" : cutoff.spoken) + "\n\nUser:\n"
            }
            guard let capture, let snapshot = capture.text else { return playback + text }
            let quote = (capture.source + "\n" + snapshot).components(separatedBy: .newlines).map { "> " + $0 }.joined(separator: "\n")
            return playback + quote + "\n\n" + text
        }
    }
    struct Selection: Codable, Equatable {
        let time: TimeInterval
        let source, text: String
    }
    private let attachmentStrip = NSScrollView(), attachmentRow = NSStackView()
    private(set) var contextChip = NSButton()
    private var selections: [Selection] = [] { didSet { refreshAttachments() } }
    private var pendingCapture: Capture? { didSet { refreshAttachments() } }
    private var t3Thread: String?
    private var t3LastUpdate: String?
    private var t3Watcher: Process?
    private var delegateResults: [[String: Any]] = []
    private var discardingReply = false
    private var t3Pending: (key: String, text: String)?
    private var t3Processing: String?
    @discardableResult func addSelection(chat: UUID?, time: TimeInterval, source: String, text: String) -> Int? {
        guard restoreError == nil, !text.isEmpty, time.isFinite else { return nil }
        if let chat, chat != selected || voiceStatus["selection_chat"] == nil { return nil }
        selections.append(Selection(time: time, source: source, text: text))
        save()
        return selections.count
    }
    private func refreshAttachments() {
        for chip in attachmentRow.arrangedSubviews { chip.removeFromSuperview() }
        attachmentStrip.isHidden = pendingCapture == nil && selections.isEmpty
        contextChip.isHidden = pendingCapture == nil
        if let capture = pendingCapture {
            contextChip = attachment(title: capture.text == nil ? "No readable text from " + capture.source : capture.source,
                                     source: capture.source, symbol: "text.viewfinder", index: -1)
        }
        for (index, selection) in selections.enumerated() {
            let excerpt = selection.text.prefix(100).split(whereSeparator: \.isWhitespace).joined(separator: " ")
            _ = attachment(title: "[\(index + 1)] " + excerpt, source: selection.source, symbol: "text.quote", index: index)
        }
    }
    private func attachment(title: String, source: String, symbol: String, index: Int) -> NSButton {
        let preview = NSButton(title: title, target: self, action: #selector(inspectAttachment(_:)))
        preview.tag = index; preview.toolTip = source; preview.isBordered = false
        preview.font = .systemFont(ofSize: 12, weight: .medium); preview.lineBreakMode = .byTruncatingTail
        preview.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)
        preview.imagePosition = .imageLeading; preview.widthAnchor.constraint(lessThanOrEqualToConstant: 180).isActive = true
        let close = NSButton(image: NSImage(systemSymbolName: "xmark", accessibilityDescription: nil)!, target: self, action: #selector(removeAttachment(_:)))
        close.tag = index; close.isBordered = false; close.contentTintColor = .secondaryLabelColor
        close.symbolConfiguration = .init(pointSize: 9, weight: .semibold)
        close.toolTip = "Remove attachment"; close.setAccessibilityLabel("Remove " + title)
        close.widthAnchor.constraint(equalToConstant: 22).isActive = true
        close.heightAnchor.constraint(equalToConstant: 22).isActive = true
        let chip = NSBox()
        chip.boxType = .custom; chip.titlePosition = .noTitle; chip.cornerRadius = 8
        chip.fillColor = .controlBackgroundColor; chip.borderColor = .separatorColor; chip.borderWidth = 0.5
        let controls = NSStackView(views: [preview, close]); controls.spacing = 2
        controls.edgeInsets = NSEdgeInsets(top: 0, left: 8, bottom: 0, right: 2)
        chip.contentViewMargins = .zero; chip.contentView = controls
        chip.heightAnchor.constraint(equalToConstant: 26).isActive = true
        chip.widthAnchor.constraint(equalToConstant: min(180, preview.intrinsicContentSize.width) + 36).isActive = true
        attachmentRow.addArrangedSubview(chip)
        return preview
    }
    @objc private func removeAttachment(_ sender: NSButton) {
        if sender.tag == -1 { pendingCapture = nil }
        else if selections.indices.contains(sender.tag) { selections.remove(at: sender.tag) }
        save()
    }
    @objc private func inspectAttachment(_ sender: NSButton) {
        if sender === contextChip { inspectCapture(sender); return }
        guard selections.indices.contains(sender.tag) else { return }
        let selection = selections[sender.tag], sheet = NSAlert()
        sheet.messageText = "Selected text"; sheet.informativeText = selection.source
        sheet.accessoryView = detailView(selection.text); sheet.addButton(withTitle: "Done")
        sheet.beginSheetModal(for: window)
    }
    private struct QueuedMessage: Codable, Equatable {
        let id: UUID
        let text: String
        let capture: Capture?
        var phone: Bool?
        var files: [ConversationFile]?
    }
    private var queuedMessages: [QueuedMessage] = [] { didSet { phoneRevision += 1 } }
    private var cancelledMessages: [QueuedMessage] = []
    private var queuePaused = false { didSet { phoneChanged() } }
    private struct Saved: Codable, Equatable {
        var messages: [Message]
        var selections: [Selection]?
        var pendingCapture: Capture?
        var draftText: String?
        let directory: URL?
        let thread: String?
        var visuals: [Visual]?
        var activities: [ToolActivity]?
        var interruptedAfter: PlaybackInterruption?
        var t3Thread: String?
        var t3LastUpdate: String?
        var queuedMessages: [QueuedMessage]?
        var queuePaused: Bool?
        var cancelledMessages: [QueuedMessage]?
        var model: String?
        var slideIndex: Int?
        var slideHighlight: String?
    }
    // Each line replaces only the changed suffixes; composer state travels with the
    // same record so an interrupted turn never restores mismatched text and tools.
    private struct Page: Codable {
        let messages, activities, visuals: Int
        var added: Saved
    }
    private struct Checkpoint {
        var saved: Saved
        var end, size: UInt64
    }
    private var checkpoint: Checkpoint?
    private func readChat(_ id: UUID) throws -> Checkpoint {
        let legacy = chatURL(id), notebook = legacy.deletingPathExtension().appendingPathExtension("jsonl")
        guard FileManager.default.fileExists(atPath: notebook.path) else {
            return Checkpoint(saved: try JSONDecoder().decode(Saved.self, from: Data(contentsOf: legacy)), end: 0, size: 0)
        }
        let data = try Data(contentsOf: notebook, options: .mappedIfSafe)
        var rows: [Message] = [], tools: [ToolActivity] = [], images: [Visual] = []
        var last: Saved?, offset = 0
        while let newline = data[offset...].firstIndex(of: 10) {
            let page = try JSONDecoder().decode(Page.self, from: data[offset..<newline])
            guard (0...rows.count).contains(page.messages), (0...tools.count).contains(page.activities),
                  (0...images.count).contains(page.visuals) else { throw CocoaError(.fileReadCorruptFile) }
            rows.replaceSubrange(page.messages..., with: page.added.messages)
            tools.replaceSubrange(page.activities..., with: page.added.activities ?? [])
            images.replaceSubrange(page.visuals..., with: page.added.visuals ?? [])
            last = page.added; offset = newline + 1
        }
        guard var saved = last else {
            // A crash on the first migrated entry leaves the legacy snapshot authoritative.
            return Checkpoint(saved: try JSONDecoder().decode(Saved.self, from: Data(contentsOf: legacy)), end: 0, size: UInt64(data.count))
        }
        saved.messages = rows; saved.activities = tools; saved.visuals = images.isEmpty ? nil : images
        return Checkpoint(saved: saved, end: UInt64(offset), size: UInt64(data.count))
    }
    private func recordChat(_ saved: Saved) throws {
        let old = checkpoint.flatMap { $0.end > 0 ? $0.saved : nil }
        if old == saved && checkpoint?.size == checkpoint?.end { return }
        func prefix<T: Equatable>(_ a: [T], _ b: [T]) -> Int {
            for i in 0..<min(a.count, b.count) where a[i] != b[i] { return i }
            return min(a.count, b.count)
        }
        let r = prefix(old?.messages ?? [], saved.messages)
        let t = prefix(old?.activities ?? [], saved.activities ?? [])
        let v = prefix(old?.visuals ?? [], saved.visuals ?? [])
        var added = saved
        added.messages = Array(saved.messages.dropFirst(r))
        added.activities = saved.activities.map { Array($0.dropFirst(t)) }
        added.visuals = saved.visuals.map { Array($0.dropFirst(v)) }
        var data = try JSONEncoder().encode(Page(messages: r, activities: t, visuals: v, added: added)); data.append(10)
        let path = chatURL(selected).deletingPathExtension().appendingPathExtension("jsonl")
        let fd = Darwin.open(path.path, O_RDWR | O_CREAT | O_APPEND | O_CLOEXEC | O_NOFOLLOW, 0o600)
        guard fd >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        let file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        guard flock(fd, LOCK_EX | LOCK_NB) == 0 else { throw CocoaError(.fileLocking) }
        let end = checkpoint?.end ?? 0
        guard try file.seekToEnd() == (checkpoint?.size ?? 0) else { throw CocoaError(.fileWriteFileExists) }
        if (checkpoint?.size ?? 0) != end { try file.truncate(atOffset: end) }
        do { try file.write(contentsOf: data); try file.synchronize() }
        catch { try file.truncate(atOffset: end); checkpoint?.size = end; throw error }
        checkpoint = Checkpoint(saved: saved, end: end + UInt64(data.count), size: end + UInt64(data.count))
    }
    private let saveURL: URL
    private var phoneHistory = UUID()
    private var messages: [Message] = [] { didSet { phoneRevision += 1 } }
    private var thread: String?
    private var restoreError: String?
    var directory: URL?
    var process: Process?
    private var closingWorkspaces: [String: Task<Void, Never>] = [:]
    var writer: FileHandle?
    var approvals: [(String, String?, [String: Any])] = []
    var approvalSheet: NSAlert? { didSet { phoneChanged() } }
    let cli: String
    private let transcription = Transcription()
    private(set) var backgroundEscape: GlobalShortcut?
    private var pauseID: UUID? { didSet { phoneChanged() } }
    var phase: Phase = .idle {
        didSet {
            if sessions != nil && oldValue != phase {
                for watch in Self.phoneWatches { watch.changed("list") }
            }
        }
    }
    var audio: ReviewAudio? { didSet { phoneChanged() } }
    private(set) var standby: ReviewAudio?
    var recording: Data?
    private var heldReply = false {
        didSet {
            if !heldReply { interruptionPassage = ""; interruptionUserTurn = nil; interruptionAcknowledged = false; audio?.duck(false) }
        }
    }
    private var interruptionUserTurn: String?
    private var interruptionAcknowledged = false
    private var previewID: UUID?
    private var previewText = ""
    private var previewPending = false
    private var previewAt = 0.0
    private var interruptionPassage = ""
    private var sustainedSpeech = 0
    private var recordedClips: [(Data, TimeInterval, UUID)] = []
    private var pronunciationRecording: UUID?
    private var transcripts: [String] = []
    // Wall-clock word endings, in the same clock as the selection gesture.
    private var wordEnds: [(time: TimeInterval, offset: Int)] = []
    private var transcriptionID: UUID?
    private var playedPassages = [String]()
    private var playingPassage = ""
    private var playingThrough = 0
    private var playingWord = NSRange()
    private var interruptedAfter: PlaybackInterruption?
    var timeout: Timer?
    var reply: Task<Void, Never>?
    private let instructions = DesktopApplication.resources.url(forResource: "conversation", withExtension: "md")
        .flatMap { try? String(contentsOf: $0, encoding: .utf8) }?.trimmingCharacters(in: .whitespacesAndNewlines)
    private var stream = "", published = "", lastMessage: String?
    private var messageLabel: ConversationText?
    private let openingSentence = NLTokenizer(unit: .sentence)
    private var lastTextUpdate: TimeInterval = 0
    private var textFlush: Timer?
    private var speech: [(label: ConversationText, span: NSRange, text: String, pronunciation: Bool, cues: [(offset: Int, value: [String: Any])])] = []
    private var publishedCueCount = 0
    private var playbackGeneration = 0
    private var narratedItems: [String: Int] = [:]
    private var reading = false, turnDone = false
    private var lit: (ConversationText, NSRange)?

    init(cli: String, saveURL: URL = URL.applicationSupportDirectory.appending(path: "Hey Boss/Conversation/current.json"), chat: UUID? = nil) {
        self.cli = cli; self.saveURL = saveURL; self.chatID = chat
        super.init()
        for name in [NSWindow.didBecomeKeyNotification, NSWindow.didResignKeyNotification] {
            NotificationCenter.default.addObserver(self, selector: #selector(updateBackgroundEscape), name: name, object: nil)
        }
        window.title = "Hey Boss"; window.titleVisibility = .hidden; window.toolbarStyle = .unified
        window.titlebarSeparatorStyle = .none; window.backgroundColor = .textBackgroundColor
        if chat == nil {
            let toolbar = NSToolbar(identifier: "VoiceConversation")
            toolbar.delegate = self; toolbar.displayMode = .iconOnly; window.toolbar = toolbar
        }
        window.isReleasedWhenClosed = false; window.delegate = self; window.minSize = NSSize(width: 410, height: 360)
        let body = NSView()
        configureSidebar(detail: body)
        scroll.contentView = FlippedClip(); scroll.drawsBackground = false; scroll.hasVerticalScroller = true; scroll.autohidesScrollers = true
        turns.orientation = .vertical; turns.alignment = .leading; turns.spacing = 16
        turns.edgeInsets = NSEdgeInsets(top: 18, left: 0, bottom: 16, right: 0)
        turns.translatesAutoresizingMaskIntoConstraints = false
        scroll.documentView = turns
        scroll.contentView.postsBoundsChangedNotifications = true
        NotificationCenter.default.addObserver(self, selector: #selector(scheduleVisibleMedia), name: NSView.boundsDidChangeNotification, object: scroll.contentView)
        let wave = NSImageView(image: NSImage(systemSymbolName: "waveform", accessibilityDescription: nil)!)
        wave.symbolConfiguration = .init(pointSize: 29, weight: .medium); wave.contentTintColor = .controlAccentColor
        headline.font = .systemFont(ofSize: 21, weight: .semibold); headline.alignment = .center
        hint.font = .systemFont(ofSize: 13); hint.textColor = .secondaryLabelColor; hint.alignment = .center
        welcome.orientation = .vertical; welcome.alignment = .centerX; welcome.spacing = 8
        for v in [wave, headline, hint] { welcome.addArrangedSubview(v) }
        welcome.setCustomSpacing(15, after: wave)
        let dock = nativeBackdrop(), panel = NSView(); dock.contentView = panel
        input.isBordered = false; input.drawsBackground = false; input.font = .systemFont(ofSize: 15)
        input.cell?.wraps = true; input.cell?.isScrollable = false
        input.maximumNumberOfLines = 5; input.delegate = self
        input.focusRingType = .none; input.target = self; input.action = #selector(sendTyped)
        input.setAccessibilityLabel("Message")
        send.bezelStyle = .accessoryBarAction; send.isBordered = false
        send.image = NSImage(systemSymbolName: "arrow.up.circle.fill", accessibilityDescription: "Send message")?.withSymbolConfiguration(.init(pointSize: 23, weight: .medium))
        send.contentTintColor = .labelColor; send.target = self; send.action = #selector(sendTyped)
        status.font = .systemFont(ofSize: 12, weight: .medium); status.textColor = .secondaryLabelColor
        listenNext.bezelStyle = .accessoryBarAction; listenNext.controlSize = .small
        listenNext.imagePosition = .imageOnly
        listenNext.target = self; listenNext.action = #selector(listenForNextTurn)
        muteMic.bezelStyle = .accessoryBarAction; muteMic.controlSize = .small
        muteMic.imagePosition = .imageOnly; muteMic.target = self; muteMic.action = #selector(toggleMute)
        pauseReply.bezelStyle = .accessoryBarAction; pauseReply.controlSize = .small
        pauseReply.imagePosition = .imageOnly; pauseReply.target = self; pauseReply.action = #selector(togglePlayback)
        endVoice.image = NSImage(systemSymbolName: "xmark", accessibilityDescription: nil)
        endVoice.toolTip = "End voice"; endVoice.setAccessibilityLabel("End voice")
        endVoice.target = self; endVoice.action = #selector(stopVoice)
        stopReply.bezelStyle = .accessoryBarAction; stopReply.controlSize = .small
        stopReply.imagePosition = .imageOnly
        stopReply.image = NSImage(systemSymbolName: "stop.fill", accessibilityDescription: nil)
        stopReply.toolTip = "Stop reply"; stopReply.setAccessibilityLabel("Stop reply")
        stopReply.target = self; stopReply.action = #selector(stopCurrentReply)
        queueMenu.bezelStyle = .accessoryBar; queueMenu.controlSize = .small
        for control in [muteMic, pauseReply, stopReply, listenNext, endVoice, send] {
            control.isBordered = false
            control.widthAnchor.constraint(equalToConstant: 32).isActive = true
            control.heightAnchor.constraint(equalToConstant: 32).isActive = true
        }
        for control in [muteMic, pauseReply, stopReply, listenNext, endVoice] {
            control.symbolConfiguration = .init(pointSize: 14, weight: .regular)
        }
        let voiceStatus = NSStackView(views: [status, queueMenu, muteMic, pauseReply, listenNext, stopReply, endVoice, send])
        voiceStatus.alignment = .centerY; voiceStatus.spacing = 2
        meter.target = self; meter.action = #selector(toggle)
        for view in [scroll,welcome,dock] { view.translatesAutoresizingMaskIntoConstraints = false; body.addSubview(view) }
        attachmentStrip.drawsBackground = false; attachmentStrip.scrollerStyle = .overlay
        attachmentStrip.hasHorizontalScroller = true; attachmentStrip.autohidesScrollers = true
        attachmentRow.spacing = 6; attachmentRow.translatesAutoresizingMaskIntoConstraints = false
        attachmentStrip.documentView = attachmentRow
        let entry = NSStackView(views: [attachmentStrip, input])
        NSLayoutConstraint.activate([
            attachmentRow.leadingAnchor.constraint(equalTo: attachmentStrip.contentView.leadingAnchor),
            attachmentRow.topAnchor.constraint(equalTo: attachmentStrip.contentView.topAnchor),
            attachmentRow.heightAnchor.constraint(equalToConstant: 30),
            attachmentStrip.heightAnchor.constraint(equalToConstant: 30),
            attachmentStrip.widthAnchor.constraint(equalTo: entry.widthAnchor)
        ])
        refreshAttachments()
        entry.orientation = .vertical; entry.alignment = .leading; entry.spacing = 6
        for view in [entry,meter,voiceStatus] { view.translatesAutoresizingMaskIntoConstraints = false; panel.addSubview(view) }
        NSLayoutConstraint.activate([
            scroll.topAnchor.constraint(equalTo: body.safeAreaLayoutGuide.topAnchor), scroll.leadingAnchor.constraint(equalTo: body.leadingAnchor, constant: 24), scroll.trailingAnchor.constraint(equalTo: body.trailingAnchor, constant: -24), scroll.bottomAnchor.constraint(equalTo: dock.topAnchor, constant: -8),
            turns.leadingAnchor.constraint(equalTo: scroll.contentView.leadingAnchor), turns.topAnchor.constraint(equalTo: scroll.contentView.topAnchor), turns.widthAnchor.constraint(equalTo: scroll.contentView.widthAnchor),
            welcome.centerXAnchor.constraint(equalTo: scroll.centerXAnchor), welcome.centerYAnchor.constraint(equalTo: scroll.centerYAnchor), welcome.widthAnchor.constraint(lessThanOrEqualTo: scroll.widthAnchor),
            dock.leadingAnchor.constraint(equalTo: body.leadingAnchor, constant: 16), dock.trailingAnchor.constraint(equalTo: body.trailingAnchor, constant: -16), dock.bottomAnchor.constraint(equalTo: body.bottomAnchor, constant: -14),
            entry.leadingAnchor.constraint(equalTo: panel.leadingAnchor, constant: 16), entry.topAnchor.constraint(equalTo: panel.topAnchor, constant: 14), entry.trailingAnchor.constraint(equalTo: panel.trailingAnchor, constant: -16), input.widthAnchor.constraint(equalTo: entry.widthAnchor),
            input.heightAnchor.constraint(greaterThanOrEqualToConstant: 44),
            meter.leadingAnchor.constraint(equalTo: input.leadingAnchor), meter.heightAnchor.constraint(equalToConstant: 36),
            voiceStatus.leadingAnchor.constraint(greaterThanOrEqualTo: meter.trailingAnchor, constant: 8), voiceStatus.centerYAnchor.constraint(equalTo: meter.centerYAnchor),
            meter.topAnchor.constraint(equalTo: input.bottomAnchor, constant: 8), meter.bottomAnchor.constraint(equalTo: panel.bottomAnchor, constant: -10), voiceStatus.trailingAnchor.constraint(equalTo: panel.trailingAnchor, constant: -12)
        ])
        caption.media.close.target = self; caption.media.close.action = #selector(hideMedia)
        refreshScope(); state(.idle, "Voice off"); window.initialFirstResponder = input; window.center(); restore()
        // Sessions selects the visible sidebar page; don't render the first page before replacing it.
        if chat == nil { refreshHistory() }
    }
    func show() {
        if let app = NSWorkspace.shared.frontmostApplication, app.processIdentifier != getpid(), app.bundleIdentifier != "local.hey-boss.chats" {
            let task = Process()
            task.executableURL = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".local/bin/hey-talk")
            task.arguments = ["remember-focus"]; task.standardOutput = FileHandle.nullDevice
            task.terminationHandler = { [weak self] _ in DispatchQueue.main.async { self?.presentConversation() } }
            do { try task.run(); return } catch {}
        }
        presentConversation()
    }
    private func presentConversation() {
        if window.isMiniaturized { window.deminiaturize(nil) }
        window.makeKeyAndOrderFront(nil); NSApp.activate(ignoringOtherApps: true)
        if !rows.isEmpty { revealLatest() }
        scheduleVisibleMedia()
        generateTitle()
    }
    func startFromPill() {
        guard selectDirectory(nil) else { show(); return }
        let target = sessions?.current ?? self
        target.window.orderOut(nil)
        if target.audio == nil { target.toggle() }
    }
    func openWithContext(source: String?, text: String?, t3: String? = nil, t3Update: String? = nil) {
        guard selectDirectory(t3 == nil ? directory : nil, capture: t3 == nil ? source.map { Capture(source: $0, text: text) } : nil) else { return }
        let target = sessions?.current ?? self
        if let t3 {
            target.t3Thread = t3; target.t3LastUpdate = t3Update
            if let text, !text.isEmpty { target.append(text, from: "Hey Boss") }
            else { target.append("Attached to T3", from: "Conversation") }
            target.rememberTurn(); target.save()
            if target.audio != nil { target.watchT3() }
        }
        target.window.orderOut(nil)
        if target.audio == nil { target.toggle() }
    }
    private func watchT3() {
        guard t3Watcher == nil, let link = t3Thread else { return }
        let child = Process(), output = Pipe()
        child.executableURL = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".local/bin/hey-t3")
        child.arguments = ["--voice-watch", link]
        var environment = ProcessInfo.processInfo.environment
        environment["PATH"] = FileManager.default.homeDirectoryForCurrentUser.path + "/.local/bin:/opt/homebrew/bin:/usr/local/bin:" + (environment["PATH"] ?? "/usr/bin:/bin")
        child.environment = environment; child.standardOutput = output
        do { try child.run(); t3Watcher = child }
        catch { status.stringValue = "Couldn’t attach to T3: " + error.localizedDescription; status.isHidden = false; return }
        DispatchQueue.global(qos: .utility).async { [weak self] in
            var pending = Data()
            while true {
                let data = output.fileHandleForReading.availableData
                if data.isEmpty { break }
                pending.append(data)
                while let end = pending.firstIndex(of: 10) {
                    let event = (try? JSONSerialization.jsonObject(with: pending[..<end])) as? [String: Any]
                    pending.removeSubrange(...end)
                    onMain {
                        guard let self, self.t3Watcher === child, let event else { return }
                        if let error = event["error"] as? String {
                            self.status.stringValue = "T3 disconnected · Reconnecting: " + error; self.status.isHidden = false
                        }
                        if let snapshot = event["snapshot"], let key = event["key"] as? String, key != self.t3LastUpdate,
                           let bytes = try? JSONSerialization.data(withJSONObject: snapshot, options: [.sortedKeys]) {
                            self.t3Pending = (key, String(decoding: bytes, as: UTF8.self))
                            self.deliverT3Update()
                        }
                    }
                }
            }
            onMain {
                guard let self, self.t3Watcher === child else { return }
                self.t3Watcher = nil
                self.status.stringValue = "T3 connection stopped. Restart voice to reconnect."; self.status.isHidden = false
            }
        }
    }
    private func deliverDelegateResults() {
        guard process != nil, pauseID == nil, !heldReply, !discardingReply,
              queuedMessages.isEmpty,
              [Phase.idle, .listening].contains(phase) else { return }
        while let item = delegateResults.first {
            do {
                let text = String(decoding: try JSONSerialization.data(withJSONObject: item, options: [.sortedKeys]), as: UTF8.self)
                try write(["turn":text,"delegate_result":item,"mode":"queue","model":model])
                delegateResults.removeFirst()
            } catch { workspaceFailed(error.localizedDescription); return }
        }
    }
    private func deliverT3Update() {
        guard phase == .listening, pauseID == nil, !micMuted, input.stringValue.isEmpty,
              selections.isEmpty, pendingCapture == nil, let pending = t3Pending else { return }
        t3Processing = pending.key
        _ = respond(pending.text, automatic: true)
    }
    @objc private func inspectCapture(_ sender: NSButton) {
        let pending = sender === contextChip
        guard let capture = pending ? pendingCapture : messages[sender.tag].capture else { return }
        let sheet = NSAlert(); sheet.messageText = capture.source
        if let text = capture.text { sheet.accessoryView = detailView(text) }
        else { sheet.informativeText = "This window didn’t expose readable text. You can still speak or type." }
        sheet.addButton(withTitle: "Done")
        sheet.beginSheetModal(for: window)
    }
    func toolbarDefaultItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        [.init("conversation-sidebar"), .sidebarTrackingSeparator, .init("conversation-title"), .flexibleSpace, settings.itemIdentifier]
    }
    func toolbarAllowedItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] { toolbarDefaultItemIdentifiers(toolbar) }
    func toolbar(_ toolbar: NSToolbar, itemForItemIdentifier id: NSToolbarItem.Identifier, willBeInsertedIntoToolbar flag: Bool) -> NSToolbarItem? {
        if id.rawValue == "conversation-sidebar" {
            let item = NSToolbarItem(itemIdentifier: id); item.label = "Chat History"; item.toolTip = "Show or hide chat history"
            item.image = NSImage(systemSymbolName: "sidebar.left", accessibilityDescription: item.label)
            item.target = split; item.action = #selector(NSSplitViewController.toggleSidebar(_:)); return item
        }
        if id.rawValue == "conversation-title" {
            titleField.font = .systemFont(ofSize: 13, weight: .semibold)
            titleField.lineBreakMode = .byTruncatingTail; titleField.setAccessibilityLabel("Conversation title")
            titleField.translatesAutoresizingMaskIntoConstraints = false
            titleField.widthAnchor.constraint(equalToConstant: 280).isActive = true
            let item = NSToolbarItem(itemIdentifier: id); item.label = "Conversation title"; item.view = titleField; item.visibilityPriority = .high
            item.isBordered = false
            return item
        }
        if id == settings.itemIdentifier {
            settings.label = "Conversation settings"; settings.toolTip = settings.label
            settings.image = NSImage(systemSymbolName: "ellipsis", accessibilityDescription: settings.label)
            settings.showsIndicator = false; return settings
        }
        return nil
    }
    private func configureSidebar(detail: NSView) {
        let side = NSViewController()
        side.view = NSView(); content.viewController.view = detail
        let sidebar = NSSplitViewItem(sidebarWithViewController: side)
        sidebar.minimumThickness = 200; sidebar.maximumThickness = 320; sidebar.preferredThicknessFraction = 0.25
        sidebar.canCollapse = true
        content.minimumThickness = 360
        split.addSplitViewItem(sidebar); split.addSplitViewItem(content)
        let title = historyScope
        title.addItems(withTitles: ["Chats", "Archived"])
        title.isBordered = false; title.font = .systemFont(ofSize: 12, weight: .semibold); title.contentTintColor = .secondaryLabelColor
        title.setAccessibilityLabel("Conversation list"); title.toolTip = "Show chats or archived chats"
        title.target = self; title.action = #selector(switchHistory)
        let new = newChat
        new.image = NSImage(systemSymbolName: "square.and.pencil", accessibilityDescription: "New Conversation")!
        new.target = self; new.action = #selector(newConversation)
        new.isBordered = false; new.toolTip = "New Conversation"
        let header = NSStackView(views: [title, NSView(), new]); header.spacing = 8
        for (button, icon, help) in [(previousPage, "chevron.left", "Newer chats"), (nextPage, "chevron.right", "Older chats")] {
            button.image = NSImage(systemSymbolName: icon, accessibilityDescription: help)
            button.isBordered = false; button.contentTintColor = .secondaryLabelColor; button.toolTip = help
            button.target = self; button.action = #selector(changePage(_:))
        }
        let pager = NSStackView(views: [previousPage, nextPage]); pager.spacing = 8
        let menu = NSMenu()
        for (name, action) in [("Copy Reference", #selector(copyChatReference)), ("Rename…", #selector(renameRow)), ("Archive or Restore", #selector(archiveRow)), ("Delete…", #selector(deleteRow))] {
            menu.addItem(withTitle: name, action: action, keyEquivalent: "").target = self
        }
        historyList.menu = menu

        emptyHistory.font = .systemFont(ofSize: 12); emptyHistory.textColor = .tertiaryLabelColor
        let column = NSTableColumn(identifier: .init("chat")); column.resizingMask = .autoresizingMask
        historyList.addTableColumn(column); historyList.headerView = nil; historyList.style = .sourceList
        historyList.rowHeight = 46; historyList.usesAutomaticRowHeights = false; historyList.backgroundColor = .clear
        historyList.chat = self; historyList.delegate = historyList; historyList.dataSource = historyList
        historyList.setAccessibilityLabel("Chat history")
        let list = NSScrollView(); list.drawsBackground = false; list.hasVerticalScroller = true; list.autohidesScrollers = true; list.scrollerStyle = .overlay
        list.verticalScroller?.controlSize = .small; list.documentView = historyList
        for view in [header, list, emptyHistory, pager] { view.translatesAutoresizingMaskIntoConstraints = false; side.view.addSubview(view) }
        NSLayoutConstraint.activate([
            header.leadingAnchor.constraint(equalTo: side.view.leadingAnchor, constant: 16), header.trailingAnchor.constraint(equalTo: side.view.trailingAnchor, constant: -16), header.topAnchor.constraint(equalTo: side.view.safeAreaLayoutGuide.topAnchor, constant: 16),
            list.topAnchor.constraint(equalTo: header.bottomAnchor, constant: 16), list.leadingAnchor.constraint(equalTo: header.leadingAnchor),
            list.trailingAnchor.constraint(equalTo: header.trailingAnchor), list.bottomAnchor.constraint(equalTo: pager.topAnchor, constant: -16),
            pager.centerXAnchor.constraint(equalTo: side.view.centerXAnchor), pager.bottomAnchor.constraint(equalTo: side.view.bottomAnchor, constant: -16),
            emptyHistory.topAnchor.constraint(equalTo: list.topAnchor, constant: 8), emptyHistory.leadingAnchor.constraint(equalTo: title.leadingAnchor),
            emptyHistory.trailingAnchor.constraint(lessThanOrEqualTo: side.view.trailingAnchor, constant: -12)
        ])
        // Session chats receive the existing visible shell when selected. Laying
        // out an unused hidden window and toolbar makes cold navigation slower.
        if chatID == nil {
            window.contentViewController = split
            window.setContentSize(NSSize(width: 960, height: 740))
            sidebar.isCollapsed = false; split.view.layoutSubtreeIfNeeded(); split.splitView.setPosition(240, ofDividerAt: 0)
        }
    }
    private func takeWindow(from old: VoiceConversation) {
        let sidebar = old.split.splitViewItems[0].viewController.view
        let width = sidebar.convert(sidebar.bounds, to: old.split.splitView).maxX
        let collapsed = old.split.splitViewItems[0].isCollapsed
        let position = old.historyList.enclosingScrollView!.contentView.bounds.origin
        let transcriptPosition = scroll.contentView.bounds.origin
        let sidebarFocused = old.window.firstResponder === old.historyList
        if !sidebarFocused { old.window.makeFirstResponder(nil) }
        old.split.removeSplitViewItem(old.content)
        if split.splitViewItems.contains(content) { split.removeSplitViewItem(content) }
        // The visible window, toolbar and sidebar never leave the screen. Only
        // the conversation's detail view changes; background chats stay detached.
        swap(&window, &old.window); swap(&split, &old.split)
        swap(&titleField, &old.titleField); swap(&settings, &old.settings)
        swap(&historyList, &old.historyList); swap(&historyScope, &old.historyScope)
        swap(&emptyHistory, &old.emptyHistory); swap(&newChat, &old.newChat)
        swap(&previousPage, &old.previousPage); swap(&nextPage, &old.nextPage)
        swap(&pageStart, &old.pageStart); swap(&pageChats, &old.pageChats)
        split.addSplitViewItem(content)
        window.delegate = self; window.toolbar?.delegate = self
        old.window.delegate = old; old.window.toolbar?.delegate = old
        old.titleField.stringValue = old.library.chats.first { $0.id == old.selected }?.title ?? "New Conversation"
        old.window.title = old.titleField.stringValue
        historyList.chat = self; old.historyList.chat = old
        for control in [historyScope, previousPage, nextPage, newChat] { control.target = self }
        for item in historyList.menu?.items ?? [] { item.target = self }
        refreshScope(); refreshHistory()
        split.splitViewItems[0].isCollapsed = collapsed
        if !collapsed { split.splitView.setPosition(width, ofDividerAt: 0) }
        window.contentView?.layoutSubtreeIfNeeded()
        if let list = historyList.enclosingScrollView {
            list.contentView.scroll(to: position); list.reflectScrolledClipView(list.contentView)
        }
        scroll.contentView.scroll(to: transcriptPosition); scroll.reflectScrolledClipView(scroll.contentView)
        window.initialFirstResponder = input
        if !sidebarFocused { window.makeFirstResponder(input) }
    }
    func windowDidResize(_ notification: Notification) {
        if window.isVisible, window.frame.width < 580, let sidebar = split.splitViewItems.first, !sidebar.isCollapsed { sidebar.isCollapsed = true }
    }
    func numberOfRows(in tableView: NSTableView) -> Int { pageChats.count }
    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        let chat = pageChats[row], id = NSUserInterfaceItemIdentifier("chat-row")
        let cell = tableView.makeView(withIdentifier: id, owner: self) as? LibraryRow ?? LibraryRow(frame: .zero)
        cell.identifier = id
        cell.textField?.stringValue = chat.title; cell.toolTip = chat.title
        let date = Calendar.current.isDateInToday(chat.updated) ? chat.updated.formatted(date: .omitted, time: .shortened) : chat.updated.formatted(date: .abbreviated, time: .omitted)
        cell.detail.stringValue = chat.workspace == "GPT-6.1 Sol" ? date : chat.workspace + "  ·  " + date
        return cell
    }
    private func refreshHistory() {
        refreshingHistory = true; defer { refreshingHistory = false }
        let archived = historyScope.indexOfSelectedItem == 1
        let matching = library.chats.lazy.filter { ($0.archived == true) == archived }
        let limit = Self.pageSize
        var page = Array(matching.dropFirst(pageStart).prefix(limit + 1))
        if page.isEmpty && pageStart > 0 {
            pageStart = max(0, pageStart - limit)
            page = Array(matching.dropFirst(pageStart).prefix(limit + 1))
        }
        previousPage.isEnabled = pageStart > 0; nextPage.isEnabled = page.count > limit
        previousPage.superview?.isHidden = !previousPage.isEnabled && !nextPage.isEnabled
        let rows = Array(page.prefix(limit))
        historyList.menu?.items.first { $0.action == #selector(archiveRow) }?.title = archived ? "Restore" : "Archive"
        if pageChats != rows {
            let position = historyList.enclosingScrollView?.contentView.bounds.origin
            pageChats = rows; historyList.reloadData()
            if let position, let list = historyList.enclosingScrollView {
                list.contentView.scroll(to: position); list.reflectScrolledClipView(list.contentView)
            }
        }
        if let row = pageChats.firstIndex(where: { $0.id == selected }) { historyList.selectRowIndexes(IndexSet(integer: row), byExtendingSelection: false) }
        else { historyList.deselectAll(nil) }
        emptyHistory.stringValue = archived ? "No archived chats." : "Your conversations appear here."
        emptyHistory.isHidden = !pageChats.isEmpty
        titleField.stringValue = library.chats.first { $0.id == selected }?.title ?? "New Conversation"
        window.title = titleField.stringValue
    }
    private func rememberTurn() {
        let first = messages.first(where: { $0.speaker == "You" })
        guard first != nil || t3Thread != nil else { return }
        let previous = library.chats.first { $0.id == selected }
        let title = first?.text.isEmpty == false ? first!.text : first?.files?.first?.name ?? "T3 Catch-up"
        let chat = Chat(id: selected, title: previous?.title ?? String(title.prefix(120)).split(whereSeparator: \.isWhitespace).joined(separator: " "),
                        workspace: t3Thread == nil ? directory?.lastPathComponent ?? modelName : "T3 Catch-up", updated: Date(), generatedTitle: previous?.generatedTitle, archived: previous?.archived)
        library.chats.removeAll { $0.id == chat.id }; library.chats.insert(chat, at: 0); refreshHistory()
    }
    func generateTitle() {
        guard titleTask == nil, SystemLanguageModel.default.isAvailable,
              let url = DesktopApplication.resources.url(forResource: "conversation-title", withExtension: "md"),
              let instruction = try? String(contentsOf: url, encoding: .utf8), !instruction.isEmpty else { return }
        if !messages.isEmpty, !library.chats.contains(where: { $0.id == selected }) { rememberTurn(); save() }
        let pending = pageChats.filter { $0.generatedTitle != true }
        guard !pending.isEmpty else { return }
        titleTask = Task { @MainActor [weak self] in
            guard let self else { return }
            defer { titleTask = nil }
            for chat in pending {
                guard !Task.isCancelled else { return }
                guard let saved = try? readChat(chat.id).saved else { continue }
                let turns = saved.messages.filter { $0.speaker != "Conversation" }
                guard turns.contains(where: { $0.speaker != "You" }) else { continue }
                let content = turns.prefix(6).map { $0.speaker + ": " + $0.text.prefix(1000) }.joined(separator: "\n")
                do {
                    let session = LanguageModelSession()
                    let response = try await session.respond(to: content + "\n\n" + instruction, generating: ConversationTitle.self,
                        options: GenerationOptions(sampling: .greedy, maximumResponseTokens: 64))
                    guard !Task.isCancelled else { return }
                    let title = response.content.title.trimmingCharacters(in: .whitespacesAndNewlines.union(CharacterSet(charactersIn: "\"“”")))
                        .split(whereSeparator: \.isWhitespace).prefix(3).joined(separator: " ")
                    guard !title.isEmpty, let index = library.chats.firstIndex(where: { $0.id == chat.id && $0.generatedTitle != true }) else { continue }
                    library.chats[index].title = title; library.chats[index].generatedTitle = true
                    try writeLibrary(); refreshHistory()
                } catch { /* Keep the existing title when the local model is unavailable or refuses. */ }
            }
        }
    }
    func tableViewSelectionDidChange(_ notification: Notification) {
        let row = historyList.selectedRow
        guard !refreshingHistory, pageChats.indices.contains(row) else { return }
        let id = pageChats[row].id
        guard id != selected else { return }
        do { try openChat(id) }
        catch { refreshHistory(); status.isHidden = false; status.stringValue = error.localizedDescription }
    }
    private func openChat(_ id: UUID, _ snapshot: Checkpoint? = nil) throws {
        if let sessions { try sessions.select(id); return }
        let loaded = try snapshot ?? readChat(id)
        stop("Ready")
        guard restoreError != nil || save() else { throw StorageError(description: status.stringValue) }
        restoreError = nil
        selected = id; clearTurns(); input.stringValue = ""
        checkpoint = loaded; apply(loaded.saved); try writeLibrary(); refreshHistory()
    }
    @objc private func switchHistory() { pageStart = 0; refreshHistory() }
    @objc private func changePage(_ button: NSButton) {
        pageStart = max(0, pageStart + (button === nextPage ? Self.pageSize : -Self.pageSize))
        refreshHistory(); historyList.scrollRowToVisible(0)
    }
    private var menuChat: Chat? {
        let row = historyList.clickedRow
        return pageChats.indices.contains(row) ? pageChats[row] : nil
    }
    @objc private func copyChatReference() {
        guard let chat = menuChat else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString("hey-boss chat read " + chat.id.uuidString, forType: .string)
    }
    @objc private func renameRow() {
        guard let chat = menuChat else { return }
        let alert = NSAlert(); alert.messageText = "Rename chat"
        let field = NSTextField(string: chat.title); field.frame.size = NSSize(width: 280, height: 24)
        alert.accessoryView = field; alert.window.initialFirstResponder = field
        alert.addButton(withTitle: "Rename"); alert.addButton(withTitle: "Cancel")
        alert.beginSheetModal(for: window) { result in
            if result == .alertFirstButtonReturn { self.editRow("chat_rename", chat, field.stringValue) }
        }
    }
    @objc private func archiveRow() {
        if let chat = menuChat { editRow(chat.archived == true ? "chat_restore" : "chat_archive", chat) }
    }
    @objc private func deleteRow() {
        guard let chat = menuChat else { return }
        let alert = NSAlert(); alert.messageText = "Delete “" + chat.title + "”?"
        alert.informativeText = "Its saved messages, images, and local recordings will be permanently removed."
        alert.addButton(withTitle: "Cancel")
        alert.addButton(withTitle: "Delete").hasDestructiveAction = true
        alert.beginSheetModal(for: window) { result in
            if result == .alertSecondButtonReturn { self.editRow("chat_delete", chat) }
        }
    }
    private func editRow(_ action: String, _ chat: Chat, _ title: String? = nil) {
        do { try editChat(action, chat.id, title) }
        catch { NSAlert(error: error).beginSheetModal(for: window) }
    }
    private func editChat(_ action: String, _ id: UUID?, _ title: String?) throws {
        guard let id, library.chats.contains(where: { $0.id == id }) else { throw StorageError(description: "Chat not found") }
        if action == "chat_delete" || action == "chat_archive", let active = sessions?.chats[id], active !== self,
           active.phase != .idle || active.process != nil || active.transcriptionID != nil {
            throw StorageError(description: "Wait for this conversation to finish before deleting or archiving it.")
        }
        if id == selected && (action == "chat_archive" || action == "chat_delete") {
            guard phase == .idle && pauseID == nil else { throw StorageError(description: "Stop the active chat first.") }
            guard selectDirectory(nil) else { throw StorageError(description: status.stringValue) }
        }
        guard let i = library.chats.firstIndex(where: { $0.id == id }) else { throw StorageError(description: "Chat not found") }
        let before = library.chats[i]
        let previousSpeechVoices = library.speechVoices
        switch action {
        case "chat_rename":
            guard let title = title?.trimmingCharacters(in: .whitespacesAndNewlines), !title.isEmpty,
                  title.count <= 200, title.rangeOfCharacter(from: .controlCharacters) == nil else {
                throw StorageError(description: "Use a single-line title of 1–200 characters.")
            }
            library.chats[i].title = title; library.chats[i].generatedTitle = true
        case "chat_archive", "chat_restore": library.chats[i].archived = action == "chat_archive"
        case "chat_delete":
            try ConversationPronunciation.remove(id)
            let base = chatURL(id).deletingPathExtension(), root = base.deletingLastPathComponent()
            for path in ["json", "jsonl", "agent.json", "agent.jsonl", "agent.files.json", "agent.files.lock"].map({ base.appendingPathExtension($0) }) +
                [root.appending(path: "Media/" + id.uuidString), root.appending(path:"Attachments/" + id.uuidString), recordingsURL.appendingPathComponent(id.uuidString)] {
                do { try FileManager.default.removeItem(at: path) }
                catch let e as CocoaError where e.code == .fileNoSuchFile { continue }
                catch { throw StorageError(description: "Could not delete " + path.path + ": " + error.localizedDescription) }
            }
            library.chats.remove(at: i)
            library.speechVoices?.removeValue(forKey: id.uuidString)
        default: throw StorageError(description: "Unknown chat action")
        }
        do { try writeLibrary() } catch {
            library.speechVoices = previousSpeechVoices
            if action == "chat_delete" { library.chats.insert(before, at: i) } else { library.chats[i] = before }
            throw error
        }
        if action == "chat_delete" { sessions?.chats.removeValue(forKey:id) }
        refreshHistory()
    }
    private func toolDetail(_ activity: ToolActivity) -> String {
        tools[activity.id].flatMap { details[$0] } ?? activity.output
    }
    private var lastVoiceState: NSDictionary?
    private var voiceStamp = 0
    private func phoneVoiceState(owns: Bool) -> [String: Any] {
        var state: [String: Any] = ["chat":selected.uuidString, "voice":voiceStatus, "mine":owns,
            "passage":reading ? playingPassage : "", "spoken":playingThrough,
            "paused":playbackPaused || heldReply, "canPause":canPausePlayback || canResumeHeldReply, "muted":micMuted]
        state["mediaHidden"] = slideState == nil && !visuals.isEmpty
        if let slideState { state["slideState"] = slideState }
        if reading { state["word"] = ["location":playingWord.location, "length":playingWord.length] }
        if owns {
            if lastVoiceState?.isEqual(to: state) != true {
                lastVoiceState = state as NSDictionary
                voiceStamp += 1
            }
            state["voiceStamp"] = voiceStamp
        }
        return state
    }
    func phone(_ p: PhoneRequest) throws -> [String: Any] {
        if let sessions, p.action == "new" || p.action == "open" || (p.chat != nil && p.chat != selected && p.action != "exchange" && p.action != "stop") {
            return try sessions.phone(p)
        }
        let owns = p.session != nil && audio?.phoneSession == p.session
        if owns, let orientation = p.orientation, orientation == "portrait" || orientation == "landscape" {
            phoneOrientation = orientation
        }
        if p.action == "slide", p.chat == selected, let id = p.media, id.uuidString == slideState?["id"] as? String, let index = p.slide {
            applySlideCue(["index":index])
            return [:]
        }
        if p.action == "start", let session = p.session,
           library.endedPhoneSessions?.contains(session) == true { return ["ended":true] }
        if p.action == "model", p.chat == selected, let model = p.text {
            guard canSelectModel else { return ["chat":selected.uuidString, "stale":true] }
            try selectModel(model)
            return [:]
        }
        if p.action == "upload", p.chat == selected, let file = p.file, let encoded = p.data {
            guard file.size > 0 && file.size <= 5 * 1024 * 1024, encoded.utf8.count <= 7 * 1024 * 1024,
                  !file.name.isEmpty, file.name.utf8.count <= 255, file.name != ".", file.name != "..",
                  (file.name as NSString).lastPathComponent == file.name,
                  file.name.rangeOfCharacter(from:.controlCharacters) == nil,
                  file.type.count <= 127, file.type.range(of:#"^[A-Za-z0-9.+-]+/[A-Za-z0-9.+-]+$"#,options:.regularExpression) != nil,
                  let bytes = Data(base64Encoded:encoded), bytes.count == file.size else { throw StorageError(description:"Choose a file up to 5 MB with a valid name.") }
            let held = sessionLock != nil
            guard beginSession() else { throw StorageError(description:status.stringValue) }
            defer { if !held && phase == .idle { sessionLock = nil } }
            let metadata = attachmentDirectory.appendingPathComponent(file.id.uuidString + ".json")
            if FileManager.default.fileExists(atPath:metadata.path) {
                let saved = try JSONDecoder().decode(ConversationFile.self,from:Data(contentsOf:metadata))
                guard saved == file, try Data(contentsOf:attachmentURL(saved)) == bytes else { throw StorageError(description:"Attachment ID reused with different contents.") }
            } else {
                let url = attachmentURL(file)
                try FileManager.default.createDirectory(at:url.deletingLastPathComponent(),withIntermediateDirectories:true,attributes:[.posixPermissions:0o700])
                try bytes.write(to:url,options:.atomic)
                try FileManager.default.setAttributes([.posixPermissions:0o600],ofItemAtPath:url.path)
                try JSONEncoder().encode(file).write(to:metadata,options:.atomic)
            }
            if !library.chats.contains(where: { $0.id == selected }) {
                library.chats.insert(Chat(id:selected,title:"New chat",workspace:directory?.lastPathComponent ?? modelName,updated:Date()),at:0)
                guard save() else { throw StorageError(description:status.stringValue) }
            }
            return ["file":file.payload]
        }
        if p.action == "tool_detail" {
            guard p.chat == selected, let id = p.toolID, let activity = activities.first(where: { $0.id == id }) else {
                throw StorageError(description: "Tool details unavailable.")
            }
            return ["chat":selected.uuidString, "toolID":id, "detail":toolDetail(activity)]
        }
        if p.action == "attachment", p.chat == selected, let id = p.media {
            guard let file = messages.compactMap(\.files).flatMap({ $0 }).first(where: { $0.id == id }) else { throw StorageError(description:"Attachment not found.") }
            return ["file":file.payload,"data":try Data(contentsOf:attachmentURL(file)).base64EncodedString()]
        }
        if p.action == "exchange" {
            guard owns, let audio else { return ["ended":true] }
            // No input arrives and narration cannot advance without acknowledged
            // frames while the phone is offline. Retain both until it reconnects.
            var result = try audio.exchange(p, capture: p.chat == selected)
            if p.chat == selected, let stamp = p.voiceStamp {
                let state = phoneVoiceState(owns: true)
                if stamp != voiceStamp { result["voiceState"] = state }
            }
            // Volatile words belong only to this microphone, never the saved chat.
            if p.chat == selected, !micMuted, phase == .recording || phase == .decoding,
               !previewText.isEmpty {
                result["transcript"] = previewText
            }
            return result
        }
        if p.action == "state" {
            let end = min(messages.count, max(0, p.before ?? messages.count)), start = max(0, end - Self.pageSize)
            var result: [String:Any] = ["revision":phoneRevision, "start":start, "end":end,
                "model":model, "models":directory == nil ? Self.models.map { ["id":$0.id,"name":$0.name] } : [], "canSelectModel":canSelectModel,
                "queuedSend":true, "serverQueue":true, "queuePaused":queuePaused, "turn":activeTurn?.uuidString ?? NSNull(),
                "queue":queuedMessages.map { ["id":$0.id.uuidString,"text":$0.text,"files":($0.files ?? []).map(\.payload)] as [String:Any] },
                "canCancel":restoreError == nil && pauseID == nil && terminal == nil && (answering || approvalSheet != nil), "canSend":restoreError == nil]
            result.merge(phoneVoiceState(owns: owns)) { _, new in new }
            if owns && canListenNext { result["interruptLabel"] = turnDone ? "Skip reading" : "Interrupt reply" }
            if let alert = approvalSheet, let id = approvals.first?.0 {
                let view = (alert.accessoryView as? NSScrollView)?.documentView as? NSTextView
                result["approval"] = ["id":id, "text":[alert.messageText, alert.informativeText, view?.string ?? ""].joined(separator:"\n")]
            }
            if p.controlsOnly != true && (p.revision != phoneRevision || p.chat != selected || (p.history != nil && p.history != phoneHistory)) {
                result["heading"] = headline.stringValue
                result["hint"] = hint.stringValue
                result["placeholder"] = input.placeholderString
                // Published messages are append-only except for the streaming reply.
                // Its full Markdown source must be rendered together, including corrections.
                var from = start
                if p.before == nil {
                    let stableEnd = messageLabel == nil ? end : max(0, end - 1)
                    result["history"] = phoneHistory.uuidString
                    result["stableEnd"] = stableEnd
                    if p.chat == selected, p.history == phoneHistory, p.revision != nil,
                       let known = p.stableEnd, known > start, known <= stableEnd {
                        from = known
                        result["messageStart"] = from
                    }
                }
                result["messages"] = messages[from..<end].map { ["speaker":$0.speaker, "text":$0.speaker == "Hey Boss" || $0.speaker == "Codex" ? slideTranscript($0.text) : $0.text, "phoneID":$0.phoneID?.uuidString ?? NSNull(), "files":($0.files ?? []).map(\.payload)] as [String:Any] }
                result["tools"] = activities.filter { $0.afterMessage >= start && $0.afterMessage <= end }.map {
                    var row: [String:Any] = ["id":$0.id,"at":$0.afterMessage,"label":$0.description,"state":$0.state]
                    if p.compactTools != true { row["detail"] = toolDetail($0) }
                    return row
                }
                result["visuals"] = visuals.filter { $0.afterMessage >= start && $0.afterMessage <= end }.map {
                    var row: [String:Any] = ["at":$0.afterMessage, "id":$0.id.uuidString,"title":$0.title,"kind":$0.kind]
                    row["drawingStyle"] = $0.drawingStyle?.payload
                    return row
                }
            }
            return result
        }
        if p.action == "image", p.chat == selected, let id = p.media, let visual = visuals.first(where: { $0.id == id }) {
            let bytes = try Data(contentsOf: visualDirectory.appendingPathComponent(id.uuidString))
            var result: [String:Any] = [:]
            result["drawingStyle"] = visual.drawingStyle?.payload
            if visual.kind == "Slides" { result["slides"] = bytes.base64EncodedString(); return result }
            if visual.kind == "Falstad" { result["falstad"] = String(decoding:bytes, as:UTF8.self); return result }
            if visual.kind != "Image", p.preferSVG == true { result["svg"] = bytes.base64EncodedString(); return result }
            guard let image = NSImage(data: bytes), let tiff = image.tiffRepresentation,
                  let png = NSBitmapImageRep(data:tiff)?.representation(using:.png,properties:[:]) else { throw StorageError(description:"Image unavailable.") }
            result["png"] = png.base64EncodedString()
            if visual.kind != "Image" { result["svg"] = bytes.base64EncodedString() }
            return result
        }
        if p.action == "stop" {
            guard let session = p.session else { throw StorageError(description:"Missing voice session.") }
            if owns { voiceFailed("Voice off") }
            if let restoreError { throw StorageError(description:restoreError) }
            // End can arrive before an in-flight Start. Retain its UUID across
            // daemon restarts, and acknowledge only after the rejection is saved.
            if library.endedPhoneSessions == nil { library.endedPhoneSessions = [] }
            library.endedPhoneSessions?.insert(session)
            try FileManager.default.createDirectory(at: saveURL.deletingLastPathComponent(), withIntermediateDirectories:true, attributes:[.posixPermissions:0o700])
            try writeLibrary()
            return [:]
        }
        if p.action == "allow" || p.action == "decline" {
            guard p.chat == selected, approvalSheet != nil, let id = approvals.first?.0, p.text == id else {
                return ["chat":selected.uuidString, "stale":true]
            }
            if let alert = approvalSheet, alert.window.sheetParent != nil {
                window.endSheet(alert.window, returnCode:p.action == "allow" ? .alertSecondButtonReturn : .alertFirstButtonReturn)
            } else { resolveApproval(id, allow:p.action == "allow") }
            return [:]
        }
        // A retry may arrive after the answer started, another chat opened, or a relaunch.
        // The receipt lives in the saved user message, so a lost HTTP reply cannot duplicate it.
        if p.action == "send" || p.action == "queue", let id = p.message, let target = p.chat {
            let stored = target == selected ? nil : try? readChat(target).saved
            let pending = target == selected ? queuedMessages + cancelledMessages : (stored?.queuedMessages ?? []) + (stored?.cancelledMessages ?? [])
            if let accepted = pending.first(where: { $0.id == id }) {
                guard accepted.text == p.text, (accepted.files ?? []).map(\.id) == (p.files ?? []) else { throw StorageError(description: "Message ID reused with different contents.") }
                if target == selected, !save() { throw StorageError(description: status.stringValue) }
                return ["accepted":id.uuidString]
            }
            let saved = target == selected ? messages : stored?.messages ?? []
            if let accepted = saved.first(where: { $0.phoneID == id }) {
                guard accepted.text == p.text, (accepted.files ?? []).map(\.id) == (p.files ?? []) else { throw StorageError(description: "Message ID reused with different contents.") }
                if target == selected, !save() { throw StorageError(description: status.stringValue) }
                return ["accepted":id.uuidString]
            }
        }
        if p.chat == selected, restoreError == nil {
            if p.action == "cancel" {
                guard pauseID == nil, terminal == nil, let id = p.message, id == activeTurn else { return ["chat":selected.uuidString, "stale":true] }
                stopCurrentReply(); return ["chat":selected.uuidString]
            }
            if p.action == "cancel_queued", let id = p.message { guard cancelQueued(id) else { throw StorageError(description: status.stringValue) }; return ["chat":selected.uuidString, "cancelled":!messages.contains(where: { $0.phoneID == id })] }
            if p.action == "resume_queue" { resumeQueued(); return ["chat":selected.uuidString] }
            if p.action == "send" || p.action == "queue" {
                guard let text = p.text, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || p.files?.isEmpty == false else {
                    throw StorageError(description: "Add a message or attachment.")
                }
                let files = try attachmentFiles(p.files)
                if let orientation = p.orientation, orientation == "portrait" || orientation == "landscape" {
                    phoneOrientation = orientation
                }
                if pauseID != nil || terminal != nil || approvalSheet != nil || phase == .recording || !(acceptsTypedMessage || answering)
                    || !queuedMessages.isEmpty || (p.action == "queue" && answering && !turnDone) {
                    guard let id = p.message else { throw StorageError(description: "A queued message needs an ID.") }
                    if !library.chats.contains(where: { $0.id == selected }) {
                        library.chats.insert(Chat(id:selected,title:"New chat",workspace:directory?.lastPathComponent ?? modelName,updated:Date()),at:0)
                    }
                    queuedMessages.append(QueuedMessage(id: id, text: text, capture: nil, phone: true, files:files))
                    guard save() else { queuedMessages.removeLast(); throw StorageError(description: status.stringValue) }
                    updateComposerActions()
                    if !answering || turnDone { resumeQueued() }
                    return ["accepted":id.uuidString]
                }
                guard beginSession() else { throw StorageError(description: status.stringValue) }
                interruptPlayback()
                phonePresentation = true
                guard respond(text, phoneID: p.message, files:files) else { throw StorageError(description: status.stringValue) }
                return p.message.map { ["accepted":$0.uuidString] } ?? [:]
            }
        }
        if let restoreError { throw StorageError(description: restoreError) }
        guard p.chat == selected || p.action == "open" else { return ["chat":selected.uuidString, "stale":true] }
        switch p.action {
        case "start", "new", "open":
            if p.action == "start" {
                guard let session = p.session else { throw StorageError(description: "Missing voice session.") }
                if owns, let audio {
                    return ["chat":selected.uuidString, "duplex":audio.phoneDuplex, "inputAcknowledged":true, "inputBytes":ReviewAudio.phoneInputBytes]
                }
                // Dictation and CLI turns finish in their own context. The phone
                // keeps its start cancellable and retries without recording yet.
                guard pauseID == nil, terminal == nil else { return ["pending":true] }
                guard Transcription.available else { throw StorageError(description: "Install Hey Talk to enable local speech recognition on the Mac.") }
                guard beginSession() else { throw StorageError(description: status.stringValue) }
                let remote = ReviewAudio(); remote.conversation = true; remote.phoneSession = session
                phoneOrientation = p.orientation == "landscape" ? "landscape" : "portrait"
                remote.phoneDuplex = p.duplex == true
                remote.phoneKeepRecording = p.keepRecording == true
                remote.setHeadphoneOutput(!remote.phoneDuplex)
                remote.failed = { [weak self] message in self?.stop(message) }
                do { _ = try remote.listen(cli: cli, duplex: remote.phoneDuplex) } catch { remote.stop(); throw error }
                if recording != nil { endRecording("microphone handoff") }
                let previous = phase
                interruptPlayback(); heldReply = false
                audio?.stop()
                playbackPaused = false
                connect(remote)
                if previous == .decoding { state(.decoding, "Transcribing…") }
                else if previous == .thinking || (previous == .speaking && !turnDone) { state(.thinking, "Thinking…") }
                return ["chat":selected.uuidString, "duplex":remote.phoneDuplex, "inputAcknowledged":true, "inputBytes":ReviewAudio.phoneInputBytes]
            } else if p.action == "new" {
                guard selectDirectory(nil) else { throw StorageError(description: status.stringValue) }
            } else {
                guard let id = p.chat, library.chats.contains(where: { $0.id == id && $0.archived != true }) else { throw StorageError(description: "Chat not found.") }
                try openChat(id)
            }
        default:
            guard owns, pauseID == nil, terminal == nil else { return ["chat":selected.uuidString, "stale":true] }
            switch p.action {
            case "mute":
                if p.muted == nil || p.muted != micMuted { toggleMute() }
                return ["chat":selected.uuidString, "muted":micMuted]
            case "pause": togglePlayback()
            case "interrupt": listenForNextTurn()
            case "finish": if phase == .recording { endRecording("manual") }
            default: throw StorageError(description: "Action unavailable.")
            }
        }
        return ["chat":selected.uuidString]
    }
    private func failTerminal(_ message: String) {
        terminal?.event(["type":"turn.failed","error":["message":message]], final: true); terminal = nil
    }
    func effectiveSpeechVoice(_ id: UUID) -> String? {
        library.speechVoices?[id.uuidString] ?? library.speechVoice
    }
    func configureSpeech(_ request: Request) throws -> [String: Any] {
        if let restoreError { throw StorageError(description: restoreError) }
        let options = request.speech ?? Request.Speech()
        let global = options.global == true, id = request.chat_id ?? selected
        guard !global || request.chat_id == nil else { throw StorageError(description: "Choose a thread or --global, not both.") }
        guard global || id == selected || sessions?.chats[id] != nil || library.chats.contains(where: { $0.id == id }) else {
            throw StorageError(description: "Chat not found")
        }
        guard options.voice == nil || options.reset != true else { throw StorageError(description: "Choose voice or reset.") }
        let model = try ReaderVoice.configuration()
        if let voice = options.voice {
            let file = voice.hasPrefix("/") ? URL(fileURLWithPath: voice) : model.directory.appendingPathComponent(voice + ".safetensors")
            guard (voice.hasPrefix("/") || model.voices.contains(voice)), file.pathExtension == "safetensors",
                  FileManager.default.isReadableFile(atPath: file.path) else {
                throw StorageError(description: "Choose an installed voice or an absolute path to a compatible .safetensors voice on this Mac.")
            }
        }
        if options.voice != nil || options.reset == true {
            let previousVoice = library.speechVoice, previousVoices = library.speechVoices
            if global { library.speechVoice = options.voice }
            else {
                var voices = library.speechVoices ?? [:]
                voices[id.uuidString] = options.voice
                library.speechVoices = voices.isEmpty ? nil : voices
            }
            do {
                try FileManager.default.createDirectory(at: saveURL.deletingLastPathComponent(), withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
                try writeLibrary()
            } catch {
                library.speechVoice = previousVoice; library.speechVoices = previousVoices
                throw error
            }
        }
        return ["status":"ok", "scope":global ? "global" : "thread", "chat_id":global ? NSNull() : id.uuidString as Any,
                "voice":(global ? library.speechVoice : effectiveSpeechVoice(id)) ?? model.voice,
                "default_voice":library.speechVoice ?? model.voice,
                "source":global || library.speechVoices?[id.uuidString] == nil ? "global" : "thread",
                "engine":"pocket-tts", "model":model.name, "voices":model.voices,
                "fallback":"macOS system voice (only when no voice override is configured)"]
    }
    func handleChat(_ request: Request, _ reply: Reply) {
        do {
            if request.command == "chat_speech" {
                reply.send(try configureSpeech(request)); return
            }
            if request.command == "chat_sessions" {
                let active = sessions?.active ?? (sessionLock == nil ? [] : [self])
                reply.send(["status":"ok", "sessions":active.map { chat -> [String: Any] in
                    ["id":chat.selected.uuidString, "title":chat.window.title, "phase":chat.phase.rawValue,
                     "message":chat.voiceStatus["message"] ?? "", "source":chat.audio?.phoneSession != nil ? "phone" : chat.terminal != nil ? "cli" : "desktop",
                     "selected":chat.foreground]
                }]); return
            }
            if request.command == "chat_stop" {
                guard let id = request.chat_id,
                      let target = sessions?.chats[id] ?? (id == selected ? self : nil) else { throw StorageError(description: "Session not found.") }
                target.stop("Voice off")
                reply.send(["status":"ok", "chat":id.uuidString]); return
            }
            if request.command == "chat_phone", let p = request.phone {
                if p.action == "watch" { Self.watch(p, reply); return }
                reply.send(try (sessions?.phone(p) ?? phone(p)).merging(["status":"ok"]) { _, new in new }); return
            }
            if let restoreError { throw StorageError(description: restoreError) }
            if request.command == "chat_list" {
                let matching = library.chats.lazy.filter { ($0.archived == true) == (request.archived == true) }
                var rows: [[String:String]] = [], pastCursor = request.chat_id == nil
                var more = false
                for chat in matching {
                    if !pastCursor { pastCursor = chat.id == request.chat_id; continue }
                    if rows.count == Self.pageSize { more = true; break }
                    rows.append(["id":chat.id.uuidString,"title":chat.title,"workspace":chat.workspace,
                                 "phase":sessions?.chats[chat.id]?.phase.rawValue ?? "idle"])
                }
                guard pastCursor else { throw StorageError(description: "Page cursor no longer exists. List chats again.") }
                reply.send(["status":"ok", "chats":rows, "next":more ? rows.last!["id"]! as Any : NSNull()])
            } else if request.command == "chat_read" {
                guard let id = request.chat_id, library.chats.contains(where: { $0.id == id }) else {
                    throw StorageError(description: "Chat not found")
                }
                let turns = try id == selected ? messages : readChat(id).saved.messages
                reply.send(["status":"ok", "transcript":turns.map { $0.speaker + ": " + $0.text }.joined(separator: "\n\n")])
            } else if request.command == "chat_exec" {
                guard phase == .idle, pauseID == nil, terminal == nil, window.attachedSheet == nil else { throw StorageError(description: "A conversation is in progress.") }
                guard input.stringValue.isEmpty, pendingCapture == nil, selections.isEmpty else { throw StorageError(description: "Finish the desktop draft first.") }
                guard let question = request.question, !question.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { throw StorageError(description: "Missing message") }
                guard instructions?.isEmpty == false else { throw StorageError(description: "The conversation prompt is missing. Reinstall Hey Boss.") }
                if let id = request.chat_id {
                    guard let chat = library.chats.first(where: { $0.id == id }) else { throw StorageError(description: "Chat not found") }
                    guard chat.archived != true else { throw StorageError(description: "Restore the archived chat first.") }
                    let loaded = try readChat(id)
                    guard loaded.saved.directory == nil else { throw StorageError(description: "Only Sol conversations support chat send.") }
                    guard (loaded.saved.draftText ?? "").isEmpty, loaded.saved.pendingCapture == nil, (loaded.saved.selections ?? []).isEmpty else { throw StorageError(description: "Finish the desktop draft first.") }
                    if id != selected { try openChat(id, loaded) }
                } else {
                    guard selectDirectory(nil) else { throw StorageError(description: status.stringValue) }
                }
                let target = sessions?.current ?? self
                guard target.phase == .idle, target.beginSession() else { throw StorageError(description: "A conversation is in progress.") }
                target.historyScope.selectItem(at: 0); target.pageStart = 0
                target.terminal = reply
                target.phonePresentation = false
                reply.event(["type":"thread.started","thread_id":target.selected.uuidString])
                reply.event(["type":"turn.started"])
                target.respond(question)
            } else {
                try editChat(request.command, request.chat_id, request.title)
                reply.send(["status":"ok"])
            }
        } catch {
            if request.command == "chat_exec" { reply.event(["type":"turn.failed","error":["message":error.localizedDescription]], final: true) }
            else { reply.send(["status":"error","error":error.localizedDescription]) }
        }
    }
    private var recordingsURL: URL { saveURL.deletingLastPathComponent().appendingPathComponent("Recordings") }
    private var attachmentDirectory: URL { saveURL.deletingLastPathComponent().appending(path:"Attachments/" + selected.uuidString) }
    private func attachmentURL(_ file: ConversationFile) -> URL { attachmentDirectory.appending(path:file.id.uuidString).appendingPathComponent(file.name) }
    private var generatedFiles: [String:Data] = [:]
    private func takeGeneratedFiles() -> [ConversationFile] {
        defer { generatedFiles.removeAll() }
        return generatedFiles.keys.sorted().compactMap { path in
            let name = (path as NSString).lastPathComponent
            guard let bytes = generatedFiles[path], !name.isEmpty, name != ".", name != "..",
                  name.utf8.count <= 255, name.rangeOfCharacter(from:.controlCharacters) == nil else { return nil }
            let type = UTType(filenameExtension:(name as NSString).pathExtension)?.preferredMIMEType ?? "application/octet-stream"
            let file = ConversationFile(id:UUID(), name:name, type:type, size:bytes.count)
            do {
                let url = attachmentURL(file)
                try FileManager.default.createDirectory(at:url.deletingLastPathComponent(), withIntermediateDirectories:true, attributes:[.posixPermissions:0o700])
                try bytes.write(to:url, options:.atomic)
                return file
            } catch { status.stringValue = error.localizedDescription; return nil }
        }
    }
    private func attachmentFiles(_ ids: [UUID]?) throws -> [ConversationFile] {
        let ids = ids ?? []
        guard ids.count <= 5, Set(ids).count == ids.count else { throw StorageError(description:"Attach up to five files per message.") }
        return try ids.map { id in
            let file = try JSONDecoder().decode(ConversationFile.self,from:Data(contentsOf:attachmentDirectory.appendingPathComponent(id.uuidString + ".json")))
            guard file.id == id, FileManager.default.fileExists(atPath:attachmentURL(file).path) else { throw StorageError(description:"Upload this attachment again.") }
            return file
        }
    }
    private func messageContent(_ message: Message) -> String {
        let files = (message.files ?? []).map { file in
            if message.speaker == "Hey Boss" { return file.name }
            return file.name + ": " + attachmentURL(file).path
        }
        return message.content + (files.isEmpty ? "" : "\n\nAttachments:\n" + files.joined(separator:"\n"))
    }
    @objc private func openAttachment(_ button: NSButton) {
        if let url = button.cell?.representedObject as? URL {
            if ["falstad", "circuit"].contains(url.pathExtension.lowercased()) { QuickFilePreview.open(url) }
            else { NSWorkspace.shared.open(url) }
        }
    }
    @objc private func showRecordings() {
        do {
            try FileManager.default.createDirectory(at: recordingsURL, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            NSWorkspace.shared.open(recordingsURL)
        } catch { status.isHidden = false; status.stringValue = error.localizedDescription }
    }
    func refreshScope() {
        let menu = NSMenu()
        menu.addItem(withTitle: "Conversation settings", action: nil, keyEquivalent: "")
        if directory == nil {
            let item = menu.addItem(withTitle: "Model · " + modelName, action: nil, keyEquivalent: "")
            let models = NSMenu()
            models.autoenablesItems = false
            for option in Self.models {
                let choice = models.addItem(withTitle: option.name, action: #selector(changeModel(_:)), keyEquivalent: "")
                choice.target = self; choice.representedObject = option.id
                choice.state = model == option.id ? .on : .off
                choice.isEnabled = canSelectModel
            }
            item.submenu = models
        } else {
            menu.addItem(withTitle: directory!.lastPathComponent, action: nil, keyEquivalent: "").state = .on
        }
        menu.addItem(.separator())
        menu.addItem(withTitle: "New Conversation", action: #selector(newLocal), keyEquivalent: "").target = self
        menu.addItem(withTitle: "New Conversation in Folder…", action: #selector(chooseFolder), keyEquivalent: "").target = self
        menu.addItem(.separator())
        menu.addItem(withTitle: "Show Voice Recordings", action: #selector(showRecordings), keyEquivalent: "").target = self
        settings.menu = menu
        headline.stringValue = directory == nil ? "Start a conversation" : "Work with Codex"
        hint.stringValue = directory == nil ? "Talk with \(modelName). Type a message or turn on voice." : "Run commands, edit files, and use tools\nwith your configured Codex account."
        input.placeholderString = directory == nil ? "Message Hey Boss…" : "Message Codex…"
    }
    @objc private func changeModel(_ item: NSMenuItem) {
        guard let model = item.representedObject as? String else { return }
        do { try selectModel(model) }
        catch { status.isHidden = false; status.stringValue = error.localizedDescription }
    }
    private func selectModel(_ value: String) throws {
        guard directory == nil, Self.models.contains(where: { $0.id == value }) else { throw StorageError(description: "Unknown conversation model.") }
        guard restoreError == nil else { throw StorageError(description: restoreError!) }
        guard canSelectModel else { throw StorageError(description: "Finish the current turn to change models.") }
        let previous = model
        model = value
        if !library.chats.contains(where: { $0.id == selected }) {
            library.chats.insert(Chat(id:selected,title:"New chat",workspace:modelName,updated:Date()),at:0)
        }
        guard save() else { model = previous; throw StorageError(description: status.stringValue) }
        phoneRevision += 1; refreshScope(); refreshHistory()
    }
    private var canSelectModel: Bool { directory == nil && restoreError == nil && (phase == .idle || phase == .listening) && pauseID == nil && terminal == nil }
    @objc func newConversation() { selectDirectory(directory) }
    @objc func newLocal() { selectDirectory(nil) }
    @objc func chooseFolder() {
        let picker = NSOpenPanel(); picker.canChooseFiles = false; picker.canChooseDirectories = true; picker.prompt = "Use Folder"
        picker.message = "Codex will receive your messages and can use tools in this folder."
        picker.beginSheetModal(for: window) { [weak self] result in
            if result == .OK, let url = picker.url { self?.selectDirectory(url) }
        }
    }
    @discardableResult func selectDirectory(_ url: URL?, capture: Capture? = nil) -> Bool {
        if let sessions {
            do { try sessions.select(nil, folder: url, capture: capture); return true }
            catch { status.isHidden = false; status.stringValue = error.localizedDescription; return false }
        }
        stop("Ready")
        if !messages.isEmpty && !save() { return false }
        if let sheet = window.attachedSheet { window.endSheet(sheet) }
        selected = UUID(); refreshHistory(); restoreError = nil; thread = nil; directory = url; clearTurns(); input.stringValue = ""; refreshScope()
        pendingCapture = capture
        state(.idle, "Voice off"); window.makeFirstResponder(input)
        return save()
    }
    func clearTurns() {
        phoneHistory = UUID()
        phoneOrientation = "portrait"
        model = "poe/Gemini-4-Neon"
        t3Thread = nil; t3LastUpdate = nil; t3Pending = nil; t3Processing = nil
        firstRendered = 0
        for row in turns.arrangedSubviews { row.removeFromSuperview() }
        interruptedAfter = nil
        slideState = nil; visualIndex = VisualIndex(); cueError = nil; restoredDeck = nil
        selections = []; checkpoint = nil; visuals.removeAll(); pendingVisuals.removeAll(); media = ConversationMediaView()
        queuedMessages.removeAll(); cancelledMessages.removeAll(); queuePaused = false
        rows.removeAll(); messages.removeAll(); details.removeAll(); tools.removeAll(); activities.removeAll(); pendingCapture = nil
    }
    func state(_ next: Phase, _ message: String) {
        let changed = phase != next
        if changed {
            ReviewAudio.log.notice("Chat \(self.selected.uuidString, privacy: .public): \(String(describing: self.phase), privacy: .public) → \(String(describing: next), privacy: .public)")
        }
        if next != .speaking || playbackPaused { caption.orderOut(nil) }
        if next == .idle { sessionLock = nil }
        phase = next; status.stringValue = playbackPaused ? "Paused" : micMuted && (next == .listening || next == .recording) ? "Listening paused" : message
        if let choices = settings.menu.items.first(where: { $0.submenu != nil })?.submenu {
            for choice in choices.items { choice.isEnabled = canSelectModel }
        }
        if next == .listening, t3Thread != nil {
            watchT3()
            DispatchQueue.main.async { [weak self] in self?.deliverT3Update() }
        }
        meter.show(next, microphone: audio?.stopped == false, processing: voiceProcessing, paused: playbackPaused, muted: micMuted)
        let voiceAction = voiceStatus["action"] as! String
        meter.isEnabled = true
        status.isHidden = next != .idle || ["Ready", "Voice off", "Microphone off", "Reply stopped"].contains(message)
        meter.toolTip = status.stringValue + " · " + voiceAction
        meter.setAccessibilityLabel(voiceAction)
        meter.setAccessibilityValue(status.stringValue)
        updateComposerActions()
        DispatchQueue.main.async { [weak self] in self?.deliverDelegateResults() }
        if changed && (next == .idle || next == .listening) {
            DispatchQueue.main.async { [weak self] in self?.drainQueue() }
        }
        welcome.isHidden = !turns.arrangedSubviews.isEmpty || next != .idle
        if next == .idle { sessions?.retire(self) }
    }
    private var voiceProcessing: Bool {
        pauseID == nil && approvalSheet == nil && !playbackPaused &&
            ([.starting, .decoding, .thinking].contains(phase) || (heldReply && !turnDone))
    }
    var voiceStatus: [String: Any] {
        if pauseID != nil {
            return ["active": false, "phase": "paused", "microphone": false, "message": "Conversation paused", "detail": "Conversation paused", "action": "Paused", "interrupt": false]
        }
        let action = approvalSheet != nil ? "Open chat" : phase == .idle ? "Start voice" : phase == .recording ? "Send voice message" : audio != nil || [.starting, .listening, .decoding].contains(phase) ? "Stop voice" : "Stop reply"
        let label: String
        switch phase {
        case .idle: label = "Voice off"
        case .starting: label = "Starting…"
        case .listening: label = micMuted ? "Listening paused" : "Listening"
        case .recording: label = micMuted ? "Listening paused" : "Recording"
        case .decoding: label = "Transcribing…"
        case .thinking: label = "Thinking…"
        case .speaking: label = playbackPaused ? "Paused" : "Speaking"
        }
        var result: [String: Any] = ["active": window.isKeyWindow || phase != .idle, "phase": phase.rawValue,
                "microphone": !micMuted && (phase == .starting || (audio != nil && audio?.stopped == false)),
                "processing": voiceProcessing,
                "approval": approvalSheet != nil,
                "message": approvalSheet == nil ? (playbackPaused ? "Paused" : label) : "Needs approval", "detail": status.stringValue, "action": action, "interrupt": canListenNext && approvalSheet == nil]
        if restoreError == nil, !micMuted, audio != nil {
            result["selection_chat"] = selected.uuidString
        }
        if canPauseListening { result["listeningPaused"] = micMuted }
        if canPausePlayback { result["playbackPaused"] = playbackPaused }
        return result
    }
    private var canPauseListening: Bool {
        pauseID == nil && audio?.stopped == false && (phase == .listening || phase == .recording)
    }
    private var canPausePlayback: Bool {
        pauseID == nil && approvalSheet == nil && audio?.stopped == false && answering
    }
    func setListeningPaused(_ paused: Bool, source: String = "Hey Boss") {
        guard canPauseListening, micMuted != paused else { return }
        audio?.muteInput(paused)
        if paused && heldReply {
            // Muting abandons an unfinished interruption, not the assistant's reply.
            // No more microphone frames will arrive to end it on their own.
            discardPendingSpeech()
            do { try audio?.resetInput(cli: cli) }
            catch { voiceFailed("Microphone stream interrupted."); return }
            heldReply = false
            audio?.resume()
            state(reading ? .speaking : .thinking, reading ? "Speaking" : "Thinking…")
            playNext()
        } else { state(phase, phase == .recording ? "Recording" : "Listening") }
        showControlToast?(source, paused ? "Listening paused" : "Listening resumed", paused ? "pause.fill" : "play.fill", muteMic)
    }
    private func publishVoiceStatus() {
        guard foreground, ["local.hey-boss.desktop", "local.hey-boss.chats"].contains(Bundle.main.bundleIdentifier ?? "") else { return }
        DistributedNotificationCenter.default().postNotificationName(.init("local.hey-boss.conversation"), object: "local.hey-boss.desktop", userInfo: voiceStatus, deliverImmediately: true)
    }
    func windowDidBecomeKey(_ notification: Notification) {
        publishVoiceStatus()
        onMain { [weak self] in
            guard let self, self.pauseID == nil, self.window.isKeyWindow, self.audio == nil, self.standby == nil,
                  AVCaptureDevice.authorizationStatus(for: .audio) == .authorized else { return }
            let mic = ReviewAudio()
            mic.conversation = true
            mic.inputSince.withLock { $0 = .max }
            self.standby = mic
            mic.failed = { [weak self, weak mic] _ in
                if let self, let mic, self.standby === mic { self.releaseStandby() }
            }
            do { try mic.start(cli: self.cli) {} } catch {
                ReviewAudio.log.notice("Foreground microphone unavailable: \(error.localizedDescription, privacy: .public)")
                self.releaseStandby()
            }
        }
    }
    private func releaseStandby() { standby?.stop(); standby = nil }
    func windowDidResignKey(_ notification: Notification) {
        releaseStandby()
        publishVoiceStatus()
    }
    func beginSession() -> Bool {
        if let restoreError { state(.idle, restoreError); return false }
        guard sessionLock == nil else { return true }
        let folder = saveURL.deletingLastPathComponent()
        do {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            let fd = open(folder.appendingPathComponent("upgrade.lock").path, O_CREAT | O_RDWR | O_CLOEXEC, 0o600)
            guard fd >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
            let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
            guard flock(fd, LOCK_SH | LOCK_NB) == 0 else { state(.idle, "Hey Boss is updating. Try again in a moment."); return false }
            sessionLock = handle
            return true
        } catch { state(.idle, error.localizedDescription); return false }
    }
    private var answering: Bool { phase == .thinking || phase == .speaking }
    private var activeTurn: UUID? { didSet { phoneChanged() } }
    private var turnAccepted = false
    private var canListenNext: Bool {
        pauseID == nil && audio != nil && answering && (turnDone || directory == nil || turnAccepted || messageLabel != nil || lastMessage?.isEmpty == false)
    }
    private var acceptsTypedMessage: Bool { phase == .idle || phase == .listening || phase == .recording || (turnDone && answering) }
    @objc private func updateBackgroundEscape() {
        // In the transcript, sendEvent lets sheets and input methods handle Escape first.
        guard foreground, phase != .idle, audio?.phoneSession == nil, pauseID == nil, !window.isKeyWindow, window.attachedSheet?.isKeyWindow != true else {
            backgroundEscape = nil; return
        }
        if backgroundEscape == nil {
            backgroundEscape = GlobalShortcut(key: kVK_Escape, modifiers: 0, signature: 0x48424345) { [weak self] in
                guard let self else { return }
                self.stop(self.audio == nil ? "Reply stopped" : "Voice off")
            }
        }
    }
    private var blockingPhoneDraft = false
    private func updateComposerActions() {
        phoneChanged()
        let draft = !input.stringValue.isEmpty || pendingCapture != nil || !selections.isEmpty
        if draft != blockingPhoneDraft {
            blockingPhoneDraft = draft
            if sessions != nil && !draft {
                for watch in Self.phoneWatches where watch.chat != selected { watch.changed("list") }
            }
        }
        updateBackgroundEscape()
        updateWaiting()
        meter.show(phase, microphone: audio?.stopped == false, processing: voiceProcessing, paused: playbackPaused, muted: micMuted)
        meter.isEnabled = pauseID == nil && (phase == .idle || phase == .starting || phase == .recording)
        endVoice.isHidden = pauseID != nil || (audio == nil && phase != .starting)
        muteMic.isHidden = pauseID != nil || audio == nil || audio?.stopped == true || phase == .starting
        let action = canPauseListening ? (micMuted ? "Resume listening" : "Pause listening") : (micMuted ? "Unmute microphone" : "Mute microphone")
        let symbol = micMuted ? "mic.slash.fill" : "mic.slash"
        muteMic.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)
        muteMic.toolTip = action; muteMic.setAccessibilityLabel(action)
        muteMic.contentTintColor = micMuted ? .systemOrange : .secondaryLabelColor
        pauseReply.isHidden = !canPausePlayback && !canResumeHeldReply
        let playbackAction = playbackPaused || canResumeHeldReply ? "Resume reply" : "Pause reply"
        pauseReply.image = NSImage(systemSymbolName: playbackPaused || canResumeHeldReply ? "play.fill" : "pause.fill", accessibilityDescription: nil)
        pauseReply.toolTip = playbackAction; pauseReply.setAccessibilityLabel(playbackAction)
        send.isEnabled = pauseID == nil && restoreError == nil && terminal == nil && (acceptsTypedMessage || answering) && !input.stringValue.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        send.toolTip = answering && !turnDone ? "Send follow-up after the current tool · Option-click to queue" : phase == .recording ? "Send typed message instead of recording" : "Send message"
        stopReply.isHidden = !answering && !heldReply && approvalSheet == nil
        queueMenu.isHidden = queuedMessages.isEmpty
        queueMenu.removeAllItems(); queueMenu.addItem(withTitle: "\(queuedMessages.count)")
        queueMenu.item(at: 0)?.image = NSImage(systemSymbolName: "square.stack", accessibilityDescription: nil)
        queueMenu.setAccessibilityLabel("\(queuedMessages.count) queued messages"); queueMenu.toolTip = "Queued messages"
        if queuePaused && !queuedMessages.isEmpty {
            let item = NSMenuItem(title: "Resume queue", action: #selector(resumeQueued), keyEquivalent: "")
            item.target = self; queueMenu.menu?.addItem(item)
        }
        for queued in queuedMessages {
            let item = NSMenuItem(title: "Cancel: " + String(queued.text.prefix(80)), action: #selector(removeQueued(_:)), keyEquivalent: "")
            item.target = self; item.representedObject = queued.id.uuidString; queueMenu.menu?.addItem(item)
        }
        send.setAccessibilityLabel(send.toolTip)
        listenNext.isHidden = !canListenNext
        listenNext.title = ""
        listenNext.image = NSImage(systemSymbolName: "mic.fill", accessibilityDescription: nil)
        listenNext.imagePosition = .imageOnly
        listenNext.toolTip = "Pause the reply and speak"
        listenNext.setAccessibilityLabel("Speak now")
        publishVoiceStatus()
    }
    @objc func togglePlayback() {
        if canResumeHeldReply {
            heldReply = false; audio?.resume()
            state(reading ? .speaking : .thinking, reading ? "Speaking" : "Thinking…")
            playNext(); return
        }
        setPlaybackPaused(!playbackPaused)
    }
    private var canResumeHeldReply: Bool { heldReply && phase == .listening && pauseID == nil && approvalSheet == nil && audio?.stopped == false }
    @objc private func stopVoice() { stop("Voice off") }
    func setPlaybackPaused(_ paused: Bool, source: String = "Hey Boss") {
        guard let audio, canPausePlayback, playbackPaused != paused else { return }
        playbackPaused = paused
        if playbackPaused { audio.pause(); state(phase, "Paused") }
        else { audio.resume(); state(phase, phase == .speaking ? "Speaking" : "Thinking…"); playNext() }
        showControlToast?(source, playbackPaused ? "Reply paused" : "Reply resumed", playbackPaused ? "pause.fill" : "play.fill", pauseReply)
    }
    @objc func toggleMute() {
        guard let audio, !audio.stopped, phase != .starting else { return }
        if phase == .listening || phase == .recording { setListeningPaused(!micMuted); return }
        audio.muteInput(!micMuted)
        updateComposerActions()
    }
    @objc func listenForNextTurn() {
        guard canListenNext else { return }
        playbackPaused = false
        audio?.muteInput(false)
        audio?.pause(); heldReply = true
        state(.listening, "Listening")
    }
    @objc func sendTyped() {
        guard pauseID == nil, restoreError == nil, terminal == nil, acceptsTypedMessage || answering else { return }
        let text = input.stringValue
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, beginSession() else { return }
        if NSApp.currentEvent?.modifierFlags.contains(.option) == true, answering && !turnDone || !queuedMessages.isEmpty {
            let queued = QueuedMessage(id: UUID(), text: Self.referencedTranscript(text, ends: [], selections: selections), capture: pendingCapture)
            queuedMessages.append(queued)
            let oldCapture = pendingCapture, oldSelections = selections
            input.stringValue = ""; pendingCapture = nil; selections = []
            guard save() else { queuedMessages.removeLast(); input.stringValue = text; pendingCapture = oldCapture; selections = oldSelections; return }
            updateComposerActions()
            if !answering || turnDone { resumeQueued() }
            return
        }
        if phase == .recording { discardPendingSpeech() }
        interruptPlayback()
        phonePresentation = false
        input.stringValue = ""; respond(text)
    }
    @objc func stopCurrentReply() {
        queuePaused = true
        interruptPlayback(); heldReply = false
        cancelTurn()
        turnDone = true
        save(); state(audio == nil ? .idle : .listening, "Reply stopped")
    }
    @objc private func removeQueued(_ sender: NSMenuItem) {
        guard let raw = sender.representedObject as? String, let id = UUID(uuidString: raw) else { return }
        cancelQueued(id)
    }
    @discardableResult private func cancelQueued(_ id: UUID) -> Bool {
        guard let item = queuedMessages.first(where: { $0.id == id }) else { return true }
        let previous = queuedMessages
        queuedMessages.removeAll { $0.id == id }; cancelledMessages.append(item)
        guard save() else { queuedMessages = previous; cancelledMessages.removeLast(); return false }
        updateComposerActions(); return true
    }
    @objc private func resumeQueued() {
        queuePaused = false
        guard save() else { queuePaused = true; return }
        drainQueue()
    }
    private func drainQueue() {
        guard !queuePaused, pauseID == nil, restoreError == nil, terminal == nil, approvalSheet == nil,
              acceptsTypedMessage, phase != .recording, let next = queuedMessages.first,
              next.phone == true || (input.stringValue.isEmpty && pendingCapture == nil && selections.isEmpty),
              beginSession() else { return }
        interruptPlayback()
        queuedMessages.removeFirst()
        if next.phone != true { pendingCapture = next.capture }
        phonePresentation = next.phone == true
        // respond saves the receipt and removal in the same chat checkpoint.
        if !respond(next.text, phoneID: next.id, files:next.files ?? []) {
            if !messages.contains(where: { $0.phoneID == next.id }) { queuedMessages.insert(next, at: 0) }
            queuePaused = true; save()
        }
        updateComposerActions()
    }
    private func interruptPlayback() {
        playbackGeneration += 1
        speech.removeAll()
        audio?.stopPlayback()
        if reading || heldReply || playbackPaused {
            playbackPaused = false
            if let (field, _) = lit { highlight(field, nil) }
            speech.removeAll(); reading = false
        }
        if (answering || heldReply), audio != nil {
            let partial = (playingPassage as NSString).substring(to: playingThrough)
            let spoken = (playedPassages + [partial]).filter { !$0.isEmpty }.joined(separator: " ")
            interruptedAfter = PlaybackInterruption(spoken: spoken,
                unconfirmedUserTurn: interruptionUserTurn ?? (turnDone || turnAccepted ? nil : messages.last(where: { $0.speaker == "You" })?.content),
                unfinishedReply: !turnDone && !stream.isEmpty ? stream : nil)
            save()
        }
    }
    func controlTextDidChange(_ notification: Notification) {
        if (input.currentEditor() as? NSTextView)?.hasMarkedText() == true { return }
        input.validateEditing(); input.invalidateIntrinsicContentSize()
        updateComposerActions()
    }
    @objc func toggle() {
        guard pauseID == nil else { return }
        if phase == .recording { if recording?.isEmpty == false { endRecording("manual") }; return }
        guard phase == .idle else { stop("Voice off"); return }
        guard beginSession() else { return }
        openVoiceInput()
    }
    private func openVoiceInput() {
        state(.starting, "Starting…")
        window.displayIfNeeded()
        guard Transcription.available else { state(.idle, "Install Hey Talk to enable local speech recognition."); return }
        if let mic = standby, mic.engine.isRunning {
            standby = nil
            mic.failed = { [weak self] in self?.voiceFailed($0) }
            mic.inputSince.withLock { $0 = mach_absolute_time() }
            connect(mic)
            return
        }
        releaseStandby()
        let audio = ReviewAudio(); audio.conversation = true; self.audio = audio
        state(.starting, "Opening microphone…")
        AVCaptureDevice.requestAccess(for: .audio) { [weak self, weak audio] granted in onMain {
            guard let self, let audio, self.audio === audio else { return }
            guard granted else { self.stop("Allow Hey Boss in Privacy & Security → Microphone."); return }
            audio.failed = { [weak self] in self?.voiceFailed($0) }
            do { try audio.start(cli: self.cli) { [weak self, weak audio] in
                if let self, let audio, self.audio === audio { self.connect(audio) }
            } } catch { self.stop(error.localizedDescription) }
        } }
    }
    func voiceFailed(_ message: String) {
        guard let audio else { return }
        if phase == .decoding || (phase == .recording && recording?.isEmpty == false) {
            audio.stop()
            if phase == .recording { endRecording("microphone disconnected") }
            self.audio = nil
            state(.decoding, "Microphone off · Finishing transcription…")
        } else if answering || heldReply {
            interruptPlayback(); audio.stop(); self.audio = nil
            heldReply = false
            if !turnDone { publish(final: false) }
            state(turnDone ? .idle : .thinking, turnDone ? message : "Microphone off · Reply continuing on screen…")
        } else { audio.stop(); self.audio = nil; state(.idle, message) }
    }
    func connect(_ audio: ReviewAudio) {
        releaseStandby()
        self.audio = audio
        phonePresentation = audio.phoneSession != nil
        if phonePresentation { dismissMediaPanel(); caption.orderOut(nil) }
        audio.failed = { [weak self] message in self?.voiceFailed(message) }
        ReviewAudio.log.notice("Chat \(self.selected.uuidString, privacy: .public): active microphone; headphones=\(audio.headphoneOutput)")
        audio.recordConversation(ConversationRecording(root: recordingsURL, chat: selected))
        transcription.warm()
        audio.prepareVoice(effectiveSpeechVoice(selected))
        audio.playbackStarted = { [weak self] in guard let self, !self.heldReply else { return }; self.state(.speaking, "Speaking") }
        audio.event = { [weak self] in self?.receive($0) }
        state(.listening, "Listening")
    }
    func receive(_ event: ReviewAudio.Event) {
        guard pauseID == nil, audio != nil, !micMuted, !playbackPaused else { return }
        switch event {
        case .candidate where phase == .speaking && reading && !heldReply:
            audio?.anticipateSpeech()
        case .candidate where heldReply && phase == .recording && !interruptionAcknowledged:
            // The detector sends one marker per 160 ms of continued speech.
            // Count live voice only, never preroll, a network delay or silence.
            sustainedSpeech += 1
            if sustainedSpeech == 2 { audio?.pause() }
        case .began where phase == .listening || phase == .decoding || answering:
            phonePresentation = audio?.phoneSession != nil
            if answering {
                // Acceptance can arrive while recognition runs; retain the context at speech onset.
                if !heldReply { interruptionUserTurn = turnDone || turnAccepted ? nil : messages.last(where: { $0.speaker == "You" })?.content }
                interruptionPassage = reading ? playingPassage : ""
                interruptionAcknowledged = false
                sustainedSpeech = 0
                heldReply = true
                if Self.canAcknowledge(interruptionPassage) { audio?.duck(true) }
                else { audio?.pause() }
            }
            // The detector sends the buffered opening frames immediately after began.
            ConversationPronunciation.transcribing(selected, true)
            previewID = UUID(); previewText = ""; previewPending = false; previewAt = 0
            recording = Data(); state(.recording, "Pause or click the voice bubble to send · Esc to cancel")
        case .pcm(let pcm) where phase == .recording:
            recording!.append(pcm); meter.capture(pcm)
            previewRecording()
            if recording!.count >= 32000 * 120 { endRecording("duration limit") }
        case .ended where phase == .recording: endRecording("pause")
        default: break
        }
    }
    private func previewRecording() {
        guard let id = previewID, let recording, recording.count >= 16000,
              transcriptionID == nil, !previewPending,
              ProcessInfo.processInfo.systemUptime - previewAt >= 0.5,
              let samples = try? PCMFrame.samples(int16: recording) else { return }
        previewPending = true; previewAt = ProcessInfo.processInfo.systemUptime
        // Preview and final text run through the same worker and decoder.
        transcription.transcribe(samples) { [weak self] result in onMain {
            guard let self, self.previewID == id else { return }
            self.previewPending = false
            guard case .success(let (transcript, _)) = result else { return }
            self.previewText = transcript.text
            guard self.heldReply, !transcript.text.isEmpty else { return }
            self.interruptionAcknowledged = Self.acknowledgment(transcript.text, during: self.interruptionPassage)
            if self.interruptionAcknowledged { self.audio?.duck(false); self.audio?.resume(); self.playNext() }
            else { self.audio?.pause() }
        } }
    }
    private func endRecording(_ reason: String) {
        guard let samples = recording else { return }
        ReviewAudio.log.notice("Chat \(self.selected.uuidString, privacy: .public): end=\(reason, privacy: .public) audioMs=\(samples.count / 32)")
        previewID = nil
        recording = nil; state(.decoding, reason == "duration limit" ? "Two-minute limit reached · Transcribing…" : "Transcribing…")
        let start = Date().timeIntervalSince1970 - Double(samples.count) / 32000
        let clip = ConversationPronunciation.retain(samples, chat: selected, start: start)
        recordedClips.append((samples, start, clip))
        transcribeNext()
    }
    private func transcribeNext() {
        guard transcriptionID == nil else { return }
        guard !recordedClips.isEmpty else {
            guard recording == nil else { return }
            ConversationPronunciation.transcribing(selected, false)
            let ends = wordEnds; wordEnds.removeAll()
            let text = transcripts.joined(separator: "\n")
            transcripts.removeAll()
            if heldReply, let audio {
                if !audio.stopped && (text.isEmpty || Self.acknowledgment(text, during: interruptionPassage)) {
                    heldReply = false
                    ReviewAudio.log.notice("Chat \(self.selected.uuidString, privacy: .public): interruption did not take the floor; resuming reply")
                    if playbackPaused { state(.speaking, "Paused") }
                    else {
                        state(reading ? .speaking : .thinking, reading ? "Speaking" : "Thinking…")
                        audio.resume(); playNext()
                    }
                    return
                }
                interruptPlayback()
                heldReply = false
                if !turnDone { cancelTurn(preserveDelegates: true) }
            }
            if audio?.stopped == true { self.audio = nil }
            if text.isEmpty {
                if audio == nil, process != nil, !turnDone { state(.thinking, "Thinking…") }
                else { state(audio == nil ? .idle : .listening, audio == nil ? "Microphone off" : "Listening") }
            }
            else { respond(text, ends: ends) }
            return
        }
        let (samples, start, clip) = recordedClips.removeFirst(), id = UUID()
        pronunciationRecording = clip
        let chat = selected
        transcriptionID = id
        var times: [(TimeInterval, Int)] = []
        let finish: (Result<Transcript, Error>) -> Void = { [weak self] result in
            guard let self, self.transcriptionID == id else { return }
            self.transcriptionID = nil; self.pronunciationRecording = nil
            if self.recording == nil { self.previewText = "" }
            switch result {
            case .success(let transcript): ConversationPronunciation.finish(clip, chat: chat, transcript: transcript.text, status: "complete", recognition: transcript)
            case .failure: ConversationPronunciation.finish(clip, chat: chat, transcript: nil, status: "failed")
            }
            self.timeout?.invalidate(); self.timeout = nil
            switch result {
            case .failure(let error):
                let failure = error as NSError
                ReviewAudio.log.notice("Chat \(self.selected.uuidString, privacy: .public): transcription failed \(failure.domain, privacy: .public) \(failure.code)")
                self.append(error.localizedDescription, from: "Conversation")
            case .success(let transcript):
                let text = transcript.text
                ReviewAudio.log.notice("Chat \(self.selected.uuidString, privacy: .public): transcriptChars=\(text.count)")
                let words = text.trimmingCharacters(in: .whitespacesAndNewlines)
                if !words.isEmpty {
                    let lead = (text as NSString).range(of: words).location
                    let offset = self.transcripts.reduce(0) { $0 + $1.utf16.count + 1 }
                    self.wordEnds += times.map { (start + $0.0, offset + min(words.utf16.count, max(0, $0.1 - lead))) }
                    if times.isEmpty { self.wordEnds.append((start + Double(samples.count) / 32000, offset + words.utf16.count)) }
                    self.transcripts.append(words)
                }
            }
            self.transcribeNext()
        }
        timeout = Timer.scheduledTimer(withTimeInterval: 25, repeats: false) { [weak self] _ in
            guard let self, self.transcriptionID == id else { return }
            self.transcription.cancel()
            finish(.failure(StorageError(description: "Dictation timed out.")))
        }
        do {
            transcription.transcribe(try PCMFrame.samples(int16: samples)) { result in onMain {
                finish(result.map { transcript, _ in
                    // Native word ends include the following pause. Place a selection
                    // after the word already being spoken, not before that silent gap.
                    times = transcript.words.map { ($0.start, $0.offset) }
                    return transcript
                })
            } }
        } catch { finish(.failure(error)) }
    }
    // A short assent is a real answer to a question. Only resume when it overlaps
    // an explanation; any additional words (including a correction) take the floor.
    static func acknowledgment(_ text: String, during passage: String) -> Bool {
        let words = text.lowercased().split(whereSeparator: { !$0.isLetter }).joined(separator: " ")
        guard ["mm hmm", "mhm", "mmhmm", "uh huh", "yeah", "yeah exactly", "exactly", "yep", "right", "okay", "ok"].contains(words) else { return false }
        return canAcknowledge(passage)
    }
    private static func canAcknowledge(_ passage: String) -> Bool {
        guard !passage.isEmpty, !passage.contains("?") else { return false }
        let opening = passage.lowercased().split(whereSeparator: { !$0.isLetter }).prefix(3).joined(separator: " ") + " "
        return !["what", "which", "who", "where", "when", "why", "how",
                 "do you", "did you", "are you", "would you", "could you", "can you", "can i", "should i", "should we", "shall i", "want me",
                 "is that", "does that", "let me know", "tell me", "please confirm"].contains { opening.hasPrefix($0 + " ") }
    }
    func append(_ text: String, from speaker: String, capture: Capture? = nil, files: [ConversationFile] = []) {
        messages.append(Message(text: text, speaker: speaker, capture: capture, files:files.isEmpty ? nil : files))
        rows.append(renderMessage(messages.count - 1))
    }
    private func placeTurn(_ view: NSView) {
        if let index = insertion {
            turns.insertArrangedSubview(view, at: index); insertion = index + 1
        } else if let index = turns.arrangedSubviews.firstIndex(where: { $0 === waiting }) {
            turns.insertArrangedSubview(view, at: index)
        } else { turns.addArrangedSubview(view) }
    }
    private func updateWaiting() {
        let visible = phase == .thinking && !turnDone && messageLabel == nil && lastMessage == nil
        if visible, waiting.superview == nil {
            let follow = atEndOfChat
            turns.addArrangedSubview(waiting)
            if follow { revealLatest() }
        } else if !visible { waiting.removeFromSuperview() }
    }
    private func renderMessage(_ index: Int) -> ConversationText {
        let message = messages[index], text = message.text, speaker = message.speaker, capture = message.capture
        let mine = speaker == "You"
        let follow = insertion == nil && (mine || atEndOfChat)
        let row = NSView(), card = NSBox()
        row.isHidden = text.isEmpty && message.files?.isEmpty == false
        card.boxType = .custom; card.cornerRadius = 12; card.borderWidth = 0
        card.fillColor = mine ? .controlAccentColor.withAlphaComponent(0.11) : .clear
        let label = ConversationText(wrappingLabelWithString: text); label.isSelectable = true
        label.setAccessibilityLabel(speaker)
        label.font = .systemFont(ofSize: 15); label.setContentCompressionResistancePriority(.required, for: .vertical)
        if !mine {
            label.allowsEditingTextAttributes = true
            label.attributedStringValue = speaker == "Hey Boss" || speaker == "Codex" ? conversationMarkdown(text, size: 15, color: .labelColor) : markdown(text, size: 15, color: .labelColor)
        }
        placeTurn(row)
        for v in [card,label] { v.translatesAutoresizingMaskIntoConstraints = false; row.addSubview(v) }
        let inset: CGFloat = mine ? 12 : 0
        NSLayoutConstraint.activate([
            row.widthAnchor.constraint(equalTo: turns.widthAnchor),
            card.topAnchor.constraint(equalTo: row.topAnchor), card.bottomAnchor.constraint(equalTo: row.bottomAnchor),
            mine ? card.trailingAnchor.constraint(equalTo: row.trailingAnchor) : card.leadingAnchor.constraint(equalTo: row.leadingAnchor),
            card.widthAnchor.constraint(lessThanOrEqualTo: row.widthAnchor, multiplier: mine ? 0.84 : 1),
            label.topAnchor.constraint(equalTo: card.topAnchor, constant: mine ? 9 : 0), label.leadingAnchor.constraint(equalTo: card.leadingAnchor, constant: inset),
            label.trailingAnchor.constraint(equalTo: card.trailingAnchor, constant: -inset)
        ])
        if let capture, let snapshot = capture.text {
            let source = NSButton(title: capture.source, target: self, action: #selector(inspectCapture))
            source.tag = index; source.isBordered = false; source.font = .systemFont(ofSize: 12, weight: .medium)
            source.image = NSImage(systemSymbolName: "paperclip", accessibilityDescription: nil); source.imagePosition = .imageLeading
            source.contentTintColor = .controlAccentColor; source.toolTip = "View full captured context"
            let preview = NSTextField(wrappingLabelWithString: snapshot)
            preview.maximumNumberOfLines = 2; preview.lineBreakMode = .byTruncatingTail
            preview.font = .systemFont(ofSize: 12); preview.textColor = .secondaryLabelColor
            for view in [source, preview] { view.translatesAutoresizingMaskIntoConstraints = false; row.addSubview(view) }
            NSLayoutConstraint.activate([
                source.leadingAnchor.constraint(equalTo: label.leadingAnchor), source.topAnchor.constraint(equalTo: label.bottomAnchor, constant: 8),
                source.trailingAnchor.constraint(lessThanOrEqualTo: label.trailingAnchor),
                preview.topAnchor.constraint(equalTo: source.bottomAnchor, constant: 2), preview.leadingAnchor.constraint(equalTo: label.leadingAnchor),
                preview.trailingAnchor.constraint(equalTo: label.trailingAnchor), preview.bottomAnchor.constraint(equalTo: card.bottomAnchor, constant: -9)
            ])
        } else { label.bottomAnchor.constraint(equalTo: card.bottomAnchor, constant: mine ? -9 : 0).isActive = true }
        if let files = message.files, !files.isEmpty {
            let attachments = NSStackView(); attachments.orientation = .vertical; attachments.alignment = .trailing; attachments.spacing = 4
            for file in files {
                let button = NSButton(title:file.name,target:self,action:#selector(openAttachment))
                button.cell?.representedObject = attachmentURL(file); button.toolTip = file.name
                button.image = NSImage(systemSymbolName:"paperclip",accessibilityDescription:nil); button.imagePosition = .imageLeading
                button.isBordered = false; button.lineBreakMode = .byTruncatingMiddle
                attachments.addArrangedSubview(button); button.widthAnchor.constraint(lessThanOrEqualTo:attachments.widthAnchor).isActive = true
            }
            placeTurn(attachments)
            attachments.widthAnchor.constraint(equalTo:turns.widthAnchor).isActive = true
        }
        if follow { revealLatest() }
        return label
    }
    private var atEndOfChat: Bool { turns.bounds.maxY <= scroll.documentVisibleRect.maxY + 2 }
    private func revealLatest() {
        guard insertion == nil else { return }
        welcome.isHidden = true
        guard window.isVisible else { return }
        window.contentView?.layoutSubtreeIfNeeded()
        turns.scrollToVisible(NSRect(x: 0, y: max(0, turns.bounds.maxY - 1), width: 1, height: 1))
    }
    @discardableResult func respond(_ transcript: String, ends: [(time: TimeInterval, offset: Int)] = [], phoneID: UUID? = nil, automatic: Bool = false, files: [ConversationFile] = []) -> Bool {
        guard let instructions, !instructions.isEmpty else { stop("The conversation prompt is missing. Reinstall Hey Boss."); return false }
        if heldReply { interruptPlayback(); heldReply = false }
        if !stream.isEmpty { finishMessage(stream) }
        if directory == nil, process != nil, !turnDone { discardingReply = true }
        playedPassages.removeAll(); playingPassage = ""; playingThrough = 0
        turnDone = false; lastMessage = nil; turnAccepted = false
        // Phone messages never consume the unfinished composer on the Mac.
        let capture = phonePresentation ? nil : pendingCapture.flatMap { $0.text == nil ? nil : $0 }
        let text = Self.referencedTranscript(transcript, ends: ends, selections: phonePresentation ? [] : selections)
        if !phonePresentation { pendingCapture = nil; selections = [] }
        append(automatic ? "Thread update" : text, from: automatic ? "T3" : "You", capture: automatic ? Capture(source: "T3", text: text) : capture, files:files)
        messages[messages.count - 1].interruptedAfter = interruptedAfter; interruptedAfter = nil
        activeTurn = phoneID ?? UUID()
        messages[messages.count - 1].phoneID = activeTurn
        rememberTurn()
        guard save() else { state(.idle, status.stringValue); return false }
        state(.thinking, "Thinking…")
        var question = messageContent(messages.last!)
        if slideState != nil {
            question += "\n\n" + slideContext
            cueError = nil
        }
        if let audio, let turn = activeTurn, !automatic {
            _ = Timer.scheduledTimer(withTimeInterval: 15, repeats: false) { [weak self, weak audio] _ in
                guard let self, let audio, self.audio === audio, audio.canHearProgress,
                      self.activeTurn == turn, self.messages.last?.phoneID == turn,
                      !self.turnDone, self.phase == .thinking, self.approvalSheet == nil,
                      self.pauseID == nil, !self.playbackPaused, !self.micMuted, !self.heldReply,
                      self.stream.isEmpty, self.lastMessage == nil, self.playedPassages.isEmpty,
                      !self.reading, self.speech.isEmpty else { return }
                // Ephemeral reassurance only. Never insert a message into the chat.
                let line = "I’m still working on it."
                let label = ConversationText(wrappingLabelWithString: line)
                self.speech.append((label, NSRange(location: 0, length: line.utf16.count), line, false, []))
                self.playNext()
            }
        }
        if let directory {
            let payload = process == nil && thread == nil ? instructions + "\n\n" + question : question
            if process == nil, let thread, let closing = closingWorkspaces[thread] {
                reply = Task { @MainActor [weak self] in
                    await closing.value
                    guard !Task.isCancelled, let self else { return }
                    self.reply = nil
                    self.sendWorkspace(payload, in: directory)
                }
            } else { sendWorkspace(payload, in: directory) }
            return true
        }
        var request: [String: Any] = ["turn": question, "mode": "follow-up", "model":model]
        if !files.isEmpty { request["files"] = files.map { ["id":$0.id.uuidString,"name":$0.name,"type":$0.type,"path":self.attachmentURL($0).path] } }
        request["message"] = activeTurn?.uuidString
        if let t3Thread {
            request["t3_thread"] = t3Thread; request["automatic"] = automatic
            request["initial_catch_up"] = automatic && t3LastUpdate == nil
        }
        if !FileManager.default.fileExists(atPath: agentStateURL.deletingPathExtension().appendingPathExtension("jsonl").path) {
            request["history"] = Array(conversationHistory.dropLast())
        }
        let closing = closingWorkspaces[agentStateURL.path]
        reply = Task { @MainActor [weak self] in
            await closing?.value
            guard !Task.isCancelled, let self else { return }
            self.reply = nil
            do {
                if process == nil { try startSol() }
                try write(request)
            } catch { generationFailed(error) }
        }
        return true
    }
    static func referencedTranscript(_ text: String, ends: [(time: TimeInterval, offset: Int)], selections: [Selection]) -> String {
        guard !selections.isEmpty else { return text }
        let words = text as NSString
        var result = "", cursor = 0
        for (i, selection) in selections.enumerated() {
            let end = max(cursor, ends.isEmpty ? words.length : ends.last(where: { $0.time <= selection.time })?.offset ?? 0)
            result += words.substring(with: NSRange(location: cursor, length: end - cursor))
            if let last = result.last, !last.isWhitespace { result += " " }
            result += "[\(i + 1)]"
            if end < words.length, let next = UnicodeScalar(words.character(at: end)), !CharacterSet.whitespacesAndNewlines.union(.punctuationCharacters).contains(next) { result += " " }
            cursor = end
        }
        result += words.substring(from: cursor)
        for (i, selection) in selections.enumerated() { result += "\n\n[\(i + 1)] " + selection.source + "\n" + selection.text }
        return result
    }
    var conversationHistory: [[String: String]] {
        messages.filter { $0.speaker != "Conversation" }.map {
            ["role": ["You", "T3", "Delegate"].contains($0.speaker) ? "user" : "assistant", "content": messageContent($0)]
        }
    }
    private var agentStateURL: URL { chatURL(selected).deletingPathExtension().appendingPathExtension("agent.json") }
    func generationFailed(_ error: Error) {
        generatedFiles.removeAll()
        if let key = t3Processing, t3Pending?.key == key { t3Pending = nil }
        t3Processing = nil
        failTerminal(error.localizedDescription)
        reply = nil
        if !stream.isEmpty { finishMessage(stream) }
        else if input.stringValue.isEmpty, let last = messages.last, last.speaker == "You" {
            input.stringValue = last.text; pendingCapture = last.capture
        }
        append(error.localizedDescription, from: "Conversation")
        turnDone = true; updateComposerActions(); save(); playNext()
    }
    private static let repeatedDigit = try! NSRegularExpression(pattern: #"([0-9])\1{63,}"#)
    // An opening sentence of plain prose can play before the paragraph ends.
    // Wait for a paragraph boundary when the opening contains Markdown.
    private static let paragraphBreak = try! NSRegularExpression(pattern: #"\r?\n[ \t]*\r?\n"#)
    private func publish(final: Bool) {
        if !final, messageLabel != nil, audio == nil || (reading && !speech.isEmpty) {
            let delay = lastTextUpdate + 0.1 - ProcessInfo.processInfo.systemUptime
            if delay > 0 {
                if textFlush == nil {
                    let timer = Timer(timeInterval: delay, repeats: false) { [weak self] _ in
                        self?.textFlush = nil; self?.publish(final: false)
                    }
                    textFlush = timer; RunLoop.main.add(timer, forMode: .common)
                }
                return
            }
        }
        textFlush?.invalidate(); textFlush = nil
        let text: String
        if final || audio == nil {
            text = stream
        } else {
            let source = slideTranscript(stream)
            let raw = source as NSString, start = min(slideTranscript(published).utf16.count, raw.length)
            let selected: String
            let tail = NSRange(location: start, length: raw.length - start)
            var openingEnd = 0
            if messageLabel == nil, !source.isEmpty {
                openingSentence.string = source
                let first = openingSentence.tokenRange(at: source.startIndex)
                if source[first].split(whereSeparator: { $0.isWhitespace }).count < 3 {
                    guard let next = source[first.upperBound...].firstIndex(where: { $0.isLetter || $0.isNumber }) else { return }
                    let second = openingSentence.tokenRange(at: next)
                    let end = source[second].lastIndex(where: { !$0.isWhitespace }).map { source.index(after: $0) } ?? second.upperBound
                    let rest = String(source[end...])
                    guard rest.contains(where: { !$0.isWhitespace }) || Self.paragraphBreak.firstMatch(in: rest, range: NSRange(location: 0, length: rest.utf16.count)) != nil else { return }
                    openingEnd = NSRange(source.startIndex..<end, in: source).length
                }
            }
            if let boundary = Self.paragraphBreak.matches(in: source, range: tail).last, boundary.range.location > start {
                // Formatted openings still need a complete paragraph to render safely.
                guard openingEnd <= boundary.range.location || raw.substring(to: openingEnd).rangeOfCharacter(from: CharacterSet(charactersIn: "`*_[]<>|\\")) == nil else { return }
                selected = raw.substring(to: max(openingEnd, boundary.range.location))
            } else {
                guard messageLabel == nil, source.first(where: { !$0.isWhitespace })?.isLetter == true else { return }
                openingSentence.string = source
                let range = openingSentence.tokenRange(at: source.startIndex)
                guard source[range.upperBound...].contains(where: { !$0.isWhitespace }) else { return }
                let sentence = raw.substring(to: max(openingEnd, NSRange(range, in: source).length)).replacingOccurrences(of: #"\s+$"#, with: "", options: .regularExpression)
                guard sentence.rangeOfCharacter(from: CharacterSet(charactersIn: "`*_[]<>|\\")) == nil else { return }
                selected = sentence
            }
            var end = selected.utf16.count
            for tag in slideTags(stream) where tag.cue != nil && tag.range.location <= end { end += tag.range.length }
            text = (stream as NSString).substring(to: end)
        }
        guard !text.isEmpty, text != published else { return }
        let follow = atEndOfChat
        if messageLabel == nil {
            append("", from: directory == nil ? "Hey Boss" : "Codex", files:takeGeneratedFiles()); messageLabel = rows.last
            updateWaiting()
        }
        guard let label = messageLabel else { return }
        let old = label.stringValue
        var cues: [(offset: Int, value: [String: Any])] = []
        let rendered = conversationMarkdown(text, size: 15, color: .labelColor) { cues.append(($0, $1)) }
        var firstNewCue = min(publishedCueCount, cues.count)
        publishedCueCount = cues.count
        label.superview?.isHidden = false
        label.attributedStringValue = rendered; published = text; messages[messages.count-1].text = text
        let visible = rendered.string as NSString
        // A final provider snapshot can correct an earlier paragraph. Keep
        // already heard audio, discard stale queued passages for this message.
        var offset = old.utf16.count
        if !rendered.string.hasPrefix(old) {
            offset = speech.first(where: { $0.label === label })?.span.location ?? offset
            narratedItems.removeAll()
            speech.removeAll { $0.label === label }
            offset = min(offset, visible.length)
            firstNewCue = min(firstNewCue, cues.prefix(while: { $0.offset < offset }).count)
        }
        if let (field, range) = lit, field === label { highlight(label, range) }
        let firstNewPassage = speech.count
        if audio != nil {
            var runs = Self.repeatedDigit.matches(in: rendered.string, range: NSRange(location: offset, length: visible.length - offset)).makeIterator()
            var run = runs.next()?.range
            var checkedThrough = offset
            while var span = SpokenReview.passage(in: visible, from: offset) {
                if old.isEmpty, offset == 0, visible.substring(with: span).split(whereSeparator: { $0.isWhitespace }).count < 3,
                   let next = SpokenReview.passage(in: visible, from: NSMaxRange(span)) {
                    span.length = NSMaxRange(next) - span.location
                }
                let item = visible.substring(with: span); offset = NSMaxRange(span)
                if item.first == "|", item.range(of: #"^\|(?:[ \t]*:?-+:?[ \t]*\|)+$"#, options: .regularExpression) != nil {
                    let line = visible.lineRange(for: span)
                    let font = rendered.attribute(.font, at: span.location, effectiveRange: nil) as? NSFont
                    if line.location > 0, font?.fontDescriptor.symbolicTraits.contains(.monoSpace) != true {
                        let header = visible.lineRange(for: NSRange(location: line.location - 1, length: 0))
                        if visible.substring(with: header).contains("|") { continue }
                    }
                }
                if directory == nil, span.location >= checkedThrough {
                    let line = visible.lineRange(for: span)
                    checkedThrough = NSMaxRange(line)
                    let text = visible.substring(with: line).trimmingCharacters(in: .whitespacesAndNewlines)
                    // Compare the whole list item, even when playback splits it into sentences.
                    let font = rendered.attribute(.font, at: span.location, effectiveRange: nil) as? NSFont
                    if font?.fontDescriptor.symbolicTraits.contains(.monoSpace) != true, let marker = text.range(of: #"^(?:•\s+|[0-9]+\.\s+)"#, options: .regularExpression) {
                        let body = String(text[marker.upperBound...])
                        if narratedItems[body, default: 0] >= 2, speech.count >= 8 {
                            offset = checkedThrough; continue
                        }
                        narratedItems[body, default: 0] += 1
                    } else { narratedItems.removeAll() }
                }
                while let r = run, NSMaxRange(r) <= span.location { run = runs.next()?.range }
                if let r = run, r.location < offset {
                    // A generated URL or numeric identifier can repeat a digit across many passages.
                    if span.location < r.location {
                        let prefix = NSRange(location: span.location, length: r.location - span.location)
                        speech.append((label, prefix, visible.substring(with: prefix), rendered.attribute(pronunciationAttribute, at: prefix.location, effectiveRange: nil) as? Bool == true, []))
                    }
                    let digit = visible.substring(with: NSRange(location: r.location, length: 1))
                    speech.append((label, r, "\(digit) repeated \(r.length) times", rendered.attribute(pronunciationAttribute, at: r.location, effectiveRange: nil) as? Bool == true, []))
                    offset = NSMaxRange(r); run = runs.next()?.range
                } else {
                    rendered.enumerateAttribute(pronunciationAttribute, in: span) { value, range, _ in
                        let text = visible.substring(with: range)
                        if !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { speech.append((label, range, text, value as? Bool == true, [])) }
                    }
                }
            }
        }
        for cue in cues.dropFirst(firstNewCue) {
            if audio == nil { self.applySlideCue(cue.value); continue }
            if let index = speech.indices.dropFirst(firstNewPassage).first(where: { cue.offset < NSMaxRange(speech[$0].span) }) {
                speech[index].cues.append(cue)
            } else {
                speech.append((label, NSRange(location: cue.offset, length: 0), "", false, [cue]))
            }
        }
        if follow { revealLatest() }
        // Long replies can take longer to lay out than the update interval.
        // Let queued tokens catch up before painting another snapshot.
        lastTextUpdate = ProcessInfo.processInfo.systemUptime
        playNext()
    }
    private func finishMessage(_ text: String) {
        stream = text; publish(final: true); lastMessage = text
        stream = ""; published = ""; messageLabel = nil; narratedItems.removeAll(); publishedCueCount = 0
    }
    private func finishTurn(_ text: String) {
        if let key = t3Processing {
            t3LastUpdate = key
            if t3Pending?.key == key { t3Pending = nil }
            t3Processing = nil
        }
        if !text.isEmpty && (lastMessage != text || !stream.isEmpty) { finishMessage(text) }
        if !generatedFiles.isEmpty { append("", from:"Hey Boss", files:takeGeneratedFiles()) }
        dismissApprovals(); turnDone = true; updateComposerActions()
        if !save() { failTerminal(status.stringValue) }
        playNext(); generateTitle()
        let chat = selected
        DispatchQueue.main.async { [weak self] in guard let self, self.selected == chat else { return }; self.drainQueue() }
    }
    private func highlight(_ label: ConversationText, _ range: NSRange?) {
        let styled = NSMutableAttributedString(attributedString: label.attributedStringValue)
        if let (_, old) = lit, NSMaxRange(old) <= styled.length { styled.removeAttribute(.backgroundColor, range: old) }
        lit = nil
        if let range, NSMaxRange(range) <= styled.length {
            styled.addAttribute(.backgroundColor, value: NSColor.systemYellow.withAlphaComponent(0.42), range: range)
            lit = (label, range)
        }
        label.paintWord(styled)
    }
    private func playNext() {
        guard pauseID == nil, !reading, (!heldReply || interruptionAcknowledged || audio?.isDucked == true), !playbackPaused else { return }
        while let part = speech.first, part.text.isEmpty {
            speech.removeFirst()
            for cue in part.cues { self.applySlideCue(cue.value) }
        }
        if let audio, !speech.isEmpty {
            let part = speech.removeFirst()
            let generation = playbackGeneration
            var nextCue = 0
            reading = true; playingPassage = part.text; playingThrough = 0; playingWord = NSRange()
            let speaksCount = part.text.utf16.count != part.span.length
            audio.speak(part.text, pronunciation: part.pronunciation, voice: effectiveSpeechVoice(selected), following: speech.lazy.filter { !$0.text.isEmpty }.prefix(3).map { ($0.text, $0.pronunciation) }, highlight: { [weak self, weak audio] word in
                guard let self, self.playbackGeneration == generation, self.audio === audio, self.reading,
                      NSMaxRange(word) <= part.text.utf16.count else { return }
                if self.foreground, !self.phonePresentation, self.audio?.phoneSession == nil,
                   self.phase == .speaking, !self.playbackPaused { self.caption.display(part.text, word: word) }
                self.playingThrough = NSMaxRange(word)
                self.playingWord = word
                let span = speaksCount ? part.span : NSRange(location: part.span.location + word.location, length: word.length)
                while nextCue < part.cues.count, part.cues[nextCue].offset < NSMaxRange(span) {
                    self.applySlideCue(part.cues[nextCue].value); nextCue += 1
                }
                if self.lit?.0 !== part.label || self.lit?.1 != span { self.highlight(part.label, span) }
            }, finished: { [weak self, weak audio] in
                guard let self, self.playbackGeneration == generation, self.audio === audio, self.reading else { return }
                for cue in part.cues.dropFirst(nextCue) { self.applySlideCue(cue.value) }
                self.caption.orderOut(nil)
                self.playedPassages.append(part.text); self.playingPassage = ""; self.playingThrough = 0
                self.highlight(part.label, nil); self.reading = false; self.playNext()
            })
        } else if turnDone && !heldReply {
            state(audio == nil ? .idle : .listening, audio != nil ? "Listening" : "Voice off")
        } else if phase == .speaking { state(.thinking, "Waiting for reply…") }
    }
    private func sendWorkspace(_ payload: String, in folder: URL) {
        do {
            if process == nil { try startCodex(folder) }
            try write(["turn": payload])
        } catch {
            guard process == nil else { workspaceFailed(error.localizedDescription); return }
            // Launch failed before Codex could receive the question.
            if input.stringValue.isEmpty, let last = messages.last, last.speaker == "You" {
                input.stringValue = last.text; pendingCapture = last.capture
            }
            let notice = "Couldn’t start Codex: " + error.localizedDescription
            append(notice, from: "Conversation"); save()
            state(audio == nil ? .idle : .listening, notice)
        }
    }
    func startCodex(_ folder: URL) throws {
        let child = Process()
        child.executableURL = URL(fileURLWithPath: cli); child.arguments = ["workspace-chat"] + (thread.map { ["--resume", $0] } ?? []); child.currentDirectoryURL = folder
        try startBridge(child)
    }
    func startSol() throws {
        guard let resources = DesktopApplication.resources.resourceURL else { throw StorageError(description: "The conversation agent is missing. Reinstall Hey Boss.") }
        let child = Process()
        child.executableURL = resources.appendingPathComponent("conversation-agent")
        child.arguments = [agentStateURL.path]
        var environment = ProcessInfo.processInfo.environment
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        environment["HEY_BOSS_CLI_PATH"] = cli
        environment["PATH"] = home + "/.local/bin:" + home + "/.cargo/bin:/opt/homebrew/bin:/usr/local/bin:" + (environment["PATH"] ?? "/usr/bin:/bin")
        child.environment = environment
        try startBridge(child)
    }
    private func startBridge(_ child: Process) throws {
        let stdin = Pipe(), stdout = Pipe()
        child.standardInput = stdin; child.standardOutput = stdout
        var environment = child.environment ?? ProcessInfo.processInfo.environment
        environment["HEY_PRONOUNCE_CHAT_ID"] = selected.uuidString
        environment["HEY_BOSS_CHAT_ID"] = selected.uuidString
        environment["PATH"] = FileManager.default.homeDirectoryForCurrentUser.path + "/.local/bin:" + (environment["PATH"] ?? "/usr/bin:/bin")
        child.environment = environment
        try child.run(); process = child; writer = stdin.fileHandleForWriting
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let handle = stdout.fileHandleForReading
            var pending = Data()
            while true {
                let data = handle.availableData
                if data.isEmpty { break }
                var rest = data[...]
                while let i = rest.firstIndex(of: 10) {
                    pending.append(rest[..<i]); rest = rest[(i + 1)...]
                    var event = (try? JSONSerialization.jsonObject(with: pending)) as? [String:Any]
                    pending.removeAll(keepingCapacity: false)
                    if var media = event?["ConversationMedia"] as? [String:Any], media["data"] != nil {
                        media["targets"] = ConversationSlideView.targets(media)
                        event?["ConversationMedia"] = media
                    }
                    onMain {
                        guard let self, self.process === child else { return }
                        guard let event else { self.workspaceFailed("Unreadable response from the agent."); return }
                        self.event(event)
                    }
                }
                pending.append(rest)
            }
            onMain {
                guard let self, self.process === child else { return }
                self.workspaceFailed("The agent disconnected before finishing this turn.")
            }
        }
    }
    func write(_ command: [String:Any]) throws {
        guard let writer else { throw CocoaError(.fileWriteUnknown) }
        var request = command
        if request["turn"] != nil { request["orientation"] = displayOrientation }
        var data = try JSONSerialization.data(withJSONObject: request); data.append(10); try writer.write(contentsOf: data)
    }
    private var slideState: [String:Any]? { didSet { phoneChanged() } }
    private var restoredDeck: ConversationSlideView?
    private func bindDeck(_ deck: ConversationSlideView, _ visual: Visual) {
        if let state = slideState { deck.cue(state) }
        deck.onSlide = { [weak self] index in
            guard let self, self.slideState?["id"] as? String == visual.id.uuidString else { return }
            self.applySlideCue(["index":index])
        }
    }
    private var visualIndex = VisualIndex()
    private var slideCount: Int { visualIndex.elements.count }
    private var cueError: String?

    private var mediaSummary: String {
        guard let state = slideState, let index = state["index"] as? Int,
              index > 0, index <= slideCount else { return "" }
        let title = visuals.last?.title ?? ""
        var lines = [visuals.last?.kind == "Slides" ? "Current slide: \(index)/\(slideCount) (\(title))" : "Current visual: " + title]
        for key in ["highlight", "point"] {
            if let ref = state[key] as? String { lines.append("\(key): \(ref)") }
        }
        if let cueError { lines.append(cueError) }
        return lines.joined(separator:"\n")
    }

    var slideContext: String {
        guard let index = slideState?["index"] as? Int, index > 0, index <= slideCount else { return "" }
        var lines = [mediaSummary]
        for line in visualIndex.elements[index - 1] {
            lines.append(String(line.prefix(160)))
        }
        return String(lines.joined(separator:"\n").prefix(2400))
    }

    private func applySlideCue(_ cue: [String:Any]) {
        guard var state = slideState else { return }
        let target = (cue["highlight"] ?? cue["point"]) as? String
        let page = target.flatMap { Int($0.dropFirst().prefix(while: { $0.isNumber })) }
        if let target {
            guard let page, page > 0, page <= slideCount else {
                cueError = "Unknown target. Slides: 1–\(slideCount)."
                return
            }
            let lines = visualIndex.elements[page - 1]
            guard lines.contains(where: { $0.hasPrefix("[\(target)] ") }) else {
                let refs = lines.map { String($0.dropFirst().prefix(while: { $0 != "]" })) }
                cueError = "Unknown target. Available: " + refs.joined(separator:", ")
                return
            }
        }
        if let index = cue["index"] as? Int ?? page, index != state["index"] as? Int {
            guard index > 0, index <= slideCount else {
                cueError = "Unknown slide. Slides: 1–\(slideCount)."
                return
            }
            state["index"] = index
            state.removeValue(forKey:"highlight")
        }
        state.removeValue(forKey:"point")
        if cue["clear"] as? Bool == true { state.removeValue(forKey:"highlight") }
        for key in ["highlight", "point"] {
            if let ref = cue[key] as? String { state[key] = ref }
        }
        state["serial"] = (state["serial"] as? Int ?? 0) + 1
        visualIndex.applyBoxes(&state)
        slideState = state
        var display = state
        display["clear"] = true
        media.cue(display); caption.media.cue(display); restoredDeck?.cue(display)
        if cue["point"] != nil {
            let serial = state["serial"] as? Int, id = state["id"] as? String
            DispatchQueue.main.asyncAfter(deadline:.now() + 2) { [weak self] in
                guard let self, self.slideState?["id"] as? String == id, self.slideState?["serial"] as? Int == serial else { return }
                var reset: [String:Any] = ["clear":true]
                reset["highlight"] = self.slideState?["highlight"]
                self.applySlideCue(reset)
            }
        }
        if state["index"] as? Int != checkpoint?.saved.slideIndex || state["highlight"] as? String != checkpoint?.saved.slideHighlight { save() }
    }
    @objc func hideMedia() {
        let wasPresenting = slideState != nil
        slideState = nil; visualIndex = VisualIndex(); cueError = nil; restoredDeck = nil
        if wasPresenting { save() }
        dismissMediaPanel()
    }
    private func dismissMediaPanel() {
        guard compactFrame != nil else { return }
        caption.hideMedia(); media.close.isHidden = true
        if let frame = compactFrame, !window.styleMask.contains(.fullScreen) { window.setFrame(window.constrainFrameRect(frame, to: window.screen), display: true) }
        compactFrame = nil
    }
    private var visualDirectory: URL {
        saveURL.deletingLastPathComponent().appending(path: "Media/" + selected.uuidString)
    }
    @objc private func scheduleVisibleMedia() {
        for card in turns.subviews.compactMap({ $0 as? ConversationMediaView }) { card.updateCircuitVisibility() }
        guard !visibilityQueued, !pendingVisuals.isEmpty, window.isVisible else { return }
        visibilityQueued = true
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.visibilityQueued = false
            self.window.contentView?.layoutSubtreeIfNeeded()
            let visible = self.scroll.documentVisibleRect
            self.pendingVisuals.removeAll { card in
                guard card.superview != nil else { return true }
                guard self.window.isVisible, visible.intersects(card.convert(card.bounds, to: self.turns)) else { return false }
                let load = card.loadOnDisplay; card.loadOnDisplay = nil; load?()
                return true
            }
        }
    }
    private func appendVisual(_ visual: Visual, image: NSImage? = nil, bytes: Data? = nil, deck: ConversationSlideView? = nil) {
        let live = bytes != nil
        media.close.isHidden = true
        let card = ConversationMediaView()
        media = card
        placeTurn(card)
        card.widthAnchor.constraint(equalTo: turns.widthAnchor).isActive = true
        let height = card.heightAnchor.constraint(equalToConstant: visual.cardHeight ?? 340)
        height.isActive = true
        card.close.isHidden = !live; card.close.target = self; card.close.action = #selector(hideMedia)
        if live {
            card.didRenderVector = { [weak self, weak card] vector in
                guard let self, self.media === card, self.caption.imagePanel.isVisible else { return }
                self.caption.media.picture.image = vector
            }
        }
        func display(_ card: ConversationMediaView, _ image: NSImage, _ svg: String?) {
            if visual.kind == "Mermaid" { image.size = NSSize(width: image.size.width * 1.4, height: image.size.height * 1.4) }
            height.constant = min(440, max(170, image.size.height + 94))
            card.display(image, title: visual.title, kind: visual.kind, svg: svg)
        }
        if let deck { card.displaySlides(deck, title: visual.title); return }
        if let deck = restoredDeck, slideState?["id"] as? String == visual.id.uuidString {
            restoredDeck = nil; card.displaySlides(deck, title: visual.title); return
        }
        if visual.kind == "Falstad", let bytes { card.displayCircuit(bytes, title: visual.title, drawingStyle:visual.drawingStyle); return }
        if let image, let bytes {
            display(card, image, visual.kind == "Image" ? nil : bytes.base64EncodedString())
        } else {
            card.title.stringValue = visual.title; card.kind.stringValue = visual.kind.uppercased()
            card.isHidden = false
            let url = visualDirectory.appendingPathComponent(visual.id.uuidString)
            pendingVisuals.append(card)
            scheduleVisibleMedia()
            card.loadOnDisplay = { [weak self, weak card] in
                DispatchQueue.global(qos: .userInitiated).async {
                    let data = try? Data(contentsOf: url)
                    let svg = visual.kind == "Image" ? nil : data?.base64EncodedString()
                    onMain {
                        guard let card, card.superview != nil else { return }
                        defer {
                            if let state = self?.slideState, state["id"] as? String == visual.id.uuidString {
                                card.cue(state)
                            }
                        }
                        if visual.kind == "Slides", let data {
                            let deck = ConversationSlideView(frame: card.bounds)
                            do { _ = try deck.load(data); card.displaySlides(deck, title: visual.title) }
                            catch { card.title.stringValue = error.localizedDescription }
                            return
                        }
                        if visual.kind == "Falstad", let data { card.displayCircuit(data, title: visual.title, drawingStyle:visual.drawingStyle); return }
                        guard let data, let image = NSImage(data: data) else {
                            card.title.stringValue = "Image unavailable: " + visual.title; return
                        }
                        display(card, image, svg)
                    }
                }
            }
        }
    }
    private var presentationState: [String:Any] {
        guard !visualIndex.snapshot.isEmpty, let visual = visuals.last else { return [:] }
        var state: [String:Any] = ["file":visual.title]
        if let slideState {
            state["index"] = slideState["index"]; state["count"] = slideCount
            state["point"] = slideState["point"]
            state["highlight"] = slideState["highlight"]; state["snapshot"] = visualIndex.snapshot
        }
        return state
    }
    private var currentMediaDescription: String {
        if let index = slideState?["index"] as? Int {
            return mediaSummary + "\n\n" + visualIndex.description(page:index)
        }
        return "No media displayed."
    }
    @MainActor private func previewMedia(_ data: [String:Any]) async throws -> [String:Any] {
        guard let encoded = data["data"] as? String, let bytes = Data(base64Encoded: encoded) else {
            throw StorageError(description:"Missing preview data.")
        }
        let kind = data["kind"] as? String ?? "Image"
        let deck = ConversationSlideView(frame:NSRect(x:0,y:0,width:1024,height:576))
        let targets = data["targets"] as? [String:[[String:Any]]] ?? ConversationSlideView.targets(data)
        let single = "[s1-e1] " + (data["title"] as? String ?? kind)
        let bundle: Data
        if kind == "Slides" { bundle = bytes }
        else if kind == "Image" {
            guard let image = NSImage(data: bytes), let tiff = image.tiffRepresentation,
                  let png = NSBitmapImageRep(data:tiff)?.representation(using:.png,properties:[:]) else {
                throw StorageError(description:"Invalid image.")
            }
            return ["images":[png.base64EncodedString()],"output":VisualIndex(single,[[single]],targets).description(page:1)]
        } else {
            let type = kind == "Falstad" ? "application/x-falstad" : "image/svg+xml"
            var payload: [String:Any] = ["markdown":"![Diagram](embed)", "assets":["embed":"data:\(type);base64," + encoded]]
            payload["drawingStyle"] = DrawingStyle(data["drawingStyle"])?.payload
            bundle = try JSONSerialization.data(withJSONObject:payload)
        }
        let snapshot = try deck.load(bundle)
        let requested = data["slide"] as? Int
        let first = requested ?? 1, last = requested ?? deck.slideCount
        guard first >= 1, first <= last, last <= deck.slideCount else { throw StorageError(description:"Choose a slide from 1 to \(deck.slideCount).") }
        var images: [String] = [], total = 0
        for page in first...last {
            deck.cue(["index":page])
            let image = try await deck.png()
            total += image.count
            guard total <= 12 * 1024 * 1024 else { throw StorageError(description:"Preview is too large. Render one slide with --slide.") }
            images.append(image.base64EncodedString())
        }
        let index = kind == "Slides" ? VisualIndex(snapshot,deck.elements,targets) : VisualIndex(single,[[single]],targets)
        return ["output":index.description(page:first),"images":images]
    }
    private func showMedia(_ data: [String: Any]) throws {
        guard let encoded = data["data"] as? String else { hideMedia(); return }
        let title = data["title"] as? String ?? "Image", kind = data["kind"] as? String ?? "Image"
        guard let bytes = Data(base64Encoded: encoded) else { throw StorageError(description: "Invalid media data.") }
        let deck = kind == "Slides" ? ConversationSlideView(frame:NSRect(x:0,y:0,width:960,height:540)) : nil
        let image = kind == "Falstad" || deck != nil ? nil : NSImage(data: bytes)
        var snapshot = "[s1-e1] " + title
        var page = 1
        if let deck {
            snapshot = try deck.load(bytes)
            if visuals.last?.title == title { page = min(deck.slideCount, slideState?["index"] as? Int ?? 1) }
            page = data["slide"] as? Int ?? page
            guard page > 0, page <= deck.slideCount else { throw StorageError(description:"Choose a slide from 1 to \(deck.slideCount).") }
        } else if kind == "Falstad" {
            guard bytes.count <= 1024 * 1024, let source = String(data: bytes, encoding: .utf8), !source.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                throw StorageError(description: "Expected Falstad circuit text within 1 MB.")
            }
        } else if let image,
              image.size.width > 0, image.size.height > 0, image.size.width <= 65536, image.size.height <= 65536,
              image.size.width * image.size.height <= 64_000_000 {
        } else {
            throw StorageError(description: "Couldn’t display this image. Use a supported image or diagram file.")
        }
        let size = image?.size ?? deck?.frame.size ?? NSSize(width: 640, height: 340)
        let targets = data["targets"] as? [String:[[String:Any]]] ?? ConversationSlideView.targets(data)
        var visual = Visual(id: UUID(), afterMessage: messages.count, title: title, kind: kind, cardHeight: min(440, max(170, size.height * (kind == "Mermaid" ? 1.4 : 1) + 94)))
        visual.drawingStyle = DrawingStyle(data["drawingStyle"])
        try FileManager.default.createDirectory(at: visualDirectory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let url = visualDirectory.appendingPathComponent(visual.id.uuidString)
        try bytes.write(to: url, options: .atomic)
        if !targets.isEmpty { visual.targets = try JSONSerialization.data(withJSONObject:targets) }
        let prior = slideState
        visuals.append(visual)
        slideState = ["id":visual.id.uuidString, "index":page, "serial":0]
        guard save(unfinishedWorkspace: directory != nil) else {
            slideState = prior
            visuals.removeLast(); try? FileManager.default.removeItem(at: url)
            throw StorageError(description: "Couldn’t save this visual in the chat.")
        }
        restoredDeck = nil; cueError = nil
        visualIndex = VisualIndex(snapshot, deck?.elements ?? [[snapshot]], targets)
        if let deck {
            bindDeck(deck, visual)
        }
        if !foreground || phonePresentation || audio?.phoneSession != nil {
            appendVisual(visual, bytes:deck == nil ? nil : bytes, deck:deck)
            return
        }
        appendVisual(visual, image: image, bytes: bytes, deck:deck)
        let original = compactFrame ?? window.frame; compactFrame = original
        let screen = (window.screen ?? NSScreen.main)?.visibleFrame ?? window.frame
        let side = split.splitViewItems.first?.isCollapsed == true ? 0 : split.splitViewItems.first?.viewController.view.frame.width ?? 0
        let width = min(screen.width, max(original.width, min(size.width + 68, kind == "Image" ? 1000 : screen.width) + side))
        let height = min(screen.height, max(original.height, min(size.height + 390, kind == "Image" ? 920 : screen.height)))
        if !window.styleMask.contains(.fullScreen) {
            let frame = NSRect(x: min(max(screen.minX, window.frame.midX - width / 2), screen.maxX - width),
                               y: min(max(screen.minY, window.frame.maxY - height), screen.maxY - height), width: width, height: height)
            window.setFrame(frame, display: true)
        }
        window.contentView?.layoutSubtreeIfNeeded()
        if let image { caption.showMedia(image, title: title, kind: kind) }
        else if let deck {
            let floating = ConversationSlideView(frame:deck.bounds)
            _ = try floating.load(bytes)
            floating.cue(["index":page]); floating.onSlide = deck.onSlide
            caption.showSlides(floating, title:title)
        } else { caption.showCircuit(bytes, title: title, drawingStyle:visual.drawingStyle) }
        revealLatest()
    }
    func event(_ envelope: [String:Any]) {
        if let error = envelope["error"] as? String {
            if directory == nil { closeWorkspace(); generationFailed(StorageError(description: error)) }
            else { workspaceFailed(error) }
            return
        }
        guard let (kind,value) = envelope.first, let data = value as? [String:Any] else { return }
        if discardingReply {
            if (kind == "AgentAccepted" || kind == "InputAccepted"),
               let message = data["message"] as? String, message == activeTurn?.uuidString {
                discardingReply = false
            } else if ["TextDelta", "Message", "Speak", "AgentAccepted", "AgentStatus", "TurnCompleted", "InputAccepted"].contains(kind) {
                return
            }
        }
        let id = data["id"] as? String ?? ""
        if let terminal {
            if !terminal.isConnected { stop("CLI disconnected"); return }
            if kind == "Message", let text = data["text"] as? String {
                terminal.event(["type":"item.completed", "item":["id":UUID().uuidString, "type":"agent_message", "text":text]])
            } else if kind == "ToolStarted" || kind == "ToolCompleted", let item = (data["input"] ?? data["output"]) as? [String:Any] {
                let start = kind == "ToolStarted"
                if let provider = item["provider"], let request = item["request"] {
                    terminal.event(["type": start ? "item.started" : "item.completed", "item":["id":id, "type":"subagent", "provider":provider, "request":request, "response":item["aggregatedOutput"] ?? NSNull(), "link":item["link"] ?? NSNull(), "status": start ? "in_progress" : data["failed"] as? Bool == true ? "failed" : "completed"]])
                } else { terminal.event(["type": start ? "item.started" : "item.completed", "item":["id":id, "type":"command_execution", "command":item["command"] ?? "", "aggregated_output":item["aggregatedOutput"] ?? "", "exit_code":item["exit_code"] ?? NSNull(), "status":start ? "in_progress" : data["failed"] as? Bool == true ? "failed" : "completed"]]) }
            }
        }
        switch kind {
        case "DelegateReady":
            if !delegateResults.contains(where: { $0["id"] as? String == id }) { delegateResults.append(data) }
            deliverDelegateResults()
        case "InputAccepted":
            guard let item = data["delegate_result"] as? [String:Any], let text = data["text"] as? String else {
                turnAccepted = true; updateComposerActions(); save(); return
            }
            let starting = turnDone || !answering
            interruptPlayback()
            let description = (item["description"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            append(description.isEmpty ? "Delegation result" : description, from: "Delegate", capture: Capture(source: item["provider"] as? String ?? "Agent", text: item["aggregatedOutput"] as? String ?? text))
            messages[messages.count - 1].interruptedAfter = interruptedAfter; interruptedAfter = nil
            if starting { activeTurn = UUID() }
            turnDone = false; lastMessage = nil; turnAccepted = true
            save(); state(.thinking, "Thinking…")
        case "ChatFiles":
            guard !discardingReply, let files = data["files"] as? [[String:String]] else { return }
            for file in files {
                if let path = file["path"], let encoded = file["data"], let bytes = Data(base64Encoded:encoded) {
                    generatedFiles[path] = bytes
                }
            }
        case "ConversationMedia":
            guard !discardingReply else {
                try? write(["mediaResult": ["id": id, "error": "Reply cancelled"]])
                return
            }
            if data["action"] as? String == "render" {
                Task { @MainActor [weak self, weak process] in
                    guard let self else { return }
                    var result: [String:Any]
                    do { result = try await self.previewMedia(data) }
                    catch { result = ["error":error.localizedDescription] }
                    guard self.process === process else { return }
                    result["id"] = id; result["state"] = self.presentationState
                    try? self.write(["mediaResult":result])
                }
                return
            }
            var result: [String:Any] = ["id": id]
            do {
                if data["action"] as? String != "inspect" { try showMedia(data) }
                result["output"] = currentMediaDescription
                result["state"] = presentationState
            } catch { result["error"] = error.localizedDescription }
            try? write(["mediaResult": result])
        case "AgentAccepted":
            turnAccepted = true
            updateComposerActions(); save()
        case "AgentStatus":
            if !heldReply, phase != .speaking, let text = data["text"] as? String { state(.thinking, text) }
        case "Session":
            thread = data["id"] as? String
            turnAccepted = thread != nil && data["accepted"] as? Bool == true
            updateComposerActions(); save(unfinishedWorkspace: turnAccepted)
        case "TextDelta":
            if let delta = data["text"] as? String { stream += delta; if audio == nil || messageLabel == nil || delta.rangeOfCharacter(from: .newlines) != nil { publish(final: false) } }
        case "Speak":
            guard let audio, !audio.stopped, audio.canHearProgress, answering, !turnDone,
                  approvalSheet == nil, pauseID == nil, !playbackPaused, !micMuted, !heldReply,
                  let text = data["text"] as? String else { return }
            let line = text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !line.isEmpty else { return }
            let label = ConversationText(wrappingLabelWithString: line)
            speech.append((label, NSRange(location: 0, length: line.utf16.count), line, false, []))
            playNext()
        case "Message":
            if let text = data["text"] as? String {
                if lastMessage != text || !stream.isEmpty { finishMessage(text) }
                if !text.isEmpty { save(unfinishedWorkspace: directory != nil) }
            }
        case "ToolStarted", "ToolCompleted":
            guard let item = (data["input"] ?? data["output"]) as? [String:Any] else { return }
            let files = (item["changes"] as? [[String:Any]])?.compactMap { $0["path"] as? String }.joined(separator: ", ")
            let result = item["aggregatedOutput"] as? String ?? (item["result"] ?? item["changes"]).map { String(describing: $0) } ?? ""
            let description = (item["description"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            let fallback = item["provider"] != nil ? "Delegation" : files != nil ? "Edit files" : item["command"] != nil ? "Run command" : item["tool"] as? String ?? data["name"] as? String ?? "Tool call"
            let isNew = !activities.contains { $0.id == id }
            if directory != nil && isNew && !stream.isEmpty { finishMessage(stream) }
            let activity = ToolActivity(id: id, afterMessage: messages.count, description: description.isEmpty ? fallback : description,
                command: item["command"] as? String ?? files, output: item["description"] == nil ? String(result.prefix(10000)) : result,
                state: kind == "ToolStarted" ? "Running" : data["failed"] as? Bool == true ? "Failed" : "Completed",
                provider: item["provider"] as? String, request: item["request"] as? String, link: item["link"] as? String)
            if let index = activities.firstIndex(where: { $0.id == id }) {
                if let link = activity.link { activities[index].link = link }
                activities[index].output = activity.output; activities[index].state = activity.state
                renderTool(activities[index])
            } else { activities.append(activity); renderTool(activity) }
            save()
        case "Approval":
            guard let params = (data["payload"] as? [String:Any])?["params"] as? [String:Any] else { workspaceFailed("Incomplete approval request."); return }
            approvals.append((id,data["kind"] as? String,params)); presentApproval()
        case "RequestCancelled":
            let showing = approvals.first?.0 == id
            approvals.removeAll { $0.0 == id }
            if showing, let sheet = approvalSheet { approvalSheet = nil; window.endSheet(sheet.window); presentApproval() }
        case "TurnCompleted":
            if data["status"] as? String == "Completed" {
                finishTurn(data["output"] as? String ?? "")
                terminal?.event(["type":"turn.completed", "usage":data["usage"] ?? NSNull()], final: true); terminal = nil
            }
            else { workspaceFailed("The agent did not finish this turn.") }
        default: break
        }
    }
    private func renderTool(_ activity: ToolActivity) {
        let follow = atEndOfChat
        let button = tools[activity.id] ?? NSButton()
        let failed = activity.state == "Failed", running = activity.state == "Running"
        button.attributedTitle = NSAttributedString(string: " " + activity.description, attributes: [
            .font: NSFont.systemFont(ofSize: 12), .foregroundColor: NSColor.secondaryLabelColor])
        button.image = NSImage(systemSymbolName: running ? "circle.dotted" : failed ? "exclamationmark.circle" : activity.state == "Interrupted" ? "stop.circle" : "checkmark.circle", accessibilityDescription: activity.state)
        button.imagePosition = .imageLeading; button.isBordered = false
        button.contentTintColor = failed ? .systemOrange : .tertiaryLabelColor
        button.lineBreakMode = .byTruncatingTail; button.toolTip = activity.state + (activity.provider == nil ? " · Show command and output" : " · Show request and response")
        // Let the split view resize before preserving the full tool title.
        button.setContentCompressionResistancePriority(.init(249), for: .horizontal)
        button.setAccessibilityLabel(activity.description + " · " + activity.state)
        button.target = self; button.action = #selector(showTool(_:))
        if tools[activity.id] == nil {
            tools[activity.id] = button
            let group = NSStackView(); group.orientation = .vertical; group.alignment = .leading; group.spacing = 5
            group.addArrangedSubview(button); placeTurn(group)
            group.widthAnchor.constraint(equalTo: turns.widthAnchor).isActive = true
            button.widthAnchor.constraint(lessThanOrEqualTo: group.widthAnchor).isActive = true
        }
        if activity.provider == nil || activity.request == nil {
            details[button] = (activity.command ?? "") + "\n\n" + activity.state + (activity.output.isEmpty ? "" : "\n" + activity.output)
        }
        if let group = button.superview as? NSStackView, group.arrangedSubviews.count == 2 {
            group.arrangedSubviews[1].removeFromSuperview()
            showTool(button)
        }
        if follow { revealLatest() }
    }

    private func exchangeCard(_ activity: ToolActivity, provider: String, request: String) -> NSView {
        let name = provider == "t3" ? "T3" : provider.capitalized
        let card = NSBox()
        card.boxType = .custom; card.cornerRadius = 12
        card.borderColor = .separatorColor; card.borderWidth = 0.5
        card.fillColor = .controlBackgroundColor; card.contentViewMargins = NSSize(width: 14, height: 12)
        let column = NSStackView(); column.orientation = .vertical; column.alignment = .leading; column.spacing = 5
        card.contentView = column

        func heading(_ title: String, _ symbol: String, _ color: NSColor) -> NSStackView {
            let icon = NSImageView(image: NSImage(systemSymbolName: symbol, accessibilityDescription: nil)!)
            icon.contentTintColor = color
            let label = NSTextField(labelWithString: title); label.font = .systemFont(ofSize: 12, weight: .semibold); label.textColor = color
            let row = NSStackView(views: [icon, label]); row.spacing = 5; row.alignment = .centerY
            column.addArrangedSubview(row)
            return row
        }
        func body(_ value: NSAttributedString) {
            let text = ConversationText(wrappingLabelWithString: ""); text.isSelectable = true
            text.allowsEditingTextAttributes = true; text.attributedStringValue = value
            text.setContentCompressionResistancePriority(.required, for: .vertical)
            column.addArrangedSubview(text); text.widthAnchor.constraint(equalTo: column.widthAnchor).isActive = true
        }
        _ = heading("Hey Boss → " + name, "arrow.up.right", .secondaryLabelColor)
        body(NSAttributedString(string: request, attributes: [.font: NSFont.systemFont(ofSize: 13), .foregroundColor: NSColor.secondaryLabelColor]))
        let rule = NSBox(); rule.boxType = .separator
        column.setCustomSpacing(10, after: column.arrangedSubviews.last!)
        column.addArrangedSubview(rule); rule.widthAnchor.constraint(equalTo: column.widthAnchor).isActive = true
        column.setCustomSpacing(9, after: rule)
        let failed = activity.state == "Failed"
        let title = activity.state == "Completed" ? name : name + " · " + activity.state
        let reply = heading(title, failed ? "exclamationmark.circle" : "text.bubble", failed ? .systemOrange : .controlAccentColor)
        if let raw = activity.link, let url = URL(string: raw), url.scheme == "t3code" {
            let link = NSTextField(labelWithString: ""); link.isSelectable = true; link.allowsEditingTextAttributes = true
            link.attributedStringValue = NSAttributedString(string: "Open in T3 ↗", attributes: [.link: url, .font: NSFont.systemFont(ofSize: 12)])
            reply.addArrangedSubview(NSView()); reply.addArrangedSubview(link)
            reply.widthAnchor.constraint(equalTo: column.widthAnchor).isActive = true
        }
        if !activity.output.isEmpty { body(markdown(activity.output, size: 14, color: .labelColor)) }
        return card
    }
    func detailView(_ text: String) -> NSScrollView {
        let scroller = NSScrollView(frame: NSRect(x: 0, y: 0, width: 360, height: 145))
        let field = NSTextView(frame: scroller.bounds); field.string = text; field.isEditable = false
        field.font = .monospacedSystemFont(ofSize: 12, weight: .regular); field.isVerticallyResizable = true
        field.autoresizingMask = [.width]; field.textContainer?.widthTracksTextView = true
        scroller.documentView = field; scroller.hasVerticalScroller = true; return scroller
    }
    @objc func showTool(_ sender: NSButton) {
        if let group = sender.superview as? NSStackView, group !== turns {
            if group.arrangedSubviews.count == 2 { group.arrangedSubviews[1].removeFromSuperview(); return }
            let panel: NSView
            if let activity = activities.first(where: { tools[$0.id] === sender }), let provider = activity.provider, let request = activity.request {
                panel = exchangeCard(activity, provider: provider, request: request)
            } else {
                let scroller = detailView(details[sender] ?? sender.title)
                scroller.drawsBackground = false; (scroller.documentView as? NSTextView)?.drawsBackground = false
                scroller.heightAnchor.constraint(equalToConstant: 145).isActive = true; panel = scroller
            }
            group.addArrangedSubview(panel); panel.widthAnchor.constraint(equalTo: group.widthAnchor).isActive = true
            return
        }
        let alert = NSAlert(); alert.messageText = "Tool details"; alert.accessoryView = detailView(details[sender] ?? sender.title)
        alert.addButton(withTitle: "Done"); alert.beginSheetModal(for: window)
    }
    func presentApproval() {
        guard foreground || phonePresentation else { state(.thinking, "Approval needed"); return }
        guard approvalSheet == nil else { return }
        guard let (id,kind,params) = approvals.first else { state(phase, voiceStatus["message"] as! String); return }
        let alert = NSAlert(); approvalSheet = alert; alert.messageText = "Allow this Codex action?"
        if kind == "mcpServer/elicitation/request" {
            alert.informativeText = "Requested by " + (params["serverName"] as? String ?? "MCP server")
            alert.accessoryView = detailView(params["message"] as? String ?? "")
        } else {
            let fields = params.filter { !["threadId","turnId","itemId"].contains($0.key) }
            alert.informativeText = fields["reason"] as? String ?? ""
            var parts: [String] = []
            if let item = params["itemId"] as? String, let button = tools[item], let detail = details[button] { parts.append(detail) }
            for key in fields.keys.sorted() where key != "reason" {
                guard let value = fields[key] else { continue }
                let text = (value as? String) ?? (try? JSONSerialization.data(withJSONObject: value, options: [.prettyPrinted,.sortedKeys,.fragmentsAllowed,.withoutEscapingSlashes])).map { String(decoding: $0, as: UTF8.self) } ?? String(describing: value)
                parts.append(key + ": " + text)
            }
            alert.accessoryView = detailView(parts.joined(separator: "\n\n"))
        }
        alert.addButton(withTitle: "Decline"); alert.addButton(withTitle: "Allow once")
        if !phonePresentation {
            alert.beginSheetModal(for: window) { [weak self] result in
                guard let self, self.approvalSheet === alert else { return }
                self.resolveApproval(id, allow:result == .alertSecondButtonReturn)
            }
        }
        state(phase, "Waiting for approval")
    }
    private func resolveApproval(_ id: String, allow: Bool) {
        guard approvals.first?.0 == id else { return }
        approvalSheet = nil; approvals.removeFirst()
        do { try write(["decision":id,"allow":allow]); presentApproval() } catch { workspaceFailed(error.localizedDescription) }
    }
    private func closeWorkspace() {
        discardingReply = false
        delegateResults.removeAll()
        let key = directory == nil ? agentStateURL.path : thread
        if let process, let key, process.isRunning {
            // A resumed Codex thread has one writer until its previous helper exits.
            closingWorkspaces[key] = Task { @MainActor [weak self] in
                await Task.detached { process.waitUntilExit() }.value
                self?.closingWorkspaces[key] = nil
            }
        }
        process = nil; try? writer?.close(); writer = nil
    }
    private func workspaceFailed(_ message: String) {
        if turnDone {
            // The helper is idle; the next message can resume its thread.
            closeWorkspace()
            return
        }
        if heldReply {
            closeWorkspace(); generationFailed(StorageError(description: message)); return
        }
        interruptPlayback()
        cancelTurn(failure: message)
        state(audio == nil ? .idle : .listening, message)
    }
    private func cancelTurn(failure: String? = nil, preserveDelegates: Bool = false) {
        generatedFiles.removeAll()
        let keptSession = preserveDelegates && directory == nil && process != nil
        if keptSession { discardingReply = true }
        activeTurn = nil
        queuePaused = true
        if failure != nil, let key = t3Processing, t3Pending?.key == key { t3Pending = nil }
        t3Processing = nil
        failTerminal(failure ?? "Reply stopped")
        for index in activities.indices where activities[index].state == "Running" && !keptSession {
            activities[index].state = "Interrupted"; renderTool(activities[index])
        }
        let unfinished = answering && !turnDone && (lastMessage?.isEmpty == false || (directory != nil && turnAccepted))
        let notice = failure ?? (!published.isEmpty || unfinished ? "Reply stopped before it finished." : nil)
        if let notice { append(notice, from: "Conversation") }
        save()
        textFlush?.invalidate(); textFlush = nil
        if let (field, _) = lit { highlight(field, nil) }
        playbackGeneration += 1
        speech.removeAll(); narratedItems.removeAll(); reading = false; turnDone = false
        stream = ""; published = ""; messageLabel = nil; lastMessage = nil; publishedCueCount = 0
        reply?.cancel(); reply = nil; timeout?.invalidate(); timeout = nil
        if !keptSession { closeWorkspace() }
        dismissApprovals()
    }
    private func dismissApprovals() {
        approvals.removeAll()
        if let sheet = approvalSheet { approvalSheet = nil; window.endSheet(sheet.window) }
    }
    func handleSessionRequest(_ request: Request) -> [String: Any] {
        if request.command == "conversation_pause", let id = pauseSession() {
            window.orderOut(nil)
            return ["status": "ok", "pause_id": id.uuidString]
        }
        if request.command == "conversation_resume", let id = request.pause_id, resumeSession(id) {
            return ["status": "ok", "conversation": voiceStatus]
        }
        return ["status": "unhandled"]
    }
    func pauseSession() -> UUID? {
        guard pauseID == nil, voiceStatus["active"] as? Bool == true else { return nil }
        let id = UUID()
        pauseID = id
        releaseStandby()
        if phase == .starting { audio?.stop(); audio = nil } else { audio?.suspend() }
        discardPendingSpeech()
        if heldReply { heldReply = false; state(reading ? .speaking : .thinking, reading ? "Speaking" : "Thinking…") }
        else if phase == .recording || phase == .decoding { state(.listening, "Listening") }
        caption.orderOut(nil)
        updateComposerActions()
        return id
    }
    private func discardPendingSpeech() {
        if let clip = pronunciationRecording { ConversationPronunciation.finish(clip, chat: selected, transcript: nil, status: "cancelled"); pronunciationRecording = nil }
        for clip in recordedClips { ConversationPronunciation.finish(clip.2, chat: selected, transcript: nil, status: "cancelled") }
        if let samples = recording, !samples.isEmpty {
            let clip = ConversationPronunciation.retain(samples, chat: selected, start: Date().timeIntervalSince1970 - Double(samples.count)/32000)
            ConversationPronunciation.finish(clip, chat: selected, transcript: nil, status: "cancelled")
        }
        ConversationPronunciation.transcribing(selected, false)
        transcriptionID = nil; previewID = nil; previewText = ""; previewPending = false; transcription.cancel()
        recording = nil; recordedClips.removeAll(); transcripts.removeAll(); wordEnds.removeAll()
    }
    func resumeSession(_ id: UUID) -> Bool {
        guard pauseID == id else { return false }
        do { try audio?.reactivate(cli: cli, play: !playbackPaused) }
        catch { stop("Couldn’t resume microphone: " + error.localizedDescription); return false }
        pauseID = nil
        if phase == .starting { openVoiceInput() } else if answering { playNext() }
        deliverT3Update()
        updateComposerActions()
        drainQueue()
        return true
    }
    func stop(_ message: String) {
        if let watcher = t3Watcher { t3Watcher = nil; if watcher.isRunning { watcher.terminate() } }
        t3Pending = nil; t3Processing = nil
        dismissMediaPanel()
        pauseID = nil
        if answering || heldReply { interruptPlayback() }
        heldReply = false; discardPendingSpeech()
        cancelTurn()
        audio?.stop(); audio = nil
        state(.idle, message)
    }
    private func chatURL(_ id: UUID) -> URL { saveURL.deletingLastPathComponent().appendingPathComponent(id.uuidString + ".json") }
    private func writeLibrary() throws {
        let folder = messages.isEmpty ? directory : nil
        let notes = messages.isEmpty && !selections.isEmpty ? selections : nil
        let capture = messages.isEmpty ? pendingCapture : nil
        let text = messages.isEmpty && !input.stringValue.isEmpty ? input.stringValue : nil
        if foreground, library.draftDirectory != folder || library.draftSelections != notes || library.draftCapture != capture || library.draftText != text {
            library.draftDirectory = folder; library.draftSelections = notes
            library.draftCapture = capture; library.draftText = text; library.dirty = true
        }
        guard library.dirty else { return }
        try JSONEncoder().encode(library).write(to: saveURL, options: .atomic)
        library.dirty = false
        if !foreground { sessions?.current.refreshHistory() }
    }
    @discardableResult private func save(unfinishedWorkspace: Bool = false) -> Bool {
        guard restoreError == nil else { return false }
        do {
            try FileManager.default.createDirectory(at: saveURL.deletingLastPathComponent(), withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            if !messages.isEmpty || library.chats.contains(where: { $0.id == selected }) {
                // Only a relaunch before the next checkpoint sees this notice.
                let rows = unfinishedWorkspace ? messages + [Message(text: "No final workspace reply was saved.", speaker: "Conversation")] : messages
                let saved = Saved(messages: rows, selections: selections.isEmpty ? nil : selections, pendingCapture: pendingCapture, draftText: input.stringValue.isEmpty ? nil : input.stringValue, directory: directory, thread: thread, visuals: visuals.isEmpty ? nil : visuals, activities: activities, interruptedAfter: interruptedAfter, t3Thread: t3Thread, t3LastUpdate: t3LastUpdate, queuedMessages: queuedMessages.isEmpty ? nil : queuedMessages, queuePaused: queuePaused, cancelledMessages: cancelledMessages.isEmpty ? nil : cancelledMessages, model:model,
                    slideIndex:slideState?["index"] as? Int, slideHighlight:slideState?["highlight"] as? String)
                try recordChat(saved)
            }
            try writeLibrary(); return true
        } catch { status.isHidden = false; status.stringValue = "Couldn’t save this conversation: " + error.localizedDescription; return false }
    }
    private func apply(_ saved: Saved) {
        model = saved.model ?? "poe/Gemini-4-Neon"
        cancelledMessages = saved.cancelledMessages ?? []
        queuedMessages = saved.queuedMessages ?? []; queuePaused = !queuedMessages.isEmpty || (saved.queuePaused ?? false)
        t3Thread = saved.t3Thread; t3LastUpdate = saved.t3LastUpdate
        directory = saved.directory; thread = saved.thread; interruptedAfter = saved.interruptedAfter
        selections = saved.selections ?? []; pendingCapture = saved.pendingCapture; input.stringValue = saved.draftText ?? ""
        let pending = Set((saved.activities ?? []).filter { $0.provider != nil && $0.state == "Running" }.map(\.id))
        var recovered: [String:(String, Bool)] = [:]
        if !pending.isEmpty, let data = try? Data(contentsOf: agentStateURL.deletingPathExtension().appendingPathExtension("jsonl"), options: .mappedIfSafe) {
            // The helper fsyncs its result before notifying the window. Only inspect that notebook after an interrupted handoff.
            for line in data.split(separator: 10).reversed() where recovered.count < pending.count {
                guard let row = try? JSONSerialization.jsonObject(with: line) as? [String:Any] else { continue }
                if row["name"] as? String == "delegate_result", let raw = row["content"] as? String,
                   let result = try? JSONSerialization.jsonObject(with: Data(raw.utf8)) as? [String:Any],
                   let id = result["id"] as? String, pending.contains(id), let failed = result["failed"] as? Bool {
                    recovered[id] = (result["aggregatedOutput"] as? String ?? "", failed); continue
                }
                guard row["name"] as? String == "delegate",
                      let id = row["toolCallId"] as? String, pending.contains(id), let failed = row["failed"] as? Bool,
                      let text = row["content"] as? String else { continue }
                recovered[id] = (text, failed)
            }
        }
        activities = (saved.activities ?? []).map { activity in
            var value = activity
            if let (output, failed) = recovered[value.id] {
                value.output = output; value.state = failed ? "Failed" : "Completed"
            } else if value.state == "Running" { value.state = "Interrupted" }
            return value
        }
        visuals = saved.visuals ?? []
        slideState = nil; visualIndex = VisualIndex(); cueError = nil
        if let index = saved.slideIndex, let visual = visuals.last {
            let targets = visual.targets.flatMap { try? JSONSerialization.jsonObject(with:$0) as? [String:[[String:Any]]] } ?? [:]
            if visual.kind == "Slides" {
                let deck = ConversationSlideView(frame:NSRect(x:0,y:0,width:960,height:540))
                if let data = try? Data(contentsOf:visualDirectory.appendingPathComponent(visual.id.uuidString)),
                   let snapshot = try? deck.load(data) {
                    visualIndex = VisualIndex(snapshot,deck.elements,targets)
                    restoredDeck = deck
                }
            } else {
                let line = "[s1-e1] " + visual.title
                visualIndex = VisualIndex(line,[[line]],targets)
            }
            if index > 0, index <= slideCount {
                var state: [String:Any] = ["id":visual.id.uuidString,"index":index,"serial":0]
                state["highlight"] = saved.slideHighlight
                visualIndex.applyBoxes(&state)
                slideState = state
                if let deck = restoredDeck { bindDeck(deck,visual) }
            }
        }
        phoneHistory = UUID()
        messages = saved.messages; firstRendered = messages.count
        showEarlier()
        if !messages.isEmpty { revealLatest() }
        refreshScope()
        state(.idle, messages.last?.speaker == "You" ? "No reply was saved for the last message." : "Voice off")
    }
    @objc private func showEarlier() {
        let end = firstRendered, start = max(0, end - (rows.isEmpty ? 8 : Self.pageSize))
        let anchor = turns.arrangedSubviews.first { $0 !== earlier }
        let offset = anchor.map { $0.frame.minY - scroll.contentView.bounds.minY }
        earlier.removeFromSuperview()
        insertion = 0
        if start > 0 { placeTurn(earlier) }
        let images = Dictionary(grouping: visuals.filter { ($0.afterMessage > start && $0.afterMessage <= end) || (start == 0 && $0.afterMessage == 0) }, by: \.afterMessage)
        let actions = Dictionary(grouping: activities.filter { $0.afterMessage > start && $0.afterMessage <= end }, by: \.afterMessage)
        let latestMedia = media
        if start == 0 { for image in images[0] ?? [] { appendVisual(image) } }
        var labels: [ConversationText] = []
        for i in start..<end {
            labels.append(renderMessage(i))
            for action in actions[i+1] ?? [] { renderTool(action) }
            for image in images[i+1] ?? [] { appendVisual(image) }
        }
        if anchor != nil { media = latestMedia }
        rows.insert(contentsOf: labels, at: 0); firstRendered = start; insertion = nil
        if let anchor, let offset {
            window.contentView?.layoutSubtreeIfNeeded()
            scroll.contentView.scroll(to: NSPoint(x: 0, y: anchor.frame.minY - offset))
            scroll.reflectScrolledClipView(scroll.contentView)
        }
    }
    private func restore() {
        guard FileManager.default.fileExists(atPath: saveURL.path) else { return }
        do {
            let data = try Data(contentsOf: saveURL)
            if let index = try? JSONDecoder().decode(Library.self, from: data) {
                library = index; library.dirty = false
                if library.chats.contains(where: { $0.id == selected }) {
                    let loaded = try readChat(selected); checkpoint = loaded; apply(loaded.saved)
                } else {
                    selections = library.draftSelections ?? []; pendingCapture = library.draftCapture; input.stringValue = library.draftText ?? ""; directory = library.draftDirectory
                    refreshScope(); state(.idle, "Voice off")
                }
            } else {
                // Preserve the single conversation saved by earlier versions.
                apply(try JSONDecoder().decode(Saved.self, from: data)); rememberTurn(); save()
            }
        } catch {
            restoreError = "Couldn’t reopen this conversation. Use New Conversation to start over."
            state(.idle, restoreError!)
        }
    }
    func windowWillClose(_ notification: Notification) {
        releaseStandby(); stop("Ready"); save()
        if ["local.hey-boss.desktop", "local.hey-boss.chats"].contains(Bundle.main.bundleIdentifier ?? "") {
            DistributedNotificationCenter.default().postNotificationName(.init("local.hey-boss.conversation"), object: "local.hey-boss.desktop", userInfo: ["active": false], deliverImmediately: true)
        }
    }
}
#endif

final class SpokenReview {
    let audio = ReviewAudio()
    private let transcription = Transcription()
    weak var editor: NativeArtifactEditor?
    let cli: String
    var position: Int
    var phrase = NSRange()
    var word = NSRange()
    var anchor: (line: Int?, passage: NSRange, word: NSRange, version: Int)?
    var recording: Data?
    private var decoding: UUID?
    var watchdog: Timer?
    var holding = false
    var phraseFinished = false
    init(_ editor: NativeArtifactEditor) {
        self.editor = editor; cli = editor.backend.cli
        audio.readerVoice = ReaderVoice()
        position = editor.reader.selectedRange().location
    }
    func start() {
        AVCaptureDevice.requestAccess(for: .audio) { [weak self] granted in
            onMain {
                guard let self, !self.audio.stopped else { return }
                guard granted else { self.finish("Allow microphone access in System Settings to speak a comment."); return }
                guard Transcription.available else {
                    self.finish("Install Hey Talk to enable local speech recognition."); return
                }
                self.transcription.warm()
                do {
                    self.audio.failed = { [weak self] message in self?.finish(message) }
                    self.audio.event = { [weak self] data in self?.receive(data) }
                    try self.audio.start(cli: self.cli) { [weak self] in self?.readNext() }
                } catch {
                    self.finish((error as NSError).code == -10875 ? "Audio couldn’t start. Choose a working input and output in Sound settings, then try Read Aloud again." : error.localizedDescription)
                }
            }
        }
    }
    static func passage(in string: NSString, from offset: Int) -> NSRange? {
        let skip = CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: "\u{fffc}"))
        var pos = min(offset, string.length)
        while pos < string.length {
            let search = NSRange(location: pos, length: string.length - pos)
            let first = string.rangeOfCharacter(from: skip.inverted, options: [], range: search)
            guard first.location != NSNotFound else { return nil }
            pos = first.location
            let line = string.lineRange(for: first)
            let end = min(NSMaxRange(line), pos + 240)
            var range = string.rangeOfComposedCharacterSequences(for: NSRange(location: pos, length: end - pos))
            if end < NSMaxRange(line) {
                let gap = string.rangeOfCharacter(from: .whitespaces, options: .backwards, range: range)
                if gap.location > pos, gap.location != NSNotFound { range.length = gap.location - pos }
            }
            // A short title can finish before a whole paragraph has rendered.
            // Produce its opening sentence first so it can play while the rest renders.
            if range.length > 100 {
                string.enumerateSubstrings(in: range, options: [.bySentences, .substringNotRequired]) { _, sentence, _, stop in
                    range.length = NSMaxRange(sentence) - pos; stop.pointee = true
                }
            }
            let text = string.substring(with: range)
            if let marker = text.range(of: #"^(?:[•☑☐]|[0-9]+\.)\t"#, options: .regularExpression) {
                pos += text[marker].utf16.count; continue
            }
            let trimmed = text.trimmingCharacters(in: skip)
            if !trimmed.isEmpty { return NSRange(location: pos, length: trimmed.utf16.count) }
            pos = NSMaxRange(range)
        }
        return nil
    }
    func readNext() {
        guard let editor, !audio.stopped else { return }
        guard let range = Self.passage(in: editor.reader.string as NSString, from: position) else {
            guard phrase.length > 0, !phraseFinished else { finish("Finished reading."); return }
            // The last audible word can precede microphone delivery and the
            // detector's 160 ms onset confirmation. Keep its anchor until both arrive.
            phraseFinished = true
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) { [weak self] in
                guard let self, !self.audio.stopped, !self.holding else { return }
                self.finish("Finished reading.")
            }
            return
        }
        phrase = range; word = NSRange(location: range.location, length: 0)
        position = NSMaxRange(range); phraseFinished = false
        editor.showMic("Listening", "mic.fill", .systemGreen)
        editor.reviewStatus("Reading · speak to comment")
        editor.highlightReview(range)
        let document = editor.reader.string as NSString
        var following: [String] = [], offset = position
        while following.count < 3, let next = Self.passage(in: document, from: offset) {
            following.append(document.substring(with: next)); offset = NSMaxRange(next)
        }
        audio.speak(document.substring(with: range), following: following.map { ($0, false) }, highlight: { [weak self] relative in
            guard let self, !self.holding, relative.location >= 0, NSMaxRange(relative) <= range.length else { return }
            self.word = NSRange(location: range.location + relative.location, length: relative.length)
            self.editor?.highlightReview(self.word)
        }, finished: { [weak self] in
            guard let self else { return }
            if self.holding { self.phraseFinished = true } else { self.readNext() }
        })
    }
    func receive(_ event: ReviewAudio.Event) {
        guard let editor, !audio.stopped else { return }
        switch event {
        case .candidate:
            if !holding, phrase.length > 0 {
                anchor = (line, phrase, word.length > 0 ? word : phrase, editor.session.version)
            }
            return
        case .began:
            guard !holding, let anchor, phrase.length > 0 else { return }
            holding = true; audio.pause(); recording = Data()
            editor.highlightReview(anchor.word)
            editor.showMic("Recording comment", "waveform", .systemOrange)
            editor.reviewStatus(anchor.line.map { "Listening · line \($0)" } ?? "Listening · document title")
            return
        case .pcm(let data):
            guard recording != nil else { return }
            guard recording!.count + data.count <= 32000 * 60 else { finish("Comment exceeded one minute. Nothing was posted."); return }
            recording!.append(data); return
        case .ended: guard recording != nil else { return }
        }
        let samples = recording!; recording = nil
        editor.showMic("Transcribing", "ellipsis.bubble", .secondaryLabelColor)
        editor.reviewStatus(anchor?.line.map { "Transcribing · line \($0)" } ?? "Transcribing · document title")
        watchdog = Timer.scheduledTimer(withTimeInterval: 25, repeats: false) { [weak self] _ in self?.finish("Transcription timed out. Nothing was posted.") }
        do {
            let id = UUID(); decoding = id
            transcription.transcribe(try PCMFrame.samples(int16: samples)) { [weak self] result in onMain {
                guard let self, !self.audio.stopped, self.decoding == id else { return }
                self.watchdog?.invalidate(); self.decoding = nil
                switch result {
                case .success(let (transcript, _)): if transcript.text.isEmpty { self.resume() } else { self.submit(transcript.text) }
                case .failure(let error): self.finish(error.localizedDescription)
                }
            } }
        } catch { finish(error.localizedDescription) }
    }
    var line: Int? { editor?.reader.textStorage?.attribute(.sourceStart, at: word.location, effectiveRange: nil) as? Int }
    func submit(_ text: String) {
        guard let editor, let id = editor.session.launch.id, let anchor else { return }
        let comment = SpokenComment(requestID: UUID().uuidString, id: id, line: anchor.line, version: anchor.version,
                                    quote: anchor.line == nil ? nil : (editor.reader.string as NSString).substring(with: anchor.passage), text: text)
        editor.saveSpoken(comment)
    }
    func resume(_ message: String = "Reading · speak to comment") {
        guard !audio.stopped else { return }
        holding = false; anchor = nil
        editor?.highlightReview(word.length > 0 ? word : phrase)
        editor?.showMic("Listening", "mic.fill", .systemGreen)
        editor?.reviewStatus(message)
        audio.resume()
        if phraseFinished { readNext() }
    }
    func finish(_ message: String) { editor?.endReview(message) }
    func stop() { watchdog?.invalidate(); transcription.cancel(); decoding = nil; recording = nil; audio.stop() }
}

final class ArtifactDiscussion: NSViewController, NSTextViewDelegate {
    struct Entry: Decodable {
        let id: Int, parent: Int?, author: String, quote: String?, body: String, resolved: Bool, outdated: Bool, created_at: Double
    }
    struct Response: Decodable { let comments: [Entry] }
    let backend: ArtifactBackend, id: String
    let input = NSTextView(), list = NSTextView()
    let context = NSTextField(wrappingLabelWithString: ""), feedback = NSTextField(wrappingLabelWithString: "")
    let clear = NSButton(), send = NSButton(), heading = NSTextField(labelWithString: "Comments")
    private(set) var entries: [Entry] = []
    var quote: String?, prefix: String?, suffix: String?, replyTo: Int?
    var pending: (key: String, body: String, isComment: Bool)?
    var busy = false, generation = 0
    init(backend: ArtifactBackend, id: String) {
        self.backend = backend; self.id = id; super.init(nibName: nil, bundle: nil)
    }
    required init?(coder: NSCoder) { fatalError() }
    override func loadView() {
        view = NSView(frame: NSRect(x: 0, y: 0, width: 360, height: 420))
        heading.font = .systemFont(ofSize: 21, weight: .semibold)
        context.textColor = .secondaryLabelColor; context.font = .systemFont(ofSize: 12)
        context.maximumNumberOfLines = 2; context.lineBreakMode = .byTruncatingTail
        clear.image = NSImage(systemSymbolName: "xmark.circle.fill", accessibilityDescription: "Clear comment target")
        clear.isBordered = false; clear.target = self; clear.action = #selector(clearTarget)
        let target = NSStackView(views: [context, NSView(), clear])
        func scroll(_ text: NSTextView) -> NSScrollView {
            let s = NSScrollView(); s.hasVerticalScroller = true; s.autohidesScrollers = true
            s.drawsBackground = false; text.drawsBackground = false; text.autoresizingMask = [.width]
            text.isVerticallyResizable = true; text.textContainer?.widthTracksTextView = true
            text.delegate = self; s.documentView = text; return s
        }
        let compose = scroll(input), history = scroll(list)
        compose.drawsBackground = true; compose.backgroundColor = .textBackgroundColor
        compose.wantsLayer = true; compose.layer?.cornerRadius = 9; compose.layer?.borderWidth = 1
        compose.layer?.borderColor = NSColor.separatorColor.cgColor
        input.textContainerInset = NSSize(width: 8, height: 8)
        input.font = .systemFont(ofSize: 14); input.isRichText = false; input.allowsUndo = true
        input.setAccessibilityLabel("Write a comment"); list.setAccessibilityLabel("Comment threads")
        list.isEditable = false; list.textContainer?.lineFragmentPadding = 0
        feedback.textColor = .secondaryLabelColor; feedback.font = .systemFont(ofSize: 11)
        send.bezelColor = .controlAccentColor; send.bezelStyle = .rounded; send.target = self; send.action = #selector(submit)
        send.keyEquivalent = "\r"; send.keyEquivalentModifierMask = .command; send.toolTip = "Post (⌘Return)"
        let actions = NSStackView(views: [feedback, NSView(), send])
        let stack = NSStackView(views: [heading, target, compose, actions, history])
        stack.orientation = .vertical; stack.alignment = .leading; stack.spacing = 10
        stack.translatesAutoresizingMaskIntoConstraints = false; view.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 18), stack.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -18),
            stack.topAnchor.constraint(equalTo: view.topAnchor, constant: 18), stack.bottomAnchor.constraint(equalTo: view.bottomAnchor, constant: -16),
            compose.heightAnchor.constraint(equalToConstant: 72)
        ] + [target, compose, actions, history].map { $0.widthAnchor.constraint(equalTo: stack.widthAnchor) })
        preferredContentSize = view.frame.size
        controls()
    }
    func controls() {
        context.stringValue = replyTo != nil ? "Reply to thread" : quote.map { "“" + $0 + "”" } ?? "Document comment · select a passage to quote it."
        clear.isHidden = replyTo == nil && quote == nil; clear.isEnabled = pending == nil
        input.isEditable = pending == nil; send.title = busy ? "Saving…" : pending != nil ? "Retry" : replyTo != nil ? "Reply" : "Comment"
        send.isEnabled = !busy && (pending != nil || !input.string.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
    }
    func textDidChange(_ notification: Notification) { controls() }
    @objc func clearTarget() { guard pending == nil else { return }; replyTo = nil; quote = nil; prefix = nil; suffix = nil; controls() }
    func refresh() {
        guard !busy else { return }
        generation += 1; let current = generation
        backend.request(["view", id]) { [weak self] result in
            guard let self, self.generation == current else { return }
            do { try self.render(result.get()) } catch { self.feedback.stringValue = error.localizedDescription }
        }
    }
    func render(_ data: Data) throws {
        entries = try JSONDecoder().decode(Response.self, from: data).comments
        let roots = entries.filter { $0.parent == nil }, replies = Dictionary(grouping: entries.filter { $0.parent != nil }, by: { $0.parent! })
        let text = NSMutableAttributedString()
        func append(_ value: String, _ font: NSFont, _ color: NSColor, _ link: String? = nil) {
            var attributes: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: color]
            if let link { attributes[.link] = link }
            text.append(NSAttributedString(string: value, attributes: attributes))
        }
        let small = NSFont.systemFont(ofSize: 12, weight: .medium)
        func message(_ entry: Entry, _ indent: String) {
            let author = entry.author == "human:boss" ? "Boss" : entry.author.hasPrefix("human:") ? String(entry.author.dropFirst(6)) : entry.author
            let date = Date(timeIntervalSince1970: entry.created_at / 1000)
            let when = date.formatted(date: Calendar.current.isDateInToday(date) ? .omitted : .abbreviated, time: .shortened)
            append(indent + author + " · " + when + (entry.resolved ? " · Resolved" : "") + "\n", small, .secondaryLabelColor)
            append(indent + entry.body + "\n", .systemFont(ofSize: 14), .labelColor)
        }
        heading.stringValue = roots.isEmpty ? "Comments" : "Comments · \(roots.filter { !$0.resolved }.count) open"
        if roots.isEmpty { append("No comments yet.", small, .secondaryLabelColor) }
        for entry in roots.reversed() {
            if let quote = entry.quote { append("“" + quote + "”\n", .systemFont(ofSize: 13, weight: .medium), .secondaryLabelColor) }
            if entry.outdated { append("Outdated selection\n", small, .secondaryLabelColor) }
            message(entry, "")
            for reply in replies[entry.id] ?? [] { message(reply, "    ") }
            append("Reply", small, .linkColor, "reply:\(entry.id)"); append("    ", small, .secondaryLabelColor)
            append(entry.resolved ? "Reopen" : "Resolve", small, .linkColor, "resolve:\(entry.id)")
            append("\n\n", small, .secondaryLabelColor)
        }
        list.textStorage?.setAttributedString(text)
    }
    func textView(_ textView: NSTextView, clickedOnLink link: Any, at charIndex: Int) -> Bool {
        let parts = String(describing: link).split(separator: ":")
        guard parts.count == 2, let id = Int(parts[1]), let entry = entries.first(where: { $0.id == id }) else { return true }
        if parts[0] == "reply" { startReply(id) } else if parts[0] == "resolve" { resolve(entry) }
        return true
    }
    func startReply(_ id: Int) {
        guard !busy, pending == nil, input.string.isEmpty else { feedback.stringValue = "Finish your current comment first."; return }
        clearTarget(); replyTo = id; controls(); view.window?.makeFirstResponder(input)
    }
    func resolve(_ entry: Entry) {
        guard !busy, pending == nil else { return }
        mutate(["command": "resolve", "id": id, "comment_id": entry.id, "resolved": !entry.resolved])
    }
    @objc func submit() {
        guard !busy else { return }
        guard pending == nil else { transmit(); return }
        let body = input.string.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !body.isEmpty else { return }
        var op: [String: Any] = ["command": "comment", "id": id, "body": body]
        if let replyTo { op["parent"] = replyTo } else if let quote { op["quote"] = quote; op["prefix"] = prefix; op["suffix"] = suffix }
        mutate(op)
    }
    private func mutate(_ op: [String: Any]) {
        do {
            pending = (UUID().uuidString, String(decoding: try JSONSerialization.data(withJSONObject: op), as: UTF8.self), op["command"] as? String == "comment")
            transmit()
        } catch { feedback.stringValue = error.localizedDescription }
    }
    private func transmit() {
        guard let pending else { return }
        busy = true; generation += 1; controls(); feedback.stringValue = ""
        backend.request(["--request-id", pending.key, "rpc"], body: pending.body) { [weak self] result in
            guard let self else { return }
            self.busy = false
            do {
                try self.render(result.get()); self.pending = nil
                if pending.isComment { self.input.string = ""; self.clearTarget() }
                self.feedback.stringValue = "Saved"
            } catch {
                if error is ArtifactWriteFailure { self.pending = nil; self.feedback.stringValue = error.localizedDescription }
                else { self.feedback.stringValue = "Save unconfirmed. Retry to check."; self.feedback.toolTip = error.localizedDescription }
            }
            self.controls()
        }
    }
}

final class NativeArtifactEditor: NSObject, NSWindowDelegate, NSTextViewDelegate, NSSearchFieldDelegate, NSTableViewDataSource, NSTableViewDelegate, NSToolbarDelegate {
    let window: ArtifactEditorWindow
    let session: ArtifactEditingSession
    let backend: ArtifactBackend
    let text = ArtifactMarkdownText()
    let reader = ArtifactDocumentText()
    let scroll = NSScrollView()
    let readerScroll = NSScrollView()
    let htmlReader = ArtifactHTMLReader()
    let reviewButton = NSButton(title: "Spoken comments", target: nil, action: nil)
    let catchUpButton = NSToolbarItem(itemIdentifier: .init("catch-up"))
    var startingCatchUp = false
    let commentsButton = NSButton(title: "Comments", target: nil, action: nil)
    let reviewBar = NSStackView()
    let micLabel = NSTextField(labelWithString: "")
    let micIcon = NSImageView()
    var readerTop: NSLayoutConstraint!
    let commentPopover = NSPopover()
    var discussion: ArtifactDiscussion?
    var review: SpokenReview?
    var reviewHighlight: NSRange?
    var pendingSpoken: SpokenComment?
    var postingSpoken = false
    let split = NSSplitViewController()
    let sidebar = NSView()
    let paper = NSView()
    let page = NSView()
    let reload = NSButton(title: "Reload", target: nil, action: nil)
    let libraryButton = NSToolbarItem(itemIdentifier: .init("library"))
    var syncingPublication = false
    var focusMode: Bool { split.splitViewItems.first?.isCollapsed ?? false }
    let titleField = NSTextField(string: "")
    let search = NSSearchField()
    let table = NSTableView()
    let libraryScroll = NSScrollView()
    let libraryHeader = NSStackView()
    let recentEmpty = NSTextField(labelWithString: "Opened documents appear here")
    let history: ArtifactRecentDocuments
    var recentDocuments: [ArtifactLaunch] = []
    var updatingRecentDocuments = false
    let status = NSTextField(labelWithString: "Loading…")
    let outline = NSMenuToolbarItem(itemIdentifier: .init("outline"))
    let modes = NSToolbarItem(itemIdentifier: .init("reading"))
    let modeControl = NSSegmentedControl(labels: ["Edit", "Read"], trackingMode: .selectOne, target: nil, action: nil)
    let recovery = NSButton(title: "Save Copy…", target: nil, action: nil)
    let gallery = ArtifactLibraryView(frame: .zero)
    let projectPicker = NSPopUpButton(frame: .zero, pullsDown: false)
    var libraryProject: String
    var libraryLoading = false
    var libraryStarted = false
    var libraryFailed = false
    var libraryMore = false
    var documents: [ArtifactLibraryDocument] = []
    var headings: [(String, NSRange)] = []
    var searchTimer: Timer?
    var renderTimer: Timer?
    var renderGeneration = 0
    var outlineGeneration = 0
    var highlighting = false
    var listGeneration = 0
    var previewing = false
    var loading = true
    var bodyByteCount = 0
    var closed = false
    var originalFile: Data?
    var linkDialog: NSAlert?
    var linkURLField: NSTextField?
    var linkRange: NSRange?
    var imageQueue: [(input: ArtifactImageInput, offset: Int)] = []
    var importingImage = false
    var imageFailure: String?
    var previewImages: [URL: NSImage] = [:]
    var previewTitleLength = 0
    var previewSource: String?
    var onClose: () -> Void = {}
    var onOpen: (ArtifactLaunch) -> Void = { _ in }
    var highlightedCharacters = IndexSet()
    var fileWatcher: LocalFileWatch?
    var fileReloadGeneration = 0
    var fileReloadTimer: Timer?
    let quickView: Bool
    let present: Bool
    init(launch: ArtifactLaunch, journalRoot: URL, cli: String? = nil, present: Bool = true, quickView: Bool = false) {
        history = ArtifactRecentDocuments(root: journalRoot)
        session = ArtifactEditingSession(launch: launch, journalRoot: journalRoot)
        backend = ArtifactBackend(launch, cli: cli)
        libraryProject = launch.project
        self.present = present
        self.quickView = quickView
        window = ArtifactEditorWindow(contentRect: NSRect(x: 0, y: 0, width: 960, height: 740), styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView], backing: .buffered, defer: false)
        super.init()
        htmlReader.imageLoader = { [weak self] source, reply in self?.loadHTMLImage(source, reply: reply) }
        htmlReader.toggleTask = { [weak self] line, checked in
            guard let self, self.previewing, self.previewSource == self.text.string else { return }
            let source = self.text.string as NSString
            var offset = 0
            for _ in 1..<line {
                guard offset < source.length else { return }
                offset = NSMaxRange(source.lineRange(for: NSRange(location: offset, length: 0)))
            }
            guard let marker = self.text.taskMarker(at: offset), (source.substring(with: NSRange(location: marker.location + 1, length: 1)) != " ") != checked else { return }
            if self.text.toggleTask(at: offset) { self.previewSource = self.text.string }
        }
        htmlReader.failed = { [weak self] in
            guard let self else { return }
            self.htmlReader.clear(); self.readerScroll.isHidden = !self.previewing
            self.reader.string = self.session.body; self.status.stringValue = "Preview unavailable · showing source"
        }
        window.title = "Markdown Editor"; window.titleVisibility = .hidden; window.toolbarStyle = .unified
        window.tabbingIdentifier = quickView ? "hey-boss-file-viewer" : "hey-boss-documents"; window.tabbingMode = .preferred
        window.titlebarSeparatorStyle = .none; window.backgroundColor = .textBackgroundColor
        window.isReleasedWhenClosed = false; window.minSize = NSSize(width: 720, height: 460)
        window.command = { [weak self] key, shift in self?.command(key, shift: shift) ?? false }
        buildUI()
        if !window.setFrameUsingName("hey-boss-artifact-editor") { window.center() }
        window.delegate = self
        session.changed = { [weak self] in self?.updateStatus() }
        session.writer = { [weak self] request, completion in self?.write(request, completion: completion) }
        NotificationCenter.default.addObserver(self, selector: #selector(refreshRecentDocuments), name: ArtifactRecentDocuments.changed, object: nil)
        refreshRecentDocuments()
        load()
    }
    func buildUI() {
        // Library and reader windows have different items. AppKit synchronizes
        // toolbars with the same identifier, including removals by index.
        let toolbar = NSToolbar(identifier: "artifact-writing-" + UUID().uuidString)
        toolbar.delegate = self; toolbar.displayMode = .iconOnly
        window.toolbar = toolbar
        let sideController = NSViewController(), main = NSViewController()
        sideController.view = sidebar; main.view = paper
        let library = NSSplitViewItem(sidebarWithViewController: sideController)
        library.minimumThickness = 230; library.maximumThickness = 330; library.preferredThicknessFraction = 0.25
        library.canCollapse = true
        let content = NSSplitViewItem(viewController: main); content.minimumThickness = 460
        split.addSplitViewItem(library); split.addSplitViewItem(content)
        window.contentViewController = split
        let libraryTitle = NSTextField(labelWithString: "Recent")
        libraryTitle.font = .systemFont(ofSize: 11, weight: .medium); libraryTitle.textColor = .secondaryLabelColor
        search.placeholderString = "Search"; search.delegate = self; search.controlSize = .regular
        search.focusRingType = .none; search.drawsBackground = false
        search.toolTip = "Search documents (⌘P)"
        projectPicker.addItem(withTitle: libraryProject == "global" ? "Choose a project" : libraryProject)
        projectPicker.selectedItem?.representedObject = libraryProject
        projectPicker.target = self; projectPicker.action = #selector(selectProject)
        projectPicker.setAccessibilityLabel("Project"); projectPicker.toolTip = "Choose project"
        projectPicker.isBordered = false; projectPicker.imagePosition = .imageOnly
        projectPicker.itemArray.forEach { $0.image = NSImage(systemSymbolName: "folder", accessibilityDescription: nil) }
        let home = NSButton(title: "Documents", target: self, action: #selector(returnToLibrary))
        home.isBordered = false; home.alignment = .left; home.font = .systemFont(ofSize: 14, weight: .medium)
        home.image = NSImage(systemSymbolName: "square.grid.2x2", accessibilityDescription: nil); home.imagePosition = .imageLeading
        let new = NSButton(image: NSImage(systemSymbolName: "square.and.pencil", accessibilityDescription: "New document")!, target: self, action: #selector(newDocument))
        let open = NSButton(image: NSImage(systemSymbolName: "folder.badge.plus", accessibilityDescription: "Open file")!, target: self, action: #selector(openFile))
        new.toolTip = "New document (⌘N)"; open.toolTip = "Open file (⌘O)"
        for button in [new, open] {
            button.isBordered = false; button.contentTintColor = .secondaryLabelColor
            button.widthAnchor.constraint(equalToConstant: 28).isActive = true
            button.heightAnchor.constraint(equalToConstant: 28).isActive = true
        }
        let navigation = NSStackView(views: [home, NSView(), open]); navigation.spacing = 6
        let controls = NSStackView(views: [search, projectPicker, new]); controls.spacing = 4
        projectPicker.widthAnchor.constraint(equalToConstant: 28).isActive = true
        search.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        search.heightAnchor.constraint(equalToConstant: 32).isActive = true
        libraryHeader.addArrangedSubview(libraryTitle)
        let column = NSTableColumn(identifier: .init("title")); column.resizingMask = .autoresizingMask; table.addTableColumn(column)
        table.headerView = nil; table.rowHeight = 40; table.style = .plain; table.backgroundColor = .clear
        table.intercellSpacing = NSSize(width: 0, height: 1); table.focusRingType = .none
        table.dataSource = self; table.delegate = self; table.target = self; table.doubleAction = #selector(openSelection)
        table.setAccessibilityLabel("Recently opened documents")
        libraryScroll.documentView = table; libraryScroll.hasVerticalScroller = true; libraryScroll.autohidesScrollers = true; libraryScroll.drawsBackground = false
        libraryScroll.scrollerStyle = .overlay; libraryScroll.wantsLayer = true
        recentEmpty.font = .systemFont(ofSize: 11); recentEmpty.textColor = .secondaryLabelColor
        let side = NSStackView(views: [navigation, controls, libraryHeader, recentEmpty, libraryScroll])
        side.orientation = .vertical; side.alignment = .leading; side.spacing = 12; side.translatesAutoresizingMaskIntoConstraints = false
        sidebar.addSubview(side)
        NSLayoutConstraint.activate([
            side.leadingAnchor.constraint(equalTo: sidebar.leadingAnchor, constant: 8), side.trailingAnchor.constraint(equalTo: sidebar.trailingAnchor, constant: -8),
            side.topAnchor.constraint(equalTo: sidebar.safeAreaLayoutGuide.topAnchor, constant: 8), side.bottomAnchor.constraint(equalTo: sidebar.bottomAnchor, constant: -8),
            navigation.widthAnchor.constraint(equalTo: side.widthAnchor), controls.widthAnchor.constraint(equalTo: side.widthAnchor), libraryHeader.widthAnchor.constraint(equalTo: side.widthAnchor), libraryScroll.widthAnchor.constraint(equalTo: side.widthAnchor),
            navigation.heightAnchor.constraint(equalToConstant: 32)
        ])
        recovery.target = self; recovery.action = #selector(exportCopy); recovery.toolTip = "Export your current text as Markdown (⌘⇧S)"
        reload.target = self; reload.action = #selector(reloadDocument); reload.toolTip = "Load the latest saved revision; a recovery copy keeps unsent edits"
        reviewButton.target = self; reviewButton.action = #selector(playReview); reviewButton.imagePosition = .imageLeading
        reviewButton.toolTip = "Annotate aloud. Speak to pause and comment on the highlighted passage."
        commentsButton.target = self; commentsButton.action = #selector(showReviewComments)
        reviewButton.isHidden = true; commentsButton.isHidden = true
        reviewButton.bezelStyle = .accessoryBar; reviewButton.controlSize = .small
        reviewButton.font = .systemFont(ofSize: 12, weight: .medium)
        commentsButton.bezelStyle = .accessoryBar; commentsButton.controlSize = .small; commentsButton.imagePosition = .imageLeading
        commentsButton.image = NSImage(systemSymbolName: "text.bubble", accessibilityDescription: nil)
        commentsButton.toolTip = "Write a document or selection comment (⌘⇧M)"
        micLabel.font = .systemFont(ofSize: 12, weight: .medium); micLabel.lineBreakMode = .byTruncatingTail
        micLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        reviewBar.spacing = 8; reviewBar.alignment = .centerY
        for control in [NSView(), reviewButton, micIcon, micLabel, commentsButton] { reviewBar.addArrangedSubview(control) }
        commentPopover.behavior = .transient
        let footer = NSStackView(views: [status, NSView(), reload, recovery]); footer.spacing = 10
        status.font = .systemFont(ofSize: 11); status.textColor = .tertiaryLabelColor; status.lineBreakMode = .byTruncatingMiddle
        status.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        page.translatesAutoresizingMaskIntoConstraints = false; paper.addSubview(page)
        NSLayoutConstraint.activate([
            page.centerXAnchor.constraint(equalTo: paper.centerXAnchor), page.topAnchor.constraint(equalTo: paper.safeAreaLayoutGuide.topAnchor), page.bottomAnchor.constraint(equalTo: paper.bottomAnchor),
            page.widthAnchor.constraint(equalTo: paper.widthAnchor)
        ])
        gallery.translatesAutoresizingMaskIntoConstraints = false; paper.addSubview(gallery); gallery.isHidden = true
        NSLayoutConstraint.activate([
            gallery.leadingAnchor.constraint(equalTo: paper.leadingAnchor), gallery.trailingAnchor.constraint(equalTo: paper.trailingAnchor),
            gallery.topAnchor.constraint(equalTo: paper.safeAreaLayoutGuide.topAnchor), gallery.bottomAnchor.constraint(equalTo: paper.bottomAnchor)
        ])
        gallery.retry.target = self; gallery.retry.action = #selector(retryLibrary)
        gallery.more.target = self; gallery.more.action = #selector(moreDocuments)
        [scroll, readerScroll, htmlReader.container, footer, reviewBar].forEach { $0.translatesAutoresizingMaskIntoConstraints = false; page.addSubview($0) }
        htmlReader.container.isHidden = true
        NSLayoutConstraint.activate([
            htmlReader.container.leadingAnchor.constraint(equalTo: readerScroll.leadingAnchor), htmlReader.container.trailingAnchor.constraint(equalTo: readerScroll.trailingAnchor),
            htmlReader.container.topAnchor.constraint(equalTo: readerScroll.topAnchor), htmlReader.container.bottomAnchor.constraint(equalTo: readerScroll.bottomAnchor)
        ])
        configureText(text, scroll: scroll); configureText(reader, scroll: readerScroll)
        text.isRichText = false; text.isEditable = false; text.allowsUndo = true; text.delegate = self
        text.registerForDraggedTypes([.fileURL, .png, .tiff])
        text.importImages = { [weak self] images, offset in
            guard let self else { return }
            self.imageFailure = nil
            self.imageQueue += images.map { ($0, offset) }
            self.updateStatus(); self.importNextImage()
        }
        text.isAutomaticQuoteSubstitutionEnabled = false; text.isAutomaticDashSubstitutionEnabled = false
        text.isAutomaticTextReplacementEnabled = false; text.isAutomaticSpellingCorrectionEnabled = false
        text.isAutomaticLinkDetectionEnabled = false; text.isContinuousSpellCheckingEnabled = true
        text.usesFindBar = true; text.isIncrementalSearchingEnabled = true; text.setAccessibilityLabel("Markdown editor")
        reader.isEditable = false; reader.usesFindBar = true; reader.delegate = self; reader.setAccessibilityLabel("Markdown preview")
        reader.linkTextAttributes = [.foregroundColor: NSColor.linkColor, .cursor: NSCursor.pointingHand]
        readerScroll.isHidden = true
        readerTop = readerScroll.topAnchor.constraint(equalTo: page.topAnchor)
        reviewBar.isHidden = true
        NSLayoutConstraint.activate([
            reviewBar.topAnchor.constraint(equalTo: page.topAnchor, constant: 10), reviewBar.leadingAnchor.constraint(equalTo: page.leadingAnchor, constant: 20),
            reviewBar.trailingAnchor.constraint(equalTo: page.trailingAnchor, constant: -20),
            scroll.leadingAnchor.constraint(equalTo: page.leadingAnchor), scroll.trailingAnchor.constraint(equalTo: page.trailingAnchor),
            scroll.topAnchor.constraint(equalTo: page.topAnchor), scroll.bottomAnchor.constraint(equalTo: footer.topAnchor, constant: -8),
            readerScroll.leadingAnchor.constraint(equalTo: scroll.leadingAnchor), readerScroll.trailingAnchor.constraint(equalTo: scroll.trailingAnchor),
            readerTop, readerScroll.bottomAnchor.constraint(equalTo: scroll.bottomAnchor),
            footer.leadingAnchor.constraint(equalTo: page.leadingAnchor, constant: 36), footer.trailingAnchor.constraint(equalTo: page.trailingAnchor, constant: -36), footer.bottomAnchor.constraint(equalTo: page.bottomAnchor, constant: -12)
        ])
        window.setContentSize(NSSize(width: 960, height: 740))
        window.contentView?.layoutSubtreeIfNeeded(); split.splitView.setPosition(264, ofDividerAt: 0)
        if quickView { split.splitViewItems.first?.isCollapsed = true } else { toggleFocus() }
        // AppKit prepares its overdraw region ahead of scrolling. Styling on
        // every bounds notification changes line heights during the gesture.
        text.prepareMarkdown = { [weak self] rect in self?.highlightVisible(rect) }
    }
    func toolbarDefaultItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        if quickView { return [.init("document-title"), .flexibleSpace, .init("outline"), .init("format"), .init("catch-up"), .init("reading")] }
        return [.init("library"), .sidebarTrackingSeparator, .init("document-title"), .flexibleSpace, .init("outline"), .init("format"), .init("sharing"), .init("catch-up"), .init("reading")]
    }
    func toolbarAllowedItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] { toolbarDefaultItemIdentifiers(toolbar) }
    func toolbar(_ toolbar: NSToolbar, itemForItemIdentifier identifier: NSToolbarItem.Identifier, willBeInsertedIntoToolbar flag: Bool) -> NSToolbarItem? {
        switch identifier.rawValue {
        case "library":
            libraryButton.label = "Library"; libraryButton.image = NSImage(systemSymbolName: "sidebar.left", accessibilityDescription: "Toggle library")
            libraryButton.target = self; libraryButton.action = #selector(toggleFocus); libraryButton.toolTip = "Show or hide library (⌘⇧F)"
            return libraryButton
        case "document-title":
            titleField.font = .systemFont(ofSize: 13, weight: .semibold); titleField.isBezeled = false; titleField.drawsBackground = false; titleField.delegate = self
            titleField.placeholderString = "Untitled"; titleField.lineBreakMode = .byTruncatingTail; titleField.setAccessibilityLabel("Document title")
            titleField.toolTip = "Document title"; titleField.translatesAutoresizingMaskIntoConstraints = false
            titleField.widthAnchor.constraint(equalToConstant: 280).isActive = true
            let item = NSToolbarItem(itemIdentifier: identifier); item.label = "Document title"; item.view = titleField; item.visibilityPriority = .high
            #if compiler(>=6.2)
            if #available(macOS 26.0, *) { item.isBordered = false }
            #endif
            return item
        case "outline":
            outline.label = "Outline"; outline.image = NSImage(systemSymbolName: "list.bullet", accessibilityDescription: "Document outline")
            outline.showsIndicator = false; outline.toolTip = "Jump to a heading"; outline.menu = NSMenu(title: "Outline")
            return outline
        case "catch-up":
            catchUpButton.label = "Read Aloud"
            catchUpButton.image = NSImage(systemSymbolName: "headphones", accessibilityDescription: "Read Aloud with Catch Up")
            catchUpButton.target = self; catchUpButton.action = #selector(catchUp)
            catchUpButton.toolTip = "Read Aloud with Catch Up, then talk about this document"
            catchUpButton.autovalidates = false
            return catchUpButton
        case "sharing":
            let item = NSToolbarItem(itemIdentifier: identifier); item.label = "Sync"
            item.image = NSImage(systemSymbolName: "arrow.triangle.2.circlepath", accessibilityDescription: "Sync artifact")
            item.target = self; item.action = #selector(syncArtifact); item.toolTip = "Sync saved Markdown to linked documents"
            return item
        case "format":
            let item = NSMenuToolbarItem(itemIdentifier: identifier); item.label = "Format"
            item.image = NSImage(systemSymbolName: "textformat", accessibilityDescription: "Format"); item.showsIndicator = false
            item.menu = NSMenu(title: "Format")
            // The native toolbar pull-down reserves its first item as the button title.
            item.menu.addItem(withTitle: "Format", action: nil, keyEquivalent: "")
            let commands: [(String, String, Bool)] = [("Bold", "b", false), ("Italic", "i", false), ("Strikethrough", "x", true), ("Link…", "k", false), ("Inline Code", "c", true), ("Heading 1", "1", false), ("Heading 2", "2", false), ("Heading 3", "3", false), ("Bullet List", "8", true), ("Numbered List", "7", true), ("Checklist", "l", true), ("Toggle Checked", "\r", false)]
            for (label, key, shift) in commands {
                let entry = NSMenuItem(title: label, action: #selector(formatCommand(_:)), keyEquivalent: key)
                entry.keyEquivalentModifierMask = shift ? [.command, .shift] : [.command]; entry.target = self; item.menu.addItem(entry)
            }
            return item
        case "reading":
            modes.label = "View"; modes.view = modeControl
            modeControl.selectedSegment = previewing ? 1 : 0; modeControl.target = self; modeControl.action = #selector(modeChanged)
            modeControl.setAccessibilityLabel("Document view"); modes.toolTip = "Switch editing and reading (⌘E)"
            #if compiler(>=6.2)
            if #available(macOS 26.0, *) { modes.isBordered = false }
            #endif
            return modes
        default: return nil
        }
    }
    @objc func syncArtifact() {
        guard gallery.isHidden, session.ready, !session.dirty, !syncingPublication, session.launch.file == nil, let id = session.launch.id, !id.isEmpty else { return }
        syncingPublication = true; updateStatus(); status.stringValue = "Syncing…"
        backend.request(["sync", id]) { [weak self] result in
            guard let self else { return }
            self.syncingPublication = false; self.updateStatus()
            switch result {
            case .success(let data):
                let value = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
                let artifact = value?["artifact"] as? [String: Any]
                let publications = artifact?["publications"] as? [[String: Any]] ?? []
                self.status.stringValue = publications.isEmpty ? "No linked documents. Link a destination through the CLI." : "Synced"
            case .failure(let error): self.status.stringValue = error.localizedDescription; self.status.textColor = .systemRed
            }
        }
    }
    @objc func formatCommand(_ sender: NSMenuItem) {
        guard gallery.isHidden && session.ready else { return }
        if sender.keyEquivalent != "\r" { writeMode() }
        _ = command(sender.keyEquivalent, shift: sender.keyEquivalentModifierMask.contains(.shift))
    }
    func configureText(_ view: NSTextView, scroll: NSScrollView) {
        scroll.hasVerticalScroller = true; scroll.autohidesScrollers = true; scroll.borderType = .noBorder
        scroll.scrollerStyle = .overlay; scroll.verticalLineScroll = 32
        scroll.wantsLayer = true
        view.frame = NSRect(x: 0, y: 0, width: 750, height: 600)
        view.isVerticallyResizable = true; view.isHorizontallyResizable = false; view.autoresizingMask = [.width]
        view.textContainer?.widthTracksTextView = true; view.textContainer?.containerSize = NSSize(width: 750, height: CGFloat.greatestFiniteMagnitude)
        view.textContainerInset = NSSize(width: max(32, (view.frame.width - 720) / 2), height: 40)
        view.font = .systemFont(ofSize: 16)
        let paragraph = NSMutableParagraphStyle(); paragraph.lineSpacing = 6
        view.defaultParagraphStyle = paragraph
        view.textColor = .textColor; view.backgroundColor = .textBackgroundColor
        scroll.documentView = view
    }
    func load(openInRead: Bool = true) {
        if session.ready { loaded(); session.flush(); return }
        if let file = session.launch.file {
            DispatchQueue.global(qos: .userInitiated).async { [weak self] in
                do {
                    let url = URL(fileURLWithPath: file).resolvingSymlinksInPath()
                    let values = try url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey])
                    guard values.isRegularFile == true, (values.fileSize ?? Int.max) <= 64 * 1024 * 1024 else { throw StorageError(description: "Open a regular Markdown or HTML file up to 64 MiB.") }
                    let data = try Data(contentsOf: url)
                    guard let body = String(data: data, encoding: .utf8) else { throw StorageError(description: "Documents must use UTF-8.") }
                    onMain {
                        guard let self else { return }; self.originalFile = data
                        self.session.launch.file = url.path
                        self.session.adopt(ArtifactDocument(id: "", title: self.session.launch.skillSession != nil ? (self.session.launch.title ?? url.deletingPathExtension().lastPathComponent) : url.deletingPathExtension().lastPathComponent, body: body, version: 0)); self.loaded(read: openInRead && self.session.launch.skillSession == nil)
                    }
                } catch { onMain { self?.showFailure(error) } }
            }
        } else if let id = session.launch.id {
            backend.request(["view", id]) { [weak self] result in
                guard let self else { return }
                do { self.session.adopt(try ArtifactBackend.document(result.get())); self.loaded(read: openInRead) } catch { self.showFailure(error) }
            }
        } else if session.launch.title != nil || session.launch.body != nil {
            session.adopt(ArtifactDocument(id: "", title: session.launch.title ?? "Untitled artifact", body: session.launch.body ?? "", version: 0))
            session.launch.id = nil; session.savedTitle = ""; session.savedBody = ""
            loaded(); session.flush()
        } else {
            loading = false; showLibrary()
        }
    }
    func loaded(read: Bool = false) {
        history.record(session.launch, title: session.title)
        gallery.isHidden = true; page.isHidden = false; setDocumentControls(true)
        loading = false; titleField.stringValue = session.title; titleField.isEditable = session.launch.file == nil
        highlightedCharacters.removeAll()
        text.layoutManager?.allowsNonContiguousLayout = session.body.utf16.count > 5_000_000
        text.string = session.body; bodyByteCount = session.body.utf8.count; text.isEditable = true; text.undoManager?.removeAllActions()
        text.setSelectedRange(NSRange(location: 0, length: 0)); text.scrollRangeToVisible(NSRange(location: 0, length: 0))
        if session.launch.file == nil, !(session.launch.id ?? "").isEmpty, FileManager.default.fileExists(atPath: spokenDraft.path) {
            pendingSpoken = try? JSONDecoder().decode(SpokenComment.self, from: Data(contentsOf: spokenDraft))
        }
        if let file = session.launch.file { if originalFile == nil { originalFile = Data(session.savedBody.utf8) }; window.representedURL = URL(fileURLWithPath: file) }
        updateStatus(); updateOutline(); highlightVisible()
        if let file = session.launch.file, fileWatcher == nil {
            fileWatcher = LocalFileWatch(URL(fileURLWithPath: file)) { [weak self] in self?.refreshLocalFile() }
        }
        if read { togglePreview() } else if present { window.makeFirstResponder(text) }
    }
    func refreshLocalFile() {
        guard let file = session.launch.file, !closed else { return }
        fileReloadTimer?.invalidate()
        if ProcessInfo.processInfo.systemUptime - window.lastScroll < 0.2 {
            fileReloadTimer = Timer.scheduledTimer(withTimeInterval: 0.2, repeats: false) { [weak self] _ in self?.refreshLocalFile() }
            return
        }
        fileReloadGeneration += 1; let generation = fileReloadGeneration
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let result = Result { () throws -> (Data, String) in
                let url = URL(fileURLWithPath: file)
                let values = try url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey])
                guard values.isRegularFile == true, let size = values.fileSize, size <= 64 * 1024 * 1024 else { throw StorageError(description: "File is unavailable or exceeds 64 MiB") }
                let data = try Data(contentsOf: url)
                guard data.count <= 64 * 1024 * 1024 else { throw StorageError(description: "File exceeds 64 MiB") }
                guard let body = String(data: data, encoding: .utf8) else { throw StorageError(description: "The changed file is not UTF-8 text. The previous version is still shown.") }
                return (data, body)
            }
            onMain {
                guard let self, !self.closed, generation == self.fileReloadGeneration else { return }
                if ProcessInfo.processInfo.systemUptime - self.window.lastScroll < 0.2 { self.refreshLocalFile(); return }
                do {
                    let (data, body) = try result.get()
                    guard data != self.originalFile else {
                        if !self.session.dirty && !self.session.saving { self.session.failure = nil; self.updateStatus() }
                        return
                    }
                    guard !self.session.saving else {
                        DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) { [weak self] in self?.refreshLocalFile() }
                        return
                    }
                    guard !self.session.dirty else {
                        self.session.timer?.invalidate()
                        throw StorageError(description: "This file changed elsewhere. Your draft is preserved. Save Copy or Reload.")
                    }
                    let selection = self.text.selectedRange(), position = self.scroll.contentView.bounds.origin
                    self.originalFile = data
                    self.session.adopt(ArtifactDocument(id: "", title: self.session.title, body: body, version: self.session.version + 1))
                    self.text.layoutManager?.allowsNonContiguousLayout = body.utf16.count > 5_000_000
                    self.text.string = body; self.bodyByteCount = data.count; self.text.undoManager?.removeAllActions()
                    self.highlightedCharacters.removeAll()
                    let location = min(selection.location, (body as NSString).length)
                    self.text.setSelectedRange(NSRange(location: location, length: min(selection.length, (body as NSString).length - location)))
                    self.scroll.contentView.scroll(to: position); self.scroll.reflectScrolledClipView(self.scroll.contentView)
                    self.updateOutline()
                    if self.previewing { self.renderPreview() } else { self.highlightVisible() }
                } catch { self.showFailure(error) }
            }
        }
    }
    func show() {
        closed = false
        if present {
            NSApp.setActivationPolicy(.regular)
            if window.isMiniaturized { window.deminiaturize(nil) }
            window.tabGroup?.selectedWindow = window
            window.makeKeyAndOrderFront(nil); NSApp.activate(ignoringOtherApps: true)
            Self.installMenu(for: self)
        }
    }
    func write(_ request: ArtifactSave, completion: @escaping (Result<ArtifactDocument, Error>) -> Void) {
        if let skillSession = session.launch.skillSession {
            do {
                let body = String(decoding: try JSONSerialization.data(withJSONObject: ["content": request.body, "request_id": request.requestID]), as: UTF8.self)
                backend.request(["editor-save", skillSession], body: body, command: "skill") { result in
                    completion(result.map { _ in ArtifactDocument(id: "", title: request.title, body: request.body, version: request.version + 1) })
                }
            } catch { completion(.failure(error)) }
            return
        }
        if let file = session.launch.file {
            let baseline = originalFile ?? Data(session.savedBody.utf8)
            DispatchQueue.global(qos: .userInitiated).async { [weak self] in
                do {
                    let url = URL(fileURLWithPath: file), data = Data(request.body.utf8)
                    let current = try Data(contentsOf: url)
                    guard current == baseline || current == data else { throw ArtifactWriteFailure(code: "conflict", message: "This file changed elsewhere. Save Copy or Reload; your draft is preserved.") }
                    try data.write(to: url, options: .atomic)
                    onMain { self?.originalFile = data; completion(.success(ArtifactDocument(id: "", title: request.title, body: request.body, version: request.version + 1))) }
                } catch { onMain { completion(.failure(error)) } }
            }
        } else {
            var operation: [String: Any] = ["title": request.title, "body": request.body]
            if let id = session.launch.id, !id.isEmpty { operation["command"] = "edit"; operation["id"] = id; operation["if_version"] = request.version }
            else {
                operation["command"] = "create"
                if let issue = session.launch.issue { operation["issue"] = issue }
            }
            do {
                let body = String(decoding: try JSONSerialization.data(withJSONObject: operation), as: UTF8.self)
                backend.request(["--request-id", request.requestID, "rpc"], body: body) { result in completion(result.flatMap { data in Result { try ArtifactBackend.document(data) } }) }
            } catch { completion(.failure(error)) }
        }
    }
    var sharedReview: Bool {
        previewing && gallery.isHidden && session.launch.file == nil && !(session.launch.id ?? "").isEmpty
    }
    var catchUpDocument: [String: String] {
        let id = session.launch.file.map { URL(fileURLWithPath: $0).absoluteString } ?? session.journal.absoluteString
        return ["id": id, "title": titleField.stringValue, "text": text.string]
    }
    @objc func catchUp() {
        guard catchUpButton.isEnabled, gallery.isHidden, session.ready else { return }
        let document = catchUpDocument
        endReview()
        startingCatchUp = true; updateStatus()
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let result = Result<Void, Error> {
                let data = try JSONSerialization.data(withJSONObject: document)
                guard data.count <= 1_000_000 else { throw StorageError(description: "Catch Up supports documents up to 1 MB.") }
                let process = Process(), input = Pipe(), output = Pipe()
                process.executableURL = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".local/bin/hey-talk")
                process.arguments = ["speech", "catch-up", "--document", "--json"]
                process.standardInput = input; process.standardOutput = output; process.standardError = output
                defer {
                    try? input.fileHandleForWriting.close(); try? output.fileHandleForReading.close()
                }
                try process.run()
                try input.fileHandleForWriting.write(contentsOf: data); try input.fileHandleForWriting.close()
                let response = try readScannerOutput(output.fileHandleForReading); process.waitUntilExit()
                let value = (try? JSONSerialization.jsonObject(with: response)) as? [String: Any]
                guard process.terminationStatus == 0, value?["ok"] as? Bool == true else {
                    throw StorageError(description: value?["error"] as? String ?? "Couldn’t start Catch Up. Check that Hey Talk is installed and up to date.")
                }
            }
            onMain {
                guard let self else { return }
                self.startingCatchUp = false; self.updateStatus()
                if case .failure(let error) = result { self.status.stringValue = error.localizedDescription; self.status.textColor = .systemRed }
            }
        }
    }
    var spokenDraft: URL {
        // Newly created notes can reopen with a different editor recovery ID.
        let key = [session.launch.project, session.launch.host ?? "", session.launch.id ?? ""].joined(separator: "\0")
        let name = SHA256.hash(data: Data(key.utf8)).map { String(format: "%02x", $0) }.joined()
        return session.journal.deletingLastPathComponent().appendingPathComponent(name + ".spoken")
    }
    func updateReviewControls() {
        reviewButton.isHidden = !sharedReview || htmlReader.document != nil
        reviewBar.isHidden = !sharedReview
        readerTop?.constant = sharedReview ? 36 : 0
        commentsButton.isHidden = !sharedReview
        micIcon.isHidden = reviewButton.isHidden || review == nil; micLabel.isHidden = micIcon.isHidden
        reviewButton.isEnabled = review != nil || (!postingSpoken && !session.dirty && previewSource == text.string && !reader.string.isEmpty)
        reviewButton.title = review != nil ? "Stop" : pendingSpoken != nil ? "Retry comment" : "Spoken comments"
        reviewButton.image = NSImage(systemSymbolName: review != nil ? "stop.fill" : pendingSpoken != nil ? "arrow.clockwise" : "play.fill", accessibilityDescription: nil)
    }
    func showMic(_ text: String, _ symbol: String, _ color: NSColor) {
        micLabel.stringValue = text; micLabel.textColor = color
        micIcon.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil); micIcon.contentTintColor = color
    }
    func reviewStatus(_ message: String) {
        status.stringValue = message; status.toolTip = message; status.textColor = .secondaryLabelColor
    }
    func highlightReview(_ range: NSRange) {
        if let old = reviewHighlight { reader.layoutManager?.removeTemporaryAttribute(.backgroundColor, forCharacterRange: old) }
        reviewHighlight = range
        reader.layoutManager?.addTemporaryAttribute(.backgroundColor, value: NSColor.systemYellow.withAlphaComponent(0.42), forCharacterRange: range)
        reader.scrollRangeToVisible(range)
    }
    func endReview(_ message: String = "") {
        review?.stop(); review = nil
        if let old = reviewHighlight, NSMaxRange(old) <= (reader.string as NSString).length {
            reader.layoutManager?.removeTemporaryAttribute(.backgroundColor, forCharacterRange: old)
        }
        reviewHighlight = nil; updateReviewControls()
        if !message.isEmpty { reviewStatus(message) }
    }
    @objc func playReview() {
        guard sharedReview else { return }
        if review != nil { endReview("Reading stopped."); return }
        if let pendingSpoken { saveSpoken(pendingSpoken); return }
        guard reviewButton.isEnabled else { return }
        let session = SpokenReview(self); review = session
        showMic("Starting…", "mic", .secondaryLabelColor)
        reviewStatus("Preparing microphone…"); updateReviewControls(); session.start()
    }
    func saveSpoken(_ comment: SpokenComment) {
        guard !postingSpoken, comment.id == session.launch.id else { return }
        let draft = spokenDraft
        pendingSpoken = comment
        do {
            try JSONEncoder().encode(comment).write(to: draft, options: .atomic)
            let operation = try comment.operation
            if review != nil { showMic("Saving", "square.and.arrow.down", .secondaryLabelColor) }
            postingSpoken = true; updateReviewControls(); reviewStatus(comment.line.map { "Saving comment · line \($0)" } ?? "Saving comment")
            backend.request(["--request-id", comment.requestID, "rpc"], body: operation) { [weak self] result in
                if case .success = result { try? FileManager.default.removeItem(at: draft) }
                guard let self else { return }
                self.postingSpoken = false
                switch result {
                case .success:
                    self.pendingSpoken = nil; self.reviewStatus(comment.line.map { "Comment saved · line \($0)" } ?? "Comment saved")
                    if self.commentPopover.isShown { self.discussion?.refresh() }
                    self.review?.resume(comment.line.map { "Saved on line \($0) · reading" } ?? "Comment saved · reading")
                case .failure(let error):
                    self.endReview("Comment kept for retry · \(error.localizedDescription)")
                }
                self.updateReviewControls()
            }
        } catch { endReview("Could not save comment · \(error.localizedDescription)") }
    }
    func prepareComments() -> ArtifactDiscussion? {
        guard sharedReview, let id = session.launch.id else { return nil }
        if discussion?.id != id { discussion = ArtifactDiscussion(backend: backend, id: id) }
        guard let discussion else { return nil }
        _ = discussion.view
        if discussion.input.string.isEmpty, discussion.pending == nil, discussion.replyTo == nil {
            discussion.clearTarget()
            let range = selectedBodyRange, text = reader.string as NSString
            if htmlReader.document == nil, previewSource != nil, range.length > 0, NSMaxRange(range) <= text.length {
                let quote = text.substring(with: range)
                guard quote.utf8.count <= 8192 else { reviewStatus("Select a shorter passage to comment, or clear the selection for a document note."); return nil }
                if !quote.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    discussion.quote = quote
                    // Limit context to this paragraph; other native blocks can contain list markers or attachments.
                    let start = text.lineRange(for: NSRange(location: range.location, length: 0)).location
                    let end = NSMaxRange(text.lineRange(for: NSRange(location: NSMaxRange(range) - 1, length: 1)))
                    let before = text.substring(with: NSRange(location: start, length: range.location - start))
                    discussion.prefix = String(before.replacingOccurrences(of: #"^(?:[•☑☐]|[0-9]+\.)\t"#, with: "", options: .regularExpression).suffix(80))
                    discussion.suffix = String(text.substring(with: NSRange(location: NSMaxRange(range), length: end - NSMaxRange(range))).prefix(80))
                }
            }
        }
        discussion.controls(); discussion.refresh(); return discussion
    }
    @objc func showReviewComments() {
        if commentPopover.isShown { commentPopover.performClose(nil); return }
        guard let discussion = prepareComments() else { return }
        commentPopover.contentViewController = discussion
        commentPopover.show(relativeTo: commentsButton.bounds, of: commentsButton, preferredEdge: .minY)
        discussion.view.window?.makeFirstResponder(discussion.input)
    }
    var selectedBodyRange: NSRange {
        let length = (reader.string as NSString).length, start = min(previewTitleLength, length)
        return NSIntersectionRange(reader.selectedRange(), NSRange(location: start, length: length - start))
    }
    func textViewDidChangeSelection(_ notification: Notification) {
        guard notification.object as? NSTextView === reader, sharedReview else { return }
        commentsButton.title = selectedBodyRange.length > 0 && htmlReader.document == nil ? "Comment on selection" : "Comments"
    }
    func updateStatus() {
        catchUpButton.isEnabled = gallery.isHidden && session.ready && !startingCatchUp && bodyByteCount > 0
        window.toolbar?.items.first { $0.itemIdentifier.rawValue == "sharing" }?.isEnabled = gallery.isHidden && session.ready && !session.dirty && !syncingPublication && session.launch.file == nil && session.launch.id != nil
        updateReviewControls()
        window.title = session.title
        window.tab.toolTip = session.launch.file ?? session.title
        recovery.isHidden = session.failure == nil; reload.isHidden = session.failure == nil
        if let failure = imageFailure ?? session.failure { status.stringValue = failure; status.textColor = .systemRed }
        else {
            status.textColor = .tertiaryLabelColor
            status.stringValue = !imageQueue.isEmpty ? "Attaching image…" : loading ? "Loading…" : ""
        }
        status.toolTip = status.stringValue
        if closed, !session.dirty, !session.saving { onClose() }
        importNextImage()
    }
    func importNextImage() {
        guard !importingImage, let item = imageQueue.first, session.ready else { return }
        let document = session.launch.file.map { URL(fileURLWithPath: $0) }, id = session.launch.id
        guard document != nil || !(id ?? "").isEmpty else { return }
        importingImage = true
        DispatchQueue.global(qos: .userInitiated).async {
            do {
                if let document {
                    let destination = try item.input.copy(beside: document)
                    onMain { self.finishImage(.success(destination)) }; return
                }
                let image = try item.input.contents()
                let directory = FileManager.default.temporaryDirectory.appendingPathComponent("hb-image-" + UUID().uuidString)
                try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
                let file = directory.appendingPathComponent(image.name)
                do { try image.data.write(to: file, options: .atomic) }
                catch { try? FileManager.default.removeItem(at: directory); throw error }
                self.backend.request(["upload", file.path, "--artifact", id!, "--request-id", UUID().uuidString], command: "attachment") { result in
                    defer { try? FileManager.default.removeItem(at: directory) }
                    self.finishImage(result.flatMap { data in Result {
                        guard let value = try JSONSerialization.jsonObject(with: data) as? [String: Any], let attachment = value["attachment"] as? [String: Any], let id = attachment["id"] as? String else { throw StorageError(description: "Attachment reply was incomplete") }
                        return "/attachments/" + id
                    } })
                }
            } catch { onMain { self.finishImage(.failure(error)) } }
        }
    }
    func finishImage(_ result: Result<String, Error>) {
        guard !imageQueue.isEmpty else { return }
        let item = imageQueue.removeFirst(); importingImage = false
        switch result {
        case .success(let destination):
            let insertion = min(item.offset, (text.string as NSString).length), caret = text.selectedRange()
            let markdown = "\n![" + ArtifactMarkdownText.escapedLabel(item.input.name) + "](<" + destination + ">)\n"
            let width = (markdown as NSString).length
            let start = caret.location >= insertion ? caret.location + width : caret.location
            let end = NSMaxRange(caret) >= insertion ? NSMaxRange(caret) + width : NSMaxRange(caret)
            let selection = NSRange(location: start, length: end - start)
            text.replace(NSRange(location: insertion, length: 0), with: markdown, selection: selection)
            if previewing { renderPreview() }
        case .failure:
            imageFailure = "Could not attach \(item.input.name). Drop it again to retry (up to 10 MiB)."
        }
        updateStatus()
    }
    func showFailure(_ error: Error) { session.failure = error.localizedDescription; updateStatus() }
    func textDidChange(_ notification: Notification) {
        guard notification.object as? NSTextView === text else { return }
        highlightedCharacters.removeAll()
        if review != nil { endReview("Document changed. Restart review.") }
        session.change(title: titleField.stringValue, body: text.string)
        outlineGeneration += 1
        highlightVisible(); renderTimer?.invalidate()
        renderTimer = Timer.scheduledTimer(withTimeInterval: 0.25, repeats: false) { [weak self] _ in self?.updateOutline() }
    }
    func textView(_ textView: NSTextView, shouldChangeTextIn affectedCharRange: NSRange, replacementString: String?) -> Bool {
        guard textView === text, let replacementString else { return true }
        let bytes = bodyByteCount - (text.string as NSString).substring(with: affectedCharRange).utf8.count + replacementString.utf8.count
        let limit = session.launch.file == nil ? 1024 * 1024 : 64 * 1024 * 1024
        if bytes > limit { status.stringValue = "This document has reached its size limit."; NSSound.beep(); return false }
        let delta = (replacementString as NSString).length - affectedCharRange.length
        text.layoutManager?.allowsNonContiguousLayout = (text.string as NSString).length + delta > 5_000_000
        func adjusted(_ offset: Int) -> Int {
            if offset >= NSMaxRange(affectedCharRange) { return offset + delta }
            return offset > affectedCharRange.location ? affectedCharRange.location + (replacementString as NSString).length : offset
        }
        for index in imageQueue.indices {
            imageQueue[index].offset = adjusted(imageQueue[index].offset)
        }
        if let range = linkRange { let start = adjusted(range.location); linkRange = NSRange(location: start, length: max(0, adjusted(NSMaxRange(range)) - start)) }
        bodyByteCount = bytes
        return true
    }
    func controlTextDidChange(_ notification: Notification) {
        if notification.object as? NSTextField === linkURLField {
            linkDialog?.buttons.first?.isEnabled = !(linkURLField?.stringValue.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true)
            return
        }
        if notification.object as? NSSearchField === search {
            refreshRecentDocuments()
            searchTimer?.invalidate(); searchTimer = Timer.scheduledTimer(withTimeInterval: 0.2, repeats: false) { [weak self] _ in self?.refreshLibrary() }
        } else if notification.object as? NSTextField === titleField {
            session.change(title: titleField.stringValue, body: text.string)
            if previewing, previewSource != nil, htmlReader.document == nil, let storage = reader.textStorage {
                if review != nil { endReview() }
                storage.deleteCharacters(in: NSRange(location: 0, length: previewTitleLength))
                updateReadTitle(in: storage)
            }
        }
    }
    static let highlightRules: [(NSRegularExpression, NSColor, NSFont?)] = ([
            ("(?m)^# .+$", .labelColor, .systemFont(ofSize: 30, weight: .bold)),
            ("(?m)^## .+$", .labelColor, .systemFont(ofSize: 22, weight: .semibold)),
            ("(?m)^#{3,6} .+$", .labelColor, .systemFont(ofSize: 18, weight: .semibold)),
            ("`[^`\\n]+`", .secondaryLabelColor, .monospacedSystemFont(ofSize: 14, weight: .regular)),
            ("\\*\\*[^*\\n]+\\*\\*", .labelColor, .systemFont(ofSize: 16, weight: .semibold)),
            ("\\[[^]\\n]+\\]\\([^)\\n]+\\)", .linkColor, nil),
            ("(?m)^#{1,6} ", .tertiaryLabelColor, .monospacedSystemFont(ofSize: 14, weight: .regular)),
            ("(?m)^[ \\t]*(?:[-*+] |[0-9]+\\. |>|```)|\\*{2}|\\|", .tertiaryLabelColor, nil)
    ] as [(String, NSColor, NSFont?)]).map { (try! NSRegularExpression(pattern: $0.0), $0.1, $0.2) }
    func highlightVisible(_ preparedRect: NSRect? = nil) {
        guard !loading, !previewing, !highlighting, let manager = text.layoutManager, let container = text.textContainer, let storage = text.textStorage else { return }
        highlighting = true; defer { highlighting = false }
        var rect = preparedRect ?? text.visibleRect; rect.origin.x -= text.textContainerOrigin.x; rect.origin.y -= text.textContainerOrigin.y
        let glyphs = manager.glyphRange(forBoundingRect: rect, in: container)
        let visible = manager.characterRange(forGlyphRange: glyphs, actualGlyphRange: nil)
        let source = text.string as NSString
        guard visible.location <= source.length else { return }
        let range = source.paragraphRange(for: visible)
        guard range.length <= 65536 else { return }
        let indices = range.location..<NSMaxRange(range)
        guard !highlightedCharacters.contains(integersIn: indices) else { return }
        // Colors are temporary. Fonts must live in storage for TextKit to measure headings.
        // Attribute-only edits never enter the plain-text undo or autosave stream.
        manager.removeTemporaryAttribute(.foregroundColor, forCharacterRange: range)
        manager.removeTemporaryAttribute(.strikethroughStyle, forCharacterRange: range)
        manager.removeTemporaryAttribute(ArtifactMarkdownText.ruleAttribute, forCharacterRange: range)
        let visibleSource = source.substring(with: range)
        let desired = NSMutableAttributedString(string: visibleSource, attributes: [.font: NSFont.systemFont(ofSize: 16), .paragraphStyle: text.defaultParagraphStyle ?? NSParagraphStyle.default])
        let strikes = try! NSRegularExpression(pattern: #"(?<![\\~])~~([^~\n]+)~~(?!~)"#)
        let code = try! NSRegularExpression(pattern: #"`+[^`\n]*`+"#)
        let codeRanges = code.matches(in: visibleSource, range: NSRange(location: 0, length: desired.length)).map(\.range)
        for match in strikes.matches(in: visibleSource, range: NSRange(location: 0, length: desired.length)) {
            guard !codeRanges.contains(where: { NSIntersectionRange($0, match.range).length > 0 }) else { continue }
            let interior = match.range(at: 1)
            manager.addTemporaryAttribute(.strikethroughStyle, value: NSUnderlineStyle.single.rawValue, forCharacterRange: NSRange(location: range.location + interior.location, length: interior.length))
            for offset in [match.range.location, NSMaxRange(match.range) - 2] {
                manager.addTemporaryAttribute(.foregroundColor, value: NSColor.tertiaryLabelColor, forCharacterRange: NSRange(location: range.location + offset, length: 2))
            }
        }
        for (regex, color, font) in Self.highlightRules {
            for match in regex.matches(in: visibleSource, range: NSRange(location: 0, length: (visibleSource as NSString).length)) {
                let matchRange = NSRange(location: range.location + match.range.location, length: match.range.length)
                manager.addTemporaryAttribute(.foregroundColor, value: color, forCharacterRange: matchRange)
                if let font { desired.addAttribute(.font, value: font, range: match.range) }
            }
        }
        let rules = try! NSRegularExpression(pattern: #"(?m)^ {0,3}(?:(?:-[ \t]*){3,}|(?:\*[ \t]*){3,}|(?:_[ \t]*){3,})$"#)
        for rule in rules.matches(in: visibleSource, range: NSRange(location: 0, length: desired.length)) {
            let absolute = NSRange(location: range.location + rule.range.location, length: rule.range.length)
            guard !text.insideCodeFence(at: absolute.location) else { continue }
            // Dashes immediately below paragraph text are a Setext heading.
            if source.substring(with: absolute).trimmingCharacters(in: .whitespaces).first == "-", absolute.location > 0 {
                let previous = source.substring(with: source.lineRange(for: NSRange(location: absolute.location - 1, length: 0)))
                if !previous.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { continue }
            }
            manager.addTemporaryAttribute(ArtifactMarkdownText.ruleAttribute, value: true, forCharacterRange: absolute)
            manager.addTemporaryAttribute(.foregroundColor, value: NSColor.clear, forCharacterRange: absolute)
        }
        let tableRows = try! NSRegularExpression(pattern: "(?m)^\\|[^\\n]*\\|[ \\t]*$")
        for row in tableRows.matches(in: visibleSource, range: NSRange(location: 0, length: desired.length)) {
            let paragraph = NSMutableParagraphStyle(); paragraph.lineSpacing = 5; paragraph.paragraphSpacing = 12
            desired.addAttributes([.font: NSFont.systemFont(ofSize: 15), .paragraphStyle: paragraph], range: row.range)
            let value = (visibleSource as NSString).substring(with: row.range) as NSString
            let divider = value.range(of: "|", range: NSRange(location: 1, length: max(0, value.length - 1)))
            if divider.location != NSNotFound {
                desired.addAttribute(.font, value: NSFont.systemFont(ofSize: 15, weight: .semibold), range: NSRange(location: row.range.location + 1, length: divider.location - 1))
            }
        }
        var updates: [(NSAttributedString.Key, NSRange, Any)] = []
        for key in [NSAttributedString.Key.font, .paragraphStyle] {
            desired.enumerateAttribute(key, in: NSRange(location: 0, length: desired.length)) { value, localRange, _ in
                guard let value else { return }
                let absolute = NSRange(location: range.location + localRange.location, length: localRange.length)
                storage.enumerateAttribute(key, in: absolute) { existing, run, _ in
                    if (existing as? NSObject)?.isEqual(value) != true { updates.append((key, run, value)) }
                }
            }
        }
        if !updates.isEmpty {
            storage.beginEditing()
            for (key, run, value) in updates { storage.addAttribute(key, value: value, range: run) }
            storage.endEditing()
        }
        highlightedCharacters.insert(integersIn: indices)
        text.typingAttributes = [.font: NSFont.systemFont(ofSize: 16), .foregroundColor: NSColor.textColor, .paragraphStyle: text.defaultParagraphStyle ?? NSParagraphStyle.default]
    }
    func updateOutline() {
        outlineGeneration += 1
        let generation = outlineGeneration, value = text.string
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let source = value as NSString
            let regex = try! NSRegularExpression(pattern: "(?m)^(#{1,6}) (.+)$")
            var headings: [(String, NSRange)] = []
            regex.enumerateMatches(in: value, range: NSRange(location: 0, length: source.length)) { match, _, stop in
                guard let match else { return }
                headings.append((source.substring(with: match.range(at: 2)), match.range))
                if headings.count >= 500 { stop.pointee = true }
            }
            onMain {
                guard let self, generation == self.outlineGeneration, !self.closed else { return }
                self.headings = headings
                self.outline.menu.removeAllItems()
                self.outline.menu.addItem(withTitle: "Outline", action: nil, keyEquivalent: "")
                if headings.isEmpty { self.outline.menu.addItem(withTitle: "No headings", action: nil, keyEquivalent: "") }
                for (index, heading) in headings.enumerated() {
                    let item = NSMenuItem(title: heading.0, action: #selector(self.jumpHeading(_:)), keyEquivalent: "")
                    item.tag = index; item.target = self; self.outline.menu.addItem(item)
                }
            }
        }
    }
    @objc func jumpHeading(_ sender: NSMenuItem) {
        let index = sender.tag
        guard headings.indices.contains(index) else { return }
        if previewing { togglePreview() }; text.setSelectedRange(headings[index].1); text.scrollRangeToVisible(headings[index].1); window.makeFirstResponder(text)
    }
    @objc func modeChanged() { if (modeControl.selectedSegment == 1) != previewing { togglePreview() } }
    func togglePreview() {
        guard session.ready && gallery.isHidden else { return }; commentPopover.performClose(nil); previewing.toggle()
        endReview(); updateStatus()
        modeControl.selectedSegment = previewing ? 1 : 0
        scroll.isHidden = previewing; readerScroll.isHidden = !previewing
        if !previewing {
            if htmlReader.document != nil { previewSource = nil }
            htmlReader.clear()
        }
        if previewing {
            if previewSource != text.string { renderPreview() }
            window.makeFirstResponder(reader)
        } else { window.makeFirstResponder(text); highlightVisible() }
    }
    func renderPreview() {
        endReview()
        renderGeneration += 1; let generation = renderGeneration, source = session.body, executable = backend.cli
        if reader.string.isEmpty { reader.string = "Rendering…" }
        NativeMarkdownRenderer.queue.addOperation { [weak self] in
            let root = FileManager.default.temporaryDirectory.appendingPathComponent("hb-editor-preview-" + UUID().uuidString)
            defer { try? FileManager.default.removeItem(at: root) }
            do {
                let data: Data
                if let cached = NativeMarkdownRenderer.cache.object(forKey: source as NSString) { data = cached as Data }
                else {
                    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
                    let input = root.appendingPathComponent("input.md"), output = root.appendingPathComponent("output.json")
                    try Data(source.utf8).write(to: input)
                    let process = Process(); process.executableURL = URL(fileURLWithPath: executable); process.arguments = ["render-markdown", input.path, output.path, "--native"]
                    process.standardError = FileHandle.nullDevice; process.standardOutput = FileHandle.nullDevice
                    let done = DispatchSemaphore(value: 0); process.terminationHandler = { _ in done.signal() }; try process.run()
                    if done.wait(timeout: .now() + 15) != .success { process.terminate(); if done.wait(timeout: .now() + 2) != .success { kill(process.processIdentifier, SIGKILL); process.waitUntilExit() }; throw StorageError(description: "Preview timed out") }
                    guard process.terminationStatus == 0 else { throw StorageError(description: "Preview unavailable") }
                    guard let size = try output.resourceValues(forKeys: [.fileSizeKey]).fileSize, size <= 32 * 1024 * 1024 else { throw StorageError(description: "Preview exceeds 32 MiB") }
                    data = try Data(contentsOf: output)
                    NativeMarkdownRenderer.cache.setObject(data as NSData, forKey: source as NSString, cost: data.count)
                }
                let node = try JSONDecoder().decode(NativeMarkdownNode.self, from: data)
                let rendered = node.web == nil ? NativeMarkdownRenderer.render(node, localImages: true) : nil
                onMain {
                    guard let self, !self.closed, generation == self.renderGeneration, source == self.session.body else { return }
                    if self.previewSource != nil, ProcessInfo.processInfo.systemUptime - self.window.lastScroll < 0.2 {
                        self.renderTimer?.invalidate()
                        self.renderTimer = Timer.scheduledTimer(withTimeInterval: 0.2, repeats: false) { [weak self] _ in self?.renderPreview() }
                        return
                    }
                    let selection = self.previewSource == nil ? NSRange(location: 0, length: 0) : self.reader.selectedRange()
                    let position = self.readerScroll.contentView.bounds.origin
                    self.installPreview(node, source: source, rendered: rendered); self.loadPreviewImages(generation: generation)
                    let length = (self.reader.string as NSString).length, location = min(selection.location, length)
                    self.reader.setSelectedRange(NSRange(location: location, length: min(selection.length, length - location)))
                    if let container = self.reader.textContainer {
                        self.reader.layoutManager?.ensureLayout(forBoundingRect: NSRect(origin: position, size: self.readerScroll.contentSize), in: container)
                    }
                    self.readerScroll.contentView.scroll(to: position); self.readerScroll.reflectScrolledClipView(self.readerScroll.contentView)
                }
            } catch { onMain {
                guard let self, !self.closed, generation == self.renderGeneration, source == self.session.body else { return }
                if self.previewSource == nil { self.reader.string = source; self.status.stringValue = "Preview unavailable · showing source" }
                else { self.status.stringValue = "Could not refresh preview · previous version shown" }
            } }
        }
    }
    func installPreview(_ node: NativeMarkdownNode, source: String, rendered: NSAttributedString? = nil) {
        defer { updateReviewControls() }
        if let web = node.web {
            guard previewing else { previewSource = nil; return }
            readerScroll.isHidden = true; htmlReader.container.isHidden = !previewing
            htmlReader.load(web); window.webScrollView = htmlReader.view; previewSource = source
            if previewing { window.makeFirstResponder(htmlReader.view) }
            return
        }
        htmlReader.clear(); readerScroll.isHidden = !previewing
        let rendered = NSMutableAttributedString(attributedString: rendered ?? NativeMarkdownRenderer.render(node, localImages: true))
        rendered.enumerateAttribute(.nativeTaskLine, in: NSRange(location: 0, length: rendered.length)) { value, range, _ in
            guard let line = value as? Int else { return }
            rendered.addAttributes([.link: "hey-boss-checklist:\(line)", .toolTip: "Check or uncheck (⌘Return)"], range: range)
        }
        updateReadTitle(in: rendered)
        // Estimated heights can move the viewport as TextKit fills layout gaps.
        // Keep ordinary documents stable; use sparse layout only for huge files.
        reader.layoutManager?.allowsNonContiguousLayout = rendered.length > 5_000_000
        reader.textStorage?.setAttributedString(rendered); previewSource = source
    }
    private func updateReadTitle(in rendered: NSMutableAttributedString) {
        previewTitleLength = 0
        if rendered.length > 0, rendered.attribute(.nativeHeading, at: 0, effectiveRange: nil) != nil { return }
        let title = session.title.trimmingCharacters(in: .whitespacesAndNewlines)
        let first = rendered.mutableString.substring(with: rendered.mutableString.lineRange(for: NSRange(location: 0, length: 0))).trimmingCharacters(in: .whitespacesAndNewlines)
        previewTitleLength = 0
        if !title.isEmpty && first.caseInsensitiveCompare(title) != .orderedSame {
            let paragraph = NSMutableParagraphStyle(); paragraph.paragraphSpacing = 10
            let heading = NSAttributedString(string: title + "\n", attributes: [.font: NSFont.systemFont(ofSize: 30, weight: .semibold), .foregroundColor: NSColor.textColor, .paragraphStyle: paragraph])
            rendered.insert(heading, at: 0); previewTitleLength = heading.length
        }
    }
    @discardableResult func togglePreviewTask(at index: Int) -> Bool {
        guard previewSource == text.string, let storage = reader.textStorage, index >= 0, index < storage.length,
              let line = storage.attribute(.sourceStart, at: index, effectiveRange: nil) as? Int, line > 0 else { return false }
        let source = text.string as NSString
        var offset = 0
        for _ in 1..<line {
            guard offset < source.length else { return false }
            offset = NSMaxRange(source.lineRange(for: NSRange(location: offset, length: 0)))
        }
        guard let marker = text.taskMarker(at: offset), text.toggleTask(at: offset) else { return false }
        let checked = (text.string as NSString).substring(with: NSRange(location: marker.location + 1, length: 1)) != " "
        // Completion changes one character, so source lines and preview layout stay valid.
        storage.enumerateAttribute(.nativeTaskLine, in: NSRange(location: 0, length: storage.length)) { value, range, _ in
            if value as? Int == line { storage.replaceCharacters(in: range, with: checked ? "☑" : "☐") }
        }
        previewSource = text.string
        return true
    }
    func textView(_ textView: NSTextView, clickedOnLink link: Any, at charIndex: Int) -> Bool {
        guard textView === reader, charIndex >= 0, charIndex < reader.textStorage!.length,
              reader.textStorage?.attribute(.nativeTaskLine, at: charIndex, effectiveRange: nil) != nil else { return false }
        _ = togglePreviewTask(at: charIndex)
        return true
    }
    func loadPreviewImages(generation: Int) {
        if !htmlReader.container.isHidden { return }
        guard let storage = reader.textStorage else { return }
        if previewImages.count > 64 { previewImages.removeAll() }
        storage.enumerateAttribute(.nativeImageURL, in: NSRange(location: 0, length: storage.length)) { value, range, _ in
            guard let url = value as? URL, let attachment = storage.attribute(.attachment, at: range.location, effectiveRange: nil) as? NSTextAttachment else { return }
            if let image = self.previewImages[url] { attachment.image = image; return }
            let display: (Data?) -> Void = { [weak self, weak attachment] data in
                guard let data, data.count <= 10 * 1024 * 1024, let image = boundedIconImage(data, maximumPixelSize: 2000) else { return }
                onMain {
                    guard let self, let attachment, generation == self.renderGeneration, !self.closed else { return }
                    self.previewImages[url] = image; attachment.image = image; self.resizePreviewImages()
                }
            }
            if url.relativeString.hasPrefix("/attachments/f-"), self.session.launch.file == nil {
                let id = url.lastPathComponent
                let directory = FileManager.default.temporaryDirectory.appendingPathComponent("hb-preview-image-" + UUID().uuidString)
                let output = directory.appendingPathComponent("image")
                do { try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700]) }
                catch { return }
                self.backend.request(["download", id, "--output", output.path], command: "attachment") { result in
                    DispatchQueue.global(qos: .userInitiated).async {
                        defer { try? FileManager.default.removeItem(at: directory) }
                        if case .success = result { display(try? Data(contentsOf: output)) }
                    }
                }
            } else if let file = self.session.launch.file, url.scheme == nil || url.isFileURL {
                let resolved = url.isFileURL ? url : URL(string: url.relativeString, relativeTo: URL(fileURLWithPath: file).deletingLastPathComponent().appendingPathComponent(""))!.absoluteURL
                DispatchQueue.global(qos: .userInitiated).async {
                    guard let size = try? resolved.resourceValues(forKeys: [.fileSizeKey]).fileSize, size <= 10 * 1024 * 1024 else { return }
                    display(try? Data(contentsOf: resolved))
                }
            } else if ["https", "http"].contains(url.scheme ?? "") {
                var request = URLRequest(url: url); request.timeoutInterval = 15
                URLSession.shared.dataTask(with: request) { data, _, _ in display(data) }.resume()
            }
        }
        resizePreviewImages()
    }
    func resizePreviewImages() {
        guard let storage = reader.textStorage else { return }
        let width = max(80, readerScroll.contentSize.width - reader.textContainerInset.width * 2)
        storage.enumerateAttribute(.attachment, in: NSRange(location: 0, length: storage.length)) { value, range, _ in
            guard let attachment = value as? NSTextAttachment, let image = attachment.image, image.size.width > 0 else { return }
            let scale = min(1, width / image.size.width)
            attachment.bounds = NSRect(x: 0, y: 0, width: image.size.width * scale, height: image.size.height * scale)
            reader.layoutManager?.invalidateLayout(forCharacterRange: range, actualCharacterRange: nil)
            reader.layoutManager?.invalidateDisplay(forCharacterRange: range)
        }
    }
    func loadHTMLImage(_ source: String, reply: @escaping (Data?) -> Void) {
        guard let url = URL(string: source) else { reply(nil); return }
        let finish: (Data?) -> Void = { data in
            DispatchQueue.global(qos: .userInitiated).async {
                guard let data, data.count <= 10 * 1024 * 1024, let image = boundedIconImage(data, maximumPixelSize: 2000),
                      let tiff = image.tiffRepresentation, let bitmap = NSBitmapImageRep(data: tiff) else { reply(nil); return }
                reply(bitmap.representation(using: .png, properties: [:]))
            }
        }
        if source.hasPrefix("/attachments/f-"), session.launch.file == nil {
            let directory = FileManager.default.temporaryDirectory.appendingPathComponent("hb-html-image-" + UUID().uuidString)
            let output = directory.appendingPathComponent("image")
            do { try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700]) }
            catch { reply(nil); return }
            backend.request(["download", url.lastPathComponent, "--output", output.path], command: "attachment") { result in
                DispatchQueue.global(qos: .userInitiated).async {
                    defer { try? FileManager.default.removeItem(at: directory) }
                    if case .success = result { finish(try? Data(contentsOf: output)) } else { reply(nil) }
                }
            }
        } else if let file = session.launch.file, url.scheme == nil || url.isFileURL {
            let resolved = url.isFileURL ? url : URL(string: source, relativeTo: URL(fileURLWithPath: file).deletingLastPathComponent().appendingPathComponent(""))!.absoluteURL
            DispatchQueue.global(qos: .userInitiated).async {
                guard let size = try? resolved.resourceValues(forKeys: [.fileSizeKey]).fileSize, size <= 10 * 1024 * 1024 else { reply(nil); return }
                finish(try? Data(contentsOf: resolved))
            }
        } else if ["https", "http"].contains(url.scheme ?? "") {
            var request = URLRequest(url: url); request.timeoutInterval = 15
            URLSession.shared.dataTask(with: request) { data, _, _ in finish(data) }.resume()
        } else { reply(nil) }
    }
    func refreshProjects() {
        backend.request(["projects"], command: "issue") { [weak self] result in
            guard let self else { return }
            do {
                struct Projects: Decodable { let projects: [QuickIssueProject] }
                let projects = try JSONDecoder().decode(Projects.self, from: result.get()).projects
                let names = Dictionary(grouping: projects, by: \.name)
                let resolveProject = self.libraryProject == "global"
                if resolveProject, let project = projects.first { self.libraryProject = project.id }
                self.projectPicker.removeAllItems()
                for project in projects {
                    let duplicate = (names[project.name]?.count ?? 0) > 1
                    self.projectPicker.addItem(withTitle: duplicate ? project.id : project.name)
                    self.projectPicker.lastItem?.representedObject = project.id
                    self.projectPicker.lastItem?.toolTip = project.id
                }
                if self.libraryProject != "global" && !projects.contains(where: { $0.id == self.libraryProject }) {
                    self.projectPicker.addItem(withTitle: self.libraryProject)
                    self.projectPicker.lastItem?.representedObject = self.libraryProject
                }
                self.projectPicker.itemArray.forEach { $0.image = NSImage(systemSymbolName: "folder", accessibilityDescription: nil) }
                self.projectPicker.select(self.projectPicker.itemArray.first { $0.representedObject as? String == self.libraryProject })
                self.projectPicker.toolTip = self.libraryProject == "global" ? nil : self.libraryProject
                if resolveProject { self.refreshLibrary() } else { self.renderLibrary() }
            } catch {
                self.projectPicker.toolTip = "Couldn’t load projects. Choose All documents to retry."
                if self.libraryProject == "global" { self.libraryFailed = true; self.renderLibrary() }
            }
        }
    }
    @objc func selectProject() {
        guard let project = projectPicker.selectedItem?.representedObject as? String, project != libraryProject else { return }
        session.flush(); libraryProject = project; projectPicker.toolTip = project
        searchTimer?.invalidate(); search.stringValue = ""
        refreshRecentDocuments(); showLibrary(); refreshLibrary()
    }
    func setDocumentControls(_ enabled: Bool) {
        if let toolbar = window.toolbar {
            let controls = ["outline", "format", "sharing", "catch-up", "reading"]
            if enabled {
                for identifier in toolbarDefaultItemIdentifiers(toolbar) where controls.contains(identifier.rawValue) && !toolbar.items.contains(where: { $0.itemIdentifier == identifier }) {
                    toolbar.insertItem(withItemIdentifier: identifier, at: toolbar.items.count)
                }
            } else {
                for index in toolbar.items.indices.reversed() where controls.contains(toolbar.items[index].itemIdentifier.rawValue) { toolbar.removeItem(at: index) }
            }
        }
        modeControl.isEnabled = enabled; outline.isEnabled = enabled
        catchUpButton.isEnabled = enabled && session.ready && !startingCatchUp && bodyByteCount > 0
        window.toolbar?.items.first { $0.itemIdentifier.rawValue == "sharing" }?.isEnabled = enabled && !session.dirty && !syncingPublication && session.launch.file == nil && session.launch.id != nil
        window.toolbar?.items.first { $0.itemIdentifier.rawValue == "format" }?.isEnabled = enabled
    }
    @objc func showLibrary() {
        guard !quickView else { return }
        commentPopover.performClose(nil); endReview(); session.flush(); gallery.isHidden = false; page.isHidden = true
        titleField.stringValue = ""; titleField.placeholderString = ""; titleField.isEditable = false
        setDocumentControls(false)
        if focusMode { toggleFocus() }
        table.deselectAll(nil); renderLibrary(); window.makeFirstResponder(nil)
    }
    @objc func retryLibrary() { refreshLibrary(); refreshProjects() }
    @objc func returnToLibrary() { showLibrary(); retryLibrary() }
    @objc func moreDocuments() { if !libraryLoading && libraryMore { refreshLibrary(append: true) } }
    func renderLibrary() {
        gallery.update(documents, project: libraryProject == "global" ? "" : projectPicker.titleOfSelectedItem ?? libraryProject, query: search.stringValue, loading: libraryLoading, failed: libraryFailed, hasMore: libraryMore) { [weak self] id in self?.openDocument(id) }
    }
    func refreshLibrary(append: Bool = false) {
        guard libraryProject != "global" else { renderLibrary(); return }
        listGeneration += 1; let generation = listGeneration
        libraryLoading = true; libraryFailed = false
        if !append { documents = []; libraryMore = false; table.reloadData(); gallery.scroll.contentView.scroll(to: .zero) }
        renderLibrary()
        let context = ArtifactLaunch(project: libraryProject, host: session.launch.host)
        ArtifactBackend(context, cli: backend.cli).request(["list", "--query", search.stringValue, "--offset", String(documents.count)]) { [weak self] result in
            guard let self, generation == self.listGeneration else { return }
            self.libraryLoading = false
            do {
                struct Response: Decodable { let artifacts: [ArtifactLibraryDocument]; let more: Bool? }
                let response = try JSONDecoder().decode(Response.self, from: result.get())
                self.documents += response.artifacts.filter { row in !self.documents.contains { $0.id == row.id } }
                self.libraryMore = response.more == true
                self.table.reloadData()
            } catch { self.libraryFailed = true }
            self.renderLibrary()
        }
    }
    @objc func refreshRecentDocuments() {
        updatingRecentDocuments = true; defer { updatingRecentDocuments = false }
        recentDocuments = history.read().filter {
            search.stringValue.isEmpty || ($0.title ?? "").localizedCaseInsensitiveContains(search.stringValue) || ($0.file ?? $0.project).localizedCaseInsensitiveContains(search.stringValue)
        }
        table.reloadData(); recentEmpty.isHidden = !recentDocuments.isEmpty
        recentEmpty.stringValue = search.stringValue.isEmpty ? "Opened documents appear here" : "No recent matches"
    }
    func numberOfRows(in tableView: NSTableView) -> Int { recentDocuments.count }
    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        let identifier = NSUserInterfaceItemIdentifier("artifact-row")
        let cell = tableView.makeView(withIdentifier: identifier, owner: self) as? LibraryRow ?? LibraryRow(frame: .zero)
        let document = recentDocuments[row]
        cell.identifier = identifier; cell.textField?.stringValue = document.title ?? "Untitled"
        cell.toolTip = document.file ?? [document.host, document.project].compactMap { $0 }.joined(separator: " · ")
        cell.detail.stringValue = document.file.map { URL(fileURLWithPath: $0).deletingLastPathComponent().lastPathComponent } ?? document.project.replacingOccurrences(of: "named:", with: "")
        return cell
    }
    func tableViewSelectionDidChange(_ notification: Notification) { if table.selectedRow >= 0 { openSelection() } }
    @objc func openSelection() {
        guard !updatingRecentDocuments, recentDocuments.indices.contains(table.selectedRow) else { return }
        let launch = recentDocuments[table.selectedRow]
        if ArtifactRecentDocuments.same(launch, session.launch), session.ready { revealDocument() }
        else { session.flush(); onOpen(launch) }
    }
    func openDocument(_ id: String) {
        if id == session.launch.id && libraryProject == session.launch.project && session.ready {
            revealDocument(); return
        }
        session.flush(); onOpen(ArtifactLaunch(project: libraryProject, id: id, host: session.launch.host))
    }
    func revealDocument() {
        guard session.ready else { return }
        history.record(session.launch, title: session.title)
        gallery.isHidden = true; page.isHidden = false; setDocumentControls(true)
        titleField.stringValue = session.title; titleField.isEditable = session.launch.file == nil
        window.makeFirstResponder(previewing ? reader : text)
    }
    func control(_ control: NSControl, textView: NSTextView, doCommandBy selector: Selector) -> Bool {
        if control === search, selector == #selector(NSResponder.insertNewline(_:)), !recentDocuments.isEmpty { onOpen(recentDocuments[0]); return true }
        if control === search, selector == #selector(NSResponder.insertNewline(_:)), !documents.isEmpty { openDocument(documents[0].id); return true }
        if control === search, selector == #selector(NSResponder.moveDown(_:)), !recentDocuments.isEmpty { window.makeFirstResponder(table); table.selectRowIndexes(IndexSet(integer: 0), byExtendingSelection: false); return true }
        return false
    }
    @objc func toggleFocus() {
        guard !quickView else { return }
        split.splitViewItems[0].isCollapsed.toggle()
        if !focusMode, !libraryStarted { libraryStarted = true; refreshLibrary(); refreshProjects() }
        if session.ready && gallery.isHidden { window.makeFirstResponder(previewing ? reader : text) }
        updateStatus()
    }
    @objc func newDocument() {
        guard !quickView else { return }
        guard libraryProject != "global" else { showLibrary(); return }
        onOpen(ArtifactLaunch(project: libraryProject, host: session.launch.host, title: "Untitled artifact"))
    }
    @objc func openFile() {
        let panel = NSOpenPanel(); panel.allowedContentTypes = [.plainText, .html]; panel.allowsOtherFileTypes = true; panel.allowsMultipleSelection = true
        panel.beginSheetModal(for: window) { [weak self] result in
            guard result == .OK, let self else { return }
            for url in panel.urls { self.onOpen(ArtifactLaunch(project: self.libraryProject, file: url.resolvingSymlinksInPath().path)) }
        }
    }
    @objc func exportCopy() {
        let panel = NSSavePanel(); panel.nameFieldStringValue = (session.title.isEmpty ? "Untitled" : session.title) + ".md"
        panel.beginSheetModal(for: window) { [weak self] result in
            guard let self, result == .OK, let url = panel.url else { return }
            do { try Data(self.session.body.utf8).write(to: url, options: .atomic) } catch { self.showFailure(error) }
        }
    }
    @objc func reloadDocument() {
        guard !session.saving else { return }
        let read = previewing
        endReview()
        if previewing { togglePreview() }
        do {
            try session.persist()
            if session.dirty { try FileManager.default.copyItem(at: session.journal, to: session.journal.deletingPathExtension().appendingPathExtension("conflict-" + UUID().uuidString + ".json")) }
            session.timer?.invalidate(); session.pending = nil; session.ready = false; originalFile = nil; loading = true; text.isEditable = false
            load(openInRead: read)
        } catch { showFailure(error) }
    }
    @objc func bold() { writeMode(); text.wrap("**") }
    @objc func italic() { writeMode(); text.wrap("*") }
    @objc func link() {
        guard linkDialog == nil, session.ready else { return }
        writeMode(); let selection = text.linkSelection()
        let dialog = NSAlert(); dialog.messageText = selection.destination.isEmpty ? "Insert Link" : "Edit Link"
        let label = NSTextField(string: selection.label), destination = NSTextField(string: selection.destination)
        label.placeholderString = "Link text"; label.setAccessibilityLabel("Link text")
        destination.placeholderString = "https://example.com"; destination.setAccessibilityLabel("Link URL")
        let fields = NSStackView(views: [NSTextField(labelWithString: "Text"), label, NSTextField(labelWithString: "URL"), destination])
        fields.orientation = .vertical; fields.alignment = .leading; fields.spacing = 8
        fields.frame = NSRect(x: 0, y: 0, width: 360, height: 116)
        label.widthAnchor.constraint(equalToConstant: 360).isActive = true; destination.widthAnchor.constraint(equalToConstant: 360).isActive = true
        dialog.accessoryView = fields; dialog.addButton(withTitle: selection.destination.isEmpty ? "Insert Link" : "Save Link"); dialog.addButton(withTitle: "Cancel")
        if !selection.destination.isEmpty { dialog.addButton(withTitle: "Remove Link") }
        linkDialog = dialog; linkURLField = destination; linkRange = selection.range; destination.delegate = self
        dialog.buttons[0].isEnabled = !selection.destination.isEmpty
        dialog.beginSheetModal(for: window) { [weak self] response in
            guard let self else { return }; let range = self.linkRange ?? selection.range
            self.linkDialog = nil; self.linkURLField = nil; self.linkRange = nil
            let url = destination.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
            if response == .alertFirstButtonReturn, !url.isEmpty {
                let value = ArtifactMarkdownText.markdownLink(label.stringValue.isEmpty ? url : label.stringValue, url)
                self.text.replace(range, with: value, selection: NSRange(location: range.location + (value as NSString).length, length: 0))
            } else if response == .alertThirdButtonReturn {
                self.text.replace(range, with: selection.label, selection: NSRange(location: range.location, length: (selection.label as NSString).length))
            }
            self.window.makeFirstResponder(self.text)
        }
        dialog.window.initialFirstResponder = destination; dialog.window.makeFirstResponder(destination); destination.selectText(nil)
    }
    @objc func task() { writeMode(); text.prefixLines("- [ ] ") }
    func writeMode() { if previewing { togglePreview() }; window.makeFirstResponder(text) }
    func command(_ key: String, shift: Bool) -> Bool {
        if (window.firstResponder as? NSTextView)?.hasMarkedText() == true { return false }
        switch (key, shift) {
        case ("n", false): newDocument()
        case ("o", false): openFile()
        case ("p", false): if quickView { return false }; if focusMode { toggleFocus() }; window.makeFirstResponder(search); search.selectText(nil)
        case ("f", true): toggleFocus()
        case ("m", true) where sharedReview: showReviewComments()
        case ("e", false): togglePreview()
        case ("s", false): session.flush()
        case ("s", true): if gallery.isHidden && session.ready { exportCopy() }
        case ("w", false): window.performClose(nil)
        case ("f", false), ("g", false), ("g", true):
            if !gallery.isHidden { if focusMode { toggleFocus() }; window.makeFirstResponder(search); search.selectText(nil); return true }
            if previewing && !htmlReader.container.isHidden { htmlReader.find(backwards: shift, show: key == "f"); return true }
            let target = previewing ? reader : text
            window.makeFirstResponder(target)
            let item = NSMenuItem(); item.tag = key == "f" ? NSTextFinder.Action.showFindInterface.rawValue : shift ? NSTextFinder.Action.previousMatch.rawValue : NSTextFinder.Action.nextMatch.rawValue
            target.performTextFinderAction(item)
        case ("b", false) where window.firstResponder === text: bold()
        case ("i", false) where window.firstResponder === text: italic()
        case ("x", true) where window.firstResponder === text: text.wrap("~~")
        case ("k", false) where window.firstResponder === text: link()
        case ("l", true) where window.firstResponder === text: task()
        case ("\r", false) where window.firstResponder === text: return text.toggleTask(at: text.selectedRange().location)
        case ("\r", false) where window.firstResponder === reader: return togglePreviewTask(at: reader.selectedRange().location)
        case ("z", _) where window.firstResponder === reader:
            if shift { text.undoManager?.redo() } else { text.undoManager?.undo() }
            renderPreview()
        case ("7", true), ("&", true):
            guard window.firstResponder === text else { return false }; text.prefixLines("1. ")
        case ("8", true), ("*", true):
            guard window.firstResponder === text else { return false }; text.prefixLines("- ")
        case ("c", true) where window.firstResponder === text: text.wrap("`")
        case ("`", false), ("`", true), ("~", true): ArtifactEditors.shared.cycleTab(from: window, backwards: shift)
        case ("1"..."6", false) where window.firstResponder === text: text.prefixLines(String(repeating: "#", count: Int(key)!) + " ")
        default: return false
        }
        return true
    }
    func windowDidBecomeKey(_ notification: Notification) { Self.installMenu(for: self) }
    static func installMenu(for editor: NativeArtifactEditor? = nil) {
        let bar = NSMenu()
        let name = Bundle.main.object(forInfoDictionaryKey: "CFBundleName") as? String ?? "Hey Boss"
        let appItem = NSMenuItem(); let appMenu = NSMenu(title: name)
        appMenu.addItem(withTitle: "Hide " + name, action: #selector(NSApplication.hide(_:)), keyEquivalent: "h")
        let hideOthers = appMenu.addItem(withTitle: "Hide Others", action: #selector(NSApplication.hideOtherApplications(_:)), keyEquivalent: "h")
        hideOthers.keyEquivalentModifierMask = [.command, .option]
        appMenu.addItem(withTitle: "Show All", action: #selector(NSApplication.unhideAllApplications(_:)), keyEquivalent: "")
        appMenu.addItem(.separator())
        appMenu.addItem(withTitle: "Quit " + name, action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        appItem.submenu = appMenu; bar.addItem(appItem)
        let groups: [(String, [(String, String, Bool)])] = [
            ("File", [("New note", "n", false), ("Open Markdown…", "o", false), ("Export Markdown…", "s", true), ("Close", "w", false)]),
            ("Edit", [("Undo", "z", false), ("Redo", "z", true), ("Cut", "x", false), ("Copy", "c", false), ("Paste", "v", false), ("Select All", "a", false), ("Find…", "f", false), ("Find Next", "g", false), ("Find Previous", "g", true)]),
            ("Format", [("Bold", "b", false), ("Italic", "i", false), ("Strikethrough", "x", true), ("Link", "k", false), ("Inline Code", "c", true), ("Checklist", "l", true), ("Toggle Checked", "\r", false), ("Bullet List", "8", true), ("Numbered List", "7", true)] + (1...6).map { ("Heading \($0)", String($0), false) }),
            ("View", [("Toggle Focus", "f", true), ("Quick Switch…", "p", false), ("Toggle Reading View", "e", false)])
        ]
        for (title, commands) in groups {
            if editor == nil && ["Format", "View"].contains(title) { continue }
            let parent = NSMenuItem(); let menu = NSMenu(title: title); parent.submenu = menu; bar.addItem(parent)
            for (label, key, shift) in commands {
                if editor?.quickView == true && ["New note", "Toggle Focus", "Quick Switch…"].contains(label) { continue }
                let standard: Selector?
                switch label {
                case "Close": standard = #selector(NSWindow.performClose(_:))
                case "Cut": standard = #selector(NSText.cut(_:))
                case "Copy": standard = #selector(NSText.copy(_:))
                case "Paste": standard = #selector(NSText.paste(_:))
                case "Select All": standard = #selector(NSText.selectAll(_:))
                case "Undo" where editor == nil: standard = Selector(("undo:"))
                case "Redo" where editor == nil: standard = Selector(("redo:"))
                default: standard = nil
                }
                if standard == nil && editor == nil { continue }
                let item = NSMenuItem(title: label, action: standard ?? #selector(menuCommand(_:)), keyEquivalent: key)
                item.keyEquivalentModifierMask = shift ? [.command, .shift] : [.command]
                if standard == nil { item.target = editor }; menu.addItem(item)
            }
        }
        let windowsItem = NSMenuItem(); let windowsMenu = NSMenu(title: "Window")
        windowsItem.submenu = windowsMenu; bar.addItem(windowsItem)
        for (title, shift) in [("Next Tab", false), ("Previous Tab", true)] where editor != nil {
            let item = NSMenuItem(title: title, action: #selector(menuCommand(_:)), keyEquivalent: "`")
            item.keyEquivalentModifierMask = shift ? [.command, .shift] : [.command]; item.target = editor; windowsMenu.addItem(item)
        }
        windowsMenu.addItem(.separator())
        windowsMenu.addItem(withTitle: "Minimize", action: #selector(NSWindow.performMiniaturize(_:)), keyEquivalent: "m")
        windowsMenu.addItem(withTitle: "Zoom", action: #selector(NSWindow.performZoom(_:)), keyEquivalent: "")
        windowsMenu.addItem(withTitle: "Bring All to Front", action: #selector(NSApplication.arrangeInFront(_:)), keyEquivalent: "")
        NSApp.mainMenu = bar; NSApp.windowsMenu = windowsMenu
    }
    @objc func menuCommand(_ sender: NSMenuItem) {
        let key = sender.keyEquivalent, shift = sender.keyEquivalentModifierMask.contains(.shift)
        if !command(key, shift: shift), key == "z", let view = window.firstResponder as? NSTextView {
            if shift { view.undoManager?.redo() } else { view.undoManager?.undo() }
        }
    }
    func windowDidResignKey(_ notification: Notification) {
        DispatchQueue.main.async {
            guard let window = NSApp.keyWindow else { return }
            Self.installMenu(for: (window.tabGroup?.selectedWindow ?? window).delegate as? NativeArtifactEditor)
        }
        session.flush()
    }
    func windowDidResize(_ notification: Notification) { window.saveFrame(usingName: "hey-boss-artifact-editor"); resizePreviewImages() }
    func windowShouldClose(_ sender: NSWindow) -> Bool {
        if !imageQueue.isEmpty { status.stringValue = "Wait for images to finish attaching."; return false }
        session.flush()
        if session.dirty {
            do { try session.persist() } catch { showFailure(error); return false }
        }
        return true
    }
    func windowWillClose(_ notification: Notification) {
        endReview(); window.saveFrame(usingName: "hey-boss-artifact-editor")
        closed = true
        fileWatcher = nil; fileReloadGeneration += 1
        fileReloadTimer?.invalidate()
        htmlReader.clear()
        if !session.dirty { session.timer?.invalidate() }
        searchTimer?.invalidate(); renderTimer?.invalidate(); renderGeneration += 1
        onClose()
    }
}

// Share the conversation lock while the desktop is in use, including reading and typing.
// Running phone/desktop replies keep their own session locks independently of this one.
final class DesktopRolloutGuard {
    static let shared = DesktopRolloutGuard()
    var prepare: (() -> Bool)?
    private var lock: FileHandle?
    private var quietSince = Date()
    private var timer: Timer?
    private var inputMonitor: Any?
    private let folder = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support/Hey Boss/Conversation")
    func start() {
        update()
        try? Data(String(getpid()).utf8).write(to: folder.appendingPathComponent("rollout-guard" + (DesktopApplication.current.map { "-" + $0.rawValue } ?? "") + "-pid"), options: .atomic)
        inputMonitor = NSEvent.addLocalMonitorForEvents(matching: [.keyDown, .scrollWheel, .leftMouseDown, .leftMouseDragged, .rightMouseDown, .otherMouseDown]) { [weak self] event in
            self?.quietSince = Date(); self?.update(); return event
        }
        timer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in self?.update() }
        NotificationCenter.default.addObserver(forName: NSApplication.didBecomeActiveNotification, object: nil, queue: .main) { [weak self] _ in self?.update() }
    }
    private func update() {
        if NSApp.isActive || ArtifactEditors.shared.windows.contains(where: { $0.session.dirty }) { quietSince = Date() }
        if Date().timeIntervalSince(quietSince) >= 60 {
            if lock != nil, prepare?() == false { quietSince = Date(); return }
            lock = nil; return
        }
        guard lock == nil else { return }
        do {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            let fd = open(folder.appendingPathComponent("upgrade.lock").path, O_CREAT | O_RDWR | O_CLOEXEC, 0o600)
            guard fd >= 0 else { return }
            let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
            if flock(fd, LOCK_SH | LOCK_NB) == 0 { lock = handle }
        } catch { NSLog("Desktop update guard: %@", error.localizedDescription) }
    }
}

final class ArtifactEditors: NSObject, NSApplicationDelegate {
    static let shared = ArtifactEditors()
    var windows: [NativeArtifactEditor] = []
    var lastContext: ArtifactLaunch? = {
        guard let project = UserDefaults.standard.string(forKey: "artifact-last-project") else { return nil }
        return ArtifactLaunch(project: project, host: UserDefaults.standard.string(forKey: "artifact-last-host"))
    }()
    var root: URL {
        let state = ProcessInfo.processInfo.environment["HEY_BOSS_STATE_DIR"].map { URL(fileURLWithPath: $0) } ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support/hey-boss")
        return state.appendingPathComponent("artifact-drafts")
    }
    func open(_ launch: ArtifactLaunch, quickView: Bool = false) {
        if quickView, let file = launch.file {
            let url = URL(fileURLWithPath: file)
            if !["md", "markdown", "mdown", "html", "htm"].contains(url.pathExtension.lowercased()) { QuickFilePreview.open(url); return }
        }
        if launch.file == nil && launch.project != "global" {
            lastContext = launch
            UserDefaults.standard.set(launch.project, forKey: "artifact-last-project")
            UserDefaults.standard.set(launch.host, forKey: "artifact-last-host")
        }
        let editor: NativeArtifactEditor
        if let existing = windows.first(where: { editor in
            let previous = editor.session.launch
            return editor.quickView == quickView && (launch.file != nil ? previous.file == launch.file : launch.id != nil && previous.id == launch.id && previous.project == launch.project && previous.host == launch.host)
        }) {
            editor = existing
            if editor.closed {
                editor.closed = false; editor.load()
                if editor.previewing { editor.renderPreview() }
            }
            editor.revealDocument()
        } else {
            editor = NativeArtifactEditor(launch: launch, journalRoot: root, quickView: quickView)
            editor.onOpen = { [weak self] launch in self?.open(launch, quickView: quickView) }
            editor.onClose = { [weak self, weak editor] in self?.windows.removeAll { $0 === editor && !$0.session.dirty } }
            windows.append(editor)
        }
        if let sibling = windows.first(where: { $0 !== editor && !$0.closed && $0.quickView == quickView }),
           sibling.window.tabGroup !== editor.window.tabGroup {
            sibling.window.addTabbedWindow(editor.window, ordered: .above)
        }
        editor.show()
    }
    @discardableResult func cycleTab(from window: NSWindow, backwards: Bool) -> NativeArtifactEditor? {
        let editors = (window.tabGroup?.windows ?? [window]).compactMap { tab in windows.first { $0.window === tab && !$0.closed } }
        guard !editors.isEmpty else { return nil }
        let current = editors.firstIndex { $0.window === window } ?? 0
        let next = editors[(current + (backwards ? editors.count - 1 : 1)) % editors.count]
        if next.window.isMiniaturized { next.window.deminiaturize(nil) }
        next.show(); return next
    }
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        if flag { return true }
        if let editor = windows.last(where: { !$0.closed }) { editor.show() }
        else if let context = lastContext { open(ArtifactLaunch(project: context.project, host: context.host)) }
        return true
    }
    func handle(_ request: Request, _ reply: Reply) {
        do {
            if request.command == "file_preview" {
                guard let path = request.question, path.hasPrefix("/"), !path.contains("\0") else { throw StorageError(description: "Preview requires an absolute file path") }
                let url = URL(fileURLWithPath: path).resolvingSymlinksInPath()
                guard try url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true else { throw StorageError(description: "Preview requires a regular file") }
                open(ArtifactLaunch(project: "global", file: url.path), quickView: true)
                reply.send(["task_id": "file-preview", "status": "ok", "result": "{\"ok\":true}"])
                return
            }
            let launch = try JSONDecoder().decode(ArtifactLaunch.self, from: Data((request.question ?? "{}").utf8))
            guard !launch.project.isEmpty else { throw StorageError(description: "Select an artifact project") }
            open(launch)
            reply.send(["task_id": "artifact-editor", "status": "ok", "result": "{\"ok\":true}"])
        } catch { reply.send(["task_id": "artifact-editor", "status": "error", "error": error.localizedDescription]) }
    }
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        for editor in windows { editor.session.flush() }
        // Durable drafts survive a quit even when the authority is offline.
        do { for editor in windows where editor.session.dirty { try editor.session.persist() }; return .terminateNow }
        catch { NSSound.beep(); return .terminateCancel }
    }
    func restoreDrafts() {
        guard let files = try? FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil) else { return }
        for file in files where file.pathExtension == "json" && !file.lastPathComponent.contains(".conflict-") {
            guard let data = try? Data(contentsOf: file), let saved = try? JSONDecoder().decode(ArtifactRecovery.self, from: data), saved.pending != nil || saved.title != saved.savedTitle || saved.body != saved.savedBody else { continue }
            open(saved.launch)
        }
    }
}

// Each Dock entry owns its windows. The background service forwards its existing
// protocol, including streamed replies, over owner-private local sockets.
enum DesktopApplication: String {
    case chats, editor
    var identifier: String { "local.hey-boss." + rawValue }
    var name: String { self == .chats ? "Chats" : "Markdown Editor" }
    static var current: Self? { [.chats, .editor].first { $0.identifier == Bundle.main.bundleIdentifier } }
    static var resources: Bundle {
        guard current != nil else { return .main }
        return Bundle(url: Bundle.main.bundleURL.deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent())!
    }
    var socketPath: String {
        let root = ProcessInfo.processInfo.environment["HEY_BOSS_STATE_DIR"] ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support/hey-boss").path
        return root + "/" + rawValue + ".sock"
    }
    private func address() throws -> sockaddr_un {
        var value = sockaddr_un()
        guard socketPath.utf8.count < MemoryLayout.size(ofValue: value.sun_path) else { throw StorageError(description: "Application socket path is too long") }
        value.sun_family = sa_family_t(AF_UNIX); value.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
        withUnsafeMutableBytes(of: &value.sun_path) { bytes in socketPath.utf8CString.withUnsafeBytes { bytes.copyMemory(from: $0) } }
        return value
    }
    func open(background: Bool, completion: @escaping (Error?) -> Void = { if let error = $0 { reportFailure(error) } }) {
        let config = NSWorkspace.OpenConfiguration()
        config.activates = !background
        config.environment = ProcessInfo.processInfo.environment
        config.arguments = background ? ["--background"] : []
        NSWorkspace.shared.openApplication(at: Self.resources.bundleURL.appendingPathComponent("Contents/Helpers/\(name).app"), configuration: config) { _, error in completion(error) }
    }
    func forward(_ request: Request, _ reply: Reply) {
        if self == .chats {
            guard #available(macOS 26, *) else { reply.send(["status": "error", "error": "Voice chat requires macOS 26."]); return }
        }
        func connect() {
            DispatchQueue.global(qos: .userInitiated).async {
                do {
                    var address = try address()
                    let fd = socket(AF_UNIX, SOCK_STREAM, 0)
                    guard fd >= 0 else { throw StorageError(description: "Could not connect to \(name)") }
                    let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
                    var connected = false
                    for _ in 0..<100 {
                        connected = withUnsafePointer(to: &address) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) == 0 } }
                        if connected { break }
                        usleep(20_000)
                    }
                    guard connected else { throw StorageError(description: "Could not connect to \(name)") }
                    var noSignal: Int32 = 1
                    setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &noSignal, socklen_t(MemoryLayout<Int32>.size))
                    try handle.write(contentsOf: JSONEncoder().encode(request)); shutdown(fd, SHUT_WR)
                    // FileHandle.read(upToCount:) can wait for a full buffer or EOF.
                    // Forward each available socket read, including small watch events.
                    var bytes = [UInt8](repeating: 0, count: 64 * 1024)
                    defer { try? handle.close() }
                    while true {
                        let count = bytes.withUnsafeMutableBytes { Darwin.read(fd, $0.baseAddress, $0.count) }
                        if count < 0 && errno == EINTR { continue }
                        guard count > 0, reply.isConnected else { reply.channel.close(); return }
                        let data = bytes.withUnsafeBytes { DispatchData(bytes: UnsafeRawBufferPointer(rebasing: $0[..<count])) }
                        let written = DispatchSemaphore(value: 0)
                        var failed = false
                        reply.channel.write(offset: 0, data: data, queue: .global(qos: .userInitiated)) { done, _, error in
                            if done { failed = error != 0; written.signal() }
                        }
                        written.wait()
                        if failed { reply.channel.close(); return }
                    }
                } catch { reply.send(["status": "error", "error": error.localizedDescription]) }
            }
        }
        if NSRunningApplication.runningApplications(withBundleIdentifier: identifier).isEmpty {
            onMain { open(background: true) { error in
                if let error { reply.send(["status": "error", "error": error.localizedDescription]) }
                else { connect() }
            } }
        } else { connect() }
    }
    func listen(_ handle: @escaping (Request, Reply) -> Void) throws -> FileHandle {
        let directory = URL(fileURLWithPath: socketPath).deletingLastPathComponent()
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let lockFD = Darwin.open(socketPath + ".lock", O_CREAT | O_RDWR | O_CLOEXEC, 0o600)
        guard lockFD >= 0 else { throw StorageError(description: "Could not lock \(name)") }
        let lock = FileHandle(fileDescriptor: lockFD, closeOnDealloc: true)
        guard flock(lockFD, LOCK_EX | LOCK_NB) == 0 else { throw StorageError(description: "\(name) is already running") }
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { throw StorageError(description: "Could not create application socket") }
        var address = try address()
        unlink(socketPath)
        let bound = withUnsafePointer(to: &address) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) } }
        guard bound == 0, chmod(socketPath, 0o600) == 0, Darwin.listen(fd, 16) == 0 else { Darwin.close(fd); throw StorageError(description: "Could not listen for \(name)") }
        let readers = DispatchSemaphore(value: 16)
        DispatchQueue.global(qos: .userInitiated).async {
            while true {
                readers.wait()
                let client = accept(fd, nil, nil)
                if client < 0 { readers.signal(); if errno == EINTR { continue }; return }
                DispatchQueue.global(qos: .userInitiated).async {
                    defer { readers.signal() }
                    let reply = Reply(client)
                    do {
                        let request = try JSONDecoder().decode(Request.self, from: readRequest(client))
                        handle(request, reply)
                    } catch { reply.send(["status": "error", "error": "Invalid application request"]) }
                }
            }
        }
        return lock
    }
    func run() {
        signal(SIGPIPE, SIG_IGN)
        let app = NSApplication.shared
        app.setActivationPolicy(.regular)
        NativeArtifactEditor.installMenu()
        DesktopRolloutGuard.shared.start()
        do {
            switch self {
            case .editor:
                app.delegate = ArtifactEditors.shared
                let lock = try listen { request, reply in onMain { ArtifactEditors.shared.handle(request, reply) } }
                ArtifactEditors.shared.restoreDrafts()
                withExtendedLifetime(lock) { app.run() }
            case .chats:
                #if canImport(FoundationModels)
                if #available(macOS 26, *) {
                    let controller = ChatsApplication()
                    app.delegate = controller
                    let lock = try listen { controller.overview.handleConversation($0, $1, ui: controller.ui) }
                    withExtendedLifetime((lock, controller)) { app.run() }
                }
                #endif
            }
        } catch { reportFailure(error) }
        unlink(socketPath)
    }
}

#if canImport(FoundationModels)
@available(macOS 26, *)
final class ChatsApplication: NSObject, NSApplicationDelegate {
    let overview = AgentsOverview(present: false)
    let ui = Interface(present: true)
    func applicationDidFinishLaunching(_ notification: Notification) {
        if !CommandLine.arguments.contains("--background") { overview.showConversation() }
    }
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows: Bool) -> Bool {
        if !overview.currentConversation().window.isVisible { overview.showConversation() }
        return true
    }
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        overview.closeConversations() ? .terminateNow : .terminateCancel
    }
}
#endif

@main
struct Daemon {
    static func main() {
        if Bundle.main.bundleURL.pathExtension != "app" {
            NSApplication.shared.applicationIconImage = applicationIcon()
        }
        #if HEY_BOSS_MOBILE_AUDIT
        auditMobile()
        #elseif HEY_BOSS_AGENT_PREVIEW
        let app = NSApplication.shared
        app.setActivationPolicy(.regular)
        let overview = makeAgentPreview()
        let controller = AgentPreviewController(overview)
        app.mainMenu = controller.menu()
        overview.show()
        withExtendedLifetime((overview, controller)) { app.run() }
        #elseif HEY_BOSS_INBOX_FIXTURE
        runInboxFixture()
        #elseif HEY_BOSS_AUDIT
        audit()
        #else
        if let application = DesktopApplication.current { application.run(); return }
        signal(SIGPIPE, SIG_IGN)
        let app = NSApplication.shared
        app.setActivationPolicy(.regular)
        DesktopRolloutGuard.shared.start()
        NativeArtifactEditor.installMenu()
        let ui = Interface(present: true)
        let overview = AgentsOverview()
        app.delegate = overview
        _ = overview.quickIssueShortcut
        _ = overview.issuesShortcut
        let secrets = SecretPrompts()
        let actions = DesktopActions(cli: ProcessInfo.processInfo.environment["HEY_BOSS_CLI_PATH"])
        guard let directory = ProcessInfo.processInfo.environment["HEY_BOSS_STATE_DIR"] else {
            reportFailure(StorageError(description: "HEY_BOSS_STATE_DIR is missing")); return
        }
        let store: Store
        do { store = try Store(directory + "/history.db") }
        catch { reportFailure(error); return }
        let pageHook = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".hey-boss/hooks/page")
        store.page = { row in
            DispatchQueue.global(qos: .utility).async {
                do { try runPageHook(row, executable: pageHook) }
                catch { reportFailure(error) }
            }
        }
        let quietPath = ProcessInfo.processInfo.environment["HEY_BOSS_ISSUE_DB"] ?? directory + "/issues.db"
        store.notificationsMuted = { NotificationQuietHours.load(quietPath).active() }
        overview.subscriptionQuota.notify = { id, title, message, completion in
            store.queue.async {
                do { try store.notifyQuota(id, title: title, message: message); onMain { completion(true) } }
                catch { reportFailure(error); onMain { completion(false) } }
            }
        }
        ui.notificationsMuted = store.notificationsMuted
        // Check boundaries and settings changes even when no new requests arrive.
        let quietTimer = DispatchSource.makeTimerSource(queue: store.queue)
        quietTimer.schedule(deadline: .now(), repeating: 1)
        quietTimer.setEventHandler { store.mutePendingNotifications() }
        quietTimer.resume()
        connectNotificationActions(store, ui)
        store.pendingChanged = { count in onMain { overview.updateInboxCount(count) } }
        store.queue.async { store.restore() }
        let pressure = HostPressureNotifications()
        pressure.update = { notices in
            store.queue.async {
                do { try store.synchronizePressure(notices) } catch { reportFailure(error) }
            }
        }
        if let cli = ProcessInfo.processInfo.environment["HEY_BOSS_CLI_PATH"] {
            let repair = HostPressureRepair(cli: cli)
            ui.fixPressure = { row, completion in repair.send(row, completion: completion) }
            store.pressureWarning = { row in repair.send(row) { success in
                ui.cards.first(where: { $0.row.taskID == row.taskID })?.pressureDelivery(success)
            } }
            pressure.start(cli: cli)
        }
        var sockets: UnsafeMutablePointer<Int32>?
        var count = 0
        guard launchActivateSocket("Listener", &sockets, &count) == 0, count == 1, let activated = sockets else {
            if let sockets { free(sockets) }
            reportFailure(StorageError(description: "Listener socket is unavailable")); return
        }
        let listener = activated[0]
        free(sockets)
        guard fcntl(listener, F_SETFL, 0) == 0 else { reportFailure(StorageError(description: "Cannot configure listener")); return }
        let readers = DispatchSemaphore(value: 16)
        DispatchQueue.global(qos: .userInitiated).async {
            while true {
                readers.wait()
                let fd = accept(listener, nil, nil)
                if fd < 0 {
                    readers.signal()
                    if errno == EINTR { continue }
                    reportFailure(StorageError(description: "Listener accept failed (errno \(errno))"))
                    return
                }
                DispatchQueue.global(qos: .userInitiated).async {
                    defer { readers.signal() }
                    let reply = Reply(fd)
                    let request: Request
                    do {
                        let data = try readRequest(fd)
                        request = try JSONDecoder().decode(Request.self, from: data)
                    } catch { reply.send(["status": "error", "error": "Invalid request"]); return }
                    if request.command == "protocol" {
                        reply.send(["task_id": "protocol", "status": "ok", "result": "1"])
                    } else if ["chat_speech", "chat_phone", "chat_exec", "chat_list", "chat_sessions", "chat_stop", "chat_read", "chat_rename", "chat_delete", "chat_archive", "chat_restore", "conversation_start", "conversation_context", "conversation_status", "conversation_control", "conversation_pause", "conversation_resume"].contains(request.command) {
                        var request = request
                        var pid: pid_t = 0, length = socklen_t(MemoryLayout<pid_t>.size)
                        if request.command == "conversation_control", getsockopt(fd, SOL_LOCAL, LOCAL_PEERPID, &pid, &length) == 0 { request.control_source = NSRunningApplication(processIdentifier: pid)?.localizedName }
                        DesktopApplication.chats.forward(request, reply)
                    } else if request.command == "selection_notice" || request.command == "selection_insert" {
                        if request.command == "selection_insert" || request.selection_chat != nil { DesktopApplication.chats.forward(request, reply) }
                        else { onMain { ui.showSelection(request, number: nil); reply.send(["status": "ok"]) } }
                    } else if request.command == "toast" {
                        let lines = [request.title, request.question].compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }
                        guard lines.count == 2, lines.allSatisfy({ !$0.isEmpty && $0.count <= 160 && $0.rangeOfCharacter(from: .controlCharacters) == nil }) else {
                            reply.send(["status": "error", "error": "Toast title and message must each be one line of 1–160 characters"]); return
                        }
                        onMain {
                            overview.toast.show(lines[0], lines[1], symbol: request.icon, below: overview.statusItem?.button)
                            reply.send(["task_id": "toast", "status": "ok"])
                        }
                    } else if request.command == "secret" {
                        onMain { secrets.handle(request, reply) }
                    } else if request.command == "action" {
                        actions.handle(request) { reply.send($0) }
                    } else if request.command == "artifact_editor" || request.command == "file_preview" {
                        DesktopApplication.editor.forward(request, reply)
                    } else if request.command == "overview" {
                        onMain { overview.show() }
                        reply.send(["task_id": "overview", "status": "ok"])
                    } else if request.command == "inbox" || request.command == "issues" {
                        onMain {
                            let item = request.command == "inbox" ? overview.inboxMenuItem : overview.issuesMenuItem
                            let opened = NSApp.sendAction(item.action!, to: item.target, from: item)
                            reply.send(["task_id": request.command, "status": opened ? "ok" : "error"])
                        }
                    } else if request.command == "menu_snapshot" {
                        onMain {
                            let state: [String: Any] = ["items": overview.statusMenu.items.filter { !$0.isSeparatorItem }.map(\.title),
                                "inbox_native": false, "inbox_count": overview.inboxCount,
                                "inbox_url": "http://hey-boss.test/#view=inbox", "issues_launching": overview.issuesLauncher.launching]
                            let data = try? JSONSerialization.data(withJSONObject: state, options: .sortedKeys)
                            reply.send(["task_id": "menu", "status": "ok", "result": String(decoding: data ?? Data(), as: UTF8.self)])
                        }
                    } else if request.command == "health" {
                        onMain { overview.showHealth() }
                        reply.send(["task_id": "health", "status": "ok"])
                    } else if request.command == "overview_snapshot" {
                        onMain {
                            do { reply.send(["task_id": "overview", "status": "ok", "result": try overview.snapshotJSON()]) }
                            catch { reply.send(["task_id": "overview", "status": "error", "error": "Overview snapshot unavailable"]); reportFailure(error) }
                        }
                    } else if request.command == "agents_snapshot" {
                        if let content = request.question, let snapshot = AgentSnapshot.decode(Data(content.utf8), allowClockSkew: true) {
                            onMain { if overview.window.isVisible { overview.receive(snapshot) } }
                            reply.send(["task_id": "agents", "status": "ok"])
                        } else { reply.send(["task_id": "agents", "status": "error"]) }
                    } else { store.queue.async { store.handle(request, reply) } }
                }
            }
        }
        withExtendedLifetime((quietTimer, pressure)) { app.run() }
        #endif
    }
}
