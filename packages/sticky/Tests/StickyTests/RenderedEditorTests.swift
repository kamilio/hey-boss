import XCTest
import AppKit
import WebKit
@testable import Sticky

@MainActor final class RenderedEditorTests: XCTestCase {
    func evaluate(_ editor: NoteEditor, _ script: String) async throws -> Any? {
        return try await withCheckedThrowingContinuation { continuation in
            editor.evaluateJavaScript(script) { value, error in
                if let error { continuation.resume(throwing: StickyError("\(script.prefix(100)): \(error)")) } else { continuation.resume(returning: value) }
            }
        }
    }
    func capture(_ editor: NoteEditor) async -> Bool {
        await withCheckedContinuation { continuation in editor.capture { continuation.resume(returning: $0) } }
    }
    func loaded(_ editor: NoteEditor) async throws {
        for _ in 0..<200 {
            if editor.ready { _ = try await evaluate(editor, "stickyEditor.content()"); return }
            try await Task.sleep(nanoseconds: 25_000_000)
        }
        XCTFail("Rendered editor did not load")
    }
    func testRenderedEditingFormattingLinksTasksAndUndo() async throws {
        NSApplication.shared.setActivationPolicy(.accessory)
        let source = "# Focus\n\nA **bold** idea with [a short link](https://example.com/a/very/long/path?secret=preserved).\n\n- [ ] First task\n- [x] Second task\n"
        var saved: [String] = []
        var finished = false
        let editor = try NoteEditor(note: Note(id: "rendered-test", markdown: source), save: { saved.append($0.markdown) }, finish: { finished = true })
        defer { editor.invalidate() }
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 400, height: 420), styleMask: [.titled], backing: .buffered, defer: false)
        window.contentView = editor
        defer { window.orderOut(nil) }
        try await loaded(editor)
        let visible = try await evaluate(editor, "document.querySelector('.ProseMirror').innerText") as? String ?? ""
        XCTAssertTrue(visible.contains("a short link")); XCTAssertFalse(visible.contains("https://"))
        XCTAssertFalse(visible.contains("**")); XCTAssertFalse(visible.contains("[ ]"))
        let strong = try await evaluate(editor, "document.querySelector('strong').textContent") as? String
        XCTAssertEqual(strong, "bold")
        let initial = try await evaluate(editor, "stickyEditor.content()") as? String
        XCTAssertEqual(initial, source)
        XCTAssertTrue(saved.isEmpty, "Opening does not rewrite Markdown")
        _ = try await evaluate(editor, "document.querySelector('.task-box').click()")
        try await Task.sleep(nanoseconds: 450_000_000)
        XCTAssertTrue(saved.last?.contains("[x] First task") == true, "Typing pauses save without an explicit capture")
        let captured = await capture(editor); XCTAssertTrue(captured)
        XCTAssertTrue(saved.last?.contains("[x] First task") == true)
        _ = try await evaluate(editor, "stickyEditor.command('undo')")
        let undone = try await evaluate(editor, "stickyEditor.content()") as? String
        XCTAssertEqual(undone, source)
        _ = try await evaluate(editor, "stickyEditor.command('redo')")
        let checked = try await evaluate(editor, "document.querySelector('.task-box').getAttribute('aria-checked')") as? String
        XCTAssertEqual(checked, "true")
        _ = try await evaluate(editor, """
            var v=stickyEditor.view; let position;
            v.state.doc.descendants((node,pos)=>{if(node.isText&&node.text.includes('a short link'))position=pos;});
            v.dispatch(v.state.tr.setSelection(v.state.selection.constructor.create(v.state.doc,position+2)));
            stickyEditor.command('link');
            document.querySelector('[aria-label="Link text"]').value='Clean link';
            document.querySelector('[aria-label="Link URL"]').value='obsidian://open?path=some%20note';
            document.querySelector('.link-editor').requestSubmit();
            """)
        let linked = try await evaluate(editor, "stickyEditor.content()") as? String ?? ""
        XCTAssertTrue(linked.contains("[Clean link](obsidian://open?path=some%20note)"))
        _ = try await evaluate(editor, """
            var v=stickyEditor.view;
            v.dispatch(v.state.tr.insertText(' final keystroke',v.state.doc.content.size-3));
            v.dom.dispatchEvent(new KeyboardEvent('keydown',{key:'Escape',bubbles:true}));
            """)
        for _ in 0..<100 { if finished { break }; try await Task.sleep(nanoseconds: 10_000_000) }
        XCTAssertTrue(finished)
        XCTAssertTrue(saved.last?.contains("final keystroke") == true)
    }
    func testInlineModeCaptureAndHistorySurviveEscape() async throws {
        var saved = ""
        let note = try NoteWindow(note: Note(id: "rendered-window-test", markdown: "# Focus\n\nOriginal\n"), position: 0, save: { saved = $0.markdown })
        defer { note.invalidate() }
        let glass = try XCTUnwrap(note.window.contentView as? NSGlassEffectView)
        let editor = try XCTUnwrap(glass.contentView?.subviews.compactMap { $0 as? NoteEditor }.first)
        try await loaded(editor)
        note.edit()
        XCTAssertTrue(note.editing); XCTAssertTrue(note.window.canBecomeKey)
        XCTAssertThrowsError(try note.update(Note(id: note.id, markdown: "External replacement")))
        _ = try await evaluate(editor, "var v=stickyEditor.view;v.dispatch(v.state.tr.insertText(' changed',v.state.doc.content.size-1));")
        let finished: Bool = await withCheckedContinuation { continuation in note.finishEditing { continuation.resume(returning: $0) } }
        XCTAssertTrue(finished); XCTAssertFalse(note.editing); XCTAssertFalse(note.window.canBecomeKey)
        XCTAssertTrue(saved.contains("Original changed"))
        note.edit()
        _ = try await evaluate(editor, "stickyEditor.command('undo')")
        let content = try await evaluate(editor, "stickyEditor.content()") as? String
        XCTAssertEqual(content, "# Focus\n\nOriginal\n")
        _ = await capture(editor)
    }
    func testFailedSaveKeepsDraftForRetry() async throws {
        var fail = true, saved = ""
        let editor = try NoteEditor(note: Note(id: "save-test", markdown: "Original"), save: {
            if fail { throw StickyError("Disk unavailable") }; saved = $0.markdown
        }, finish: {})
        defer { editor.invalidate() }
        try await loaded(editor)
        _ = try await evaluate(editor, "var v=stickyEditor.view;v.dispatch(v.state.tr.insertText(' changed',v.state.doc.content.size-1));")
        let first = await capture(editor); XCTAssertFalse(first); XCTAssertTrue(editor.dirty)
        fail = false
        let second = await capture(editor); XCTAssertTrue(second); XCTAssertFalse(editor.dirty)
        XCTAssertTrue(saved.contains("Original changed"))
    }
}
