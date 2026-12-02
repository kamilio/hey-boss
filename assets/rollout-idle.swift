import AppKit

// Also protects the first rollout, before the installed daemon has its own UI lock.
let bundles: Set<String> = ["local.hey-boss.desktop", "local.hey-boss.chats", "local.hey-boss.markdown"]
func inUse() -> Bool {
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
