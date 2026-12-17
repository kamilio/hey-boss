import Foundation

/// OBS does not expose its reader count. macOS logs source-stream starts separately
/// from our sink; watch only those events, without capturing or keeping log files.
final class CameraUseMonitor {
    static let sourceID = "A8D7B8AA-65AD-4D21-9C42-66480DBFA8E1"
    private var process: Process?
    private var pipe: Pipe?
    private var pending = Data()
    private var lastTimestamp: UInt64 = 0
    var onStart: ((UInt64) -> Void)?
    var onFailure: ((String) -> Void)?

    func start() throws {
        stop()
        lastTimestamp = mach_continuous_time()
        let process = Process(), pipe = Pipe()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/log")
        process.arguments = ["stream", "--style", "ndjson", "--level", "info", "--predicate",
            "process == 'com.obsproject.obs-studio.mac-camera-extension' AND subsystem == 'com.apple.cmio' AND eventMessage CONTAINS '_clientQueue_addStreamingClient:' AND eventMessage CONTAINS '\(Self.sourceID)'"]
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice
        pipe.fileHandleForReading.readabilityHandler = { [weak self, weak process] handle in
            let data = handle.availableData
            guard !data.isEmpty else { handle.readabilityHandler = nil; return }
            DispatchQueue.main.async {
                guard let self, let process, self.process === process else { return }
                self.receive(data)
            }
        }
        process.terminationHandler = { [weak self] process in
            DispatchQueue.main.async {
                guard let self, self.process === process else { return }
                self.stop()
                self.onFailure?("Automatic start is unavailable. Go live still works; reopen Hey Camera to reconnect.")
            }
        }
        self.process = process; self.pipe = pipe
        do { try process.run() }
        catch { stop(); throw error }
    }

    func stop() {
        let previous = process
        process = nil
        pipe?.fileHandleForReading.readabilityHandler = nil
        if previous?.isRunning == true { previous?.terminate() }
        pipe = nil; pending.removeAll(keepingCapacity: true)
    }
    deinit { stop() }

    func receive(_ data: Data) {
        pending.append(data)
        while let newline = pending.firstIndex(of: 10) {
            let line = pending.prefix(upTo: newline)
            if let timestamp = Self.startTimestamp(in: Data(line)), timestamp > lastTimestamp {
                lastTimestamp = timestamp
                onStart?(timestamp)
            }
            pending.removeSubrange(...newline)
        }
        // A corrupt or changed log format must not grow the app's memory forever.
        if pending.count > 65_536 { pending.removeAll(keepingCapacity: true) }
    }

    static func startTimestamp(in data: Data) -> UInt64? {
        guard let event = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              event["subsystem"] as? String == "com.apple.cmio",
              let path = event["processImagePath"] as? String,
              URL(fileURLWithPath: path).lastPathComponent == "com.obsproject.obs-studio.mac-camera-extension",
              let message = event["eventMessage"] as? String,
              message.contains("_clientQueue_addStreamingClient:"),
              message.contains("ID \(sourceID)>"),
              let timestamp = event["machTimestamp"] as? NSNumber else { return nil }
        return timestamp.uint64Value
    }
}
