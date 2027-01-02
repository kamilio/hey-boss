import XCTest
@testable import HeyConversation

final class ConversationLinkTests: XCTestCase {
    private let chat = "ABCDEF12-3456-4789-ABCD-123456789012"
    private var connection: Connection {
        Connection(origin: URL(string: "https://relay.example")!, privateKey: "device-private-key",
                   remote: Connection.Remote(public_key: "device-public-key", bridge_url: "wss://relay.example/ws",
                       router_public_key: "router-public-key", tunnel_address: "10.0.0.2",
                       backend_url: "https://backend.example", token: "device-token",
                       local_url: "https://relay.example:8443"))
    }

    func testRoundTripContainsOnlyVersionServerFingerprintAndChat() throws {
        let link = try XCTUnwrap(ConversationLink(connection: connection, chat: chat))
        XCTAssertEqual(ConversationLink(url: link.url), link)
        XCTAssertEqual(link.chat, chat)
        let parts = try XCTUnwrap(URLComponents(url: link.url, resolvingAgainstBaseURL: false))
        XCTAssertEqual(Set(parts.queryItems!.map(\.name)), ["version", "server", "chat"])
        for value in [connection.privateKey, connection.remote!.token, connection.remote!.router_public_key,
                      connection.remote!.public_key!, "relay.example", "backend.example"] {
            XCTAssertFalse(link.url.absoluteString.contains(value))
        }
    }

    func testAnotherDeviceOnSamePairingMatchesDespiteDifferentCredentialsAndRoute() throws {
        let link = try XCTUnwrap(ConversationLink(connection: connection, chat: chat))
        var another = connection
        another.privateKey = "other-private-key"
        another.remote?.public_key = "other-public-key"
        another.remote?.token = "other-token"
        another.remote?.tunnel_address = "10.0.0.3"
        another.remote?.local_url = nil
        another.remote?.bridge_url = "wss://other-relay.example/ws"
        another.origin = URL(string: "https://other-relay.example")!
        XCTAssertTrue(link.matches(connection: another))
        another.remote?.backend_url = "https://different-backend.example"
        XCTAssertFalse(link.matches(connection: another))
        another = connection; another.remote?.router_public_key = "other-router-key"
        XCTAssertFalse(link.matches(connection: another))
    }

    func testDirectConnectionsRemainBoundToTheirSavedOrigin() throws {
        var direct = connection; direct.remote = nil
        let link = try XCTUnwrap(ConversationLink(connection: direct, chat: chat))
        direct.privateKey = "other-private-key"
        XCTAssertTrue(link.matches(connection: direct))
        direct.origin = URL(string: "https://different.example")!
        XCTAssertFalse(link.matches(connection: direct))
    }

    func testRejectsMalformedAndExtendedRoutes() throws {
        let link = try XCTUnwrap(ConversationLink(connection: connection, chat: chat))
        let valid = link.url.absoluteString
        let invalid = [valid + "&text=send-this", valid + "&token=secret", valid + "&chat=" + chat,
                       valid + "#fragment", valid.replacingOccurrences(of: "version=1", with: "version=2"),
                       valid.replacingOccurrences(of: "version=1&", with: ""),
                       valid.replacingOccurrences(of: "//chat?", with: "//chat/?"),
                       valid.replacingOccurrences(of: "//chat?", with: "//other?"),
                       valid.replacingOccurrences(of: "//chat?", with: "//user:password@chat?"),
                       valid.replacingOccurrences(of: "//chat?", with: "//chat:80?"),
                       valid.replacingOccurrences(of: "hey-conversation:", with: "https:"),
                       valid.replacingOccurrences(of: chat, with: "unknown"),
                       valid.replacingOccurrences(of: link.server, with: String(repeating: "g", count: 64)),
                       valid.replacingOccurrences(of: link.server, with: String(repeating: "a", count: 63)),
                       valid + String(repeating: "a", count: 512)]
        for value in invalid {
            if let url = URL(string: value) { XCTAssertNil(ConversationLink(url: url), value) }
        }
        XCTAssertNil(ConversationLink(connection: connection, chat: ""))
        XCTAssertNil(ConversationLink(connection: connection, chat: "latest"))
        XCTAssertNil(ConversationLink(connection: connection, chat: " " + chat))
    }

    func testUUIDCasePreservesTheServersChatID() throws {
        let link = try XCTUnwrap(ConversationLink(connection: connection, chat: chat.lowercased()))
        XCTAssertEqual(link.chat, chat.lowercased())
        XCTAssertEqual(ConversationLink(url: link.url), link)
    }

    func testHandoffContainsNoTitleOrContentAndDoesNotEnableSearch() throws {
        let link = try XCTUnwrap(ConversationLink(connection: connection, chat: chat))
        let activity = NSUserActivity(activityType: ConversationLink.activityType)
        activity.title = "Private chat title"
        activity.userInfo = ["draft": "Private draft", "token": "credential"]
        link.update(activity: activity)
        XCTAssertEqual(ConversationLink(activity: activity), link)
        XCTAssertEqual(activity.userInfo?.count, 1)
        XCTAssertEqual(activity.title, "Conversation")
        XCTAssertEqual(activity.requiredUserInfoKeys, ["link"])
        XCTAssertEqual(activity.targetContentIdentifier, link.server + "/" + chat)
        XCTAssertNil(activity.webpageURL)
        XCTAssertTrue(activity.isEligibleForHandoff)
        XCTAssertFalse(activity.isEligibleForSearch)
        XCTAssertFalse(activity.isEligibleForPublicIndexing)
        XCTAssertFalse(activity.isEligibleForPrediction)
    }

    func testRejectsUnrelatedOrExtendedHandoff() throws {
        let link = try XCTUnwrap(ConversationLink(connection: connection, chat: chat))
        let unrelated = NSUserActivity(activityType: "unrelated")
        link.update(activity: unrelated)
        XCTAssertNil(ConversationLink(activity: unrelated))
        let activity = NSUserActivity(activityType: ConversationLink.activityType)
        XCTAssertNil(ConversationLink(activity: activity))
        activity.userInfo = ["link": link.url.absoluteString, "text": "send-this"]
        XCTAssertNil(ConversationLink(activity: activity))
        activity.userInfo = ["link": 42]
        XCTAssertNil(ConversationLink(activity: activity))
    }
}
