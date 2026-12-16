import AppKit
import AVFoundation
import CameraCore
import CoreImage

/// Exercises the installed extension through an independent AVFoundation capture session.
final class CameraCheck: NSObject, AVCaptureVideoDataOutputSampleBufferDelegate {
    private let queue = DispatchQueue(label: "local.hey-camera.check")
    private let session = AVCaptureSession()
    private let producer = VirtualCamera()
    private var timer: DispatchSourceTimer?
    private var started = 0.0
    private var sent = 0
    private var received = 0
    private var redFrames = 0
    private var blueFrames = 0
    private var transitionFrames = 0
    private var slateFrames = 0
    private var lastTime = -Double.infinity
    private var firstTime: Double?
    private var phaseFrames = 0
    private var phaseLastTime = 0.0
    private var failure: String?
    private var cameraName = ""
    private var placeholder: [UInt8]?
    private var placeholderSize = (width: 0, height: 0)

    func run() {
        guard VirtualCamera.findDevice() != nil else { finish("Enable OBS Virtual Camera or the Hey Camera extension before running verify-camera."); return }
        guard !NSRunningApplication.runningApplications(withBundleIdentifier: CameraVideo.appID).contains(where: { $0.processIdentifier != ProcessInfo.processInfo.processIdentifier }) else {
            finish("Quit the Hey Camera panel before running verify-camera."); return
        }
        AVCaptureDevice.requestAccess(for: .video) { allowed in
            self.queue.async {
                guard allowed else { self.finish("Camera access is required to verify the extension."); return }
                do { try self.start() } catch { self.finish(error.localizedDescription) }
            }
        }
    }
    private func start() throws {
        guard let target = VirtualCamera.findDevice() else { throw CameraError("The virtual camera disappeared.") }
        cameraName = target.name
        let devices = AVCaptureDevice.DiscoverySession(deviceTypes: [.external], mediaType: .video, position: .unspecified).devices
        guard let device = devices.first(where: { $0.uniqueID.caseInsensitiveCompare(target.uid) == .orderedSame }) else {
            throw CameraError("AVFoundation cannot discover \(target.name).")
        }
        let input = try AVCaptureDeviceInput(device: device)
        let output = AVCaptureVideoDataOutput()
        output.videoSettings = [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA]
        output.alwaysDiscardsLateVideoFrames = true; output.setSampleBufferDelegate(self, queue: queue)
        guard session.canAddInput(input), session.canAddOutput(output) else { throw CameraError("The virtual camera cannot be captured.") }
        session.addInput(input); session.addOutput(output)
        session.startRunning()
        let renderer = try VideoRenderer()
        let red = try renderer.render(CIImage(color: .red).cropped(to: renderer.bounds))
        let blue = try renderer.render(CIImage(color: .blue).cropped(to: renderer.bounds))
        var transition = try ResumeTransition(renderer: renderer)
        started = CMClockGetTime(CMClockGetHostTimeClock()).seconds
        transition.start(from: red, at: started + 2)
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now(), repeating: .nanoseconds(1_000_000_000 / 30))
        timer.setEventHandler {
            let now = CMClockGetTime(CMClockGetHostTimeClock()), elapsed = now.seconds - self.started
            if elapsed >= 0.5, elapsed < 3.5 {
                do {
                    try self.producer.connect()
                    let frame = try transition.apply(to: blue, at: now.seconds, renderer: renderer)
                    try self.producer.send(frame); self.sent += 1
                }
                catch { self.finish(error.localizedDescription) }
            } else if elapsed >= 3.5 { self.producer.disconnect() }
            if elapsed >= 5 {
                let fps = Double(max(0, self.phaseFrames - 1)) / max(0.001, self.phaseLastTime - (self.firstTime ?? self.phaseLastTime))
                let problem = self.failure ?? (!(26...34).contains(fps) ? "Received frame rate was \(fps), expected about 30 fps." : nil)
                    ?? (self.redFrames < 15 || self.blueFrames < 15 || self.transitionFrames < 4 || self.slateFrames < 15
                    ? "Did not receive the held frame, smooth transition, resumed video, and camera-off slate." : nil)
                self.finish(problem)
            }
        }
        self.timer = timer; timer.resume()
    }
    func captureOutput(_ output: AVCaptureOutput, didOutput sampleBuffer: CMSampleBuffer, from connection: AVCaptureConnection) {
        guard let buffer = sampleBuffer.imageBuffer else { failure = "A received sample has no pixel buffer."; return }
        let width = CVPixelBufferGetWidth(buffer), height = CVPixelBufferGetHeight(buffer)
        guard width > 40, height > 40 else { failure = "Unexpected camera dimensions."; return }
        let pts = sampleBuffer.presentationTimeStamp.seconds
        guard pts.isFinite else { failure = "Invalid camera timestamp."; return }
        if pts <= lastTime { failure = "Camera timestamps did not increase (\(lastTime) → \(pts))." }
        lastTime = pts; received += 1
        CVPixelBufferLockBaseAddress(buffer, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
        let base = CVPixelBufferGetBaseAddress(buffer)!.assumingMemoryBound(to: UInt8.self)
        let stride = CVPixelBufferGetBytesPerRow(buffer)
        let pixel = base + 40 * stride + 40 * 4
        let fingerprint = [(40, 40), (width / 2, height / 2), (width - 40, height - 40)].flatMap { x, y in
            Array(UnsafeBufferPointer(start: base + y * stride + x * 4, count: 3))
        }
        let elapsed = CMClockGetTime(CMClockGetHostTimeClock()).seconds - started
        if elapsed < 0.5 { placeholder = fingerprint; placeholderSize = (width, height); return }
        let red = pixel[2] > 230 && pixel[0] < 20
        let blue = pixel[0] > 230 && pixel[2] < 20
        let blended = pixel[0] > 40 && pixel[2] > 40 && pixel[1] < 20
        if red || blue || blended {
            if width != 1280 || height != 720 { failure = "Unexpected camera dimensions: \(width)×\(height)." }
            if red { redFrames += 1 }; if blue { blueFrames += 1 }
            if blended { transitionFrames += 1 }
            if elapsed < 3.5 {
                if firstTime == nil { firstTime = pts }
                phaseFrames += 1; phaseLastTime = pts
            }
        }
        if elapsed > 4.1, let placeholder, !red, !blue,
           width == placeholderSize.width, height == placeholderSize.height,
           zip(fingerprint, placeholder).allSatisfy({ abs(Int($0) - Int($1)) <= 4 }) { slateFrames += 1 }
    }
    private func finish(_ error: String?) {
        timer?.cancel(); timer = nil; producer.disconnect(); session.stopRunning()
        if let error { fputs("Camera check failed: \(error) Sent \(sent), received \(received); held \(redFrames), transition \(transitionFrames), resumed \(blueFrames), off \(slateFrames).\n", stderr); exit(1) }
        print("\(cameraName) check passed: \(sent) frames sent, \(received) received; held \(redFrames), transition \(transitionFrames), resumed \(blueFrames), off \(slateFrames). 1280×720 video, increasing timestamps.")
        exit(0)
    }
}
