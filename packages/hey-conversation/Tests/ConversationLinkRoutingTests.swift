import XCTest
@testable import HeyConversation

final class ConversationLinkRoutingTests: XCTestCase {
    private var previousCache: Data?
    private var previousConnection: Connection?

    override func setUpWithError() throws {
        previousCache = try? Data(contentsOf: SavedConversation.url)
        previousConnection = try Connection.load()
    }

    override func tearDownWithError() throws {
        if let previousCache { try previousCache.write(to: SavedConversation.url, options: .atomic) }
        else if FileManager.default.fileExists(atPath: SavedConversation.url.path) {
            try FileManager.default.removeItem(at: SavedConversation.url)
        }
        if let previousConnection { try previousConnection.save() }
        else { try Connection.forget() }
    }

    private func fixture(_ fields: [String: Bool] = [:]) async throws -> [String: Any] {
        var request = URLRequest(url: URL(string: "http://127.0.0.1:4787/control")!)
        request.httpMethod = "POST"
        request.httpBody = try JSONSerialization.data(withJSONObject: fields)
        let (data, response) = try await URLSession.shared.data(for: request)
        XCTAssertEqual((response as? HTTPURLResponse)?.statusCode, 200)
        return try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
    }

    @MainActor private func store() async throws -> ConversationStore {
        _ = try await fixture(["reset": true])
        let connection = try Connection.profile(await fixtureProfile())
        try connection.save(); try SavedConversation().save()
        let store = ConversationStore()
        await store.refresh()
        return store
    }

    @MainActor func testExactLinkPreservesBothDraftsAndDoesNotSendQueuedMessages() async throws {
        let store = try await store()
        defer { store.foreground(false); store.transport?.close() }
        let first = try XCTUnwrap(store.saved.chat)
        let link = try XCTUnwrap(ConversationLink(connection: store.transport!.connection, chat: first))
        store.draft = "Keep the first draft."
        await store.select(nil)
        let second = try XCTUnwrap(store.saved.chat)
        store.draft = "Keep the second draft."
        let queued = OutboxMessage(chat: second, text: "Do not send on link opening.")
        store.saved.outbox = [queued]
        let opened = await store.open(link)
        XCTAssertTrue(opened)
        XCTAssertEqual(store.saved.chat, first)
        XCTAssertEqual(store.snapshot?.chat, first)
        XCTAssertEqual(store.draft, "Keep the first draft.")
        XCTAssertEqual(store.saved.drafts[second], "Keep the second draft.")
        XCTAssertEqual(store.saved.outbox.map(\.id), [queued.id])
        XCTAssertFalse(store.voiceOn); XCTAssertFalse(store.voiceStarting)
        let status = try await fixture()
        XCTAssertEqual(status["sendAttempts"] as? Int, 0)
        XCTAssertTrue(status["session"] is NSNull)
        let saved = try JSONDecoder().decode(SavedConversation.self, from: Data(contentsOf: SavedConversation.url))
        XCTAssertEqual(saved.drafts, store.saved.drafts)
        XCTAssertEqual(saved.outbox.map(\.id), [queued.id])
    }

    @MainActor func testMissingChatCannotFallBackToCurrentChat() async throws {
        let store = try await store()
        defer { store.foreground(false); store.transport?.close() }
        let original = store.saved.chat
        store.draft = "Keep this draft on invalid link."
        let link = try XCTUnwrap(ConversationLink(connection: store.transport!.connection, chat: UUID().uuidString))
        // The fixture returns its current chat for unknown IDs, modeling an older server.
        let opened = await store.open(link)
        XCTAssertFalse(opened)
        XCTAssertEqual(store.saved.chat, original)
        XCTAssertEqual(store.snapshot?.chat, original)
        XCTAssertEqual(store.draft, "Keep this draft on invalid link.")
        XCTAssertFalse(store.notice.isEmpty)
        let status = try await fixture()
        XCTAssertEqual(status["sendAttempts"] as? Int, 0)
        XCTAssertTrue(status["session"] is NSNull)
    }

    @MainActor func testWrongPairingAndActiveVoiceAreRejectedBeforeReading() async throws {
        let store = try await store()
        defer { store.voiceOn = false; store.voiceStarting = false; store.foreground(false); store.transport?.close() }
        let original = try XCTUnwrap(store.saved.chat)
        store.draft = "Keep my draft."
        var other = store.transport!.connection
        other.remote?.router_public_key = "another-router"
        let wrongServer = try XCTUnwrap(ConversationLink(connection: other, chat: original))
        // A state request would be held; rejected routes must return without making it.
        _ = try await fixture(["deferIdleState": true])
        let wrongOpened = await store.open(wrongServer)
        XCTAssertFalse(wrongOpened)
        let link = try XCTUnwrap(ConversationLink(connection: store.transport!.connection, chat: original))
        store.voiceOn = true
        let voiceOpened = await store.open(link)
        XCTAssertFalse(voiceOpened)
        XCTAssertTrue(store.voiceOn)
        store.voiceOn = false; store.voiceStarting = true
        let startingOpened = await store.open(link)
        XCTAssertFalse(startingOpened)
        XCTAssertTrue(store.voiceStarting)
        let status = try await fixture(["releaseIdleState": true])
        XCTAssertEqual(status["pendingIdleStates"] as? Int, 0)
        XCTAssertEqual(store.saved.chat, original)
        XCTAssertEqual(store.draft, "Keep my draft.")
    }

    @MainActor func testMismatchedReplyKeepsSelectionAndDraft() async throws {
        let store = try await store()
        defer { store.foreground(false); store.transport?.close() }
        let original = try XCTUnwrap(store.saved.chat)
        store.draft = "Keep this draft on wrong response."
        let link = try XCTUnwrap(ConversationLink(connection: store.transport!.connection, chat: original))
        _ = try await fixture(["mismatchedChat": true])
        let opened = await store.open(link)
        _ = try await fixture(["mismatchedChat": false])
        XCTAssertFalse(opened)
        XCTAssertEqual(store.saved.chat, original)
        XCTAssertEqual(store.snapshot?.chat, original)
        XCTAssertEqual(store.draft, "Keep this draft on wrong response.")
    }

    @MainActor func testOlderPollCannotUndoExactLinkSelection() async throws {
        let store = try await store()
        defer { store.foreground(false); store.transport?.close() }
        let first = try XCTUnwrap(store.saved.chat)
        let link = try XCTUnwrap(ConversationLink(connection: store.transport!.connection, chat: first))
        store.draft = "First draft."
        await store.select(nil)
        let second = try XCTUnwrap(store.saved.chat)
        store.draft = "Second draft."
        _ = try await fixture(["deferIdleState": true])
        let oldPoll = Task { await store.refresh() }
        defer { oldPoll.cancel() }
        do {
            var status = try await fixture()
            let deadline = ContinuousClock.now.advanced(by: .seconds(3))
            while status["pendingIdleStates"] as? Int != 1, ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(20)); status = try await fixture()
            }
            XCTAssertEqual(status["pendingIdleStates"] as? Int, 1)
            _ = try await fixture(["deferIdleState": false])
            let opened = await store.open(link)
            XCTAssertTrue(opened)
            _ = try await fixture(["releaseIdleState": true])
            await oldPoll.value
            XCTAssertEqual(store.saved.chat, first)
            XCTAssertEqual(store.snapshot?.chat, first)
            XCTAssertEqual(store.draft, "First draft.")
            XCTAssertEqual(store.saved.drafts[second], "Second draft.")
        } catch {
            _ = try? await fixture(["releaseIdleState": true])
            throw error
        }
    }

    @MainActor func testSiriArrivingDuringLookupCannotBeRedirectedIntoLinkedChat() async throws {
        let store = try await store()
        defer { store.foreground(false); store.transport?.close() }
        let first = try XCTUnwrap(store.saved.chat)
        let link = try XCTUnwrap(ConversationLink(connection: store.transport!.connection, chat: first))
        await store.select(nil)
        let original = store.saved.chat
        store.draft = "Keep this draft."
        _ = try await fixture(["deferIdleState": true])
        let opening = Task { await store.open(link) }
        var siriID: UUID?
        defer {
            opening.cancel()
            if let siriID { _ = SiriRequests.shared.consume(id: siriID) }
        }
        do {
            var status = try await fixture()
            let deadline = ContinuousClock.now.advanced(by: .seconds(3))
            while status["pendingIdleStates"] as? Int != 1, ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(20)); status = try await fixture()
            }
            XCTAssertEqual(status["pendingIdleStates"] as? Int, 1)
            SiriRequests.shared.enqueue(.ask("Do not redirect this request."))
            siriID = SiriRequests.shared.pending.last?.id
            _ = try await fixture(["releaseIdleState": true])
            let opened = await opening.value
            XCTAssertFalse(opened)
            XCTAssertEqual(store.saved.chat, original)
            XCTAssertEqual(store.draft, "Keep this draft.")
            XCTAssertTrue(SiriRequests.shared.pending.contains { $0.id == siriID })
            status = try await fixture()
            XCTAssertEqual(status["sendAttempts"] as? Int, 0)
            XCTAssertTrue(status["session"] is NSNull)
        } catch {
            _ = try? await fixture(["releaseIdleState": true])
            throw error
        }
    }
}
