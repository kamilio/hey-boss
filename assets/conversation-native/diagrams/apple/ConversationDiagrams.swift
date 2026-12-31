import CConversationDiagrams
import Foundation

public enum ConversationDiagrams {
    public struct RenderError: LocalizedError {
        public let message: String
        public var errorDescription: String? { message }
    }

    public static func mermaid(_ source: String) throws -> Data {
        try render(kind: 1, source: source)
    }

    public static func graphviz(_ source: String) throws -> Data {
        try render(kind: 2, source: source)
    }

    private static func render(kind: UInt32, source: String) throws -> Data {
        try source.utf8CString.withUnsafeBytes { bytes in
            var length = 0
            var success = false
            // utf8CString supplies a valid pointer even for an empty string.
            guard let output = hc_render_diagram(
                kind, bytes.bindMemory(to: UInt8.self).baseAddress!, bytes.count - 1,
                &length, &success
            ) else {
                throw RenderError(message: "The diagram renderer returned no result.")
            }
            let data = Data(bytesNoCopy: output, count: length, deallocator: .custom { pointer, count in
                hc_free_diagram(pointer.assumingMemoryBound(to: UInt8.self), count)
            })
            guard success else {
                throw RenderError(message: String(decoding: data, as: UTF8.self))
            }
            return data
        }
    }
}
