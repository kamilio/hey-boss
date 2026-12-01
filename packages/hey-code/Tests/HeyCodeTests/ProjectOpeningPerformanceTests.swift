import AppKit
import XCTest
@testable import HeyCode

final class ProjectOpeningPerformanceTests: XCTestCase {
    @MainActor func testNewThreadProjectListOpening() async throws {
        _ = NSApplication.shared
        let store = try await HistoryStore(path: ":memory:")
        try await store.write(["projects": (0..<7).map { ["id": "p\($0)", "title": "Project \($0)"] }])
        let navigation = NavigationModel(store: store), conversation = ConversationModel(store: store)
        await navigation.refresh()
        let window = HeyCodeWindow(navigation: navigation, conversation: conversation)
        window.makeKeyAndOrderFront(nil); defer { window.close() }
        func descendants(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap(descendants) }
        func milliseconds(_ start: ContinuousClock.Instant) -> Double {
            let duration = start.duration(to: .now)
            return Double(duration.components.seconds) * 1000 + Double(duration.components.attoseconds) / 1e15
        }
        try await Task.sleep(for: .milliseconds(250))
        var samples: [[String: Double]] = []
        for _ in 0..<6 {
            let queryStart = ContinuousClock.now
            let model = CommandPaletteModel(store: store, startsWithProjects: true)
            await model.load()
            let queryMS = milliseconds(queryStart)
            let event = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: .command, timestamp: 0, windowNumber: window.windowNumber, context: nil, characters: "n", charactersIgnoringModifiers: "n", isARepeat: false, keyCode: 45))
            let start = ContinuousClock.now
            XCTAssertTrue(window.performKeyEquivalent(with: event))
            var panelMS: Double?, rowsMS: Double?, readyMS: Double?
            while milliseconds(start) < 2000 {
                window.contentView?.layoutSubtreeIfNeeded()
                if let sheet = window.commandPalette, let content = sheet.contentView {
                    if panelMS == nil { panelMS = milliseconds(start) }
                    content.layoutSubtreeIfNeeded(); sheet.displayIfNeeded()
                    let table = descendants(content).compactMap { $0 as? NSTableView }.first
                    if table?.numberOfRows == 8, rowsMS == nil { rowsMS = milliseconds(start) }
                    if rowsMS != nil, content.bounds.height == 420, sheet.firstResponder is NSTextView {
                        readyMS = milliseconds(start); break
                    }
                }
                try await Task.sleep(for: .milliseconds(1))
            }
            samples.append(["queryMs": queryMS, "panelMs": try XCTUnwrap(panelMS), "rowsMs": try XCTUnwrap(rowsMS), "readyMs": try XCTUnwrap(readyMS)])
            let sheet = try XCTUnwrap(window.commandPalette)
            let escape = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: sheet.windowNumber, context: nil, characters: "\u{1b}", charactersIgnoringModifiers: "\u{1b}", isARepeat: false, keyCode: 53))
            sheet.sendEvent(escape)
            try await Task.sleep(for: .milliseconds(250))
            XCTAssertNil(window.commandPalette)
        }
        // Native layout/display and typing focus, excluding GPU presentation.
        let warm = samples.dropFirst().compactMap { $0["readyMs"] }.sorted()
        XCTAssertLessThan(warm[warm.count / 2], 150, "Opening projects must not block on a native sheet animation")
        print("PROJECT_OPENING_PERFORMANCE " + String(decoding: try JSONSerialization.data(withJSONObject: samples, options: [.sortedKeys]), as: UTF8.self))
    }
}
