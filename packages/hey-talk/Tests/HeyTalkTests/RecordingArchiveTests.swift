import AVFoundation
import XCTest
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

    func testOnlyLatestFiveCompleteRecordingsCanBeReplayed() throws {
        let files = FileManager.default
        let root = URL(fileURLWithPath: files.currentDirectoryPath).appendingPathComponent(UUID().uuidString)
        let directory = root.appendingPathComponent("recordings")
        defer { try? files.removeItem(at: root) }
        func samples(_ take: Int) -> [Float] { [0, Float(take) / 9, -0.1234567, 0] }
        for take in 1...8 {
            let history = DictationHistory(directory: root)
            history.saveRecording(samples(take))
            history.saveRecording([])
            history.finishPendingWrites()
            let names = try files.contentsOfDirectory(atPath: directory.path)
            XCTAssertEqual(names.count, min(take, 5))
            for i in max(1, take - 4)...take {
                let url = directory.appendingPathComponent("recording-\(i).wav")
                XCTAssertEqual(try AudioCapture.readFile(url.path), samples(i))
                XCTAssertEqual(try files.attributesOfItem(atPath: url.path)[.posixPermissions] as? Int, 0o600)
            }
        }
    }
}
