import XCTest
@testable import HeyCode

final class RolloutTests: XCTestCase {
    func testRequiresUninterruptedIdleAndResetsForWorkOrFocus() {
        var idle = RolloutIdle()
        let start = Date(timeIntervalSince1970: 0)
        func at(_ seconds: Double) -> Date { start.addingTimeInterval(seconds) }
        XCTAssertFalse(idle.ready(active: false, busy: false, now: at(0)))
        XCTAssertFalse(idle.ready(active: false, busy: false, now: at(59)))
        XCTAssertTrue(idle.ready(active: false, busy: false, now: at(60)))
        XCTAssertFalse(idle.ready(active: false, busy: true, now: at(61)))
        XCTAssertFalse(idle.ready(active: false, busy: false, now: at(120)))
        XCTAssertFalse(idle.ready(active: true, busy: false, now: at(180)))
        XCTAssertFalse(idle.ready(active: false, busy: false, now: at(181)))
        XCTAssertTrue(idle.ready(active: false, busy: false, now: at(241)))
    }
}
