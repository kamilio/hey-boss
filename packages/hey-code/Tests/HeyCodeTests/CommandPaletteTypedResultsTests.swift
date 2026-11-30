import AppKit
import SwiftUI
import XCTest
@testable import HeyCode

final class CommandPaletteTypedResultsTests: XCTestCase {
    @MainActor func testTypedMatchDetailsAndRecycledRowsInBothAppearances() async throws {
        _ = NSApplication.shared
        let package = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let captures = package.deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("out/hey-code-native/typed-command-results")
        try FileManager.default.createDirectory(at: captures, withIntermediateDirectories: true)
        let store = try await HistoryStore(path: ":memory:")
        let titles = [
            "Retry reconnects without duplicate messages", "Keep retry state through restarts",
            "Show retry status in the sidebar", "Resume a retry on the owning server",
            "Keep retry commands independent of workers", "Preserve the draft during a retry",
            "Retry interrupted history imports", "Keep retry receipts after disconnecting",
            "Explain a failed retry in the conversation", "Match retry behavior across providers",
        ]
        try await store.write([
            "projects": [
                ["id": "orchard", "title": "Orchard", "environment": "Studio", "path": "/srv/nodehome/orchard"],
                ["id": "local", "title": "Desktop", "path": "/code/native"],
            ],
            "threads": titles.enumerated().map { index, title in
                ["id": "thread-\(index)", "projectId": "orchard", "title": title,
                 "provider": index.isMultiple(of: 2) ? "codex" : "claude", "updatedAt": 1000 - index] as [String: Any]
            } + [["id": "local", "projectId": "local", "title": "Retry local draft recovery", "provider": "codex", "updatedAt": 1]],
            "messages": [["threadId": "thread-0", "id": "body", "kind": "user", "text": "Retry Orchard Studio nodehome after the network recovers."]],
        ])
        for (theme, appearance) in [("dark", NSAppearance.Name.darkAqua), ("light", .aqua)] {
            let controller = NSHostingController(rootView: CommandPalette(store: store,
                open: { _ in XCTFail("Inspecting result styles must not open a chat") },
                chooseProject: { _ in XCTFail("Inspecting result styles must not change scope") },
                newThread: { _ in XCTFail("Inspecting result styles must not start an agent") }))
            let window = NSWindow(contentRect: NSRect(x: 200, y: 200, width: 576, height: 420), styleMask: [.titled], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false; window.isOpaque = false; window.backgroundColor = .clear
            window.appearance = NSAppearance(named: appearance); window.contentViewController = controller
            window.makeKeyAndOrderFront(nil); defer { window.close() }
            try await settle(window)
            let editor = try XCTUnwrap(window.firstResponder as? NSTextView)
            let table = try XCTUnwrap(descendants(controller.view).compactMap { $0 as? NSTableView }.first)
            let rows = try XCTUnwrap(table.delegate as? CommandPaletteRows.Coordinator)
            let field = try XCTUnwrap(descendants(controller.view).compactMap { $0 as? NSTextField }.first { $0.accessibilityIdentifier() == "command-palette-search" })
            let commands = try XCTUnwrap(field.delegate as? PickerSearchField.Coordinator)
            // Returning to title and recent results checks that reused cells shed hint styling.
            for (query, source, hint, suffix) in [
                ("retry", "title", "", ""),
                ("Orchard", "project", "Project: Orchard", "Studio"),
                ("Studio", "environment", "Environment: Studio", "Orchard"),
                ("nodehome", "path", "Path: /srv/nodehome/orchard", "Orchard · Studio"),
                ("Orchard Studio", "context", "Project: Orchard · Studio · /srv/nodehome/orchard", "Orchard · Studio"),
                ("retry", "title", "", ""),
                ("", "recent", "", ""),
            ] {
                editor.selectAll(nil); editor.insertText(query, replacementRange: NSRange(location: NSNotFound, length: 0))
                try await settle(window)
                XCTAssertTrue(rows.owner.model.resultsCurrent); XCTAssertNil(rows.owner.model.error)
                XCTAssertEqual(rows.threads.first?.id, "thread-0")
                XCTAssertEqual(rows.threads.first?.matchSource, source == "recent" ? nil : source, "\(query): title/context must win over the matching message")
                let row = try XCTUnwrap(rows.row(for: .thread("thread-0")))
                for _ in 0..<3 where rows.owner.selection != .thread("thread-0") {
                    XCTAssertTrue(commands.control(field, textView: editor, doCommandBy: #selector(NSResponder.moveDown(_:))))
                    try await settle(window)
                }
                XCTAssertEqual(rows.owner.selection, .thread("thread-0"))
                XCTAssertTrue(window.firstResponder === editor); XCTAssertEqual(editor.string, query)
                let cell = try XCTUnwrap(table.view(atColumn: 0, row: row, makeIfNecessary: true) as? NSTableCellView)
                cell.layoutSubtreeIfNeeded()
                let views = descendants(cell).filter { !$0.isHiddenOrHasHiddenAncestor }
                let labels = views.compactMap { $0 as? NSTextField }
                let title = try XCTUnwrap(labels.first { $0.stringValue == titles[0] })
                XCTAssertEqual(title.font?.pointSize, 14)
                if hint.isEmpty {
                    let icon = try XCTUnwrap(views.compactMap { $0 as? ProjectIconView }.first)
                    XCTAssertEqual(icon.frame.size, NSSize(width: 12, height: 12))
                    XCTAssertTrue(labels.contains { $0.stringValue == "Orchard" })
                    XCTAssertTrue(labels.contains { $0.stringValue == "Studio" })
                    XCTAssertFalse(labels.contains { $0.stringValue.hasPrefix("Project:") || $0.stringValue.hasPrefix("Environment:") || $0.stringValue.hasPrefix("Path:") })
                    XCTAssertTrue(views.compactMap { $0 as? NSImageView }.contains { $0.image === CodeIcon.openAI })
                } else {
                    XCTAssertTrue(views.compactMap { $0 as? ProjectIconView }.isEmpty)
                    XCTAssertFalse(views.compactMap { $0 as? NSImageView }.contains { $0.image === CodeIcon.openAI || $0.image === CodeIcon.claude })
                    let detail = try XCTUnwrap(labels.first { $0.stringValue == hint })
                    let metadata = try XCTUnwrap(labels.first { $0.stringValue == suffix })
                    XCTAssertEqual(detail.font?.pointSize, 12); XCTAssertEqual(metadata.font?.pointSize, 12)
                    let titleRect = title.alignmentRect(forFrame: title.frame)
                    let metadataRect = metadata.alignmentRect(forFrame: metadata.frame)
                    XCTAssertEqual(metadataRect.minX - titleRect.maxX, 6, accuracy: 0.5)
                    XCTAssertLessThanOrEqual(metadataRect.width, (cell.bounds.width - 56) * 0.45 + 0.5)
                    XCTAssertLessThanOrEqual(metadataRect.maxX, cell.bounds.maxX - 16 + 0.5)
                    XCTAssertLessThan(titleRect.midY, detail.alignmentRect(forFrame: detail.frame).midY)
                    if source != "context" {
                        let token = query as NSString
                        let range = (hint as NSString).range(of: token as String, options: [.caseInsensitive, .diacriticInsensitive])
                        XCTAssertNotEqual(range.location, NSNotFound)
                        let font = detail.attributedStringValue.attribute(.font, at: range.location, effectiveRange: nil) as? NSFont
                        XCTAssertEqual(font?.fontName, NSFont.systemFont(ofSize: 12, weight: .semibold).fontName)
                        XCTAssertNil(detail.attributedStringValue.attribute(.backgroundColor, at: range.location, effectiveRange: nil))
                    }
                    XCTAssertTrue(cell.accessibilityHelp()?.contains("/srv/nodehome/orchard") == true)
                }
                if ["title", "project", "environment"].contains(source) {
                    try capture(controller.view, to: captures.appendingPathComponent("native-command-\(source)-\(theme).png"))
                }
            }
            editor.selectAll(nil); editor.insertText("Desktop", replacementRange: NSRange(location: NSNotFound, length: 0))
            try await settle(window)
            let localRow = try XCTUnwrap(rows.row(for: .thread("local")))
            let localCell = try XCTUnwrap(table.view(atColumn: 0, row: localRow, makeIfNecessary: true))
            let localLabels = descendants(localCell).compactMap { $0 as? NSTextField }.filter { !$0.isHiddenOrHasHiddenAncestor }
            XCTAssertTrue(localLabels.contains { $0.stringValue == "Local" })
            XCTAssertTrue(localLabels.contains { $0.stringValue == "Project: Desktop" })
            XCTAssertTrue(localCell.accessibilityHelp()?.contains("Local") == true)
            editor.selectAll(nil); editor.insertText("Orchard", replacementRange: NSRange(location: NSNotFound, length: 0))
            try await settle(window)
            editor.setSelectedRange(NSRange(location: 1, length: 2))
            try await store.write(["projects": [["id": "orchard", "title": "Meadow", "environment": "Orchard"]]])
            let revision: ProjectPage = try await store.call(["op": "projects", "limit": 1])
            await rows.owner.model.updateCatalog(revision: revision.revision)
            try await settle(window)
            XCTAssertEqual(rows.threads.first?.matchSource, "environment")
            XCTAssertTrue(window.firstResponder === editor); XCTAssertEqual(editor.selectedRange(), NSRange(location: 1, length: 2))
            let refreshed = try XCTUnwrap(table.view(atColumn: 0, row: try XCTUnwrap(rows.row(for: .thread("thread-0"))), makeIfNecessary: true))
            XCTAssertTrue(descendants(refreshed).compactMap { $0 as? NSTextField }.contains { !$0.isHiddenOrHasHiddenAncestor && $0.stringValue == "Environment: Orchard" })
            try await store.write(["projects": [["id": "orchard", "title": "Meadow", "environment": "Studio"]]])
            for (projectTitle, query, highlighted) in [
                ("Catalog Cat", "cat", [NSRange(location: 8, length: 3)]),
                ("Orchard Green", "green orch", [NSRange(location: 0, length: 4), NSRange(location: 8, length: 5)]),
                ("Café Cafe", "CAFE", [NSRange(location: 0, length: 4)]),
                ("😀 Café", "cafe", [NSRange(location: 3, length: 4)]),
            ] {
                try await store.write(["projects": [["id": "orchard", "title": projectTitle]]])
                editor.selectAll(nil); editor.insertText(query, replacementRange: NSRange(location: NSNotFound, length: 0))
                try await settle(window)
                let row = try XCTUnwrap(rows.row(for: .thread("thread-0")))
                let cell = try XCTUnwrap(table.view(atColumn: 0, row: row, makeIfNecessary: true))
                let detail = try XCTUnwrap(descendants(cell).compactMap { $0 as? NSTextField }.first { !$0.isHiddenOrHasHiddenAncestor && $0.stringValue == "Project: " + projectTitle })
                for index in 0..<projectTitle.utf16.count {
                    let marked = highlighted.contains { NSLocationInRange(index, $0) }
                    let font = detail.attributedStringValue.attribute(.font, at: index + 9, effectiveRange: nil) as? NSFont
                    XCTAssertEqual(font?.fontName, NSFont.systemFont(ofSize: 12, weight: marked ? .semibold : .regular).fontName, "\(projectTitle), UTF-16 offset \(index)")
                }
            }
            try await store.write(["projects": [["id": "orchard", "title": "Orchard"]]])
        }
    }

    @MainActor private func capture(_ view: NSView, to path: URL) throws {
        view.layoutSubtreeIfNeeded(); view.window?.displayIfNeeded()
        let bitmap = try XCTUnwrap(view.bitmapImageRepForCachingDisplay(in: view.bounds))
        view.cacheDisplay(in: view.bounds, to: bitmap)
        for (x, y) in [(0, 0), (bitmap.pixelsWide - 1, 0), (0, bitmap.pixelsHigh - 1), (bitmap.pixelsWide - 1, bitmap.pixelsHigh - 1)] {
            XCTAssertLessThan(try XCTUnwrap(bitmap.colorAt(x: x, y: y)).alphaComponent, 0.05)
        }
        try XCTUnwrap(bitmap.representation(using: .png, properties: [:])).write(to: path)
    }
    @MainActor private func settle(_ window: NSWindow) async throws {
        try await Task.sleep(for: .milliseconds(250)); window.contentView?.layoutSubtreeIfNeeded(); window.displayIfNeeded()
    }
    @MainActor private func descendants(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap(descendants) }
}
