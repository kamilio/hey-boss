import AppKit
import SwiftUI

struct ProjectPopover: NSViewRepresentable {
    @Binding var presented: Bool
    let store: HistoryStore
    let selectedIDs: Set<String>
    var revision: Int64 = 0
    let choose: (Project?, Bool) -> Void
    let restoreFocus: () -> Void

    func makeNSView(context: Context) -> Anchor { Anchor() }
    func updateNSView(_ anchor: Anchor, context: Context) {
        anchor.dismissed = { keyboard in
            if presented { presented = false }
            if keyboard { restoreFocus() }
        }
        anchor.choose = choose
        if presented { anchor.show(store: store, selectedIDs: selectedIDs, revision: revision) }
        else { anchor.close(keyboard: false) }
    }
    static func dismantleNSView(_ anchor: Anchor, coordinator: ()) { anchor.dismissed = nil; anchor.close(keyboard: false) }

    final class Anchor: NSView {
        var dismissed: ((Bool) -> Void)?
        var choose: ((Project?, Bool) -> Void)?
        private var panel: Panel?
        private var monitor: Any?
        private var sizeObservation: NSKeyValueObservation?
        override func hitTest(_ point: NSPoint) -> NSView? { nil }
        override func layout() { super.layout(); position() }
        override func viewDidChangeEffectiveAppearance() { super.viewDidChangeEffectiveAppearance(); panel?.appearance = window?.effectiveAppearance }
        override func viewDidMoveToWindow() { super.viewDidMoveToWindow(); if window == nil { close(keyboard: false) } }
        func show(store: HistoryStore, selected: String?, revision: Int64 = 0) {
            show(store: store, selectedIDs: Set(selected.map { [$0] } ?? []), revision: revision)
        }
        func show(store: HistoryStore, selectedIDs: Set<String>, revision: Int64 = 0) {
            if let controller = panel?.contentViewController as? NSHostingController<ProjectSelector> {
                guard controller.rootView.selectedIDs != selectedIDs || controller.rootView.catalogRevision != revision else { return }
                var picker = ProjectSelector(store: store, selectedIDs: selectedIDs, choose: controller.rootView.choose)
                picker.dismiss = controller.rootView.dismiss
                picker.maximumHeight = controller.rootView.maximumHeight
                picker.catalogRevision = revision
                controller.rootView = picker
                position()
                return
            }
            guard panel == nil, let window else { return }
            let panel = ProjectPanel(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
            panel.isReleasedWhenClosed = false; panel.isOpaque = false; panel.backgroundColor = .clear
            panel.hasShadow = true; panel.hidesOnDeactivate = false; panel.animationBehavior = .none
            panel.dismiss = { [weak self] keyboard in self?.close(keyboard: keyboard) }
            panel.appearance = window.effectiveAppearance
            let controller = NSHostingController(rootView: ProjectSelector(store: store, selectedIDs: selectedIDs) { [weak self, weak panel] project, toggle in
                guard let self else { return }
                let toggling = project != nil && toggle
                if !toggling { self.close(keyboard: panel?.keyboardInteraction ?? false) }
                self.choose?(project, toggling)
            })
            controller.rootView.dismiss = { [weak self] in self?.close(keyboard: true) }
            controller.rootView.catalogRevision = revision
            controller.sizingOptions = [.preferredContentSize]
            controller.view.wantsLayer = true; controller.view.layer?.cornerRadius = 8; controller.view.layer?.masksToBounds = true
            panel.contentViewController = controller; self.panel = panel
            sizeObservation = controller.observe(\.preferredContentSize, options: [.new]) { [weak self] _, _ in
                DispatchQueue.main.async { [weak self] in self?.position() }
            }
            window.addChildWindow(panel, ordered: .above)
            position(); panel.makeKeyAndOrderFront(nil)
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
            guard let window, let panel, let controller = panel.contentViewController as? NSHostingController<ProjectSelector> else { return }
            let anchor = window.convertToScreen(convert(bounds, to: nil))
            guard let screen = NSScreen.screens.first(where: { $0.frame.contains(NSPoint(x: anchor.midX, y: anchor.midY)) }) ?? window.screen ?? NSScreen.main else { return }
            let limit = screen.visibleFrame.insetBy(dx: 8, dy: 8)
            let belowHeight = max(0, anchor.minY - 4 - limit.minY), aboveHeight = max(0, limit.maxY - anchor.maxY - 4)
            let maximumHeight = min(368, max(belowHeight, aboveHeight))
            if controller.rootView.maximumHeight != maximumHeight {
                var picker = controller.rootView; picker.maximumHeight = maximumHeight; controller.rootView = picker
            }
            let preferred = controller.preferredContentSize == .zero ? controller.view.fittingSize : controller.preferredContentSize
            let size = NSSize(width: min(288, limit.width), height: min(max(83, preferred.height), maximumHeight))
            let x = min(max(anchor.minX, limit.minX), limit.maxX - size.width)
            let below = anchor.minY - 4 - size.height
            let y = below >= limit.minY ? below : min(anchor.maxY + 4, limit.maxY - size.height)
            let frame = NSRect(origin: NSPoint(x: x, y: max(y, limit.minY)), size: size)
            guard panel.frame != frame else { return }
            panel.setFrame(frame, display: true)
            panel.invalidateShadow()
        }
        func close(keyboard: Bool) {
            guard let panel else { return }
            self.panel = nil; panel.dismiss = nil; sizeObservation = nil
            if let monitor { NSEvent.removeMonitor(monitor); self.monitor = nil }
            NotificationCenter.default.removeObserver(self)
            let parent = panel.parent; parent?.removeChildWindow(panel)
            panel.close()
            if keyboard, parent?.attachedSheet == nil { parent?.makeKey() }
            dismissed?(keyboard)
        }
        deinit { if let monitor { NSEvent.removeMonitor(monitor) } }
    }

    private final class ProjectPanel: Panel {
        private func navigate(_ event: NSEvent) -> Bool {
            guard event.type == .keyDown, [125, 126].contains(event.keyCode),
                  let editor = firstResponder as? NSTextView, !editor.hasMarkedText() else { return false }
            keyboardInteraction = true
            editor.doCommand(by: event.keyCode == 125 ? #selector(NSResponder.moveDown(_:)) : #selector(NSResponder.moveUp(_:)))
            return true
        }
        override func performKeyEquivalent(with event: NSEvent) -> Bool {
            navigate(event) || super.performKeyEquivalent(with: event)
        }
        override func sendEvent(_ event: NSEvent) {
            if !navigate(event) { super.sendEvent(event) }
        }
    }

    class Panel: NSPanel {
        var dismiss: ((Bool) -> Void)?
        var keyboardInteraction = false
        private var cancellingComposition = false
        override var canBecomeKey: Bool { true }
        override var canBecomeMain: Bool { false }
        override func sendEvent(_ event: NSEvent) {
            cancellingComposition = event.type == .keyDown && event.keyCode == 53 && (firstResponder as? NSTextView)?.hasMarkedText() == true
            defer { cancellingComposition = false }
            if event.type == .keyDown { keyboardInteraction = true }
            else if [.leftMouseDown, .rightMouseDown, .otherMouseDown].contains(event.type) { keyboardInteraction = false }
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
            if event.modifierFlags.contains(.command), parent?.performKeyEquivalent(with: event) == true { dismiss?(false); return true }
            return false
        }
    }
}
