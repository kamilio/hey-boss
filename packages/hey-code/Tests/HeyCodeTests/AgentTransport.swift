import Foundation
import Darwin
@testable import HeyCode

extension NativeAgentExecution {
    init(store: HistoryStore, executable: URL) {
        self.init(store: store, transport: { operation, host, input in
            var input = input
            var args = ["agent", operation]
            if operation == "session" {
                args += ["--host", host, "--session", input.removeValue(forKey: "session") as! String, input.removeValue(forKey: "action") as! String]
            } else if operation == "models" {
                args += ["--host", host, "--cwd", input.removeValue(forKey: "cwd") as! String, "--provider", input.removeValue(forKey: "provider") as! String]
                if input.removeValue(forKey: "refresh") as? Bool == true { args.append("--refresh") }
            } else if operation.hasPrefix("history_") {
                args = ["agent", "history", "--host", host, String(operation.dropFirst(8))]
            } else if operation != "targets" { args += ["--host", host] }
            return try await Self.runScript(executable, arguments: args, input: input)
        })
    }
    func run(_ arguments: [String], input: [String: Any]) async throws -> [String: Any] {
        var input = input
        func option(_ key: String) -> String? { arguments.firstIndex(of: key).flatMap { arguments.indices.contains($0 + 1) ? arguments[$0 + 1] : nil } }
        var operation = arguments[1]
        if operation == "history" { operation = "history_" + arguments.last! }
        if operation == "models" { input["cwd"] = option("--cwd"); input["provider"] = option("--provider") }
        return try await run(operation, host: option("--host") ?? "local", input: input)
    }
    static func runScript(_ executable: URL, arguments: [String], input: [String: Any]) async throws -> [String: Any] {
        let data = try JSONSerialization.data(withJSONObject: input)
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

final class LockedProcessOutput: @unchecked Sendable {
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
