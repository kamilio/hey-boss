import Foundation
import UniformTypeIdentifiers
import WebKit

struct ReadAloudDocument {
    let title: String
    let text: String
    let source: String?
}

enum ReadAloudError: LocalizedError {
    case empty, unsupported, unreadable, tooLarge, download(Int), invalidResponse
    var errorDescription: String? {
        switch self {
        case .empty: return "There’s no text to read. Share some text or a website URL."
        case .unsupported: return "Share text or an http or https website URL to read aloud."
        case .unreadable: return "No readable article was found. Open the page in Safari, select the text, then share it again."
        case .tooLarge: return "This page is too large to read here. Select a shorter passage and share it again."
        case .download(let status): return "The website returned an error (\(status)). Open it in Safari and share the selected text."
        case .invalidResponse: return "This link doesn’t contain a readable web page. Share text or an article instead."
        }
    }
}

@MainActor enum ReadAloudContent {
    static func document(_ text: String, title: String = "Shared text", source: String? = nil) throws -> ReadAloudDocument {
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { throw ReadAloudError.empty }
        guard text.utf16.count <= 100_000 else { throw ReadAloudError.tooLarge }
        return ReadAloudDocument(title: title, text: text, source: source)
    }

    static func resolve(_ input: String) async throws -> ReadAloudDocument {
        try Task.checkCancellation()
        let text = input.trimmingCharacters(in: .whitespacesAndNewlines)
        if !text.contains(where: \.isWhitespace), let url = URL(string: text),
           text.contains("://") || ["http", "https", "file", "data", "javascript", "mailto", "tel"].contains(url.scheme?.lowercased() ?? "") {
            guard ["http", "https"].contains(url.scheme?.lowercased() ?? ""), url.host != nil else { throw ReadAloudError.unsupported }
            return try await load(url)
        }
        return try document(text)
    }

    static func resolve(items: [NSExtensionItem]) async throws -> ReadAloudDocument {
        let providers = items.flatMap { $0.attachments ?? [] }
        // Safari preprocessing includes the current selection and authenticated page content.
        for provider in providers where provider.hasItemConformingToTypeIdentifier(UTType.propertyList.identifier) {
            let item = try await provider.loadItem(forTypeIdentifier: UTType.propertyList.identifier)
            try Task.checkCancellation()
            if let values = (item as? [String: Any])?[NSExtensionJavaScriptPreprocessingResultsKey] as? [String: Any],
               let text = values["text"] as? String, !text.isEmpty {
                return try document(text, title: values["title"] as? String ?? "Web article", source: values["source"] as? String)
            }
        }
        for provider in providers where provider.hasItemConformingToTypeIdentifier(UTType.url.identifier) {
            let item = try await provider.loadItem(forTypeIdentifier: UTType.url.identifier)
            try Task.checkCancellation()
            if let url = item as? URL { return try await resolve(url.absoluteString) }
            if let text = item as? String { return try await resolve(text) }
        }
        for provider in providers where provider.hasItemConformingToTypeIdentifier(UTType.plainText.identifier) {
            let item = try await provider.loadItem(forTypeIdentifier: UTType.plainText.identifier)
            try Task.checkCancellation()
            if let text = item as? String, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return try await resolve(text) }
            if let text = item as? NSAttributedString, !text.string.isEmpty { return try await resolve(text.string) }
        }
        for item in items {
            if let text = item.attributedContentText?.string, !text.isEmpty { return try await resolve(text) }
        }
        throw ReadAloudError.empty
    }

    private static func load(_ url: URL) async throws -> ReadAloudDocument {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 20
        config.timeoutIntervalForResource = 30
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel() }
        var request = URLRequest(url: url)
        request.setValue("text/html, text/plain;q=0.9", forHTTPHeaderField: "Accept")
        let (bytes, response) = try await session.bytes(for: request)
        guard let response = response as? HTTPURLResponse else { throw ReadAloudError.invalidResponse }
        guard (200..<300).contains(response.statusCode) else { throw ReadAloudError.download(response.statusCode) }
        let mime = response.mimeType?.lowercased()
        guard mime == "text/html" || mime == "application/xhtml+xml" || mime == "text/plain" else { throw ReadAloudError.invalidResponse }
        guard response.expectedContentLength <= 2_000_000 else { throw ReadAloudError.tooLarge }
        var data = Data()
        for try await byte in bytes {
            if data.count >= 2_000_000 { throw ReadAloudError.tooLarge }
            data.append(byte)
        }
        try Task.checkCancellation()
        let encoding: String.Encoding
        if let charset = response.textEncodingName {
            let cfEncoding = CFStringConvertIANACharSetNameToEncoding(charset as CFString)
            encoding = cfEncoding == kCFStringEncodingInvalidId ? .utf8 : String.Encoding(rawValue: CFStringConvertEncodingToNSStringEncoding(cfEncoding))
        } else { encoding = .utf8 }
        guard let text = String(data: data, encoding: encoding) ?? String(data: data, encoding: .utf8) else { throw ReadAloudError.unreadable }
        if mime == "text/plain" { return try document(text, title: url.host ?? "Web text", source: url.host) }
        return try await extract(html: text, source: response.url?.host ?? url.host)
    }

    static func extract(html: String, source: String? = nil) async throws -> ReadAloudDocument {
        try Task.checkCancellation()
        let reader = ReadAloudHTMLReader()
        return try await reader.extract(html: html, source: source)
    }
}

@MainActor private final class ReadAloudHTMLReader: NSObject, WKNavigationDelegate {
    private let webView: WKWebView
    private var continuation: CheckedContinuation<Void, Error>?
    override init() {
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .nonPersistent()
        config.defaultWebpagePreferences.allowsContentJavaScript = false
        webView = WKWebView(frame: .zero, configuration: config)
        super.init()
        webView.navigationDelegate = self
    }
    func extract(html: String, source: String?) async throws -> ReadAloudDocument {
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                self.continuation = continuation
                // No site scripts, images, frames or network requests run while parsing.
                webView.loadHTMLString("<meta http-equiv=\"Content-Security-Policy\" content=\"default-src 'none'; style-src 'none'\">" + html, baseURL: nil)
            }
        } onCancel: {
            Task { @MainActor in self.webView.stopLoading(); self.complete(CancellationError()) }
        }
        try Task.checkCancellation()
        guard let scriptURL = Bundle(for: Self.self).url(forResource: "ExtractArticle", withExtension: "js") else { throw ReadAloudError.unreadable }
        let script = try String(contentsOf: scriptURL, encoding: .utf8)
        let result = try await webView.evaluateJavaScript(script + "\nextractReadableArticle(document)")
        try Task.checkCancellation()
        guard let result = result as? [String: Any], let text = result["text"] as? String, !text.isEmpty else { throw ReadAloudError.unreadable }
        return try ReadAloudContent.document(text, title: result["title"] as? String ?? "Web article", source: source)
    }
    private func complete(_ error: Error? = nil) {
        let pending = continuation; continuation = nil
        if let error { pending?.resume(throwing: error) } else { pending?.resume() }
    }
    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) { complete() }
    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) { complete(error) }
    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) { complete(error) }
    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) { complete(ReadAloudError.unreadable) }
    func webView(_ webView: WKWebView, decidePolicyFor navigationAction: WKNavigationAction, decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
        decisionHandler(navigationAction.request.url?.scheme == "about" ? .allow : .cancel)
    }
}
