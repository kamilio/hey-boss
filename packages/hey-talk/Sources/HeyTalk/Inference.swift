import Foundation
import COrukeet
import TalkCore
import Darwin
import MachO

// Engine selection and model installation belong only to this worker.
// Every caller, including conversations, starts --worker without model settings.
enum RecognitionModel {
    static let name = "orukeet-v0.1.0-q8"
    static let runtime = "orukeet-metal-v0.1.1"
    static var model: URL { ControlSocket.directory.appendingPathComponent("models/orukeet-v0.1.0/" + name + ".gguf") }
    static var library: URL { Transcription.contents.appendingPathComponent("Frameworks/libnemo_speech_asr_c.1.dylib") }
    static var available: Bool { FileManager.default.isReadableFile(atPath: model.path) && FileManager.default.isReadableFile(atPath: library.path) }
}

func runInferenceWorker(model: String, library: String) throws {
    guard FileManager.default.isReadableFile(atPath: model) else {
        throw TalkError("Orukeet Metal model is missing. Run the hey-talk installer.")
    }
    try Wire.prepare(STDIN_FILENO)
    try Wire.prepare(STDOUT_FILENO)
    // Exit if the recording service crashes while inference is in flight.
    let parent = getppid()
    let parentWatch = DispatchSource.makeProcessSource(identifier: parent, eventMask: .exit, queue: .global())
    parentWatch.setEventHandler { _exit(0) }
    parentWatch.resume()
    guard let recognizer = hm_create(library, model) else { throw TalkError(String(cString: hm_error())) }
    defer { hm_destroy(recognizer); parentWatch.cancel() }
    try Wire.write(Wire.json(["ready": true, "model":RecognitionModel.name, "runtime":RecognitionModel.runtime]), to: STDOUT_FILENO)
    while true {
        let header = try Wire.readExactly(4, from: STDIN_FILENO, timeout: 86_400)
        let length = header.withUnsafeBytes { Int($0.loadUnaligned(as: UInt32.self).littleEndian) }
        guard length > 0, length <= PCMFrame.maxSamples * 4, length % 4 == 0 else { throw TalkError("Invalid audio length") }
        let payload = try Wire.readExactly(length, from: STDIN_FILENO)
        let samples = try PCMFrame.decode(header + payload)
        var remaining = samples[...], parts: [String] = [], words: [[String:Any]] = []
        var textOffset = 0
        while !remaining.isEmpty {
            let chunk = PCMFrame.recognitionChunk(remaining)
            func recognize(_ audio: ArraySlice<Float>) throws -> (String, [[String:Any]]) {
                guard let result = audio.withUnsafeBufferPointer({ hm_transcribe(recognizer, $0.baseAddress, Int32($0.count)) }) else {
                    throw TalkError(String(cString: hm_error()))
                }
                defer { hm_free_result(recognizer, result) }
                let text = String(cString: hm_text(recognizer, result)).trimmingCharacters(in: .whitespacesAndNewlines)
                let source = text as NSString
                var position = 0, aligned: [[String:Any]] = []
                for index in 0..<hm_word_count(recognizer, result) {
                    let word = String(cString: hm_word_text(recognizer, result, index)).trimmingCharacters(in: .whitespacesAndNewlines)
                    guard !word.isEmpty else { continue }
                    let range = source.range(of: word, options: .caseInsensitive, range: NSRange(location: position, length: source.length - position))
                    guard range.location != NSNotFound else { continue }
                    position = NSMaxRange(range)
                    aligned.append(["text":source.substring(with: range), "offset":position,
                        "start":Double(hm_word_start(recognizer, result, index)) / 1000,
                        "end":Double(hm_word_end(recognizer, result, index)) / 1000])
                }
                return (text, aligned)
            }
            var (text, aligned) = try recognize(chunk)
            var padding = 0.0
            if text.isEmpty, samples.count <= 5 * PCMFrame.rate, chunk.contains(where: { $0 != 0 }) {
                let silence = [Float](repeating: 0, count: PCMFrame.rate / 2)
                (text, aligned) = try recognize((silence + chunk + silence)[...])
                padding = 0.5
            }
            if !text.isEmpty {
                if !parts.isEmpty { textOffset += 1 }
                let audioOffset = Double(chunk.startIndex) / Double(PCMFrame.rate)
                let duration = Double(chunk.count) / Double(PCMFrame.rate)
                for var word in aligned {
                    word["offset"] = textOffset + (word["offset"] as! Int)
                    for key in ["start", "end"] { word[key] = audioOffset + min(duration, max(0, (word[key] as! Double) - padding)) }
                    words.append(word)
                }
                parts.append(text); textOffset += text.utf16.count
            }
            remaining = remaining[chunk.endIndex...]
        }
        try Wire.write(Wire.json(["text": parts.joined(separator: " "), "words":words, "model":RecognitionModel.name, "runtime":RecognitionModel.runtime]), to: STDOUT_FILENO)
    }
}
