import AppKit

// Also protects the first rollout, before the installed daemon has its own UI lock.
let bundles: Set<String> = ["local.hey-boss.desktop", "local.hey-boss.chats", "local.hey-boss.markdown"]
func inUse() -> Bool {
    let marker = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support/Hey Boss/Conversation/rollout-guard-pid")
    let guardedPID = (try? String(contentsOf: marker, encoding: .utf8)).flatMap(Int32.init)
    // An older daemon cannot flush idle drafts cooperatively. Its first update waits for a normal exit.
    if NSRunningApplication.runningApplications(withBundleIdentifier: "local.hey-boss.desktop").contains(where: { $0.processIdentifier != guardedPID }) { return true }
    guard let front = NSWorkspace.shared.frontmostApplication else { return true }
    return front.bundleIdentifier.map(bundles.contains) ?? false
}
if CommandLine.arguments.contains("--check") { exit(inUse() ? 1 : 0) }
var quietSince = Date()
while true {
    if inUse() { quietSince = Date() }
    if Date().timeIntervalSince(quietSince) >= 60 { exit(0) }
    RunLoop.current.run(until: Date().addingTimeInterval(1))
}
