import SwiftUI
import WebKit

struct ConversationVisual: Decodable, Identifiable, Equatable {
    var id: String
    var at: Int
    var title: String
    var kind: String
}

struct ConversationMedia: View {
    let visual: ConversationVisual
    let chat: String
    let transport: Transport
    @Environment(\.scenePhase) private var scenePhase
    @State private var payload: [String: String]?
    @State private var retry = 0

    var body: some View {
        ConversationMediaWeb(visual: visual, payload: payload, active: scenePhase == .active, retry: { retry += 1 })
            .clipShape(RoundedRectangle(cornerRadius: 18))
            .task(id: "\(chat)/\(visual.id)/\(retry)") {
                payload = nil
                do {
                    let response = try await transport.api(["action": "image", "chat": chat, "media": visual.id, "preferSVG": true])
                    try Task.checkCancellation()
                    payload = response.compactMapValues { $0 as? String }
                } catch is CancellationError { }
                catch {
                    if !Task.isCancelled { payload = ["error": error.localizedDescription] }
                }
            }
    }
}

private struct ConversationMediaWeb: UIViewRepresentable {
    let visual: ConversationVisual
    let payload: [String: String]?
    let active: Bool
    let retry: () -> Void

    final class Coordinator: NSObject, WKScriptMessageHandler, WKNavigationDelegate {
        var parent: ConversationMediaWeb
        weak var web: WKWebView?
        var ready = false
        var renderedVisual: ConversationVisual?
        var renderedPayload: [String: String]?
        var renderedActive: Bool?

        init(_ parent: ConversationMediaWeb) { self.parent = parent }
        func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
            guard message.frameInfo.isMainFrame else { return }
            if message.body as? String == "ready" { ready = true; update() }
            if message.body as? String == "retry" { parent.retry() }
        }
        func update() {
            guard ready, let web else { return }
            if renderedVisual != parent.visual || renderedPayload != parent.payload {
                renderedVisual = parent.visual; renderedPayload = parent.payload
                web.callAsyncJavaScript("window.media.show(visual, data)", arguments: [
                    "visual": ["id": parent.visual.id, "title": parent.visual.title, "kind": parent.visual.kind],
                    "data": parent.payload as Any? ?? NSNull()
                ], in: nil, in: .page, completionHandler: nil)
            }
            if renderedActive != parent.active {
                renderedActive = parent.active
                web.callAsyncJavaScript("window.media.setActive(active)", arguments: ["active": parent.active], in: nil, in: .page, completionHandler: nil)
            }
        }
        func webView(_ webView: WKWebView, decidePolicyFor navigationAction: WKNavigationAction,
                     decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
            // Media uses data URLs; the only document is the bundled shared viewer.
            decisionHandler(navigationAction.request.url == Bundle.main.url(forResource: "native-media", withExtension: "html") ? .allow : .cancel)
        }
        func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
            ready = false; renderedVisual = nil; renderedPayload = nil; renderedActive = nil
            webView.reload()
        }
    }
    func makeCoordinator() -> Coordinator { Coordinator(self) }
    func makeUIView(context: Context) -> WKWebView {
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .nonPersistent()
        configuration.userContentController.add(context.coordinator, name: "media")
        let web = WKWebView(frame: .zero, configuration: configuration)
        web.isOpaque = false; web.backgroundColor = .clear; web.scrollView.backgroundColor = .clear
        web.scrollView.isScrollEnabled = false
        web.navigationDelegate = context.coordinator
        context.coordinator.web = web
        if let url = Bundle.main.url(forResource: "native-media", withExtension: "html") {
            web.loadFileURL(url, allowingReadAccessTo: url.deletingLastPathComponent())
        }
        return web
    }
    func updateUIView(_ web: WKWebView, context: Context) {
        context.coordinator.parent = self; context.coordinator.update()
    }
    static func dismantleUIView(_ web: WKWebView, coordinator: Coordinator) {
        web.configuration.userContentController.removeScriptMessageHandler(forName: "media")
        web.stopLoading()
    }
}
