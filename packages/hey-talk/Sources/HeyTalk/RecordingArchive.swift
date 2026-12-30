import AVFoundation
import TalkCore

enum RecordingArchive {
    static let retainedCount = 100

    // CAF remains readable before the writer closes, including after a crash.
    final class Pending {
        let url: URL
        private let file: AVAudioFile
        init(in directory: URL) throws {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            var info = stat()
            guard lstat(directory.path, &info) == 0, info.st_uid == getuid(), info.st_mode & S_IFMT == S_IFDIR,
                  chmod(directory.path, 0o700) == 0 else { throw TalkError("Unsafe recovery directory") }
            url = directory.appendingPathComponent("recording-\(UUID().uuidString).caf")
            guard FileManager.default.createFile(atPath: url.path, contents: nil, attributes: [.posixPermissions: 0o600]) else {
                throw TalkError("Cannot create recovery recording")
            }
            let format = AVAudioFormat(standardFormatWithSampleRate: Double(PCMFrame.rate), channels: 1)!
            file = try AVAudioFile(forWriting: url, settings: format.settings)
            var excluded = url, values = URLResourceValues()
            values.isExcludedFromBackup = true
            try excluded.setResourceValues(values)
        }
        func append(_ samples: [Float]) throws {
            let buffer = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: AVAudioFrameCount(samples.count))!
            buffer.frameLength = buffer.frameCapacity
            samples.withUnsafeBufferPointer { buffer.floatChannelData![0].update(from: $0.baseAddress!, count: $0.count) }
            try file.write(from: buffer)
        }
    }

    static func recordings(in directory: URL) throws -> [URL] {
        guard FileManager.default.fileExists(atPath: directory.path) else { return [] }
        return try FileManager.default.contentsOfDirectory(atPath: directory.path).compactMap { name -> (Int, URL)? in
            guard name.hasPrefix("recording-"), name.hasSuffix(".wav"),
                  let number = Int(name.dropFirst(10).dropLast(4)), number >= 1,
                  name == "recording-\(number).wav" else { return nil }
            return (number, directory.appendingPathComponent(name))
        }.sorted { $0.0 < $1.0 }.map(\.1)
    }

    @discardableResult
    static func save(_ samples: [Float], in directory: URL) throws -> URL? {
        guard !samples.isEmpty else { return nil }
        let files = FileManager.default
        try files.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        var info = stat()
        guard lstat(directory.path, &info) == 0, info.st_uid == getuid(), info.st_mode & S_IFMT == S_IFDIR,
              chmod(directory.path, 0o700) == 0 else { throw TalkError("Unsafe recordings directory") }
        var folder = directory
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try folder.setResourceValues(values)

        let previous = try recordings(in: directory)
        let last = previous.last.flatMap { Int($0.deletingPathExtension().lastPathComponent.dropFirst(10)) } ?? 0
        guard last < Int.max else { throw TalkError("Recording number limit reached") }
        let format = AVAudioFormat(standardFormatWithSampleRate: Double(PCMFrame.rate), channels: 1)!
        let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(samples.count))!
        buffer.frameLength = buffer.frameCapacity
        samples.withUnsafeBufferPointer { buffer.floatChannelData![0].update(from: $0.baseAddress!, count: $0.count) }

        let next = directory.appendingPathComponent("recording-\(last + 1).wav")
        do {
            let file = try AVAudioFile(forWriting: next, settings: format.settings)
            try files.setAttributes([.posixPermissions: 0o600], ofItemAtPath: next.path)
            try file.write(from: buffer)
        } catch {
            unlink(next.path)
            throw error
        }
        // Never remove the previous recording before its replacement is safely written.
        for old in previous.dropLast(retainedCount - 1) {
            guard unlink(old.path) == 0 else { throw TalkError("Cannot remove old recording") }
            let transcript = old.deletingPathExtension().appendingPathExtension("json")
            if files.fileExists(atPath: transcript.path) { try files.removeItem(at: transcript) }
        }
        return next
    }

    static func saveTranscript(_ entry: Dictation, for recording: URL) throws {
        let transcript = recording.deletingPathExtension().appendingPathExtension("json")
        var metadata = entry.json
        metadata["recognition_model"] = RecognitionModel.name
        metadata["recognition_runtime"] = RecognitionModel.runtime
        try JSONSerialization.data(withJSONObject: metadata, options: [.prettyPrinted, .sortedKeys]).write(to: transcript, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: transcript.path)
    }

    static func export(from directory: URL, to destination: URL) throws -> Int {
        let files = FileManager.default
        let recordings = try recordings(in: directory.appendingPathComponent("recordings"))
        guard !recordings.isEmpty else { throw TalkError("No saved microphone recordings") }
        guard !files.fileExists(atPath: destination.path) else { throw TalkError("Choose a new directory; saved evaluations are never overwritten") }
        let parent = destination.deletingLastPathComponent()
        try files.createDirectory(at: parent, withIntermediateDirectories: true)
        let staging = parent.appendingPathComponent(".hey-talk-eval-\(UUID().uuidString)")
        try files.createDirectory(at: staging, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? files.removeItem(at: staging) }
        for recording in recordings {
            try files.copyItem(at: recording, to: staging.appendingPathComponent(recording.lastPathComponent))
            let transcript = recording.deletingPathExtension().appendingPathExtension("json")
            if files.fileExists(atPath: transcript.path) {
                try files.copyItem(at: transcript, to: staging.appendingPathComponent(transcript.lastPathComponent))
            }
        }
        let vocabulary = directory.appendingPathComponent("vocabulary.md")
        if files.fileExists(atPath: vocabulary.path) { try files.copyItem(at: vocabulary, to: staging.appendingPathComponent("vocabulary.md")) }
        try files.moveItem(at: staging, to: destination)
        return recordings.count
    }
}
