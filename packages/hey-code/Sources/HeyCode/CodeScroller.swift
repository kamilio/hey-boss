import AppKit

class CodeScrollView: NSScrollView {
    override func tile() {
        super.tile()
        guard let bar = verticalScroller else { return }
        // AppKit shortens tracks in titled windows; popup tracks fill their list viewport.
        var frame = bar.frame
        let slot = bar.rect(for: .knobSlot)
        if scrollerStyle == .overlay, !slot.isEmpty { frame.origin.x = contentView.frame.maxX - scrollerInsets.right - slot.maxX }
        frame.origin.y = contentView.frame.minY + scrollerInsets.bottom
        frame.size.height = max(0, contentView.frame.height - scrollerInsets.top - scrollerInsets.bottom)
        if bar.frame != frame { bar.frame = frame }
    }
}

/// T3's thin thumb, with native scrolling, tracking, and accessibility.
final class CodeScroller: NSScroller {
    override var isOpaque: Bool { false }
    override class var isCompatibleWithOverlayScrollers: Bool { true }
    override class func scrollerWidth(for controlSize: NSControl.ControlSize, scrollerStyle: NSScroller.Style) -> CGFloat {
        // Overlay hit testing requires AppKit's full frame, even for its six-point thumb.
        scrollerStyle == .overlay ? super.scrollerWidth(for: controlSize, scrollerStyle: scrollerStyle) : 6
    }
    private var pointer: NSPoint?
    private var hovered: Bool { pointer.map { rect(for: .knob).contains(convert($0, from: nil)) } ?? false }
    private var hoverTracking: NSTrackingArea?
    override func rect(for part: NSScroller.Part) -> NSRect {
        var rect = super.rect(for: part)
        if !rect.isEmpty { rect.origin.x = scrollerStyle == .overlay ? rect.maxX - 6 : 0; rect.size.width = 6 }
        return rect
    }
    override func drawKnobSlot(in slotRect: NSRect, highlight flag: Bool) {}
    override func drawKnob() {
        let dark = effectiveAppearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
        let color = dark ? NSColor(white: 1, alpha: hovered ? 115/255 : 92/255)
            : NSColor(srgbRed: hovered ? 191/255 : 217/255, green: hovered ? 191/255 : 217/255, blue: hovered ? 191/255 : 217/255, alpha: 1)
        color.setFill()
        NSBezierPath(roundedRect: rect(for: .knob), xRadius: 3, yRadius: 3).fill()
    }
    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let hoverTracking { removeTrackingArea(hoverTracking) }
        let area = NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .mouseMoved, .activeInKeyWindow, .inVisibleRect], owner: self)
        addTrackingArea(area); hoverTracking = area
    }
    override func mouseEntered(with event: NSEvent) { updateHover(event); super.mouseEntered(with: event) }
    override func mouseMoved(with event: NSEvent) { updateHover(event); super.mouseMoved(with: event) }
    override func mouseExited(with event: NSEvent) { pointer = nil; needsDisplay = true; super.mouseExited(with: event) }
    private func updateHover(_ event: NSEvent) {
        let previous = hovered
        pointer = event.locationInWindow
        if hovered != previous { needsDisplay = true }
    }
}
