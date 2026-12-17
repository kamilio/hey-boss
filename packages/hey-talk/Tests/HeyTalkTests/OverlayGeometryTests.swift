import AppKit
import XCTest
@testable import HeyTalk

final class OverlayGeometryTests: XCTestCase {
    @MainActor func testCompanionReceivesVisibleGlassBoundsInsteadOfWindowPadding() throws {
        guard #available(macOS 26, *) else { throw XCTSkip("Native glass requires macOS 26") }
        let app = NSApplication.shared, previous = Set(app.windows.map(\.windowNumber))
        let overlay = Overlay()
        overlay.show(false)
        let panel = try XCTUnwrap(app.windows.first { !previous.contains($0.windowNumber) && $0.title == "Hey Talk — Recording" })
        func views(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap(views) }
        let glass = try XCTUnwrap(views(try XCTUnwrap(panel.contentView)).first { $0 is NSGlassEffectView })
        let initial = panel.convertToScreen(glass.frame)
        XCTAssertEqual(initial.height, 36)
        XCTAssertLessThan(initial.width, panel.frame.width)
        XCTAssertEqual(initial.minY, panel.frame.minY + 12)
        let reply = expectation(description: "exact glass bounds after a move")
        panel.setFrameOrigin(panel.frame.origin.applying(CGAffineTransform(translationX: 20, y: 30)))
        let expected = initial.offsetBy(dx: 20, dy: 30)
        var received = false
        let center = DistributedNotificationCenter.default()
        let observer = center.addObserver(forName: NSNotification.Name("local.hey-talk.overlay-frame"), object: String(ProcessInfo.processInfo.processIdentifier), queue: .main) { note in
            guard !received, let frame = note.userInfo?["frame"] as? String,
                  NSRectFromString(frame) == expected else { return }
            XCTAssertEqual(note.userInfo?["visible"] as? Bool, false)
            received = true; reply.fulfill()
        }
        defer { center.removeObserver(observer) }
        center.postNotificationName(NSNotification.Name("local.hey-talk.request-overlay-frame"), object: nil, userInfo: nil, deliverImmediately: true)
        wait(for: [reply], timeout: 3)
        withExtendedLifetime(overlay) {}
    }
}
