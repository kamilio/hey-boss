import CoreMediaIO

/// The camera extension's sink queue owns each enqueued sample until it consumes it.
public final class VirtualCamera {
    private var device: CMIODeviceID = 0
    private var stream: CMIOStreamID = 0
    private var queue: CMSimpleQueue?
    public private(set) var sentFrames = 0
    public private(set) var droppedFrames = 0
    public var connected: Bool { queue != nil }
    public init() {}
    deinit { disconnect() }

    public static func deviceIDs(_ object: CMIOObjectID, selector: CMIOObjectPropertySelector,
                                 scope: CMIOObjectPropertyScope = CMIOObjectPropertyScope(kCMIOObjectPropertyScopeGlobal)) -> [CMIOObjectID] {
        var address = CMIOObjectPropertyAddress(mSelector: selector, mScope: scope, mElement: CMIOObjectPropertyElement(kCMIOObjectPropertyElementMain))
        var size: UInt32 = 0
        guard CMIOObjectGetPropertyDataSize(object, &address, 0, nil, &size) == noErr else { return [] }
        var ids = [CMIOObjectID](repeating: 0, count: Int(size) / MemoryLayout<CMIOObjectID>.size)
        guard !ids.isEmpty else { return [] }
        var used: UInt32 = 0
        let status = ids.withUnsafeMutableBytes { CMIOObjectGetPropertyData(object, &address, 0, nil, size, &used, $0.baseAddress!) }
        return status == noErr ? Array(ids.prefix(Int(used) / MemoryLayout<CMIOObjectID>.size)) : []
    }

    public static func findDevice() -> CMIODeviceID? {
        for id in deviceIDs(CMIOObjectID(kCMIOObjectSystemObject), selector: CMIOObjectPropertySelector(kCMIOHardwarePropertyDevices)) {
            var address = CMIOObjectPropertyAddress(mSelector: CMIOObjectPropertySelector(kCMIODevicePropertyDeviceUID),
                mScope: CMIOObjectPropertyScope(kCMIOObjectPropertyScopeGlobal), mElement: CMIOObjectPropertyElement(kCMIOObjectPropertyElementMain))
            var value: Unmanaged<CFString>?
            var used: UInt32 = 0
            if CMIOObjectGetPropertyData(id, &address, 0, nil, UInt32(MemoryLayout<Unmanaged<CFString>?>.size), &used, &value) == noErr,
               let value, (value.takeRetainedValue() as String).caseInsensitiveCompare(CameraVideo.deviceID.uuidString) == .orderedSame { return id }
        }
        return nil
    }

    public func connect() throws {
        guard queue == nil else { return }
        guard let device = Self.findDevice() else { throw CameraError("The Hey Camera extension is not active.") }
        let streams = Self.deviceIDs(device, selector: CMIOObjectPropertySelector(kCMIODevicePropertyStreams),
                                    scope: CMIOObjectPropertyScope(kCMIODevicePropertyScopeOutput))
        guard let stream = streams.first else { throw CameraError("The camera input stream is unavailable.") }
        var queue: Unmanaged<CMSimpleQueue>?
        try CameraVideo.check(CMIOStreamCopyBufferQueue(stream, { _, _, _ in }, nil, &queue))
        guard let queue else { throw CameraError("The camera input queue is unavailable.") }
        let retained = queue.takeRetainedValue()
        try CameraVideo.check(CMIODeviceStartStream(device, stream))
        self.device = device; self.stream = stream; self.queue = retained
    }

    public func send(_ buffer: CVPixelBuffer, at time: CMTime) throws {
        guard let queue else { return }
        guard CMSimpleQueueGetCount(queue) < CMSimpleQueueGetCapacity(queue) else { droppedFrames += 1; return }
        let sample = try CameraVideo.sample(buffer, at: time)
        let pointer = Unmanaged.passRetained(sample).toOpaque()
        let status = CMSimpleQueueEnqueue(queue, element: pointer)
        if status != noErr { Unmanaged<CMSampleBuffer>.fromOpaque(pointer).release(); try CameraVideo.check(status) }
        sentFrames += 1
    }

    public func disconnect() {
        guard queue != nil else { return }
        CMIODeviceStopStream(device, stream)
        queue = nil; device = 0; stream = 0
    }
}
