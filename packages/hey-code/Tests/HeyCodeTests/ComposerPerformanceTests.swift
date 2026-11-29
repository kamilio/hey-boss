import AppKit
import XCTest
@testable import HeyCode

final class ComposerPerformanceTests: XCTestCase {
    @MainActor func testLargeDraftTyping() async throws {
        _ = NSApplication.shared
        let store = try await HistoryStore(path: ":memory:")
        try await store.write(["projects": [["id": "p", "title": "Project"]], "threads": [["id": "t", "projectId": "p", "title": "Chat", "provider": "codex"]]])
        let navigation = NavigationModel(store: store), model = ConversationModel(store: store)
        model.actions.send = { _, _, _ in }
        await navigation.refresh(); await model.open("t")
        let window = HeyCodeWindow(navigation: navigation, conversation: model)
        window.setContentSize(NSSize(width: 800, height: 550))
        window.makeKeyAndOrderFront(nil); defer { window.close() }
        func descendants(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap(descendants) }
        try await Task.sleep(for: .milliseconds(100))
        let editor = try XCTUnwrap(descendants(try XCTUnwrap(window.contentView)).compactMap { $0 as? NSTextView }.first { $0.accessibilityIdentifier() == "message-composer" })
        XCTAssertTrue(window.makeFirstResponder(editor))
        for count in [1_000, 20_000, 100_000] {
            let line = "Check the native composer after pasting a long instruction with multiple paragraphs.\n"
            model.draft = String(String(repeating: line, count: count / line.count + 1).prefix(count))
            try await Task.sleep(for: .milliseconds(100))
            window.contentView?.layoutSubtreeIfNeeded(); window.displayIfNeeded()
            editor.setSelectedRange(NSRange(location: count, length: 0)); editor.scrollRangeToVisible(editor.selectedRange())
            var dispatch: [Double] = [], displayed: [Double] = []
            for _ in 0..<300 {
                let event = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber, context: nil, characters: "x", charactersIgnoringModifiers: "x", isARepeat: false, keyCode: 7))
                let start = ProcessInfo.processInfo.systemUptime
                window.sendEvent(event)
                dispatch.append((ProcessInfo.processInfo.systemUptime - start) * 1_000)
                try await Task.sleep(for: .milliseconds(1))
                window.contentView?.layoutSubtreeIfNeeded(); window.displayIfNeeded()
                displayed.append((ProcessInfo.processInfo.systemUptime - start) * 1_000)
            }
            XCTAssertEqual(model.draft.utf16.count, count + 300)
            XCTAssertEqual(editor.selectedRange(), NSRange(location: count + 300, length: 0))
            print("NATIVE_DRAFT_TYPING characters=\(count) dispatch_p95_ms=\(dispatch.sorted()[284]) layout_p95_ms=\(displayed.sorted()[284])")
            try await model.flushDrafts()
            let restored = ConversationModel(store: store)
            await restored.open("t")
            XCTAssertEqual(restored.draft, model.draft, "The large draft must persist without losing typed characters")
        }
    }
}
