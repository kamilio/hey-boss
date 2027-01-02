import MediaPlayer
import XCTest
@testable import HeyConversation

final class SpokenReplyNowPlayingTests: XCTestCase {
    @MainActor func testMetadataContainsOnlyGenericLabelsAndPlaybackState() throws {
        let playing = SpokenReplyNowPlaying()
        defer { playing.end() }
        playing.update(active: true, paused: false, canPause: true, togglePause: {}, stop: {})
        let info = try XCTUnwrap(MPNowPlayingInfoCenter.default().nowPlayingInfo)
        XCTAssertEqual(Set(info.keys), [MPMediaItemPropertyTitle, MPMediaItemPropertyArtist,
            MPNowPlayingInfoPropertyMediaType, MPNowPlayingInfoPropertyPlaybackRate,
            MPNowPlayingInfoPropertyIsLiveStream, MPNowPlayingInfoPropertyExcludeFromSuggestions])
        XCTAssertEqual(info[MPMediaItemPropertyTitle] as? String, "Spoken reply")
        XCTAssertEqual(info[MPMediaItemPropertyArtist] as? String, "Hey Boss")
        XCTAssertEqual(info[MPNowPlayingInfoPropertyPlaybackRate] as? Double, 1)
        XCTAssertEqual(info[MPNowPlayingInfoPropertyExcludeFromSuggestions] as? Bool, true)
        let center = MPRemoteCommandCenter.shared()
        XCTAssertFalse(center.playCommand.isEnabled)
        XCTAssertTrue(center.pauseCommand.isEnabled)
        XCTAssertTrue(center.stopCommand.isEnabled)
        XCTAssertFalse(center.changePlaybackPositionCommand.isEnabled)
        XCTAssertFalse(center.skipForwardCommand.isEnabled)
        XCTAssertFalse(center.nextTrackCommand.isEnabled)
    }

    @MainActor func testPlayAndPauseAreIdempotentAndToggleWorksBothWays() {
        let playing = SpokenReplyNowPlaying()
        defer { playing.end() }
        var toggles = 0
        playing.update(active: true, paused: false, canPause: true, togglePause: { toggles += 1 }, stop: {})
        XCTAssertEqual(playing.handle(.play), .success)
        XCTAssertEqual(toggles, 0)
        XCTAssertEqual(playing.handle(.pause), .success)
        XCTAssertEqual(playing.handle(.pause), .success)
        XCTAssertEqual(toggles, 1)
        XCTAssertEqual(MPNowPlayingInfoCenter.default().nowPlayingInfo?[MPNowPlayingInfoPropertyPlaybackRate] as? Double, 0)
        XCTAssertTrue(MPRemoteCommandCenter.shared().playCommand.isEnabled)
        XCTAssertFalse(MPRemoteCommandCenter.shared().pauseCommand.isEnabled)
        XCTAssertEqual(playing.handle(.play), .success)
        XCTAssertEqual(playing.handle(.play), .success)
        XCTAssertEqual(toggles, 2)
        playing.handle(.togglePause); playing.handle(.togglePause)
        XCTAssertEqual(toggles, 4)
    }

    @MainActor func testStopWorksWhileWaitingAndClearsControlsBeforeCallback() {
        let playing = SpokenReplyNowPlaying()
        defer { playing.end() }
        var stops = 0
        playing.update(active: true, paused: false, canPause: false, togglePause: { XCTFail("Nothing to pause") }, stop: {
            stops += 1
            XCTAssertNil(MPNowPlayingInfoCenter.default().nowPlayingInfo)
            XCTAssertFalse(MPRemoteCommandCenter.shared().stopCommand.isEnabled)
        })
        XCTAssertEqual(playing.handle(.pause), .commandFailed)
        XCTAssertFalse(MPRemoteCommandCenter.shared().togglePlayPauseCommand.isEnabled)
        XCTAssertEqual(playing.handle(.stop), .success)
        XCTAssertEqual(playing.handle(.stop), .noActionableNowPlayingItem)
        XCTAssertEqual(playing.handle(.play), .noActionableNowPlayingItem)
        XCTAssertEqual(stops, 1)
    }

    @MainActor func testInactiveUpdateReleasesOldActionsAndNewReplyUsesNewActions() {
        let playing = SpokenReplyNowPlaying()
        defer { playing.end() }
        playing.update(active: true, paused: false, canPause: true,
                       togglePause: { XCTFail("Old reply") }, stop: { XCTFail("Old reply") })
        playing.update(active: false, paused: false, canPause: false, togglePause: {}, stop: {})
        XCTAssertNil(MPNowPlayingInfoCenter.default().nowPlayingInfo)
        XCTAssertEqual(playing.handle(.togglePause), .noActionableNowPlayingItem)
        var toggles = 0
        playing.update(active: true, paused: true, canPause: true, togglePause: { toggles += 1 }, stop: {})
        XCTAssertEqual(playing.handle(.play), .success)
        XCTAssertEqual(toggles, 1)
    }
}
