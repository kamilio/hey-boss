import AVFoundation
import CameraCore
import CoreImage

struct CameraState {
    var mode = "off"
    var consuming = false
    var frozen = false {
        didSet { if frozen != oldValue { frozenSince = frozen ? Date() : nil } }
    }
    private(set) var frozenSince: Date?
    var recording = false
    var saving = false
    var preparing = false
    var looping = true
    var blur: BlurLevel = .off
    var connected = false
    var cameraName = ""
    var sourceName = "Choose a source"
    var sourceURL: URL?
    var recordedSource = false
    var elapsed = 0.0
    var position = 0.0
    var duration = 0.0
    var lastRecording: URL?
    var error: String?
}

/// Capture, decoding, encoding, and CMIO run on this single queue, never the UI thread.
final class CameraEngine: NSObject, AVCaptureVideoDataOutputSampleBufferDelegate, @unchecked Sendable {
    let queue = DispatchQueue(label: "local.hey-camera.video", qos: .userInitiated, autoreleaseFrequency: .workItem)
    var onCaptureStalled: (() -> Void)?
    var onState: ((CameraState) -> Void)?
    var onFrame: ((CVPixelBuffer, CVPixelBuffer?) -> Void)?
    private let renderer: VideoRenderer
    private let black: CVPixelBuffer
    private let camera: VirtualCamera?
    private let blur = BackgroundBlur()
    private let session = AVCaptureSession()
    private var timer: DispatchSourceTimer?
    var state = CameraState() // Access only on the video queue.
    private var liveFrame: CVPixelBuffer?
    private var liveTime = -Double.infinity
    private var lastCaptureAttempt = -Double.infinity
    private var rendered: CVPixelBuffer?
    private var movie: Movie?
    private var timeline = Timeline()
    private var resumeTransition: ResumeTransition
    private var recorder: Recorder?
    private var recordingStart = 0.0
    private var lastPreview = -Double.infinity
    private var previewPending = false
    private var lastState = -Double.infinity
    private var lastConnection = -Double.infinity
    private var operation = 0
    private var automaticStartAfter = mach_continuous_time()
    private var startingAutomatically = false
    private var loadingTask: Task<Void, Never>?
    private var observers: [NSObjectProtocol] = []

    init(camera: VirtualCamera? = VirtualCamera()) {
        self.camera = camera
        do {
            renderer = try VideoRenderer()
            black = try renderer.render(CIImage(color: .black).cropped(to: renderer.bounds))
            resumeTransition = try ResumeTransition(renderer: renderer)
        }
        catch { fatalError("Could not initialize the video renderer: \(error)") }
        super.init()
        if let url = UserDefaults.standard.url(forKey: "lastRecording"), FileManager.default.fileExists(atPath: url.path) {
            state.lastRecording = url
        }
        observers.append(NotificationCenter.default.addObserver(forName: AVCaptureSession.runtimeErrorNotification, object: session, queue: nil) { [weak self] note in
            if let error = note.userInfo?[AVCaptureSessionErrorKey] as? AVError,
               error.code == .deviceWasDisconnected {
                // Device discovery replaces the disconnected input on the same session.
                return
            }
            let message = (note.userInfo?[AVCaptureSessionErrorKey] as? Error)?.localizedDescription ?? "The camera stopped unexpectedly."
            self?.queue.async { [weak self] in guard let self else { return }; self.operation += 1; self.cancelLoad(); self.fail(message); self.stopSource() }
        })
        queue.async { if self.camera != nil { self.startTimer() }; self.publish() }
    }
    deinit { for observer in observers { NotificationCenter.default.removeObserver(observer) } }
    func publish() { let value = state; DispatchQueue.main.async { [weak self] in self?.onState?(value) } }
    func fail(_ message: String) { state.error = message; publish() }
    func clearError() { queue.async { self.state.error = nil; self.publish() } }

    func live(deviceID: String, triggeredAt: UInt64? = nil) {
        let requestedAt = mach_continuous_time()
        queue.async {
            if let triggeredAt {
                guard triggeredAt > self.automaticStartAfter, self.state.mode == "off",
                      !self.state.preparing, !deviceID.isEmpty else { return }
            }
            self.automaticStartAfter = requestedAt
            self.startingAutomatically = triggeredAt != nil
            self.operation += 1
            self.cancelLoad()
            let operation = self.operation
            AVCaptureDevice.requestAccess(for: .video) { allowed in
                self.queue.async {
                    guard operation == self.operation else { return }
                    self.startingAutomatically = false
                    guard allowed else { self.fail("Allow Hey Camera in System Settings → Privacy & Security → Camera, then try Live again."); return }
                    do {
                        guard let device = AVCaptureDevice(uniqueID: deviceID) else { throw CameraError("This camera is no longer connected.") }
                        let input = try AVCaptureDeviceInput(device: device)
                        self.session.stopRunning()
                        self.session.beginConfiguration()
                        for old in self.session.inputs { self.session.removeInput(old) }
                        for old in self.session.outputs { self.session.removeOutput(old) }
                        self.session.sessionPreset = .hd1280x720
                        let output = AVCaptureVideoDataOutput()
                        output.videoSettings = [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA]
                        output.alwaysDiscardsLateVideoFrames = true
                        output.setSampleBufferDelegate(self, queue: self.queue)
                        guard self.session.canAddInput(input), self.session.canAddOutput(output) else {
                            self.session.commitConfiguration()
                            throw CameraError("This camera cannot provide video.")
                        }
                        self.session.addInput(input); self.session.addOutput(output)
                        self.session.commitConfiguration()
                        if self.recorder != nil { self.finishRecording(loop: false) }
                        self.movie = nil; self.liveFrame = nil; self.rendered = nil; self.timeline.reset(); self.blur.reset(); self.resumeTransition.reset()
                        self.state.mode = "live"; self.state.frozen = false; self.state.error = nil
                        self.state.sourceName = device.localizedName; self.state.duration = 0; self.state.position = 0
                        self.state.sourceURL = nil; self.state.recordedSource = false
                        self.session.startRunning()
                        self.lastCaptureAttempt = CMClockGetTime(CMClockGetHostTimeClock()).seconds
                        self.startTimer(); self.publish()
                    } catch { self.stopSource(); self.fail(error.localizedDescription) }
                }
            }
        }
    }

    func switchLiveInput(to device: AVCaptureDevice) {
        queue.async {
            guard self.state.mode == "live" else { return }
            do {
                let input = try AVCaptureDeviceInput(device: device)
                let previous = self.session.inputs.first
                self.session.beginConfiguration()
                if let previous { self.session.removeInput(previous) }
                guard self.session.canAddInput(input) else {
                    if let previous, self.session.canAddInput(previous) { self.session.addInput(previous) }
                    self.session.commitConfiguration()
                    throw CameraError("This camera cannot provide video.")
                }
                self.session.addInput(input)
                self.session.commitConfiguration()
                if !self.session.isRunning { self.session.startRunning() }
                self.lastCaptureAttempt = CMClockGetTime(CMClockGetHostTimeClock()).seconds
                self.liveFrame = nil
                self.blur.reset()
                self.state.sourceName = device.localizedName
                self.state.error = nil
                self.publish()
            } catch { self.fail(error.localizedDescription) }
        }
    }

    func cancelAutomaticStart() {
        queue.async {
            if self.startingAutomatically { self.operation += 1; self.startingAutomatically = false }
        }
    }

    func play(_ url: URL, loop: Bool? = nil) {
        let requestedAt = mach_continuous_time()
        queue.async {
            self.automaticStartAfter = requestedAt; self.startingAutomatically = false
            self.operation += 1
            self.cancelLoad()
            self.beginPlay(url, operation: self.operation, loop: loop)
        }
    }
    private func beginPlay(_ url: URL, operation: Int, loop: Bool? = nil) {
        state.preparing = true; state.error = nil; publish()
        loadingTask = Task {
            do {
                let movie = try await Movie.open(url)
                try Task.checkCancellation()
                self.queue.async {
                    guard operation == self.operation else { return }
                    if self.recorder != nil { self.finishRecording(loop: false) }
                    self.session.stopRunning(); self.liveFrame = nil; self.rendered = nil
                    self.movie = movie; self.timeline.reset(); self.blur.reset(); self.resumeTransition.reset()
                    self.state.mode = "video"; self.state.frozen = false; self.state.error = nil; self.state.preparing = false
                    self.state.sourceName = url.deletingPathExtension().lastPathComponent
                    self.state.sourceURL = url; self.state.recordedSource = RecordedLoops.contains(url)
                    if let loop { self.state.looping = loop }
                    self.state.duration = self.state.looping ? movie.loopDuration : movie.duration; self.state.position = 0
                    self.loadingTask = nil; self.startTimer(); self.publish()
                }
            } catch {
                guard !Task.isCancelled else { return }
                self.queue.async {
                    if operation == self.operation { self.loadingTask = nil; self.state.preparing = false; self.fail(error.localizedDescription) }
                }
            }
        }
    }
    private func cancelLoad() { loadingTask?.cancel(); loadingTask = nil; state.preparing = false }
    func cancelPreparation() { queue.async { self.operation += 1; self.cancelLoad(); self.publish() } }

    func freeze() {
        queue.async {
            guard self.state.mode != "off", let rendered = self.rendered else { return }
            if self.state.frozen, let movie = self.movie, self.timeline.position >= movie.duration, !self.state.looping {
                self.timeline.reset(); self.state.frozen = false
            } else {
                self.state.frozen.toggle(); self.timeline.freeze(self.state.frozen)
            }
            if self.state.frozen { self.resumeTransition.reset() }
            else if self.state.mode == "live" {
                self.resumeTransition.start(from: rendered, at: CMClockGetTime(CMClockGetHostTimeClock()).seconds)
            }
            self.publish()
        }
    }
    func setLoop(_ enabled: Bool) {
        queue.async {
            let ended = self.movie != nil && !self.state.looping && self.timeline.position >= self.state.duration
            if let movie = self.movie, enabled != self.state.looping {
                let sourceTime = movie.sourceTime(at: self.timeline.position, loop: self.state.looping)
                self.timeline.seek(to: enabled ? max(0, sourceTime - movie.loopPlan.start - movie.loopPlan.overlap) : sourceTime)
                self.state.duration = enabled ? movie.loopDuration : movie.duration
            }
            self.state.looping = enabled
            if enabled, ended {
                self.timeline.reset(); self.state.frozen = false
            }
            self.publish()
        }
    }
    func setBlur(_ level: BlurLevel) {
        queue.async { self.blur.level = level; self.blur.reset(); self.state.blur = level; self.publish() }
    }
    func rewind() {
        queue.async {
            guard self.movie != nil else { return }
            self.timeline.reset(); self.state.frozen = false; self.state.position = 0; self.rendered = nil; self.publish()
        }
    }
    func setConsuming(_ consuming: Bool) {
        queue.async { self.state.consuming = consuming; self.publish() }
    }
    func stop(triggeredAt: UInt64? = nil) {
        let requestedAt = mach_continuous_time()
        queue.async {
            if let triggeredAt, triggeredAt <= self.automaticStartAfter { return }
            self.automaticStartAfter = requestedAt; self.startingAutomatically = false
            self.operation += 1; self.cancelLoad(); self.stopSource()
        }
    }
    private func stopSource() {
        if recorder != nil { finishRecording(loop: false) }
        session.stopRunning()
        if camera == nil { timer?.cancel(); timer = nil }
        movie = nil; liveFrame = nil; rendered = nil; timeline.reset(); blur.reset(); resumeTransition.reset()
        state.mode = "off"; state.frozen = false; state.connected = camera?.connected ?? false; state.position = 0; state.duration = 0
        state.sourceName = "Choose a source"
        state.sourceURL = nil; state.recordedSource = false
        DispatchQueue.main.async { self.onFrame?(self.black, nil) }; publish()
    }
    func captureOutput(_ output: AVCaptureOutput, didOutput sampleBuffer: CMSampleBuffer, from connection: AVCaptureConnection) {
        guard state.mode == "live" else { return }
        liveFrame = sampleBuffer.imageBuffer
        liveTime = CMClockGetTime(CMClockGetHostTimeClock()).seconds
    }
    private func startTimer() {
        guard timer == nil else { return }
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now(), repeating: .nanoseconds(1_000_000_000 / Int(CameraVideo.fps)), leeway: .milliseconds(1))
        timer.setEventHandler { [weak self] in self?.tick() }
        self.timer = timer; timer.resume()
    }
    private func tick() {
        let time = CMClockGetTime(CMClockGetHostTimeClock()), now = time.seconds
        if state.mode == "live", !state.frozen, now - liveTime >= 1, now - lastCaptureAttempt >= 3 {
            lastCaptureAttempt = now
            DispatchQueue.main.async { [weak self] in self?.onCaptureStalled?() }
        }
        timeline.advance(to: now)
        do {
            do {
                if !state.frozen {
                    if let movie {
                        if let image = try movie.frame(at: timeline.position, loop: state.looping) {
                            rendered = try renderer.render(state.recordedSource ? image : blur.apply(to: image, at: now))
                        }
                        state.position = state.looping ? timeline.position.truncatingRemainder(dividingBy: movie.loopDuration) : min(timeline.position, movie.duration)
                        if !state.looping, timeline.position >= movie.duration { state.frozen = true; timeline.freeze(true) }
                    } else if let liveFrame, now - liveTime < 1 {
                        let current = try renderer.render(blur.apply(to: CIImage(cvPixelBuffer: liveFrame), at: now))
                        rendered = try resumeTransition.apply(to: current, at: now, renderer: renderer)
                    } else { resumeTransition.reset(); rendered = black }
                }
            } catch {
                let status = error as NSError
                guard status.domain == NSOSStatusErrorDomain,
                      status.code == Int(kCVReturnWouldExceedAllocationThreshold) else { throw error }
                // Keep delivery and recording timestamps moving while consumers release buffers.
            }
            let frame = rendered ?? black
            if let camera {
                if now - lastConnection >= 2 {
                    lastConnection = now
                    if camera.connected, VirtualCamera.findDevice() == nil { camera.disconnect() }
                    if !camera.connected { try? camera.connect() }
                    state.connected = camera.connected
                    state.cameraName = camera.name
                }
                do { try camera.send(frame) }
                catch { camera.disconnect(); state.connected = false; fail(error.localizedDescription) }
            }
            if state.mode == "off" {
                if now - lastState >= 2 { lastState = now; publish() }
                return
            }
            if let recorder {
                do { try recorder.append(frame, at: time); state.elapsed = now - recordingStart }
                catch { finishRecording(loop: false); fail(error.localizedDescription) }
            }
            if now - lastPreview >= 1.0 / 15, !previewPending {
                lastPreview = now
                previewPending = true
                let input = liveFrame
                DispatchQueue.main.async {
                    self.onFrame?(frame, input)
                    self.queue.async { self.previewPending = false }
                }
            }
            if now - lastState >= 0.2 { lastState = now; publish() }
        } catch {
            stopSource(); fail(error.localizedDescription)
        }
    }

    func record() {
        queue.async {
            guard !self.state.saving else { return }
            if self.recorder != nil { self.finishRecording(loop: false); return }
            guard self.state.mode == "live", !self.state.frozen, !self.state.preparing else {
                self.fail("Go live and resume the camera before recording a new take."); return
            }

            do {
                let directory = RecordedLoops.directory
                try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
                let formatter = DateFormatter(); formatter.dateFormat = "yyyy-MM-dd HH.mm.ss"
                let url = directory.appendingPathComponent(".\(formatter.string(from: Date())) \(UUID().uuidString.prefix(6)).mov")
                self.recorder = try Recorder(url: url); self.recordingStart = CMClockGetTime(CMClockGetHostTimeClock()).seconds
                self.state.recording = true; self.state.elapsed = 0; self.state.error = nil; self.publish()
            } catch { self.fail(error.localizedDescription) }
        }
    }
    func recordAndLoop() {
        queue.async {
            guard self.recorder != nil else { return }
            self.operation += 1; self.cancelLoad()
            self.finishRecording(loop: true)
        }
    }

    private func finishRecording(loop: Bool) {
        guard let recorder else { return }
        self.recorder = nil; state.recording = false; state.saving = true; publish()
        let operation = operation
        recorder.finish { result in
            self.queue.async {
                self.state.saving = false
                switch result {
                case .success(let pending):
                    let url = pending.deletingLastPathComponent().appendingPathComponent(String(pending.lastPathComponent.dropFirst()))
                    do { try FileManager.default.moveItem(at: pending, to: url) }
                    catch { self.fail("Could not finish saving the take: \(error.localizedDescription)"); return }
                    self.state.lastRecording = url
                    UserDefaults.standard.set(url, forKey: "lastRecording")
                    if loop, operation == self.operation, self.state.mode != "off" {
                        self.beginPlay(url, operation: operation, loop: true)
                    }
                case .failure(let error): self.state.error = error.localizedDescription
                }
                self.publish()
            }
        }
    }
    func shutdown(_ completion: @escaping () -> Void) {
        queue.async {
            self.automaticStartAfter = UInt64.max
            self.operation += 1
            self.cancelLoad()
            self.stopSource()
            self.timer?.cancel(); self.timer = nil; self.camera?.disconnect()
            self.state.connected = false; self.publish()
            self.waitForSave(completion)
        }
    }
    private func waitForSave(_ completion: @escaping () -> Void) {
        if state.saving { queue.asyncAfter(deadline: .now() + 0.1) { self.waitForSave(completion) } }
        else { DispatchQueue.main.async(execute: completion) }
    }
}
