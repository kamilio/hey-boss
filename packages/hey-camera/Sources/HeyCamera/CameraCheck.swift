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
    private var slateFrames = 0
    private var lastTime = -Double.infinity
    private var firstTime: Double?
    private var phaseFrames = 0
    private var phaseLastTime = 0.0
    private var failure: String?

    func run() {
        guard VirtualCamera.findDevice() != nil else { finish("Activate the signed Hey Camera extension before running verify-camera."); return }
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
        let devices = AVCaptureDevice.DiscoverySession(deviceTypes: [.external], mediaType: .video, position: .unspecified).devices
        guard let device = devices.first(where: { $0.uniqueID.caseInsensitiveCompare(CameraVideo.deviceID.uuidString) == .orderedSame }) else {
            throw CameraError("AVFoundation cannot discover Hey Camera.")
        }
        let input = try AVCaptureDeviceInput(device: device)
        let output = AVCaptureVideoDataOutput()
        output.videoSettings = [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA]
        output.alwaysDiscardsLateVideoFrames = true; output.setSampleBufferDelegate(self, queue: queue)
        guard session.canAddInput(input), session.canAddOutput(output) else { throw CameraError("The virtual camera cannot be captured.") }
        session.addInput(input); session.addOutput(output)
        session.startRunning()
        try producer.connect()
        let renderer = try VideoRenderer()
        let red = try renderer.render(CIImage(color: .red).cropped(to: renderer.bounds))
        let blue = try renderer.render(CIImage(color: .blue).cropped(to: renderer.bounds))
        started = CMClockGetTime(CMClockGetHostTimeClock()).seconds
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now(), repeating: .nanoseconds(1_000_000_000 / 30))
        timer.setEventHandler {
            let now = CMClockGetTime(CMClockGetHostTimeClock()), elapsed = now.seconds - self.started
            if elapsed < 3 {
                do { try self.producer.send(elapsed < 1.5 ? red : blue, at: now); self.sent += 1 }
                catch { self.finish(error.localizedDescription) }
            } else { self.producer.disconnect() }
            if elapsed >= 4.5 {
                let fps = Double(max(0, self.phaseFrames - 1)) / max(0.001, self.phaseLastTime - (self.firstTime ?? self.phaseLastTime))
                let problem = self.failure ?? (!(26...34).contains(fps) ? "Received frame rate was \(fps), expected about 30 fps." : nil)
                    ?? (self.redFrames < 15 || self.blueFrames < 15 || self.slateFrames < 15
                    ? "Did not receive both color phases and the camera-off slate." : nil)
                self.finish(problem)
            }
        }
        self.timer = timer; timer.resume()
    }
    func captureOutput(_ output: AVCaptureOutput, didOutput sampleBuffer: CMSampleBuffer, from connection: AVCaptureConnection) {
        guard let buffer = sampleBuffer.imageBuffer else { failure = "A received sample has no pixel buffer."; return }
        guard CVPixelBufferGetWidth(buffer) == 1280, CVPixelBufferGetHeight(buffer) == 720 else { failure = "Unexpected camera dimensions."; return }
        let pts = sampleBuffer.presentationTimeStamp.seconds
        guard pts.isFinite else { failure = "Invalid camera timestamp."; return }
        if pts <= lastTime { failure = "Camera timestamps did not increase." }
        lastTime = pts; received += 1
        if started > 0, CMClockGetTime(CMClockGetHostTimeClock()).seconds - started < 3 {
            if firstTime == nil { firstTime = pts }
            phaseFrames += 1; phaseLastTime = pts
        }
        CVPixelBufferLockBaseAddress(buffer, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
        let pixel = CVPixelBufferGetBaseAddress(buffer)!.assumingMemoryBound(to: UInt8.self)
            + 40 * CVPixelBufferGetBytesPerRow(buffer) + 40 * 4
        if pixel[2] > 230 && pixel[0] < 20 { redFrames += 1 }
        if pixel[0] > 230 && pixel[2] < 20 { blueFrames += 1 }
        if CMClockGetTime(CMClockGetHostTimeClock()).seconds - started > 3.6,
           pixel[0] < 40 && pixel[1] < 40 && pixel[2] < 40 { slateFrames += 1 }
    }
    private func finish(_ error: String?) {
        timer?.cancel(); timer = nil; producer.disconnect(); session.stopRunning()
        if let error { fputs("Camera check failed: \(error)\n", stderr); exit(1) }
        print("Camera check passed: \(sent) frames sent, \(received) received; red \(redFrames), blue \(blueFrames), off \(slateFrames). 1280×720, increasing timestamps.")
        exit(0)
    }
}
