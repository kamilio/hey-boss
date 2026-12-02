import AppKit
import QuartzCore

// Karabiner/controller wheels arrive in line-sized steps. Touchpads already provide pixels and momentum.
@MainActor class WheelScrollView: NSScrollView {
    private var wheelTarget: CGFloat?
    private var wheelDirection: CGFloat = 0
    private var lastWheelFrame: CFTimeInterval = 0
    private var wheelDisplayLink: CADisplayLink?

    override func scrollWheel(with event: NSEvent) {
        guard !event.hasPreciseScrollingDeltas, event.momentumPhase.isEmpty,
              event.scrollingDeltaX == 0, event.scrollingDeltaY != 0,
              !event.modifierFlags.contains(.shift),
              !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion,
              let documentView else {
            cancelWheelScroll(); super.scrollWheel(with: event); return
        }
        let delta = event.scrollingDeltaY * verticalLineScroll * (documentView.isFlipped ? -1 : 1)
        let direction: CGFloat = delta < 0 ? -1 : 1
        let current = contentView.bounds.minY
        // Reversing direction immediately drops the old wheel's remaining travel.
        let start = wheelDirection == direction ? wheelTarget ?? current : current
        var target = contentView.bounds; target.origin.y = start + delta
        wheelTarget = contentView.constrainBoundsRect(target).minY
        wheelDirection = direction
        if wheelDisplayLink == nil {
            lastWheelFrame = CACurrentMediaTime()
            let link = displayLink(target: self, selector: #selector(wheelFrame))
            wheelDisplayLink = link; link.add(to: .main, forMode: .common)
        }
    }
    @objc private func wheelFrame(_ link: CADisplayLink) { advanceWheel(at: link.timestamp) }
    func advanceWheel(at now: CFTimeInterval) {
        guard let target = wheelTarget else { return }
        let remaining = target - contentView.bounds.minY
        let fraction = 1 - exp(-max(0, now - lastWheelFrame) / 0.035)
        lastWheelFrame = now
        let finished = abs(remaining) < 0.25
        var bounds = contentView.bounds
        bounds.origin.y += finished ? remaining : remaining * fraction
        let constrained = contentView.constrainBoundsRect(bounds)
        contentView.scroll(to: constrained.origin)
        reflectScrolledClipView(contentView)
        if finished || constrained.minY != bounds.minY { cancelWheelScroll() }
    }
    func cancelWheelScroll() {
        wheelDisplayLink?.invalidate(); wheelDisplayLink = nil
        wheelTarget = nil; wheelDirection = 0
    }
    override func viewWillMove(toWindow newWindow: NSWindow?) {
        if window !== newWindow { cancelWheelScroll() }
        super.viewWillMove(toWindow: newWindow)
    }
}
