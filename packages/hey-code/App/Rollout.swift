import AppKit
import Darwin

// A stable launchd job owns the queue, independently of the installer or coding session.
let files = FileManager.default
let root = files.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support/Hey Code/Updates")
let destination = files.homeDirectoryForCurrentUser.appendingPathComponent("Applications/Hey Code.app")
let label = "local.hey-code.rollout"
func run(_ executable: String, _ arguments: [String]) throws {
    let process = Process()
    process.executableURL = URL(fileURLWithPath: executable); process.arguments = arguments
    try process.run(); process.waitUntilExit()
    guard process.terminationStatus == 0 else { throw NSError(domain: "Rollout", code: Int(process.terminationStatus), userInfo: [NSLocalizedDescriptionKey: "\(executable) failed"]) }
}
do {
    try files.createDirectory(at: root, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    let fd = open(root.appendingPathComponent("queue.lock").path, O_CREAT | O_RDWR | O_CLOEXEC, 0o600)
    guard fd >= 0, flock(fd, LOCK_EX) == 0 else { throw POSIXError(.EIO) }
    defer { close(fd) }
    let pending = root.appendingPathComponent("pending.app")
    if CommandLine.arguments.count == 3, CommandLine.arguments[1] == "--enqueue" {
        let staged = root.appendingPathComponent(UUID().uuidString + ".app")
        defer { try? files.removeItem(at: staged) }
        try run("/usr/bin/ditto", [CommandLine.arguments[2], staged.path])
        try run("/usr/bin/codesign", ["--verify", "--strict", staged.path])
        // Keep a validated payload queued if a subsequent build or copy fails.
        if files.fileExists(atPath: pending.path) {
            guard renamex_np(staged.path, pending.path, UInt32(RENAME_SWAP)) == 0 else { throw POSIXError(.EIO) }
        } else { try files.moveItem(at: staged, to: pending) }
        let registration = files.homeDirectoryForCurrentUser.appendingPathComponent("Library/LaunchAgents/\(label).plist")
        let plist: [String: Any] = ["Label": label, "ProgramArguments": [root.appendingPathComponent("rollout").path], "RunAtLoad": true, "StartInterval": 30, "ProcessType": "Background", "StandardOutPath": root.appendingPathComponent("rollout.log").path, "StandardErrorPath": root.appendingPathComponent("rollout.log").path]
        try files.createDirectory(at: registration.deletingLastPathComponent(), withIntermediateDirectories: true)
        let data = try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0)
        if (try? Data(contentsOf: registration)) != data { try data.write(to: registration, options: .atomic) }
        let domain = "gui/\(getuid())"
        let probe = Process(); probe.executableURL = URL(fileURLWithPath: "/bin/launchctl"); probe.arguments = ["print", "\(domain)/\(label)"]
        probe.standardOutput = FileHandle.nullDevice; probe.standardError = FileHandle.nullDevice
        try probe.run(); probe.waitUntilExit()
        if probe.terminationStatus != 0 { try run("/bin/launchctl", ["bootstrap", domain, registration.path]) }
        print("Queued Hey Code. It will install automatically when Hey Code is safely closed.")
    } else if files.fileExists(atPath: pending.path) {
        // Never terminate an old app: only versions with cooperative idle shutdown may exit themselves.
        guard NSRunningApplication.runningApplications(withBundleIdentifier: "local.hey-code").isEmpty else { exit(0) }
        try run("/usr/bin/codesign", ["--verify", "--strict", pending.path])
        try files.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
        let installed = files.fileExists(atPath: destination.path)
        if installed {
            guard renamex_np(pending.path, destination.path, UInt32(RENAME_SWAP)) == 0 else { throw POSIXError(.EIO) }
        } else { try files.moveItem(at: pending, to: destination) }
        do {
            // Relaunch only a cooperative restart, quietly. A user-requested quit stays quit.
            let resume = root.appendingPathComponent("resume")
            if files.fileExists(atPath: resume.path) {
                try run("/usr/bin/open", ["-g", destination.path, "--args", "--rollout"])
                try files.removeItem(at: resume)
            }
        } catch {
            if installed { _ = renamex_np(pending.path, destination.path, UInt32(RENAME_SWAP)) }
            throw error
        }
        if installed { try files.removeItem(at: pending) }
        print("Installed Hey Code.")
    }
} catch {
    fputs("Hey Code update: \(error.localizedDescription)\n", stderr)
    exit(1)
}
