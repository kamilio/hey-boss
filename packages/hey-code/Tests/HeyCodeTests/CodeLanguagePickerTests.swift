import XCTest
@testable import HeyCode

final class CodeLanguagePickerTests: XCTestCase {
    func testLanguagesOutsideTheMenuResolveIconsWithoutChangingTheirIdentity() {
        for (token, canonical) in [("luau", "lua"), ("ex", "elixir"), ("xsd", "xml")] {
            let current = CodeLanguage.current(token + " title=example")
            let reference = CodeLanguage.current(canonical)
            XCTAssertEqual(current.id, token)
            XCTAssertEqual(current.label, token)
            XCTAssertEqual(current.icon, reference.icon)
            XCTAssertEqual(current.light, reference.light)
            XCTAssertEqual(current.dark, reference.dark)
            XCTAssertEqual(CodeLanguage.choices(rawInfo: token, query: "").first, current)
            XCTAssertNil(CodeLanguage.replacingInfo(token + " title=example", with: token))
        }
    }

    func testLanguageMetadataUsesReferenceWhitespaceAndPreservesItsSuffix() {
        XCTAssertEqual(CodeLanguage.current("\u{FEFF}swift title=x").id, "swift")
        XCTAssertEqual(CodeLanguage.current("\u{0085}swift").id, "\u{0085}swift")
        XCTAssertEqual(CodeLanguage.current("swift\u{0085}metadata").id, "swift\u{0085}metadata")
        XCTAssertEqual(CodeLanguage.token(in: " \u{0301}swift title=x"), "\u{0301}swift")
        XCTAssertEqual(CodeLanguage.replacingInfo("\u{FEFF}swift\u{00A0}title=x", with: "rust"), "\u{FEFF}rust\u{00A0}title=x")
        XCTAssertEqual(CodeLanguage.replacingInfo("swift\u{0085}metadata title=x", with: "rust"), "rust title=x")
        XCTAssertEqual(CodeLanguage.replacingInfo("\u{FEFF}swift\u{FEFF}", with: ""), "")
    }

    func testAliasesAndUnchangedSelectionPreserveSource() {
        XCTAssertEqual(CodeLanguage.catalog.count, 43)
        XCTAssertEqual(Set(CodeLanguage.catalog.map(\.id)).count, 43)
        for alias in ["rs", "RS", "Rust"] {
            XCTAssertEqual(CodeLanguage.current("  \(alias) title=x").id, "rust")
            XCTAssertNil(CodeLanguage.replacingInfo("  \(alias) title=x", with: "rust"))
        }
        XCTAssertEqual(CodeLanguage.current("system-verilog").id, "systemverilog")
        XCTAssertEqual(CodeLanguage.current("C++").id, "cpp")
        XCTAssertEqual(CodeLanguage.current("plaintext").id, "")
    }
    func testLanguageChangePreservesWhitespaceAndSuffix() {
        XCTAssertEqual(CodeLanguage.replacingInfo("  RS title=x", with: "swift"), "  swift title=x")
        XCTAssertEqual(CodeLanguage.replacingInfo("\tRS\tfile=é.swift  ", with: "python"), "\tpython\tfile=é.swift  ")
        XCTAssertEqual(CodeLanguage.replacingInfo("  RS title=x", with: ""), "  text title=x")
        XCTAssertEqual(CodeLanguage.replacingInfo("  RS  ", with: ""), "")
        XCTAssertEqual(CodeLanguage.replacingInfo("  ", with: "rust"), "  rust")
        XCTAssertEqual(CodeLanguage.replacingInfo("custom-language meta", with: "go"), "go meta")
    }
    func testUnknownLanguageRemainsSelectedAndSearchUsesCatalogOrder() {
        let unknown = CodeLanguage.choices(rawInfo: "  StrangeLang file=x", query: "")
        XCTAssertEqual(unknown.count, 44)
        XCTAssertEqual(unknown.first?.id, "StrangeLang")
        XCTAssertEqual(unknown.first?.label, "StrangeLang")
        XCTAssertEqual(unknown.first?.icon, "default")
        XCTAssertEqual(CodeLanguage.choices(rawInfo: "StrangeLang", query: " strange ").map(\.id), ["StrangeLang"])
        XCTAssertEqual(CodeLanguage.choices(rawInfo: "rust", query: " SCRIPT ").map(\.id), ["javascript", "typescript"])
        XCTAssertEqual(CodeLanguage.choices(rawInfo: "rust", query: "c#").map(\.id), ["csharp"])
        XCTAssertEqual(CodeLanguage.choices(rawInfo: "rust", query: " ").first?.id, "")
        XCTAssertTrue(CodeLanguage.choices(rawInfo: "rust", query: "no-such-language").isEmpty)
    }
}
