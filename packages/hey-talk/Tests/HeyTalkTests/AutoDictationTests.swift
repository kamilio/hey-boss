import AppKit
import TalkCore
import XCTest
@testable import HeyTalk

final class AutoDictationTests: XCTestCase {
    @MainActor
    func testLiveAutoFocusSurvivesUnavailableSystemFocus() throws {
        guard ProcessInfo.processInfo.environment["HEY_TALK_AUTO_FOCUS_TEST"] == "1" else {
            throw XCTSkip("Requires a focused T3 composer and a failing system AX focus query")
        }
        guard FocusedInput.keyboardApp == nil,
              let app = NSWorkspace.shared.frontmostApplication, app.bundleIdentifier == "com.kamilio.kamilcode" else {
            throw XCTSkip("System focus must be unavailable while T3 is frontmost")
        }
        let monitor = InputFocusMonitor()
        monitor.start(bundleIDs: ["com.kamilio.kamilcode"])
        defer { monitor.stop() }
        let input = try XCTUnwrap(FocusedInput.read(app: app))
        XCTAssertEqual(FocusedInput.current(bundleIDs: ["com.kamilio.kamilcode"]), input)
        XCTAssertNil(FocusedInput.current(bundleIDs: []))
        XCTAssertEqual(monitor.current, input)
        XCTAssertFalse(input.isFocused(), "Delivery must still require confirmed keyboard ownership")
    }

    func testSettingsDefaultToManualWithT3AllowedAndPersistChanges() throws {
        let suite = "hey-talk-test-\(UUID())"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let settings = AutoDictationSettings(defaults: defaults)
        XCTAssertFalse(settings.enabled)
        XCTAssertEqual(settings.bundleIDs, ["com.kamilio.kamilcode"])
        try settings.command(["on"])
        try settings.command(["add", "com.example.Editor"])
        try settings.command(["add", "com.example.Editor"])
        let reloaded = AutoDictationSettings(defaults: UserDefaults(suiteName: suite)!)
        XCTAssertTrue(reloaded.enabled)
        XCTAssertEqual(reloaded.bundleIDs, ["com.example.Editor", "com.kamilio.kamilcode"])
        for args in [["add"], ["on", "extra"], ["add", "bad id"], ["reset"]] {
            XCTAssertThrowsError(try settings.command(args))
        }
        try settings.command(["remove", "com.kamilio.kamilcode"])
        try settings.command(["off"])
        XCTAssertFalse(reloaded.enabled)
        XCTAssertEqual(reloaded.bundleIDs, ["com.example.Editor"])
    }

    func testFocusStartsOnceUntilRefocusedOrExplicitlyRearmed() {
        var trigger = FocusTrigger<String>()
        XCTAssertTrue(trigger.update("composer", available: true))
        XCTAssertFalse(trigger.update("composer", available: false))
        XCTAssertFalse(trigger.update("composer", available: true))
        XCTAssertFalse(trigger.update(nil, available: true))
        XCTAssertTrue(trigger.update("composer", available: true))
        XCTAssertTrue(trigger.update("other-field", available: true))
    }

    func testRecordingSurvivesSwitchingFieldsAndUsesTheFieldWhereItFinishes() {
        var recording = AutoRecording(target: "first composer", followsFocus: true)
        recording.focusChanged(nil, at: 10)
        XCTAssertFalse(recording.shouldCancel(at: 11.9))
        recording.focusChanged("second composer", at: 11.9)
        XCTAssertFalse(recording.shouldCancel(at: 20))
        XCTAssertEqual(recording.target, "second composer")
        recording.finish(in: "third composer")
        XCTAssertEqual(recording.target, "third composer")
        XCTAssertTrue(recording.deliveryValid)
        recording.focusChanged("fourth composer", at: 21)
        XCTAssertEqual(recording.target, "third composer")
        XCTAssertFalse(recording.deliveryValid)
        recording.focusChanged("third composer", at: 22)
        XCTAssertFalse(recording.deliveryValid, "Returning must not undo a focus change during decoding")
    }

    func testPinnedRecordingWaitsForItsStartingThread() {
        var recording = AutoRecording(target: "first thread", followsFocus: false)
        recording.focusChanged("second thread", at: 1)
        recording.finish(in: "second thread")
        XCTAssertEqual(recording.target, "first thread")
        XCTAssertTrue(recording.deliveryValid)
        recording.focusChanged("first thread", at: 2)
        XCTAssertTrue(recording.deliveryValid)
    }

    func testRemountedComposerMatchesOnlyItsOwnWindowThreadAndField() {
        let app = NSRunningApplication.current, pid = app.processIdentifier
        let first = AXUIElementCreateApplication(pid), other = AXUIElementCreateSystemWide()
        func field(_ element: AXUIElement, _ route: String?, _ label: String?, window: AXUIElement? = nil) -> FocusedInput {
            FocusedInput(app: app, element: element, window: window ?? first, document: route, composerLabel: label)
        }
        let thread = "t3code://app/#/0a75001f-0193-4acc-b0e8-abc0dd3b8a77/80d9fef0-18a1-4f4b-b1d4-9b9defac6d1d"
        let start = field(first, thread, "Message A")
        let dm = "slack://channel?team=T123&id=D456"
        XCTAssertNotEqual(field(first, dm, "Message A"), field(other, dm, "Message B"))
        XCTAssertNotEqual(field(first, dm, "Message A"), field(other, dm, nil))
        XCTAssertEqual(field(first, dm, "Message A"), field(other, dm, "Message A"))
        XCTAssertNotEqual(field(first, dm, "Message A"), field(other, dm + "&thread_ts=1234567890.123456", "Message A"))
        XCTAssertEqual(start, field(other, thread, "Message A"))
        XCTAssertNotEqual(start, field(other, thread, nil))
        XCTAssertEqual(start, field(first, thread, "Message B"))
        XCTAssertEqual(start, field(other, thread, "Message"))
        XCTAssertNotEqual(start, field(other, thread, "Prompt font preview"))
        XCTAssertNotEqual(start, field(other, "t3code://app/#/0a75001f-0193-4acc-b0e8-abc0dd3b8a77/80d9fef0-18a1-4f4b-b1d4-9b9defac6d1e", "Message A"))
        XCTAssertNotEqual(start, field(other, thread, "Message A", window: other))
        XCTAssertNotEqual(field(first, nil, "Message A"), field(other, nil, "Message A"))
        let dms = "https://app.slack.com/client/T123/dms"
        XCTAssertEqual(field(first, dms, "Message A"), field(first, dms, "Message A"))
        XCTAssertNotEqual(field(first, dms, "Message A"), field(other, dms, "Message A"))
        XCTAssertNotEqual(field(first, dms, "Message A"), field(first, dms, "Message B"))
    }

    func testDraftPromotionKeepsTheDestinationThroughTitleChangesAndRemounts() {
        let app = NSRunningApplication.current
        let editor = AXUIElementCreateApplication(app.processIdentifier), remounted = AXUIElementCreateSystemWide()
        let draftRoute = "t3code://app/#/draft/80d9fef0-18a1-4f4b-b1d4-9b9defac6d1d"
        let threadRoute = "t3code://app/#/0a75001f-0193-4acc-b0e8-abc0dd3b8a77/80d9fef0-18a1-4f4b-b1d4-9b9defac6d1e"
        func field(_ element: AXUIElement, _ route: String, _ label: String = "Message", window: AXUIElement? = nil) -> FocusedInput {
            FocusedInput(app: app, element: element, window: window ?? editor, document: route, composerLabel: label)
        }
        let draft = field(editor, draftRoute)
        let saved = field(editor, threadRoute, "Message New title")
        XCTAssertTrue(draft.isDraftPromotion(to: saved))
        XCTAssertEqual(draft, saved)
        XCTAssertEqual(saved, draft)
        var recording = AutoRecording(target: draft, followsFocus: false)
        recording.focusChanged(saved, at: 1)
        XCTAssertEqual(recording.target.document, threadRoute)
        let rebuilt = field(remounted, threadRoute, "Message Renamed again")
        XCTAssertEqual(recording.target, rebuilt)
        XCTAssertFalse(draft.isDraftPromotion(to: rebuilt), "A different editor cannot prove which thread consumed the draft")
        XCTAssertEqual(draft.mismatch(rebuilt), "document_changed")
        XCTAssertFalse(draft.isDraftPromotion(to: field(editor, threadRoute, "Search")))
        XCTAssertFalse(draft.isDraftPromotion(to: field(editor, threadRoute, window: remounted)))
        XCTAssertFalse(draft.isDraftPromotion(to: field(editor, draftRoute + "x")))
        XCTAssertFalse(field(editor, "t3code://app/#/draft/invalid").isDraftPromotion(to: saved))
        XCTAssertEqual(saved.mismatch(field(editor, threadRoute.replacingOccurrences(of: "6d1e", with: "6d1f"), "Message New title")), "document_changed")
    }

    func testSlackDestinationSeparatesChannelDraftsAndIndividualThreadReplies() {
        let channel = "https://app.slack.com/client/T123/C456"
        let inbox = "https://app.slack.com/client/T123/activity-inbox"
        XCTAssertEqual(FocusedInput.slackDestination(channel, threadInput: nil), "slack://channel?team=T123&id=C456")
        XCTAssertEqual(FocusedInput.slackDestination("https://app.slack.com/client/E123/D456", threadInput: nil), "slack://channel?team=E123&id=D456")
        let dms = "https://app.slack.com/client/T123/dms"
        XCTAssertEqual(FocusedInput.slackDestination(dms, threadInput: nil), dms)
        XCTAssertEqual(FocusedInput.slackDestination(dms, threadInput: nil, selectedDM: "D456"),
                       FocusedInput.slackDestination("https://app.slack.com/client/T123/D456", threadInput: nil))
        XCTAssertNotEqual(FocusedInput.slackDestination(dms, threadInput: nil, selectedDM: "D456"),
                          FocusedInput.slackDestination(dms, threadInput: nil, selectedDM: "D789"))
        XCTAssertEqual(FocusedInput.slackDestination(dms, threadInput: nil, selectedDM: "unknown"), dms)
        let reply = "C456-1234567890.123456-thread-list-Thread_input"
        XCTAssertEqual(FocusedInput.slackDestination(inbox, threadInput: reply), "slack://channel?team=T123&id=C456&thread_ts=1234567890.123456")
        XCTAssertNotEqual(FocusedInput.slackDestination(channel, threadInput: nil), FocusedInput.slackDestination(channel, threadInput: reply))
        XCTAssertNil(FocusedInput.slackDestination(inbox, threadInput: nil))
        XCTAssertNil(FocusedInput.slackDestination(channel, threadInput: "unknown"))
        XCTAssertNil(FocusedInput.slackDestination("https://example.org/client/T123/C456", threadInput: nil))
    }

    func testOnlyExactT3ThreadRoutesCanReopenAComposer() {
        let ids = "0a75001f-0193-4acc-b0e8-abc0dd3b8a77/80d9fef0-18a1-4f4b-b1d4-9b9defac6d1d"
        XCTAssertEqual(FocusedInput.threadLink("t3code://app/#/" + ids)?.absoluteString, "t3code://threads/" + ids)
        for route in ["https://example.org/#/" + ids, "t3code://app/#/new", "t3code://app/#/" + ids + "?prompt=hello", "t3code://app/#/one/two"] {
            XCTAssertNil(FocusedInput.threadLink(route))
        }
    }

    func testReturnCanReopenAnExactDraftWithoutEnablingSavedThreadActions() {
        let id = "80d9fef0-18a1-4f4b-b1d4-9b9defac6d1d"
        let draft = "t3code://app/#/draft/" + id
        XCTAssertEqual(FocusedInput.composerLink(draft)?.absoluteString, "t3code://threads/draft/" + id)
        XCTAssertNil(FocusedInput.threadLink(draft))
        for route in [draft + "?prompt=x", draft + "/extra", "t3code://app/#/draft/new"] {
            XCTAssertNil(FocusedInput.composerLink(route))
        }
    }

    @MainActor
    func testLiveReturnToDraftAfterSwitchingThreads() async throws {
        guard ProcessInfo.processInfo.environment["HEY_TALK_RETURN_DRAFT_TEST"] == "1" else { throw XCTSkip("Requires a focused saved T3 thread") }
        let initial = try XCTUnwrap(FocusedInput.current(bundleIDs: ["com.kamilio.kamilcode"]))
        let back = try XCTUnwrap(initial.document.flatMap(FocusedInput.composerLink))
        defer { NSWorkspace.shared.open(back) }
        if !initial.canUseThreadActions {
            XCTAssertTrue(Paste.post(18, flags: .maskCommand, to: initial.app.processIdentifier))
            for _ in 0..<30 {
                if FocusedInput.read(app: initial.app)?.canUseThreadActions == true { break }
                try await Task.sleep(for: .milliseconds(50))
            }
        }
        let start = try XCTUnwrap(FocusedInput.current(bundleIDs: ["com.kamilio.kamilcode"]))
        let startLink = try XCTUnwrap(start.document.flatMap(FocusedInput.threadLink))
        let opened = await start.openNewThread(project: nil, isCurrent: { true })
        let draft = try XCTUnwrap(opened)
        guard SpeechAX.string(draft.element, "AXValue").trimmingCharacters(in: .newlines).isEmpty else {
            throw XCTSkip("Requires an empty scratch draft")
        }
        NSWorkspace.shared.open(startLink)
        for _ in 0..<30 {
            if start.isFocused() { break }
            try await Task.sleep(for: .milliseconds(50))
        }
        guard start.isFocused() else { return XCTFail("Did not leave the scratch draft") }
        let returned = try XCTUnwrap(FocusedInput.read(app: start.app))
        XCTAssertFalse(draft.isDraftPromotion(to: returned), "Opening an unrelated saved thread must not promote the draft")
        XCTAssertEqual(draft.resolvingDraftPromotion().document, draft.document)
        let marker = "Hey Talk return fixture " + UUID().uuidString
        let board = NSPasteboard.general
        let saved = (board.pasteboardItems ?? []).map { item in
            let copy = NSPasteboardItem()
            for type in item.types { if let data = item.data(forType: type) { copy.setData(data, forType: type) } }
            return copy
        }
        defer {
            if board.string(forType: .string) == marker {
                board.clearContents()
                if !saved.isEmpty { board.writeObjects(saved) }
            }
        }
        let done = expectation(description: "returned and posted paste")
        var retry: Timer?
        defer { retry?.invalidate() }
        Paste.deliver(.paste(marker), target: draft.app, originalField: draft, shouldPressEnter: { false },
                      returnToField: draft, needsField: true, onWait: { retry = $0 }, isCurrent: { true }) { delivery, reason in
            XCTAssertEqual(delivery, "pasted"); XCTAssertNil(reason); done.fulfill()
        }
        await fulfillment(of: [done], timeout: 4)
        for _ in 0..<20 {
            if let actual = FocusedInput.read(app: draft.app), draft.isFocused(), actual == draft,
               SpeechAX.string(actual.element, "AXValue").trimmingCharacters(in: .newlines) == marker {
                XCTAssertTrue(Paste.post(6, flags: .maskCommand, to: draft.app.processIdentifier))
                try await Task.sleep(for: .milliseconds(100))
                return
            }
            try await Task.sleep(for: .milliseconds(50))
        }
        XCTFail("The scratch draft did not receive the paste")
    }

    func testFocusGraceExpiresOnceAndResetsAfterReturningToAnInput() {
        var recording = AutoRecording(target: "composer", followsFocus: false)
        recording.focusChanged(nil, at: 10)
        recording.focusChanged(nil, at: 11)
        XCTAssertTrue(recording.shouldCancel(at: 12))
        recording.focusChanged("composer", at: 12)
        XCTAssertFalse(recording.shouldCancel(at: 13))
        recording.focusChanged(nil, at: 14)
        XCTAssertFalse(recording.shouldCancel(at: 15.9))
        XCTAssertTrue(recording.shouldCancel(at: 16))
    }

    func testSuccessfulSubmitCanRearmTheSameFieldWithoutAFocusChange() {
        var trigger = FocusTrigger<String>()
        XCTAssertTrue(trigger.update("composer", available: true))
        XCTAssertFalse(trigger.update("composer", available: true))
        trigger.reset()
        XCTAssertTrue(trigger.update("composer", available: true))
    }

    func testFocusDuringManualRecordingOrProcessingDoesNotQueueAnotherRecording() {
        var trigger = FocusTrigger<String>()
        XCTAssertFalse(trigger.update("composer", available: false))
        XCTAssertFalse(trigger.update("composer", available: true))
        trigger.reset()
        XCTAssertTrue(trigger.update("composer", available: true))
    }

    func testOnlyEditableNonSecureInputsQualifyAndT3SearchDoesNot() {
        func qualifies(_ role: String = "AXTextArea", subrole: String? = nil, enabled: Bool = true,
                       editable: Bool = true, label: String = "Message", app: String = "com.kamilio.kamilcode", forAuto: Bool = true) -> Bool {
            FocusedInput.isEligible(bundleID: app, role: role, subrole: subrole, enabled: enabled, editable: editable, label: label, forAuto: forAuto)
        }
        XCTAssertTrue(qualifies())
        XCTAssertTrue(qualifies(label: "Message New thread"))
        XCTAssertTrue(qualifies("AXTextField", label: "Search threads", forAuto: false))
        XCTAssertFalse(qualifies(label: "Search threads"))
        XCTAssertFalse(qualifies("AXButton"))
        XCTAssertFalse(qualifies(enabled: false))
        XCTAssertFalse(qualifies(editable: false))
        XCTAssertFalse(qualifies("AXTextField", subrole: "AXSecureTextField", app: "com.example.Editor"))
        XCTAssertTrue(qualifies("AXTextField", label: "Title", app: "com.example.Editor"))
    }

    func testEnterIsConsumedOnceIncludingRepeatsAndRelease() {
        for key in [36, 76] {
            var state = AutoSubmitKeyState()
            XCTAssertEqual(state.handle(key: key, down: true, modified: false, repeated: false, capture: true), .submit)
            XCTAssertEqual(state.handle(key: key, down: true, modified: false, repeated: true, capture: true), .consume)
            // Still swallow the matching release if dictation ended or focus moved.
            XCTAssertEqual(state.handle(key: key, down: false, modified: false, repeated: false, capture: false), .consume)
            XCTAssertEqual(state.handle(key: key, down: true, modified: false, repeated: false, capture: false), .pass)
        }
    }

    func testModifiedEnterOtherKeysAndPreexistingKeyRepeatPassThrough() {
        var state = AutoSubmitKeyState()
        XCTAssertEqual(state.handle(key: 36, down: true, modified: true, repeated: false, capture: true), .pass)
        XCTAssertEqual(state.handle(key: 36, down: true, modified: false, repeated: true, capture: true), .pass)
        XCTAssertEqual(state.handle(key: 9, down: true, modified: false, repeated: false, capture: true), .pass)
        XCTAssertEqual(state.handle(key: 36, down: false, modified: false, repeated: false, capture: true), .pass)
    }

    func testEnterAfterNoSpeechPassesOnceWithRepeatsAndRelease() {
        for key in [36, 76] {
            var state = AutoSubmitKeyState()
            XCTAssertEqual(state.handle(key: key, down: true, modified: false, repeated: false, capture: true), .submit)
            state.passNextEnter = true
            // The original captured press must still swallow its repeat and release.
            XCTAssertEqual(state.handle(key: key, down: true, modified: false, repeated: true, capture: true), .consume)
            XCTAssertEqual(state.handle(key: key, down: false, modified: false, repeated: false, capture: true), .consume)
            XCTAssertTrue(state.passNextEnter)

            XCTAssertEqual(state.handle(key: key, down: true, modified: false, repeated: false, capture: true), .pass)
            XCTAssertFalse(state.passNextEnter)
            XCTAssertEqual(state.handle(key: key, down: true, modified: false, repeated: true, capture: true), .pass)
            XCTAssertEqual(state.handle(key: key, down: false, modified: false, repeated: false, capture: true), .pass)
            XCTAssertEqual(state.handle(key: key, down: true, modified: false, repeated: false, capture: true), .submit)
        }
    }

    func testOtherKeysAndInputsDoNotUseTheNoSpeechPassThrough() {
        var state = AutoSubmitKeyState()
        state.passNextEnter = true
        XCTAssertEqual(state.handle(key: 36, down: true, modified: true, repeated: false, capture: true), .pass)
        XCTAssertEqual(state.handle(key: 14, down: true, modified: false, repeated: false, capture: true), .pass)
        XCTAssertEqual(state.handle(key: 36, down: true, modified: false, repeated: false, capture: false), .pass)
        XCTAssertTrue(state.passNextEnter)
        XCTAssertEqual(state.handle(key: 36, down: true, modified: false, repeated: false, capture: true), .pass)
        XCTAssertFalse(state.passNextEnter)
    }

    func testEventHandlerPassesEnterAfterNoSpeechWithoutSubmittingAgain() throws {
        let key = AutoSubmitKey()
        var submissions = 0
        key.shouldCapture = { true }
        key.onSubmit = { submissions += 1 }
        let enter = try XCTUnwrap(CGEvent(keyboardEventSource: nil, virtualKey: 36, keyDown: true))
        enter.flags = []
        XCTAssertNil(key.handle(.keyDown, enter))
        XCTAssertNil(key.handle(.keyUp, enter))
        XCTAssertEqual(submissions, 1)
        key.passNextEnter = true

        let generated = try XCTUnwrap(CGEvent(keyboardEventSource: nil, virtualKey: 36, keyDown: true))
        generated.setIntegerValueField(.eventSourceUserData, value: Paste.eventTag)
        XCTAssertNotNil(key.handle(.keyDown, generated))
        XCTAssertTrue(key.passNextEnter, "Generated Return must not use the physical-key pass-through")
        XCTAssertNotNil(key.handle(.keyDown, enter))
        XCTAssertNotNil(key.handle(.keyUp, enter))
        XCTAssertFalse(key.passNextEnter)
        XCTAssertEqual(submissions, 1, "Passing Enter through must leave the new recording alone")
        XCTAssertNil(key.handle(.keyDown, enter))
        XCTAssertEqual(submissions, 2)
        XCTAssertNil(key.handle(.keyUp, enter))

        key.passNextEnter = true
        key.stop()
        XCTAssertFalse(key.passNextEnter, "Turning Auto off must clear the pending pass-through")
    }

    func testFocusCheckCanClearPassThroughBeforeHandlingTheKey() throws {
        let key = AutoSubmitKey()
        key.passNextEnter = true
        key.shouldCapture = { key.passNextEnter = false; return true }
        defer { key.shouldCapture = { false } }
        let enter = try XCTUnwrap(CGEvent(keyboardEventSource: nil, virtualKey: 36, keyDown: true))
        enter.flags = []
        XCTAssertNil(key.handle(.keyDown, enter))
        XCTAssertFalse(key.passNextEnter)
        XCTAssertNil(key.handle(.keyUp, enter))
    }

    @MainActor func testSilentRetryEnterReachesTextInputWhileRecordingContinues() throws {
        _ = NSApplication.shared
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 200, height: 100),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        let editor = NSTextView(frame: window.contentView!.bounds)
        window.contentView = editor
        window.makeFirstResponder(editor)
        defer { window.orderOut(nil) }
        var session = RecordingSession()
        let key = AutoSubmitKey()
        key.shouldCapture = { session.phase == .recording || key.passNextEnter }
        defer { key.shouldCapture = { false } }
        key.onSubmit = { try? session.processing(session.generation) }
        func pressEnter() throws {
            let down = try XCTUnwrap(CGEvent(keyboardEventSource: nil, virtualKey: 36, keyDown: true))
            down.flags = []
            down.keyboardSetUnicodeString(stringLength: 1, unicodeString: [13])
            if let forwarded = key.handle(.keyDown, down) {
                editor.keyDown(with: try XCTUnwrap(NSEvent(cgEvent: forwarded.takeUnretainedValue())))
            }
            let up = try XCTUnwrap(CGEvent(keyboardEventSource: nil, virtualKey: 36, keyDown: false))
            _ = key.handle(.keyUp, up)
        }
        let attempt = try session.begin()
        try pressEnter()
        XCTAssertEqual(session.phase, .processing)
        XCTAssertEqual(editor.string, "")

        XCTAssertTrue(session.finish(attempt, text: ""))
        key.passNextEnter = true
        _ = try session.begin()
        try pressEnter()
        XCTAssertEqual(editor.string, "\n")
        XCTAssertEqual(session.phase, .recording)
        try pressEnter()
        XCTAssertEqual(editor.string, "\n")
        XCTAssertEqual(session.phase, .processing)

        // The second Enter can also arrive during the microphone restart delay.
        XCTAssertTrue(session.finish(session.generation, text: ""))
        key.passNextEnter = true
        try pressEnter()
        XCTAssertEqual(editor.string, "\n\n")
        XCTAssertEqual(session.phase, .idle)
        _ = try session.begin()
        try pressEnter()
        XCTAssertEqual(editor.string, "\n\n")
        XCTAssertEqual(session.phase, .processing)
    }

    func testEventHandlerLetsOurSubmitThroughAndConsumesOnlyPhysicalPlainEnter() throws {
        let key = AutoSubmitKey()
        var submissions = 0, focusChecks = 0
        key.shouldCapture = { focusChecks += 1; return true }
        key.onSubmit = { submissions += 1 }
        let generated = try XCTUnwrap(CGEvent(keyboardEventSource: nil, virtualKey: 36, keyDown: true))
        generated.setIntegerValueField(.eventSourceUserData, value: Paste.eventTag)
        XCTAssertNotNil(key.handle(.keyDown, generated))
        XCTAssertEqual(focusChecks, 0)
        let enter = try XCTUnwrap(CGEvent(keyboardEventSource: nil, virtualKey: 36, keyDown: true))
        XCTAssertEqual(enter.getIntegerValueField(.eventSourceUserData), 0)
        enter.flags = .maskShift
        XCTAssertNotNil(key.handle(.keyDown, enter))
        XCTAssertEqual(focusChecks, 0)
        enter.flags = []
        XCTAssertNil(key.handle(.keyDown, enter))
        XCTAssertEqual(submissions, 1)
        enter.setIntegerValueField(.keyboardEventAutorepeat, value: 1)
        XCTAssertNil(key.handle(.keyDown, enter))
        XCTAssertNil(key.handle(.keyUp, enter))
        XCTAssertEqual(focusChecks, 1)
        XCTAssertEqual(submissions, 1)
        key.shouldCapture = { false }
        enter.setIntegerValueField(.keyboardEventAutorepeat, value: 0)
        XCTAssertNotNil(key.handle(.keyDown, enter))
    }
}
