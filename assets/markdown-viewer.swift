import AppKit

// Finder documents open in the existing Hey Boss viewer without starting or restarting its daemon.
final class MarkdownViewer: NSObject, NSApplicationDelegate {
    private var requests = 0
    func application(_ application: NSApplication, open urls: [URL]) {
        requests += 1
        DispatchQueue.global(qos: .userInitiated).async {
            let registration = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/LaunchAgents/local.hey-boss.plist")
            let environment = NSDictionary(contentsOf: registration)?["EnvironmentVariables"] as? [String: String]
            var failure: String?
            for url in urls {
                do {
                    guard url.isFileURL, let cli = environment?["HEY_BOSS_CLI_PATH"] else { throw NSError(domain: "MarkdownViewer", code: 1, userInfo: [NSLocalizedDescriptionKey: "Hey Boss is not installed on this Mac."]) }
                    let process = Process(), errors = Pipe()
                    process.executableURL = URL(fileURLWithPath: cli); process.arguments = ["view", url.path]
                    process.standardInput = FileHandle.nullDevice; process.standardOutput = FileHandle.nullDevice; process.standardError = errors
                    try process.run()
                    let message = String(decoding: errors.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
                    process.waitUntilExit()
                    if process.terminationStatus != 0 { failure = message.isEmpty ? "Could not open \(url.lastPathComponent)." : message }
                } catch { failure = error.localizedDescription }
            }
            DispatchQueue.main.async {
                if let failure { let alert = NSAlert(); alert.messageText = "Couldn’t open Markdown"; alert.informativeText = failure; alert.runModal() }
                self.requests -= 1
                if self.requests == 0 { NSApp.terminate(nil) }
            }
        }
    }
}

let app = NSApplication.shared, delegate = MarkdownViewer()
app.setActivationPolicy(.accessory); app.delegate = delegate
app.run()
