import XCTest
@testable import HeyConversation

final class ApprovalRaceTests: XCTestCase {
    private func fixture(_ fields: [String: Bool] = [:]) async throws -> [String: Any] {
        var request = URLRequest(url: URL(string: "http://127.0.0.1:4787/control")!)
        request.httpMethod = "POST"
        request.httpBody = try JSONSerialization.data(withJSONObject: fields)
        let (data, response) = try await URLSession.shared.data(for: request)
        XCTAssertEqual((response as? HTTPURLResponse)?.statusCode, 200)
        return try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
    }

    @MainActor func testApprovalReplyFailureCannotOverrideNewerApprovalState() async throws {
        let previous = try Connection.load()
        let previousCache = try? Data(contentsOf: SavedConversation.url)
        defer {
            if let previous { XCTAssertNoThrow(try previous.save()) }
            else { XCTAssertNoThrow(try Connection.forget()) }
            if let previousCache { XCTAssertNoThrow(try previousCache.write(to: SavedConversation.url, options: .atomic)) }
            else if FileManager.default.fileExists(atPath: SavedConversation.url.path) {
                XCTAssertNoThrow(try FileManager.default.removeItem(at: SavedConversation.url))
            }
        }
        for replacement in [false, true] {
            _ = try await fixture(["reset": true, "longApproval": true])
            let connection = try Connection.profile(await fixtureProfile())
            try connection.save(); try SavedConversation().save()
            let store = ConversationStore()
            defer { store.foreground(false); store.transport?.close() }
            await store.refresh()
            let approval = try XCTUnwrap(store.snapshot?.approval)
            let chat = try XCTUnwrap(store.saved.chat)
            let draft = "Keep this draft after the accepted decision loses its reply."
            store.draft = draft; store.foreground(false)
            _ = try await fixture(["deferActions": true])
            let decision = Task { await store.action("allow", ["text": approval.id]) }
            defer { decision.cancel() }
            do {
                var status = try await fixture()
                let deadline = ContinuousClock.now.advanced(by: .seconds(3))
                while (status["pendingActions"] as? [Any])?.count != 1, ContinuousClock.now < deadline {
                    try await Task.sleep(for: .milliseconds(20)); status = try await fixture()
                }
                let pending = try XCTUnwrap(status["pendingActions"] as? [[String: Any]])
                XCTAssertEqual(pending.count, 1)
                XCTAssertEqual(pending.first?["action"] as? String, "allow")
                XCTAssertEqual(status["approvalDecisions"] as? [[String: String]], [["action": "allow", "text": approval.id]])
                XCTAssertTrue(store.busy)

                var nextID: String?
                if replacement {
                    status = try await fixture(["longApproval": true])
                    nextID = try XCTUnwrap((status["approval"] as? [String: String])?["id"])
                    XCTAssertNotEqual(nextID, approval.id)
                }
                await store.refresh()
                XCTAssertEqual(store.snapshot?.approval?.id, nextID, "A fresh poll must establish that the old approval has ended.")
                XCTAssertTrue(store.notice.isEmpty)
                _ = try await fixture(["releaseActions": true, "failAction": true])
                await decision.value

                XCTAssertEqual(store.snapshot?.approval?.id, nextID)
                XCTAssertTrue(store.notice.isEmpty,
                              "The old decision's reply failure must not override newer approval state: \(store.notice)")
                XCTAssertFalse(store.busy)
                XCTAssertTrue(store.connected)
                XCTAssertEqual(store.saved.chat, chat)
                XCTAssertEqual(store.draft, draft)
                status = try await fixture()
                XCTAssertEqual(status["approvalDecisions"] as? [[String: String]], [["action": "allow", "text": approval.id]])
            } catch {
                _ = try? await fixture(["releaseActions": true])
                decision.cancel(); await decision.value
                throw error
            }
        }
    }

    @MainActor func testApprovalDecisionOvertakesOlderPollingState() async throws {
        let previous = try Connection.load()
        let previousCache = try? Data(contentsOf: SavedConversation.url)
        defer {
            if let previous { XCTAssertNoThrow(try previous.save()) }
            else { XCTAssertNoThrow(try Connection.forget()) }
            if let previousCache { XCTAssertNoThrow(try previousCache.write(to: SavedConversation.url, options: .atomic)) }
            else if FileManager.default.fileExists(atPath: SavedConversation.url.path) {
                XCTAssertNoThrow(try FileManager.default.removeItem(at: SavedConversation.url))
            }
        }
        _ = try await fixture(["reset": true, "longApproval": true])
        let connection = try Connection.profile(await fixtureProfile())
        try connection.save(); try SavedConversation().save()
        let store = ConversationStore()
        defer { store.foreground(false); store.transport?.close() }
        await store.refresh()
        let approval = try XCTUnwrap(store.snapshot?.approval)
        let chat = try XCTUnwrap(store.saved.chat)
        let draft = "Keep this draft when an older approval poll arrives."
        store.draft = draft; store.foreground(false)
        _ = try await fixture(["deferIdleState": true])
        let olderRead = Task { await store.refresh() }
        defer { olderRead.cancel() }
        do {
            var status = try await fixture()
            let deadline = ContinuousClock.now.advanced(by: .seconds(3))
            while status["pendingIdleStates"] as? Int != 1, ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(20)); status = try await fixture()
            }
            XCTAssertEqual(status["pendingIdleStates"] as? Int, 1)
            // New reads can finish, while the old poll still contains the undecided approval.
            _ = try await fixture(["deferIdleState": false])
            await store.action("allow", ["text": approval.id])
            XCTAssertFalse(store.busy)
            XCTAssertNil(store.snapshot?.approval, "A successful decision must refresh without waiting for the old poll.")
            status = try await fixture()
            XCTAssertEqual(status["pendingIdleStates"] as? Int, 1, "The pre-decision response must remain held.")
            await store.action("decline", ["text": approval.id])
            _ = try await fixture(["releaseIdleState": true])
            await olderRead.value
            status = try await fixture()
            XCTAssertEqual(status["approvalDecisions"] as? [[String: String]], [["action": "allow", "text": approval.id]])
            XCTAssertNil(store.snapshot?.approval, "An old poll must not resurrect an already resolved approval.")
            XCTAssertTrue(store.notice.isEmpty, "An obsolete opposite tap must not leave a stale error: \(store.notice)")
            XCTAssertFalse(store.busy)
            XCTAssertTrue(store.connected)
            XCTAssertEqual(store.saved.chat, chat)
            XCTAssertEqual(store.draft, draft)
        } catch {
            _ = try? await fixture(["releaseIdleState": true])
            olderRead.cancel(); await olderRead.value
            throw error
        }
    }

    @MainActor func testRepeatedApprovalDecisionCannotPublishErrorAfterSuccess() async throws {
        let previous = try Connection.load()
        let previousCache = try? Data(contentsOf: SavedConversation.url)
        defer {
            if let previous { XCTAssertNoThrow(try previous.save()) }
            else { XCTAssertNoThrow(try Connection.forget()) }
            if let previousCache { XCTAssertNoThrow(try previousCache.write(to: SavedConversation.url, options: .atomic)) }
            else if FileManager.default.fileExists(atPath: SavedConversation.url.path) {
                XCTAssertNoThrow(try FileManager.default.removeItem(at: SavedConversation.url))
            }
        }
        for repeatedDecision in ["allow", "decline"] {
            _ = try await fixture(["reset": true, "longApproval": true])
            let connection = try Connection.profile(await fixtureProfile())
            try connection.save(); try SavedConversation().save()
            let store = ConversationStore()
            defer { store.foreground(false); store.transport?.close() }
            await store.refresh()
            let approval = try XCTUnwrap(store.snapshot?.approval)
            let chat = try XCTUnwrap(store.saved.chat)
            let draft = "Keep this draft while the decision's state reply is delayed."
            store.draft = draft; store.foreground(false)

            // The decision succeeds, but its state refresh keeps the old approval visible.
            _ = try await fixture(["deferIdleState": true])
            let firstDecision = Task { await store.action("allow", ["text": approval.id]) }
            defer { firstDecision.cancel() }
            do {
                var status = try await fixture()
                let deadline = ContinuousClock.now.advanced(by: .seconds(3))
                while status["pendingIdleStates"] as? Int != 1, ContinuousClock.now < deadline {
                    try await Task.sleep(for: .milliseconds(20)); status = try await fixture()
                }
                XCTAssertEqual(status["pendingIdleStates"] as? Int, 1)
                XCTAssertEqual(status["approvalDecisions"] as? [[String: String]], [["action": "allow", "text": approval.id]])
                XCTAssertEqual(store.snapshot?.approval?.id, approval.id)
                await store.action(repeatedDecision, ["text": approval.id])
                _ = try await fixture(["releaseIdleState": true])
                await firstDecision.value

                status = try await fixture()
                XCTAssertEqual(status["approvalDecisions"] as? [[String: String]], [["action": "allow", "text": approval.id]],
                               "A repeated or opposite tap must not decide the same approval again.")
                XCTAssertNil(store.snapshot?.approval)
                XCTAssertTrue(store.notice.isEmpty, "The successful decision must not leave a late \(repeatedDecision) error: \(store.notice)")
                XCTAssertTrue(store.connected)
                XCTAssertEqual(store.saved.chat, chat)
                XCTAssertEqual(store.draft, draft)
            } catch {
                _ = try? await fixture(["releaseIdleState": true])
                firstDecision.cancel(); await firstDecision.value
                throw error
            }
        }
    }
}
