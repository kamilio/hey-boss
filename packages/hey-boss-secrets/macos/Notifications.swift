import AppKit
import UserNotifications

@MainActor
enum PasskeyNotifications {
    static func authorized() async -> Bool {
        let settings = await UNUserNotificationCenter.current().notificationSettings()
        return settings.authorizationStatus == .authorized || settings.authorizationStatus == .provisional
    }
    static func requestPermission() async throws -> Bool {
        let center = UNUserNotificationCenter.current()
        let settings = await center.notificationSettings()
        if settings.authorizationStatus == .notDetermined {
            return try await center.requestAuthorization(options: [.alert])
        }
        return await authorized()
    }
    // A short-lived process in the containing app's bundle sends notifications with
    // the same identity/permission as the app. No account data goes into argv.
    static func handleCommand() -> Bool {
        let arguments = CommandLine.arguments
        guard arguments.contains("--notifications-authorized") || arguments.contains("--notify-passkey-use") else { return false }
        Task {
            do {
                let allowed = await authorized()
                if arguments.contains("--notifications-authorized") {
                    print("{\"authorized\":\(allowed)}"); exit(0)
                }
                guard allowed,
                      let data = try FileHandle.standardInput.read(upToCount: 8193), data.count <= 8192,
                      let account = try JSONSerialization.jsonObject(with: data) as? [String:String],
                      let site = account["site"], let username = account["username"] else { exit(1) }
                let content = UNMutableNotificationContent()
                content.title = "Passkey used"
                content.subtitle = site
                content.body = username
                try await UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: UUID().uuidString, content: content, trigger: nil))
                exit(0)
            } catch { exit(1) }
        }
        return true
    }
}
