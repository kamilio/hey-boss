import XCTest
@testable import HeyCode

final class NativeAgentCallTests: XCTestCase {
    func testNativeBridgeReturnsErrors() async {
        do {
            _ = try await NativeAgentCall.run("unknown", host: "local", input: [:])
            XCTFail("Unknown operations must fail")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("Unknown agent operation"))
        }
    }

    func testCancelledObservationDoesNotStart() async {
        let task = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try await NativeAgentCall.run("targets", host: "local", input: [:])
        }
        do {
            _ = try await task.value
            XCTFail("Cancelled observation must fail")
        } catch {
            XCTAssertTrue(error is CancellationError)
        }
    }
}
