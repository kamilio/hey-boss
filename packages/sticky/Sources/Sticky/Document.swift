import Foundation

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
    init(directory: URL = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support/Sticky/Notes")) throws {
        self.directory = directory
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    }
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
        let history = directory.appendingPathComponent("History").appendingPathComponent(note.id)
        try files.createDirectory(at: history, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let day = DateFormatter()
        day.locale = Locale(identifier: "en_US_POSIX")
        day.calendar = Calendar(identifier: .gregorian)
        day.timeZone = .current
        day.dateFormat = "yyyy-MM-dd"
        let today = history.appendingPathComponent(day.string(from: Date()) + ".md")
        if files.fileExists(atPath: url.path) {
            let modified = try url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate
            if let modified {
                let previous = history.appendingPathComponent(day.string(from: modified) + ".md")
                // Preserve notes saved before history was introduced, before replacing them.
                if previous != today && !files.fileExists(atPath: previous.path) {
                    try Data(read(note.id).markdown.utf8).write(to: previous, options: .atomic)
                    try files.setAttributes([.posixPermissions: 0o600], ofItemAtPath: previous.path)
                }
            }
        }
        // Save history first so a failed archive cannot discard the existing note.
        for destination in [today, url] {
            try Data(note.markdown.utf8).write(to: destination, options: .atomic)
            try files.setAttributes([.posixPermissions: 0o600], ofItemAtPath: destination.path)
        }
    }
    func ensureDefault() throws {
        if try all().isEmpty { try save(Note(id: "focus", markdown: "# Daily Focus\n\n")) }
    }
}
