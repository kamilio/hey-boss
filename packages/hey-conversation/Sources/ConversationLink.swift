import Foundation
import CryptoKit

struct ConversationLink: Equatable {
    static let activityType = "local.hey-boss.conversation.chat"
    let server: String
    let chat: String

    init?(connection: Connection, chat: String) {
        guard let id = UUID(uuidString: chat), id.uuidString.lowercased() == chat.lowercased() else { return nil }
        server = Self.fingerprint(connection)
        self.chat = chat
    }

    init?(url: URL) {
        guard url.absoluteString.utf8.count <= 512,
              let parts = URLComponents(url: url, resolvingAgainstBaseURL: false),
              parts.scheme == "hey-conversation", parts.host == "chat", parts.path.isEmpty,
              parts.user == nil, parts.password == nil, parts.port == nil, parts.fragment == nil,
              let items = parts.queryItems, items.count == 3,
              Set(items.map(\.name)) == ["version", "server", "chat"],
              items.first(where: { $0.name == "version" })?.value == "1",
              let server = items.first(where: { $0.name == "server" })?.value,
              server.utf8.count == 64, server.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }),
              let chat = items.first(where: { $0.name == "chat" })?.value,
              let id = UUID(uuidString: chat), id.uuidString.lowercased() == chat.lowercased() else { return nil }
        self.server = server
        self.chat = chat
    }

    var url: URL {
        var parts = URLComponents()
        parts.scheme = "hey-conversation"; parts.host = "chat"
        parts.queryItems = [URLQueryItem(name: "version", value: "1"),
                            URLQueryItem(name: "server", value: server), URLQueryItem(name: "chat", value: chat)]
        return parts.url!
    }

    func matches(connection: Connection) -> Bool { server == Self.fingerprint(connection) }

    // The paired router/backend identity stays stable across per-device credentials and LAN routes.
    private static func fingerprint(_ connection: Connection) -> String {
        SHA256.hash(data: Data(connection.storageID.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    init?(activity: NSUserActivity) {
        guard activity.activityType == Self.activityType,
              let info = activity.userInfo, info.count == 1,
              let value = info["link"] as? String, let url = URL(string: value) else { return nil }
        self.init(url: url)
    }

    func update(activity: NSUserActivity) {
        activity.title = "Conversation"
        activity.userInfo = ["link": url.absoluteString]
        activity.requiredUserInfoKeys = ["link"]
        activity.targetContentIdentifier = server + "/" + chat
        activity.webpageURL = nil
        activity.isEligibleForHandoff = true
        activity.isEligibleForSearch = false
        activity.isEligibleForPublicIndexing = false
        activity.isEligibleForPrediction = false
    }
}
