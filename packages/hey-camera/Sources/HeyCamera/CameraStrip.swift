import AppKit
import AVFoundation
import CameraCore
import SwiftUI

private final class StripPanel: NSPanel {
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
}
private final class StripHostingView: NSHostingView<CameraStripContent> {
    var onContextMenu: ((NSEvent) -> Void)?
    override var isOpaque: Bool { false }
    override var mouseDownCanMoveWindow: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override func rightMouseDown(with event: NSEvent) { onContextMenu?(event) }
}

struct CameraStripContent: View {
    @State private var hoveringIcon = false
    var state: CameraState
    var cameraAvailable: Bool
    var freeze: () -> Void
    var stop: () -> Void
    var expand: () -> Void
    var savedLoops: () -> Void
    var finish: () -> Void
    var cancel: () -> Void
    private var active: Bool { state.mode != "off" }
    private var status: String { state.frozen ? "FROZEN" : state.mode == "video" ? (state.looping ? "LOOPING" : "PLAYING") : active ? "LIVE" : "STANDBY" }
    var body: some View {
        if !state.consuming {
            Button(action: expand) {
                Image(systemName: "video.fill").frame(width: 56, height: 36).contentShape(Rectangle())
            }
                .buttonStyle(.plain).font(.system(size: 12, weight: .medium))
                .allowsWindowActivationEvents()
                .foregroundStyle(state.error != nil ? Color.orange : CameraDesign.accent.opacity(hoveringIcon ? 1 : 0.75))
                .onHover { hoveringIcon = $0 }
                .animation(.easeOut(duration: 0.15), value: hoveringIcon)
                .accessibilityLabel("Show camera controls")
                .help(state.error ?? "Show camera controls · Right-click for saved loops · Hyper+B")
        } else {
        VStack(spacing: 6) {
            if state.recording {
                HStack {
                    Label("Recording live · \(Int(state.elapsed))s", systemImage: "record.circle.fill").foregroundStyle(.red).monospacedDigit()
                    Spacer()
                    Button("Finish & loop", action: finish).buttonStyle(.plain)
                }.font(.system(size: 11))
            } else if state.preparing {
                HStack {
                    ProgressView().controlSize(.mini)
                    Text("Preparing loop…")
                    Spacer()
                    Button("Cancel", action: cancel).buttonStyle(.plain)
                }.font(.system(size: 11))
            } else if state.saving {
                Text("Saving recording…").font(.system(size: 11)).foregroundStyle(.secondary)
            }
            HStack(spacing: 8) {
                HStack(spacing: 5) {
                    Circle().fill(state.frozen ? Color.orange : active ? Color(nsColor: NSColor(srgbRed: 0.086, green: 0.506, blue: 0.475, alpha: 1)) : Color.secondary).frame(width: 5, height: 5)
                    if let since = state.frozenSince {
                        Text(since, style: .timer).monospacedDigit().foregroundStyle(.orange)
                            .accessibilityLabel("Frozen duration").accessibilityValue(Text(since, style: .timer))
                    } else { Text(status).tracking(0.6) }
                }.font(.system(size: 10, weight: .semibold, design: .monospaced))
                    .frame(width: 67, alignment: .leading)
                    .help(state.frozen ? "Time since the output was frozen" : active ? state.sourceName : "Black output; waiting for camera use")
                Button(action: freeze) {
                    Image(systemName: state.frozen ? "play.fill" : "pause.fill")
                        .frame(width: 28, height: 28).foregroundStyle(active ? CameraDesign.accent : .secondary)
                }.buttonStyle(.plain).disabled(!active).accessibilityLabel(state.frozen ? "Resume" : "Freeze")
                    .help(state.frozen ? "Resume · Hyper+F" : "Freeze · Hyper+F")
                Button(action: stop) {
                    Image(systemName: active ? "stop.fill" : "video.fill").frame(width: 28, height: 28)
                }.buttonStyle(.plain).disabled(!active && !cameraAvailable)
                    .accessibilityLabel(active ? (state.mode == "video" ? "Stop loop" : "Disable") : "Go live")
                    .help(active ? "Send black output · Hyper+D" : "Start the live camera")
                Button(action: savedLoops) { Image(systemName: "square.stack").frame(width: 28, height: 28) }
                    .buttonStyle(.plain).accessibilityLabel("Saved loops").help("Play a saved loop")
                Button(action: expand) { Image(systemName: state.error == nil ? "arrow.up.left.and.arrow.down.right" : "exclamationmark.triangle") }
                    .buttonStyle(.plain).frame(width: 20, height: 28).accessibilityLabel("Expand")
                    .foregroundStyle(state.error == nil ? Color.primary : .orange)
                    .help(state.error ?? "Show previews and all controls · Hyper+B")
            }.font(.system(size: 12, weight: .medium)).controlSize(.small).allowsWindowActivationEvents()
        }.padding(.horizontal, 12).padding(.vertical, 4).tint(CameraDesign.accent)
        }
    }
}

/// A separate non-activating companion, like Hey Talk's recording and speech pills.
final class CameraStrip: NSObject, NSWindowDelegate {
    private let panel = StripPanel(contentRect: NSRect(x: 0, y: 0, width: 400, height: 84),
                                  styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
    private let root = NSView(frame: NSRect(x: 0, y: 0, width: 400, height: 84))
    private let depth = CAShapeLayer()
    private let glass = NSGlassEffectView()
    private var host: StripHostingView!
    private var geometryObserver: NSObjectProtocol?
    private var workspaceObservers: [NSObjectProtocol] = []
    private var screenObserver: NSObjectProtocol?
    private var talkFrame: NSRect?
    private var followingTalk = true
    private var positioning = false
    private var placed = false
    private var wantsVisible = false
    private var sourceURL: URL?
    private var menuTask: Task<Void, Never>?
    var onFreeze: () -> Void = {}
    var onStop: () -> Void = {}
    var onExpand: () -> Void = {}
    var onPlayLoop: (URL) -> Void = { _ in }
    var onPreviewLoop: (URL) -> Void = { _ in }
    var onShowLibrary: () -> Void = {}
    var onFinish: () -> Void = {}
    var onCancel: () -> Void = {}
    var isVisible: Bool { panel.isVisible }

    override init() {
        super.init()
        panel.title = "Hey Camera — Controls"
        panel.level = .statusBar
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]
        panel.isOpaque = false; panel.backgroundColor = .clear
        panel.hasShadow = false; panel.hidesOnDeactivate = false; panel.isReleasedWhenClosed = false
        panel.canHide = false
        panel.isMovableByWindowBackground = true; panel.delegate = self
        panel.contentView = root
        root.wantsLayer = true
        depth.fillColor = NSColor.black.withAlphaComponent(0.035).cgColor
        depth.shadowColor = NSColor.black.cgColor
        depth.shadowOpacity = 0.22; depth.shadowRadius = 6
        depth.shadowOffset = CGSize(width: 0, height: -3)
        root.layer?.addSublayer(depth)
        let container = NSGlassEffectContainerView(frame: root.bounds)
        container.autoresizingMask = [.width, .height]; container.spacing = 8
        let content = NSView(frame: root.bounds); content.autoresizingMask = [.width, .height]
        container.contentView = content; root.addSubview(container)
        glass.style = .clear; glass.cornerRadius = 18
        glass.frame = NSRect(x: 48, y: 12, width: 304, height: 36)
        content.addSubview(glass)

        update(CameraState(), cameraAvailable: false)
        geometryObserver = DistributedNotificationCenter.default().addObserver(forName: NSNotification.Name("local.hey-talk.overlay-frame"), object: nil, queue: .main) { [weak self] note in
            guard let self,
                  let pid = NSRunningApplication.runningApplications(withBundleIdentifier: "local.hey-talk").first?.processIdentifier,
                  note.object as? String == String(pid), let string = note.userInfo?["frame"] as? String else { return }
            let frame = NSRectFromString(string)
            guard frame.width > 0, frame.height > 0, frame.minX.isFinite, frame.minY.isFinite, frame.maxX.isFinite, frame.maxY.isFinite else { return }
            self.talkFrame = note.userInfo?["visible"] as? Bool == true ? frame : nil
            if self.panel.isVisible { self.position() }
        }
        screenObserver = NotificationCenter.default.addObserver(forName: NSApplication.didChangeScreenParametersNotification, object: nil, queue: .main) { [weak self] _ in
            guard let self, self.wantsVisible else { return }; self.show()
        }
        for name in [NSWorkspace.didWakeNotification, NSWorkspace.screensDidWakeNotification,
                     NSWorkspace.sessionDidBecomeActiveNotification, NSWorkspace.activeSpaceDidChangeNotification] {
            workspaceObservers.append(NSWorkspace.shared.notificationCenter.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                guard let self, self.wantsVisible else { return }; self.show()
            })
        }
        for name in [NSWorkspace.didLaunchApplicationNotification, NSWorkspace.didTerminateApplicationNotification] {
            workspaceObservers.append(NSWorkspace.shared.notificationCenter.addObserver(forName: name, object: nil, queue: .main) { [weak self] note in
                guard let self, let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication,
                      app.bundleIdentifier == "local.hey-talk" else { return }
                self.talkFrame = nil
                if self.panel.isVisible { self.position(); self.requestTalkFrame() }
            })
        }
    }

    func update(_ state: CameraState, cameraAvailable: Bool) {
        sourceURL = state.sourceURL
        let content = CameraStripContent(state: state, cameraAvailable: cameraAvailable,
            freeze: { [weak self] in self?.onFreeze() }, stop: { [weak self] in self?.onStop() },
            expand: { [weak self] in self?.onExpand() },
            savedLoops: { [weak self] in self?.showLoopMenu() },
            finish: { [weak self] in self?.onFinish() }, cancel: { [weak self] in self?.onCancel() })
        if host == nil {
            host = StripHostingView(rootView: content); host.sizingOptions = []
            host.onContextMenu = { [weak self] event in self?.showLoopMenu(event: event) }
            host.wantsLayer = true; host.layer?.backgroundColor = NSColor.clear.cgColor
            let face = StripGlassFace(); face.addSubview(host)
            host.frame = face.bounds; host.autoresizingMask = [.width, .height]
            glass.contentView = face
        } else { host.rootView = content }
        let details = state.consuming && (state.recording || state.preparing || state.saving)
        let height: CGFloat = details ? 64 : 36
        let width: CGFloat = !state.consuming ? 56 : details ? 260 : 228
        let size = NSSize(width: width + 96, height: height + 48)
        if panel.frame.size != size {
            positioning = true
            panel.setFrame(NSRect(origin: panel.frame.origin, size: size), display: true)
            glass.frame.size = NSSize(width: width, height: height)
            positioning = false
            if panel.isVisible { position() }
        }
        glass.frame.size = NSSize(width: width, height: height)
        let outline = CGPath(roundedRect: glass.frame, cornerWidth: 18, cornerHeight: 18, transform: nil)
        CATransaction.begin(); CATransaction.setDisableActions(true)
        depth.path = outline; depth.shadowPath = outline
        CATransaction.commit()
    }
    func updateVisibility(consuming: Bool, hideIdle: Bool) {
        let visible = consuming || !hideIdle
        guard visible != wantsVisible else { return }
        if visible { show() } else { hide() }
    }
    func show() { wantsVisible = true; position(); panel.orderFrontRegardless(); requestTalkFrame() }
    func hide() { wantsVisible = false; panel.orderOut(nil) }
    private func showLoopMenu(event: NSEvent? = nil) {
        menuTask?.cancel()
        menuTask = Task { @MainActor [weak self] in
            guard let self else { return }
            let menu = NSMenu(); menu.autoenablesItems = false
            menu.addItem(withTitle: "Play saved loop", action: nil, keyEquivalent: "").isEnabled = false
            let previews = NSMenu(title: "Preview loops")
            let recordings = RecordedLoops.recordings()
            if recordings.isEmpty {
                menu.addItem(withTitle: "No saved loops yet", action: nil, keyEquivalent: "").isEnabled = false
            }
            for url in recordings {
                let loopified = (try? await LoopifiedVideo.contains(AVURLAsset(url: url))) ?? false
                guard !Task.isCancelled else { return }
                let item = menu.addItem(withTitle: url.deletingPathExtension().lastPathComponent, action: #selector(playLoop(_:)), keyEquivalent: "")
                item.target = self; item.representedObject = url
                item.state = sourceURL == url ? .on : .off
                if loopified { item.badge = NSMenuItemBadge(string: "Loopified") }
                let preview = previews.addItem(withTitle: item.title, action: #selector(previewLoop(_:)), keyEquivalent: "")
                preview.target = self; preview.representedObject = url; preview.badge = item.badge
            }
            menu.addItem(.separator())
            if !recordings.isEmpty { menu.addItem(withTitle: "Preview loops", action: nil, keyEquivalent: "").submenu = previews }
            menu.addItem(withTitle: "Open saved loops…", action: #selector(showLibrary), keyEquivalent: "").target = self
            menu.addItem(withTitle: "Open recordings folder", action: #selector(openRecordings), keyEquivalent: "").target = self
            // Like Talk's nonactivating pill, dismiss when another app gets a click.
            let outsideClick = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown, .otherMouseDown]) { [weak menu] _ in menu?.cancelTracking() }
            defer { if let outsideClick { NSEvent.removeMonitor(outsideClick) } }
            if let event { NSMenu.popUpContextMenu(menu, with: event, for: host) }
            else { menu.popUp(positioning: nil, at: NSPoint(x: glass.frame.maxX - 48, y: glass.frame.maxY + 4), in: root) }
        }
    }
    @objc private func playLoop(_ item: NSMenuItem) {
        if let url = item.representedObject as? URL { onPlayLoop(url) }
    }
    @objc private func previewLoop(_ item: NSMenuItem) {
        if let url = item.representedObject as? URL { onPreviewLoop(url) }
    }
    @objc private func showLibrary() { onShowLibrary() }
    @objc private func openRecordings() {
        try? FileManager.default.createDirectory(at: RecordedLoops.directory, withIntermediateDirectories: true)
        NSWorkspace.shared.open(RecordedLoops.directory)
    }
    private func requestTalkFrame() {
        DistributedNotificationCenter.default().postNotificationName(NSNotification.Name("local.hey-talk.request-overlay-frame"), object: nil, userInfo: nil, deliverImmediately: true)
    }
    deinit {
        if let geometryObserver { DistributedNotificationCenter.default().removeObserver(geometryObserver) }
        if let screenObserver { NotificationCenter.default.removeObserver(screenObserver) }
        for observer in workspaceObservers { NSWorkspace.shared.notificationCenter.removeObserver(observer) }
    }
    func windowDidMove(_ notification: Notification) {
        if !positioning, placed { followingTalk = false }
    }
    private func position() {
        let talk = talkFrame.map { [$0] } ?? []
        let screen = (followingTalk ? talk.first : nil).flatMap { frame in NSScreen.screens.first { $0.frame.intersects(frame) } }
            ?? panel.screen ?? NSScreen.main
        guard let screen else { return }
        let visible = screen.visibleFrame
        let origin: NSPoint
        if followingTalk {
            let companions = talk.filter { $0.intersects(screen.frame) }
            let point = Self.origin(size: glass.frame.size, visible: visible, companions: companions)
            origin = NSPoint(x: point.x - glass.frame.minX, y: point.y - glass.frame.minY)
        } else {
            let frame = panel.convertToScreen(glass.frame)
            origin = NSPoint(x: min(max(frame.minX, visible.minX), visible.maxX - frame.width) - glass.frame.minX,
                             y: min(max(frame.minY, visible.minY), visible.maxY - frame.height) - glass.frame.minY)
        }
        positioning = true
        if panel.frame.origin != origin { panel.setFrameOrigin(origin) }
        placed = true; positioning = false
    }
    static func origin(size: NSSize, visible: NSRect, companions: [NSRect]) -> NSPoint {
        let gap: CGFloat = 8
        let occupied = companions.reduce(CGRect.null) { $0.union($1) }
        var point = NSPoint(x: visible.midX - size.width / 2, y: visible.minY + gap)
        if !occupied.isNull {
            point = NSPoint(x: occupied.maxX + gap, y: occupied.minY)
            if point.x + size.width > visible.maxX - gap {
                point.x = occupied.minX - gap - size.width
                if point.x < visible.minX + gap {
                    point = NSPoint(x: occupied.midX - size.width / 2, y: occupied.maxY + gap)
                }
            }
        }
        point.x = min(max(point.x, visible.minX + gap), visible.maxX - size.width - gap)
        point.y = min(max(point.y, visible.minY + gap), visible.maxY - size.height - gap)
        return point
    }
}

private final class StripGlassFace: NSView {
    private let accent = NSColor(CameraDesign.accent)
    override var isOpaque: Bool { false }
    override func draw(_ dirtyRect: NSRect) {
        let rect = bounds.insetBy(dx: 0.75, dy: 0.75)
        let radius = min(18, rect.height / 2)
        let outer = NSBezierPath(roundedRect: rect, xRadius: radius, yRadius: radius)
        NSGraphicsContext.saveGraphicsState()
        outer.addClip()
        NSGradient(starting: accent.withAlphaComponent(0.10),
                   ending: accent.withAlphaComponent(0.015))?.draw(in: rect, angle: 90)
        NSGraphicsContext.restoreGraphicsState()
        let inner = NSBezierPath(roundedRect: rect.insetBy(dx: 0.8, dy: 0.8), xRadius: radius - 0.8, yRadius: radius - 0.8)
        outer.append(inner); outer.windingRule = .evenOdd
        NSGraphicsContext.saveGraphicsState()
        outer.addClip()
        NSGradient(colorsAndLocations: (.white.withAlphaComponent(0.82), 0),
                   (accent.withAlphaComponent(0.32), 0.42),
                   (.white.withAlphaComponent(0.15), 0.62),
                   (.white.withAlphaComponent(0.92), 1))?.draw(in: rect, angle: 90)
        NSGraphicsContext.restoreGraphicsState()
    }
    override func setFrameSize(_ newSize: NSSize) { super.setFrameSize(newSize); needsDisplay = true }
    override func viewDidChangeEffectiveAppearance() { super.viewDidChangeEffectiveAppearance(); needsDisplay = true }
}
