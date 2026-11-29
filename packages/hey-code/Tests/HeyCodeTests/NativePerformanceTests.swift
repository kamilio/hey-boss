import AppKit
import XCTest
@testable import HeyCode

final class NativePerformanceTests: XCTestCase {
    @MainActor private func descendants(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap(descendants) }
    @MainActor func testNativeProjectNavigationWithLargeCatalog() async throws {
        _ = NSApplication.shared
        let store = try await HistoryStore(path: ":memory:")
        try await store.write(["projects": (0..<1000).map { ["id": "p\($0)", "title": String(format: "Project %04d", $0)] }])
        for batch in 0..<50 {
            let threads: [[String: Any]] = (0..<1000).map { i in
                let n = batch * 1000 + i
                return ["id": "t\(n)", "projectId": "p\(n / 50)", "title": "Conversation \(n)", "provider": "codex", "updatedAt": n]
            }
            try await store.write(["threads": threads])
        }
        let page: Page<Project> = try await store.call(["op": "projects", "query": "0999"])
        let project = try XCTUnwrap(page.items.first)
        let navigation = NavigationModel(store: store), conversation = ConversationModel(store: store)
        await navigation.refresh()
        let window = HeyCodeWindow(navigation: navigation, conversation: conversation)
        window.orderFront(nil); defer { window.close() }
        try await Task.sleep(for: .milliseconds(250))
        func paint(rows: Int) async throws -> NSOutlineView {
            let deadline = Date().addingTimeInterval(5)
            while Date() < deadline {
                window.contentView?.layoutSubtreeIfNeeded(); window.displayIfNeeded()
                if let outline = descendants(try XCTUnwrap(window.contentView)).compactMap({ $0 as? NSOutlineView }).first,
                   outline.numberOfRows == rows, outline.item(atRow: 0) as? ProjectGroup === navigation.groups.first { return outline }
                try await Task.sleep(for: .milliseconds(1))
            }
            throw CodeError(message: "The native project outline did not display the current catalog page")
        }
        _ = try await paint(rows: 380)
        var allProjects: [Double] = [], allModel: [Double] = [], allLayout: [Double] = [], selectedProject: [Double] = []
        for _ in 0..<20 {
            let allStart = ContinuousClock.now
            await navigation.refresh()
            let modelFinished = ContinuousClock.now
            allModel.append(milliseconds(allStart.duration(to: modelFinished)))
            let outline = try await paint(rows: 380)
            allProjects.append(milliseconds(allStart.duration(to: .now)))
            allLayout.append(milliseconds(modelFinished.duration(to: .now)))
            XCTAssertEqual(navigation.groups.count, 80)
            XCTAssertEqual(navigation.groups.reduce(0) { $0 + $1.threads.count }, 300)
            XCTAssertLessThan(descendants(outline).filter { $0 is NSTableRowView }.count, 40)
            let selectedStart = ContinuousClock.now
            await navigation.refresh(project: project)
            _ = try await paint(rows: 51)
            selectedProject.append(milliseconds(selectedStart.duration(to: .now)))
            XCTAssertEqual(navigation.groups.map(\.project.id), ["p999"])
            XCTAssertEqual(navigation.groups[0].threads.count, 50)
        }
        func p95(_ values: [Double]) -> Double { values.sorted()[values.count * 95 / 100] }
        #if DEBUG
        let configuration = "debug"
        #else
        let configuration = "release"
        #endif
        let metrics: [String: Any] = ["configuration": configuration, "measurement": "Navigation query through native outline layout/display completion, excluding GPU presentation", "samplesPerOperation": 20, "storedProjects": 1000, "storedConversations": 50000, "allProjectsP95Ms": p95(allProjects), "allProjectsModelP95Ms": p95(allModel), "allProjectsLayoutP95Ms": p95(allLayout), "selectedProjectP95Ms": p95(selectedProject), "loadedProjectsInAllView": 80, "loadedConversationsInAllView": 300]
        print("NATIVE_CATALOG_PERFORMANCE " + String(decoding: try JSONSerialization.data(withJSONObject: metrics, options: [.sortedKeys]), as: UTF8.self))
        await navigation.refresh()
        var searches: [Double] = []
        for _ in 0..<10 {
            navigation.search = ""
            let start = ContinuousClock.now
            navigation.search = "Conversation"; await navigation.searchThreads()
            let deadline = Date().addingTimeInterval(5)
            var painted: NSTableView?
            while Date() < deadline {
                window.contentView?.layoutSubtreeIfNeeded(); window.displayIfNeeded()
                if let table = descendants(try XCTUnwrap(window.contentView)).compactMap({ $0 as? NSTableView }).first(where: { $0.accessibilityIdentifier() == "sidebar-search-results" }), table.numberOfRows == 81 {
                    painted = table; break
                }
                try await Task.sleep(for: .milliseconds(1))
            }
            let table = try XCTUnwrap(painted)
            searches.append(milliseconds(start.duration(to: .now)))
            XCTAssertEqual(navigation.searchResults.count, 80)
            XCTAssertEqual(navigation.groups.count, 80)
            XCTAssertLessThan(descendants(table).filter { $0 is NSTableRowView }.count, 40)
        }
        print("NATIVE_SEARCH_PERFORMANCE " + String(decoding: try JSONSerialization.data(withJSONObject: ["samples": 10, "storedConversations": 50000, "loadedResults": 80, "searchP95Ms": p95(searches), "measurement": "Full-text query through native search layout/display completion, excluding GPU presentation"], options: [.sortedKeys]), as: UTF8.self))
        window.makeKeyAndOrderFront(nil)
        let content = try XCTUnwrap(window.contentView)
        let field = try XCTUnwrap(descendants(content).compactMap { $0 as? NSTextField }.first { $0.accessibilityIdentifier() == "sidebar-search" })
        XCTAssertTrue(window.makeFirstResponder(field))
        let editor = try XCTUnwrap(window.firstResponder as? NSTextView)
        let searchDelegate = try XCTUnwrap(field.delegate as? SidebarSearchField.Coordinator)
        let table = try XCTUnwrap(descendants(content).compactMap { $0 as? NSTableView }.first { $0.accessibilityIdentifier() == "sidebar-search-results" })
        var keyboardMetrics: [[String: Any]] = []
        for loadedCount in [80, 10000] {
            while navigation.searchResults.count < loadedCount { await navigation.searchThreads(append: true) }
            try await Task.sleep(for: .milliseconds(100))
            content.layoutSubtreeIfNeeded(); window.displayIfNeeded()
            XCTAssertEqual(table.numberOfRows, loadedCount + 1)
            let revision = navigation.searchResultsRevision
            table.selectRowIndexes(IndexSet(integer: loadedCount - 2), byExtendingSelection: false)
            table.scrollRowToVisible(loadedCount - 2)
            try await Task.sleep(for: .milliseconds(50))
            for directCommand in [false, true] {
                var dispatch: [Double] = [], paint: [Double] = []
                for sample in 0..<110 {
                    let down = sample % 2 == 0, expected = table.selectedRow + (down ? 1 : -1)
                    let event = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: window.windowNumber, context: nil, characters: down ? "\u{f701}" : "\u{f700}", charactersIgnoringModifiers: down ? "\u{f701}" : "\u{f700}", isARepeat: false, keyCode: down ? 125 : 126))
                    var accepted = true
                    let start = ContinuousClock.now
                    if directCommand {
                        accepted = searchDelegate.control(field, textView: editor, doCommandBy: down ? #selector(NSResponder.moveDown(_:)) : #selector(NSResponder.moveUp(_:)))
                    } else { window.sendEvent(event) }
                    let handled = ContinuousClock.now
                    XCTAssertTrue(accepted)
                    let deadline = Date().addingTimeInterval(2)
                    repeat {
                        content.layoutSubtreeIfNeeded(); window.displayIfNeeded()
                        if table.selectedRow == expected { break }
                        try await Task.sleep(for: .milliseconds(1))
                    } while Date() < deadline
                    if sample >= 10 {
                        dispatch.append(milliseconds(start.duration(to: handled)))
                        paint.append(milliseconds(start.duration(to: .now)))
                    }
                    XCTAssertEqual(table.selectedRow, expected)
                }
                keyboardMetrics.append(["loadedResults": loadedCount, "path": directCommand ? "fieldCommand" : "nativeKey", "dispatchP95Ms": p95(dispatch), "keyToLayoutP95Ms": p95(paint)])
            }
            XCTAssertEqual(navigation.searchResultsRevision, revision, "Keyboard navigation must not reload search results")
            XCTAssertTrue(window.firstResponder === editor)
            XCTAssertLessThan(descendants(table).filter { $0 is NSTableRowView }.count, 40)
        }
        print("NATIVE_SEARCH_KEYBOARD_PERFORMANCE " + String(decoding: try JSONSerialization.data(withJSONObject: ["samples": 100, "storedConversations": 50000, "results": keyboardMetrics, "measurement": "Arrows near the end of loaded results; native key events and direct text-field commands, followed through native layout/display completion, excluding GPU presentation"], options: [.sortedKeys]), as: UTF8.self))
        var reveals: [Double] = []
        for index in 0..<10 {
            let id = "t\(49999 - index)"
            navigation.search = "Conversation \(49999 - index)"; await navigation.searchThreads()
            try await Task.sleep(for: .milliseconds(50))
            content.layoutSubtreeIfNeeded(); window.displayIfNeeded()
            XCTAssertEqual(navigation.searchResults.map(\.id), [id])
            XCTAssertTrue(window.makeFirstResponder(field))
            let event = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0,
                windowNumber: window.windowNumber, context: nil, characters: "\r", charactersIgnoringModifiers: "\r", isARepeat: false, keyCode: 36))
            let start = ContinuousClock.now
            window.sendEvent(event)
            let outline = try XCTUnwrap(descendants(content).compactMap { $0 as? NSOutlineView }.first)
            // AppKit rounds the clip origin to device pixels; row geometry can remain fractional.
            func isVisible() -> Bool {
                outline.visibleRect.insetBy(dx: 0, dy: -1 / window.backingScaleFactor).contains(outline.rect(ofRow: outline.selectedRow))
            }
            let deadline = Date().addingTimeInterval(5)
            repeat {
                content.layoutSubtreeIfNeeded(); window.displayIfNeeded()
                if (outline.item(atRow: outline.selectedRow) as? ThreadNode)?.thread.id == id,
                   isVisible() { break }
                try await Task.sleep(for: .milliseconds(1))
            } while Date() < deadline
            reveals.append(milliseconds(start.duration(to: .now)))
            XCTAssertEqual(conversation.thread?.id, id)
            XCTAssertEqual((outline.item(atRow: outline.selectedRow) as? ThreadNode)?.thread.id, id)
            XCTAssertTrue(isVisible(), "Selected row \(outline.selectedRow), frame \(outline.rect(ofRow: outline.selectedRow)), viewport \(outline.visibleRect)")
            guard isVisible() else { return }
            XCTAssertEqual(navigation.groups.count, 81)
            XCTAssertEqual(navigation.groups.reduce(0) { $0 + $1.threads.count }, 300)
            XCTAssertEqual(navigation.groups.filter { $0.revealedThread != nil }.count, 1)
            XCTAssertLessThan(descendants(outline).filter { $0 is NSTableRowView }.count, 40)
        }
        print("NATIVE_REVEAL_PERFORMANCE " + String(decoding: try JSONSerialization.data(withJSONObject: ["samples": 10, "storedProjects": 1000, "storedConversations": 50000, "revealP95Ms": p95(reveals), "measurement": "Return on a search result outside loaded projects through conversation open and visible selected catalog row; native layout/display completion, excluding GPU presentation"], options: [.sortedKeys]), as: UTF8.self))
        let outline = try XCTUnwrap(descendants(content).compactMap { $0 as? NSOutlineView }.first)
        let scroll = try XCTUnwrap(outline.enclosingScrollView)
        let offset = outline.rect(ofRow: outline.selectedRow).minY - scroll.contentView.bounds.minY
        let revealRequest = navigation.revealRequest
        XCTAssertEqual(navigation.selectedThreadID, "t49990")
        var refreshes: [Double] = [], refreshModel: [Double] = [], refreshLayout: [Double] = []
        for sample in 0..<10 {
            let title = "Retained refresh \(sample)", status = sample.isMultiple(of: 2) ? "running" : "waiting"
            try await store.write(["threads": [["id": "t49990", "projectId": "p999", "title": title,
                                                "provider": "codex", "status": status, "updatedAt": 49990]]])
            let start = ContinuousClock.now
            await navigation.refresh()
            let modelFinished = ContinuousClock.now
            let deadline = Date().addingTimeInterval(5)
            repeat {
                content.layoutSubtreeIfNeeded(); window.displayIfNeeded()
                if (outline.item(atRow: outline.selectedRow) as? ThreadNode)?.thread.title == title,
                   (outline.view(atColumn: 0, row: outline.selectedRow, makeIfNecessary: false) as? NSTableCellView)?.textField?.stringValue == title {
                    break
                }
                try await Task.sleep(for: .milliseconds(1))
            } while Date() < deadline
            refreshes.append(milliseconds(start.duration(to: .now)))
            refreshModel.append(milliseconds(start.duration(to: modelFinished)))
            refreshLayout.append(milliseconds(modelFinished.duration(to: .now)))
            XCTAssertEqual(navigation.groups.count, 81)
            XCTAssertEqual(navigation.groups.reduce(0) { $0 + $1.threads.count }, 300)
            XCTAssertEqual(navigation.groups.filter { $0.revealedThread != nil }.count, 1)
            let retained = try XCTUnwrap(navigation.groups.first { $0.project.id == "p999" }?.revealedThread)
            XCTAssertEqual(retained.thread.id, "t49990")
            XCTAssertEqual(retained.thread.title, title); XCTAssertEqual(retained.thread.status, status)
            XCTAssertEqual(navigation.revealRequest, revealRequest)
            XCTAssertEqual(navigation.selectedThreadID, "t49990")
            XCTAssertEqual((outline.item(atRow: outline.selectedRow) as? ThreadNode)?.thread.id, "t49990")
            XCTAssertEqual((outline.item(atRow: outline.selectedRow) as? ThreadNode)?.thread.status, status)
            XCTAssertEqual((outline.view(atColumn: 0, row: outline.selectedRow, makeIfNecessary: false) as? NSTableCellView)?.textField?.stringValue, title)
            // AppKit can revise offscreen height estimates; preserve the row's position in the viewport.
            XCTAssertEqual(outline.rect(ofRow: outline.selectedRow).minY - scroll.contentView.bounds.minY, offset, accuracy: 1)
        }
        print("NATIVE_RETAINED_REVEAL_REFRESH_PERFORMANCE " + String(decoding: try JSONSerialization.data(withJSONObject: ["samples": 10, "storedProjects": 1000, "storedConversations": 50000, "loadedProjects": 81, "loadedConversations": 300, "retainedConversations": 1, "refreshP95Ms": p95(refreshes), "modelP95Ms": p95(refreshModel), "layoutP95Ms": p95(refreshLayout), "measurement": "Full catalog refresh with an active conversation outside the first project page through updated native row layout/display completion, excluding GPU presentation"], options: [.sortedKeys]), as: UTF8.self))
    }
    @MainActor func testNativeSidebarAfterExtendedBrowsing() async throws {
        _ = NSApplication.shared
        let store = try await HistoryStore(path: ":memory:")
        try await store.write(["projects": (0..<1000).map { ["id": "p\($0)", "title": String(format: "Project %04d", $0)] }])
        for batch in 0..<50 {
            try await store.write(["threads": (0..<1000).map { i in
                let n = batch * 1000 + i
                return ["id": "t\(n)", "projectId": "p\(n / 50)", "title": "Conversation \(n)", "provider": "codex", "updatedAt": n] as [String: Any]
            }])
        }
        let navigation = NavigationModel(store: store), conversation = ConversationModel(store: store)
        await navigation.refresh()
        while navigation.hasMoreProjects { await navigation.refresh(append: true) }
        for group in navigation.groups where !group.loaded { await navigation.load(group) }
        navigation.selectedThreadID = "t49990"
        let window = HeyCodeWindow(navigation: navigation, conversation: conversation)
        window.orderFront(nil); defer { window.close() }
        try await Task.sleep(for: .milliseconds(250))
        window.contentView?.layoutSubtreeIfNeeded(); window.displayIfNeeded()
        let outline = try XCTUnwrap(descendants(try XCTUnwrap(window.contentView)).compactMap { $0 as? NSOutlineView }.first)
        XCTAssertEqual(outline.numberOfRows, 51000)
        let group = try XCTUnwrap(navigation.groups.last)
        outline.scrollRowToVisible(outline.numberOfRows - 10)
        var updates: [Double] = []
        for sample in 0..<10 {
            try await store.write(["threads": [["id": "t49999", "projectId": "p999", "title": "Updated \(sample)", "provider": "codex", "updatedAt": 49999]]])
            let start = ContinuousClock.now
            await navigation.load(group)
            let deadline = Date().addingTimeInterval(5)
            while Date() < deadline {
                window.contentView?.layoutSubtreeIfNeeded(); window.displayIfNeeded()
                if outline.item(atRow: 50950) as? ThreadNode === group.threads.first { break }
                try await Task.sleep(for: .milliseconds(1))
            }
            XCTAssertTrue(outline.item(atRow: 50950) as? ThreadNode === group.threads.first)
            updates.append(milliseconds(start.duration(to: .now)))
            XCTAssertEqual(outline.numberOfRows, 51000)
            XCTAssertEqual((outline.item(atRow: outline.selectedRow) as? ThreadNode)?.thread.id, "t49990")
            XCTAssertLessThan(descendants(outline).filter { $0 is NSTableRowView }.count, 40)
        }
        #if DEBUG
        let configuration = "debug"
        #else
        let configuration = "release"
        #endif
        let metrics: [String: Any] = ["configuration": configuration, "storedProjects": 1000, "loadedConversations": 50000, "outlineRows": outline.numberOfRows, "samples": 10, "groupUpdateP95Ms": updates.sorted()[9], "measurement": "One project update through native outline layout/display completion after browsing the full catalog, excluding GPU presentation"]
        print("NATIVE_BROWSED_CATALOG_PERFORMANCE " + String(decoding: try JSONSerialization.data(withJSONObject: metrics, options: [.sortedKeys]), as: UTF8.self))
        let collapsed = try XCTUnwrap(navigation.groups.first)
        outline.collapseItem(collapsed)
        await navigation.load(collapsed)
        try await Task.sleep(for: .milliseconds(40))
        window.contentView?.layoutSubtreeIfNeeded(); window.displayIfNeeded()
        XCTAssertFalse(outline.isItemExpanded(collapsed))
        XCTAssertEqual(outline.numberOfRows, 50950)
        XCTAssertEqual((outline.item(atRow: outline.selectedRow) as? ThreadNode)?.thread.id, "t49990")
        var refreshes: [Double] = [], refreshModel: [Double] = [], refreshLayout: [Double] = []
        var retainedRows: [Int] = [], visibleRows: [Int] = []
        for sample in 0..<10 {
            try await store.write(["threads": [["id": "t3999", "projectId": "p79", "title": "Refresh \(sample)", "provider": "codex", "updatedAt": 3999]]])
            let start = ContinuousClock.now
            await navigation.refresh()
            let modelFinished = ContinuousClock.now
            let deadline = Date().addingTimeInterval(5)
            while Date() < deadline {
                window.contentView?.layoutSubtreeIfNeeded(); window.displayIfNeeded()
                if outline.numberOfRows == 4030, outline.item(atRow: 0) as? ProjectGroup === navigation.groups.first { break }
                try await Task.sleep(for: .milliseconds(1))
            }
            refreshes.append(milliseconds(start.duration(to: .now)))
            refreshModel.append(milliseconds(start.duration(to: modelFinished)))
            refreshLayout.append(milliseconds(modelFinished.duration(to: .now)))
            XCTAssertEqual(navigation.groups.count, 80)
            XCTAssertEqual(navigation.groups.filter(\.loaded).count, 80)
            XCTAssertEqual(navigation.groups.reduce(0) { $0 + $1.threads.count }, 4000)
            XCTAssertEqual(navigation.groups.last?.threads.first?.thread.title, "Refresh \(sample)")
            XCTAssertTrue(navigation.hasMoreProjects)
            XCTAssertEqual(outline.numberOfRows, 4030)
            let rows = descendants(outline).compactMap { $0 as? NSTableRowView }
            retainedRows.append(rows.count)
            visibleRows.append(rows.filter { !$0.isHiddenOrHasHiddenAncestor && outline.visibleRect.intersects($0.convert($0.bounds, to: outline)) }.count)
            let viewportRows = outline.rows(in: outline.visibleRect).length
            XCTAssertLessThanOrEqual(visibleRows.last!, viewportRows + 2)
            // A full reload can keep native rows around the old and new viewport in its reuse pool.
            XCTAssertLessThanOrEqual(rows.count, 3 * viewportRows + 8)
            XCTAssertLessThanOrEqual(rows.count, retainedRows[0] + 2, "Repeated refreshes must not grow the native reuse pool")
        }
        print("NATIVE_BROWSED_REFRESH_PERFORMANCE " + String(decoding: try JSONSerialization.data(withJSONObject: ["samples": 10, "storedProjects": 1000, "storedConversations": 50000, "refreshedProjects": 80, "refreshedConversations": 4000, "retainedNativeRows": retainedRows, "visibleNativeRows": visibleRows, "refreshP95Ms": refreshes.sorted()[9], "modelP95Ms": refreshModel.sorted()[9], "layoutP95Ms": refreshLayout.sorted()[9], "measurement": "Full catalog refresh after browsing every project; fresh pages for the returned 80 projects through native layout/display completion, excluding GPU presentation"], options: [.sortedKeys]), as: UTF8.self))
    }
    @MainActor private func waitForPaint(_ window: NSWindow, containing text: String) async throws -> NSTableView {
        let deadline = Date().addingTimeInterval(5)
        while Date() < deadline {
            window.contentView?.layoutSubtreeIfNeeded(); window.displayIfNeeded()
            let views = descendants(try XCTUnwrap(window.contentView))
            if let table = views.compactMap({ $0 as? NSTableView }).first(where: { !($0 is NSOutlineView) }),
               let body = descendants(table).compactMap({ $0 as? NSTextView }).first(where: { $0.string.contains(text) }),
               let container = body.textContainer, let layout = body.layoutManager {
                layout.ensureLayout(for: container)
                if layout.usedRect(for: container).height <= body.bounds.height + 1 { return table }
            }
            try await Task.sleep(for: .milliseconds(1))
        }
        throw CodeError(message: "Native transcript did not paint the expected message")
    }
    @MainActor func testNativeTranscriptAtExcerptLimit() async throws {
        _ = NSApplication.shared
        let store = try await HistoryStore(path: ":memory:")
        try await store.write(["projects": [["id": "p", "title": "Native stress"]], "threads": [["id": "t", "projectId": "p", "title": "Long native transcript", "provider": "codex", "status": "running"]]])
        let text = String(repeating: "**Native history** with `code` and selectable text. A paragraph that wraps across the window.\n\n", count: 100)
        for batch in 0..<2 {
            try await store.write(["messages": (0..<1000).map { ["threadId": "t", "id": "m\(batch * 1000 + $0)", "kind": $0 % 2 == 0 ? "user" : "assistant", "text": "Message \(batch * 1000 + $0)\n\n" + ($0 % 2 == 0 ? String(text.prefix(8000)) : text)] }])
        }
        try await store.write(["threads": [["id": "other", "projectId": "p", "title": "Other conversation", "provider": "claude"]], "messages": (1920..<2000).map { ["threadId": "other", "id": "m\($0)", "kind": $0 % 2 == 0 ? "user" : "assistant", "text": "Other \($0)\n\n" + ($0 % 2 == 0 ? String(text.prefix(8000)) : text)] }])
        let navigation = NavigationModel(store: store), conversation = ConversationModel(store: store)
        await navigation.refresh(); await conversation.open("t")
        let start = ContinuousClock.now
        let window = HeyCodeWindow(navigation: navigation, conversation: conversation)
        window.orderFront(nil); defer { window.close() }
        let table = try await waitForPaint(window, containing: "Message 1999")
        let firstPaint = milliseconds(start.duration(to: .now))
        var refresh: [Double] = [], refreshModel: [Double] = [], refreshLayout: [Double] = [], fullRead: [Double] = [], changedRead: [Double] = [], resize: [Double] = [], scroll: [Double] = [], switching: [Double] = []
        for sample in 0..<20 {
            try await store.write(["messages": [["threadId": "t", "id": "m1999", "kind": "assistant", "text": "Update \(sample)\n\n" + text]]])
            let (full, fullMilliseconds) = try await store.measuredPage(["op": "messages", "threadId": "t"])
            fullRead.append(fullMilliseconds)
            let known = Dictionary(uniqueKeysWithValues: conversation.items.map { (String($0.sequence), $0.revision) })
            let (changed, changedMilliseconds) = try await store.measuredPage(["op": "messages", "threadId": "t", "known": known])
            changedRead.append(changedMilliseconds)
            XCTAssertEqual(full.items.count, 80); XCTAssertEqual(changed.items.count, 1)
            XCTAssertEqual(changed.order, full.order)
            let start = ContinuousClock.now
            await conversation.refreshLatest()
            let modelFinished = ContinuousClock.now
            refreshModel.append(milliseconds(start.duration(to: modelFinished)))
            _ = try await waitForPaint(window, containing: "Update \(sample)\n")
            refreshLayout.append(milliseconds(modelFinished.duration(to: .now)))
            refresh.append(milliseconds(start.duration(to: .now)))
        }
        var visibleText = "Update 19\n"
        for sample in 0..<20 {
            let start = ContinuousClock.now
            window.setContentSize(NSSize(width: sample % 2 == 0 ? 1000 : 1260, height: 880))
            _ = try await waitForPaint(window, containing: visibleText)
            resize.append(milliseconds(start.duration(to: .now)))
            let scrollStart = ContinuousClock.now
            table.scrollRowToVisible(sample % 2 == 0 ? 0 : table.numberOfRows - 1)
            visibleText = sample % 2 == 0 ? "Message 1920\n" : "Update 19\n"
            _ = try await waitForPaint(window, containing: visibleText)
            scroll.append(milliseconds(scrollStart.duration(to: .now)))
        }
        conversation.actions.send = { _, _, _ in XCTFail("Page navigation must not send a message") }
        window.makeKeyAndOrderFront(nil)
        try await Task.sleep(for: .milliseconds(100))
        let composer = try XCTUnwrap(descendants(try XCTUnwrap(window.contentView)).compactMap { $0 as? NSTextView }.first { $0.accessibilityIdentifier() == "message-composer" })
        XCTAssertTrue(window.makeFirstResponder(composer))
        let clip = try XCTUnwrap(table.enclosingScrollView).contentView
        let motionRow = table.rows(in: clip.bounds).location
        let motionOffset = table.rect(ofRow: motionRow).minY - clip.bounds.minY
        let motionRevision = conversation.revision
        let motionStart = ContinuousClock.now
        var updateTimes: [Double] = []
        updateTimes.reserveCapacity(256)
        var previousOrigin = clip.bounds.origin
        let observer = NotificationCenter.default.addObserver(forName: NSView.boundsDidChangeNotification, object: clip, queue: nil) { _ in
            MainActor.assumeIsolated {
                guard clip.bounds.origin != previousOrigin else { return }
                previousOrigin = clip.bounds.origin
                if updateTimes.count < 2048 { updateTimes.append(self.milliseconds(motionStart.duration(to: .now))) }
            }
        }
        defer { NotificationCenter.default.removeObserver(observer) }
        func pageEvent(_ type: NSEvent.EventType) throws {
            let event = try XCTUnwrap(NSEvent.keyEvent(with: type, location: .zero, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber, context: nil, characters: "\u{f72c}", charactersIgnoringModifiers: "\u{f72c}", isARepeat: false, keyCode: 116))
            window.sendEvent(event)
        }
        try pageEvent(.keyDown)
        try await Task.sleep(for: .seconds(1))
        let motionDuration = milliseconds(motionStart.duration(to: .now))
        try pageEvent(.keyUp)
        NotificationCenter.default.removeObserver(observer)
        XCTAssertGreaterThan(updateTimes.count, 10, "A held page key must deliver continuing native scroll updates")
        XCTAssertLessThan(updateTimes.count, 2048, "The bounded cadence sample buffer must not overflow")
        XCTAssertGreaterThan(table.rect(ofRow: motionRow).minY - clip.bounds.minY - motionOffset, clip.bounds.height, "Holding must move farther than the initial page")
        XCTAssertEqual(conversation.revision, motionRevision, "Page motion must not reload the transcript")
        XCTAssertEqual(conversation.items.count, 80)
        let motionRows = descendants(table).filter { $0 is NSTableRowView }.count
        XCTAssertLessThan(motionRows, 35)
        // Settle any deferred row measurement before checking that the released key stays still.
        try await Task.sleep(for: .milliseconds(80))
        let releasedRow = table.rows(in: clip.bounds).location
        let releasedOffset = table.rect(ofRow: releasedRow).minY - clip.bounds.minY
        try await Task.sleep(for: .milliseconds(150))
        XCTAssertEqual(table.rect(ofRow: releasedRow).minY - clip.bounds.minY, releasedOffset, accuracy: 1)
        let boundaries = [0] + updateTimes + [motionDuration]
        let updateGaps = zip(boundaries, boundaries.dropFirst()).map { $0.1 - $0.0 }.sorted()
        let motionMetrics: [String: Any] = ["measurement": "Native clip-origin notification cadence during initial page animation and a held PageUp over long excerpts; gaps include startup and the final interval before key release; excludes GPU presentation and is not display-frame timing", "heldDurationMs": motionDuration, "clipUpdates": updateTimes.count, "keyToFirstClipUpdateMs": try XCTUnwrap(updateTimes.first), "clipUpdateGapP95Ms": updateGaps[updateGaps.count * 95 / 100], "maxClipUpdateGapMs": try XCTUnwrap(updateGaps.last), "retainedMessages": conversation.items.count, "liveNativeRows": motionRows]
        print("NATIVE_PAGE_MOTION_PERFORMANCE " + String(decoding: try JSONSerialization.data(withJSONObject: motionMetrics, options: [.sortedKeys]), as: UTF8.self))
        for sample in 0..<20 {
            let start = ContinuousClock.now
            await conversation.open(sample % 2 == 0 ? "other" : "t")
            _ = try await waitForPaint(window, containing: sample % 2 == 0 ? "Other 1999\n" : "Update 19\n")
            switching.append(milliseconds(start.duration(to: .now)))
        }
        XCTAssertEqual(table.numberOfRows, 80)
        let liveRows = descendants(table).filter { $0 is NSTableRowView }.count
        XCTAssertLessThan(liveRows, 35)
        XCTAssertLessThanOrEqual(conversation.items.count, 160)
        func p95(_ values: [Double]) -> Double { values.sorted()[values.count * 95 / 100] }
        conversation.draft = "Existing draft "
        try await Task.sleep(for: .milliseconds(80))
        let content = try XCTUnwrap(window.contentView)
        let reply = try XCTUnwrap(descendants(table).compactMap { $0 as? NSTextView }.first { !$0.isEditable })
        let typingRevision = conversation.revision
        var handoff: [Double] = [], handoffLayout: [Double] = []
        for sample in 0..<60 {
            composer.setSelectedRange(NSRange(location: 0, length: 3))
            XCTAssertTrue(window.makeFirstResponder(sample % 2 == 0 ? reply : table))
            let event = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                windowNumber: window.windowNumber, context: nil, characters: "x", charactersIgnoringModifiers: "x", isARepeat: false, keyCode: 7))
            let start = ContinuousClock.now
            window.sendEvent(event)
            let handled = ContinuousClock.now
            try await Task.sleep(for: .milliseconds(1))
            content.layoutSubtreeIfNeeded(); window.displayIfNeeded()
            if sample >= 10 {
                handoff.append(milliseconds(start.duration(to: handled)))
                handoffLayout.append(milliseconds(start.duration(to: .now)))
            }
            XCTAssertTrue(window.firstResponder === composer)
            XCTAssertEqual(conversation.draft, "Existing draft " + String(repeating: "x", count: sample + 1))
        }
        XCTAssertEqual(conversation.revision, typingRevision, "Typing handoff must not refresh the transcript")
        XCTAssertEqual(conversation.items.count, 80)
        XCTAssertLessThan(descendants(table).filter { $0 is NSTableRowView }.count, 35)
        print("NATIVE_COMPOSER_HANDOFF_PERFORMANCE " + String(decoding: try JSONSerialization.data(withJSONObject: ["samples": 50, "storedMessages": 2080, "retainedMessages": 80, "dispatchP95Ms": p95(handoff), "keyToLayoutP95Ms": p95(handoffLayout), "measurement": "Native key from alternating selected transcript text and table focus through composer insertion/layout/display; includes 1 ms render yield; excludes GPU presentation"], options: [.sortedKeys]), as: UTF8.self))
        #if DEBUG
        let configuration = "debug"
        #else
        let configuration = "release"
        #endif
        let metrics: [String: Any] = ["configuration": configuration, "measurement": "AppKit layout/display completion, excluding GPU presentation; refresh/model includes 16 ms coalescing; layout is time after model refresh returns; page reads time Rust query and Swift decoding within the store actor, excluding actor scheduling", "samplesPerOperation": 20, "initialNativePaintMs": firstPaint, "refreshToNativePaintP95Ms": p95(refresh), "refreshModelP95Ms": p95(refreshModel), "refreshLayoutP95Ms": p95(refreshLayout), "fullPageReadP95Ms": p95(fullRead), "changedPageReadP95Ms": p95(changedRead), "resizeLayoutP95Ms": p95(resize), "scrollLayoutP95Ms": p95(scroll), "switchToNativePaintP95Ms": p95(switching), "workload": "Alternating 8,000-character user text and maximum-length assistant excerpts", "storedMessages": 2080, "retainedMessages": conversation.items.count, "liveNativeRows": liveRows, "excerptCharacters": 8192]
        print("NATIVE_PERFORMANCE " + String(decoding: try JSONSerialization.data(withJSONObject: metrics, options: [.sortedKeys]), as: UTF8.self))
    }
    private func milliseconds(_ duration: Duration) -> Double { Double(duration.components.seconds) * 1000 + Double(duration.components.attoseconds) / 1e15 }
}

private extension HistoryStore {
    func measuredPage(_ request: [String: Any]) throws -> (TranscriptPage, Double) {
        let start = ContinuousClock.now
        let page: TranscriptPage = try call(request)
        let elapsed = start.duration(to: .now)
        return (page, Double(elapsed.components.seconds) * 1000 + Double(elapsed.components.attoseconds) / 1e15)
    }
}
