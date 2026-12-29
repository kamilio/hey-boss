import XCTest
import SwiftUI
import Security
@testable import HeyConversation

private final class RotationHostingController<Content: View>: UIHostingController<Content> {
    var completedSize: CGSize?
    override func viewWillTransition(to size: CGSize, with coordinator: UIViewControllerTransitionCoordinator) {
        completedSize = nil
        super.viewWillTransition(to: size, with: coordinator)
        coordinator.animate(alongsideTransition: nil) { [weak self] _ in self?.completedSize = size }
    }
}

final class ComposerLayoutTests: XCTestCase {
    @MainActor func testLongDraftKeepsEndCaretVisibleThroughKeyboardRotation() throws {
        // Let Swift cleanup run even when a geometry assertion fails.
        continueAfterFailure = true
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
        store.transport = Transport(Connection(origin: URL(string: "https://localhost:4788")!, privateKey: ""))
        defer { store.transport?.close() }
        let draft = (1...8).map { "Draft line \($0)." }.joined(separator: "\n")
        let chat = UUID().uuidString
        store.saved = SavedConversation()
        store.saved.chat = chat
        store.saved.drafts[chat] = draft
        store.messages = []
        store.connected = true
        store.notice = ""

        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
            .first { $0.activationState == .foregroundActive })
        let window = try XCTUnwrap(scene.windows.first { $0.isKeyWindow })
        let previousRoot = window.rootViewController
        let host = RotationHostingController(rootView: ConversationView(store: store)
            .environment(\.dynamicTypeSize, .accessibility5)
            .environment(\.horizontalSizeClass, .compact))
        host.traitOverrides.preferredContentSizeCategory = .accessibilityExtraExtraExtraLarge
        host.traitOverrides.horizontalSizeClass = .compact
        window.rootViewController = host
        let keyboardGuide = host.view.keyboardLayoutGuide
        window.makeKeyAndVisible()
        defer {
            window.endEditing(true)
            let dismissalDeadline = Date().addingTimeInterval(5)
            while keyboardGuide.layoutFrame.height > host.view.safeAreaInsets.bottom + 1 && Date() < dismissalDeadline {
                host.view.layoutIfNeeded()
                RunLoop.main.run(until: Date().addingTimeInterval(0.05))
            }
            XCTAssertLessThanOrEqual(keyboardGuide.layoutFrame.height, host.view.safeAreaInsets.bottom + 1)
            let rotates = scene.interfaceOrientation != .portrait
            host.completedSize = nil
            var restoreFailure: Error?
            scene.requestGeometryUpdate(.iOS(interfaceOrientations: .portrait)) { restoreFailure = $0 }
            let deadline = Date().addingTimeInterval(5)
            var previous = [CGRect](), stable = 0
            while Date() < deadline {
                host.view.layoutIfNeeded()
                let geometry = [scene.coordinateSpace.bounds, window.bounds, host.view.bounds, keyboardGuide.layoutFrame]
                let restored = scene.interfaceOrientation == .portrait && window.bounds.width < window.bounds.height &&
                    keyboardGuide.layoutFrame.height <= host.view.safeAreaInsets.bottom + 1 && host.transitionCoordinator == nil &&
                    (!rotates || host.completedSize == window.bounds.size)
                stable = restored && geometry == previous ? stable + 1 : 0
                if stable >= 3 || restoreFailure != nil { break }
                previous = geometry
                RunLoop.main.run(until: Date().addingTimeInterval(0.05))
            }
            window.rootViewController = previousRoot
            window.makeKeyAndVisible()
            XCTAssertNil(restoreFailure)
            XCTAssertGreaterThanOrEqual(stable, 3, "Restore portrait and finish keyboard/rotation transitions before the next test: \(previous)")
        }
        func layout() {
            host.view.setNeedsLayout()
            host.view.layoutIfNeeded()
        }
        func settleKeyboard(_ view: UITextView) {
            let deadline = Date().addingTimeInterval(5)
            var previous = [CGRect](), stable = 0
            while Date() < deadline {
                layout()
                let geometry = [scene.coordinateSpace.bounds, window.bounds, host.view.bounds,
                    window.safeAreaLayoutGuide.layoutFrame, host.view.safeAreaLayoutGuide.layoutFrame,
                    keyboardGuide.layoutFrame, view.frame, view.bounds, view.convert(view.bounds, to: host.view),
                    CGRect(origin: .zero, size: view.contentSize)]
                let keyboard = keyboardGuide.layoutFrame
                let keyboardVisible = keyboard.height > 0 && keyboard.minY >= host.view.bounds.minY &&
                    keyboard.maxY <= host.view.bounds.maxY + 1 && keyboard.minY < host.view.bounds.maxY - 44 &&
                    host.transitionCoordinator == nil
                stable = keyboardVisible && geometry == previous ? stable + 1 : 0
                if stable >= 3 { break }
                previous = geometry
                RunLoop.main.run(until: Date().addingTimeInterval(0.05))
            }
            XCTAssertGreaterThanOrEqual(stable, 3, "Keyboard and editor geometry must stop changing before inspection: \(previous)")
        }
        var editor: UITextView?
        func orient(_ orientation: UIInterfaceOrientation, _ mask: UIInterfaceOrientationMask) throws {
            var failure: Error?
            let rotates = scene.interfaceOrientation != orientation
            host.completedSize = nil
            let keyboardChanged = editor == nil ? nil : expectation(forNotification: UIResponder.keyboardDidChangeFrameNotification, object: nil)
            host.setNeedsUpdateOfSupportedInterfaceOrientations()
            scene.requestGeometryUpdate(.iOS(interfaceOrientations: mask)) { failure = $0 }
            let deadline = Date().addingTimeInterval(5)
            while (scene.interfaceOrientation != orientation || (rotates && host.completedSize != window.bounds.size)) &&
                failure == nil && Date() < deadline {
                RunLoop.main.run(until: Date().addingTimeInterval(0.05))
            }
            if let failure { throw failure }
            XCTAssertEqual(scene.interfaceOrientation, orientation, "The test needs an actual window-scene rotation.")
            if rotates { XCTAssertEqual(host.completedSize, window.bounds.size, "Finish the hosting controller's rotation before inspecting the editor.") }
            if let keyboardChanged { XCTAssertEqual(XCTWaiter.wait(for: [keyboardChanged], timeout: 5), .completed) }
            if let editor { settleKeyboard(editor) } else { layout() }
        }
        func descendants(_ view: UIView) -> [UIView] { [view] + view.subviews.flatMap(descendants) }
        try orient(.portrait, .portrait)
        let view = try XCTUnwrap(descendants(host.view).compactMap { $0 as? UITextView }.first { $0.text == draft })
        editor = view
        let keyboardShown = expectation(forNotification: UIResponder.keyboardDidShowNotification, object: nil)
        XCTAssertTrue(view.becomeFirstResponder())
        XCTAssertEqual(XCTWaiter.wait(for: [keyboardShown], timeout: 5), .completed)
        settleKeyboard(view)
        var selection = NSRange(location: draft.utf16.count, length: 0)
        var selectedLine = "Draft line 8."
        view.selectedRange = selection
        view.scrollRectToVisible(view.caretRect(for: view.endOfDocument), animated: false) // Establish the typed-at-end baseline only.
        settleKeyboard(view)
        func inspect(_ stage: String) throws {
            XCTAssertTrue(view.isFirstResponder, stage)
            XCTAssertEqual(view.text, draft, stage)
            XCTAssertEqual(store.draft, draft, stage)
            XCTAssertEqual(view.selectedRange, selection, stage)
            XCTAssertTrue(try XCTUnwrap(descendants(host.view).compactMap { $0 as? UITextView }.first { $0.text == draft }, stage) === view, stage)
            let caret = view.caretRect(for: try XCTUnwrap(view.selectedTextRange, stage).end)
            let lastLine = (draft as NSString).range(of: selectedLine)
            var glyphs = CGRect.null
            for offset in lastLine.location..<NSMaxRange(lastLine) {
                let start = try XCTUnwrap(view.position(from: view.beginningOfDocument, offset: offset), stage)
                let end = try XCTUnwrap(view.position(from: start, offset: 1), stage)
                glyphs = glyphs.union(view.firstRect(for: try XCTUnwrap(view.textRange(from: start, to: end), stage)))
            }
            var visible = view.bounds
            var parent = view.superview
            while let ancestor = parent {
                if ancestor.clipsToBounds { visible = visible.intersection(ancestor.convert(ancestor.bounds, to: view)) }
                parent = ancestor.superview
            }
            let keyboard = keyboardGuide.layoutFrame
            let aboveKeyboard = CGRect(x: host.view.bounds.minX, y: host.view.bounds.minY, width: host.view.bounds.width,
                height: max(0, min(host.view.bounds.maxY, keyboard.minY) - host.view.bounds.minY))
            visible = visible.intersection(host.view.convert(aboveKeyboard, to: view))
            let diagnostics = """
            \(stage): caret=\(caret), glyphs=\(glyphs), visible=\(visible), selection=\(view.selectedRange), selectedLine=\(selectedLine)
            editor: frame=\(view.frame), bounds=\(view.bounds), contentSize=\(view.contentSize), lineHeight=\(view.font?.lineHeight ?? 0)
            keyboard=\(keyboard), hostBounds=\(host.view.bounds), windowBounds=\(window.bounds), orientation=\(scene.interfaceOrientation.rawValue)
            """
            XCTAssertLessThan(keyboard.minY, host.view.bounds.maxY - 44, "The software keyboard must be present. \(diagnostics)")
            XCTAssertFalse(visible.isNull, diagnostics)
            for (name, rect) in [("caret", caret), ("last line", glyphs)] {
                XCTAssertGreaterThan(rect.width, 0, "\(name): \(diagnostics)")
                XCTAssertGreaterThan(rect.height, 0, "\(name): \(diagnostics)")
                XCTAssertGreaterThanOrEqual(rect.minX, visible.minX - 1, "\(name): \(diagnostics)")
                XCTAssertLessThanOrEqual(rect.maxX, visible.maxX + 1, "\(name): \(diagnostics)")
                XCTAssertGreaterThanOrEqual(rect.minY, visible.minY - 1, "\(name): \(diagnostics)")
                XCTAssertLessThanOrEqual(rect.maxY, visible.maxY + 1, "\(stage): the complete \(name) must stay visible. \(diagnostics)")
            }
        }
        try inspect("portrait baseline")
        try orient(.landscapeLeft, .landscapeLeft)
        try inspect("landscape")
        try orient(.portrait, .portrait)
        try inspect("portrait return")
        selectedLine = "Draft line 4."
        selection = NSRange(location: (draft as NSString).range(of: selectedLine).location + 6, length: 4)
        view.selectedRange = selection
        view.scrollRectToVisible(view.caretRect(for: try XCTUnwrap(view.selectedTextRange).end), animated: false)
        settleKeyboard(view)
        try inspect("midpoint portrait baseline")
        try orient(.landscapeLeft, .landscapeLeft)
        try inspect("midpoint landscape")
        try orient(.portrait, .portrait)
        try inspect("midpoint portrait return")

        view.selectedRange = NSRange(location: draft.utf16.count, length: 0)
        view.setMarkedText(" composing", selectedRange: NSRange(location: 10, length: 0))
        view.delegate?.textViewDidChange?(view)
        XCTAssertNotNil(view.markedTextRange)
        let composing = view.text!
        let composingSelection = view.selectedRange
        XCTAssertEqual(store.draft, composing, "Native composition must be mirrored without reassigning the editor's text.")
        store.snapshot = Snapshot(chat: chat, voice: .init(phase: "idle", message: ""), revision: 1,
            muted: false, paused: false, canPause: false, canSend: true, canSelectModel: false, model: "", models: [], start: 0)
        settleKeyboard(view)
        XCTAssertEqual(view.text, composing)
        XCTAssertEqual(view.selectedRange, composingSelection)
        XCTAssertNotNil(view.markedTextRange, "An unrelated snapshot must not end native composition.")

        let identicalChat = UUID().uuidString
        store.saved.drafts[identicalChat] = composing
        store.saved.chat = identicalChat
        settleKeyboard(view)
        XCTAssertEqual(view.text, composing)
        XCTAssertEqual(store.draft, composing)
        XCTAssertNil(view.markedTextRange, "An identical draft in another chat must end the previous chat's composition.")
        XCTAssertTrue(view.isFirstResponder)
        view.insertText(" New.")
        view.delegate?.textViewDidChange?(view)
        settleKeyboard(view)
        let identicalUndo = try XCTUnwrap(view.undoManager)
        XCTAssertTrue(identicalUndo.canUndo)
        identicalUndo.undo()
        settleKeyboard(view)
        XCTAssertEqual(view.text, composing, "Undo must remove only the identical chat's own insertion.")
        XCTAssertEqual(store.draft, composing)
        if identicalUndo.canUndo {
            identicalUndo.undo()
            settleKeyboard(view)
        }
        XCTAssertEqual(view.text, composing, "Undo must not cross a chat boundary when both drafts have identical text.")
        XCTAssertEqual(store.draft, composing)
        XCTAssertEqual(store.saved.drafts[chat], composing)

        view.selectedRange = NSRange(location: view.text.utf16.count, length: 0)
        view.setMarkedText(" pending", selectedRange: NSRange(location: 8, length: 0))
        view.delegate?.textViewDidChange?(view)
        XCTAssertNotNil(view.markedTextRange)
        let pending = view.text!
        let replacementChat = UUID().uuidString
        let replacement = "Another conversation's draft."
        store.saved.drafts[replacementChat] = replacement
        store.saved.chat = replacementChat
        settleKeyboard(view)
        XCTAssertEqual(view.text, replacement)
        XCTAssertEqual(store.draft, replacement)
        XCTAssertNil(view.markedTextRange)
        XCTAssertTrue(view.isFirstResponder)
        XCTAssertEqual(store.saved.drafts[chat], composing, "Replacing the editor must not rewrite the previous chat's draft.")
        XCTAssertEqual(store.saved.drafts[identicalChat], pending)
        view.insertText(" More.")
        view.delegate?.textViewDidChange?(view)
        settleKeyboard(view)
        XCTAssertEqual(store.draft, replacement + " More.", "Old composition must not leak into the replacement draft.")
        XCTAssertEqual(store.saved.drafts[chat], composing)
        let undo = try XCTUnwrap(view.undoManager)
        XCTAssertTrue(undo.canUndo, "The native insertion must create an undo operation.")
        undo.undo()
        settleKeyboard(view)
        XCTAssertEqual(view.text, replacement, "Undo must remove only the new chat's insertion.")
        XCTAssertEqual(store.draft, replacement)
        if undo.canUndo {
            undo.undo()
            settleKeyboard(view)
        }
        XCTAssertEqual(view.text, replacement, "Further undo must not restore another chat's composition.")
        XCTAssertEqual(store.draft, replacement)
        XCTAssertEqual(store.saved.drafts[chat], composing)
        XCTAssertEqual(store.saved.drafts[identicalChat], pending)
    }

    @MainActor func testLiveTextSizeChangesPreserveComposerGlyphsAndCaret() throws {
        continueAfterFailure = false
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
        store.transport = Transport(Connection(origin: URL(string: "https://localhost:4788")!, privateKey: ""))
        defer { store.transport?.close() }
        var draft = "Keep this thought while I decide."
        let chat = UUID().uuidString
        store.saved = SavedConversation()
        store.saved.chat = chat
        store.saved.drafts[chat] = draft
        store.messages = []
        store.connected = true
        store.notice = ""

        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
            .first { $0.activationState == .foregroundActive })
        XCTAssertEqual(scene.interfaceOrientation, .portrait)
        let previousWindow = scene.windows.first { $0.isKeyWindow }
        // Let UIKit's live trait change reach SwiftUI instead of pinning its environment at launch.
        let host = UIHostingController(rootView: ConversationView(store: store)
            .environment(\.horizontalSizeClass, .compact))
        host.traitOverrides.preferredContentSizeCategory = .large
        host.traitOverrides.horizontalSizeClass = .compact
        let window = UIWindow(windowScene: scene)
        window.frame = scene.coordinateSpace.bounds
        window.rootViewController = host
        let keyboardGuide = host.view.keyboardLayoutGuide
        window.makeKeyAndVisible()
        defer {
            window.endEditing(true)
            host.traitOverrides.preferredContentSizeCategory = .large
            let deadline = Date().addingTimeInterval(5)
            var previous = CGRect.null, stable = 0
            while Date() < deadline {
                host.view.layoutIfNeeded()
                let frame = keyboardGuide.layoutFrame
                stable = frame.height <= host.view.safeAreaInsets.bottom + 1 && frame == previous ? stable + 1 : 0
                if stable >= 3 { break }
                previous = frame
                RunLoop.main.run(until: Date().addingTimeInterval(0.05))
            }
            window.isHidden = true
            previousWindow?.makeKeyAndVisible()
            XCTAssertGreaterThanOrEqual(stable, 3, "Finish hiding the keyboard before the next mounted test.")
        }
        func descendants(_ view: UIView) -> [UIView] { [view] + view.subviews.flatMap(descendants) }
        func editor() -> UITextView? {
            descendants(host.view).compactMap { $0 as? UITextView }.first { $0.accessibilityIdentifier == "message" }
        }
        let mountDeadline = Date().addingTimeInterval(5)
        while editor() == nil && Date() < mountDeadline {
            host.view.layoutIfNeeded()
            RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        }
        let view = try XCTUnwrap(editor())
        var selection = NSRange(location: draft.utf16.count, length: 0)
        view.selectedRange = selection
        func settle(_ stage: String, maximum: Bool, focused: Bool) {
            let deadline = Date().addingTimeInterval(5)
            var previous = [CGRect](), stable = 0
            while Date() < deadline {
                host.view.setNeedsLayout()
                host.view.layoutIfNeeded()
                let fontSize = view.font?.pointSize ?? 0
                let keyboard = keyboardGuide.layoutFrame
                let keyboardReady = focused ? keyboard.height > 0 && keyboard.minY < host.view.bounds.maxY - 44 :
                    keyboard.height <= host.view.safeAreaInsets.bottom + 1
                let fontReady = maximum ? fontSize > 40 : abs(fontSize - 16) < 0.5
                let geometry = [window.bounds, host.view.bounds, keyboard, view.frame, view.bounds,
                    CGRect(origin: .zero, size: view.contentSize), CGRect(x: 0, y: 0, width: fontSize, height: 0)]
                stable = keyboardReady && fontReady && view.isFirstResponder == focused && geometry == previous ? stable + 1 : 0
                if stable >= 3 { break }
                previous = geometry
                RunLoop.main.run(until: Date().addingTimeInterval(0.05))
            }
            XCTAssertGreaterThanOrEqual(stable, 3, "\(stage): wait for the live font, keyboard and editor layout: \(previous)")
        }
        func inspect(_ stage: String, focused: Bool, textToInspect: String) throws {
            XCTAssertTrue(try XCTUnwrap(editor()) === view, "\(stage): the mounted editor must survive the trait change.")
            XCTAssertEqual(view.isFirstResponder, focused, stage)
            XCTAssertEqual(view.text, draft, stage)
            XCTAssertEqual(store.draft, draft, stage)
            XCTAssertEqual(view.selectedRange, selection, stage)
            let range = (draft as NSString).range(of: textToInspect)
            XCTAssertNotEqual(range.location, NSNotFound)
            var glyphs = CGRect.null
            for offset in range.location..<NSMaxRange(range) {
                let start = try XCTUnwrap(view.position(from: view.beginningOfDocument, offset: offset))
                let end = try XCTUnwrap(view.position(from: start, offset: 1))
                glyphs = glyphs.union(view.firstRect(for: try XCTUnwrap(view.textRange(from: start, to: end))))
            }
            var visible = view.bounds.intersection(host.view.convert(host.view.bounds, to: view))
                .intersection(window.convert(window.bounds, to: view))
            var parent = view.superview
            while let ancestor = parent {
                if ancestor.clipsToBounds { visible = visible.intersection(ancestor.convert(ancestor.bounds, to: view)) }
                parent = ancestor.superview
            }
            var rectangles = [("glyphs", glyphs)]
            if focused {
                let keyboard = keyboardGuide.layoutFrame
                XCTAssertGreaterThan(keyboard.height, 0)
                XCTAssertLessThan(keyboard.minY, host.view.bounds.maxY - 44)
                visible = visible.intersection(host.view.convert(CGRect(x: 0, y: 0,
                    width: host.view.bounds.width, height: max(0, keyboard.minY)), to: view))
                rectangles.append(("caret", view.caretRect(for: try XCTUnwrap(view.selectedTextRange).end)))
            }
            XCTAssertFalse(visible.isNull, "\(stage): editor=\(view.bounds), host=\(host.view.bounds), keyboard=\(keyboardGuide.layoutFrame)")
            for (name, rect) in rectangles {
                XCTAssertGreaterThan(rect.width, 0, "\(stage): \(name)")
                XCTAssertGreaterThan(rect.height, 0, "\(stage): \(name)")
                XCTAssertGreaterThanOrEqual(rect.minX, visible.minX - 1, "\(stage): \(name)")
                XCTAssertLessThanOrEqual(rect.maxX, visible.maxX + 1, "\(stage): \(name)")
                XCTAssertGreaterThanOrEqual(rect.minY, visible.minY - 1, "\(stage): \(name)")
                XCTAssertLessThanOrEqual(rect.maxY, visible.maxY + 1, "\(stage): complete \(name) must remain visible.")
            }
        }
        for focused in [false, true] {
            if focused {
                let keyboardShown = expectation(forNotification: UIResponder.keyboardDidShowNotification, object: nil)
                XCTAssertTrue(view.becomeFirstResponder())
                XCTAssertEqual(XCTWaiter.wait(for: [keyboardShown], timeout: 5), .completed)
            }
            for maximum in [false, true, false] {
                let stage = "short draft, focused=\(focused), maximum=\(maximum)"
                host.traitOverrides.preferredContentSizeCategory = maximum ? .accessibilityExtraExtraExtraLarge : .large
                settle(stage, maximum: maximum, focused: focused)
                try inspect(stage, focused: focused, textToInspect: draft)
            }
        }

        draft = (1...8).map { "Draft line \($0)." }.joined(separator: "\n")
        store.draft = draft
        settle("long draft mounted", maximum: false, focused: true)
        selection = NSRange(location: draft.utf16.count, length: 0)
        view.selectedRange = selection
        view.scrollRectToVisible(view.caretRect(for: view.endOfDocument), animated: false) // Establish only the initial end-caret baseline.
        for maximum in [false, true, false] {
            let stage = "long draft, maximum=\(maximum)"
            host.traitOverrides.preferredContentSizeCategory = maximum ? .accessibilityExtraExtraExtraLarge : .large
            settle(stage, maximum: maximum, focused: true)
            try inspect(stage, focused: true, textToInspect: "Draft line 8.")
        }

        let hint = try XCTUnwrap(view.subviews.compactMap { $0 as? UILabel }.first { $0.text == "Message" })
        for replacement in ["A", "", "B", ""] {
            store.draft = replacement
            settle("hint after draft replacement", maximum: false, focused: true)
            XCTAssertEqual(view.text, replacement)
            XCTAssertEqual(hint.isHidden, !replacement.isEmpty)
            if replacement.isEmpty { XCTAssertTrue(view.bounds.contains(hint.frame)) }
        }
        view.insertText("C")
        view.delegate?.textViewDidChange?(view)
        settle("hint after native insertion", maximum: false, focused: true)
        XCTAssertTrue(hint.isHidden)
        view.deleteBackward()
        view.delegate?.textViewDidChange?(view)
        settle("hint after native deletion", maximum: false, focused: true)
        XCTAssertEqual(store.draft, "")
        XCTAssertFalse(hint.isHidden)
        XCTAssertTrue(view.bounds.contains(hint.frame))
        XCTAssertTrue(view.resignFirstResponder())
        store.draft = "A draft in the previous chat."
        settle("hint before unfocused chat change", maximum: false, focused: false)
        XCTAssertTrue(hint.isHidden)
        store.saved.chat = UUID().uuidString
        settle("hint after unfocused chat change", maximum: false, focused: false)
        XCTAssertEqual(view.text, "")
        XCTAssertFalse(hint.isHidden)
        XCTAssertTrue(view.bounds.contains(hint.frame))
    }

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
