import XCTest
import TalkCore

final class TranscriptionTests: XCTestCase {
    func testCancellationDiscardsPendingAudioAndNextRequestRestartsWorker() throws {
        guard ProcessInfo.processInfo.environment["HEY_TALK_TEST_APP"] != nil else {
            throw XCTSkip("Requires the current installed Hey Talk worker")
        }
        let client = Transcription()
        defer { client.cancel() }
        let ready = expectation(description: "Worker ready")
        client.warm { result in
            if case .failure(let error) = result { XCTFail(error.localizedDescription) }
            ready.fulfill()
        }
        wait(for: [ready], timeout: 60)
        let original = try XCTUnwrap(client.pid)
        let cancelled = expectation(description: "Cancelled audio is rejected")
        client.transcribe([Float](repeating: 0, count: 120 * PCMFrame.rate)) { result in
            if case .success = result { XCTFail("Cancelled audio must not be delivered") }
            cancelled.fulfill()
        }
        client.cancel()
        wait(for: [cancelled], timeout: 10)
        let restarted = expectation(description: "Next request succeeds")
        client.transcribe([Float](repeating: 0, count: PCMFrame.maxSamples + PCMFrame.rate)) { result in
            do {
                let transcript = try result.get().0
                XCTAssertEqual(transcript.text, "")
                XCTAssertTrue(transcript.words.isEmpty)
                XCTAssertFalse(transcript.model.isEmpty)
            } catch { XCTFail(error.localizedDescription) }
            restarted.fulfill()
        }
        wait(for: [restarted], timeout: 60)
        XCTAssertNotEqual(client.pid, original)
    }
}
