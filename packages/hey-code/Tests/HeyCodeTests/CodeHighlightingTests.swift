import XCTest
@testable import HeyCode

final class CodeHighlightingTests: XCTestCase {
    @MainActor func testMainActorRequestMovesParsingOffTheUIThread() async throws {
        XCTAssertTrue(Thread.isMainThread)
        let result = try await CodeHighlighter.shared.highlight(text: "let value = 42", language: "swift")
        XCTAssertFalse(result.isEmpty)
    }

    func testRustBridgePreservesReferenceColorsAndUTF16Offsets() async throws {
        let source = "let greeting = \"🦀 hello\" // note\nprint(greeting)"
        let spans = try await CodeHighlighter.shared.highlight(text: source, language: "swift")
        for (text, dark, light): (String, UInt32, UInt32) in [
            ("let", 0xff678d, 0xb12251), ("hello", 0x5ecc71, 0x106a2b),
            ("// note", 0x737373, 0x5c5c5c), ("print", 0x9d6afb, 0x693acf),
        ] {
            let range = (source as NSString).range(of: text)
            let span = try XCTUnwrap(spans.first { $0.location <= range.location && $0.location + $0.length >= NSMaxRange(range) })
            XCTAssertEqual(span.dark, dark, text); XCTAssertEqual(span.light, light, text)
        }
        XCTAssertEqual(spans.first?.location, 0)
        XCTAssertEqual(spans.last.map { $0.location + $0.length }, source.utf16.count)
        for (previous, next) in zip(spans, spans.dropFirst()) {
            XCTAssertLessThanOrEqual(previous.location + previous.length, next.location)
        }
    }

    func testBridgeDoesNotTruncateEmbeddedNULAndHonorsLanguageAliases() async throws {
        let source = "let left = 1\0\nlet right = 42"
        let spans = try await CodeHighlighter.shared.highlight(text: source, language: "swift")
        let number = try XCTUnwrap(spans.last)
        XCTAssertEqual(number.location, (source as NSString).range(of: "42").location)
        XCTAssertEqual(number.length, 2); XCTAssertEqual(number.dark, 0x68cdf2)
        let rust = try await CodeHighlighter.shared.highlight(text: "let value = 42;", language: "rust")
        let alias = try await CodeHighlighter.shared.highlight(text: "let value = 42;", language: "RS")
        XCTAssertEqual(alias, rust)
        let plain = try await CodeHighlighter.shared.highlight(text: source, language: "text")
        XCTAssertFalse(plain.isEmpty)
        XCTAssertTrue(plain.allSatisfy { $0.dark == 0xfafafa && $0.light == 0x0a0a0a })
        for language in ["", "plaintext", "unknown-language"] {
            let fallback = try await CodeHighlighter.shared.highlight(text: source, language: language)
            XCTAssertEqual(fallback, plain)
        }
    }

    func testOversizedInputReturnsAnErrorWithoutBreakingFollowingRequests() async throws {
        do {
            _ = try await CodeHighlighter.shared.highlight(text: String(repeating: "🦀", count: 10_001), language: "swift")
            XCTFail("The UTF-16 limit must apply before parsing")
        } catch is CodeError {}
        let spans = try await CodeHighlighter.shared.highlight(text: "let value = 42", language: "swift")
        XCTAssertFalse(spans.isEmpty)
    }

    func testNativeBridgeLatencyIncludesJSONAndSwiftDecoding() async throws {
        let fixtures = [
            ("typical-2k", "swift", 2_000, "let value = \"Hello\"; print(value) // comment\n"),
            ("typical-20k", "swift", 20_000, "let value = \"Hello\"; print(value) // comment\n"),
            ("dense-20k", "javascript", 20_000, "const a=\"x\";()=>({x:1,y:\"z\"});"),
        ]
        for (name, language, count, line) in fixtures {
            let source = String(String(repeating: line, count: count / line.count + 1).prefix(count))
            _ = try await CodeHighlighter.shared.highlight(text: source, language: language)
            var times: [Double] = [], spans = 0
            for _ in 0..<30 {
                let start = ProcessInfo.processInfo.systemUptime
                let result = try await CodeHighlighter.shared.highlight(text: source, language: language)
                times.append((ProcessInfo.processInfo.systemUptime - start) * 1_000)
                spans = result.count
                XCTAssertLessThanOrEqual(result.last.map { $0.location + $0.length } ?? 0, count)
            }
            XCTAssertGreaterThan(spans, 0)
            print("NATIVE_HIGHLIGHT_BRIDGE fixture=\(name) utf16=\(count) spans=\(spans) p95_ms=\(times.sorted()[28]) includes_json_and_swift_decode=true")
        }
    }
}
