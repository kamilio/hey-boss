import Foundation

public enum RecordedLoops {
    public static var directory: URL {
        FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Movies/Hey Camera", isDirectory: true)
    }
    public static func contains(_ url: URL) -> Bool {
        url.standardizedFileURL.deletingLastPathComponent() == directory.standardizedFileURL
    }
    public static func recordings(in directory: URL = directory) -> [URL] {
        let keys: Set<URLResourceKey> = [.creationDateKey, .isRegularFileKey, .fileSizeKey]
        let files = (try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: Array(keys), options: .skipsHiddenFiles)) ?? []
        return files.compactMap { url -> (URL, Date)? in
            guard url.pathExtension.lowercased() == "mov", let values = try? url.resourceValues(forKeys: keys),
                  values.isRegularFile == true, (values.fileSize ?? 0) > 0 else { return nil }
            return (url, values.creationDate ?? .distantPast)
        }.sorted { $0.1 > $1.1 }.map(\.0)
    }
}
