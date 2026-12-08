import Foundation
import HeyCodeCore

/// Cancellation ends observation; accepted mutations remain owned by the host.
final class NativeAgentCall: @unchecked Sendable {
    private let handle = hc_agent_new()!
    private let lock = NSLock()
    private var continuation: CheckedContinuation<[String: Any], Error>?
    private var cancelled = false
    deinit { hc_agent_close(handle) }

    static func run(_ operation: String, host: String, input: [String: Any]) async throws -> [String: Any] {
        var request = input
        request["op"] = operation; request["host"] = host
        let data = try JSONSerialization.data(withJSONObject: request)
        guard let text = String(data: data, encoding: .utf8) else { throw CodeError(message: "Invalid request") }
        let call = NativeAgentCall()
        let readOnly = operation != "session" || ["inspect", "events"].contains(input["action"] as? String ?? "")
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                call.begin(continuation, text: text)
            }
        } onCancel: {
            if readOnly { call.cancel() }
        }
    }
    private func begin(_ next: CheckedContinuation<[String: Any], Error>, text: String) {
        lock.lock()
        if cancelled { lock.unlock(); next.resume(throwing: CancellationError()); return }
        continuation = next
        lock.unlock()
        DispatchQueue.global(qos: .utility).async { [self] in
            let result = Result<[String: Any], Error> {
                guard let response = text.withCString({ hc_agent_call(handle, $0) }) else { throw CodeError(message: "Agent call failed") }
                defer { hc_free(response) }
                let data = Data(String(cString: response).utf8)
                guard let value = try JSONSerialization.jsonObject(with: data) as? [String: Any] else { throw CodeError(message: "The execution host returned invalid JSON") }
                guard value["ok"] as? Bool != false else { throw CodeError(message: value["error"] as? String ?? "The execution host rejected this request") }
                guard let result = value["result"] as? [String: Any] else { throw CodeError(message: "Missing agent result") }
                guard result["ok"] as? Bool != false else { throw CodeError(message: result["error"] as? String ?? "The execution host rejected this request") }
                return result
            }
            lock.lock(); let next = continuation; continuation = nil; lock.unlock()
            next?.resume(with: result)
        }
    }
    private func cancel() {
        lock.lock()
        cancelled = true
        hc_agent_cancel(handle)
        let next = continuation; continuation = nil
        lock.unlock()
        next?.resume(throwing: CancellationError())
    }
}
