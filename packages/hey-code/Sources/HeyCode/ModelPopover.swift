import AppKit
import SwiftUI

struct ModelPopover: NSViewRepresentable {
    @Binding var presented: Bool
    let model: ConversationModel
    let effortFocusRequest: Int
    let restoreFocus: () -> Void

    func makeNSView(context: Context) -> Anchor { Anchor() }
    func updateNSView(_ anchor: Anchor, context: Context) {
        anchor.dismissed = { keyboard in
            if presented { presented = false }
            if keyboard { restoreFocus() }
        }
        if presented { anchor.show(model: model, effortFocusRequest: effortFocusRequest) }
        else { anchor.close(keyboard: false) }
    }
    static func dismantleNSView(_ anchor: Anchor, coordinator: ()) { anchor.dismissed = nil; anchor.close(keyboard: false) }

    final class Anchor: NSView {
        var dismissed: ((Bool) -> Void)?
        private var panel: Panel?
        private var monitor: Any?
        private var pickerSize = NSSize(width: 554, height: 348)
        override func hitTest(_ point: NSPoint) -> NSView? { nil }
        override func layout() { super.layout(); position() }
        override func viewDidChangeEffectiveAppearance() { super.viewDidChangeEffectiveAppearance(); panel?.appearance = window?.effectiveAppearance }
        override func viewDidMoveToWindow() { super.viewDidMoveToWindow(); if window == nil { close(keyboard: false) } }
        func show(model: ConversationModel, effortFocusRequest: Int) {
            guard model.canChooseProvider || model.canChooseModel else { close(keyboard: false); return }
            let native = model.usesNativeModelCatalog
            let providerOnly = !native && model.canChooseProvider && !model.canChooseModel
            pickerSize = native ? NSSize(width: 362, height: 348) : providerOnly ? NSSize(width: 288, height: 128) : NSSize(width: 554, height: 348)
            if native, let controller = panel?.contentViewController as? NSHostingController<NativeModelOptionsPicker> {
                controller.rootView = NativeModelOptionsPicker(model: model)
                position(); return
            }
            if providerOnly, let controller = panel?.contentViewController as? NSHostingController<ProviderOptionsPicker> {
                controller.rootView = ProviderOptionsPicker(model: model) { [weak self] in self?.close(keyboard: true) }
                position(); return
            }
            if !native && !providerOnly, let controller = panel?.contentViewController as? NSHostingController<ModelOptionsPicker> {
                controller.rootView = ModelOptionsPicker(model: model, effortFocusRequest: effortFocusRequest)
                position(); return
            }
            guard let window else { return }
            let existing = self.panel
            let panel = existing ?? Panel(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
            panel.isReleasedWhenClosed = false; panel.isOpaque = false; panel.backgroundColor = .clear
            panel.hasShadow = true; panel.hidesOnDeactivate = false; panel.animationBehavior = .none
            panel.dismiss = { [weak self] keyboard in self?.close(keyboard: keyboard) }
            panel.appearance = window.effectiveAppearance
            let controller: NSViewController
            if native {
                let host = NSHostingController(rootView: NativeModelOptionsPicker(model: model))
                host.sizingOptions = []; controller = host
            } else if providerOnly {
                let host = NSHostingController(rootView: ProviderOptionsPicker(model: model) { [weak self] in self?.close(keyboard: true) })
                host.sizingOptions = []; controller = host
            } else {
                let host = NSHostingController(rootView: ModelOptionsPicker(model: model, effortFocusRequest: effortFocusRequest))
                host.sizingOptions = []; controller = host
            }
            controller.view.wantsLayer = true; controller.view.layer?.cornerRadius = 8; controller.view.layer?.masksToBounds = true
            panel.contentViewController = controller; self.panel = panel
            if existing != nil { position(); return }
            window.addChildWindow(panel, ordered: .above)
            position()
            // Key-window changes revisit SwiftUI tooltip responders; finish this view update first.
            DispatchQueue.main.async { [weak self, weak panel] in
                guard let self, let panel, self.panel === panel, self.window != nil else { return }
                guard self.window?.attachedSheet == nil else { self.close(keyboard: false); return }
                panel.makeKeyAndOrderFront(nil)
            }
            monitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown, .otherMouseDown]) { [weak self] event in
                guard let self, let panel = self.panel, event.window !== panel else { return event }
                if event.window === self.window, self.bounds.contains(self.convert(event.locationInWindow, from: nil)) { return event }
                self.close(keyboard: false)
                if let window = self.window, event.window === window {
                    window.makeKey()
                    if let content = window.contentView,
                       let target = content.hitTest(content.superview?.convert(event.locationInWindow, from: nil) ?? event.locationInWindow), target.acceptsFirstResponder {
                        window.makeFirstResponder(target)
                    }
                }
                return event
            }
            NotificationCenter.default.addObserver(self, selector: #selector(position), name: NSWindow.didMoveNotification, object: window)
            NotificationCenter.default.addObserver(self, selector: #selector(position), name: NSWindow.didResizeNotification, object: window)
            NotificationCenter.default.addObserver(self, selector: #selector(parentClosed), name: NSWindow.willCloseNotification, object: window)
            NotificationCenter.default.addObserver(self, selector: #selector(parentClosed), name: NSApplication.didResignActiveNotification, object: NSApp)
        }
        @objc private func parentClosed() { close(keyboard: false) }
        @objc private func position() {
            guard let window, let panel else { return }
            let anchor = window.convertToScreen(convert(bounds, to: nil))
            guard let screen = NSScreen.screens.first(where: { $0.frame.contains(NSPoint(x: anchor.midX, y: anchor.midY)) }) ?? window.screen ?? NSScreen.main else { return }
            let limit = screen.visibleFrame.insetBy(dx: 8, dy: 8)
            let size = NSSize(width: min(pickerSize.width, limit.width), height: min(pickerSize.height, limit.height))
            let x = min(max(anchor.maxX - size.width, limit.minX), limit.maxX - size.width)
            let y = min(max(anchor.maxY + 4, limit.minY), limit.maxY - size.height)
            let frame = NSRect(origin: NSPoint(x: x, y: y), size: size)
            guard panel.frame != frame else { return }
            panel.setFrame(frame, display: true); panel.invalidateShadow()
        }
        func close(keyboard: Bool) {
            guard let panel else { return }
            self.panel = nil; panel.dismiss = nil
            if let monitor { NSEvent.removeMonitor(monitor); self.monitor = nil }
            NotificationCenter.default.removeObserver(self)
            let parent = panel.parent; parent?.removeChildWindow(panel)
            panel.close()
            if keyboard, parent?.attachedSheet == nil { parent?.makeKey() }
            dismissed?(keyboard)
        }
        deinit { if let monitor { NSEvent.removeMonitor(monitor) } }
    }

    final class Panel: NSPanel {
        var dismiss: ((Bool) -> Void)?
        private var cancellingComposition = false
        override var canBecomeKey: Bool { true }
        override var canBecomeMain: Bool { false }
        override func sendEvent(_ event: NSEvent) {
            cancellingComposition = event.type == .keyDown && event.keyCode == 53 && (firstResponder as? NSTextView)?.hasMarkedText() == true
            defer { cancellingComposition = false }
            super.sendEvent(event)
        }
        override func cancelOperation(_ sender: Any?) {
            guard !cancellingComposition, (firstResponder as? NSTextView)?.hasMarkedText() != true else { return }
            dismiss?(true)
        }
        override func resignKey() {
            super.resignKey()
            DispatchQueue.main.async { [weak self] in guard let self, !self.isKeyWindow else { return }; self.dismiss?(false) }
        }
        override func performKeyEquivalent(with event: NSEvent) -> Bool {
            if super.performKeyEquivalent(with: event) { return true }
            if event.modifierFlags.contains(.command), parent?.performKeyEquivalent(with: event) == true {
                let modelShortcut = event.modifierFlags.intersection([.command, .shift, .option, .control]) == [.command, .shift] && ["m", "e"].contains(event.charactersIgnoringModifiers?.lowercased() ?? "")
                if !modelShortcut { dismiss?(false) }
                return true
            }
            return false
        }
    }
}
