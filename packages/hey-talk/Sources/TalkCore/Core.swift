import Foundation

public struct TalkError: LocalizedError {
    public let message: String
    public init(_ message: String) { self.message = message }
    public var errorDescription: String? { message }
}

public enum Phase: String, Codable { case idle, listening, recording, processing, failed }

/// One app-side decision: callers never race a separate status read against a toggle.
public enum DictationToggle: Equatable {
    case start(submit: Bool), stop(submit: Bool), busy
    public static func resolve(phase: Phase, currentSubmit: Bool, requestedSubmit: Bool?) -> Self {
        switch phase {
        case .idle, .failed, .listening: return .start(submit: requestedSubmit ?? false)
        case .recording: return .stop(submit: requestedSubmit ?? currentSubmit)
        case .processing: return .busy
        }
    }
}

public struct RecordingSession {
    public private(set) var phase: Phase = .idle
    public private(set) var generation: UInt64 = 0
    public private(set) var lastText: String = ""
    public init() {}
    public mutating func begin(listening: Bool = false) throws -> UInt64 {
        guard phase == .idle || phase == .failed else { throw TalkError("Already \(phase.rawValue)") }
        generation &+= 1
        phase = listening ? .listening : .recording
        return generation
    }
    @discardableResult public mutating func speechBegan(_ id: UInt64) -> Bool {
        guard id == generation, phase == .listening else { return false }
        phase = .recording
        return true
    }
    public mutating func processing(_ id: UInt64) throws {
        guard id == generation, phase == .recording else { throw TalkError("Recording ended") }
        phase = .processing
    }
    public mutating func retryProcessing(_ id: UInt64) -> UInt64? {
        guard generation == id, phase == .idle else { return nil }
        generation &+= 1; phase = .processing
        return generation
    }
    @discardableResult public mutating func finish(_ id: UInt64, text: String) -> Bool {
        guard id == generation, phase == .processing else { return false }
        if !text.isEmpty { lastText = text }
        phase = .idle
        return true
    }
    public mutating func cancel() { generation &+= 1; phase = .idle }
    public mutating func fail(_ id: UInt64) {
        guard id == generation else { return }
        phase = .failed
    }
}

// Geometry adapted from OpenWhispr (MIT; see THIRD_PARTY.md).
public enum Waveform {
    public static let count = 11
    public static let resting: [Double] = [6, 12, 5, 9, 7, 22, 18, 5, 20, 12, 17]
    public static func height(_ rms: Double) -> Double {
        guard rms.isFinite, rms > 0 else { return 4 }
        // Map −60…−18 dBFS onto the available height so quiet syllables remain visible.
        let decibels = 20 * log10(rms)
        return 4 + 18 * min(1, max(0, (decibels + 60) / 42))
    }
}

public enum DictationShortcut: Int, CaseIterable {
    case autoSubmit = 14, submit = 15
    public var keyCode: Int { rawValue }
    public var name: String { "Control+Command+Option+Shift+\(self == .autoSubmit ? "E" : "R")" }
    public static let hint = "Caps Lock + R"
    public static let help = "Hyper+E: toggle Auto Submit for this app or website · Hyper+R: start / stop dictation"
}

public enum HotkeyAction: Equatable { case none, toggle(DictationShortcut), insertLast, toggleSpeech, toggleSpeechMode, captureSelection, catchUp, cancel }
public struct HotkeyState {
    private var held: Int?
    public init() {}
    public mutating func keyDown(code: Int, hyper: Bool, repeated: Bool) -> HotkeyAction {
        if code == 53 { return repeated ? .none : .cancel }
        guard hyper, !repeated, held == nil else { return .none }
        if code == 9 { held = code; return .insertLast }
        if code == 1 { held = code; return .toggleSpeech }
        if code == 17 { held = code; return .toggleSpeechMode }
        if code == 8 { held = code; return .captureSelection }
        if code == 46 { held = code; return .catchUp }
        guard let shortcut = DictationShortcut(rawValue: code) else { return .none }
        held = code
        return .toggle(shortcut)
    }
    public mutating func keyUp(code: Int) -> HotkeyAction {
        if code == held { held = nil }
        return .none
    }
}

public enum PCMFrame {
    // A long single pass can silently omit speech. Cut near 30 seconds at low energy.
    public static func recognitionChunk(_ samples: ArraySlice<Float>) -> ArraySlice<Float> {
        let limit = samples.startIndex + 30 * PCMFrame.rate
        guard samples.endIndex > limit else { return samples }
        let cut = stride(from: limit - PCMFrame.rate, through: limit - 160, by: 160)
            .min { a, b in
                samples[a..<a+160].reduce(0) { $0 + abs($1) } < samples[b..<b+160].reduce(0) { $0 + abs($1) }
            }! + 80
        return samples[..<cut]
    }


    public static func samples(int16 data: Data) throws -> [Float] {
        guard !data.isEmpty, data.count % 2 == 0 else { throw TalkError("Invalid 16 kHz PCM recording") }
        return data.withUnsafeBytes { bytes in
            stride(from: 0, to: data.count, by: 2).map { Float(Int16(littleEndian: bytes.loadUnaligned(fromByteOffset: $0, as: Int16.self))) / 32768 }
        }
    }

    public static let rate = 16_000
    public static let maxSamples = rate * 300
    public static func encode(_ samples: [Float]) throws -> Data {
        guard !samples.isEmpty, samples.count <= maxSamples, samples.allSatisfy({ $0.isFinite }) else {
            throw TalkError("Audio must contain 1–\(maxSamples) finite samples (maximum 5 minutes)")
        }
        var length = UInt32(samples.count * 4).littleEndian
        var data = Data(bytes: &length, count: 4)
        samples.withUnsafeBytes { data.append(contentsOf: $0) }
        return data
    }
    public static func decode(_ data: Data) throws -> [Float] {
        guard data.count >= 4 else { throw TalkError("Truncated audio header") }
        let count = data.withUnsafeBytes { Int($0.loadUnaligned(as: UInt32.self).littleEndian) }
        guard count > 0, count % 4 == 0, count <= maxSamples * 4, data.count == count + 4 else {
            throw TalkError("Invalid audio frame size")
        }
        let values = data.dropFirst(4).withUnsafeBytes { bytes in
            stride(from: 0, to: count, by: 4).map { bytes.loadUnaligned(fromByteOffset: $0, as: Float.self) }
        }
        guard values.allSatisfy({ $0.isFinite }) else { throw TalkError("Non-finite audio sample") }
        return values
    }
}
