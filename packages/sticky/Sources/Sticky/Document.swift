import Foundation
import SQLite3

@_silgen_name("sticky_render") private func renderMarkdown(_ source: UnsafePointer<CChar>) -> UnsafeMutablePointer<CChar>?
@_silgen_name("sticky_render_free") private func freeMarkdown(_ source: UnsafeMutablePointer<CChar>)

struct RenderedDocument: Decodable {
    let title: String
    let html: String
    init(_ source: String) throws {
        guard !source.utf8.contains(0), source.utf8.count <= 1_048_576 else {
            throw StickyError("Notes must be UTF-8 text without NUL characters, up to 1 MiB.")
        }
        guard let pointer = source.withCString({ renderMarkdown($0) }) else { throw StickyError("Could not render Markdown.") }
        defer { freeMarkdown(pointer) }
        self = try JSONDecoder().decode(Self.self, from: Data(String(cString: pointer).utf8))
    }
}

struct StickyError: LocalizedError {
    let message: String
    init(_ message: String) { self.message = message }
    var errorDescription: String? { message }
}

struct Note {
    let id: String
    var markdown: String
    var title: String { (try? RenderedDocument(markdown).title) ?? "Sticky" }
}

final class NoteStore {
    let directory: URL
    private var database: OpaquePointer?
    init(directory: URL = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support/Sticky/Notes")) throws {
        self.directory = directory
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        do {
            let history = directory.appendingPathComponent("history.sqlite3")
            guard sqlite3_open(history.path, &database) == SQLITE_OK else { throw historyError() }
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: history.path)
            try execute("CREATE TABLE IF NOT EXISTS note_versions (note_id TEXT NOT NULL, day TEXT NOT NULL, markdown TEXT NOT NULL, PRIMARY KEY (note_id, day))")
        } catch {
            sqlite3_close(database); database = nil
            throw error
        }
    }
    deinit { sqlite3_close(database) }
    func url(_ id: String) throws -> URL {
        guard !id.isEmpty, id.count <= 80, id.utf8.allSatisfy({ (97...122).contains($0) || (48...57).contains($0) || $0 == 45 }) else {
            throw StickyError("Note IDs use lowercase letters, numbers, and hyphens (up to 80 characters).")
        }
        return directory.appendingPathComponent(id + ".md")
    }
    func read(_ id: String) throws -> Note {
        let url = try url(id)
        let size = try url.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0
        guard size <= 1_048_576 else { throw StickyError("Note exceeds 1 MiB.") }
        return Note(id: id, markdown: try String(contentsOf: url, encoding: .utf8))
    }
    func all() throws -> [Note] {
        try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
            .filter { $0.pathExtension == "md" }.sorted { $0.lastPathComponent < $1.lastPathComponent }
            .map { try read($0.deletingPathExtension().lastPathComponent) }
    }
    func save(_ note: Note) throws {
        _ = try RenderedDocument(note.markdown)
        let url = try url(note.id)
        let files = FileManager.default
        let day = DateFormatter()
        day.locale = Locale(identifier: "en_US_POSIX")
        day.calendar = Calendar(identifier: .gregorian)
        day.timeZone = .current
        day.dateFormat = "yyyy-MM-dd"
        let today = day.string(from: Date())
        try execute("BEGIN IMMEDIATE")
        defer { sqlite3_exec(database, "ROLLBACK", nil, nil, nil) }
        if files.fileExists(atPath: url.path) {
            let modified = try url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate
            if let modified {
                let previous = day.string(from: modified)
                // Preserve notes saved before history was introduced, before replacing them.
                if previous != today {
                    try record(read(note.id), day: previous)
                }
            }
        }
        // Save history first so a failed archive cannot discard the existing note.
        try record(note, day: today)
        try execute("COMMIT")
        try Data(note.markdown.utf8).write(to: url, options: .atomic)
        try files.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
    }
    private func record(_ note: Note, day: String) throws {
        var statement: OpaquePointer?
        defer { sqlite3_finalize(statement) }
        guard sqlite3_prepare_v2(database, "INSERT INTO note_versions (note_id, day, markdown) VALUES (?, ?, ?) ON CONFLICT (note_id, day) DO UPDATE SET markdown = excluded.markdown", -1, &statement, nil) == SQLITE_OK else { throw historyError() }
        let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
        for (index, value) in [note.id, day, note.markdown].enumerated() {
            guard sqlite3_bind_text(statement, Int32(index + 1), value, -1, transient) == SQLITE_OK else { throw historyError() }
        }
        guard sqlite3_step(statement) == SQLITE_DONE else { throw historyError() }
    }
    private func execute(_ sql: String) throws {
        guard sqlite3_exec(database, sql, nil, nil, nil) == SQLITE_OK else { throw historyError() }
    }
    private func historyError() -> StickyError {
        StickyError("Could not save note history: \(String(cString: sqlite3_errmsg(database)))")
    }
    func ensureDefault() throws {
        if try all().isEmpty { try save(Note(id: "focus", markdown: "# Daily Focus\n\n")) }
    }
}
