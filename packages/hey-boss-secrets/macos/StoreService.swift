import Foundation

final class StoreService: NSObject, PasskeyStoreProtocol, NSXPCListenerDelegate {
    private let queue = DispatchQueue(label: "local.hey-boss.passkeys.requests")
    func listener(_ listener: NSXPCListener, shouldAcceptNewConnection connection: NSXPCConnection) -> Bool {
        guard connection.effectiveUserIdentifier == getuid() else { return false }
        guard let requirement = try? signingRequirement(for: ["local.hey-boss.passkeys", "local.hey-boss.passkeys.provider"]) else { return false }
        connection.setCodeSigningRequirement(requirement)
        connection.exportedInterface = NSXPCInterface(with: PasskeyStoreProtocol.self)
        connection.exportedObject = self
        connection.resume()
        return true
    }
    func request(_ message: Data, reply: @escaping (Data) -> Void) {
        queue.async {
            do {
                guard message.count <= 1024 * 1024,
                      let cli = Bundle.main.object(forInfoDictionaryKey: "HeyBossCLI") as? String, cli.hasPrefix("/"),
                      var request = try JSONSerialization.jsonObject(with: message) as? [String:Any] else { throw ProviderError("invalid_input") }
                if request["op"] as? String == "policy" {
                    reply(try Self.process(cli, ["secrets", "passkeys", "policy"])); return
                }
                guard request["op"] as? String == "auto_assert" else {
                    reply(try Self.process(cli, ["secrets", "passkeys", "rpc"], message)); return
                }
                let policy = try JSONSerialization.jsonObject(with: Self.process(cli, ["secrets", "passkeys", "policy"])) as? [String:Any]
                let approved = (policy?["result"] as? [String:Any])?["auto_approve"] as? Bool == true
                guard automaticAssertionAllowed(request, configured: approved) else { throw ProviderError("interaction_required") }
                let app = try Self.appExecutable()
                let notifications = try JSONSerialization.jsonObject(with: Self.process(app, ["--notifications-authorized"])) as? [String:Any]
                guard notifications?["authorized"] as? Bool == true else { throw ProviderError("interaction_required") }
                request["op"] = "assert"
                request["verified"] = false
                let response = try Self.process(cli, ["secrets", "passkeys", "rpc"], JSONSerialization.data(withJSONObject: request))
                let decoded = try JSONSerialization.jsonObject(with: response) as? [String:Any]
                if decoded?["ok"] as? Bool == true {
                    guard let result = decoded?["result"] as? [String:Any], let account = result["account"] as? [String:Any],
                          let site = account["site"] as? String, let username = account["username"] as? String else { throw ProviderError("invalid_response") }
                    // Never return an automatic assertion unless its notification was accepted by macOS.
                    _ = try Self.process(app, ["--notify-passkey-use"], JSONSerialization.data(withJSONObject: ["site":site,"username":username]))
                }
                reply(response)
            } catch let error as ProviderError {
                reply((try? JSONSerialization.data(withJSONObject: ["ok":false,"error":error.code])) ?? Data())
            } catch { reply(Data(#"{"ok":false,"error":"store_unavailable"}"#.utf8)) }
        }
    }
    private static func appExecutable() throws -> String {
        var url = Bundle.main.bundleURL
        while url.path != "/" {
            if url.pathExtension == "app" { return url.appendingPathComponent("Contents/MacOS/passkeys").path }
            url.deleteLastPathComponent()
        }
        throw ProviderError("store_unavailable")
    }
    private static func process(_ executable: String, _ arguments: [String], _ message: Data = Data()) throws -> Data {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable); process.arguments = arguments
        process.environment = ["HOME":FileManager.default.homeDirectoryForCurrentUser.path,
            "PATH":"/usr/bin:/bin:/usr/sbin:/sbin:/opt/homebrew/bin:/usr/local/bin"]
        let input = Pipe(), output = Pipe()
        process.standardInput = input; process.standardOutput = output; process.standardError = FileHandle.nullDevice
        try process.run()
        let timeout = DispatchWorkItem { if process.isRunning { kill(process.processIdentifier, SIGKILL) } }
        DispatchQueue.global().asyncAfter(deadline: .now() + 8, execute: timeout)
        defer { timeout.cancel(); if process.isRunning { process.terminate() } }
        DispatchQueue.global().async {
            try? input.fileHandleForWriting.write(contentsOf: message)
            try? input.fileHandleForWriting.close()
        }
        var data = Data()
        while let chunk = try output.fileHandleForReading.read(upToCount: 65536), !chunk.isEmpty {
            data.append(chunk)
            guard data.count <= 2 * 1024 * 1024 else { throw ProviderError("too_large") }
        }
        process.waitUntilExit()
        guard process.terminationStatus == 0 else { throw ProviderError("store_unavailable") }
        return data
    }
}
@main
struct ServiceMain {
    static func main() throws {
        let service = StoreService()
        let listener = NSXPCListener.service()
        listener.delegate = service
        withExtendedLifetime(service) { listener.resume() }
    }
}
