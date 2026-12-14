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
            let failure = Data(#"{"ok":false,"error":"store_unavailable"}"#.utf8)
            guard message.count <= 1024 * 1024,
                  let cli = Bundle.main.object(forInfoDictionaryKey: "HeyBossCLI") as? String, cli.hasPrefix("/") else { reply(failure); return }
            let process = Process()
            process.executableURL = URL(fileURLWithPath: cli)
            process.arguments = ["secrets", "passkeys", "rpc"]
            // The installed CLI's state pointer selects the store. No credentials in argv or environment.
            process.environment = ["HOME": FileManager.default.homeDirectoryForCurrentUser.path,
                "PATH":"/usr/bin:/bin:/usr/sbin:/sbin:/opt/homebrew/bin:/usr/local/bin"]
            let input = Pipe(), output = Pipe()
            process.standardInput = input; process.standardOutput = output; process.standardError = FileHandle.nullDevice
            do {
                try process.run()
                let timeout = DispatchWorkItem { if process.isRunning { process.terminate() } }
                DispatchQueue.global().asyncAfter(deadline: .now() + 30, execute: timeout)
                defer { timeout.cancel() }
                DispatchQueue.global().async {
                    try? input.fileHandleForWriting.write(contentsOf: message)
                    try? input.fileHandleForWriting.close()
                }
                var data = Data()
                while let chunk = try output.fileHandleForReading.read(upToCount: 65536), !chunk.isEmpty {
                    data.append(chunk)
                    if data.count > 2 * 1024 * 1024 { process.terminate(); reply(failure); return }
                }
                process.waitUntilExit()
                reply(process.terminationStatus == 0 ? data : failure)
            } catch { reply(failure) }
        }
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
