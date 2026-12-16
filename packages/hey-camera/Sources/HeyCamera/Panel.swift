import AppKit
import AVFoundation
import CameraCore
import SwiftUI
import UniformTypeIdentifiers

enum CameraDesign {
    static let accent = Color(nsColor: NSColor(name: nil) { appearance in
        appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
            ? NSColor(srgbRed: 0.63, green: 0.69, blue: 1, alpha: 1)
            : NSColor(srgbRed: 0.275, green: 0.333, blue: 0.71, alpha: 1)
    })
}

final class PreviewFeed: ObservableObject {
    @Published var frame: CVPixelBuffer?
}

final class CameraStore: ObservableObject {
    let engine = CameraEngine()
    let output = PreviewFeed(), input = PreviewFeed()
    @Published var state = CameraState()
    @Published var devices: [AVCaptureDevice] = []
    @Published var selectedDevice = ""
    private var observers: [NSObjectProtocol] = []

    init() {
        engine.onState = { [weak self] in self?.state = $0 }
        engine.onFrame = { [weak self] output, input in self?.output.frame = output; self?.input.frame = input }
        refreshDevices()
        for notification in [AVCaptureDevice.wasConnectedNotification, AVCaptureDevice.wasDisconnectedNotification] {
            observers.append(NotificationCenter.default.addObserver(forName: notification, object: nil, queue: .main) { [weak self] _ in self?.refreshDevices() })
        }
    }
    deinit { for observer in observers { NotificationCenter.default.removeObserver(observer) } }
    static func cameras() -> [AVCaptureDevice] {
        AVCaptureDevice.DiscoverySession(deviceTypes: [.builtInWideAngleCamera, .external, .continuityCamera], mediaType: .video, position: .unspecified)
            .devices.filter { !VirtualCamera.isOutputDevice($0.uniqueID) }
    }
    func refreshDevices() {
        devices = Self.cameras()
        if !devices.contains(where: { $0.uniqueID == selectedDevice }) { selectedDevice = devices.first?.uniqueID ?? "" }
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
    @State private var showSetup = false
    private var active: Bool { store.state.mode != "off" }
    private var status: String { store.state.frozen ? "FROZEN" : store.state.mode == "video" ? (store.state.looping ? "LOOPING" : "PLAYING") : active ? "LIVE" : "STANDBY" }
    private var statusColor: Color { store.state.frozen ? .orange : active ? .mint : .secondary }

    var body: some View {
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
        .sheet(isPresented: $showSetup) {
            VStack(alignment: .leading, spacing: 16) {
                Label("Use Hey Camera in calls", systemImage: "video.badge.checkmark").font(.title2.weight(.semibold))
                Text("Install OBS Studio, open it once, and enable its camera extension in System Settings → General → Login Items & Extensions → Camera Extensions. Then quit OBS.")
                Text("Go live here, then choose OBS Virtual Camera in your calling app. Keep OBS’s virtual camera stopped while Hey Camera uses it.").foregroundStyle(.secondary)
                Button("Done") { showSetup = false }.buttonStyle(.glassProminent).frame(maxWidth: .infinity, alignment: .trailing)
            }.padding(28).frame(width: 420)
        }
    }

    private var header: some View {
        HStack(spacing: 12) {
            Image(systemName: "camera.aperture").font(.system(size: 29, weight: .light)).foregroundStyle(CameraDesign.accent)
            VStack(alignment: .leading, spacing: 3) {
                Text("Hey Camera").font(.system(size: 23, weight: .semibold))
                Text("Your camera. On your terms.").font(.system(size: 12)).foregroundStyle(.secondary)
            }
            Spacer()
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
                .help("Space to freeze or resume")
            if store.state.frozen, store.state.mode == "live" {
                Text("Resume blends back to live.").font(.system(size: 11)).foregroundStyle(.secondary)
            }
            Spacer(minLength: 0)
            Button { store.engine.stop() } label: { Image(systemName: "stop.fill").frame(width: 20) }
                .buttonStyle(.glass).disabled(!active).help("Turn camera off").accessibilityLabel("Turn camera off")
        }.controlSize(.large)
    }

    private var sidebar: some View {
        VStack(alignment: .leading, spacing: 14) {
            VStack(alignment: .leading, spacing: 9) {
                sectionLabel("SOURCE")
                Picker("Camera", selection: $store.selectedDevice) {
                    if store.devices.isEmpty { Text("No cameras connected").tag("") }
                    ForEach(store.devices, id: \.uniqueID) { Text($0.localizedName).tag($0.uniqueID) }
                }.labelsHidden().frame(maxWidth: .infinity).accessibilityLabel("Camera source")
                Button { store.engine.live(deviceID: store.selectedDevice) } label: {
                    Label(store.state.mode == "video" ? "Back to live" : "Go live", systemImage: "video.fill").frame(maxWidth: .infinity)
                }.buttonStyle(.glass).disabled(store.selectedDevice.isEmpty).controlSize(.large)
                Button { store.openMovie() } label: {
                    Label("Open video…", systemImage: "play.rectangle").frame(maxWidth: .infinity)
                }.buttonStyle(.glass).controlSize(.large).keyboardShortcut("o", modifiers: .command)
            }
            Divider().opacity(0.6)
            VStack(alignment: .leading, spacing: 9) {
                sectionLabel("BACKGROUND BLUR")
                Picker("Background blur", selection: Binding(get: { store.state.blur }, set: { store.engine.setBlur($0) })) {
                    ForEach(BlurLevel.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                }.pickerStyle(.segmented).labelsHidden().accessibilityLabel("Background blur level")
                if store.state.frozen {
                    Text("Changes apply when you resume.").font(.system(size: 10)).foregroundStyle(.secondary)
                }
            }
            VStack(alignment: .leading, spacing: 10) {
                sectionLabel(store.state.recording ? "RECORDING" : "MAKE A LOOP")
                if store.state.recording {
                    Label(clock(store.state.elapsed), systemImage: "record.circle.fill")
                        .font(.system(size: 19, weight: .medium, design: .monospaced)).foregroundStyle(.red)
                    Button { store.engine.recordAndLoop() } label: {
                        Label("Finish & loop", systemImage: "repeat").frame(maxWidth: .infinity)
                    }.buttonStyle(.glassProminent).controlSize(.large)
                    Button("Save without looping") { store.engine.record() }.buttonStyle(.link)
                        .font(.system(size: 11)).keyboardShortcut("r", modifiers: .command)
                } else if store.state.saving {
                    ProgressView("Preparing your recording…").controlSize(.small).font(.caption)
                } else {
                    Button { store.engine.record() } label: {
                        Label("Record a loop", systemImage: "record.circle").frame(maxWidth: .infinity)
                    }.buttonStyle(.glass).disabled(!active).controlSize(.large).keyboardShortcut("r", modifiers: .command)
                    Text(active ? "Record a moment, then play it on repeat." : "Go live or open a video to record.")
                        .font(.system(size: 11)).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                    if let url = store.state.lastRecording {
                        Divider().opacity(0.5)
                        HStack {
                            Button { store.engine.setLoop(true); store.engine.play(url) } label: {
                                Label("Last recording", systemImage: "play.fill")
                            }.buttonStyle(.link)
                            Spacer()
                            Button { NSWorkspace.shared.activateFileViewerSelecting([url]) } label: { Image(systemName: "folder") }
                                .buttonStyle(.plain).help("Show recording in Finder").accessibilityLabel("Show recording in Finder")
                        }.font(.system(size: 11))
                    }
                }
            }.padding(14).background(CameraDesign.accent.opacity(0.07), in: RoundedRectangle(cornerRadius: 14))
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
