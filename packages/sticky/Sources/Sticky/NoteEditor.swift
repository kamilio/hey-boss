import AppKit
import WebKit

final class NoteEditor: WKWebView, WKScriptMessageHandler, WKNavigationDelegate {
    private var note: Note
    private(set) var markdown: String
    private let saveNote: (Note) throws -> Void
    private let finish: () -> Void
    private var pendingSave: DispatchWorkItem?
    private(set) var ready = false
    private var wantsFocus = false
    var dirty: Bool { markdown != note.markdown }

    init(note: Note, save: @escaping (Note) throws -> Void, finish: @escaping () -> Void) throws {
        self.note = note; markdown = note.markdown; saveNote = save; self.finish = finish
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .nonPersistent()
        config.userContentController.addUserScript(WKUserScript(source: try resource("editor.js"), injectionTime: .atDocumentEnd, forMainFrameOnly: true))
        super.init(frame: .zero, configuration: config)
        setValue(false, forKey: "drawsBackground")
        navigationDelegate = self
        config.userContentController.add(self, name: "editor")
        setAccessibilityLabel("Note editor")
        let html = """
        <!doctype html><html><head><meta charset="utf-8"><meta name="viewport" content="width=device-width,initial-scale=1">
        <meta http-equiv="Content-Security-Policy" content="default-src 'none'; style-src 'unsafe-inline'; img-src https: http: data:; base-uri 'none'; form-action 'none'">
        <style>\(try resource("note.css"))\n\(try resource("editor.css"))</style></head><body><div id="editor"></div></body></html>
        """
        loadHTMLString(html, baseURL: nil)
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
    func focus() {
        wantsFocus = true
        window?.makeFirstResponder(self)
        if ready { evaluateJavaScript("stickyEditor.focus()", completionHandler: nil) }
    }
    func update(_ value: Note) {
        pendingSave?.cancel(); pendingSave = nil
        note = value; markdown = value.markdown
        if ready { callAsyncJavaScript("stickyEditor.replace(markdown)", arguments: ["markdown": markdown], in: nil, in: .page, completionHandler: nil) }
    }
    func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
        guard message.frameInfo.isMainFrame, let value = message.body as? [String: Any] else { return }
        switch value["type"] as? String {
        case "ready":
            ready = true; update(note)
            if wantsFocus { focus() }
        case "change", "finish":
            guard let text = value["markdown"] as? String else { return }
            markdown = text
            pendingSave?.cancel()
            if value["type"] as? String == "finish" { if flush() { finish() } }
            else {
                let work = DispatchWorkItem { [weak self] in _ = self?.flush() }
                pendingSave = work; DispatchQueue.main.asyncAfter(deadline: .now() + 0.3, execute: work)
            }
        case "open":
            if let value = value["url"] as? String, let url = URL(string: value),
               ["https", "http", "mailto", "file", "t3", "slack", "obsidian"].contains(url.scheme?.lowercased() ?? "") { NSWorkspace.shared.open(url) }
        default: break
        }
    }
    // Capture from WebKit before hiding/quitting, including a keystroke whose change message is still in flight.
    func capture(_ completion: @escaping (Bool) -> Void) {
        guard ready else { completion(flush()); return }
        evaluateJavaScript("stickyEditor.content()") { [weak self] value, error in
            guard let self else { completion(false); return }
            guard let text = value as? String, error == nil else {
                if let window = self.window, window.attachedSheet == nil { NSAlert(error: error ?? StickyError("Could not read the latest edit. The note is still open.")).beginSheetModal(for: window) }
                completion(false); return
            }
            self.markdown = text; completion(self.flush())
        }
    }
    @discardableResult func flush() -> Bool {
        pendingSave?.cancel(); pendingSave = nil
        guard dirty else { return true }
        do { let value = Note(id: note.id, markdown: markdown); try saveNote(value); note = value; return true }
        catch { if let window, window.attachedSheet == nil { NSAlert(error: error).beginSheetModal(for: window) }; return false }
    }
    private func command(_ name: String) {
        guard ready else { return }
        callAsyncJavaScript("stickyEditor.command(name)", arguments: ["name": name], in: nil, in: .page, completionHandler: nil)
    }
    @objc func bold(_ sender: Any?) { command("bold") }
    @objc func italic(_ sender: Any?) { command("italic") }
    @objc func strike(_ sender: Any?) { command("strike") }
    @objc func code(_ sender: Any?) { command("code") }
    @objc func link(_ sender: Any?) { command("link") }
    @objc func checklist(_ sender: Any?) { command("checklist") }
    @objc func checkItem(_ sender: Any?) { command("checkItem") }
    @objc func bullets(_ sender: Any?) { command("bullets") }
    @objc func numbers(_ sender: Any?) { command("numbers") }
    @objc func heading(_ sender: Any?) { command("heading") }
    @objc func quote(_ sender: Any?) { command("quote") }
    @objc func undoEdit(_ sender: Any?) { command("undo") }
    @objc func redoEdit(_ sender: Any?) { command("redo") }
    func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction, decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
        decisionHandler(action.navigationType != .linkActivated && action.request.url?.absoluteString == "about:blank" ? .allow : .cancel)
    }
    func invalidate() { pendingSave?.cancel(); stopLoading(); configuration.userContentController.removeScriptMessageHandler(forName: "editor") }
}
