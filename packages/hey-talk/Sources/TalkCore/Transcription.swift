import Foundation
import Darwin
import MachO

// A persistent native worker owns speech recognition. Pipes are private; no HTTP listener,
// WebSocket server, JavaScript runtime, or model state in the desktop process.
public struct Transcript: Decodable {
    public struct Word: Decodable {
        public let text: String
        public let start: TimeInterval
        public let end: TimeInterval
        public let offset: Int
    }
    public let text: String
    public let words: [Word]
    public let model: String
    public let runtime: String
}

public final class Transcription {
    public static let contents: URL = {
        var size: UInt32 = 0
        _NSGetExecutablePath(nil, &size)
        var path = [CChar](repeating: 0, count: Int(size))
        _NSGetExecutablePath(&path, &size)
        return URL(fileURLWithPath: String(cString: path)).resolvingSymlinksInPath()
            .deletingLastPathComponent().deletingLastPathComponent()
    }()
    public static var app: URL? {
        [contents.deletingLastPathComponent(),
         FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Applications/Hey Talk.app"),
         URL(fileURLWithPath: "/Applications/Hey Talk.app")].first {
            FileManager.default.isExecutableFile(atPath: $0.appendingPathComponent("Contents/Helpers/hey-talk-inference").path)
        }
    }
    public static var available: Bool { app != nil }
    public init() {}
    private let queue = DispatchQueue(label: "hey-talk.inference", qos: .userInitiated)
    private let lock = NSLock()
    private var process: Process?
    private var input: Pipe?
    private var output: Pipe?
    private var epoch: UInt64 = 0
    public var pid: Int32? { lock.lock(); defer { lock.unlock() }; return process?.isRunning == true ? process?.processIdentifier : nil }

    public func warm(completion: @escaping (Result<Void, Error>) -> Void = { _ in }) {
        lock.lock(); let ticket = epoch; lock.unlock()
        queue.async {
            do { try self.ensureWorker(ticket: ticket); completion(.success(())) }
            catch { self.cancel(ifEpoch: ticket); completion(.failure(error)) }
        }
    }
    public func transcribe(_ samples: [Float], completion: @escaping (Result<(Transcript, Double), Error>) -> Void) {
        lock.lock(); let ticket = epoch; lock.unlock()
        queue.async {
            for attempt in 0...1 {
                do {
                    try self.ensureWorker(ticket: ticket)
                    self.lock.lock()
                    let input = self.input; let output = self.output; let valid = ticket == self.epoch
                    self.lock.unlock()
                    guard valid, let input, let output else { throw TalkError("Transcription cancelled") }
                    let start = ProcessInfo.processInfo.systemUptime
                    guard !samples.isEmpty else { throw TalkError("Audio is empty") }
                    var text = "", words: [Transcript.Word] = [], model = "", runtime = ""
                    // Bound pipe frames independently of the worker's decoding windows.
                    for offset in stride(from: 0, to: samples.count, by: PCMFrame.maxSamples) {
                        self.lock.lock(); let current = ticket == self.epoch; self.lock.unlock()
                        guard current else { throw TalkError("Transcription cancelled") }
                        let frame = Array(samples[offset..<min(samples.count, offset + PCMFrame.maxSamples)])
                        try Wire.write(PCMFrame.encode(frame), to: input.fileHandleForWriting.fileDescriptor, timeout: 60)
                        let line = try Wire.line(from: output.fileHandleForReading.fileDescriptor, timeout: 120)
                        let part = try JSONDecoder().decode(Transcript.self, from: line)
                        model = part.model; runtime = part.runtime
                        if !part.text.isEmpty {
                            if !text.isEmpty { text += " " }
                            let time = Double(offset) / Double(PCMFrame.rate), position = text.utf16.count
                            words += part.words.map { Transcript.Word(text: $0.text, start: time + $0.start, end: time + $0.end, offset: position + $0.offset) }
                            text += part.text
                        }
                    }
                    self.lock.lock(); let current = ticket == self.epoch; self.lock.unlock()
                    guard current else { throw TalkError("Transcription cancelled") }
                    completion(.success((Transcript(text: text, words: words, model: model, runtime: runtime), ProcessInfo.processInfo.systemUptime - start)))
                    return
                } catch {
                    self.lock.lock(); let cancelled = ticket != self.epoch; self.lock.unlock()
                    // A worker can exit after isRunning is checked. Retrying this
                    // pure local decode once is safe; cancellation never retries.
                    if attempt == 0, !cancelled, error.localizedDescription.hasPrefix("Connection") {
                        self.discardWorker(ifEpoch: ticket)
                        continue
                    }
                    self.cancel(ifEpoch: ticket)
                    completion(.failure(error))
                    return
                }
            }
        }
    }
    private func ensureWorker(ticket: UInt64) throws {
        lock.lock()
        defer { lock.unlock() }
        guard ticket == epoch else { throw TalkError("Transcription cancelled") }
        if process?.isRunning == true { return }
        guard Self.available, let app = Self.app else { throw TalkError("Local speech recognition is missing. Run the Hey Talk installer.") }
        let child = Process(), stdin = Pipe(), stdout = Pipe()
        child.executableURL = app.appendingPathComponent("Contents/Helpers/hey-talk-inference")
        child.arguments = ["--worker"]
        child.standardInput = stdin; child.standardOutput = stdout
        child.standardError = FileHandle.standardError
        child.environment = ProcessInfo.processInfo.environment.filter { !$0.key.hasPrefix("DYLD_") }
        try Wire.prepare(stdin.fileHandleForWriting.fileDescriptor)
        try Wire.prepare(stdout.fileHandleForReading.fileDescriptor)
        try child.run()
        process = child; input = stdin; output = stdout
        // Do not hold the lock while the worker loads: cancel can terminate it.
        lock.unlock()
        let ready: Data
        do { ready = try Wire.line(from: stdout.fileHandleForReading.fileDescriptor, timeout: 60) }
        catch { lock.lock(); throw error }
        lock.lock()
        guard ticket == epoch else { throw TalkError("Transcription cancelled") }
        let message = try JSONSerialization.jsonObject(with: ready) as? [String: Any]
        guard message?["ready"] as? Bool == true else { throw TalkError(message?["error"] as? String ?? "Speech recognition failed to initialize") }
    }
    public func cancel(ifEpoch expected: UInt64? = nil) {
        discardWorker(ifEpoch: expected, invalidate: true)
    }
    private func discardWorker(ifEpoch expected: UInt64? = nil, invalidate: Bool = false) {
        lock.lock()
        if let expected, expected != epoch { lock.unlock(); return }
        if invalidate { epoch &+= 1 }
        let old = process
        process = nil; input = nil; output = nil
        lock.unlock()
        guard let old, old.isRunning else { return }
        old.terminate()
        DispatchQueue.global().asyncAfter(deadline: .now() + 1) {
            if old.isRunning { kill(old.processIdentifier, SIGKILL) }
        }
    }
    deinit { cancel() }
}

