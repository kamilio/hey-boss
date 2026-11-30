import AppKit
import XCTest
@testable import HeyCode

final class CodeLanguageIconTests: XCTestCase {
    private struct Reference: Decodable {
        let token: String, id: String, label: String, icon: String
        let light: UInt32, dark: UInt32
    }
    @MainActor func testReferenceResolutionAndEveryVectorAsset() throws {
        // Recorded from T3 Nightly's actual resolver and SVG paints, independently of the Swift port.
        let fixture = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Fixtures/native-code-language-icons.json")
        let references = try JSONDecoder().decode([Reference].self, from: Data(contentsOf: fixture))
        var icons = Set<String>()
        for expected in references {
            let language = CodeLanguage.current(expected.token)
            XCTAssertEqual(language.id, expected.id, expected.token)
            XCTAssertEqual(language.label, expected.label, expected.token)
            XCTAssertEqual(language.icon, expected.icon, expected.token)
            XCTAssertEqual(language.light, expected.light, expected.token)
            XCTAssertEqual(language.dark, expected.dark, expected.token)
            for appearance in [NSAppearance.Name.aqua, .darkAqua] {
                let appearance = try XCTUnwrap(NSAppearance(named: appearance))
                let image = language.image(for: appearance)
                XCTAssertEqual(image.isTemplate, expected.icon != "pnpm", expected.token)
                XCTAssertTrue(image.representations.contains { $0 is NSPDFImageRep }, expected.token)
                XCTAssertTrue(image === language.image(for: appearance), "Images must be reused across repeated rows")
            }
            icons.insert(expected.icon)
        }
        XCTAssertEqual(references.count, 418)
        XCTAssertEqual(icons.count, 74)
    }

    func testLongDottedAndUnicodeTagsKeepSuffixPrecedenceWithoutQuadraticWork() {
        for (suffix, icon) in [("mdx.tsx", "markdown"), ("mdx.tsx.lua", "lua"), ("swift?query", "default")] {
            for size in [10_000, 100_000] {
                let token = String(repeating: "é.", count: size / 2) + suffix
                var times: [Double] = []
                for _ in 0..<30 {
                    let start = ProcessInfo.processInfo.systemUptime
                    let language = CodeLanguage.current(token)
                    times.append((ProcessInfo.processInfo.systemUptime - start) * 1_000)
                    XCTAssertEqual(language.id, token)
                    XCTAssertEqual(language.icon, icon)
                }
                print("NATIVE_LANGUAGE_ICON_LOOKUP utf16=\(token.utf16.count) suffix=\(suffix) p95_ms=\(times.sorted()[28])")
            }
        }
        for token in ["__proto__", "constructor", "toString"] {
            XCTAssertEqual(CodeLanguage.current(token).icon, "default", "JavaScript object properties must not become native icon mappings")
        }
    }
}
