import AVFoundation
import NaturalLanguage
import Observation

@MainActor @Observable final class ReadAloudPlayer: NSObject, @preconcurrency AVSpeechSynthesizerDelegate {
    enum State { case loading, speaking, paused, finished, stopped, failed }
    private(set) var document: ReadAloudDocument?
    private(set) var state: State = .loading
    private(set) var error: String?
    private(set) var progress: Double = 0
    @ObservationIgnored private let synthesizer = AVSpeechSynthesizer()
    @ObservationIgnored private var utterance: AVSpeechUtterance?
    @ObservationIgnored private var completion: CheckedContinuation<Void, Error>?
    @ObservationIgnored private var observers: [NSObjectProtocol] = []
    @ObservationIgnored private var ownsAudioSession = false

    override init() {
        super.init()
        synthesizer.delegate = self
        let center = NotificationCenter.default
        observers.append(center.addObserver(forName: AVAudioSession.interruptionNotification, object: nil, queue: .main) { [weak self] notification in
            guard notification.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt == AVAudioSession.InterruptionType.began.rawValue else { return }
            Task { @MainActor in self?.pause() }
        })
        observers.append(center.addObserver(forName: AVAudioSession.routeChangeNotification, object: nil, queue: .main) { [weak self] notification in
            guard notification.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt == AVAudioSession.RouteChangeReason.oldDeviceUnavailable.rawValue else { return }
            Task { @MainActor in self?.pause() }
        })
        observers.append(center.addObserver(forName: AVAudioSession.mediaServicesWereResetNotification, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in self?.fail(NSError(domain: "ReadAloud", code: 1, userInfo: [NSLocalizedDescriptionKey: "Audio was interrupted. Tap Read again to restart."])) }
        })
    }
    deinit { observers.forEach(NotificationCenter.default.removeObserver) }

    func read(_ document: ReadAloudDocument) async throws {
        stop()
        try Task.checkCancellation()
        self.document = document; progress = 0; error = nil
        do {
            try activateAudio()
            let utterance = AVSpeechUtterance(string: document.text)
            let recognizer = NLLanguageRecognizer()
            recognizer.processString(String(document.text.prefix(4000)))
            if let language = recognizer.dominantLanguage?.rawValue { utterance.voice = AVSpeechSynthesisVoice(language: language) }
            utterance.rate = AVSpeechUtteranceDefaultSpeechRate
            let utteranceID = ObjectIdentifier(utterance)
            self.utterance = utterance
            state = .speaking
            try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { continuation in
                    completion = continuation
                    synthesizer.speak(utterance)
                }
            } onCancel: {
                Task { @MainActor in
                    if self.utterance.map(ObjectIdentifier.init) == utteranceID { self.stop() }
                }
            }
        } catch is CancellationError { throw CancellationError() }
        catch { fail(error); throw error }
    }
    private func activateAudio() throws {
        let session = AVAudioSession.sharedInstance()
        try session.setCategory(.playback, mode: .spokenAudio, options: [.duckOthers])
        try session.setActive(true)
        ownsAudioSession = true
    }
    private func releaseAudio() {
        guard ownsAudioSession else { return }
        ownsAudioSession = false
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
    }
    private func pause() {
        guard state == .speaking else { return }
        if synthesizer.isPaused || synthesizer.pauseSpeaking(at: .immediate) { state = .paused; releaseAudio() }
        else { stop() }
    }
    func togglePause() {
        if state == .speaking { pause() }
        else if state == .paused {
            do {
                try activateAudio()
                if synthesizer.continueSpeaking() { state = .speaking }
                else { fail(NSError(domain: "ReadAloud", code: 2, userInfo: [NSLocalizedDescriptionKey: "Speech could not resume. Tap Read again to restart."])) }
            } catch { fail(error) }
        }
    }
    func stop() {
        utterance = nil
        let pending = completion; completion = nil
        synthesizer.stopSpeaking(at: .immediate)
        releaseAudio()
        if state != .loading { state = .stopped }
        pending?.resume(throwing: CancellationError())
    }
    func fail(_ error: Error) {
        let pending = completion; completion = nil
        stop()
        self.error = error.localizedDescription
        state = .failed
        pending?.resume(throwing: error)
    }
    func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, willSpeakRangeOfSpeechString characterRange: NSRange, utterance: AVSpeechUtterance) {
        guard self.utterance === utterance else { return }
        progress = Double(characterRange.location) / Double(max(1, utterance.speechString.utf16.count))
    }
    func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didPause utterance: AVSpeechUtterance) {
        guard self.utterance === utterance else { return }
        state = .paused
        releaseAudio()
    }
    func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didFinish utterance: AVSpeechUtterance) {
        guard self.utterance === utterance else { return }
        self.utterance = nil; progress = 1; state = .finished
        releaseAudio()
        let pending = completion; completion = nil; pending?.resume()
    }
    func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didCancel utterance: AVSpeechUtterance) {
        guard self.utterance === utterance else { return }
        stop()
    }
}
