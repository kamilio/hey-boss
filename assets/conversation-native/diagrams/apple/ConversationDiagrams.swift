import CConversationDiagrams
import Foundation

public enum ConversationDiagrams {
    public struct DrawingStyle: Encodable, Sendable {
        public let fontFamily: String?
        public let ink: String?
        public let fill: String?
        public let paper: String?
        public let strokeWidth: Double?
        public let roughness: Double?
        public let seed: UInt32?

        public static let classic = DrawingStyle()
        public static let sketch = DrawingStyle(
            fontFamily: "Gallery Ink, Chalkboard SE, Bradley Hand, Segoe Print, Comic Sans MS, cursive",
            ink: "#20232b", fill: "#e2edff", paper: "#fffdf7",
            strokeWidth: 2, roughness: 1.2, seed: 7
        )

        public init(
            fontFamily: String? = nil, ink: String? = nil, fill: String? = nil,
            paper: String? = nil, strokeWidth: Double? = nil,
            roughness: Double? = nil, seed: UInt32? = nil
        ) {
            self.fontFamily = fontFamily
            self.ink = ink
            self.fill = fill
            self.paper = paper
            self.strokeWidth = strokeWidth
            self.roughness = roughness
            self.seed = seed
        }
    }

    public struct RenderError: LocalizedError {
        public let message: String
        public var errorDescription: String? { message }
    }

    public static func mermaid(_ source: String, drawingStyle: DrawingStyle = .classic) throws -> Data {
        try render(kind: 1, source: source, drawingStyle: drawingStyle)
    }

    public static func graphviz(_ source: String, drawingStyle: DrawingStyle = .classic) throws -> Data {
        try render(kind: 2, source: source, drawingStyle: drawingStyle)
    }

    private static func render(kind: UInt32, source: String, drawingStyle: DrawingStyle) throws -> Data {
        let style: Data
        do {
            style = try JSONEncoder().encode(drawingStyle)
        } catch {
            throw RenderError(message: "Invalid drawing style: \(error.localizedDescription)")
        }
        return try source.utf8CString.withUnsafeBytes { bytes in
            var length = 0
            var success = false
            // utf8CString supplies a valid pointer even for an empty string.
            let output = style.withUnsafeBytes { styleBytes in
                hc_render_diagram_with_style(
                    kind, bytes.bindMemory(to: UInt8.self).baseAddress!, bytes.count - 1,
                    styleBytes.bindMemory(to: UInt8.self).baseAddress, styleBytes.count,
                    &length, &success
                )
            }
            guard let output else {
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
