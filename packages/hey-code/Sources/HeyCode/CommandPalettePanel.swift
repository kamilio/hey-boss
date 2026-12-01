import AppKit
import SwiftUI

// AppKit's sheet slide blocks the main thread for ~260 ms, even with animations
// disabled. Use the same immediate child-panel presentation as the other pickers.
struct CommandPalettePanel: NSViewRepresentable {
    var content: CommandPalette
    let mode: String
    let dismiss: () -> Void
    let didClose: () -> Void

    func makeNSView(context: Context) -> Anchor { Anchor() }
    func updateNSView(_ anchor: Anchor, context: Context) {
        anchor.dismiss = dismiss; anchor.didClose = didClose
        anchor.show(content: content, mode: mode)
    }
    static func dismantleNSView(_ anchor: Anchor, coordinator: ()) {
        anchor.dismiss = nil; anchor.didClose = nil; anchor.close(restoreFocus: false)
    }

    final class Anchor: NSView {
        var dismiss: (() -> Void)?
        var didClose: (() -> Void)?
        private var panel: Panel?
        private var mode: String?
        private var monitor: Any?
        private var sizeObservation: NSKeyValueObservation?
        private weak var previousResponder: NSResponder?
        private var content: CommandPalette?
        override func hitTest(_ point: NSPoint) -> NSView? { nil }
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if window == nil { close(restoreFocus: false) }
            else if let content, let mode { show(content: content, mode: mode) }
        }
        override func viewDidChangeEffectiveAppearance() { super.viewDidChangeEffectiveAppearance(); panel?.appearance = window?.effectiveAppearance }
        func show(content: CommandPalette, mode: String) {
            self.content = content
            guard let window else { self.mode = mode; return }
            if let controller = panel?.contentViewController as? NSHostingController<CommandPalette>, self.mode == mode {
                var content = content; content.dismissAction = controller.rootView.dismissAction
                controller.rootView = content
                return
            }
            self.mode = mode
            let panel: Panel
            if let existing = self.panel { panel = existing }
            else {
                panel = Panel(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
                panel.identifier = .init("command-palette")
                panel.isReleasedWhenClosed = false; panel.isOpaque = false; panel.backgroundColor = .clear
                panel.hasShadow = true; panel.hidesOnDeactivate = false; panel.animationBehavior = .none
                panel.dismiss = { [weak self] keyboard in self?.close(restoreFocus: keyboard) }
                panel.appearance = window.effectiveAppearance
                previousResponder = window.firstResponder
                self.panel = panel
                monitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown, .otherMouseDown]) { [weak self] event in
                    if let self, event.window !== self.panel { self.close(restoreFocus: false) }
                    return event
                }
                NotificationCenter.default.addObserver(self, selector: #selector(position), name: NSWindow.didMoveNotification, object: window)
                NotificationCenter.default.addObserver(self, selector: #selector(position), name: NSWindow.didResizeNotification, object: window)
                NotificationCenter.default.addObserver(self, selector: #selector(parentClosed), name: NSWindow.willCloseNotification, object: window)
                NotificationCenter.default.addObserver(self, selector: #selector(parentClosed), name: NSApplication.didResignActiveNotification, object: NSApp)
            }
            var content = content
            content.dismissAction = { [weak self] in self?.close(restoreFocus: true) }
            let controller = NSHostingController(rootView: content)
            controller.sizingOptions = [.preferredContentSize]
            controller.view.wantsLayer = true; controller.view.layer?.cornerRadius = 16; controller.view.layer?.masksToBounds = true
            panel.contentViewController = controller
            sizeObservation = controller.observe(\.preferredContentSize, options: [.new]) { [weak self] _, _ in
                DispatchQueue.main.async { [weak self] in self?.position() }
            }
            position()
            if panel.parent == nil { window.addChildWindow(panel, ordered: .above) }
            panel.makeKeyAndOrderFront(nil)
        }
        @objc private func parentClosed() { close(restoreFocus: false) }
        @objc private func position() {
            guard let window, let panel, let controller = panel.contentViewController as? NSHostingController<CommandPalette> else { return }
            let preferred = controller.preferredContentSize == .zero ? controller.view.fittingSize : controller.preferredContentSize
            let size = NSSize(width: 576, height: preferred.height)
            let bounds = window.convertToScreen(window.contentLayoutRect)
            let frame = NSRect(x: bounds.midX - size.width / 2, y: bounds.maxY - size.height - 12, width: size.width, height: size.height)
            if panel.frame != frame { panel.setFrame(frame, display: true); panel.invalidateShadow() }
        }
        func close(restoreFocus: Bool) {
            guard let panel else { return }
            self.panel = nil; panel.dismiss = nil; sizeObservation = nil
            if let monitor { NSEvent.removeMonitor(monitor); self.monitor = nil }
            NotificationCenter.default.removeObserver(self)
            let parent = panel.parent; parent?.removeChildWindow(panel); panel.close()
            if restoreFocus, parent?.isVisible == true {
                parent?.makeKey()
                if let previousResponder { parent?.makeFirstResponder(previousResponder) }
            }
            // Selection queues its action after requesting dismissal, as with a sheet.
            let dismiss = dismiss, didClose = didClose
            DispatchQueue.main.async { dismiss?(); didClose?() }
        }
        deinit { if let monitor { NSEvent.removeMonitor(monitor) } }
    }

    private final class Panel: ProjectPopover.Panel {
        override func performKeyEquivalent(with event: NSEvent) -> Bool {
            let modifiers = event.modifierFlags.intersection([.command, .shift, .option, .control])
            let key = event.charactersIgnoringModifiers?.lowercased()
            // These shortcuts update this palette; other popovers dismiss when forwarding them.
            if modifiers == .command && (key == "k" || key == "n") || modifiers == [.command, .shift] && key == "o" {
                return parent?.performKeyEquivalent(with: event) ?? false
            }
            return super.performKeyEquivalent(with: event)
        }
    }
}
