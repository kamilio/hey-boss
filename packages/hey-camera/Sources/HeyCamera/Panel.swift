import AppKit
import CoreAudio
import AVFoundation
import CameraCore
import SwiftUI
import UniformTypeIdentifiers

enum CameraDesign {
    static let accent = Color(nsColor: NSColor(name: nil) { appearance in
        appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
            ? NSColor(srgbRed: 161 / 255.0, green: 175 / 255.0, blue: 1, alpha: 1)
            : NSColor(srgbRed: 70 / 255.0, green: 85 / 255.0, blue: 181 / 255.0, alpha: 1)
    })
}

final class PreviewFeed: ObservableObject {
    @Published var frame: CVPixelBuffer?
}

final class CameraStore: ObservableObject {
    let engine = CameraEngine()
    let loopify = LoopifyStore()
    let loopPlayer = LoopPlayer()
    @Published var showLibrary = false
    var pendingPreview: URL?
    let output = PreviewFeed(), input = PreviewFeed()
    @Published var state = CameraState()
    @Published var devices: [AVCaptureDevice] = []
    @Published var selectedDevice = ""
    @Published var automaticStart = UserDefaults.standard.object(forKey: "automaticStart") as? Bool ?? true {
        didSet { UserDefaults.standard.set(automaticStart, forKey: "automaticStart"); if !automaticStart { engine.cancelAutomaticStart() } }
    }
    private let cameraUse = CameraUseMonitor()
    @Published var compact = UserDefaults.standard.bool(forKey: "compactPanel") {
        didSet { UserDefaults.standard.set(compact, forKey: "compactPanel") }
    }
    private var observers: [NSObjectProtocol] = []

    init() {
        engine.onState = { [weak self] in self?.state = $0 }
        engine.onFrame = { [weak self] output, input in self?.output.frame = output; self?.input.frame = input }
        engine.onCaptureStalled = { [weak self] in self?.refreshDevices(recovering: true) }
        refreshDevices()
        cameraUse.onStart = { [weak self] timestamp in
            guard let self, VirtualCamera.findDevice()?.uid == VirtualCamera.obsDeviceID else { return }
            self.engine.setConsuming(true)
            if self.automaticStart { self.engine.live(deviceID: self.selectedDevice, triggeredAt: timestamp) }
        }
        cameraUse.onStop = { [weak self] timestamp in
            guard let self, VirtualCamera.findDevice()?.uid == VirtualCamera.obsDeviceID else { return }
            self.engine.setConsuming(false)
            if self.automaticStart { self.engine.stop(triggeredAt: timestamp) }
        }
        cameraUse.onFailure = { [weak self] message in
            self?.engine.queue.async { [weak self] in self?.engine.fail(message) }
        }
        do { try cameraUse.start() }
        catch { engine.queue.async { self.engine.fail("Could not watch for camera use: \(error.localizedDescription)") } }
        for notification in [AVCaptureDevice.wasConnectedNotification, AVCaptureDevice.wasDisconnectedNotification] {
            observers.append(NotificationCenter.default.addObserver(forName: notification, object: nil, queue: .main) { [weak self] _ in self?.refreshDevices() })
        }
    }
    deinit { for observer in observers { NotificationCenter.default.removeObserver(observer) } }
    func stopAutomaticStart() { cameraUse.stop() }
    func previewLoop(_ url: URL) {
        if showLibrary {
            pendingPreview = url
            showLibrary = false
        } else { loopPlayer.show(url) }
    }
    static func cameras() -> [AVCaptureDevice] {
        AVCaptureDevice.DiscoverySession(deviceTypes: [.builtInWideAngleCamera, .external, .continuityCamera], mediaType: .video, position: .unspecified)
            .devices.filter { $0.isConnected && !$0.isSuspended && !VirtualCamera.isOutputDevice($0.uniqueID) }
    }
    func refreshDevices(recovering: Bool = false) {
        let available = Self.cameras()
        guard recovering || available.map(\.uniqueID) != devices.map(\.uniqueID) else { return }
        devices = available
        let preferred = devices.first { $0.deviceType == .external && $0.transportType != kAudioDeviceTransportTypeVirtual }
            ?? devices.first { $0.deviceType == .builtInWideAngleCamera }
            ?? devices.first { $0.uniqueID == selectedDevice }
            ?? devices.first
        guard recovering || selectedDevice != preferred?.uniqueID else { return }
        selectedDevice = preferred?.uniqueID ?? ""
        if let preferred { engine.switchLiveInput(to: preferred) }
    }
    func openMovie() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.movie]; panel.allowsMultipleSelection = false
        panel.canChooseFiles = true; panel.canChooseDirectories = false
        panel.prompt = "Play video"
        panel.begin { [weak self] result in
            if result == .OK, let url = panel.url { self?.engine.play(url) }
        }
    }
}

final class VideoView: NSView {
    let display = AVSampleBufferDisplayLayer()
    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true; layer?.backgroundColor = NSColor.black.cgColor
        layer?.masksToBounds = true; display.videoGravity = .resizeAspect
        layer?.addSublayer(display)
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
    override func layout() { super.layout(); CATransaction.begin(); CATransaction.setDisableActions(true); display.frame = bounds; CATransaction.commit() }
    func show(_ buffer: CVPixelBuffer?) {
        let renderer = display.sampleBufferRenderer
        guard let buffer else { renderer.flush(removingDisplayedImage: true); return }
        guard let sample = try? CameraVideo.sample(buffer, at: CMClockGetTime(CMClockGetHostTimeClock())) else { return }
        if let attachments = CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: true) as? [NSMutableDictionary] {
            attachments.first?[kCMSampleAttachmentKey_DisplayImmediately] = true
        }
        if renderer.status == .failed { renderer.flush() }
        if renderer.isReadyForMoreMediaData { renderer.enqueue(sample) }
    }
}

struct VideoPreview: NSViewRepresentable {
    @ObservedObject var feed: PreviewFeed
    func makeNSView(context: Context) -> VideoView { VideoView(frame: .zero) }
    func updateNSView(_ view: VideoView, context: Context) { view.show(feed.frame) }
}

struct CameraPanel: View {
    @ObservedObject var store: CameraStore
    let toggleCompact: () -> Void
    @State private var showSetup = false
    @State private var showSettings = false
    private var active: Bool { store.state.mode != "off" }
    private var status: String { store.state.frozen ? "FROZEN" : store.state.mode == "video" ? (store.state.looping ? "LOOPING" : "PLAYING") : active ? "LIVE" : "STANDBY" }
    private var statusColor: Color { store.state.frozen ? .orange : active ? .mint : .secondary }

    var body: some View {
        fullPanel
        .tint(CameraDesign.accent)
        .onDrop(of: [.fileURL], isTargeted: nil) { providers in
            guard let provider = providers.first else { return false }
            _ = provider.loadObject(ofClass: URL.self) { url, _ in
                if let url { store.engine.play(url) }
            }
            return true
        }
        .alert("Hey Camera", isPresented: Binding(get: { store.state.error != nil }, set: { if !$0 { store.engine.clearError() } })) {
            Button("OK", role: .cancel) { store.engine.clearError() }
        } message: { Text(store.state.error ?? "") }
        .sheet(isPresented: $store.showLibrary, onDismiss: {
            if let url = store.pendingPreview {
                store.pendingPreview = nil
                store.loopPlayer.show(url)
            }
        }) { SavedLoopsView(store: store) }
        .sheet(isPresented: $showSetup) {
            VStack(alignment: .leading, spacing: 16) {
                Label("Use Hey Camera in calls", systemImage: "video.badge.checkmark").font(.title2.weight(.semibold))
                Text("Install OBS Studio, open it once, and enable its camera extension in System Settings → General → Login Items & Extensions → Camera Extensions. Then quit OBS.")
                Text("Go live here, then choose OBS Virtual Camera in your calling app. Keep OBS’s virtual camera stopped while Hey Camera uses it.").foregroundStyle(.secondary)
                Button("Done") { showSetup = false }.buttonStyle(.glassProminent).frame(maxWidth: .infinity, alignment: .trailing)
            }.padding(28).frame(width: 420)
        }
    }

    private var fullPanel: some View {
        VStack(spacing: 20) {
            header
            HStack(alignment: .top, spacing: 20) {
                GeometryReader { geometry in
                    VStack(spacing: 14) {
                        outputPreview.frame(height: min(geometry.size.width * 9 / 16,
                            max(180, geometry.size.height - (store.state.mode == "video" ? 108 : 48))))
                        transport
                        if store.state.mode == "video" { playback }
                    }.frame(maxWidth: .infinity, alignment: .top)
                }
                sidebar.frame(width: 218)
            }
            footer
        }
        .padding(24).padding(.top, 2)
        .frame(minWidth: 900, minHeight: 595)
    }

    private var header: some View {

        HStack(spacing: 12) {
            Image(systemName: "camera.aperture").font(.system(size: 29, weight: .light)).foregroundStyle(CameraDesign.accent)
            VStack(alignment: .leading, spacing: 3) {
                Text("Hey Camera").font(.system(size: 23, weight: .semibold))
                Text("Your camera. On your terms.").font(.system(size: 12)).foregroundStyle(.secondary)
            }
            Spacer()
            Button(action: toggleCompact) {
                Label("Compact", systemImage: "arrow.down.right.and.arrow.up.left")
            }.buttonStyle(.glass)
                .help("Hide previews and keep essential controls (Hyper+B)")
            Button { showSettings.toggle() } label: { Image(systemName: "gearshape").frame(width: 22, height: 22) }
                .buttonStyle(.glass).help("Settings").accessibilityLabel("Settings")
                .popover(isPresented: $showSettings) {
                    VStack(alignment: .leading, spacing: 14) {
                        Toggle("Follow OBS camera use", isOn: $store.automaticStart)
                        Text("Starts live when an app opens OBS Virtual Camera and disables after the last viewer stops. A new viewer keeps your frozen frame or loop as it is.")
                            .font(.caption).foregroundStyle(.secondary)
                        Divider()
                        Text("Background blur").font(.headline)
                        Picker("Background blur", selection: Binding(get: { store.state.blur }, set: { store.engine.setBlur($0) })) {
                            ForEach(BlurLevel.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                        }.pickerStyle(.segmented).labelsHidden()
                        Text("Applied to live camera and imported videos. Saved takes keep their recorded appearance.")
                            .font(.caption).foregroundStyle(.secondary)
                        if store.state.frozen { Text("Changes apply when you resume.").font(.caption).foregroundStyle(.secondary) }
                        Divider()
                        Text("Global shortcuts").font(.headline)
                        ForEach(CameraShortcut.allCases, id: \.self) { shortcut in
                            HStack {
                                Text(shortcut.title)
                                Spacer()
                                Text("Hyper+\(shortcut.key)").foregroundStyle(.secondary).monospaced()
                            }.font(.caption)
                        }
                        Text("Hyper = Control + Command + Option + Shift")
                            .font(.system(size: 10)).foregroundStyle(.secondary)
                    }.padding(20).frame(width: 310)
                }
            HStack(spacing: 7) {
                Circle().fill(statusColor).frame(width: 6, height: 6)
                Text(status).font(.system(size: 10, weight: .semibold, design: .monospaced)).tracking(1.2)
            }.padding(.horizontal, 13).padding(.vertical, 9).glassEffect(.regular, in: .capsule)
        }
    }

    private var outputPreview: some View {
        Color.clear.overlay {
            ZStack {
                RoundedRectangle(cornerRadius: 18).fill(Color(nsColor: NSColor(srgbRed: 0.055, green: 0.065, blue: 0.09, alpha: 1)))
                if active {
                    VideoPreview(feed: store.output)
                } else {
                    VStack(spacing: 13) {
                        Image(systemName: "video").font(.system(size: 43, weight: .ultraLight)).foregroundStyle(.white.opacity(0.65))
                        Text("A little more control.").font(.system(size: 21, weight: .medium)).foregroundStyle(.white.opacity(0.9))
                        Text("Go live or drop a video here.").font(.system(size: 13)).foregroundStyle(.white.opacity(0.45))
                    }
                }
                VStack {
                    HStack {
                        Label("OUTPUT", systemImage: "viewfinder").font(.system(size: 9, weight: .semibold)).tracking(1.5)
                        Spacer()
                        if store.state.recording {
                            Label(clock(store.state.elapsed), systemImage: "record.circle.fill").foregroundStyle(.red).monospacedDigit()
                        }
                    }.foregroundStyle(.white.opacity(0.8))
                    Spacer()
                    HStack {
                        Text(active ? store.state.sourceName : "Camera is off").lineLimit(1)
                        Spacer()
                        Text("720p · 30 fps").monospacedDigit()
                    }.font(.system(size: 10)).foregroundStyle(.white.opacity(0.6))
                }.padding(17).background(alignment: .bottom) {
                    LinearGradient(colors: [.clear, .black.opacity(0.5)], startPoint: .center, endPoint: .bottom)
                }.allowsHitTesting(false)
                if store.state.frozen {
                    Label("Frozen", systemImage: "pause.fill").font(.system(size: 13, weight: .medium))
                        .padding(.horizontal, 15).padding(.vertical, 9).glassEffect(.regular, in: .capsule)
                }
            }
        }
        .clipShape(RoundedRectangle(cornerRadius: 18))
        .overlay(RoundedRectangle(cornerRadius: 18).strokeBorder(.white.opacity(0.08)))
        .accessibilityElement(children: .ignore).accessibilityLabel("Output preview. \(status.lowercased()). \(store.state.sourceName)")
    }

    private var transport: some View {
        HStack(spacing: 10) {
            Button { store.engine.freeze() } label: {
                Label(store.state.frozen ? "Resume" : "Freeze", systemImage: store.state.frozen ? "play.fill" : "pause.fill")
                    .frame(minWidth: 110)
            }.buttonStyle(.glassProminent).disabled(!active).keyboardShortcut(" ", modifiers: [])
                .help("Freeze or resume · Hyper+F")
            if store.state.frozen, store.state.mode == "live" {
                Text("Resume blends back to live.").font(.system(size: 11)).foregroundStyle(.secondary)
            }
            Spacer(minLength: 0)
            if store.state.mode == "video" {
                Button { store.engine.stop() } label: {
                    Label(store.state.looping ? "Stop loop" : "Stop video", systemImage: "stop.fill")
                }.buttonStyle(.glass).help("Stop playback and send a black screen")
            }
        }.controlSize(.large)
    }

    private var sidebar: some View {
        VStack(alignment: .leading, spacing: 14) {
            VStack(alignment: .leading, spacing: 9) {
                sectionLabel("SOURCE")
                Picker("Camera", selection: Binding(get: { store.selectedDevice }, set: { id in
                    store.selectedDevice = id
                    if store.state.mode == "live" { store.engine.live(deviceID: id) }
                })) {
                    if store.devices.isEmpty { Text("No cameras connected").tag("") }
                    ForEach(store.devices, id: \.uniqueID) { Text($0.localizedName).tag($0.uniqueID) }
                }.labelsHidden().frame(maxWidth: .infinity).accessibilityLabel("Camera source")
                Button { if active { store.engine.stop() } else { store.engine.live(deviceID: store.selectedDevice) } } label: {
                    Label(active ? "Disable" : "Go live", systemImage: active ? "video.slash.fill" : "video.fill").frame(maxWidth: .infinity)
                }.buttonStyle(.glass).disabled(!active && store.selectedDevice.isEmpty).controlSize(.large)
                Button { store.openMovie() } label: {
                    Label("Open video…", systemImage: "play.rectangle").frame(maxWidth: .infinity)
                }.buttonStyle(.glass).controlSize(.large).keyboardShortcut("o", modifiers: .command)
            }
            Divider().opacity(0.6)
            VStack(alignment: .leading, spacing: 10) {
                sectionLabel(store.state.recording ? "RECORDING LIVE CAMERA" : "NEW TAKE")
                if store.state.recording {
                    Label(clock(store.state.elapsed), systemImage: "record.circle.fill")
                        .font(.system(size: 19, weight: .medium, design: .monospaced)).foregroundStyle(.red)
                    Text(store.state.frozen ? "Recording the frozen frame · Resume to capture movement." : store.state.sourceName)
                        .font(.system(size: 11)).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                    Button { store.engine.recordAndLoop() } label: {
                        Label("Finish & loop", systemImage: "repeat").frame(maxWidth: .infinity)
                    }.buttonStyle(.glassProminent).controlSize(.large)
                    Button("Save without looping") { store.engine.record() }.buttonStyle(.link)
                        .font(.system(size: 11)).keyboardShortcut("r", modifiers: .command)
                } else if store.state.saving {
                    ProgressView("Preparing your recording…").controlSize(.small).font(.caption)
                } else {
                    if store.state.mode == "video" {
                        Button { store.engine.live(deviceID: store.selectedDevice) } label: {
                            Label("Back to live to record", systemImage: "video.fill").frame(maxWidth: .infinity)
                        }.buttonStyle(.glass).disabled(store.selectedDevice.isEmpty).controlSize(.large)
                        Text("New takes record your live camera. Returning live also changes what your call sees.")
                            .font(.system(size: 11)).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                    } else {
                        Button { store.engine.record() } label: {
                            Label("Record live camera", systemImage: "record.circle").frame(maxWidth: .infinity)
                        }.buttonStyle(.glass).disabled(store.state.mode != "live" || store.state.frozen || store.state.preparing)
                            .controlSize(.large).keyboardShortcut("r", modifiers: .command)
                        Text(store.state.frozen ? "Resume before recording a new take." : active ? "Capture 15–30 seconds of relaxed movement for a more natural loop." : "Go live to record a new take.")
                            .font(.system(size: 11)).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                    }
                }
            }.padding(14).background(CameraDesign.accent.opacity(0.07), in: RoundedRectangle(cornerRadius: 14))
            Button { store.showLibrary = true } label: {
                Label("Saved loops…", systemImage: "square.stack").frame(maxWidth: .infinity)
            }.buttonStyle(.glass).controlSize(.large)
            if store.state.preparing {
                HStack {
                    ProgressView().controlSize(.small)
                    Text("Finding a smooth join…").font(.caption)
                    Spacer(minLength: 0)
                    Button("Cancel") { store.engine.cancelPreparation() }.buttonStyle(.link).font(.caption)
                }
            }
            if store.state.mode == "live" {
                VStack(alignment: .leading, spacing: 8) {
                    sectionLabel("LIVE INPUT")
                    VideoPreview(feed: store.input).frame(height: 112)
                        .clipShape(RoundedRectangle(cornerRadius: 10)).accessibilityLabel("Live input preview")
                }
            }
        }
    }

    private var playback: some View {
        VStack(spacing: 9) {
            ProgressView(value: store.state.position, total: max(store.state.duration, 0.01)).tint(CameraDesign.accent)
            HStack {
                Button { store.engine.rewind() } label: { Image(systemName: "backward.end.fill") }
                    .buttonStyle(.plain).help("Restart video").accessibilityLabel("Restart video")
                Label(store.state.frozen ? "Paused" : store.state.looping ? "Looping" : "Playing",
                      systemImage: store.state.frozen ? "pause" : store.state.looping ? "repeat" : "play")
                    .foregroundStyle(CameraDesign.accent)
                Text("\(clock(store.state.position)) / \(clock(store.state.duration))").monospacedDigit().foregroundStyle(.secondary)
                Spacer()
                Toggle("Loop", isOn: Binding(get: { store.state.looping }, set: { store.engine.setLoop($0) })).toggleStyle(.switch).controlSize(.mini)
            }.font(.system(size: 11))
        }
    }

    private var footer: some View {
        HStack(spacing: 7) {
            Image(systemName: store.state.connected ? "checkmark.circle.fill" : "info.circle")
                .foregroundStyle(store.state.connected ? .mint : .secondary)
            Text(store.state.connected
                 ? (active ? "Choose \(store.state.cameraName) in your calling app." : "Black output · \(store.state.cameraName)")
                 : "Preview only · Virtual camera is not connected")
                .font(.system(size: 11)).foregroundStyle(.secondary)
            if !store.state.connected { Button("Setup") { showSetup = true }.buttonStyle(.link).font(.system(size: 11)) }
            Spacer()
            Text("Video only · No microphone").font(.system(size: 10)).foregroundStyle(.tertiary)
        }.padding(.top, 1)
    }
    private func sectionLabel(_ text: String) -> some View {
        Text(text).font(.system(size: 9, weight: .semibold)).tracking(1.5).foregroundStyle(.secondary)
    }
    private func clock(_ seconds: Double) -> String {
        let value = max(0, Int(seconds))
        return String(format: "%d:%02d", value / 60, value % 60)
    }
}

struct SavedLoopsView: View {
    @ObservedObject var store: CameraStore
    @Environment(\.dismiss) private var dismiss
    @State private var recordings: [URL] = []
    @ObservedObject private var loopify: LoopifyStore
    init(store: CameraStore) { self.store = store; self.loopify = store.loopify }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack {
                Text("Saved loops").font(.title2.weight(.semibold))
                Spacer()
                Button("Done") { dismiss() }.buttonStyle(.glass)
            }
            Text("Preview repeats a take without changing your camera. Use in camera sends it to your call.")
                .font(.callout).foregroundStyle(.secondary)
            Text("Loopify connects the end to the beginning on this Mac. Your original stays intact; the finished loop is saved separately.")
                .font(.caption).foregroundStyle(.secondary)
            if recordings.isEmpty {
                ContentUnavailableView("No saved takes yet", systemImage: "record.circle", description: Text("Go live and record a take to keep it here."))
            } else {
                ScrollView {
                    LazyVStack(spacing: 10) {
                        ForEach(recordings, id: \.self) { url in
                            SavedLoopRow(url: url, current: store.state.sourceURL == url, loopify: loopify, preview: { store.previewLoop(url) }) {
                                store.engine.play(url, loop: true); dismiss()
                            }
                        }
                    }
                }
            }
            Button("Open recordings folder") { NSWorkspace.shared.open(RecordedLoops.directory) }
                .buttonStyle(.link).font(.caption)
        }.padding(24).frame(width: 800, height: 540).tint(CameraDesign.accent)
            .onAppear { recordings = RecordedLoops.recordings() }
            .onChange(of: store.state.lastRecording) { recordings = RecordedLoops.recordings() }
            .onChange(of: loopify.completed) { recordings = RecordedLoops.recordings() }
            .alert("Could not loopify", isPresented: Binding(get: { loopify.error != nil }, set: { if !$0 { loopify.error = nil } })) {
                Button("OK") { loopify.error = nil }
            } message: { Text(loopify.error ?? "") }
    }
}

private struct SavedLoopRow: View {
    let url: URL
    let current: Bool
    @ObservedObject var loopify: LoopifyStore
    let preview: () -> Void
    let play: () -> Void
    @State private var thumbnail: CGImage?
    @State private var duration: Double?
    @State private var failed = false
    @State private var loopified = false
    @State private var needsUpdate = false

    var body: some View {
        HStack(spacing: 14) {
            Button(action: preview) { ZStack {
                Color.black
                if let thumbnail { Image(decorative: thumbnail, scale: 1).resizable().scaledToFit() }
                else { Image(systemName: "film").foregroundStyle(.secondary) }
            }.frame(width: 112, height: 63).clipShape(RoundedRectangle(cornerRadius: 8)) }
                .buttonStyle(.plain).disabled(failed || duration == nil)
                .help("Preview this video on repeat").accessibilityLabel("Preview \(url.lastPathComponent)")
            VStack(alignment: .leading, spacing: 5) {
                Text(url.deletingPathExtension().lastPathComponent).font(.system(size: 12, weight: .medium)).lineLimit(1)
                Text(failed ? "Could not read this take" : duration.map { "\(Int($0 / 60)):\(String(format: "%02d", Int($0) % 60))\(current ? " · Playing" : "")" } ?? "Loading…")
                    .font(.caption).foregroundStyle(.secondary)
                if loopified { Label("Loopified", systemImage: "checkmark.circle.fill").font(.caption).foregroundStyle(CameraDesign.accent) }
                if loopify.source == url { Text(loopify.phase).font(.caption).foregroundStyle(.secondary) }
            }
            Spacer(minLength: 0)
            if loopify.source == url {
                ProgressView().controlSize(.small)
                Button("Cancel") { loopify.cancel() }.buttonStyle(.glass)
            } else if !loopified || needsUpdate {
                Button(needsUpdate ? "Update loop" : "Loopify") { loopify.start(url) }.buttonStyle(.glass)
                    .disabled(failed || duration == nil || (duration ?? 0) < 2 || loopify.source != nil)
            }
            Button(action: preview) { Label("Preview", systemImage: "play.fill") }.buttonStyle(.glass).disabled(failed || duration == nil)
            Button(action: play) { Image(systemName: "video.fill") }.buttonStyle(.glass).disabled(failed || duration == nil)
                .help("Use in camera — replaces your call's video").accessibilityLabel("Use in camera")
            Button { NSWorkspace.shared.activateFileViewerSelecting([url]) } label: { Image(systemName: "folder") }
                .buttonStyle(.plain).help("Show in Finder").accessibilityLabel("Show \(url.lastPathComponent) in Finder")
        }.padding(10).background(CameraDesign.accent.opacity(current ? 0.1 : 0.04), in: RoundedRectangle(cornerRadius: 12))
            .task(id: [url, loopify.completed]) {
                do {
                    let asset = AVURLAsset(url: url)
                    let method = try await LoopifiedVideo.generator(asset)
                    loopified = method != nil
                    needsUpdate = loopified && method != LoopifiedVideo.currentGenerator
                    let seconds = try await asset.load(.duration).seconds
                    guard seconds.isFinite, seconds > 0 else { throw CameraError("Empty take") }
                    let generator = AVAssetImageGenerator(asset: asset)
                    generator.appliesPreferredTrackTransform = true; generator.maximumSize = CGSize(width: 224, height: 126)
                    let image = try await generator.image(at: .zero).image
                    try Task.checkCancellation()
                    duration = seconds; thumbnail = image
                } catch { if !Task.isCancelled { failed = true } }
            }
    }
}
