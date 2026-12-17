import Foundation

/// OBS does not expose its reader count. macOS logs source-stream starts separately
/// from our sink; watch only those events, without capturing or keeping log files.
final class CameraUseMonitor {
    static let sourceID = "A8D7B8AA-65AD-4D21-9C42-66480DBFA8E1"
    private var process: Process?
    private var pipe: Pipe?
    private var pending = Data()
    private var lastTimestamp: UInt64 = 0
    private var removals: [UInt64: (timestamp: UInt64, source: Bool)] = [:]
    private var pendingStop: DispatchWorkItem?
    var onStop: ((UInt64) -> Void)?
    var onStart: ((UInt64) -> Void)?
    var onFailure: ((String) -> Void)?

    func start() throws {
        stop()
        lastTimestamp = mach_continuous_time()
        let process = Process(), pipe = Pipe()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/log")
        process.arguments = ["stream", "--style", "ndjson", "--level", "info", "--predicate",
            "process == 'com.obsproject.obs-studio.mac-camera-extension' AND subsystem == 'com.apple.cmio' AND (eventMessage CONTAINS '_clientQueue_addStreamingClient:' OR eventMessage CONTAINS '_clientQueue_removeStreamingClient:' OR eventMessage CONTAINS 'stop streaming for client')"]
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
                self.onFailure?("Automatic camera control is unavailable. Manual controls still work; reopen Hey Camera to reconnect.")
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
        pendingStop?.cancel(); pendingStop = nil
        removals.removeAll()
    }
    deinit { stop() }

    func receive(_ data: Data) {
        pending.append(data)
        while let newline = pending.firstIndex(of: 10) {
            let line = pending.prefix(upTo: newline)
            if let event = Self.event(in: Data(line)), event.timestamp > lastTimestamp {
                lastTimestamp = event.timestamp
                switch event.kind {
                case .start:
                    pendingStop?.cancel(); pendingStop = nil
                    onStart?(event.timestamp)
                case .remove(let source):
                    // Cleanup also removes clients from streams they never opened.
                    // The provider emits its stop confirmation only for the LAST reader;
                    // match that confirmation to the source stream on its serial queue.
                    removals[event.thread] = (event.timestamp, source)
                    if removals.count > 32 { removals = [event.thread: (event.timestamp, source)] }
                case .stopped:
                    guard let removal = removals.removeValue(forKey: event.thread), removal.source,
                          Self.seconds(event.timestamp - removal.timestamp) < 0.1 else { break }
                    pendingStop?.cancel()
                    let stop = DispatchWorkItem { [weak self] in self?.onStop?(event.timestamp) }
                    pendingStop = stop
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.75, execute: stop)
                }
            }
            pending.removeSubrange(...newline)
        }
        // A corrupt or changed log format must not grow the app's memory forever.
        if pending.count > 65_536 { pending.removeAll(keepingCapacity: true) }
    }

    private enum Kind { case start, remove(Bool), stopped }
    private struct Event { let timestamp: UInt64; let thread: UInt64; let kind: Kind }
    private static func seconds(_ ticks: UInt64) -> Double {
        var info = mach_timebase_info_data_t(); mach_timebase_info(&info)
        return Double(ticks) * Double(info.numer) / Double(info.denom) / 1_000_000_000
    }
    private static func event(in data: Data) -> Event? {
        guard let event = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              event["subsystem"] as? String == "com.apple.cmio",
              let path = event["processImagePath"] as? String,
              URL(fileURLWithPath: path).lastPathComponent == "com.obsproject.obs-studio.mac-camera-extension",
              let message = event["eventMessage"] as? String,
              let timestamp = event["machTimestamp"] as? NSNumber,
              let thread = event["threadID"] as? NSNumber else { return nil }
        let source = message.contains("ID \(sourceID)>")
        let kind: Kind
        if message.contains("_clientQueue_addStreamingClient:"), source { kind = .start }
        else if message.contains("_clientQueue_removeStreamingClient:") { kind = .remove(source) }
        else if message.contains("stopStreamForClientID:streamID:reply:]_block_invoke"),
                message.contains("stop streaming for client") { kind = .stopped }
        else { return nil }
        return Event(timestamp: timestamp.uint64Value, thread: thread.uint64Value, kind: kind)
    }
}
