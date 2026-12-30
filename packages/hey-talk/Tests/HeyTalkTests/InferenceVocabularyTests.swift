import XCTest
import TalkCore
@testable import HeyTalk

final class InferenceVocabularyTests: XCTestCase {
    func testMissingModelFailsBeforeStartingNativeInference() throws {
        let missing = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString).path
        XCTAssertThrowsError(try runInferenceWorker(model: missing, library: missing)) {
            XCTAssertEqual($0.localizedDescription, "Orukeet Metal model is missing. Run the hey-talk installer.")
        }
    }

    func testSpeechSilenceAndPausesThroughPackagedWorker() throws {
        let environment = ProcessInfo.processInfo.environment
        guard let appPath = environment["HEY_TALK_TEST_APP"] else {
            throw XCTSkip("Run ./test-vocabulary.sh after building the app")
        }
        let app = URL(fileURLWithPath: appPath)
        let directory = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
            .appendingPathComponent(".build/hey-talk-vocabulary-\(UUID())")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }

        let worker = Process(), input = Pipe(), output = Pipe()
        worker.executableURL = app.appendingPathComponent("Contents/Helpers/hey-talk-inference")
        worker.arguments = ["--worker"]
        worker.standardInput = input; worker.standardOutput = output
        try Wire.prepare(input.fileHandleForWriting.fileDescriptor)
        try Wire.prepare(output.fileHandleForReading.fileDescriptor)
        try worker.run()
        defer {
            try? input.fileHandleForWriting.close()
            if worker.isRunning { worker.terminate() }
            worker.waitUntilExit()
        }
        let ready = try JSONSerialization.jsonObject(with: Wire.line(from: output.fileHandleForReading.fileDescriptor, timeout: 60)) as? [String: Any]
        XCTAssertEqual(ready?["ready"] as? Bool, true, "\(ready ?? [:])")
        guard ready?["ready"] as? Bool == true else { return }

        var latestWords: [Transcript.Word] = []
        func transcribe(_ samples: [Float]) throws -> String {
            let start = ProcessInfo.processInfo.systemUptime
            try Wire.write(PCMFrame.encode(samples), to: input.fileHandleForWriting.fileDescriptor)
            let response = try JSONDecoder().decode(Transcript.self, from: Wire.line(from: output.fileHandleForReading.fileDescriptor, timeout: 30))
            let text = response.text
            latestWords = response.words
            XCTAssertFalse(response.model.isEmpty)
            XCTAssertFalse(response.runtime.isEmpty)
            if !text.isEmpty { XCTAssertFalse(latestWords.isEmpty) }
            var previousEnd = 0.0, previousOffset = 0
            for word in latestWords {
                XCTAssertGreaterThanOrEqual(word.start, previousEnd)
                XCTAssertGreaterThanOrEqual(word.end, word.start)
                XCTAssertLessThanOrEqual(word.end, Double(samples.count) / 16_000)
                XCTAssertGreaterThan(word.offset, previousOffset)
                XCTAssertLessThanOrEqual(word.offset, text.utf16.count)
                let prefix = (text as NSString).substring(to: word.offset)
                XCTAssertTrue(prefix.hasSuffix(word.text), prefix)
                previousEnd = word.end; previousOffset = word.offset
            }
            let seconds = ProcessInfo.processInfo.systemUptime - start
            print("Metal: \(String(format: "%.3f", seconds))s / \(String(format: "%.2f", Double(samples.count) / 16_000))s audio: \(text)")
            XCTAssertLessThan(seconds, max(2, Double(samples.count) / 16_000))
            return text
        }

        let cases: [(String, [String])] = [
            ("Mary uses the notebook to work on a project.", ["notebook", "project"]),
            ("The server runs behind a firewall. The laptop has a keyboard.", ["firewall", "keyboard"]),
            ("The cloud is gray. A camel walks past the boss. I wrote a poem.", ["cloud", "camel", "boss", "poem"]),
        ]
        var phrases: [[Float]] = []
        for (index, entry) in cases.enumerated() {
            let audio = directory.appendingPathComponent("\(index).aiff")
            let speech = Process()
            speech.executableURL = URL(fileURLWithPath: "/usr/bin/say")
            speech.arguments = ["-v", "Samantha", "-o", audio.path, entry.0]
            try speech.run(); speech.waitUntilExit()
            XCTAssertEqual(speech.terminationStatus, 0)
            let samples = try AudioCapture.readFile(audio.path)
            phrases.append(samples)
            let text = try transcribe(samples).replacingOccurrences(of: "-", with: " ")
            for word in entry.1 { XCTAssertTrue(text.contains(word), "Missing \(word): \(text)") }
        }
        // The old decoder returned only the louder sentences, starting at the second sentence.
        let paused = phrases[0].map { $0 * 0.11 } + phrases[1] + [Float](repeating: 0, count: 4 * PCMFrame.rate) + phrases[2]
        var seed: UInt32 = 14
        let noisy = paused.map { sample in
            seed = seed &* 1664525 &+ 1013904223
            return sample + (Float(seed) / Float(UInt32.max) - 0.5) * 0.07
        }
        let heard = try transcribe(noisy).lowercased()
        for phrase in ["work on", "firewall", "wrote a poem"] { XCTAssertTrue(heard.contains(phrase), heard) }

        // Pauses inside one decode and across chunk boundaries must retain both sides.
        for seconds in [2, 5, 10, 20, 35] {
            let paused = phrases[0] + [Float](repeating: 0, count: seconds * PCMFrame.rate) + phrases[2]
            let text = try transcribe(paused).lowercased()
            for phrase in ["work on", "project", "cloud", "camel", "boss", "wrote a poem"] {
                XCTAssertTrue(text.contains(phrase), "Missing \(phrase) across a \(seconds)s pause: \(text)")
            }
        }

        // One microphone request, with distinct speech in the first, middle and final windows.
        var dictation: [Float] = []
        for index in phrases.indices {
            dictation += repeatElement(0, count: index * 32 * PCMFrame.rate - dictation.count)
            dictation += phrases[index]
        }
        let longText = try transcribe(dictation).lowercased()
        XCTAssertTrue(longText.contains("project") && longText.contains("keyboard") && longText.contains("poem"), longText)
        XCTAssertGreaterThan(try XCTUnwrap(latestWords.last).start, 64)
        XCTAssertTrue(try transcribe([Float](repeating: 0, count: 16_000)).trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
    }
}
