import XCTest
import SQLite3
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
        try store.save(Note(id: "focus", markdown: "# Latest '🚀'\n"))
        try store.save(Note(id: "second", markdown: "# Other note"))
        let date = DateFormatter()
        date.locale = Locale(identifier: "en_US_POSIX")
        date.calendar = Calendar(identifier: .gregorian)
        date.timeZone = .current
        date.dateFormat = "yyyy-MM-dd"
        let today = date.string(from: Date())
        let expected = [["focus", today, "# Latest '🚀'\n"], ["second", today, "# Other note"]]
        XCTAssertEqual(try versions(), expected)
        XCTAssertEqual(try store.read("focus").markdown, "# Latest '🚀'\n")
        XCTAssertEqual(try store.all().map(\.id), ["focus", "second"])
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent("History").path))
        XCTAssertEqual(try FileManager.default.attributesOfItem(atPath: root.path)[.posixPermissions] as? Int, 0o700)
        XCTAssertEqual(try FileManager.default.attributesOfItem(atPath: root.appendingPathComponent("history.sqlite3").path)[.posixPermissions] as? Int, 0o600)
        XCTAssertThrowsError(try store.save(Note(id: "focus", markdown: "bad\0source")))
        XCTAssertEqual(try versions(), expected)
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
        XCTAssertEqual(try versions().first, ["focus", "2020-12-31", "# Before history\n"])
        try NoteStore(directory: root).save(Note(id: "focus", markdown: "# Later today"))
        let saved = try versions()
        XCTAssertEqual(saved.first, ["focus", "2020-12-31", "# Before history\n"])
        XCTAssertEqual(saved.last?.last, "# Later today")
        XCTAssertEqual(saved.count, 2)
    }

    func testArchiveFailureLeavesExistingNoteIntact() throws {
        let store = try NoteStore(directory: root)
        try store.save(Note(id: "focus", markdown: "# Keep me"))
        let before = try versions()
        var database: OpaquePointer?
        XCTAssertEqual(sqlite3_open(root.appendingPathComponent("history.sqlite3").path, &database), SQLITE_OK)
        defer { sqlite3_close(database) }
        XCTAssertEqual(sqlite3_exec(database, "CREATE TRIGGER fail_history BEFORE INSERT ON note_versions BEGIN SELECT RAISE(ABORT, 'History unavailable'); END", nil, nil, nil), SQLITE_OK)
        XCTAssertThrowsError(try store.save(Note(id: "focus", markdown: "# Replacement")))
        XCTAssertEqual(try store.read("focus").markdown, "# Keep me")
        XCTAssertEqual(try versions(), before)
        XCTAssertEqual(sqlite3_exec(database, "DROP TRIGGER fail_history", nil, nil, nil), SQLITE_OK)
        try store.save(Note(id: "focus", markdown: "# Recovered"))
        XCTAssertEqual(try versions().first?.last, "# Recovered")
    }

    func testInvalidDatabaseLeavesNotesIntact() throws {
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let note = root.appendingPathComponent("focus.md")
        try Data("# Keep me".utf8).write(to: note)
        try Data("not a database".utf8).write(to: root.appendingPathComponent("history.sqlite3"))
        XCTAssertThrowsError(try NoteStore(directory: root))
        XCTAssertEqual(try String(contentsOf: note, encoding: .utf8), "# Keep me")
    }

    private func versions() throws -> [[String]] {
        var database: OpaquePointer?
        var statement: OpaquePointer?
        defer { sqlite3_finalize(statement); sqlite3_close(database) }
        guard sqlite3_open_v2(root.appendingPathComponent("history.sqlite3").path, &database, SQLITE_OPEN_READONLY, nil) == SQLITE_OK,
              sqlite3_prepare_v2(database, "SELECT note_id, day, markdown FROM note_versions ORDER BY note_id, day", -1, &statement, nil) == SQLITE_OK else {
            throw StickyError("Cannot read test history database")
        }
        var rows: [[String]] = []
        while true {
            switch sqlite3_step(statement) {
            case SQLITE_ROW: rows.append((0..<3).map { String(cString: sqlite3_column_text(statement, $0)) })
            case SQLITE_DONE: return rows
            default: throw StickyError("Cannot read test history rows")
            }
        }
    }
}
