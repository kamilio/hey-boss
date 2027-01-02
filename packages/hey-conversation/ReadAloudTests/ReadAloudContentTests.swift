import XCTest
import UniformTypeIdentifiers
import SwiftUI
import Network
@testable import HeyConversation

@MainActor final class ReadAloudContentTests: XCTestCase {
    private let paragraph = "A useful article explains an idea clearly, with enough detail to understand the evidence and apply it. This passage belongs to the story, not to the navigation around it."

    func testArticleExtractionRemovesNavigationAndScripts() async throws {
        let html = """
        <title>A clear story</title><body><nav>Navigation pollution <a href="/">Subscribe now</a></nav>
        <article><h1>A clear story</h1><p>\(paragraph)</p><p>Second paragraph with <strong>useful emphasis</strong> &amp; an entity.</p>
        <aside>Related article pollution</aside><div hidden>Hidden pollution</div></article>
        <footer>Footer pollution</footer><script>document.body.innerHTML = 'Executed malicious script';</script></body>
        """
        let article = try await ReadAloudContent.extract(html: html, source: "example.com")
        XCTAssertEqual(article.title, "A clear story")
        XCTAssertEqual(article.source, "example.com")
        XCTAssertTrue(article.text.contains(paragraph))
        XCTAssertTrue(article.text.contains("useful emphasis & an entity"))
        XCTAssertFalse(article.text.contains("pollution"))
        XCTAssertFalse(article.text.contains("malicious"))
    }

    func testParagraphDensityFallbackFindsStoryWithoutArticleTag() async throws {
        let html = "<body><div><a>Menu</a><a>News</a></div><div><h1>Plain page</h1><p>\(paragraph)</p><p>\(paragraph)</p></div></body>"
        let article = try await ReadAloudContent.extract(html: html)
        XCTAssertTrue(article.text.contains(paragraph))
        XCTAssertFalse(article.text.contains("Menu"))
    }

    func testEmptyMenuAndClientRenderedPagesAreNotSpoken() async {
        for html in ["", "<body><nav>Home News About</nav></body>", "<title>App</title><div id='app'></div>", "<main><a>\(String(repeating: "Navigation ", count: 30))</a></main>"] {
            do { _ = try await ReadAloudContent.extract(html: html); XCTFail("Unreadable page accepted") }
            catch { XCTAssertTrue(error is ReadAloudError, "\(error)") }
        }
    }

    func testSharedTextAndSafariSelectionDoNotFetchTheWebsite() async throws {
        let text = try await ReadAloudContent.resolve("  Read just these words. \n")
        XCTAssertEqual(text.text, "Read just these words.")
        let colonText = try await ReadAloudContent.resolve("Note:remember")
        XCTAssertEqual(colonText.text, "Note:remember")
        let item = NSExtensionItem()
        item.attachments = [NSItemProvider(item: [NSExtensionJavaScriptPreprocessingResultsKey: ["title": "Selected text", "text": "Only the selected sentence.", "source": "example.com"]] as NSDictionary, typeIdentifier: UTType.propertyList.identifier), NSItemProvider(item: URL(string: "https://invalid.invalid/")! as NSURL, typeIdentifier: UTType.url.identifier)]
        let selected = try await ReadAloudContent.resolve(items: [item])
        XCTAssertEqual(selected.text, "Only the selected sentence.")
        XCTAssertEqual(selected.title, "Selected text")
        item.attachments = [NSItemProvider(item: URL(string: "https://invalid.invalid/")! as NSURL, typeIdentifier: UTType.url.identifier)]
        item.attributedContentText = NSAttributedString(string: "An explicit selection from another app.")
        let attributed = try await ReadAloudContent.resolve(items: [item])
        XCTAssertEqual(attributed.text, "An explicit selection from another app.")
    }

    func testTextAttachmentAndUnsupportedInput() async throws {
        let item = NSExtensionItem()
        item.attachments = [NSItemProvider(item: "Shared provider text" as NSString, typeIdentifier: UTType.plainText.identifier)]
        let result = try await ReadAloudContent.resolve(items: [item])
        XCTAssertEqual(result.text, "Shared provider text")
        item.attachments = [NSItemProvider(item: "Generic shared text" as NSString, typeIdentifier: UTType.text.identifier)]
        let generic = try await ReadAloudContent.resolve(items: [item])
        XCTAssertEqual(generic.text, "Generic shared text")
        for input in ["  ", "file:///etc/passwd", "javascript:alert(1)", String(repeating: "a", count: 100_001)] {
            do { _ = try await ReadAloudContent.resolve(input); XCTFail("Invalid input accepted") }
            catch { XCTAssertTrue(error is ReadAloudError, "\(error)") }
        }
    }

    func testCancelledExtractionDoesNotProduceDocument() async {
        let task = Task { try await ReadAloudContent.extract(html: "<article><p>\(paragraph)</p></article>") }
        task.cancel()
        do { _ = try await task.value; XCTFail("Cancelled read returned text") }
        catch { XCTAssertTrue(error is CancellationError) }
    }

    func testDownloadsRejectHTTPFailuresNonTextAndOversizedPages() async throws {
        let server = try ReadAloudHTTPServer()
        try await server.start()
        defer { server.listener.cancel() }
        let base = "http://127.0.0.1:\(try XCTUnwrap(server.listener.port).rawValue)"
        for path in ["denied", "image", "large", "empty"] {
            do { _ = try await ReadAloudContent.resolve("\(base)/\(path)"); XCTFail("Invalid page accepted") }
            catch { XCTAssertTrue(error is ReadAloudError, "\(error)") }
        }
        let article = try await ReadAloudContent.resolve("\(base)/article")
        XCTAssertTrue(article.text.contains("Readable downloaded article"))
        XCTAssertFalse(article.text.contains("Navigation pollution"))
    }

    func testReaderPausedAndErrorAppearance() async throws {
        let player = ReadAloudPlayer()
        let document = try ReadAloudContent.document(String(repeating: paragraph + "\n\n", count: 8), title: "A clear story", source: "example.com")
        let reading = Task { try await player.read(document) }
        for _ in 0..<100 where player.state != .speaking { try await Task.sleep(for: .milliseconds(20)) }
        try await Task.sleep(for: .milliseconds(300))
        player.togglePause()
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let previousWindow = scene.windows.first(where: \.isKeyWindow)
        let window = UIWindow(windowScene: scene)
        window.frame = scene.screen.bounds
        let host = UIHostingController(rootView: ReadAloudView(player: player, close: {}))
        window.rootViewController = host
        window.makeKeyAndVisible()
        defer { window.isHidden = true; previousWindow?.makeKeyAndVisible(); reading.cancel(); player.stop() }
        host.view.layoutIfNeeded()
        try await Task.sleep(for: .milliseconds(300))
        let image = UIGraphicsImageRenderer(bounds: window.bounds).image { _ in window.drawHierarchy(in: window.bounds, afterScreenUpdates: true) }
        let attachment = XCTAttachment(image: image); attachment.name = "Read Aloud paused"; attachment.lifetime = .keepAlways; add(attachment)
        player.fail(ReadAloudError.unreadable)
        window.overrideUserInterfaceStyle = .dark
        try await Task.sleep(for: .milliseconds(300))
        let errorImage = UIGraphicsImageRenderer(bounds: window.bounds).image { _ in window.drawHierarchy(in: window.bounds, afterScreenUpdates: true) }
        let errorAttachment = XCTAttachment(image: errorImage); errorAttachment.name = "Read Aloud error dark"; errorAttachment.lifetime = .keepAlways; add(errorAttachment)
        XCTAssertEqual(player.state, .failed)
    }
}

private final class ReadAloudHTTPServer {
    let listener: NWListener
    init() throws { listener = try NWListener(using: .tcp, on: .any) }
    private let queue = DispatchQueue(label: "ReadAloudHTTPServer")

    func start() async throws {
        listener.newConnectionHandler = { [queue] connection in
            connection.start(queue: queue)
            Self.receive(connection, data: Data())
        }
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            listener.stateUpdateHandler = { [listener] state in
                switch state {
                case .ready:
                    listener.stateUpdateHandler = nil
                    continuation.resume()
                case .failed(let error):
                    listener.stateUpdateHandler = nil
                    continuation.resume(throwing: error)
                default: break
                }
            }
            listener.start(queue: queue)
        }
    }

    private static func receive(_ connection: NWConnection, data: Data) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 8192) { chunk, _, complete, error in
            var data = data
            if let chunk { data.append(chunk) }
            guard let request = String(data: data, encoding: .utf8), request.contains("\r\n\r\n") else {
                if complete || error != nil { connection.cancel() }
                else { receive(connection, data: data) }
                return
            }
            let path = request.components(separatedBy: " ").dropFirst().first ?? ""
            let html = "<nav>Navigation pollution</nav><article><h1>Readable downloaded article</h1><p>A real article has enough useful prose to read aloud. This paragraph explains the test fixture and provides more than eighty characters of readable content.</p></article>"
            let body = path == "/empty" ? "" : html
            let status = path == "/denied" ? "403 Forbidden" : "200 OK"
            let type = path == "/image" ? "image/png" : "text/html; charset=utf-8"
            let length = path == "/large" ? 3_000_000 : body.utf8.count
            let response = "HTTP/1.1 \(status)\r\nContent-Type: \(type)\r\nContent-Length: \(length)\r\nConnection: close\r\n\r\n\(body)"
            connection.send(content: Data(response.utf8), completion: .contentProcessed { _ in connection.cancel() })
        }
    }
}
