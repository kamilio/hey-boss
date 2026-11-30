import AppKit
import SQLite3
import SwiftUI
import XCTest
@testable import HeyCode

final class CommandPaletteLiveResultsTests: XCTestCase {
    @MainActor func testOpenRecentThreadsRefreshMetadataAndIconsWithoutLosingBrowsingState() async throws {
        _ = NSApplication.shared
        let package = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let captures = package.deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("out/hey-code-native/live-command-results")
        try FileManager.default.createDirectory(at: captures, withIntermediateDirectories: true)
        let titles = [
            "Match native input and spacing", "Keep local and remote work together",
            "Resume agents after reconnect", "Search weeks of saved conversations",
            "Project icons and keyboard focus", "Keep goals running on the server",
            "Restore the draft after restart", "Make long transcripts scroll smoothly",
            "Show subagent progress inline", "Polish the project selector",
            "Keep background agents independent", "Handle reconnects without duplicate replies",
        ]
        for (theme, appearance) in [("dark", NSAppearance.Name.darkAqua), ("light", .aqua)] {
            let directory = package.appendingPathComponent(".build/live-command-results-\(UUID().uuidString)")
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: directory) }
            for color in ["blue", "red"] {
                try Data("<svg xmlns=\"http://www.w3.org/2000/svg\" width=\"32\" height=\"32\"><rect width=\"32\" height=\"32\" rx=\"8\" fill=\"\(color)\"/></svg>".utf8)
                    .write(to: directory.appendingPathComponent("\(color).svg"))
            }
            let path = directory.appendingPathComponent("history.sqlite")
            let store = try await HistoryStore(path: path.path)
            try await store.write(["projects": [
                ["id": "legacy", "title": "hey-code", "path": directory.path, "iconPath": "blue.svg"],
                ["id": "configured", "title": "hey-boss", "path": directory.path, "environment": "devbox", "iconPath": "red.svg"],
            ], "threads": titles.enumerated().map { index, title in
                ["id": "thread-\(index)", "projectId": "legacy", "title": title,
                 "provider": index.isMultiple(of: 2) ? "codex" : "claude", "updatedAt": 10_000 - index] as [String: Any]
            }])
            func revision() async throws -> Int64 {
                let page: ProjectPage = try await store.call(["op": "projects", "limit": 1])
                return page.revision
            }
            func palette(_ revision: Int64) -> CommandPalette {
                CommandPalette(store: store, catalogRevision: revision,
                    open: { _ in XCTFail("Refreshing the palette must not open a thread") },
                    chooseProject: { _ in XCTFail("Refreshing the palette must not change scope") },
                    newThread: { _ in XCTFail("Refreshing the palette must not start an agent") })
            }
            let controller = NSHostingController(rootView: palette(try await revision()))
            let window = NSWindow(contentRect: NSRect(x: 200, y: 200, width: 576, height: 420), styleMask: [.titled], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false; window.isOpaque = false; window.backgroundColor = .clear
            window.appearance = NSAppearance(named: appearance); window.contentViewController = controller
            window.makeKeyAndOrderFront(nil); defer { window.close() }
            try await settle(window)
            let editor = try XCTUnwrap(window.firstResponder as? NSTextView)
            let table = try XCTUnwrap(descendants(controller.view).compactMap { $0 as? NSTableView }.first)
            let rows = try XCTUnwrap(table.delegate as? CommandPaletteRows.Coordinator)
            let field = try XCTUnwrap(descendants(controller.view).compactMap { $0 as? NSTextField }.first { $0.accessibilityIdentifier() == "command-palette-search" })
            let search = try XCTUnwrap(field.delegate as? PickerSearchField.Coordinator)
            // Drive the native search delegate, keeping the editor as first responder.
            for _ in 0..<3 { XCTAssertTrue(search.control(field, textView: editor, doCommandBy: #selector(NSResponder.moveDown(_:)))) }
            try await settle(window)
            XCTAssertEqual(rows.value(for: table.selectedRow), .thread("thread-1"))
            let originalOrder = rows.threads.map(\.id)
            XCTAssertEqual(originalOrder.count, titles.count)
            let scroll = try XCTUnwrap(table.enclosingScrollView)
            let originalOrigin = scroll.contentView.bounds.origin
            try await checkRecentIcon(table, rows: rows, red: false)
            try capture(controller.view, to: captures.appendingPathComponent("native-command-results-\(theme)-before.png"))

            // Verified-source ownership is covered by import tests; emulate its committed move here.
            var database: OpaquePointer?
            guard sqlite3_open(path.path, &database) == SQLITE_OK else { throw CodeError(message: "Cannot open live palette fixture") }
            let result = sqlite3_exec(database, "UPDATE threads SET origin_project_id=project_id,project_id='configured' WHERE project_id='legacy'", nil, nil, nil)
            let error = String(cString: sqlite3_errmsg(database))
            sqlite3_close(database)
            guard result == SQLITE_OK else { throw CodeError(message: error) }
            try await store.write(["projects": [["id": "configured", "title": "hey-boss", "environment": "devbox", "iconPath": "red.svg"]]])
            controller.rootView = palette(try await revision()); try await settle(window)
            XCTAssertTrue(window.firstResponder === editor); XCTAssertTrue(table.delegate === rows)
            XCTAssertEqual(editor.string, ""); XCTAssertEqual(editor.selectedRange(), NSRange(location: 0, length: 0))
            XCTAssertEqual(rows.threads.map(\.id), originalOrder)
            XCTAssertEqual(rows.value(for: table.selectedRow), .thread("thread-1"))
            XCTAssertEqual(scroll.contentView.bounds.minY, originalOrigin.y, accuracy: 1)
            XCTAssertTrue(rows.threads.allSatisfy { $0.projectId == "configured" && $0.projectTitle == "hey-boss" && $0.environment == "devbox" && $0.iconPath == "red.svg" })
            try await checkRecentIcon(table, rows: rows, red: true)
            try capture(controller.view, to: captures.appendingPathComponent("native-command-results-\(theme)-after.png"))

            editor.insertText("  hey  ", replacementRange: NSRange(location: NSNotFound, length: 0)); try await settle(window)
            // Matching projects precede the conversations; select a surviving thread by keyboard.
            for _ in 0..<5 { XCTAssertTrue(search.control(field, textView: editor, doCommandBy: #selector(NSResponder.moveDown(_:)))) }
            try await settle(window)
            let highlighted = try XCTUnwrap(rows.value(for: table.selectedRow))
            guard case .thread = highlighted else { return XCTFail("Expected a highlighted search conversation") }
            let anchor = try XCTUnwrap(rows.row(for: .thread("thread-3")))
            scroll.contentView.scroll(to: NSPoint(x: 0, y: table.rect(ofRow: anchor).minY + 7))
            scroll.reflectScrolledClipView(scroll.contentView)
            let offset = table.rect(ofRow: anchor).minY - scroll.contentView.bounds.minY
            editor.setSelectedRange(NSRange(location: 3, length: 2))
            try await store.write(["projects": [["id": "configured", "title": "hey-boss agents", "environment": "build-server"]]])
            controller.rootView = palette(try await revision()); try await settle(window)
            XCTAssertTrue(window.firstResponder === editor)
            XCTAssertEqual(editor.string, "  hey  "); XCTAssertEqual(editor.selectedRange(), NSRange(location: 3, length: 2))
            XCTAssertEqual(rows.threads.map(\.id), originalOrder)
            XCTAssertEqual(rows.value(for: table.selectedRow), highlighted)
            let refreshedAnchor = try XCTUnwrap(rows.row(for: .thread("thread-3")))
            XCTAssertEqual(table.rect(ofRow: refreshedAnchor).minY - scroll.contentView.bounds.minY, offset, accuracy: 1)
            XCTAssertTrue(rows.threads.allSatisfy { $0.projectTitle == "hey-boss agents" && $0.environment == "build-server" })
            XCTAssertTrue(rows.owner.model.resultsCurrent); XCTAssertNil(rows.owner.model.error)
        }
    }

    @MainActor func testCatalogRefreshClearsDisappearingMoreThreadsHighlight() async throws {
        _ = NSApplication.shared
        let package = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let directory = package.appendingPathComponent(".build/live-command-more-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = try await HistoryStore(path: directory.appendingPathComponent("history.sqlite").path)
        let threads: [[String: Any]] = (0..<120).map { index in
            ["id": "thread-\(index)", "projectId": index < 80 ? "keep" : "remove",
             "title": "Conversation \(index)", "provider": "codex", "updatedAt": 1000 - index]
        }
        try await store.write(["projects": [["id": "keep", "title": "Scope keep"], ["id": "remove", "title": "Scope remove"]], "threads": threads])
        func revision() async throws -> Int64 {
            let page: ProjectPage = try await store.call(["op": "projects", "limit": 1])
            return page.revision
        }
        func palette(_ revision: Int64) -> CommandPalette {
            CommandPalette(store: store, catalogRevision: revision,
                open: { _ in XCTFail("Return without a selection must not open a thread") },
                chooseProject: { _ in XCTFail("Return without a selection must not change scope") },
                newThread: { _ in XCTFail("Return without a selection must not start an agent") })
        }
        let controller = NSHostingController(rootView: palette(try await revision()))
        let window = NSWindow(contentRect: NSRect(x: 200, y: 200, width: 576, height: 420), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false; window.contentViewController = controller
        window.makeKeyAndOrderFront(nil); defer { window.close() }
        try await settle(window)
        let editor = try XCTUnwrap(window.firstResponder as? NSTextView)
        editor.insertText("Scope", replacementRange: NSRange(location: NSNotFound, length: 0)); try await settle(window)
        let table = try XCTUnwrap(descendants(controller.view).compactMap { $0 as? NSTableView }.first)
        let rows = try XCTUnwrap(table.delegate as? CommandPaletteRows.Coordinator)
        let field = try XCTUnwrap(descendants(controller.view).compactMap { $0 as? NSTextField }.first { $0.accessibilityIdentifier() == "command-palette-search" })
        let search = try XCTUnwrap(field.delegate as? PickerSearchField.Coordinator)
        XCTAssertTrue(rows.owner.model.moreThreads); XCTAssertEqual(rows.threads.count, 80)
        let loadedThreads = rows.threads
        XCTAssertEqual(rows.owner.selection, .project("keep"))
        XCTAssertTrue(search.control(field, textView: editor, doCommandBy: #selector(NSResponder.moveUp(_:))))
        try await settle(window)
        XCTAssertEqual(rows.owner.selection, .moreThreads)
        XCTAssertEqual(rows.value(for: table.selectedRow), .moreThreads)
        try await store.write(["projects": [["id": "remove", "title": "Gone"]]])
        controller.rootView = palette(try await revision()); try await settle(window)
        XCTAssertFalse(rows.owner.model.moreThreads); XCTAssertEqual(rows.threads, loadedThreads)
        XCTAssertNil(rows.owner.selection); XCTAssertEqual(table.selectedRow, -1)
        XCTAssertTrue(window.firstResponder === editor); XCTAssertEqual(editor.string, "Scope")
        let resultRevision = rows.owner.model.resultsRevision
        XCTAssertTrue(search.control(field, textView: editor, doCommandBy: #selector(NSResponder.insertNewline(_:))))
        try await settle(window)
        XCTAssertEqual(rows.owner.model.resultsRevision, resultRevision, "Return must not load the disappeared More threads action")
        XCTAssertEqual(rows.threads, loadedThreads); XCTAssertNil(rows.owner.selection)
        XCTAssertFalse(rows.owner.model.loading); XCTAssertNil(rows.owner.model.error)
    }

    @MainActor private func checkRecentIcon(_ table: NSTableView, rows: CommandPaletteRows.Coordinator, red: Bool) async throws {
        let row = try XCTUnwrap(rows.row(for: .thread("thread-1")))
        for _ in 0..<80 {
            table.window?.contentView?.layoutSubtreeIfNeeded(); table.window?.displayIfNeeded()
            let cell = try XCTUnwrap(table.view(atColumn: 0, row: row, makeIfNecessary: true) as? NSTableCellView)
            let views = descendants(cell).filter { !$0.isHiddenOrHasHiddenAncestor }
            let icon = try XCTUnwrap(views.compactMap { $0 as? ProjectIconView }.first)
            if let data = icon.image?.tiffRepresentation, let pixels = NSBitmapImageRep(data: data),
               let color = pixels.colorAt(x: pixels.pixelsWide / 2, y: pixels.pixelsHigh / 2)?.usingColorSpace(.sRGB),
               red ? color.redComponent > color.blueComponent + 0.5 : color.blueComponent > color.redComponent + 0.5 {
                XCTAssertEqual(icon.frame.size, NSSize(width: 12, height: 12))
                let labels = views.compactMap { $0 as? NSTextField }
                let projectTitle = try XCTUnwrap(labels.first { $0.stringValue == (red ? "hey-boss" : "hey-code") })
                let environment = try XCTUnwrap(labels.first { $0.stringValue == (red ? "devbox" : "Local") })
                let dots = labels.filter { $0.stringValue == "·" }.sorted { $0.frame.minX < $1.frame.minX }
                XCTAssertEqual(dots.count, 2)
                for label in [projectTitle, environment] + dots {
                    let naturalWidth = (label.stringValue as NSString).size(withAttributes: [.font: try XCTUnwrap(label.font)]).width
                    let renderedWidth = label.alignmentRect(forFrame: label.frame).width
                    XCTAssertGreaterThanOrEqual(renderedWidth, naturalWidth - 0.5, "Short metadata text must render completely: \(label.stringValue)")
                }
                let provider = try XCTUnwrap(views.compactMap { $0 as? NSImageView }.first { $0 !== cell.imageView && !($0 is ProjectIconView) })
                XCTAssertEqual(provider.frame.size, NSSize(width: 12, height: 12)); XCTAssertTrue(provider.image === CodeIcon.claude)
                let metadata = [projectTitle, environment] + dots
                let textRects = metadata.map { $0.convert($0.alignmentRect(forFrame: $0.bounds), to: cell) }.sorted { $0.minX < $1.minX }
                let rects = [icon.convert(icon.bounds, to: cell)] + textRects + [provider.convert(provider.bounds, to: cell)]
                for index in 1..<rects.count { XCTAssertEqual(rects[index].minX - rects[index - 1].maxX, 4, accuracy: 0.5) }
                XCTAssertLessThanOrEqual(try XCTUnwrap(rects.last).maxX, cell.bounds.maxX - 16 + 0.5)
                XCTAssertEqual(cell.accessibilityHelp(), red ? "hey-boss · devbox · Claude" : "hey-code · Local · Claude")
                return
            }
            try await Task.sleep(for: .milliseconds(25))
        }
        XCTFail("Recent thread must display the updated \(red ? "red" : "blue") project icon")
    }

    @MainActor private func capture(_ surface: NSView, to path: URL) throws {
        surface.layoutSubtreeIfNeeded(); surface.window?.displayIfNeeded()
        let bitmap = try XCTUnwrap(surface.bitmapImageRepForCachingDisplay(in: surface.bounds))
        surface.cacheDisplay(in: surface.bounds, to: bitmap)
        for (x, y) in [(0, 0), (bitmap.pixelsWide - 1, 0), (0, bitmap.pixelsHigh - 1), (bitmap.pixelsWide - 1, bitmap.pixelsHigh - 1)] {
            XCTAssertLessThan(try XCTUnwrap(bitmap.colorAt(x: x, y: y)).alphaComponent, 0.05, "The native palette must have transparent rounded corners")
        }
        try XCTUnwrap(bitmap.representation(using: .png, properties: [:])).write(to: path)
    }
    @MainActor private func settle(_ window: NSWindow) async throws {
        try await Task.sleep(for: .milliseconds(300)); window.contentView?.layoutSubtreeIfNeeded(); window.displayIfNeeded()
    }
    @MainActor private func descendants(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap(descendants) }
}
