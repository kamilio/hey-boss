import AppKit
import XCTest
@testable import HeyCamera

final class StripTests: XCTestCase {
    @MainActor
    func testHiddenIdleIconStillShowsControlsDuringCameraUse() {
        _ = NSApplication.shared
        let strip = CameraStrip()
        defer { strip.hide() }
        strip.updateVisibility(consuming: false, hideIdle: true)
        XCTAssertFalse(strip.isVisible)
        strip.updateVisibility(consuming: true, hideIdle: true)
        XCTAssertTrue(strip.isVisible)
        strip.updateVisibility(consuming: false, hideIdle: true)
        XCTAssertFalse(strip.isVisible)
        strip.updateVisibility(consuming: false, hideIdle: false)
        XCTAssertTrue(strip.isVisible)
    }
    @MainActor
    func testPillRecoversAfterDesktopChangesButStaysHiddenWhenStopped() throws {
        let app = NSApplication.shared
        let existing = app.windows
        let strip = CameraStrip()
        let panel = try XCTUnwrap(app.windows.first { !existing.contains($0) && $0.title == "Hey Camera — Controls" })
        defer { strip.hide() }
        XCTAssertFalse(panel.canHide)
        let events: [(NotificationCenter, Notification.Name)] = [
            (.default, NSApplication.didChangeScreenParametersNotification),
            (NSWorkspace.shared.notificationCenter, NSWorkspace.didWakeNotification),
            (NSWorkspace.shared.notificationCenter, NSWorkspace.screensDidWakeNotification),
            (NSWorkspace.shared.notificationCenter, NSWorkspace.sessionDidBecomeActiveNotification),
            (NSWorkspace.shared.notificationCenter, NSWorkspace.activeSpaceDidChangeNotification),
        ]
        for (center, name) in events {
            strip.show()
            panel.orderOut(nil) // Simulate macOS losing the visible window across a desktop transition.
            XCTAssertFalse(strip.isVisible)
            center.post(name: name, object: nil)
            XCTAssertTrue(strip.isVisible, name.rawValue)
            strip.hide() // An explicit shutdown must stay hidden even if another event arrives.
            center.post(name: name, object: nil)
            XCTAssertFalse(strip.isVisible, name.rawValue)
        }
    }
    let size = NSSize(width: 228, height: 36)
    func testFrozenDurationStartsOnceAndResetsWhenResumed() throws {
        var state = CameraState()
        XCTAssertNil(state.frozenSince)
        let before = Date()
        state.frozen = true
        let started = try XCTUnwrap(state.frozenSince)
        XCTAssertGreaterThanOrEqual(started, before)
        XCTAssertLessThanOrEqual(started, Date())
        state.frozen = true // Repeated EOF frames must not restart the timer.
        XCTAssertEqual(state.frozenSince, started)
        let published = state
        XCTAssertEqual(published.frozenSince, started)
        state.frozen = false
        XCTAssertNil(state.frozenSince)
        state.frozen = true
        XCTAssertGreaterThanOrEqual(try XCTUnwrap(state.frozenSince), started)
    }
    let screen = NSRect(x: 0, y: 25, width: 1440, height: 850)
    func testSitsBesideTalkAndTracksExpansion() {
        let talk = NSRect(x: 660, y: 40, width: 120, height: 60)
        let point = CameraStrip.origin(size: size, visible: screen, companions: [talk])
        XCTAssertEqual(point.x, talk.maxX + 8)
        XCTAssertEqual(point.y, talk.minY)
        let expanded = NSRect(x: 560, y: 40, width: 320, height: 60)
        let moved = CameraStrip.origin(size: size, visible: screen, companions: [expanded])
        XCTAssertEqual(moved.x, expanded.maxX + 8)
        XCTAssertFalse(NSRect(origin: moved, size: size).intersects(expanded))
    }
    func testFallsBackLeftThenAboveAndStaysOnScreen() {
        let right = NSRect(x: 1200, y: 40, width: 120, height: 60)
        XCTAssertEqual(CameraStrip.origin(size: size, visible: screen, companions: [right]).x, right.minX - 8 - size.width)
        let narrow = NSRect(x: -800, y: -100, width: 800, height: 600)
        let large = NSRect(x: -600, y: -80, width: 400, height: 60)
        let above = CameraStrip.origin(size: size, visible: narrow, companions: [large])
        XCTAssertEqual(above.y, large.maxY + 8)
        XCTAssertTrue(narrow.contains(NSRect(origin: above, size: size)))
    }
    func testAvoidsBothTalkPanelsAndCentersWithoutTalk() {
        let talk = NSRect(x: 600, y: 40, width: 104, height: 60)
        let speech = NSRect(x: 716, y: 40, width: 96, height: 36)
        let point = CameraStrip.origin(size: size, visible: screen, companions: [talk, speech])
        XCTAssertEqual(point.x, speech.maxX + 8)
        let alone = CameraStrip.origin(size: size, visible: screen, companions: [])
        XCTAssertEqual(alone.x + size.width / 2, screen.midX)
        XCTAssertEqual(alone.y, screen.minY + 8)
    }
}
