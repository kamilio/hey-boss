import AppKit
import AVFoundation
import CameraCore
import Combine
import SwiftUI

final class CameraApp: NSObject, NSApplicationDelegate, NSWindowDelegate, NSMenuDelegate {
    let store = CameraStore()
    var window: NSWindow!
    var initialMovie: URL?
    private var statusItem: NSStatusItem!
    private var pillItem: NSMenuItem!
    private var pillHidden = UserDefaults.standard.bool(forKey: "pillHidden")
    private var freezeItem: NSMenuItem!
    private var stopItem: NSMenuItem!
    private var compactItem: NSMenuItem!
    private var strip: CameraStrip!
    private var stripState: AnyCancellable?
    private var shortcuts: CameraShortcuts?
    private var quitting = false
    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.regular)
        installMenus()
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        statusItem.button?.image = NSImage(systemSymbolName: "video", accessibilityDescription: "Hey Camera")
        let statusMenu = NSMenu(); statusMenu.delegate = self; statusMenu.autoenablesItems = false
        statusMenu.addItem(withTitle: "Open Hey Camera · Hyper+P", action: #selector(showExpandedPanel), keyEquivalent: "").target = self
        pillItem = statusMenu.addItem(withTitle: "Hide Idle Icon", action: #selector(togglePill), keyEquivalent: "")
        pillItem.target = self
        freezeItem = statusMenu.addItem(withTitle: "Freeze · Hyper+F", action: #selector(toggleFreeze), keyEquivalent: ""); freezeItem.target = self
        stopItem = statusMenu.addItem(withTitle: "Disable output · Hyper+D", action: #selector(turnOff), keyEquivalent: ""); stopItem.target = self
        statusMenu.addItem(.separator())
        statusMenu.addItem(withTitle: "Quit Hey Camera", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "")
        statusItem.menu = statusMenu
        window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 980, height: 640),
            styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView], backing: .buffered, defer: false)
        window.title = "Hey Camera"; window.titleVisibility = .hidden
        window.titlebarAppearsTransparent = true; window.titlebarSeparatorStyle = .none
        window.isOpaque = false; window.backgroundColor = .clear; window.isReleasedWhenClosed = false
        window.minSize = NSSize(width: 900, height: 635)
        window.delegate = self
        window.standardWindowButton(.closeButton)?.toolTip = "Hide Camera Panel"
        window.standardWindowButton(.miniaturizeButton)?.target = self
        window.standardWindowButton(.miniaturizeButton)?.action = #selector(collapsePanel)
        window.standardWindowButton(.miniaturizeButton)?.toolTip = "Hide Camera Panel"
        let host = NSHostingView(rootView: CameraPanel(store: store, toggleCompact: { [weak self] in self?.toggleCompact() }))
        host.sizingOptions = []; host.wantsLayer = true; host.layer?.backgroundColor = NSColor.clear.cgColor
        let glass = NSGlassEffectView(); glass.style = .regular; glass.cornerRadius = 20; glass.contentView = host
        glass.frame = window.contentView!.bounds; glass.autoresizingMask = [.width, .height]
        window.contentView = glass
        window.center()
        strip = CameraStrip()
        strip.onFreeze = { [weak self] in self?.store.engine.freeze() }
        strip.onStop = { [weak self] in
            guard let self else { return }
            if self.store.state.mode == "off" { self.store.engine.live(deviceID: self.store.selectedDevice) }
            else { self.store.engine.stop() }
        }
        strip.onExpand = { [weak self] in self?.showExpandedPanel() }
        strip.onPlayLoop = { [weak self] url in self?.store.engine.play(url, loop: true) }
        strip.onPreviewLoop = { [weak self] url in self?.store.previewLoop(url) }
        strip.onShowLibrary = { [weak self] in self?.showExpandedPanel(); self?.store.showLibrary = true }
        strip.onFinish = { [weak self] in self?.store.engine.recordAndLoop() }
        strip.onCancel = { [weak self] in self?.store.engine.cancelPreparation() }
        stripState = store.$state.combineLatest(store.$selectedDevice).sink { [weak self] state, device in
            guard let self else { return }
            self.strip.update(state, cameraAvailable: !device.isEmpty)
            self.strip.updateVisibility(consuming: state.consuming, hideIdle: self.pillHidden)
        }
        showPanel()
        shortcuts = CameraShortcuts { [weak self] action in
            guard let self else { return }
            switch action {
            case .panel, .compact: self.toggleCompact()
            case .freeze: self.store.engine.freeze()
            case .disable: self.store.engine.stop()
            }
        }
        if let unavailable = shortcuts?.unavailable, !unavailable.isEmpty {
            let keys = unavailable.map { "Hyper+\($0.key)" }.joined(separator: ", ")
            store.engine.queue.async { [engine = store.engine] in
                engine.fail("Could not register \(keys). Another app may be using these shortcuts. The panel controls still work.")
            }
        }
        if let initialMovie { store.engine.play(initialMovie) }
    }
    func application(_ sender: NSApplication, openFiles filenames: [String]) {
        if let path = filenames.first {
            let url = URL(fileURLWithPath: path)
            if window == nil { initialMovie = url } else { store.engine.play(url); showExpandedPanel() }
        }
        sender.reply(toOpenOrPrint: .success)
    }
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool { showExpandedPanel(); return true }
    func windowShouldClose(_ sender: NSWindow) -> Bool { collapsePanel(); return false }
    func windowDidMiniaturize(_ notification: Notification) { collapsePanel() }
    func applicationDidHide(_ notification: Notification) {
        if !quitting { collapsePanel() }
    }
    func menuNeedsUpdate(_ menu: NSMenu) {
        pillItem.title = pillHidden ? "Show Idle Icon" : "Hide Idle Icon"
        freezeItem.title = store.state.frozen ? "Resume · Hyper+F" : "Freeze · Hyper+F"
        freezeItem.isEnabled = store.state.mode != "off"; stopItem.isEnabled = store.state.mode != "off"
    }
    @objc func showPanel() {
        if NSApp.isHidden { NSApp.unhide(nil) }
        if store.compact {
            window.orderOut(nil); NSApp.setActivationPolicy(.accessory)
        } else {
            NSApp.setActivationPolicy(.regular)
            if window.isMiniaturized { window.deminiaturize(nil) }
            window.makeKeyAndOrderFront(nil); NSApp.activate()
        }
    }
    @objc private func togglePill() {
        pillHidden.toggle()
        UserDefaults.standard.set(pillHidden, forKey: "pillHidden")
        strip.updateVisibility(consuming: store.state.consuming, hideIdle: pillHidden)
    }
    @objc func toggleCompact() {
        if window.isVisible && !window.isMiniaturized && !NSApp.isHidden { collapsePanel() }
        else { showExpandedPanel() }
    }
    @objc func showExpandedPanel() {
        store.compact = false; compactItem.state = .off
        showPanel()
    }
    @objc func collapsePanel() {
        store.compact = true; compactItem.state = .on
        showPanel()
    }
    @objc func toggleFreeze() { store.engine.freeze() }
    @objc func turnOff() { store.engine.stop() }
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        quitting = true
        stripState?.cancel(); store.stopAutomaticStart(); strip.hide()
        store.engine.shutdown { sender.reply(toApplicationShouldTerminate: true) }
        return .terminateLater
    }
    @objc func openMovie() { store.openMovie() }
    private func installMenus() {
        let bar = NSMenu()
        func menu(_ title: String) -> NSMenu {
            let item = NSMenuItem(); let menu = NSMenu(title: title); item.submenu = menu; bar.addItem(item); return menu
        }
        let app = menu("Hey Camera")
        app.addItem(withTitle: "About Hey Camera", action: #selector(NSApplication.orderFrontStandardAboutPanel(_:)), keyEquivalent: "")
        app.addItem(.separator())
        app.addItem(withTitle: "Hide Camera Panel", action: #selector(collapsePanel), keyEquivalent: "h").target = self
        app.addItem(withTitle: "Quit Hey Camera", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        let file = menu("File")
        let open = file.addItem(withTitle: "Open Video…", action: #selector(openMovie), keyEquivalent: "o"); open.target = self
        file.addItem(withTitle: "Close Window", action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w")
        let windows = menu("Window")
        compactItem = windows.addItem(withTitle: "Compact Mode · Hyper+B", action: #selector(toggleCompact), keyEquivalent: "")
        compactItem.target = self
        compactItem.state = store.compact ? .on : .off
        windows.addItem(withTitle: "Hide Camera Panel", action: #selector(collapsePanel), keyEquivalent: "m").target = self
        windows.addItem(withTitle: "Zoom", action: #selector(NSWindow.performZoom(_:)), keyEquivalent: "")
        NSApp.windowsMenu = windows; NSApp.mainMenu = bar
    }
}

let arguments = Array(CommandLine.arguments.dropFirst())
let command = arguments.first ?? "open"
switch command {
case "--help", "-h":
    print("""
    Hey Camera — a native virtual-camera control panel.

    hey-camera                         Open the control panel
    hey-camera play PATH               Play a video
    hey-camera devices                 List camera inputs
    hey-camera status                  Check virtual-camera availability
    hey-camera loopify PATH            Create a loop without changing camera output
    hey-camera verify-camera           Test the available virtual camera end to end
    hey-camera install-extension       Activate the signed camera extension
    hey-camera remove-extension        Deactivate the camera extension

    Hyper+P and Hyper+B open/close the expanded panel. Use the menu bar to hide or show the idle camera icon.
    Hyper+F freezes/resumes. Hyper+D disables output.
    Hyper = Control + Command + Option + Shift.
    Space freezes/resumes. ⌘R records/saves. ⌘O opens a video.
    Recordings: ~/Movies/Hey Camera. Video only; no audio is captured.
    """)
case "loopify":
    guard arguments.count == 2 else { fputs("Usage: hey-camera loopify PATH\n", stderr); exit(2) }
    Task {
        do {
            let output = try await LoopifyStore.process(URL(fileURLWithPath: arguments[1])) { fputs("\($0)\n", stderr) }
            print(output.path); exit(0)
        } catch { fputs("\(error.localizedDescription)\n", stderr); exit(1) }
    }
    RunLoop.main.run()
case "devices":
    for device in CameraStore.cameras() { print("\(device.uniqueID)\t\(device.localizedName)") }
case "status":
    let device = VirtualCamera.findDevice()
    print(device.map { "\($0.name) is available. Choose it in your calling app." } ?? "No virtual camera is active. Enable OBS Virtual Camera; the control panel can preview and record locally.")
    exit(device != nil ? 0 : 1)
case "install-extension", "remove-extension":
    let setup = ExtensionSetup()
    setup.run(activate: command == "install-extension")
    withExtendedLifetime(setup) { RunLoop.main.run() }
case "verify-camera":
    let check = CameraCheck()
    check.run()
    withExtendedLifetime(check) { RunLoop.main.run() }
case "open", "play":
    if command == "play", arguments.count != 2 { fputs("Usage: hey-camera play PATH\n", stderr); exit(2) }
    if let existing = NSRunningApplication.runningApplications(withBundleIdentifier: CameraVideo.appID)
        .first(where: { $0.processIdentifier != ProcessInfo.processInfo.processIdentifier }), let url = existing.bundleURL {
        if command == "play" {
            NSWorkspace.shared.open([URL(fileURLWithPath: arguments[1])], withApplicationAt: url, configuration: .init()) { _, error in
                if let error { fputs("\(error.localizedDescription)\n", stderr); exit(1) }
                exit(0)
            }
            RunLoop.main.run()
        } else { NSWorkspace.shared.open(url); exit(0) }
    }
    let app = NSApplication.shared
    let delegate = CameraApp()
    if command == "play" { delegate.initialMovie = URL(fileURLWithPath: arguments[1]) }
    app.delegate = delegate
    withExtendedLifetime(delegate) { app.run() }
default:
    fputs("Unknown command: \(command). Run hey-camera --help.\n", stderr); exit(2)
}
