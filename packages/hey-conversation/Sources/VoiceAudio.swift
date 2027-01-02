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
    private var playback = [Int16]()
    private var headphones = false
    private var rms = 0.0
    private var capturedAt = ContinuousClock.now
    private var quietSamples = 0

    var captureStalled: Bool {
        lock.lock(); defer { lock.unlock() }
        return !muted && capturedAt.duration(to: .now) >= .seconds(1)
    }

    // Only count quiet PCM already accepted by the Mac. A network delay,
    // a mute or a stopped input tap must never count as silence.
    var acknowledgedQuiet: Bool {
        lock.lock(); defer { lock.unlock() }
        return !muted && pending == nil && !overflow &&
            quietSamples - data.count / 4 >= 60_000 && capturedAt.duration(to: .now) < .milliseconds(250)
    }
    var level: Double {
        lock.lock(); defer { lock.unlock() }
        return capturedAt.duration(to: .now) < .milliseconds(250) ? rms : 0
    }
    func append(_ bytes: Data) {
        lock.lock(); defer { lock.unlock() }
        appendLocked(bytes)
    }
    private func appendLocked(_ bytes: Data) {
        guard !muted, !overflow else { return }
        // Retain the whole callback that crosses the limit, then pause capture
        // until the Mac acknowledges every saved frame.
        data.append(bytes)
        if data.count + (pending?.count ?? 0) > 7_680_000 {
            overflow = true; rms = 0; quietSamples = 0
        }
    }
    func setHeadphones(_ value: Bool) {
        lock.lock(); defer { lock.unlock() }
        capturedAt = .now; quietSamples = 0
        headphones = value; playback.removeAll(keepingCapacity: true)
    }
    func bufferPlayback(_ samples: UnsafeBufferPointer<Int16>) {
        lock.lock(); defer { lock.unlock() }
        guard !muted, !headphones, !overflow else { return }
        playback.append(contentsOf: samples)
        // Match the Mac's bounded, 200 ms render reference; never use queued TTS.
        if playback.count > 3200 { playback.removeFirst(playback.count - 3200) }
    }
    func capture(_ samples: UnsafeBufferPointer<Int16>) {
        lock.lock(); defer { lock.unlock() }
        guard !muted else { return }
        // A capacity pause is healthy capture. Missing callbacks must still
        // trigger recovery while saved audio drains.
        capturedAt = .now
        guard !overflow else { return }
        var stereo = [Int16](repeating: 0, count: samples.count * 2)
        var sum = 0.0
        for i in samples.indices {
            stereo[2 * i] = samples[i].littleEndian
            // Meter the microphone, before adding the playback reference.
            let sample = Double(samples[i]) / 32768
            sum += sample * sample
        }
        let used = min(samples.count, playback.count)
        for i in 0..<used { stereo[2 * i + 1] = playback[i].littleEndian }
        playback.removeFirst(used)
        stereo.withUnsafeBytes { appendLocked(Data($0)) }
        rms = !overflow && !samples.isEmpty ? sqrt(sum / Double(samples.count)) : 0
        // 3.75 s below -50 dBFS leaves the model its full 3.5 s thinking pause.
        quietSamples = !overflow && rms < 0.00316 ? quietSamples + samples.count : 0
    }
    func take(maxBytes: Int = 16384) throws -> (Data, Int) {
        lock.lock(); defer { lock.unlock() }
        if let pending { return (pending, sequence) }
        let count = min(data.count, max(4, min(maxBytes, 131072)) / 4 * 4)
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
        if value == sequence {
            pending = nil
            if overflow && data.isEmpty {
                overflow = false; quietSamples = 0; playback.removeAll(keepingCapacity: true)
            }
        }
    }
    var queuedBytes: Int {
        lock.lock(); defer { lock.unlock() }
        return data.count
    }
    var captureLimitReached: Bool {
        lock.lock(); defer { lock.unlock() }
        return overflow
    }
    func mute(_ value: Bool) {
        lock.lock(); defer { lock.unlock() }
        if muted != value { quietSamples = 0; capturedAt = .now }
        muted = value; if value { data.removeAll(keepingCapacity: true); pending = nil; overflow = false; rms = 0; playback.removeAll(keepingCapacity: true) }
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
    private let playbackChanged: (@MainActor @Sendable (Bool) -> Void)?
    var position: (generation: Int, played: Int, received: Int) { (generation, played, received) }

    init(playbackChanged: (@MainActor @Sendable (Bool) -> Void)? = nil) {
        self.playbackChanged = playbackChanged
    }
    private func reportPlayback(_ playing: Bool) {
        guard let playbackChanged else { return }
        Task { @MainActor in playbackChanged(playing) }
    }
    private var replyRoute: [String]?

    nonisolated static func automaticallySpeaks(port: AVAudioSession.Port, name: String) -> Bool {
        if port == .headphones { return true }
        // A2DP/HFP also describe speakers and cars. Never infer headphones from
        // voice processing or spatial audio support; both can be external speakers.
        return [.bluetoothA2DP, .bluetoothHFP, .bluetoothLE].contains(port)
            && name.range(of: #"\bAirPods\b"#, options: [.regularExpression, .caseInsensitive]) != nil
    }
    nonisolated static var outputRoute: [String] {
        AVAudioSession.sharedInstance().currentRoute.outputs.map(\.uid).sorted()
    }
    func start(playbackOnly: Bool = false) async throws {
        if !playbackOnly && AVAudioApplication.shared.recordPermission != .granted {
            guard await AVAudioApplication.requestRecordPermission() else { throw ConversationError("Allow microphone access in Settings to start voice.") }
        }
        try Task.checkCancellation()
        guard !stopped else { throw CancellationError() }
        if let previous = Self.sessionOwner, previous !== self { previous.stop() }
        try Task.checkCancellation()
        let session = AVAudioSession.sharedInstance()
        replyRoute = playbackOnly ? Self.outputRoute : nil
        if playbackOnly {
            microphone.mute(true)
            try session.setCategory(.playback, mode: .spokenAudio)
            // Have iOS interrupt at disconnect, before app notification delivery.
            try session.setPrefersInterruptionOnRouteDisconnect(true)
        } else {
            try session.setCategory(.playAndRecord, mode: .voiceChat, options: [.defaultToSpeaker, .allowBluetoothHFP])
        }
        try session.setPreferredIOBufferDuration(0.02)
        try session.setActive(true)
        Self.sessionOwner = self
        do {
            try checkReplyRoute()
            engine.attach(player); engine.connect(player, to: engine.mainMixerNode, format: output)
            if !playbackOnly { try configureInput() }
            engine.prepare(); try engine.start(); player.play()
        } catch { stop(); throw error }
    }
    private func checkReplyRoute() throws {
        guard let replyRoute else { return }
        guard !replyRoute.isEmpty, replyRoute == Self.outputRoute else {
            stop()
            throw ConversationError("Audio output changed. Send a new message to hear its reply.")
        }
    }
    private func configureInput() throws {
        let input = engine.inputNode
        if tapped { input.removeTap(onBus: 0); engine.mainMixerNode.removeTap(onBus: 0); tapped = false }
        let headphones = AVAudioSession.sharedInstance().currentRoute.outputs.allSatisfy {
            [.headphones, .bluetoothHFP, .bluetoothA2DP, .bluetoothLE].contains($0.portType)
        }
        microphone.setHeadphones(headphones)
        if !input.isVoiceProcessingEnabled { try input.setVoiceProcessingEnabled(true) }
        var ducking = input.voiceProcessingOtherAudioDuckingConfiguration
        ducking.enableAdvancedDucking = false; ducking.duckingLevel = .min
        input.voiceProcessingOtherAudioDuckingConfiguration = ducking
        let source = input.outputFormat(forBus: 0)
        guard source.sampleRate > 0, source.channelCount > 0,
              let destination = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: 16000, channels: 1, interleaved: false),
              let converter = AVAudioConverter(from: source, to: destination) else { throw ConversationError("Microphone unavailable. Check your audio connection and start voice again.") }
        // VoiceProcessingIO's first channel is the processed mic. Keep both
        // client buses in its hardware format, as on the Mac.
        converter.channelMap = [0]
        engine.connect(engine.mainMixerNode, to: engine.outputNode, format: source)
        guard let renderConverter = AVAudioConverter(from: source, to: destination) else { throw ConversationError("Cannot read playback audio.") }
        renderConverter.channelMap = [0]
        let capture = microphone
        @Sendable func mono(_ buffer: AVAudioPCMBuffer, _ converter: AVAudioConverter) -> AVAudioPCMBuffer? {
            let capacity = AVAudioFrameCount(ceil(Double(buffer.frameLength) * 16000 / source.sampleRate) + 16)
            guard let pcm = AVAudioPCMBuffer(pcmFormat: destination, frameCapacity: capacity) else { return nil }
            var supplied = false, error: NSError?
            converter.convert(to: pcm, error: &error) { _, status in
                if supplied { status.pointee = .noDataNow; return nil }
                supplied = true; status.pointee = .haveData; return buffer
            }
            return error == nil && pcm.frameLength > 0 ? pcm : nil
        }
        engine.mainMixerNode.installTap(onBus: 0, bufferSize: 1024, format: source) { buffer, _ in
            guard let pcm = mono(buffer, renderConverter), let samples = pcm.int16ChannelData?[0] else { return }
            capture.bufferPlayback(UnsafeBufferPointer(start: samples, count: Int(pcm.frameLength)))
        }
        input.installTap(onBus: 0, bufferSize: 1024, format: source) { buffer, _ in
            guard let pcm = mono(buffer, converter), let samples = pcm.int16ChannelData?[0] else { return }
            capture.capture(UnsafeBufferPointer(start: samples, count: Int(pcm.frameLength)))
        }
        tapped = true
    }
    func recoverIfNeeded() throws -> Bool {
        try Task.checkCancellation()
        guard !stopped, Self.sessionOwner === self else { throw CancellationError() }
        try checkReplyRoute()
        guard !engine.isRunning || microphone.captureStalled else { return false }
        if replyRoute != nil {
            stop()
            throw ConversationError("Spoken reply stopped. Send a new message to hear its reply.")
        }
        engine.stop()
        // Route reconfiguration can stop AVAudioEngine without ending the call.
        // Rebuild the capture converter for its current hardware format.
        epoch += 1; player.stop(); received = played
        reportPlayback(false)
        try configureInput()
        engine.prepare(); try engine.start(); player.play()
        return true
    }
    func playback(_ response: [String: Any]) throws {
        try Task.checkCancellation()
        guard !stopped, Self.sessionOwner === self else { throw CancellationError() }
        try checkReplyRoute()
        let next = response["generation"] as? Int ?? generation
        let paused = response["paused"] as? Bool ?? false
        if generation != next || paused {
            epoch += 1; player.stop()
            reportPlayback(false)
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
        // A sub-sample tail still needs a queued, epoch-guarded completion.
        if buffer.frameLength == 0 {
            buffer.frameLength = 1
            buffer.floatChannelData![0][0] = input.floatChannelData![0][frames - 1]
        }
        let scheduledEpoch = epoch, end = offset + frames
        let convertedFrames = Int(buffer.frameLength)
        // Refill the reserve as it is heard, even when one response contains it all.
        let chunkFrames = Int(output.sampleRate / 10)
        for start in stride(from: 0, to: convertedFrames, by: chunkFrames) {
            let count = min(chunkFrames, convertedFrames - start)
            let chunk = AVAudioPCMBuffer(pcmFormat: output, frameCapacity: AVAudioFrameCount(count))!
            chunk.frameLength = AVAudioFrameCount(count)
            chunk.floatChannelData![0].update(from: buffer.floatChannelData![0].advanced(by: start), count: count)
            // Round intermediate source positions down; the final tail ends exactly.
            let chunkEnd = start + count
            let heardEnd = chunkEnd == convertedFrames ? end
                : offset + min(frames, Int(Double(chunkEnd) * rate / output.sampleRate))
            player.scheduleBuffer(chunk, completionCallbackType: .dataPlayedBack) { [weak self] _ in
                Task { @VoiceAudioActor in
                    guard let self, !self.stopped, Self.sessionOwner === self,
                          self.epoch == scheduledEpoch, self.engine.isRunning else { return }
                    self.played = max(self.played, heardEnd)
                    if self.played == self.received { self.reportPlayback(false) }
                }
            }
        }
        received = end
        if !player.isPlaying { player.play() }
        reportPlayback(true)
    }
    func stop() {
        if replyRoute != nil { replyRoute = [] }
        microphone.mute(true)
        guard !stopped else { return }
        stopped = true; epoch += 1; player.stop()
        reportPlayback(false)
        if tapped { engine.inputNode.removeTap(onBus: 0); engine.mainMixerNode.removeTap(onBus: 0); tapped = false }
        engine.stop()
        if Self.sessionOwner === self {
            Self.sessionOwner = nil
            try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
        }
    }
}
