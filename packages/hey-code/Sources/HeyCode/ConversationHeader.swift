import AppKit
import SwiftUI

struct ConversationHeader: NSViewRepresentable {
    let project: Project?
    let parentID: String?
    let parentTitle: String?
    let title: String
    let loading: Bool
    let openParent: (String) -> Void
    let newThread: ((String) -> Void)?

    func makeNSView(context: Context) -> Header { Header() }
    func updateNSView(_ view: Header, context: Context) {
        view.project.isHidden = project == nil
        view.projectSlash.isHidden = project == nil
        if let project {
            view.project.label.stringValue = project.title
            view.project.icon.configure(project)
            view.project.toolTip = newThread == nil ? project.title : "New thread in \(project.title)"
            view.project.setAccessibilityLabel(view.project.toolTip)
        } else { view.project.icon.reset() }
        view.project.isEnabled = newThread != nil && !loading
        view.project.activate = { if let project { newThread?(project.id) } }
        view.parent.isHidden = parentID == nil
        view.parentSlash.isHidden = parentID == nil
        view.parentTitle = parentTitle ?? "Parent thread"
        view.parent.toolTip = view.parentTitle
        view.parent.setAccessibilityLabel("Open parent thread: \(view.parentTitle)")
        view.parent.activate = { if let parentID { openParent(parentID) } }
        view.title.stringValue = title; view.title.toolTip = title
        if view.spinner.isHidden == loading {
            view.spinner.isHidden = !loading
            if loading { view.spinner.startAnimation(nil) } else { view.spinner.stopAnimation(nil) }
        }
        view.needsLayout = true
    }
    static func dismantleNSView(_ view: Header, coordinator: ()) {
        view.project.icon.reset(); view.project.activate = nil; view.parent.activate = nil
    }

    final class Header: NSView {
        let project = Crumb(), parent = Crumb()
        let projectSlash = SidebarLabel(labelWithString: "/"), parentSlash = SidebarLabel(labelWithString: "/")
        let title = SidebarLabel(labelWithString: "")
        let spinner = NSProgressIndicator()
        var parentTitle = ""
        override init(frame: NSRect) {
            super.init(frame: frame)
            setAccessibilityIdentifier("conversation-breadcrumb")
            setAccessibilityRole(.group); setAccessibilityLabel("Thread breadcrumb")
            project.setAccessibilityIdentifier("breadcrumb-project"); parent.setAccessibilityIdentifier("breadcrumb-parent")
            title.setAccessibilityIdentifier("breadcrumb-title")
            project.icon.isHidden = false; project.label.lineBreakMode = .byTruncatingMiddle
            for label in [title, projectSlash, parentSlash] {
                label.font = .systemFont(ofSize: 14, weight: .medium)
                label.lineBreakMode = .byTruncatingTail; label.maximumNumberOfLines = 1
                label.textColor = label === title ? CodeColor.text : CodeColor.mutedText
            }
            projectSlash.setAccessibilityElement(false); parentSlash.setAccessibilityElement(false)
            spinner.style = .spinning; spinner.controlSize = .small; spinner.isHidden = true
            for view in [project, projectSlash, parent, parentSlash, title, spinner] { addSubview(view) }
        }
        convenience init() { self.init(frame: .zero) }
        required init?(coder: NSCoder) { fatalError() }
        override func layout() {
            super.layout()
            let gap: CGFloat = 12, gutter: CGFloat = 20
            let height = ceil(title.font!.ascender - title.font!.descender)
            let y = floor((bounds.height - height) / 2)
            let slash = ceil(projectSlash.intrinsicContentSize.width)
            let separator = slash + gap * 2
            let available = max(0, bounds.width - gutter * 2 - (spinner.isHidden ? 0 : 28))
            let hasProject = !project.isHidden, hasParent = !parent.isHidden
            let projectNatural = hasProject ? ceil(project.label.intrinsicContentSize.width) + 20 : 0
            parent.label.stringValue = parentTitle
            let parentNatural = hasParent ? ceil(parent.label.intrinsicContentSize.width) : 0
            let titleNatural = ceil(title.intrinsicContentSize.width)
            let separators = separator * CGFloat((hasProject ? 1 : 0) + (hasParent ? 1 : 0))
            // Reserve the current title's 40-point minimum before shrinking the project.
            let projectWidth = min(projectNatural, max(0, available - separators - parentNatural - 40))
            let collapsed = hasParent && projectWidth + parentNatural + titleNatural + separators > available
            parent.label.stringValue = collapsed ? "..." : parentTitle
            let parentWidth = hasParent ? ceil(parent.label.intrinsicContentSize.width) : 0
            let finalProjectWidth = min(projectNatural, max(0, available - separators - parentWidth - 40))
            var x = gutter
            if hasProject {
                project.frame = NSRect(x: x, y: y - 6, width: finalProjectWidth, height: height + 12)
                x += finalProjectWidth + gap
                projectSlash.frame = projectSlash.frame(forAlignmentRect: NSRect(x: x, y: y, width: slash, height: height)); x += slash + gap
            }
            if hasParent {
                parent.frame = NSRect(x: x, y: y - 6, width: parentWidth, height: height + 12)
                x += parentWidth + gap
                parentSlash.frame = parentSlash.frame(forAlignmentRect: NSRect(x: x, y: y, width: slash, height: height)); x += slash + gap
            }
            title.frame = title.frame(forAlignmentRect: NSRect(x: x, y: y, width: max(0, gutter + available - x), height: height))
            spinner.frame = NSRect(x: bounds.width - gutter - 16, y: (bounds.height - 16) / 2, width: 16, height: 16)
        }
    }

    final class Crumb: NSButton {
        let label = SidebarLabel(labelWithString: "")
        let icon = ProjectIconView()
        var activate: (() -> Void)?
        private var hovered = false
        override var acceptsFirstResponder: Bool { isEnabled }
        override var canBecomeKeyView: Bool { isEnabled && !isHiddenOrHasHiddenAncestor }
        override init(frame: NSRect) {
            super.init(frame: frame)
            title = ""; isBordered = false; focusRingType = .none
            label.font = .systemFont(ofSize: 14, weight: .medium)
            label.lineBreakMode = .byTruncatingTail; label.maximumNumberOfLines = 1
            label.textColor = CodeColor.mutedText; label.setAccessibilityElement(false)
            icon.isHidden = true
            addSubview(icon); addSubview(label)
            target = self; action = #selector(performAction)
        }
        convenience init() { self.init(frame: .zero) }
        required init?(coder: NSCoder) { fatalError() }
        @objc private func performAction() { activate?() }
        override func hitTest(_ point: NSPoint) -> NSView? { super.hitTest(point) == nil ? nil : self }
        override func layout() {
            super.layout()
            icon.frame = NSRect(x: 0, y: (bounds.height - 14) / 2, width: 14, height: 14)
            let inset: CGFloat = icon.isHidden ? 0 : 20
            label.frame = label.frame(forAlignmentRect: NSRect(x: inset, y: 6, width: max(0, bounds.width - inset), height: bounds.height - 12))
        }
        override func updateTrackingAreas() {
            super.updateTrackingAreas()
            for area in trackingAreas { removeTrackingArea(area) }
            addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect], owner: self))
        }
        override func mouseEntered(with event: NSEvent) { hovered = true; needsDisplay = true }
        override func mouseExited(with event: NSEvent) { hovered = false; needsDisplay = true }
        override func becomeFirstResponder() -> Bool { let result = super.becomeFirstResponder(); needsDisplay = true; return result }
        override func resignFirstResponder() -> Bool { let result = super.resignFirstResponder(); needsDisplay = true; return result }
        override func keyDown(with event: NSEvent) {
            if ["\r", " "].contains(event.charactersIgnoringModifiers ?? ""), event.modifierFlags.intersection([.command, .control, .option, .shift]).isEmpty {
                if !event.isARepeat { performClick(nil) }; return
            }
            super.keyDown(with: event)
        }
        override func draw(_ dirtyRect: NSRect) {
            label.textColor = hovered && isEnabled ? CodeColor.text : CodeColor.mutedText
            if window?.firstResponder === self {
                NSColor.keyboardFocusIndicatorColor.setStroke()
                let ring = NSBezierPath(roundedRect: bounds.insetBy(dx: 1, dy: 1), xRadius: 3, yRadius: 3)
                ring.lineWidth = 2; ring.stroke()
            }
        }
    }
}
