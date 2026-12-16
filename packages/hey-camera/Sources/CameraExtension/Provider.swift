import CameraCore
import CoreMediaIO
import IOKit.audio

public final class CameraProvider: NSObject, CMIOExtensionProviderSource {
    public private(set) var provider: CMIOExtensionProvider!
    public let camera: CameraDevice
    public init(clientQueue queue: DispatchQueue) throws {
        camera = try CameraDevice(queue: queue)
        super.init()
        provider = CMIOExtensionProvider(source: self, clientQueue: queue)
        try provider.addDevice(camera.device)
    }
    public var availableProperties: Set<CMIOExtensionProperty> { [.providerName, .providerManufacturer] }
    public func providerProperties(forProperties properties: Set<CMIOExtensionProperty>) throws -> CMIOExtensionProviderProperties {
        let value = CMIOExtensionProviderProperties(dictionary: [:])
        value.name = "Hey Camera"; value.manufacturer = "Hey"
        return value
    }
    public func setProviderProperties(_ properties: CMIOExtensionProviderProperties) throws {}
    public func connect(to client: CMIOExtensionClient) throws {}
    public func disconnect(from client: CMIOExtensionClient) {
        if camera.sink.client?.clientID == client.clientID { camera.stopSink() }
    }
}

public final class CameraDevice: NSObject, CMIOExtensionDeviceSource {
    public private(set) var device: CMIOExtensionDevice!
    public private(set) var source: CameraStream!
    public private(set) var sink: CameraStream!
    private let queue: DispatchQueue
    private let slate: CVPixelBuffer
    private var relay = FrameRelay()
    private var timer: DispatchSourceTimer?
    private var readers = 0
    private var sinkRunning = false
    private var consuming = false
    private var generation = 0

    init(queue: DispatchQueue) throws {
        self.queue = queue
        slate = try VideoRenderer().slate()
        super.init()
        device = CMIOExtensionDevice(localizedName: "Hey Camera", deviceID: CameraVideo.deviceID,
                                     legacyDeviceID: CameraVideo.deviceID.uuidString, source: self)
        let sample = try CameraVideo.sample(slate, at: .zero)
        let format = CMIOExtensionStreamFormat(formatDescription: sample.formatDescription!,
            maxFrameDuration: CameraVideo.frameDuration, minFrameDuration: CameraVideo.frameDuration, validFrameDurations: nil)
        source = CameraStream(owner: self, direction: .source, format: format)
        sink = CameraStream(owner: self, direction: .sink, format: format)
        try device.addStream(source.stream)
        try device.addStream(sink.stream)
    }
    public var availableProperties: Set<CMIOExtensionProperty> { [.deviceTransportType, .deviceModel] }
    public func deviceProperties(forProperties properties: Set<CMIOExtensionProperty>) throws -> CMIOExtensionDeviceProperties {
        let value = CMIOExtensionDeviceProperties(dictionary: [:])
        value.transportType = kIOAudioDeviceTransportTypeVirtual; value.model = "Hey Camera"
        return value
    }
    public func setDeviceProperties(_ properties: CMIOExtensionDeviceProperties) throws {}

    func startSource() { readers += 1; updateTimer() }
    func stopSource() { readers = max(0, readers - 1); updateTimer() }
    func startSink() { sinkRunning = true; generation += 1; consuming = false; updateTimer() }
    func stopSink() {
        sinkRunning = false; generation += 1; consuming = false; sink.client = nil; relay.clear(); updateTimer()
    }
    private func updateTimer() {
        guard readers > 0 || sinkRunning else { timer?.cancel(); timer = nil; return }
        guard timer == nil else { return }
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now(), repeating: .nanoseconds(1_000_000_000 / Int(CameraVideo.fps)), leeway: .milliseconds(1))
        timer.setEventHandler { [weak self] in self?.tick() }
        self.timer = timer; timer.resume()
    }
    private func tick() {
        let now = CMClockGetTime(CMClockGetHostTimeClock())
        if readers > 0, let sample = try? CameraVideo.sample(relay.output(at: now.seconds, fallback: slate), at: now) {
            source.stream.send(sample, discontinuity: [], hostTimeInNanoseconds: UInt64(now.seconds * 1_000_000_000))
        }
        guard sinkRunning, !consuming, let client = sink.client else { return }
        consuming = true
        let generation = generation
        sink.stream.consumeSampleBuffer(from: client) { [weak self] sample, sequence, _, _, error in
            guard let self else { return }
            self.queue.async {
                guard generation == self.generation else { return }
                self.consuming = false
                let time = CMClockGetTime(CMClockGetHostTimeClock())
                if error == nil, let buffer = sample?.imageBuffer { _ = self.relay.receive(buffer, at: time.seconds) }
                if sample != nil {
                    self.sink.stream.notifyScheduledOutputChanged(CMIOExtensionScheduledOutput(sequenceNumber: sequence,
                        hostTimeInNanoseconds: UInt64(time.seconds * 1_000_000_000)))
                }
            }
        }
    }
}

public final class CameraStream: NSObject, CMIOExtensionStreamSource {
    public private(set) var stream: CMIOExtensionStream!
    public let formats: [CMIOExtensionStreamFormat]
    private unowned let owner: CameraDevice
    private let direction: CMIOExtensionStream.Direction
    fileprivate var client: CMIOExtensionClient?

    init(owner: CameraDevice, direction: CMIOExtensionStream.Direction, format: CMIOExtensionStreamFormat) {
        self.owner = owner; self.direction = direction; formats = [format]
        super.init()
        stream = CMIOExtensionStream(localizedName: direction == .source ? "Hey Camera" : "Hey Camera Input",
            streamID: direction == .source ? CameraVideo.sourceID : CameraVideo.sinkID,
            direction: direction, clockType: .hostTime, source: self)
    }
    public var availableProperties: Set<CMIOExtensionProperty> {
        var properties: Set<CMIOExtensionProperty> = [.streamActiveFormatIndex, .streamFrameDuration]
        if direction == .sink { properties.formUnion([.streamSinkBufferQueueSize, .streamSinkBuffersRequiredForStartup]) }
        return properties
    }
    public func streamProperties(forProperties properties: Set<CMIOExtensionProperty>) throws -> CMIOExtensionStreamProperties {
        let value = CMIOExtensionStreamProperties(dictionary: [:])
        value.activeFormatIndex = 0; value.frameDuration = CameraVideo.frameDuration
        if direction == .sink { value.sinkBufferQueueSize = 3; value.sinkBuffersRequiredForStartup = 1 }
        return value
    }
    public func setStreamProperties(_ properties: CMIOExtensionStreamProperties) throws {
        if let index = properties.activeFormatIndex, index != 0 { throw CameraError("Hey Camera supports only 1280 × 720 at 30 fps.") }
        if let duration = properties.frameDuration, duration != CameraVideo.frameDuration { throw CameraError("Hey Camera runs at 30 fps.") }
    }
    public func authorizedToStartStream(for client: CMIOExtensionClient) -> Bool {
        if direction == .source { return true }
        guard client.signingID == CameraVideo.appID, self.client == nil || self.client?.clientID == client.clientID else { return false }
        self.client = client
        return true
    }
    public func startStream() throws {
        if direction == .source { owner.startSource() }
        else {
            guard client != nil else { throw CameraError("Open Hey Camera to send video.") }
            owner.startSink()
        }
    }
    public func stopStream() throws {
        if direction == .source { owner.stopSource() } else { owner.stopSink() }
    }
}
