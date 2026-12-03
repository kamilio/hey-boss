import Foundation
import AVFoundation
import CoreAudio
import TalkCore

protocol MicrophoneStream: AnyObject {
    func start() throws
    func stop()
}

enum MicrophoneAccessError: LocalizedError {
    case denied
    var errorDescription: String? { "Microphone access is required. Run hey-talk permissions microphone." }
}

private final class CaptureReceiver: NSObject, AVCaptureAudioDataOutputSampleBufferDelegate {
    let receive: (CMSampleBuffer) -> Void
    init(receive: @escaping (CMSampleBuffer) -> Void) { self.receive = receive }
    func captureOutput(_ output: AVCaptureOutput, didOutput sampleBuffer: CMSampleBuffer, from connection: AVCaptureConnection) {
        receive(sampleBuffer)
    }
}

final class SystemMicrophoneStream: MicrophoneStream {
    private var session: AVCaptureSession?
    private let output: AVCaptureAudioDataOutput
    private let receiver: CaptureReceiver
    private var observers: [NSObjectProtocol] = []

    convenience init(device: InputDevice, queue: DispatchQueue, receive: @escaping (CMSampleBuffer) -> Void,
         interrupted: @escaping (String) -> Void) throws {
        guard AVCaptureDevice.authorizationStatus(for: .audio) == .authorized else { throw MicrophoneAccessError.denied }
        let devices = AVCaptureDevice.DiscoverySession(deviceTypes: [.microphone, .external], mediaType: .audio, position: .unspecified).devices
        guard let device = devices.first(where: { $0.uniqueID == device.uid }) else {
            throw TalkError("Microphone unavailable. Check the system input in Sound settings.")
        }
        let input = try AVCaptureDeviceInput(device: device)
        let session = AVCaptureSession(), output = AVCaptureAudioDataOutput()
        output.audioSettings = [AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: 16_000,
                                AVNumberOfChannelsKey: 1, AVLinearPCMBitDepthKey: 32,
                                AVLinearPCMIsFloatKey: true, AVLinearPCMIsNonInterleaved: false]
        // Keep this capture-only: an output graph can hold a stale Bluetooth format.
        session.beginConfiguration()
        guard session.canAddInput(input), session.canAddOutput(output) else {
            session.commitConfiguration(); throw TalkError("Cannot configure microphone capture")
        }
        session.addInput(input); session.addOutput(output); session.commitConfiguration()
        self.init(session: session, output: output, queue: queue, receive: receive, interrupted: interrupted)
    }
    init(session: AVCaptureSession, output: AVCaptureAudioDataOutput, queue: DispatchQueue,
         receive: @escaping (CMSampleBuffer) -> Void, interrupted: @escaping (String) -> Void) {
        self.session = session; self.output = output
        receiver = CaptureReceiver(receive: receive)
        output.setSampleBufferDelegate(receiver, queue: queue)
        for name in [AVCaptureSession.runtimeErrorNotification, AVCaptureSession.wasInterruptedNotification] {
            observers.append(NotificationCenter.default.addObserver(forName: name, object: session, queue: nil) { notification in
                let error = notification.userInfo?[AVCaptureSessionErrorKey] as? Error
                interrupted(error?.localizedDescription ?? "Microphone capture was interrupted.")
            })
        }
    }
    func start() throws {
        guard let session else { throw TalkError("Microphone stream is closed") }
        session.startRunning()
        guard session.isRunning else { throw TalkError("Microphone could not start") }
    }
    func stop() {
        // closeStream() stops explicitly, then releases us. Never stop the session
        // again in deinit: macOS may already be reconfiguring its audio route.
        guard let session else { return }
        self.session = nil
        observers.forEach(NotificationCenter.default.removeObserver); observers = []
        output.setSampleBufferDelegate(nil, queue: nil)
        session.stopRunning()
    }
    deinit { stop() }
}

/// Listen while recording; the watchdog also reconciles routes if a driver misses a notification.
final class AudioInputObserver {
    private let queue: DispatchQueue
    private let listener: AudioObjectPropertyListenerBlock
    private var addresses: [AudioObjectPropertyAddress] = []
    init(queue: DispatchQueue, changed: @escaping () -> Void) {
        self.queue = queue
        listener = { _, _ in changed() }
        for selector in [kAudioHardwarePropertyDefaultInputDevice, kAudioHardwarePropertyDevices] {
            var address = AudioObjectPropertyAddress(mSelector: selector, mScope: kAudioObjectPropertyScopeGlobal,
                                                     mElement: kAudioObjectPropertyElementMain)
            if AudioObjectAddPropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &address, queue, listener) == noErr {
                addresses.append(address)
            }
        }
    }
    deinit {
        for var address in addresses {
            AudioObjectRemovePropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &address, queue, listener)
        }
    }
}
