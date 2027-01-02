import XCTest
@testable import HeyConversation

final class SiriRequestsTests: XCTestCase {
    @MainActor func testColdLaunchRetainsRequestsUntilConsumed() throws {
        let requests = SiriRequests()
        XCTAssertTrue(requests.pending.isEmpty)
        requests.enqueue(.call)
        requests.enqueue(.ask("Summarize my day"))

        let first = try XCTUnwrap(requests.pending.first)
        XCTAssertEqual(first.action, .call)
        XCTAssertEqual(requests.pending.count, 2)
        XCTAssertEqual(requests.consume(id: first.id), .call)
        XCTAssertNil(requests.consume(id: first.id), "Repeated scene updates must not start voice again.")
        XCTAssertEqual(requests.pending.map(\.action), [.ask("Summarize my day")])
    }

    @MainActor func testRepeatedExplicitRequestsHaveIndependentIdentities() throws {
        let requests = SiriRequests()
        requests.enqueue(.ask("Continue"))
        requests.enqueue(.ask("Continue"))
        let first = try XCTUnwrap(requests.pending.first)
        let second = try XCTUnwrap(requests.pending.last)
        XCTAssertNotEqual(first.id, second.id)

        XCTAssertEqual(requests.consume(id: first.id), .ask("Continue"))
        XCTAssertEqual(requests.pending, [second])
        XCTAssertNil(requests.consume(id: first.id))
        XCTAssertEqual(requests.consume(id: second.id), .ask("Continue"))
        XCTAssertTrue(requests.pending.isEmpty)
    }

    @MainActor func testUnknownRequestCannotConsumeANewArrival() throws {
        let requests = SiriRequests()
        requests.enqueue(.call)
        let old = try XCTUnwrap(requests.pending.first)
        _ = requests.consume(id: old.id)
        requests.enqueue(.ask("Read my latest answer"))

        XCTAssertNil(requests.consume(id: old.id))
        XCTAssertNil(requests.consume(id: UUID()))
        XCTAssertEqual(requests.pending.map(\.action), [.ask("Read my latest answer")])
    }

    func testSiriActionsRequireAnUnlockedForegroundApp() {
        XCTAssertTrue(CallHeyBossIntent.openAppWhenRun)
        XCTAssertTrue(AskHeyBossIntent.openAppWhenRun)
        XCTAssertEqual(CallHeyBossIntent.authenticationPolicy, .requiresLocalDeviceAuthentication)
        XCTAssertEqual(AskHeyBossIntent.authenticationPolicy, .requiresLocalDeviceAuthentication)
    }
}
