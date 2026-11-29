import AppKit
import SwiftUI
import XCTest
@testable import HeyCode

final class SidebarHeaderTests: XCTestCase {
    @MainActor func testProjectActionKeepsItsProjectAcrossBackgroundRefreshes() async throws {
        _ = NSApplication.shared
        let store = try await HistoryStore(path: ":memory:")
        try await store.write(["projects": [["id": "a", "title": "Alpha"], ["id": "b", "title": "Beta"]]])
        let navigation = NavigationModel(store: store)
        await navigation.refresh()
        var created: [String?] = []
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 264, height: 420), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = NSHostingView(rootView: ProjectSidebar(navigation: navigation, open: { _ in XCTFail("Unexpected conversation activation") }, newChat: { created.append($0) }))
        window.makeKeyAndOrderFront(nil); defer { window.close() }
        func descendants(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap(descendants) }
        func settle() async throws { try await Task.sleep(for: .milliseconds(160)); window.contentView?.layoutSubtreeIfNeeded() }
        func key(_ characters: String, code: UInt16) async throws {
            let event = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: window.windowNumber, context: nil, characters: characters, charactersIgnoringModifiers: characters, isARepeat: false, keyCode: code))
            window.sendEvent(event); try await settle()
        }
        try await settle()
        let outline = try XCTUnwrap(descendants(try XCTUnwrap(window.contentView)).compactMap { $0 as? NSOutlineView }.first)
        for global in [false, true] {
            let group = try XCTUnwrap(navigation.groups.first { $0.project.id == "b" })
            XCTAssertTrue(window.makeFirstResponder(outline))
            outline.selectRowIndexes(IndexSet(integer: outline.row(forItem: group)), byExtendingSelection: false)
            try await key("\t", code: 48)
            XCTAssertEqual((window.firstResponder as? NSButton)?.accessibilityIdentifier(), "project-new-thread-b")
            try await store.write(["threads": [["id": global ? "second" : "first", "projectId": "b", "title": "New activity", "provider": "codex"]]])
            if global {
                try await store.write(["projects": [["id": "before", "title": "Aardvark"]]])
                await navigation.refresh()
            } else { await navigation.load(group) }
            try await settle()
            XCTAssertEqual((window.firstResponder as? NSButton)?.accessibilityIdentifier(), "project-new-thread-b", "Background updates must preserve focus on the same project's action; got \(String(describing: window.firstResponder))")
            try await key("\r", code: 36)
            XCTAssertEqual(created, global ? ["b", "b"] : ["b"], "The next Return must still create in the focused project")
        }
        let search = try XCTUnwrap(descendants(try XCTUnwrap(window.contentView)).compactMap { $0 as? NSTextField }.first { $0.accessibilityIdentifier() == "sidebar-search" })
        for moveToSearch in [false, true] {
            let group = try XCTUnwrap(navigation.groups.first { $0.project.id == "b" })
            XCTAssertTrue(window.makeFirstResponder(outline))
            outline.selectRowIndexes(IndexSet(integer: outline.row(forItem: group)), byExtendingSelection: false)
            try await key("\t", code: 48)
            XCTAssertEqual((window.firstResponder as? NSButton)?.accessibilityIdentifier(), "project-new-thread-b")
            let entered = DispatchSemaphore(value: 0), release = DispatchSemaphore(value: 0)
            let held = Task.detached { await store.holdForRaceTest(entered: entered, release: release) }
            defer { release.signal() }
            XCTAssertEqual(entered.wait(timeout: .now() + 2), .success)
            let refresh = Task { await navigation.refresh() }
            try await settle(); XCTAssertTrue(navigation.isLoading)
            if moveToSearch { XCTAssertTrue(window.makeFirstResponder(search)) }
            let editor = search.currentEditor()
            release.signal(); await held.value; await refresh.value; try await settle()
            if moveToSearch {
                XCTAssertNotNil(editor)
                XCTAssertTrue(window.firstResponder === editor, "A completed refresh must not steal focus back from search")
            } else {
                XCTAssertEqual((window.firstResponder as? NSButton)?.accessibilityIdentifier(), "project-new-thread-b", "Disabling actions during a delayed refresh must not lose their keyboard position")
            }
        }
        XCTAssertEqual(created, ["b", "b"])
        let group = try XCTUnwrap(navigation.groups.first { $0.project.id == "b" })
        XCTAssertTrue(window.makeFirstResponder(outline))
        outline.selectRowIndexes(IndexSet(integer: outline.row(forItem: group)), byExtendingSelection: false)
        try await key("\t", code: 48)
        XCTAssertEqual((window.firstResponder as? NSButton)?.accessibilityIdentifier(), "project-new-thread-b")
        try await store.write(["projects": (0..<15).map { ["id": "between\($0)", "title": String(format: "Alpine %02d", $0)] }])
        await navigation.refresh(); try await settle()
        XCTAssertEqual((window.firstResponder as? NSButton)?.accessibilityIdentifier(), "project-new-thread-b", "A refreshed project action must remain usable when new rows move it beyond the old viewport")
        let action = try XCTUnwrap(window.firstResponder as? NSButton)
        XCTAssertTrue(outline.visibleRect.contains(action.convert(action.bounds, to: outline)), "Restored keyboard focus must be visible")
        try await key("\r", code: 36)
        XCTAssertEqual(created, ["b", "b", "b"])
    }

    @MainActor func testClearTargetAndNewThreadKeyboardPreserveProjectScope() async throws {
        _ = NSApplication.shared
        NSApp.accessibilitySetValue(true, forAttribute: .init(rawValue: "AXEnhancedUserInterface"))
        defer { NSApp.accessibilitySetValue(false, forAttribute: .init(rawValue: "AXEnhancedUserInterface")) }
        let store = try await HistoryStore(path: ":memory:")
        try await store.write(["projects": [["id": "a", "title": "Alpha"], ["id": "b", "title": "Beta"]], "threads": [["id": "t", "projectId": "a", "title": "Thread", "provider": "codex"]]])
        let navigation = NavigationModel(store: store)
        await navigation.refresh()
        let project = try XCTUnwrap(navigation.groups.first?.project)
        await navigation.refresh(project: project)
        navigation.selectedThreadID = "t"
        var created: [String?] = []
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 264, height: 420), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = NSHostingView(rootView: ProjectSidebar(navigation: navigation, currentProjectID: "a", open: { _ in XCTFail("Unexpected conversation activation") }, newChat: { created.append($0) }))
        window.makeKeyAndOrderFront(nil); defer { window.close() }
        func settle() async throws { try await Task.sleep(for: .milliseconds(180)); window.contentView?.layoutSubtreeIfNeeded() }
        func descendants(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap(descendants) }
        func attribute(_ object: NSObject, _ name: String) -> Any? {
            let selector = NSSelectorFromString(name)
            return object.responds(to: selector) ? object.perform(selector)?.takeUnretainedValue() : nil
        }
        func control(_ id: String) throws -> NSAccessibilityElementProtocol {
            func find(_ value: Any) -> NSObject? {
                guard let object = value as? NSObject else { return nil }
                if attribute(object, "accessibilityIdentifier") as? String == id { return object }
                return (attribute(object, "accessibilityChildren") as? [Any] ?? []).lazy.compactMap(find).first
            }
            return try XCTUnwrap(find(window) as? NSAccessibilityElementProtocol)
        }
        func click(_ screenPoint: NSPoint, modifiers: NSEvent.ModifierFlags = []) throws {
            let point = window.convertPoint(fromScreen: screenPoint)
            func event(_ type: NSEvent.EventType) throws -> NSEvent {
                try XCTUnwrap(NSEvent.mouseEvent(with: type, location: point, modifierFlags: modifiers, timestamp: 0, windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1))
            }
            NSApp.postEvent(try event(.leftMouseUp), atStart: true); NSApp.sendEvent(try event(.leftMouseDown))
            if let up = NSApp.nextEvent(matching: .leftMouseUp, until: Date(), inMode: .default, dequeue: true) { NSApp.sendEvent(up) }
        }
        func key(_ characters: String, code: UInt16, repeatKey: Bool = false) async throws {
            let event = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: window.windowNumber, context: nil, characters: characters, charactersIgnoringModifiers: characters, isARepeat: repeatKey, keyCode: code))
            NSApp.postEvent(event, atStart: true)
            NSApp.sendEvent(try XCTUnwrap(NSApp.nextEvent(matching: .keyDown, until: Date(), inMode: .default, dequeue: true)))
            try await settle()
        }
        try await settle()
        let field = try XCTUnwrap(descendants(try XCTUnwrap(window.contentView)).compactMap { $0 as? NSTextField }.first { $0.accessibilityIdentifier() == "sidebar-search" })
        XCTAssertTrue(window.makeFirstResponder(field))
        let editor = try XCTUnwrap(window.firstResponder as? NSTextView)
        editor.insertText("Thread", replacementRange: NSRange(location: NSNotFound, length: 0)); try await settle()
        let clear = try control("clear-thread-search").accessibilityFrame()
        XCTAssertEqual(clear.width, 20, accuracy: 1); XCTAssertEqual(clear.height, 20, accuracy: 1)
        try click(NSPoint(x: clear.minX + 1, y: clear.midY)); try await settle()
        XCTAssertEqual(navigation.search, "", "The clear target includes padding outside the icon")
        XCTAssertTrue(window.firstResponder === editor, "Clearing search returns typing to its field")
        editor.insertText("Thread", replacementRange: NSRange(location: NSNotFound, length: 0)); try await settle()
        try await key("\t", code: 48); try await key("\r", code: 36)
        XCTAssertEqual(navigation.search, "", "Tab reaches Clear search and Return clears it")
        XCTAssertTrue(window.firstResponder === editor, "Keyboard clearing returns typing to search")
        try await key("\t", code: 48); try await key("\t", code: 48)
        try await key("\r", code: 36)
        XCTAssertEqual(created, ["a"], "Tab reaches New thread and Return uses the selected project")
        try await key(" ", code: 49)
        XCTAssertEqual(created, ["a", "a"], "Space runs the action once")
        try await key(" ", code: 49, repeatKey: true)
        XCTAssertEqual(created.count, 2, "Holding Space must not repeat creation")
        var pending: CheckedContinuation<Void, Never>?
        defer { pending?.resume() }
        let creating = Task {
            await navigation.createThread(projectID: "a") { _ in
                await withCheckedContinuation { pending = $0 }
                throw CodeError(message: "Creation unavailable")
            }
        }
        try await settle(); XCTAssertTrue(navigation.creatingThread)
        let newThread = try control("new-thread-trigger").accessibilityFrame()
        XCTAssertEqual(newThread.width, 28, accuracy: 1); XCTAssertEqual(newThread.height, 28, accuracy: 1)
        try click(NSPoint(x: newThread.midX, y: newThread.midY)); try await key("\r", code: 36)
        XCTAssertEqual(created.count, 2, "A disabled action cannot create another thread")
        pending?.resume(); pending = nil; _ = await creating.value; try await settle()
        try click(NSPoint(x: newThread.midX, y: newThread.midY), modifiers: .shift); try await settle()
        XCTAssertEqual(created.count, 3); XCTAssertNil(created.last ?? nil, "Shift-click retains the existing local-thread action")
        XCTAssertEqual(navigation.selectedProject?.id, "a"); XCTAssertEqual(navigation.selectedThreadID, "t")
    }
}
