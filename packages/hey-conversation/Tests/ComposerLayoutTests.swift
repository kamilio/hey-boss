import XCTest
import SwiftUI
import Security
@testable import HeyConversation

final class ComposerLayoutTests: XCTestCase {
    @MainActor func testShortLandscapeDraftFitsAtLargestTextSizeAfterVoiceEnds() throws {
        let previousCache = try FileManager.default.fileExists(atPath: SavedConversation.url.path)
            ? Data(contentsOf: SavedConversation.url) : nil
        var identityQuery = Connection.keychain
        identityQuery[kSecAttrAccount as String] = "identity"
        let identityStatus = SecItemCopyMatching(identityQuery as CFDictionary, nil)
        guard identityStatus == errSecSuccess || identityStatus == errSecItemNotFound else {
            throw ConversationError("Could not preserve the test pairing identity.")
        }
        defer {
            if let previousCache { XCTAssertNoThrow(try previousCache.write(to: SavedConversation.url, options: .atomic)) }
            else if FileManager.default.fileExists(atPath: SavedConversation.url.path) {
                XCTAssertNoThrow(try FileManager.default.removeItem(at: SavedConversation.url))
            }
            if identityStatus == errSecItemNotFound { XCTAssertEqual(SecItemDelete(identityQuery as CFDictionary), errSecSuccess) }
        }
        try SavedConversation().save()
        let store = ConversationStore()
        store.transport?.close()
        // A non-networked transport selects the real conversation layout. Compact
        // width prevents its desktop-only history task from contacting a backend.
        store.transport = Transport(Connection(origin: URL(string: "https://localhost:4788")!, privateKey: ""))
        defer { store.transport?.close() }
        let draft = "Keep this thought while I decide."
        let chat = UUID().uuidString
        store.saved = SavedConversation()
        store.saved.chat = chat
        store.saved.drafts[chat] = draft
        store.messages = []
        store.connected = true
        store.notice = ""

        let host = UIHostingController(rootView: ConversationView(store: store)
            .environment(\.dynamicTypeSize, .accessibility5)
            .environment(\.horizontalSizeClass, .compact)
            .environment(\.verticalSizeClass, .compact))
        host.traitOverrides.preferredContentSizeCategory = .accessibilityExtraExtraExtraLarge
        host.traitOverrides.horizontalSizeClass = .compact
        host.traitOverrides.verticalSizeClass = .compact
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 667, height: 375))
        window.rootViewController = host
        window.isHidden = false
        defer { window.isHidden = true }

        func layout() {
            host.view.setNeedsLayout()
            host.view.layoutIfNeeded()
            RunLoop.main.run(until: Date().addingTimeInterval(0.1))
            host.view.layoutIfNeeded()
        }
        func descendants(_ view: UIView) -> [UIView] { [view] + view.subviews.flatMap(descendants) }
        func inspect(_ stage: String) throws {
            let controls = descendants(host.view).filter { $0 is UITextView || $0 is UITextField }
            let view = try XCTUnwrap(controls.first {
                ($0 as? UITextView)?.text == draft || ($0 as? UITextField)?.text == draft
            }, "Missing native composer. Text controls: \(controls.map { String(describing: type(of: $0)) })")
            let input = try XCTUnwrap(view as? UITextInput)
            let font = try XCTUnwrap((view as? UITextView)?.font ?? (view as? UITextField)?.font)
            var glyphBounds = CGRect.null
            var lines = Set<Int>()
            for offset in 0..<draft.utf16.count {
                let start = try XCTUnwrap(input.position(from: input.beginningOfDocument, offset: offset))
                let end = try XCTUnwrap(input.position(from: start, offset: 1))
                let range = try XCTUnwrap(input.textRange(from: start, to: end))
                let rect = input.firstRect(for: range)
                if !rect.isNull && !rect.isEmpty {
                    glyphBounds = glyphBounds.union(rect)
                    lines.insert(Int(rect.minY.rounded()))
                }
            }
            print("COMPOSER \(stage) frame=\(view.convert(view.bounds, to: host.view)) glyphs=\(glyphBounds) visible=\(view.bounds)")
            XCTAssertLessThanOrEqual(view.convert(view.bounds, to: host.view).maxY, host.view.bounds.maxY - 44,
                                     "The editor must leave room for the voice and Send controls.")
            XCTAssertEqual(window.bounds.size, CGSize(width: 667, height: 375))
            XCTAssertGreaterThan(font.pointSize, 40)
            XCTAssertEqual(lines.count, 2, "The reproduced short draft must wrap to two lines.")
            XCTAssertFalse(glyphBounds.isNull)
            XCTAssertGreaterThanOrEqual(glyphBounds.minY, view.bounds.minY - 1)
            XCTAssertLessThanOrEqual(glyphBounds.maxY, view.bounds.maxY + 1,
                                     "A two-line draft below the six-line limit must fit inside the native composer.")
        }
        layout()
        try inspect("initial")
        store.voiceOn = true
        layout()
        store.voiceOn = false
        layout()
        try inspect("after voice ends")
    }
}
