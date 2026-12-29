import XCTest
@testable import HeyConversation

final class AttachmentTests: XCTestCase {
    private func fixture(_ fields: [String: Bool] = [:]) async throws -> [String: Any] {
        var request = URLRequest(url: URL(string: "http://127.0.0.1:4787/control")!)
        request.httpMethod = "POST"
        request.httpBody = try JSONSerialization.data(withJSONObject: fields)
        let (data, response) = try await URLSession.shared.data(for: request)
        XCTAssertEqual((response as? HTTPURLResponse)?.statusCode, 200)
        return try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
    }
    @MainActor private func pairedStore() async throws -> ConversationStore {
        _ = try await fixture(["reset": true, "attachmentContent": true])
        let text = try await fixtureProfile()
        let store = ConversationStore()
        await store.disconnect()
        await store.connect(text)
        store.foreground(false)
        XCTAssertTrue(store.connected, store.notice)
        return store
    }
    private func previewDirectories() -> Set<String> {
        let directory = URL.cachesDirectory.appendingPathComponent("AttachmentPreviews", isDirectory: true)
        return Set((try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? [])
    }

    func testPreviewFilenameCannotEscapeItsCacheDirectory() {
        XCTAssertEqual(conversationAttachmentFilename("../../report.txt"), "report.txt")
        XCTAssertEqual(conversationAttachmentFilename("folder/na\u{0000}me:notes\\report.txt"), "namenotesreport.txt")
        XCTAssertEqual(conversationAttachmentFilename(".."), "Attachment")
        XCTAssertEqual(conversationAttachmentFilename("."), "Attachment")
        XCTAssertEqual(conversationAttachmentFilename("\n\t"), "Attachment")
    }

    @MainActor func testAttachmentOnlyMessageDownloadsAuthenticatedLocalPreview() async throws {
        let store = try await pairedStore()
        defer { store.transport?.close() }
        let message = try XCTUnwrap(store.messages.first)
        XCTAssertEqual(message.text, "")
        let file = try XCTUnwrap(message.files?.first)
        let chat = try XCTUnwrap(store.saved.chat)
        let preview = try await conversationAttachmentPreview(file, chat: chat, store: store)
        defer { try? FileManager.default.removeItem(at: preview.deletingLastPathComponent()) }
        XCTAssertTrue(preview.isFileURL)
        XCTAssertEqual(preview.lastPathComponent, "Conversation notes.txt")
        XCTAssertEqual(preview.deletingLastPathComponent().deletingLastPathComponent().lastPathComponent, "AttachmentPreviews")
        XCTAssertTrue(try String(contentsOf: preview, encoding: .utf8).contains("A quiet afternoon begins with one clear next step."))
        XCTAssertEqual(try Data(contentsOf: preview).count, file.size)
        let status = try await fixture()
        let request = try XCTUnwrap((status["attachmentRequests"] as? [[String: Any]])?.last)
        XCTAssertEqual(request["chat"] as? String, chat)
        XCTAssertEqual(request["media"] as? String, file.id)
        await store.disconnect()
    }

    @MainActor func testMismatchedAttachmentMetadataOrBytesNeverCreatePreview() async throws {
        let store = try await pairedStore()
        defer { store.transport?.close() }
        let file = try XCTUnwrap(store.messages.first?.files?.first)
        let chat = try XCTUnwrap(store.saved.chat)
        for flag in ["attachmentWrongMetadata", "attachmentWrongByteCount"] {
            let before = previewDirectories()
            _ = try await fixture([flag: true])
            do {
                let preview = try await conversationAttachmentPreview(file, chat: chat, store: store)
                try? FileManager.default.removeItem(at: preview.deletingLastPathComponent())
                XCTFail("Invalid attachment response was accepted: " + flag)
            } catch {
                XCTAssertTrue(error.localizedDescription.contains("incomplete"), error.localizedDescription)
            }
            XCTAssertEqual(previewDirectories(), before)
            _ = try await fixture([flag: false])
        }
        await store.disconnect()
    }

    @MainActor func testAttachmentDownloadsOverPrivateTunnelWhenLocalConnectionDrops() async throws {
        let store = try await pairedStore()
        defer { store.transport?.close() }
        let file = try XCTUnwrap(store.messages.first?.files?.first)
        let chat = try XCTUnwrap(store.saved.chat)
        _ = try await fixture(["localDown": true])
        store.transport?.close()
        store.transport = Transport(try XCTUnwrap(Connection.load()))
        let preview = try await conversationAttachmentPreview(file, chat: chat, store: store)
        defer { try? FileManager.default.removeItem(at: preview.deletingLastPathComponent()) }
        XCTAssertEqual(store.transport?.route, "Private tunnel")
        XCTAssertTrue(try String(contentsOf: preview, encoding: .utf8).contains("A quiet afternoon begins with one clear next step."))
        XCTAssertEqual(try Data(contentsOf: preview).count, file.size)
        let status = try await fixture(["localDown": false])
        let request = try XCTUnwrap((status["attachmentRequests"] as? [[String: Any]])?.last)
        XCTAssertEqual(request["chat"] as? String, chat)
        XCTAssertEqual(request["media"] as? String, file.id)
        await store.disconnect()
    }

    @MainActor func testStaleOrCancelledAttachmentRepliesCannotPresentOrLeavePreviewFiles() async throws {
        for interruption in ["chat", "transport", "cancel"] {
            let store = try await pairedStore()
            let original = try XCTUnwrap(store.transport)
            defer { original.close(); store.transport?.close() }
            let file = try XCTUnwrap(store.messages.first?.files?.first)
            let chat = try XCTUnwrap(store.saved.chat)
            store.saved.drafts[chat] = "Keep this draft while the attachment loads."
            store.persist()
            let before = previewDirectories()
            _ = try await fixture(["deferLifecycle": true])
            let pending = Task { try await conversationAttachmentPreview(file, chat: chat, store: store) }
            defer { pending.cancel() }
            var held = false
            let deadline = ContinuousClock.now.advanced(by: .seconds(5))
            while !held, ContinuousClock.now < deadline {
                let status = try await fixture()
                held = (status["pendingActions"] as? [[String: Any]])?.contains { $0["action"] as? String == "attachment" } == true
                if !held { try await Task.sleep(for: .milliseconds(20)) }
            }
            XCTAssertTrue(held)
            switch interruption {
            case "transport": store.transport = Transport(try XCTUnwrap(Connection.load()))
            case "cancel": pending.cancel()
            default: store.saved.chat = UUID().uuidString
            }
            _ = try await fixture(["releaseActions": true])
            do {
                let preview = try await pending.value
                try? FileManager.default.removeItem(at: preview.deletingLastPathComponent())
                XCTFail("An interrupted attachment reply produced a preview: " + interruption)
            } catch {
                XCTAssertTrue(error is CancellationError ||
                    (interruption == "cancel" && (error as? URLError)?.code == .cancelled), error.localizedDescription)
            }
            XCTAssertEqual(previewDirectories(), before)
            XCTAssertEqual(store.saved.drafts[chat], "Keep this draft while the attachment loads.")
            await store.disconnect()
        }
    }

    @MainActor func testQueuedAttachmentRemainsMetadataUntilDelivered() async throws {
        let store = try await pairedStore()
        defer { store.transport?.close() }
        _ = try await fixture(["queuedAttachment": true])
        await store.refresh()
        let file = try XCTUnwrap(store.snapshot?.queue?.first?.files?.first)
        XCTAssertEqual(file.name, "Conversation notes.txt")
        let before = previewDirectories()
        do {
            let preview = try await conversationAttachmentPreview(file, chat: try XCTUnwrap(store.saved.chat), store: store)
            try? FileManager.default.removeItem(at: preview.deletingLastPathComponent())
            XCTFail("A queued-only attachment must not pretend it can be fetched.")
        } catch { XCTAssertEqual(error.localizedDescription, "Attachment not found.") }
        XCTAssertEqual(previewDirectories(), before)
        await store.disconnect()
    }
}
