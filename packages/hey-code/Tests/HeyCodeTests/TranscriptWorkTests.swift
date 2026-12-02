import XCTest
@testable import HeyCode

final class TranscriptWorkTests: XCTestCase {
    private func item(_ id: String, _ kind: String, _ time: Int64, status: String = "", name: String? = nil) -> TranscriptItem {
        TranscriptItem(id: id, sequence: time, revision: 0, kind: kind, text: id, status: status, truncated: false, createdAt: time, toolName: name)
    }
    func testCompletedTurnFoldsIntermediateWorkAndKeepsFinalAnswer() {
        let source = [item("prompt", "user", 100), item("comment", "assistant", 101), item("read", "tool", 102, name: "Read"), item("search", "tool", 105, name: "Grep"), item("final", "assistant", 7300)]
        let folded = TranscriptWork(items: source, turns: [], working: false, hasNewer: false, expanded: [])
        XCTAssertEqual(folded.items.map(\.id), ["prompt", "work-turn:prompt", "final"])
        XCTAssertEqual(folded.items[1].text, "Worked for 2 hours")
        let expanded = TranscriptWork(items: source, turns: [], working: false, hasNewer: false, expanded: ["work-turn:prompt", "work-tools:read"])
        XCTAssertEqual(expanded.items.map(\.id), ["prompt", "work-turn:prompt", "comment", "work-tools:read", "read", "search", "final"])
        XCTAssertEqual(expanded.items[3].text, "1 file read, 1 search")
    }
    func testLiveWorkGroupsEveryToolAndKeepsFailuresAvailableInsideTheGroup() {
        let source = [item("prompt", "user", 100), item("comment", "assistant", 101), item("read", "tool", 102, name: "Read"), item("command", "tool", 105, status: "running", name: "exec_command"), item("failure", "tool", 106, status: "failed", name: "Read")]
        let work = TranscriptWork(items: source, turns: [], working: true, hasNewer: false, expanded: [])
        XCTAssertEqual(work.items.map(\.id), ["prompt", "comment", "work-tools:read", "work-live:prompt"])
        XCTAssertEqual(work.items[2].text, "2 files read, 1 command")
        let expanded = TranscriptWork(items: source, turns: [], working: true, hasNewer: false, expanded: ["work-tools:read"])
        XCTAssertEqual(expanded.items.map(\.id), ["prompt", "comment", "work-tools:read", "read", "command", "failure", "work-live:prompt"])
        XCTAssertEqual(expanded.items.first { $0.id == "failure" }?.status, "failed")
        XCTAssertEqual(TranscriptWork.label(start: 100, end: nil, active: true, now: 700), "Working for 10 minutes")
    }
    func testMissingTimesAndPagedHistoryNeverInventDurations() {
        var source = [item("tool", "tool", 0), item("final", "assistant", 0)]
        source[0].createdAt = nil; source[1].createdAt = nil
        let work = TranscriptWork(items: source, turns: [], working: false, hasNewer: true, expanded: [])
        XCTAssertEqual(work.items.first?.text, "Worked")
        XCTAssertEqual(work.items.last?.id, "final")
        XCTAssertEqual(TranscriptWork.label(start: 100, end: 99, active: false), "Worked")
    }
    func testFailedToolsFoldWhileTheFinalResponseAndTurnBoundariesRemain() {
        let source = [item("first", "user", 1), item("bad", "tool", 2, status: "failed"), item("error", "assistant", 3, status: "failed"), item("second", "user", 4), item("read", "tool", 5), item("final", "assistant", 6)]
        let work = TranscriptWork(items: source, turns: [], working: false, hasNewer: false, expanded: [])
        XCTAssertEqual(work.items.map(\.id), ["first", "work-turn:first", "error", "second", "work-turn:second", "final"])
        XCTAssertEqual(work.groups["work-turn:first"]?.map(\.id), ["bad"])
    }
}
