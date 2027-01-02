import XCTest
@testable import HeyConversation

final class AttachmentImportTests: XCTestCase {
    private func fixture(_ fields: [String: Bool] = [:]) async throws -> [String: Any] {
        var request = URLRequest(url: URL(string: "http://127.0.0.1:4787/control")!)
        request.httpMethod = "POST"
        request.httpBody = try JSONSerialization.data(withJSONObject: fields)
        let (data, response) = try await URLSession.shared.data(for: request)
        XCTAssertEqual((response as? HTTPURLResponse)?.statusCode, 200)
        return try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
    }
    @MainActor private func pairedStore() async throws -> ConversationStore {
        _ = try await fixture(["reset": true])
        let profile = try await fixtureProfile()
        let store = ConversationStore()
        await store.disconnect()
        await store.connect(profile)
        store.foreground(false)
        XCTAssertTrue(store.connected, store.notice)
        return store
    }
    @MainActor private func attach(_ store: ConversationStore, name: String = "notes.txt") async throws -> ConversationAttachment {
        let chat = try XCTUnwrap(store.saved.chat)
        try await store.importAttachment(Data("File body for retry".utf8), name: name, type: "text/plain", chat: chat, origin: store.saved.origin)
        return try XCTUnwrap(store.saved.draftFiles?[chat]?.last)
    }

    func testOlderSavedConversationsDecodeWithoutAttachmentFields() throws {
        let old = Data(#"{"origin":"fixture","chat":"chat","drafts":{"chat":"Unsent text"},"outbox":[{"id":"id","chat":"chat","text":"Queued text"}]}"#.utf8)
        let saved = try JSONDecoder().decode(SavedConversation.self, from: old)
        XCTAssertNil(saved.draftFiles)
        XCTAssertNil(saved.outbox.first?.files)
        XCTAssertEqual(saved.drafts["chat"], "Unsent text")
    }

    func testFileImportRejectsDirectoriesEmptyAndOversizedFiles() throws {
        let directory = URL.documentsDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        XCTAssertThrowsError(try conversationImportData(directory))
        let url = directory.appendingPathComponent("input.bin")
        try Data().write(to: url)
        XCTAssertThrowsError(try conversationImportData(url))
        try Data(repeating: 1, count: 5 * 1024 * 1024 + 1).write(to: url)
        XCTAssertThrowsError(try conversationImportData(url))
        try Data([1, 2, 3]).write(to: url)
        XCTAssertEqual(try conversationImportData(url), Data([1, 2, 3]))
    }

    @MainActor func testImportedBytesAndFileOnlyOutboxSurviveRelaunchAndStayInTheirChat() async throws {
        let store = try await pairedStore()
        defer { store.transport?.close() }
        let source = try XCTUnwrap(store.saved.chat)
        let file = try await attach(store)
        let url = try conversationPendingAttachmentURL(file, chat: source)
        XCTAssertEqual(try String(contentsOf: url, encoding: .utf8), "File body for retry")
        await store.select(nil)
        let other = try XCTUnwrap(store.saved.chat)
        XCTAssertNotEqual(source, other)
        XCTAssertTrue(store.draftAttachments.isEmpty)
        let reloaded = ConversationStore()
        defer { reloaded.transport?.close() }
        XCTAssertEqual(reloaded.saved.draftFiles?[source], [file])
        await reloaded.select(source)
        reloaded.foreground(false)
        _ = try await fixture(["offline": true])
        reloaded.connected = false
        await reloaded.send()
        let queued = try XCTUnwrap(reloaded.saved.outbox.first)
        XCTAssertEqual(queued.chat, source)
        XCTAssertEqual(queued.files, [file])
        XCTAssertEqual(queued.text, "")
        XCTAssertTrue(reloaded.draftAttachments.isEmpty)
        let relaunched = ConversationStore()
        defer { relaunched.transport?.close() }
        XCTAssertEqual(relaunched.saved.outbox.first?.id, queued.id)
        XCTAssertEqual(relaunched.saved.outbox.first?.files, [file])
        XCTAssertTrue(FileManager.default.fileExists(atPath: url.path))
        await relaunched.disconnect()
        XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))
        _ = try await fixture(["offline": false])
    }

    @MainActor func testImportCapturesOriginalChatAndRejectsChangedAccount() async throws {
        let store = try await pairedStore()
        defer { store.transport?.close() }
        let original = try XCTUnwrap(store.saved.chat), origin = store.saved.origin
        await store.select(nil)
        try await store.importAttachment(Data([1, 2, 3]), name: "photo.heic", type: "image/heic", chat: original, origin: origin)
        XCTAssertTrue(store.draftAttachments.isEmpty)
        XCTAssertEqual(store.saved.draftFiles?[original]?.first?.name, "photo.heic")
        do {
            try await store.importAttachment(Data([1]), name: "secret.txt", type: "text/plain", chat: original, origin: "different-account")
            XCTFail("An import must not cross account boundaries.")
        } catch { XCTAssertTrue(error is CancellationError) }
        XCTAssertEqual(store.saved.draftFiles?[original]?.count, 1)
        await store.disconnect()
    }

    @MainActor func testImportLimitsAndRemovalPreserveOtherFiles() async throws {
        let store = try await pairedStore()
        defer { store.transport?.close() }
        let chat = try XCTUnwrap(store.saved.chat)
        let first = try await attach(store)
        for i in 1..<5 { _ = try await attach(store, name: "notes-\(i).txt") }
        do { _ = try await attach(store); XCTFail("Sixth attachment must be rejected.") } catch { }
        store.removeDraftAttachment(first, chat: chat)
        XCTAssertEqual(store.draftAttachments.count, 4)
        XCTAssertFalse(FileManager.default.fileExists(atPath: try conversationPendingAttachmentURL(first, chat: chat).path))
        for file in store.draftAttachments { XCTAssertTrue(FileManager.default.fileExists(atPath: try conversationPendingAttachmentURL(file, chat: chat).path)) }
        for data in [Data(), Data(repeating: 1, count: 5 * 1024 * 1024 + 1)] {
            do {
                try await store.importAttachment(data, name: "too-large.bin", type: "application/octet-stream", chat: chat, origin: store.saved.origin)
                XCTFail("Invalid attachment size must be rejected.")
            } catch { }
        }
        XCTAssertEqual(store.draftAttachments.count, 4)
        await store.disconnect()
    }

    @MainActor func testCleanupHonorsDurableReferencesWhenMetadataSaveHasNotHappened() async throws {
        let store = try await pairedStore()
        defer { store.transport?.close() }
        let file = try await attach(store), chat = try XCTUnwrap(store.saved.chat)
        let url = try conversationPendingAttachmentURL(file, chat: chat)
        store.saved.draftFiles = nil
        store.pruneAttachmentFiles()
        XCTAssertTrue(FileManager.default.fileExists(atPath: url.path), "A reference still on disk must protect bytes after a failed metadata write.")
        store.persist(); store.pruneAttachmentFiles()
        XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))
        await store.disconnect()
    }

    @MainActor func testLostUploadAndSendAcknowledgementsRetrySameIDsAfterRelaunch() async throws {
        let store = try await pairedStore()
        defer { store.transport?.close() }
        let chat = try XCTUnwrap(store.saved.chat), file = try await attach(store)
        let url = try conversationPendingAttachmentURL(file, chat: chat)
        _ = try await fixture(["loseUploadReply": true])
        await store.send()
        let lossDeadline = ContinuousClock.now.advanced(by: .seconds(10))
        while store.connected, ContinuousClock.now < lossDeadline { try await Task.sleep(for: .milliseconds(20)) }
        XCTAssertFalse(store.connected)
        let pending = try XCTUnwrap(store.saved.outbox.first)
        XCTAssertEqual(pending.files, [file])
        XCTAssertTrue(FileManager.default.fileExists(atPath: url.path))
        store.foreground(false)
        let reloaded = ConversationStore()
        defer { reloaded.transport?.close() }
        _ = try await fixture(["offline": false, "lost": true])
        await reloaded.refresh()
        XCTAssertEqual(reloaded.saved.outbox.first?.id, pending.id)
        XCTAssertTrue(FileManager.default.fileExists(atPath: url.path))
        await reloaded.refresh()
        await reloaded.refresh()
        let status = try await fixture()
        let uploads = try XCTUnwrap(status["uploadRequests"] as? [[String: Any]])
        XCTAssertGreaterThanOrEqual(uploads.count, 3)
        XCTAssertTrue(uploads.allSatisfy { $0["chat"] as? String == chat && $0["id"] as? String == file.id })
        XCTAssertEqual(status["receipts"] as? Int, 1)
        XCTAssertEqual(reloaded.messages.filter { $0.phoneID == pending.id }.count, 1)
        XCTAssertEqual(reloaded.messages.first(where: { $0.phoneID == pending.id })?.files, [file])
        XCTAssertTrue(reloaded.saved.outbox.isEmpty)
        XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))
        await reloaded.disconnect()
    }

    @MainActor func testMaximumSizeAttachmentUploadsAndDownloadsThroughPrivateTunnel() async throws {
        _ = try await fixture(["reset": true, "localDown": true])
        let profile = try await fixtureProfile()
        let store = ConversationStore()
        await store.disconnect()
        await store.connect(profile)
        store.foreground(false)
        defer { store.transport?.close() }
        XCTAssertTrue(store.connected, store.notice)
        let chat = try XCTUnwrap(store.saved.chat)
        let bytes = Data(repeating: 255, count: 5 * 1024 * 1024)
        try await store.importAttachment(bytes, name: "large.txt", type: "text/plain", chat: chat, origin: store.saved.origin)
        let file = try XCTUnwrap(store.draftAttachments.first)
        await store.send()
        let sendDeadline = ContinuousClock.now.advanced(by: .seconds(30))
        while !store.saved.outbox.isEmpty, ContinuousClock.now < sendDeadline { try await Task.sleep(for: .milliseconds(20)) }
        await store.refresh()
        XCTAssertTrue(store.saved.outbox.isEmpty, store.notice)
        XCTAssertEqual(store.transport?.route, "Private tunnel")
        XCTAssertEqual(store.messages.first?.files, [file])
        let preview = try await conversationAttachmentPreview(file, chat: chat, store: store)
        defer { try? FileManager.default.removeItem(at: preview.deletingLastPathComponent()) }
        XCTAssertEqual(try Data(contentsOf: preview), bytes)
        await store.disconnect()
    }
}
