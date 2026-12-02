import XCTest
@testable import Sticky

final class NoteHistoryTests: XCTestCase {
    private var root: URL!

    override func setUpWithError() throws {
        root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent(".build/history-test-" + UUID().uuidString)
    }

    override func tearDownWithError() throws {
        if FileManager.default.fileExists(atPath: root.path) { try FileManager.default.removeItem(at: root) }
    }

    func testDailyVersionsKeepLatestSaveAndSeparateNotes() throws {
        let store = try NoteStore(directory: root)
        try store.save(Note(id: "focus", markdown: "# First"))
        try store.save(Note(id: "focus", markdown: "# Latest 🚀\n"))
        try store.save(Note(id: "second", markdown: "# Other note"))
        let history = root.appendingPathComponent("History/focus")
        let versions = try FileManager.default.contentsOfDirectory(at: history, includingPropertiesForKeys: nil)
        XCTAssertEqual(versions.count, 1)
        let version = try XCTUnwrap(versions.first)
        let date = DateFormatter()
        date.locale = Locale(identifier: "en_US_POSIX")
        date.calendar = Calendar(identifier: .gregorian)
        date.timeZone = .current
        date.dateFormat = "yyyy-MM-dd"
        XCTAssertEqual(version.lastPathComponent, date.string(from: Date()) + ".md")
        XCTAssertEqual(try String(contentsOf: version, encoding: .utf8), "# Latest 🚀\n")
        XCTAssertEqual(try store.read("focus").markdown, "# Latest 🚀\n")
        XCTAssertEqual(try store.all().map(\.id), ["focus", "second"])
        let other = root.appendingPathComponent("History/second/" + version.lastPathComponent)
        XCTAssertEqual(try String(contentsOf: other, encoding: .utf8), "# Other note")
        for directory in [root.appendingPathComponent("History"), history] {
            XCTAssertEqual(try FileManager.default.attributesOfItem(atPath: directory.path)[.posixPermissions] as? Int, 0o700)
        }
        XCTAssertEqual(try FileManager.default.attributesOfItem(atPath: version.path)[.posixPermissions] as? Int, 0o600)
        XCTAssertThrowsError(try store.save(Note(id: "focus", markdown: "bad\0source")))
        XCTAssertEqual(try String(contentsOf: version, encoding: .utf8), "# Latest 🚀\n")
    }

    func testExistingNoteIsPreservedAcrossDaysAndRestart() throws {
        let files = FileManager.default
        let store = try NoteStore(directory: root)
        let note = try store.url("focus")
        try Data("# Before history\n".utf8).write(to: note)
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = .current
        let oldDate = try XCTUnwrap(calendar.date(from: DateComponents(year: 2020, month: 12, day: 31, hour: 23, minute: 59)))
        try files.setAttributes([.modificationDate: oldDate], ofItemAtPath: note.path)
        try store.save(Note(id: "focus", markdown: "# Today"))
        let oldVersion = root.appendingPathComponent("History/focus/2020-12-31.md")
        XCTAssertEqual(try String(contentsOf: oldVersion, encoding: .utf8), "# Before history\n")
        XCTAssertEqual(try files.attributesOfItem(atPath: oldVersion.path)[.posixPermissions] as? Int, 0o600)
        try NoteStore(directory: root).save(Note(id: "focus", markdown: "# Later today"))
        XCTAssertEqual(try String(contentsOf: oldVersion, encoding: .utf8), "# Before history\n")
        XCTAssertEqual(try files.contentsOfDirectory(atPath: root.appendingPathComponent("History/focus").path).count, 2)
    }

    func testArchiveFailureLeavesExistingNoteIntact() throws {
        let store = try NoteStore(directory: root)
        let note = try store.url("focus")
        try Data("# Keep me".utf8).write(to: note)
        try Data("blocked".utf8).write(to: root.appendingPathComponent("History"))
        XCTAssertThrowsError(try store.save(Note(id: "focus", markdown: "# Replacement")))
        XCTAssertEqual(try store.read("focus").markdown, "# Keep me")
    }
}
