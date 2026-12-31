import XCTest
import Security
@testable import HeyConversation

final class PersistenceTests: XCTestCase {
    private var previousCache: Data?
    private var previousCredential: Data?

    override func setUpWithError() throws {
        if FileManager.default.fileExists(atPath: SavedConversation.url.path) {
            previousCache = try Data(contentsOf: SavedConversation.url)
        }
        var query = Connection.keychain
        query[kSecReturnData as String] = true
        var item: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &item)
        guard status == errSecSuccess || status == errSecItemNotFound else {
            throw ConversationError("Could not preserve the test connection.")
        }
        previousCredential = item as? Data
        // These persistence tests must not contact any saved backend during refresh().
        try Connection.forget()
    }

    override func tearDownWithError() throws {
        if let previousCache { try previousCache.write(to: SavedConversation.url, options: .atomic) }
        else if FileManager.default.fileExists(atPath: SavedConversation.url.path) {
            try FileManager.default.removeItem(at: SavedConversation.url)
        }
        try Connection.forget()
        if let previousCredential {
            var query = Connection.keychain
            query[kSecValueData as String] = previousCredential
            query[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
            XCTAssertEqual(SecItemAdd(query as CFDictionary, nil), errSecSuccess)
        }
    }

    @MainActor func testMalformedOptionalTranscriptKeepsDraftsAndOutbox() throws {
        let chat = "cache-fixture-chat"
        let pending = OutboxMessage(chat: chat, text: "Keep this unsent message.")
        var saved = SavedConversation()
        saved.origin = "cache-fixture"; saved.chat = chat
        saved.drafts[chat] = "Keep this draft."
        saved.outbox = [pending]
        var object = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(saved)) as? [String: Any])
        object["messages"] = [["speaker": NSNull(), "text": "Unreadable derived transcript entry."]]
        try JSONSerialization.data(withJSONObject: object).write(to: SavedConversation.url, options: .atomic)

        let store = ConversationStore()
        defer { store.transport?.close() }
        XCTAssertEqual(store.saved.chat, chat)
        XCTAssertEqual(store.saved.origin, saved.origin)
        XCTAssertEqual(store.draft, "Keep this draft.")
        XCTAssertEqual(store.saved.outbox.map(\.id), [pending.id])
        XCTAssertEqual(store.saved.outbox.first?.chat, chat)
        XCTAssertTrue(store.messages.isEmpty)
        store.foreground(false)
        let persisted = try JSONDecoder().decode(SavedConversation.self, from: Data(contentsOf: SavedConversation.url))
        XCTAssertEqual(persisted.drafts[chat], "Keep this draft.")
        XCTAssertEqual(persisted.outbox.map(\.id), [pending.id])
        XCTAssertEqual(persisted.outbox.first?.text, pending.text)
    }

    @MainActor func testMalformedCacheIsNotOverwrittenByLifecyclePersistence() async throws {
        let source = Data(#"{"origin":"cache-fixture","drafts":{"chat":"Recover this draft"},"outbox":["#.utf8)
        try source.write(to: SavedConversation.url, options: .atomic)
        let store = ConversationStore()
        defer { store.transport?.close() }
        XCTAssertFalse(store.notice.isEmpty, "An unreadable saved conversation must not look like an empty account.")
        store.foreground(false)
        XCTAssertEqual(try Data(contentsOf: SavedConversation.url), source, "Backgrounding must retain the unreadable original.")
        await store.refresh()
        store.persist()
        XCTAssertEqual(try Data(contentsOf: SavedConversation.url), source, "Refresh/save must not replace unreadable user data with an empty cache.")
        store.saved.chat = "new-chat"
        store.draft = "Do not replace the recovery file with this send."
        await store.send()
        XCTAssertEqual(store.draft, "Do not replace the recovery file with this send.")
        XCTAssertTrue(store.saved.outbox.isEmpty)
        XCTAssertEqual(try Data(contentsOf: SavedConversation.url), source)
        store.foreground(false)
        await store.disconnect()
        let reset = try JSONDecoder().decode(SavedConversation.self, from: Data(contentsOf: SavedConversation.url))
        XCTAssertTrue(reset.outbox.isEmpty)
        XCTAssertTrue(reset.drafts.isEmpty)
        XCTAssertTrue(store.notice.isEmpty, "Explicitly confirmed disconnect must allow a clean connection afterward.")
    }

    @MainActor func testOfflineNavigationAndSendPersistBeforeReturning() async throws {
        let first = UUID().uuidString, second = UUID().uuidString
        var cache = SavedConversation()
        cache.chat = first
        cache.chats = [Chat(id: first, title: "First"), Chat(id: second, title: "Second")]
        cache.transcripts = [first: [Message(speaker: "You", text: "First transcript")],
                             second: [Message(speaker: "You", text: "Second transcript")]]
        cache.drafts = [first: "First draft", second: "Second draft"]
        try cache.save()
        let store = ConversationStore()
        defer { store.foreground(false); store.transport?.close() }
        XCTAssertEqual(store.chats.map(\.id), [first, second])
        XCTAssertEqual(store.messages.first?.text, "First transcript")
        store.busy = true // An unrelated remote action must not lock local navigation.
        store.showChats = true
        var started = ContinuousClock.now
        await store.select(second)
        XCTAssertLessThan(started.duration(to: .now), .milliseconds(50))
        XCTAssertEqual(store.saved.chat, second)
        XCTAssertEqual(store.messages.first?.text, "Second transcript")
        XCTAssertEqual(store.draft, "Second draft")
        XCTAssertFalse(store.showChats)
        started = .now
        await store.select(nil)
        XCTAssertLessThan(started.duration(to: .now), .milliseconds(50))
        let created = try XCTUnwrap(store.saved.chat)
        XCTAssertNotNil(UUID(uuidString: created))
        XCTAssertTrue(store.messages.isEmpty)
        XCTAssertTrue(store.draft.isEmpty)
        store.draft = "Send this only to the new chat"
        started = .now
        await store.send()
        XCTAssertLessThan(started.duration(to: .now), .milliseconds(50))
        XCTAssertTrue(store.draft.isEmpty)
        let message = try XCTUnwrap(store.saved.outbox.first)
        XCTAssertEqual(message.chat, created)
        let disk = try JSONDecoder().decode(SavedConversation.self, from: Data(contentsOf: SavedConversation.url))
        XCTAssertEqual(disk.pendingChats, [created])
        XCTAssertEqual(disk.outbox.map(\.id), [message.id])
        XCTAssertEqual(disk.drafts, [first: "First draft", second: "Second draft"])

        let relaunched = ConversationStore()
        defer { relaunched.foreground(false); relaunched.transport?.close() }
        XCTAssertEqual(relaunched.saved.chat, created)
        XCTAssertEqual(relaunched.chats.first?.id, created)
        XCTAssertEqual(relaunched.saved.outbox.map(\.id), [message.id])
        await relaunched.select(first)
        XCTAssertEqual(relaunched.messages.first?.text, "First transcript")
        XCTAssertEqual(relaunched.draft, "First draft")
        await relaunched.select(second)
        XCTAssertEqual(relaunched.messages.first?.text, "Second transcript")
        XCTAssertEqual(relaunched.draft, "Second draft")
        XCTAssertEqual(relaunched.saved.outbox.first?.chat, created)
    }
}
