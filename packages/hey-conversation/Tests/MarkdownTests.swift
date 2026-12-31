import XCTest
import UIKit
import SwiftUI
@testable import HeyConversation

final class MarkdownTests: XCTestCase {
    func testPronunciationMarkupKeepsThePracticePhraseAndLiteralExamples() throws {
        let examples = [
            ("Try <pronounce>**fresh** bread</pronounce>.", "Try fresh bread."),
            ("<PRONOUNCE>fresh bread</PRONOUNCE>", "fresh bread"),
            ("`<pronounce>code</pronounce>`", "<pronounce>code</pronounce>"),
            ("&lt;pronounce&gt;example&lt;/pronounce&gt;", "<pronounce>example</pronounce>"),
            ("```xml\n<pronounce>code</pronounce>\n```", "<pronounce>code</pronounce>"),
        ]
        for (source, expected) in examples {
            let rendered = conversationMarkdown(try AttributedString(markdown: source), traits: UITraitCollection(preferredContentSizeCategory: .large))
            XCTAssertEqual(rendered.string, expected)
        }
    }

    private func table(_ source: String) throws -> [[AttributedString]] {
        let blocks = conversationMarkdownBlocks(source)
        XCTAssertEqual(blocks.count, 1)
        guard case .table(let rows) = try XCTUnwrap(blocks.first) else {
            throw ConversationError("Expected a Markdown table.")
        }
        return rows
    }

    func testSparseTableKeepsEmptyColumnsAndRows() throws {
        let rows = try table("| A | B | C |\n| --- | --- | --- |\n| | x | y |\n| z | | q |\n| | | |\n| w | r | |")
        XCTAssertEqual(rows.map { $0.map { String($0.characters) } }, [
            ["A", "B", "C"], ["", "x", "y"], ["z", "", "q"], ["", "", ""], ["w", "r", ""],
        ])
    }

    func testTablesStayBetweenTheirOriginalProse() throws {
        let blocks = conversationMarkdownBlocks("Before.\n\n| A | B |\n| --- | --- |\n| x | y |\n\nBetween.\n\n| C | D |\n| --- | --- |\n| z | q |\n\nAfter.")
        XCTAssertEqual(blocks.count, 5)
        for (index, value) in [(0, "Before."), (2, "Between."), (4, "After.")] {
            guard case .text(let text) = blocks[index] else { return XCTFail("Missing original prose") }
            XCTAssertEqual(String(text.characters), value)
        }
        guard case .table(let first) = blocks[1], case .table(let second) = blocks[3] else { return XCTFail("Missing table") }
        XCTAssertEqual(String(first[1][0].characters), "x")
        XCTAssertEqual(String(second[1][0].characters), "z")
    }

    @MainActor func testTableCellsKeepInlineFormattingLinksAndAlignment() throws {
        let rows = try table("| Name | Status | Link |\n| :--- | :---: | ---: |\n| **Project** and `code` | *Ready* | [Open](https://example.com) |")
        let traits = UITraitCollection(preferredContentSizeCategory: .large)
        let name = conversationMarkdown(rows[1][0], traits: traits)
        XCTAssertEqual(name.string, "Project and code")
        let bold = try XCTUnwrap(name.attribute(.font, at: 0, effectiveRange: nil) as? UIFont)
        XCTAssertTrue(bold.fontDescriptor.symbolicTraits.contains(.traitBold))
        let code = try XCTUnwrap(name.attribute(.font, at: name.length - 1, effectiveRange: nil) as? UIFont)
        XCTAssertTrue(code.fontDescriptor.symbolicTraits.contains(.traitMonoSpace))
        let status = conversationMarkdown(rows[1][1], traits: traits)
        XCTAssertEqual((status.attribute(.paragraphStyle, at: 0, effectiveRange: nil) as? NSParagraphStyle)?.alignment, .center)
        let link = conversationMarkdown(rows[1][2], traits: traits)
        XCTAssertEqual(link.attribute(.link, at: 0, effectiveRange: nil) as? URL, URL(string: "https://example.com"))
        XCTAssertEqual((link.attribute(.paragraphStyle, at: 0, effectiveRange: nil) as? NSParagraphStyle)?.alignment, .right)
    }

    @MainActor func testLongCellsWrapWithoutMovingTheirNeighbors() throws {
        let content = "A long project name that needs several lines on a phone, with another sentence after it."
        let rows = try table("| Name | Status |\n| --- | --- |\n| \(content) | Ready |")
        XCTAssertEqual(String(rows[1][0].characters), content)
        XCTAssertEqual(String(rows[1][1].characters), "Ready")
        for category in [UIContentSizeCategory.large, .accessibilityExtraExtraExtraLarge] {
            let rendered = conversationMarkdown(rows[1][0], traits: UITraitCollection(preferredContentSizeCategory: category))
            let view = UITextView()
            view.isScrollEnabled = false; view.textContainerInset = .zero; view.textContainer.lineFragmentPadding = 0
            view.attributedText = rendered
            let size = view.sizeThatFits(CGSize(width: 136, height: CGFloat.greatestFiniteMagnitude))
            XCTAssertLessThanOrEqual(size.width, 136)
            XCTAssertGreaterThan(size.height, 44)
            XCTAssertEqual(view.text, content)
        }
    }

    @MainActor func testNonTableParagraphsListsAndCodeKeepTheirText() throws {
        let blocks = conversationMarkdownBlocks("# Heading\n\nParagraph with **bold**.\n\n- First\n- Second\n\n```swift\nlet value = 1\n\nprint(value)\n```")
        XCTAssertEqual(blocks.count, 1)
        guard case .text(let text) = try XCTUnwrap(blocks.first) else { return XCTFail("Expected prose") }
        let rendered = conversationMarkdown(text, traits: UITraitCollection(preferredContentSizeCategory: .large))
        XCTAssertEqual(rendered.string, "Heading\nParagraph with bold.\n•\tFirst\n•\tSecond\nlet value = 1\n\nprint(value)")
    }

    @MainActor func testGeneratedListMarkersDoNotInheritBodyLinks() throws {
        let url = try XCTUnwrap(URL(string: "https://example.com/reference"))
        for prefix in ["- ", "123456789. "] {
            let parsed = try AttributedString(markdown: prefix + "[Linked body](\(url.absoluteString))")
            let rendered = conversationMarkdown(parsed, traits: UITraitCollection(preferredContentSizeCategory: .large))
            let body = (rendered.string as NSString).range(of: "Linked body")
            XCTAssertNotEqual(body.location, NSNotFound)
            XCTAssertGreaterThan(body.location, 0)
            rendered.enumerateAttribute(.link, in: NSRange(location: 0, length: body.location)) { link, _, _ in
                XCTAssertNil(link, "Generated marker and tab must remain plain text.")
            }
            rendered.enumerateAttribute(.link, in: body) { link, _, _ in XCTAssertEqual(link as? URL, url) }
        }
    }

    @MainActor func testTableHeightComesFromItsRowsInsteadOfTheViewport() {
        let host = UIHostingController(rootView: ConversationMessage(text: "Before.\n\n| A | B |\n| --- | --- |\n| x | y |\n\nAfter."))
        let short = host.sizeThatFits(in: CGSize(width: 335, height: 200))
        let tall = host.sizeThatFits(in: CGSize(width: 335, height: 1000))
        XCTAssertEqual(short.height, tall.height, accuracy: 1)
        XCTAssertGreaterThan(short.height, 60)
        XCTAssertLessThan(short.height, 200)
    }

    @MainActor func testMountedTextHeightTracksContentWidthAndDynamicType() throws {
        let url = try XCTUnwrap(Bundle(for: Self.self).url(forResource: "mixed-streaming-performance", withExtension: "md"))
        let source = try String(contentsOf: url, encoding: .utf8)
        let table = try XCTUnwrap(source.range(of: "| Option |"))
        let long = String(source[..<table.lowerBound])
        let short = try XCTUnwrap(long.components(separatedBy: "\n\n").dropFirst().first)
        func content(_ text: String, _ width: CGFloat, _ size: DynamicTypeSize) -> some View {
            ScrollView { ConversationMessage(text: text).frame(width: width) }
                .environment(\.dynamicTypeSize, size)
        }
        let host = UIHostingController(rootView: content(long, 335, .large))
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 700, height: 667))
        window.rootViewController = host
        window.isHidden = false
        defer { window.isHidden = true }
        func textViews(_ view: UIView) -> [UITextView] {
            (view as? UITextView).map { [$0] } ?? view.subviews.flatMap(textViews)
        }
        var originalView: UITextView?
        func check(_ text: String, _ width: CGFloat, _ size: DynamicTypeSize, _ category: UIContentSizeCategory) throws -> CGFloat {
            host.traitOverrides.preferredContentSizeCategory = category
            host.rootView = content(text, width, size)
            host.view.setNeedsLayout()
            _ = host.sizeThatFits(in: CGSize(width: 700, height: 667))
            host.view.layoutIfNeeded()
            RunLoop.main.run(until: Date().addingTimeInterval(0.05))
            host.view.layoutIfNeeded()
            let view = try XCTUnwrap(textViews(host.view).first)
            if let originalView { XCTAssertTrue(view === originalView) } else { originalView = view }
            XCTAssertEqual(view.traitCollection.preferredContentSizeCategory, category)
            XCTAssertEqual(view.bounds.width, width, accuracy: 0.5)
            let allocated = view.bounds.height
            let fresh = view.sizeThatFits(CGSize(width: width, height: CGFloat.greatestFiniteMagnitude)).height
            XCTAssertEqual(allocated, fresh, accuracy: 0.5, "Mounted text must use the current native height.")
            for _ in 0..<3 {
                _ = host.sizeThatFits(in: CGSize(width: 700, height: 667))
                host.view.layoutIfNeeded()
                XCTAssertEqual(view.bounds.height, allocated, accuracy: 0.5, "Identical sizing must remain stable.")
            }
            return allocated
        }
        let narrow = try check(long, 335, .large, .large)
        let wide = try check(long, 600, .large, .large)
        XCTAssertLessThan(wide, narrow)
        XCTAssertEqual(try check(long, 335, .large, .large), narrow, accuracy: 0.5)
        let accessible = try check(long, 335, .accessibility5, .accessibilityExtraExtraExtraLarge)
        XCTAssertGreaterThan(accessible, narrow)
        XCTAssertEqual(try check(long, 335, .large, .large), narrow, accuracy: 0.5)
        XCTAssertLessThan(try check(short, 335, .large, .large), narrow)
        XCTAssertEqual(try check(long, 335, .large, .large), narrow, accuracy: 0.5)
    }

    @MainActor func testStreamingAppendKeepsSelectedTextWithoutSelectingReplacementText() throws {
        let original = "Family 👨‍👩‍👧‍👦 — select **this phrase** while a response streams."
        let host = UIHostingController(rootView: ConversationMessage(text: original))
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 335, height: 500))
        window.rootViewController = host
        window.isHidden = false
        defer { window.isHidden = true }
        func layout() {
            host.view.setNeedsLayout()
            host.view.layoutIfNeeded()
            RunLoop.main.run(until: Date().addingTimeInterval(0.05))
            host.view.layoutIfNeeded()
        }
        func textViews(_ view: UIView) -> [UITextView] {
            (view as? UITextView).map { [$0] } ?? view.subviews.flatMap(textViews)
        }
        layout()
        let view = try XCTUnwrap(textViews(host.view).first)
        let selected = (view.text as NSString).range(of: "this phrase")
        XCTAssertNotEqual(selected.location, NSNotFound)
        view.selectedRange = selected

        host.rootView = ConversationMessage(text: original + " More words arrive.")
        layout()
        XCTAssertTrue(try XCTUnwrap(textViews(host.view).first) === view)
        XCTAssertEqual(view.selectedRange, selected)
        XCTAssertEqual(view.text(in: try XCTUnwrap(view.selectedTextRange)), "this phrase")

        host.rootView = ConversationMessage(text: "Family 👨‍👩‍👧‍👦 — select **this phrase**.")
        layout()
        XCTAssertTrue(try XCTUnwrap(textViews(host.view).first) === view)
        XCTAssertEqual(view.selectedRange, selected, "Shrinking the suffix must preserve selection after a multi-scalar emoji.")
        XCTAssertEqual(view.text(in: try XCTUnwrap(view.selectedTextRange)), "this phrase")

        host.rootView = ConversationMessage(text: "Another complete reply with no shared highlighted words.")
        layout()
        XCTAssertEqual(view.selectedRange.length, 0)
    }

    @MainActor func testStreamingTableRecognitionKeepsSelectionInPrecedingParagraph() throws {
        let url = try XCTUnwrap(Bundle(for: Self.self).url(forResource: "streaming-table-selection", withExtension: "md"))
        let complete = try String(contentsOf: url, encoding: .utf8)
        let delimiter = try XCTUnwrap(complete.range(of: "| --- | --- |"))
        let original = String(complete[..<delimiter.lowerBound])
        XCTAssertEqual(conversationMarkdownBlocks(original).count, 1, "Before the delimiter arrives, the header is ordinary prose.")
        let blocks = conversationMarkdownBlocks(complete)
        guard blocks.count == 3 else { return XCTFail("Expected prose, table, and trailing prose.") }
        guard case .table = blocks[1] else { return XCTFail("The delimiter must turn the header into a table.") }
        let host = UIHostingController(rootView: ConversationMessage(text: original))
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 335, height: 500))
        window.rootViewController = host
        window.isHidden = false
        defer { window.isHidden = true }
        func layout() {
            host.view.setNeedsLayout()
            host.view.layoutIfNeeded()
            RunLoop.main.run(until: Date().addingTimeInterval(0.05))
            host.view.layoutIfNeeded()
        }
        func textViews(_ view: UIView) -> [UITextView] {
            (view as? UITextView).map { [$0] } ?? view.subviews.flatMap(textViews)
        }
        layout()
        let view = try XCTUnwrap(textViews(host.view).first)
        XCTAssertTrue(view.text.contains("| Option | State |"))
        let previousLength = view.text.utf16.count
        let selected = (view.text as NSString).range(of: "Ready")
        XCTAssertNotEqual(selected.location, NSNotFound)
        view.selectedRange = selected

        host.rootView = ConversationMessage(text: complete)
        layout()
        XCTAssertTrue(try XCTUnwrap(textViews(host.view).first) === view)
        XCTAssertLessThan(view.text.utf16.count, previousLength, "The recognized table must leave the preceding text block.")
        XCTAssertEqual(view.text, "Ready for a focused conversation.")
        XCTAssertEqual(view.selectedRange, selected, "A table arriving after the selection must not clear it.")
        XCTAssertEqual(view.text(in: try XCTUnwrap(view.selectedTextRange)), "Ready")
    }

    @MainActor func testNestedListsKeepEveryGlyphInsidePhoneWidthAtLargestTextSize() throws {
        let items = (1...6).map { "Level \($0) stays readable." }
        let markdown = items.enumerated().map { String(repeating: "  ", count: $0.offset) + "- " + $0.element }.joined(separator: "\n")
        let host = UIHostingController(rootView: ConversationMessage(text: markdown)
            .environment(\.dynamicTypeSize, .accessibility5).frame(width: 335))
        host.traitOverrides.preferredContentSizeCategory = .accessibilityExtraExtraExtraLarge
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 375, height: 800))
        window.rootViewController = host
        window.isHidden = false
        defer { window.isHidden = true }
        host.view.setNeedsLayout()
        host.view.layoutIfNeeded()
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        host.view.layoutIfNeeded()
        func textViews(_ view: UIView) -> [UITextView] {
            (view as? UITextView).map { [$0] } ?? view.subviews.flatMap(textViews)
        }
        let view = try XCTUnwrap(textViews(host.view).first)
        XCTAssertEqual(view.traitCollection.preferredContentSizeCategory, .accessibilityExtraExtraExtraLarge)
        XCTAssertEqual(view.bounds.width, 335, accuracy: 1)
        let font = try XCTUnwrap(view.attributedText.attribute(.font, at: 0, effectiveRange: nil) as? UIFont)
        XCTAssertGreaterThan(font.pointSize, 40)
        let width = view.bounds.width
        XCTAssertNotNil(view.textLayoutManager)
        for item in items {
            let characters = (view.text as NSString).range(of: item)
            XCTAssertNotEqual(characters.location, NSNotFound)
            for offset in characters.location..<NSMaxRange(characters) {
                let character = (view.text as NSString).substring(with: NSRange(location: offset, length: 1))
                guard !character.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { continue }
                let start = try XCTUnwrap(view.position(from: view.beginningOfDocument, offset: offset))
                let end = try XCTUnwrap(view.position(from: start, offset: 1))
                let range = try XCTUnwrap(view.textRange(from: start, to: end))
                let bounds = view.firstRect(for: range)
                XCTAssertGreaterThan(bounds.width, 0, "\(item): \(character)")
                XCTAssertGreaterThan(bounds.height, 0, "\(item): \(character)")
                XCTAssertGreaterThanOrEqual(bounds.minX, 0, "\(item): \(character)")
                XCTAssertLessThanOrEqual(bounds.maxX, width, "\(item): \(character)")
            }
        }
        let selected = (view.text as NSString).range(of: "Level 2")
        view.selectedRange = selected
        let original = conversationMarkdown(try AttributedString(markdown: markdown), traits: view.traitCollection)
        let originalStyle = try XCTUnwrap(original.attribute(.paragraphStyle, at: original.length - 1, effectiveRange: nil) as? NSParagraphStyle)
        host.rootView = ConversationMessage(text: markdown)
            .environment(\.dynamicTypeSize, .accessibility5).frame(width: 1000)
        host.view.setNeedsLayout()
        host.view.layoutIfNeeded()
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        host.view.layoutIfNeeded()
        XCTAssertTrue(try XCTUnwrap(textViews(host.view).first) === view)
        XCTAssertEqual(view.bounds.width, 1000, accuracy: 1)
        let expandedStyle = try XCTUnwrap(view.attributedText.attribute(.paragraphStyle, at: view.attributedText.length - 1, effectiveRange: nil) as? NSParagraphStyle)
        XCTAssertEqual(expandedStyle.headIndent, originalStyle.headIndent)
        XCTAssertEqual(expandedStyle.firstLineHeadIndent, originalStyle.firstLineHeadIndent)
        XCTAssertEqual(view.selectedRange, selected)
        XCTAssertEqual(view.text, original.string)
        XCTAssertNotNil(view.textLayoutManager)
    }

    @MainActor func testOrderedListItemsWithWideNumbersRemainVisible() throws {
        let flatItems = ["First item stays readable.", "Second item stays readable.", "Third item stays readable."]
        let continuation = "Continuation stays readable."
        let flat = "98. **\(flatItems[0])**\n\n    \(continuation)\n\n99. \(flatItems[1])\n100. \(flatItems[2])"
        let nestedItems = (1...6).map { "Level \($0) stays readable." }
        var nested = "", indentation = 0
        for (index, number) in [1, 99, 100, 9, 999, 123456789].enumerated() {
            let marker = "\(number). "
            nested += String(repeating: " ", count: indentation) + marker + nestedItems[index] + "\n\n"
            indentation += marker.count
        }
        nested += "\n" + String(repeating: " ", count: indentation) + continuation
        let deepWide = nestedItems.enumerated().map {
            String(repeating: "   ", count: $0.offset) + ($0.offset == 5 ? "123456789. " : "1. ") + $0.element
        }.joined(separator: "\n\n") + "\n\n" + String(repeating: " ", count: 26) + continuation
        for (markdown, items, parent) in [(flat, flatItems + [continuation], flatItems[0]), (nested, nestedItems + [continuation], nestedItems[5]), (deepWide, nestedItems + [continuation], nestedItems[5])] {
            for (size, category) in [(DynamicTypeSize.large, UIContentSizeCategory.large), (.accessibility5, .accessibilityExtraExtraExtraLarge)] {
                let host = UIHostingController(rootView: ConversationMessage(text: markdown)
                    .environment(\.dynamicTypeSize, size).frame(width: 335))
                host.traitOverrides.preferredContentSizeCategory = category
                let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 375, height: 800))
                window.rootViewController = host
                window.isHidden = false
                defer { window.isHidden = true }
                host.view.setNeedsLayout()
                host.view.layoutIfNeeded()
                RunLoop.main.run(until: Date().addingTimeInterval(0.05))
                host.view.layoutIfNeeded()
                func textViews(_ view: UIView) -> [UITextView] {
                    (view as? UITextView).map { [$0] } ?? view.subviews.flatMap(textViews)
                }
                let view = try XCTUnwrap(textViews(host.view).first)
                XCTAssertNotNil(view.textLayoutManager)
                let marker = (view.text as NSString).range(of: "123456789.")
                if markdown != flat { XCTAssertNotEqual(marker.location, NSNotFound, "The nested fixture must actually render its wide ordinal.") }
                if marker.location != NSNotFound {
                    var bounds = [CGRect]()
                    for offset in marker.location..<NSMaxRange(marker) {
                        let start = try XCTUnwrap(view.position(from: view.beginningOfDocument, offset: offset))
                        let end = try XCTUnwrap(view.position(from: start, offset: 1))
                        let glyph = view.firstRect(for: try XCTUnwrap(view.textRange(from: start, to: end)))
                        XCTAssertGreaterThan(glyph.width, 0)
                        XCTAssertGreaterThanOrEqual(glyph.minX, 0)
                        XCTAssertLessThanOrEqual(glyph.maxX, view.bounds.width, "Nested ordinal must fit within the phone.")
                        bounds.append(glyph)
                    }
                    XCTAssertEqual(try XCTUnwrap(bounds.first).minY, try XCTUnwrap(bounds.last).minY, accuracy: 1,
                        "A nested ordinal must remain intact on one line.")
                }
                let parentRange = (view.text as NSString).range(of: parent)
                let continuationRange = (view.text as NSString).range(of: continuation)
                let parentStyle = try XCTUnwrap(view.attributedText.attribute(.paragraphStyle, at: parentRange.location, effectiveRange: nil) as? NSParagraphStyle)
                let continuationStyle = try XCTUnwrap(view.attributedText.attribute(.paragraphStyle, at: continuationRange.location, effectiveRange: nil) as? NSParagraphStyle)
                XCTAssertEqual(continuationStyle.headIndent, parentStyle.headIndent)
                XCTAssertEqual(continuationStyle.firstLineHeadIndent, parentStyle.headIndent)

                for item in items {
                    let characters = (view.text as NSString).range(of: item)
                    XCTAssertNotEqual(characters.location, NSNotFound)
                    for offset in characters.location..<NSMaxRange(characters) {
                        let character = (view.text as NSString).substring(with: NSRange(location: offset, length: 1))
                        guard !character.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { continue }
                        let start = try XCTUnwrap(view.position(from: view.beginningOfDocument, offset: offset))
                        let end = try XCTUnwrap(view.position(from: start, offset: 1))
                        let bounds = view.firstRect(for: try XCTUnwrap(view.textRange(from: start, to: end)))
                        XCTAssertGreaterThan(bounds.width, 0, "\(item): \(character)")
                        XCTAssertGreaterThanOrEqual(bounds.minX, 0, "\(item): \(character)")
                        XCTAssertLessThanOrEqual(bounds.maxX, view.bounds.width, "\(item): \(character)")
                    }
                }
            }
        }
    }

    @MainActor func testWideNumberDoesNotIndentAnUnrelatedTopLevelBullet() throws {
        let markdown = "Reference paragraph.\n\n123456789. Wide number.\n\n           Continuation remains readable.\n\nAnother paragraph.\n\n- Plain bullet."
        for (size, category) in [(DynamicTypeSize.large, UIContentSizeCategory.large), (.accessibility5, .accessibilityExtraExtraExtraLarge)] {
            let host = UIHostingController(rootView: ConversationMessage(text: markdown)
                .environment(\.dynamicTypeSize, size).frame(width: 335))
            host.traitOverrides.preferredContentSizeCategory = category
            let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 375, height: 800))
            window.rootViewController = host
            window.isHidden = false
            defer { window.isHidden = true }
            host.view.setNeedsLayout()
            host.view.layoutIfNeeded()
            RunLoop.main.run(until: Date().addingTimeInterval(0.05))
            host.view.layoutIfNeeded()
            func textViews(_ view: UIView) -> [UITextView] {
                (view as? UITextView).map { [$0] } ?? view.subviews.flatMap(textViews)
            }
            let view = try XCTUnwrap(textViews(host.view).first)
            XCTAssertNotNil(view.textLayoutManager)
            func firstCharacterBounds(_ text: String) throws -> CGRect {
                let offset = (view.text as NSString).range(of: text).location
                XCTAssertNotEqual(offset, NSNotFound)
                let start = try XCTUnwrap(view.position(from: view.beginningOfDocument, offset: offset))
                let end = try XCTUnwrap(view.position(from: start, offset: 1))
                return view.firstRect(for: try XCTUnwrap(view.textRange(from: start, to: end)))
            }
            func checkMarkerBounds(_ width: CGFloat) throws {
                let first = try firstCharacterBounds("123456789")
                let last = try firstCharacterBounds(".\tWide")
                XCTAssertGreaterThan(first.width, 0)
                XCTAssertGreaterThan(last.width, 0)
                XCTAssertGreaterThanOrEqual(first.minX, 0)
                XCTAssertLessThanOrEqual(last.maxX, width)
                XCTAssertEqual(first.minY, last.minY, accuracy: 1, "The entire ordinal must remain visible on its line.")
            }
            let reference = try firstCharacterBounds("Reference")
            let bullet = try firstCharacterBounds("•")
            let wide = try firstCharacterBounds("Wide")
            let lastWideLetter = try firstCharacterBounds("e number.")
            let continuation = try firstCharacterBounds("Continuation")
            try checkMarkerBounds(view.bounds.width)
            XCTAssertGreaterThan(reference.width, 0)
            XCTAssertGreaterThan(bullet.width, 0)
            XCTAssertEqual(bullet.minX, reference.minX, accuracy: 1, "Unrelated top-level bullet shifted at \(category.rawValue)")
            XCTAssertLessThanOrEqual(wide.minX, view.bounds.width / 2, "A wide marker must leave at least half the line for reading.")
            XCTAssertEqual(lastWideLetter.minY, wide.minY, accuracy: 1, "The ordinary word Wide must fit on one line.")
            XCTAssertEqual(continuation.minX, wide.minX, accuracy: 1, "A continuation paragraph must align with the item body.")
            let original = conversationMarkdown(try AttributedString(markdown: markdown), traits: view.traitCollection)
            XCTAssertEqual(view.text, original.string)
            let selected = (view.text as NSString).range(of: "Wide number.")
            view.selectedRange = selected
            let originalStyle = try XCTUnwrap(original.attribute(.paragraphStyle, at: selected.location, effectiveRange: nil) as? NSParagraphStyle)
            if originalStyle.headIndent <= 335 / 2 {
                XCTAssertEqual(wide.minX, originalStyle.headIndent, accuracy: 1, "Ordinary marker alignment must remain unchanged.")
                XCTAssertEqual(try firstCharacterBounds("123456789").minY, wide.minY, accuracy: 1)
            }
            for width in [CGFloat(600), 335] {
                host.rootView = ConversationMessage(text: markdown)
                    .environment(\.dynamicTypeSize, size).frame(width: width)
                host.view.setNeedsLayout()
                host.view.layoutIfNeeded()
                RunLoop.main.run(until: Date().addingTimeInterval(0.05))
                host.view.layoutIfNeeded()
                XCTAssertTrue(try XCTUnwrap(textViews(host.view).first) === view)
                XCTAssertEqual(view.bounds.width, width, accuracy: 1)
                try checkMarkerBounds(width)
                let body = try firstCharacterBounds("Wide")
                XCTAssertLessThanOrEqual(body.minX, width / 2)
                XCTAssertEqual(try firstCharacterBounds("e number.").minY, body.minY, accuracy: 1)
                XCTAssertEqual(try firstCharacterBounds("Continuation").minX, body.minX, accuracy: 1)
                if width == 600 {
                    XCTAssertEqual(body.minX, originalStyle.headIndent, accuracy: 1, "Widening must restore the original hanging indent.")
                    XCTAssertEqual(try firstCharacterBounds("123456789").minY, body.minY, accuracy: 1)
                }
                XCTAssertEqual(view.text, original.string)
                XCTAssertEqual(view.selectedRange, selected)
            }
        }
    }

}
