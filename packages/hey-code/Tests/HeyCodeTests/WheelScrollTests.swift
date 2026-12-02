import AppKit
import QuartzCore
import XCTest
@testable import HeyCode

final class WheelScrollTests: XCTestCase {
    @MainActor private final class Document: NSView { override var isFlipped: Bool { true } }
    @MainActor private func scrollView() -> WheelScrollView {
        let scroll = WheelScrollView(frame: NSRect(x: 0, y: 0, width: 600, height: 400))
        scroll.documentView = Document(frame: NSRect(x: 0, y: 0, width: 600, height: 8000))
        scroll.contentView.scroll(to: NSPoint(x: 0, y: 2000))
        return scroll
    }
    @MainActor private func wheel(_ lines: Int32, precise: Bool = false) -> NSEvent {
        let cg = CGEvent(scrollWheelEvent2Source: nil, units: precise ? .pixel : .line, wheelCount: 1, wheel1: lines, wheel2: 0, wheel3: 0)!
        return NSEvent(cgEvent: cg)!
    }
    func testSteppedWheelInterpolatesAndAccumulatesWithoutLosingDistance() async {
        await MainActor.run {
            let scroll = scrollView(), event = wheel(-3)
            defer { scroll.cancelWheelScroll() }
            let start = scroll.contentView.bounds.minY
            let distance = -event.scrollingDeltaY * scroll.verticalLineScroll
            scroll.scrollWheel(with: event)
            XCTAssertEqual(scroll.contentView.bounds.minY, start)
            let time = CACurrentMediaTime()
            scroll.advanceWheel(at: time + 1 / 120)
            XCTAssertGreaterThan(scroll.contentView.bounds.minY, start)
            XCTAssertLessThan(scroll.contentView.bounds.minY, start + distance)
            scroll.scrollWheel(with: event)
            for i in 2...120 { scroll.advanceWheel(at: time + Double(i) / 120) }
            XCTAssertEqual(scroll.contentView.bounds.minY, start + 2 * distance, accuracy: 0.01)
        }
    }
    func testReversalAndTouchpadCancelRemainingWheelTravel() async {
        await MainActor.run {
            let scroll = scrollView()
            defer { scroll.cancelWheelScroll() }
            scroll.scrollWheel(with: wheel(-10))
            let time = CACurrentMediaTime()
            scroll.advanceWheel(at: time + 1 / 120)
            let before = scroll.contentView.bounds.minY
            scroll.scrollWheel(with: wheel(3))
            scroll.advanceWheel(at: time + 2 / 120)
            XCTAssertLessThan(scroll.contentView.bounds.minY, before)
            scroll.scrollWheel(with: wheel(-4, precise: true))
            let touchpad = scroll.contentView.bounds.minY
            scroll.advanceWheel(at: time + 1)
            XCTAssertEqual(scroll.contentView.bounds.minY, touchpad)
        }
    }
}
