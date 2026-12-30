import AVFoundation
import XCTest
import TalkCore
@testable import HeyTalk

final class RecordingArchiveTests: XCTestCase {
    func testRecoveryIsRemovedOnlyAfterArchivalSucceeds() throws {
        let root = URL(fileURLWithPath: FileManager.default.currentDirectoryPath).appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        var pending: RecordingArchive.Pending? = try RecordingArchive.Pending(in: root.appendingPathComponent("recovery"))
        let url = try XCTUnwrap(pending?.url)
        let samples: [Float] = [0.25, -0.25]
        try pending?.append(samples)
        pending = nil
        let history = DictationHistory(directory: root)
        let archive = root.appendingPathComponent("recordings")
        try Data().write(to: archive) // A failed destination must not destroy recovery.
        history.saveRecording(samples, replacing: url)
        history.finishPendingWrites()
        XCTAssertEqual(try AudioCapture.readFile(url.path), samples)
        try FileManager.default.removeItem(at: archive)
        history.saveRecording(samples, replacing: url)
        history.finishPendingWrites()
        XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))
        XCTAssertEqual(try AudioCapture.readFile(archive.appendingPathComponent("recording-1.wav").path), samples)
    }

    func testRecoveryIsReadableWhileRecordingAndAfterWriterCloses() throws {
        let root = URL(fileURLWithPath: FileManager.default.currentDirectoryPath).appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        var pending: RecordingArchive.Pending? = try RecordingArchive.Pending(in: root)
        let url = try XCTUnwrap(pending?.url)
        let samples: [Float] = [0, 0.1234567, -0.5, 0]
        for _ in 0..<20 { try pending?.append(samples) }
        let expected = Array(repeating: samples, count: 20).flatMap { $0 }
        XCTAssertEqual(try AudioCapture.readFile(url.path), expected)
        pending = nil
        XCTAssertEqual(try AudioCapture.readFile(url.path), expected)
        XCTAssertEqual(try FileManager.default.attributesOfItem(atPath: url.path)[.posixPermissions] as? Int, 0o600)
    }

    func testOnlyLatestHundredCompleteRecordingsCanBeReplayed() throws {
        let files = FileManager.default
        let root = URL(fileURLWithPath: files.currentDirectoryPath).appendingPathComponent(UUID().uuidString)
        let directory = root.appendingPathComponent("recordings")
        defer { try? files.removeItem(at: root) }
        func samples(_ take: Int) -> [Float] { [0, Float(take) / 105, -0.1234567, 0] }
        for take in 1...103 {
            let history = DictationHistory(directory: root)
            history.saveRecording(samples(take))
            history.saveRecording([])
            history.finishPendingWrites()
            let names = try files.contentsOfDirectory(atPath: directory.path)
            XCTAssertEqual(names.count, min(take, 100))
            for i in max(1, take - 99)...take {
                let url = directory.appendingPathComponent("recording-\(i).wav")
                XCTAssertEqual(try AudioCapture.readFile(url.path), samples(i))
                XCTAssertEqual(try files.attributesOfItem(atPath: url.path)[.posixPermissions] as? Int, 0o600)
            }
        }
    }

    func testSavedEvaluationKeepsPairedTranscriptsAfterRecordingsRotate() throws {
        let files = FileManager.default
        let root = URL(fileURLWithPath: files.currentDirectoryPath).appendingPathComponent(UUID().uuidString)
        defer { try? files.removeItem(at: root) }
        let history = DictationHistory(directory: root)
        let samples: [Float] = [0.25, -0.25]
        let microphone = Dictation(text: "18% power", originalText: "eighteen percent power", audioSeconds: 2.0 / 16_000, source: "microphone")
        let file = Dictation(text: "Other file", originalText: "Other file", audioSeconds: 1, source: "file")
        history.saveRecording(samples)
        let saved = expectation(description: "transcripts saved")
        saved.expectedFulfillmentCount = 2
        history.save(microphone) { XCTAssertTrue($0); saved.fulfill() }
        history.save(file) { XCTAssertTrue($0); saved.fulfill() }
        wait(for: [saved], timeout: 5)
        try Data("Codex\n".utf8).write(to: root.appendingPathComponent("vocabulary.md"))
        let destination = root.appendingPathComponent("evals/first")
        let exported = expectation(description: "evaluation saved")
        history.exportRecordings(to: destination) { result in
            XCTAssertEqual(try? result.get(), 1)
            exported.fulfill()
        }
        wait(for: [exported], timeout: 5)
        let json = try JSONSerialization.jsonObject(with: Data(contentsOf: destination.appendingPathComponent("recording-1.json"))) as! [String: Any]
        XCTAssertEqual(json["id"] as? String, microphone.id.uuidString)
        XCTAssertEqual(json["original_text"] as? String, microphone.originalText)
        XCTAssertEqual(json["text"] as? String, microphone.text)
        XCTAssertEqual(json["recognition_model"] as? String, "orukeet-v0.1.0-q8")
        XCTAssertEqual(json["recognition_runtime"] as? String, "orukeet-metal-v0.1.1")
        XCTAssertEqual(try String(contentsOf: destination.appendingPathComponent("vocabulary.md"), encoding: .utf8), "Codex\n")
        XCTAssertEqual(try files.attributesOfItem(atPath: destination.path)[.posixPermissions] as? Int, 0o700)
        XCTAssertEqual(try files.attributesOfItem(atPath: destination.appendingPathComponent("recording-1.json").path)[.posixPermissions] as? Int, 0o600)
        for _ in 0..<100 { history.saveRecording(samples) }
        history.finishPendingWrites()
        XCTAssertFalse(files.fileExists(atPath: root.appendingPathComponent("recordings/recording-1.wav").path))
        XCTAssertFalse(files.fileExists(atPath: root.appendingPathComponent("recordings/recording-1.json").path))
        XCTAssertEqual(try AudioCapture.readFile(destination.appendingPathComponent("recording-1.wav").path), samples)
        XCTAssertThrowsError(try RecordingArchive.export(from: root, to: destination))
        XCTAssertEqual(try files.contentsOfDirectory(atPath: destination.path).count, 3)
    }

    func testFailedRecordingCannotReplaceAnEarlierTranscript() throws {
        let files = FileManager.default
        let root = URL(fileURLWithPath: files.currentDirectoryPath).appendingPathComponent(UUID().uuidString)
        defer { try? files.removeItem(at: root) }
        let history = DictationHistory(directory: root)
        history.saveRecording([0.25])
        history.finishPendingWrites()
        let original = root.appendingPathComponent("recordings")
        let moved = root.appendingPathComponent("moved")
        try files.moveItem(at: original, to: moved)
        try Data().write(to: original)
        history.saveRecording([0.5])
        history.finishPendingWrites()
        try files.removeItem(at: original)
        try files.moveItem(at: moved, to: original)
        let entry = Dictation(text: "Failed take", originalText: "Failed take", audioSeconds: 1, source: "microphone")
        let saved = expectation(description: "history saved without audio")
        history.save(entry) { XCTAssertTrue($0); saved.fulfill() }
        wait(for: [saved], timeout: 5)
        XCTAssertFalse(files.fileExists(atPath: original.appendingPathComponent("recording-1.json").path))
        XCTAssertThrowsError(try RecordingArchive.export(from: root.appendingPathComponent("missing"), to: root.appendingPathComponent("empty-eval")))
        XCTAssertFalse(files.fileExists(atPath: root.appendingPathComponent("empty-eval").path))
    }
}
