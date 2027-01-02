import XCTest
import UIKit
@testable import HeyConversation

final class NativeAccessibilityTests: XCTestCase {
    func testTransitionsWaitForReplyPlaybackAndCoalesce() throws {
        var announcements = ConversationAnnouncements()
        XCTAssertNil(announcements.update("Reconnecting", speaking: true))
        XCTAssertNil(announcements.update("Connected", speaking: true))
        XCTAssertNil(announcements.update(speaking: true))
        let delivered = try XCTUnwrap(announcements.update(speaking: false))
        XCTAssertEqual(delivered.string, "Connected")
        XCTAssertEqual(delivered.attribute(.accessibilitySpeechQueueAnnouncement, at: 0, effectiveRange: nil) as? Bool, true)
        XCTAssertNil(announcements.update(speaking: false), "A transition must be announced only once.")
    }

    func testIdleTransitionsQueueBehindVoiceOver() throws {
        var announcements = ConversationAnnouncements()
        let delivered = try XCTUnwrap(announcements.update("Voice ended", speaking: false))
        XCTAssertEqual(delivered.string, "Voice ended")
        XCTAssertEqual(delivered.attribute(.accessibilitySpeechQueueAnnouncement, at: 0, effectiveRange: nil) as? Bool, true)
        XCTAssertNil(announcements.update("", speaking: false))
    }

    func testLeavingConversationDiscardsPendingAnnouncement() {
        var announcements = ConversationAnnouncements()
        XCTAssertNil(announcements.update("Reply ready", speaking: true))
        announcements.reset()
        XCTAssertNil(announcements.update(speaking: false))
    }
}
