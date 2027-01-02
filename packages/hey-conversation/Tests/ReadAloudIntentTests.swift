import XCTest
@testable import HeyConversation

final class ReadAloudIntentTests: XCTestCase {
    func testRequiresUnlockedForegroundApp() {
        XCTAssertTrue(ReadAloudIntent.openAppWhenRun)
        XCTAssertEqual(ReadAloudIntent.authenticationPolicy, .requiresLocalDeviceAuthentication)
    }

    @MainActor func testEmptyInputDoesNotCreateARequest() async {
        let requests = ReadAloudRequests()
        do {
            try await requests.read(" \n\t ")
            XCTFail("Empty input must fail without opening a reader.")
        } catch { XCTAssertFalse(error is CancellationError) }
        XCTAssertNil(requests.request)
    }

    @MainActor func testIntentPassesSharedURLWithoutEnqueuingChatActions() async throws {
        let siri = SiriRequests.shared.pending
        let intent = ReadAloudIntent()
        intent.input = "https://example.com/article?from=share"
        let task = Task { try await intent.perform() }
        await Task.yield()
        let request = try XCTUnwrap(ReadAloudRequests.shared.request)
        XCTAssertEqual(request.input, intent.input)
        XCTAssertEqual(SiriRequests.shared.pending, siri)
        ReadAloudRequests.shared.cancel(id: request.id)
        do { _ = try await task.value; XCTFail("The intent must propagate reader cancellation.") }
        catch { XCTAssertTrue(error is CancellationError) }
        XCTAssertNil(ReadAloudRequests.shared.request)
    }

    @MainActor func testColdLaunchWaitsForForegroundAndCancellationClearsInput() async throws {
        let requests = ReadAloudRequests()
        let siri = SiriRequests.shared.pending
        let task = Task { try await requests.read("  Private shared text  ") }
        await Task.yield()
        let request = try XCTUnwrap(requests.request)
        XCTAssertEqual(request.input, "Private shared text")
        XCTAssertNil(request.player.document, "Cold launch must wait for the foreground scene.")
        XCTAssertEqual(SiriRequests.shared.pending, siri, "Reading must not enqueue chat or microphone actions.")
        task.cancel()
        do { try await task.value; XCTFail("Cancellation must reach the Shortcuts invocation.") }
        catch { XCTAssertTrue(error is CancellationError) }
        XCTAssertNil(requests.request, "Shared input must not remain queued after cancellation.")
    }

    @MainActor func testActiveConversationAudioRejectsReading() async throws {
        let requests = ReadAloudRequests()
        let task = Task { try await requests.read("https://example.com/private-article") }
        await Task.yield()
        let request = try XCTUnwrap(requests.request)
        requests.start(id: request.id, audioBusy: true)
        do { try await task.value; XCTFail("Reading must not compete with conversation audio.") }
        catch { XCTAssertFalse(error is CancellationError) }
        XCTAssertNil(request.player.document, "Reject before fetching a shared URL.")
        XCTAssertNil(requests.request)
    }

    @MainActor func testConcurrentReadIsRejectedAndOldCancellationCannotStopNextRead() async throws {
        let requests = ReadAloudRequests()
        let first = Task { try await requests.read("First selection") }
        await Task.yield()
        let firstID = try XCTUnwrap(requests.request?.id)
        do { try await requests.read("Second selection"); XCTFail("One reader must own audio at a time.") }
        catch { XCTAssertFalse(error is CancellationError) }
        XCTAssertEqual(requests.request?.id, firstID)
        requests.cancel(id: firstID)
        _ = try? await first.value

        let next = Task { try await requests.read("Next selection") }
        await Task.yield()
        let nextID = try XCTUnwrap(requests.request?.id)
        requests.cancel(id: firstID)
        XCTAssertEqual(requests.request?.id, nextID)
        requests.cancel(id: nextID)
        _ = try? await next.value
        XCTAssertNil(requests.request)
    }

    @MainActor func testAlreadyCancelledInvocationNeverQueuesInput() async {
        let requests = ReadAloudRequests()
        let task = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            try await requests.read("Private text")
        }
        do { try await task.value; XCTFail("An already cancelled invocation must not start reading.") }
        catch { XCTAssertTrue(error is CancellationError) }
        XCTAssertNil(requests.request)
    }

    @MainActor func testForegroundReadingWaitsForSpeechCompletion() async throws {
        let requests = ReadAloudRequests()
        let finished = expectation(description: "Speech completed")
        let task = Task {
            try await requests.read("Hello.")
            finished.fulfill()
        }
        await Task.yield()
        let request = try XCTUnwrap(requests.request)
        requests.start(id: request.id, audioBusy: false)
        await fulfillment(of: [finished], timeout: 30)
        task.cancel()
        try await task.value
        XCTAssertEqual(request.player.state, .finished)
        XCTAssertEqual(request.player.progress, 1)
        XCTAssertNil(requests.request)
    }

    @MainActor func testCancellationStopsForegroundSpeech() async throws {
        let requests = ReadAloudRequests()
        let task = Task { try await requests.read(String(repeating: "Read this passage aloud. ", count: 100)) }
        await Task.yield()
        let request = try XCTUnwrap(requests.request)
        requests.start(id: request.id, audioBusy: false)
        await Task.yield()
        XCTAssertEqual(request.player.state, .speaking)
        task.cancel()
        do { try await task.value; XCTFail("Cancelled speech must not return success.") }
        catch { XCTAssertTrue(error is CancellationError) }
        XCTAssertEqual(request.player.state, .stopped)
        XCTAssertNil(requests.request)
    }
}
