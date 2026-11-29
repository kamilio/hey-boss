import AppKit
import XCTest
@testable import HeyCode

final class GoalInteractionTests: XCTestCase {
    @MainActor func testGoalEditorCannotFollowNavigationIntoAnotherConversation() async throws {
        _ = NSApplication.shared
        NSApp.accessibilitySetValue(true, forAttribute: .init(rawValue: "AXEnhancedUserInterface"))
        defer { NSApp.accessibilitySetValue(false, forAttribute: .init(rawValue: "AXEnhancedUserInterface")) }
        let store = try await HistoryStore(path: ":memory:")
        try await store.write(["projects": [["id": "p", "title": "Project"]], "threads": [
            ["id": "a", "projectId": "p", "title": "First", "provider": "codex", "goal": ["objective": "First goal", "status": "active"]],
            ["id": "b", "projectId": "p", "title": "Second", "provider": "claude", "goal": ["objective": "Second goal", "status": "paused"]],
            ["id": "c", "projectId": "p", "title": "Third", "provider": "codex"],
        ]])
        let navigation = NavigationModel(store: store), conversation = ConversationModel(store: store)
        var mutations: [[String]] = []
        conversation.actions.goal = { id, objective, status in
            mutations.append([id, objective, status])
            let detail: ThreadDetail = try await store.call(["op": "thread", "id": id])
            let thread = try XCTUnwrap(detail.thread)
            try await store.write(["threads": [["id": id, "projectId": "p", "title": thread.title, "provider": thread.provider, "goal": ["objective": objective, "status": status]]]])
        }
        conversation.actions.send = { _, _, _ in }
        await navigation.refresh(); await conversation.open("a"); conversation.draft = "First draft"
        let window = HeyCodeWindow(navigation: navigation, conversation: conversation)
        window.makeKeyAndOrderFront(nil); defer { window.close() }
        func settle() async throws { try await Task.sleep(for: .milliseconds(250)); window.contentView?.layoutSubtreeIfNeeded() }
        func awaitGoal(_ status: String) async throws {
            for _ in 0..<40 {
                if window.attachedSheet == nil && conversation.thread?.goal?.status == status { break }
                try await Task.sleep(for: .milliseconds(25))
            }
            XCTAssertNil(conversation.error)
            XCTAssertEqual(conversation.thread?.goal?.status, status)
            try await settle()
        }
        func attribute(_ object: NSObject, _ name: String) -> Any? {
            let selector = NSSelectorFromString(name)
            return object.responds(to: selector) ? object.perform(selector)?.takeUnretainedValue() : nil
        }
        func click(_ label: String, in target: NSWindow) throws {
            func find(_ value: Any) -> NSObject? {
                guard let element = value as? NSObject else { return nil }
                if attribute(element, "accessibilityRole") as? String == "AXButton", attribute(element, "accessibilityLabel") as? String == label { return element }
                return (attribute(element, "accessibilityChildren") as? [Any] ?? []).lazy.compactMap(find).first
            }
            let button = try XCTUnwrap(find(target) as? NSAccessibilityElementProtocol, "Goal control \(label) is unavailable")
            let frame = button.accessibilityFrame(), point = target.convertPoint(fromScreen: NSPoint(x: frame.midX, y: frame.midY))
            func event(_ type: NSEvent.EventType) throws -> NSEvent {
                try XCTUnwrap(NSEvent.mouseEvent(with: type, location: point, modifierFlags: [], timestamp: 0, windowNumber: target.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1))
            }
            NSApp.postEvent(try event(.leftMouseUp), atStart: true); NSApp.sendEvent(try event(.leftMouseDown))
            if let up = NSApp.nextEvent(matching: .leftMouseUp, until: Date(), inMode: .default, dequeue: true) { NSApp.sendEvent(up) }
        }
        func descendants(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap(descendants) }
        func edit(_ text: String, button: String = "Edit") async throws -> NSWindow {
            try click(button, in: window); try await settle()
            let sheet = try XCTUnwrap(window.attachedSheet)
            let editor = try XCTUnwrap((sheet.firstResponder as? NSTextView) ?? sheet.contentView.flatMap { descendants($0).compactMap { $0 as? NSTextView }.first { $0.isEditable } })
            XCTAssertTrue(sheet.makeFirstResponder(editor))
            editor.selectAll(nil); editor.insertText(text, replacementRange: NSRange(location: NSNotFound, length: 0)); try await settle()
            return sheet
        }
        try await settle()
        try click("Edit", in: window); try await settle()
        let unchanged = try XCTUnwrap(window.attachedSheet)
        try click("Start goal", in: unchanged); try await awaitGoal("active")
        XCTAssertNil(window.attachedSheet, "An existing objective must be submittable without editing its text")
        XCTAssertEqual(mutations, [["a", "First goal", "active"]])
        mutations.removeAll()
        let first = try await edit("Only for the first conversation")
        let entered = DispatchSemaphore(value: 0), release = DispatchSemaphore(value: 0)
        let held = Task.detached { await store.holdForRaceTest(entered: entered, release: release) }
        defer { release.signal() }
        XCTAssertEqual(entered.wait(timeout: .now() + 2), .success)
        let paging = Task { await conversation.page(older: true) }
        try await settle()
        XCTAssertTrue(conversation.loading)
        XCTAssertTrue(window.attachedSheet === first, "Loading history must preserve an open goal editor")
        release.signal(); await held.value; await paging.value
        await conversation.refreshLatest(); try await settle()
        XCTAssertTrue(window.attachedSheet === first, "Refreshing the same conversation must preserve its open goal editor")
        await conversation.open("b"); conversation.draft = "Second draft"; try await settle()
        XCTAssertNil(window.attachedSheet, "Navigation must dismiss a goal editor bound to the previous conversation")
        if window.attachedSheet === first { try click("Start goal", in: first); try await settle() }
        XCTAssertTrue(mutations.isEmpty, "The previous editor must never submit its objective to the new conversation")
        mutations.removeAll()
        let second = try await edit("Updated second goal")
        try click("Start goal", in: second); try await awaitGoal("active")
        XCTAssertEqual(mutations, [["b", "Updated second goal", "active"]])
        try click("Pause", in: window); try await awaitGoal("paused")
        XCTAssertEqual(mutations.last, ["b", "Updated second goal", "paused"])
        try click("Resume", in: window); try await awaitGoal("active")
        XCTAssertEqual(mutations.last, ["b", "Updated second goal", "active"])
        let complete = try await edit("Finished second goal")
        try click("Complete goal", in: complete); try await awaitGoal("complete")
        XCTAssertEqual(mutations.last, ["b", "Finished second goal", "complete"])
        XCTAssertEqual(conversation.draft, "Second draft")
        await conversation.open("c"); try await settle()
        let fresh = try await edit("Third goal", button: "Set a goal")
        try click("Start goal", in: fresh); try await awaitGoal("active")
        XCTAssertEqual(mutations.last, ["c", "Third goal", "active"])
        XCTAssertEqual(mutations.count, 5)
        await conversation.open("a"); XCTAssertEqual(conversation.draft, "First draft")
        XCTAssertEqual(conversation.thread?.goal?.objective, "First goal")
    }
}
