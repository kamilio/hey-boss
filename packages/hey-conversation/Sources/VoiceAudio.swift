@preconcurrency import AVFoundation
import Foundation

// The audio callback never waits for networking or touches observable UI state.
final class MicrophoneBuffer: @unchecked Sendable {
    private let lock = NSLock()
    private var data = Data()
    private var muted = false
    private var overflow = false
    private var sequence = 0
    private var pending: Data?
    func append(_ bytes: Data) {
        lock.lock(); defer { lock.unlock() }
        guard !muted, !overflow else { return }
        if data.count + (pending?.count ?? 0) + bytes.count > 3_840_000 { overflow = true }
        else { data.append(bytes) }
    }
    func take(maxBytes: Int = 16384) throws -> (Data, Int) {
        lock.lock(); defer { lock.unlock() }
        if overflow { throw ConversationError("Voice stopped while offline. Some speech couldn’t be sent. Start voice when connected.") }
        if let pending { return (pending, sequence) }
        let count = min(data.count, max(2, min(maxBytes, 32768)) / 2 * 2)
        guard count > 0 else { return (Data(), sequence) }
        // Copy just the packet, so capture can append without copying the entire backlog.
        let packet = data.withUnsafeBytes { Data(bytes: $0.baseAddress!, count: count) }
        data.removeFirst(count)
        // Data keeps consumed prefixes until its remaining bytes are copied.
        if data.startIndex > data.count { data = data.subdata(in: data.startIndex..<data.endIndex) }
        sequence += 1; pending = packet
        return (packet, sequence)
    }
    func acknowledge(_ value: Int) throws {
        lock.lock(); defer { lock.unlock() }
        guard value >= 0, value <= sequence else { throw ConversationError("Your Mac couldn’t confirm the audio. Start voice again.") }
        if value == sequence { pending = nil }
    }
    var queuedBytes: Int {
        lock.lock(); defer { lock.unlock() }
        return data.count
    }
    func mute(_ value: Bool) {
        lock.lock(); defer { lock.unlock() }
        muted = value; if value { data.removeAll(keepingCapacity: true); pending = nil; overflow = false }
    }
}

@globalActor
actor VoiceAudioActor {
    static let shared = VoiceAudioActor()
    private nonisolated let executor = Executor()
    nonisolated var unownedExecutor: UnownedSerialExecutor { executor.asUnownedSerialExecutor() }

    private final class Executor: SerialExecutor {
        private let queue = DispatchQueue(label: "conversation.audio", qos: .userInitiated)
        func enqueue(_ job: consuming ExecutorJob) {
            let job = UnownedJob(job)
            queue.async { job.runSynchronously(on: self.asUnownedSerialExecutor()) }
        }
    }
}

@VoiceAudioActor
final class VoiceAudio {
    private static weak var sessionOwner: VoiceAudio?
    private let engine = AVAudioEngine()
    private let player = AVAudioPlayerNode()
    nonisolated let microphone = MicrophoneBuffer()
    private let output = AVAudioFormat(standardFormatWithSampleRate: 24000, channels: 1)!
    private var epoch = 0
    private(set) var generation = -1
    private(set) var played = 0
    private(set) var received = 0
    private var tapped = false
    private var stopped = false
    var position: (generation: Int, played: Int, received: Int) { (generation, played, received) }

    func start() async throws {
        guard await AVAudioApplication.requestRecordPermission() else { throw ConversationError("Allow microphone access in Settings to start voice.") }
        try Task.checkCancellation()
        guard !stopped else { throw CancellationError() }
        if let previous = Self.sessionOwner, previous !== self { previous.stop() }
        try Task.checkCancellation()
        let session = AVAudioSession.sharedInstance()
        try session.setCategory(.playAndRecord, mode: .voiceChat, options: [.defaultToSpeaker, .allowBluetoothHFP])
        try session.setPreferredIOBufferDuration(0.02)
        try session.setActive(true)
        Self.sessionOwner = self
        do {
            try configureInput()
            engine.attach(player); engine.connect(player, to: engine.mainMixerNode, format: output)
            engine.prepare(); try engine.start(); player.play()
        } catch { stop(); throw error }
    }
    private func configureInput() throws {
        let input = engine.inputNode
        if tapped { input.removeTap(onBus: 0); tapped = false }
        if !input.isVoiceProcessingEnabled { try input.setVoiceProcessingEnabled(true) }
        var ducking = input.voiceProcessingOtherAudioDuckingConfiguration
        ducking.enableAdvancedDucking = false; ducking.duckingLevel = .min
        input.voiceProcessingOtherAudioDuckingConfiguration = ducking
        let source = input.outputFormat(forBus: 0)
        guard source.sampleRate > 0, source.channelCount > 0,
              let destination = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: 16000, channels: 1, interleaved: false),
              let converter = AVAudioConverter(from: source, to: destination) else { throw ConversationError("Microphone unavailable. Check your audio connection and start voice again.") }
        let capture = microphone
        input.installTap(onBus: 0, bufferSize: 1024, format: source) { buffer, _ in
            let capacity = AVAudioFrameCount(ceil(Double(buffer.frameLength) * 16000 / source.sampleRate) + 16)
            guard let pcm = AVAudioPCMBuffer(pcmFormat: destination, frameCapacity: capacity) else { return }
            var supplied = false, error: NSError?
            converter.convert(to: pcm, error: &error) { _, status in
                if supplied { status.pointee = .noDataNow; return nil }
                supplied = true; status.pointee = .haveData; return buffer
            }
            guard error == nil, pcm.frameLength > 0, let samples = pcm.int16ChannelData?[0] else { return }
            capture.append(Data(bytes: samples, count: Int(pcm.frameLength) * 2))
        }
        tapped = true
    }
    func recoverIfNeeded() throws -> Bool {
        try Task.checkCancellation()
        guard !stopped, Self.sessionOwner === self else { throw CancellationError() }
        guard !engine.isRunning else { return false }
        // Route reconfiguration can stop AVAudioEngine without ending the call.
        // Rebuild the capture converter for its current hardware format.
        epoch += 1; player.stop(); received = played
        try configureInput()
        engine.prepare(); try engine.start(); player.play()
        return true
    }
    func playback(_ response: [String: Any]) throws {
        try Task.checkCancellation()
        guard !stopped, Self.sessionOwner === self else { throw CancellationError() }
        let next = response["generation"] as? Int ?? generation
        let paused = response["paused"] as? Bool ?? false
        if generation != next || paused {
            epoch += 1; player.stop()
            received = generation == next ? played : 0; played = received; generation = next
            if !paused { player.play() }
        }
        player.volume = Float(response["volume"] as? Double ?? 1)
        guard !paused, let encoded = response["pcm"] as? String, let bytes = Data(base64Encoded: encoded), !bytes.isEmpty else { return }
        guard let offset = response["offset"] as? Int, offset == received, bytes.count % 2 == 0,
              let rate = response["rate"] as? Double, rate >= 8000, rate <= 96000 else { throw ConversationError("Playback lost its place. Start voice again.") }
        let frames = bytes.count / 2
        let format = AVAudioFormat(standardFormatWithSampleRate: rate, channels: 1)!
        let input = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(frames))!
        input.frameLength = AVAudioFrameCount(frames)
        bytes.withUnsafeBytes { raw in
            for index in 0..<frames {
                let sample = raw.loadUnaligned(fromByteOffset: index * 2, as: Int16.self)
                input.floatChannelData![0][index] = Float(Int16(littleEndian: sample)) / 32768
            }
        }
        let buffer: AVAudioPCMBuffer
        if rate == output.sampleRate { buffer = input }
        else {
            guard let converter = AVAudioConverter(from: format, to: output),
                  let converted = AVAudioPCMBuffer(pcmFormat: output, frameCapacity: AVAudioFrameCount(ceil(Double(frames) * output.sampleRate / rate) + 16)) else { throw ConversationError("Audio couldn’t play. Start voice again.") }
            var supplied = false, error: NSError?
            converter.convert(to: converted, error: &error) { _, status in
                if supplied { status.pointee = .endOfStream; return nil }
                supplied = true; status.pointee = .haveData; return input
            }
            if let error { throw error }; buffer = converted
        }
        let scheduledEpoch = epoch, end = offset + frames
        player.scheduleBuffer(buffer, completionCallbackType: .dataPlayedBack) { [weak self] _ in
            Task { @VoiceAudioActor in
                guard let self, !self.stopped, Self.sessionOwner === self,
                      self.epoch == scheduledEpoch, self.engine.isRunning else { return }
                self.played = max(self.played, end)
            }
        }
        received = end
        if !player.isPlaying { player.play() }
    }
    func stop() {
        microphone.mute(true)
        guard !stopped else { return }
        stopped = true; epoch += 1; player.stop()
        if tapped { engine.inputNode.removeTap(onBus: 0); tapped = false }
        engine.stop()
        if Self.sessionOwner === self {
            Self.sessionOwner = nil
            try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
        }
    }
}
