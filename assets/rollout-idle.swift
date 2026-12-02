import AppKit

// Also protects the first rollout, before the installed daemon has its own UI lock.
let bundles: Set<String> = ["local.hey-boss.desktop", "local.hey-boss.chats", "local.hey-boss.markdown", "local.hey-boss.editor"]
func inUse() -> Bool {
    let folder = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support/Hey Boss/Conversation")
    // Older processes cannot flush drafts cooperatively; wait for their normal exit.
    for (bundle, suffix) in [("local.hey-boss.desktop", ""), ("local.hey-boss.chats", "-chats"), ("local.hey-boss.editor", "-editor")] {
        let marker = folder.appendingPathComponent("rollout-guard" + suffix + "-pid")
        let guardedPID = (try? String(contentsOf: marker, encoding: .utf8)).flatMap(Int32.init)
        if NSRunningApplication.runningApplications(withBundleIdentifier: bundle).contains(where: { $0.processIdentifier != guardedPID }) { return true }
    }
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
