import SwiftUI
import WebKit
import CoreText

struct ConversationVisual: Decodable, Identifiable, Equatable {
    var id: String
    var at: Int
    var title: String
    var kind: String
    var drawingStyle: ConversationDrawingStyle?

    var webValue: [String: Any] {
        var value: [String: Any] = ["id": id, "title": title, "kind": kind]
        if let drawingStyle { value["drawingStyle"] = drawingStyle.webValue }
        return value
    }
}

struct ConversationDrawingStyle: Decodable, Equatable {
    var fontFamily: String?
    var ink: String?
    var fill: String?
    var paper: String?
    var strokeWidth: Double?
    var roughness: Double?
    var seed: Double?

    init() {}
    enum CodingKeys: String, CodingKey { case fontFamily, ink, fill, paper, strokeWidth, roughness, seed }
    init(from decoder: Decoder) throws {
        guard let values = try? decoder.container(keyedBy: CodingKeys.self) else { return }
        func string(_ key: CodingKeys, pattern: String) -> String? {
            guard let value = try? values.decode(String.self, forKey: key), value.utf8.count <= 256,
                  value.range(of: pattern, options: .regularExpression) != nil else { return nil }
            return value
        }
        func number(_ key: CodingKeys, range: ClosedRange<Double>) -> Double? {
            guard let value = try? values.decode(Double.self, forKey: key), value.isFinite, range.contains(value) else { return nil }
            return value
        }
        fontFamily = string(.fontFamily, pattern: #"\A[A-Za-z][A-Za-z0-9 -]*(?:, *[A-Za-z][A-Za-z0-9 -]*)*\z"#)
        ink = string(.ink, pattern: #"\A#[0-9a-fA-F]{6}\z"#)
        fill = string(.fill, pattern: #"\A#[0-9a-fA-F]{6}\z"#)
        paper = string(.paper, pattern: #"\A#[0-9a-fA-F]{6}\z"#)
        strokeWidth = number(.strokeWidth, range: 0...100)
        roughness = number(.roughness, range: 0...10)
        seed = number(.seed, range: 0...Double(UInt32.max))
    }

    var webValue: [String: Any] {
        let values: [String: Any?] = ["fontFamily": fontFamily, "ink": ink, "fill": fill, "paper": paper,
                                    "strokeWidth": strokeWidth, "roughness": roughness, "seed": seed]
        return values.compactMapValues { $0 }
    }
    var inkColor: Color? { Self.color(ink) }
    var fillColor: Color? { Self.color(fill) }
    var paperColor: Color? { Self.color(paper) }
    private static func color(_ value: String?) -> Color? {
        guard let value, let rgb = UInt32(value.dropFirst(), radix: 16) else { return nil }
        return Color(red: Double((rgb >> 16) & 255) / 255, green: Double((rgb >> 8) & 255) / 255, blue: Double(rgb & 255) / 255)
    }
    private static let galleryInk: Void = {
        guard let url = Bundle.main.url(forResource: "GalleryInk-Regular", withExtension: "ttf") else { return }
        CTFontManagerRegisterFontsForURL(url as CFURL, .process, nil)
    }()
    func font(size: CGFloat, weight: Font.Weight = .regular) -> Font {
        for family in fontFamily?.components(separatedBy: ",") ?? [] {
            let name = family.trimmingCharacters(in: .whitespaces)
            switch name.lowercased() {
            case "system-ui", "sans-serif": return .system(size: size, weight: weight)
            case "serif": return .system(size: size, weight: weight, design: .serif)
            case "monospace": return .system(size: size, weight: weight, design: .monospaced)
            case "cursive": return .custom("ChalkboardSE-Regular", fixedSize: size).weight(weight)
            case "gallery ink":
                _ = Self.galleryInk
                fallthrough
            default:
                if !UIFont.fontNames(forFamilyName: name).isEmpty {
                    let font = UIFont(descriptor: UIFontDescriptor().withFamily(name), size: size)
                    return .custom(font.fontName, fixedSize: size).weight(weight)
                }
                if let font = UIFont(name: name, size: size) {
                    return .custom(font.fontName, fixedSize: size).weight(weight)
                }
            }
        }
        return .system(size: size, weight: weight)
    }
}

struct ConversationSlideState: Decodable, Equatable {
    var id: String
    var index: Int
    var highlight: String?
    var point: String?
    var serial: Int
    var highlightBox: Box?
    var pointBox: Box?

    struct Box: Decodable, Equatable {
        var ref: String
        var x: Double?
        var y: Double?
        var w: Double?
        var h: Double?
        var component: Int?

        var webValue: [String: Any] {
            let values: [String: Any?] = ["ref": "s1-e1", "x": x, "y": y, "w": w, "h": h, "component": component]
            return values.compactMapValues { $0 }
        }

        func rect(in size: CGSize) -> CGRect? {
            guard let x, let y, let w, let h, x.isFinite, y.isFinite, w.isFinite, h.isFinite, w > 0, h > 0 else { return nil }
            return CGRect(x: x * size.width, y: y * size.height, width: w * size.width, height: h * size.height)
        }
    }

    func webCue(for ref: String?) -> [String: Any] {
        var cue: [String: Any] = ["clear": true]
        if let box = highlightBox {
            if box.ref == (ref ?? "s1-e1") { cue["highlightBox"] = box.webValue }
        } else if ref == nil && highlight == "s1-e1" { cue["highlight"] = highlight }
        if let box = pointBox {
            if box.ref == (ref ?? "s1-e1") { cue["pointBox"] = box.webValue }
        } else if ref == nil && point == "s1-e1" { cue["point"] = point }
        return cue
    }
}

struct ConversationMedia: View {
    let visual: ConversationVisual
    let slideState: ConversationSlideState?
    let chat: String
    let transport: Transport
    @Environment(\.scenePhase) private var scenePhase
    @State private var payload: [String: String]?
    @State private var retry = 0

    var body: some View {
        Group {
            if visual.kind == "Slides" {
                ConversationSlides(visual: visual, state: slideState, payload: payload, retry: { retry += 1 }) { index in
                    Task { _ = try? await transport.api(["action": "slide", "chat": chat, "media": visual.id, "slide": index]) }
                }
            } else {
                ConversationMediaWeb(visual: visual, payload: payload, cue: slideState?.id == visual.id ? slideState : nil, active: scenePhase == .active, retry: { retry += 1 })
            }
        }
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

private struct ConversationSlides: View {
    let visual: ConversationVisual
    let state: ConversationSlideState?
    let payload: [String: String]?
    let retry: () -> Void
    let navigate: (Int) -> Void
    @State private var deck: ConversationSlideDeck?
    @State private var index = 1
    @State private var cue: ConversationSlideState?
    @State private var serial: Int?
    @State private var failed = false
    @State private var contentHeight: CGFloat = 540

    var body: some View {
        VStack(spacing: 8) {
            Text(visual.title).font(.headline).lineLimit(1)
            if let deck, !deck.slides.isEmpty {
                let drawingStyle = deck.drawingStyle ?? visual.drawingStyle ?? ConversationDrawingStyle()
                GeometryReader { geometry in
                    let width = deck.portraitSlides.contains(index - 1) ? 540 : min(960, max(540, geometry.size.width / max(1, geometry.size.height) * 960))
                    let height = max(540, geometry.size.height * width / max(1, geometry.size.width))
                    let scale = min(geometry.size.width / width, geometry.size.height / max(height, contentHeight))
                    VStack(alignment: .leading, spacing: 22) {
                        ForEach(Array(deck.slides[index - 1].enumerated()), id: \.offset) { offset, block in
                            let ref = "s\(index)-e\(offset + 1)"
                            ConversationSlideBlock(block: block, assets: deck.assets, drawingStyle: drawingStyle, cue: cue, ref: ref, cover: deck.slides[index - 1].count == 1,
                                                   mediaHeight: max(230, height * (deck.slides[index - 1].count <= 2 ? 0.7 : 0.5)))
                                .padding(4)
                                .overlay { if cue?.highlight == ref && cue?.highlightBox == nil { RoundedRectangle(cornerRadius: 5).stroke(Color(red: 155 / 255, green: 148 / 255, blue: 235 / 255), lineWidth: 2).padding(-6).allowsHitTesting(false) } }
                                .overlay(alignment: .topLeading) {
                                    if cue?.point == ref && cue?.pointBox == nil {
                                        Circle().fill(Color(red: 79 / 255, green: 70 / 255, blue: 206 / 255))
                                            .frame(width: 12, height: 12)
                                            .background { Circle().fill(Color(red: 79 / 255, green: 70 / 255, blue: 206 / 255).opacity(0.1)).padding(-5) }
                                            .offset(x: -27, y: block.heading == 1 ? 22 : block.heading == 2 ? 18 : block.heading > 0 ? 15 : 13)
                                            .allowsHitTesting(false).accessibilityHidden(true)
                                    }
                                }
                                .accessibilityIdentifier(ref)
                        }
                    }
                    .padding(.horizontal, width <= 540 ? 40 : 64).padding(.vertical, 48)
                    .frame(width: width).fixedSize(horizontal: false, vertical: true).frame(minHeight: height)
                    .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { contentHeight = $0 }
                    .foregroundStyle(drawingStyle.inkColor ?? Color(red: 23 / 255, green: 34 / 255, blue: 57 / 255))
                    .background(drawingStyle.paperColor ?? Color.white)
                    .environment(\.colorScheme, .light)
                    .clipShape(RoundedRectangle(cornerRadius: 12))
                    .scaleEffect(scale).frame(width: geometry.size.width, height: geometry.size.height)
                }
                HStack {
                    Button { move(index - 1) } label: { Image(systemName: "chevron.left").frame(width: 44, height: 44) }
                        .disabled(index == 1).accessibilityLabel("Previous slide")
                    Spacer()
                    Text("\(index) / \(deck.slides.count)").monospacedDigit().accessibilityIdentifier("slidePosition")
                    Spacer()
                    Button { move(index + 1) } label: { Image(systemName: "chevron.right").frame(width: 44, height: 44) }
                        .disabled(index == deck.slides.count).accessibilityLabel("Next slide")
                }.tint(.indigo).padding(.horizontal, 8)
                    .background(ConversationColors.surface, in: Capsule())
            } else if failed || payload?["error"] != nil {
                Button("Slides unavailable · retry", action: retry).frame(maxWidth: .infinity, maxHeight: .infinity)
            } else { ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity) }
        }.padding(8)
            .task(id: payload?["slides"]) {
                deck = nil; failed = false; serial = nil; cue = nil
                guard let encoded = payload?["slides"] else { return }
                do {
                    guard let data = Data(base64Encoded: encoded) else { throw CocoaError(.fileReadCorruptFile) }
                    deck = try JSONDecoder().decode(ConversationSlideDeck.self, from: data)
                    index = 1; applyCue()
                } catch { failed = true }
            }
            .onChange(of: state) { _, _ in applyCue() }
    }

    private func applyCue() {
        guard let deck else { return }
        guard let state, state.id == visual.id else { cue = nil; serial = nil; return }
        guard state.serial != serial else { return }
        index = min(max(1, state.index), max(1, deck.slides.count))
        cue = state; serial = state.serial
    }
    private func move(_ next: Int) {
        index = next; cue = nil; navigate(next)
    }
}

private struct ConversationSlideBlock: View {
    let block: ConversationSlideDeck.Block
    let assets: [String: String]
    let drawingStyle: ConversationDrawingStyle
    let cue: ConversationSlideState?
    let ref: String
    let cover: Bool
    let mediaHeight: CGFloat
    @State private var enlarged: ConversationSlideDeck.Block.Part?

    private func asset(_ path: String) -> String? {
        assets[path] ?? assets[path.removingPercentEncoding ?? path] ?? (path.hasPrefix("data:") ? path : nil)
    }
    @Environment(\.scenePhase) private var scenePhase

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if block.heading > 0 { Capsule().fill(drawingStyle.inkColor ?? Color.indigo).frame(width: 52, height: drawingStyle.strokeWidth ?? 4).padding(.bottom, 12) }
            if let rows = block.table {
                Grid(alignment: .leading, horizontalSpacing: 24, verticalSpacing: 12) {
                    ForEach(rows.indices, id: \.self) { row in
                        GridRow {
                            ForEach(rows[row].indices, id: \.self) { column in
                                Text((try? AttributedString(markdown: rows[row][column])) ?? AttributedString(rows[row][column]))
                                    .font(drawingStyle.font(size: 22, weight: row == 0 ? .semibold : .regular))
                                    .fixedSize(horizontal: false, vertical: true)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                            }
                        }
                        if row == 0 { Rectangle().fill((drawingStyle.inkColor ?? Color.indigo).opacity(0.25)).frame(height: drawingStyle.strokeWidth ?? 1).gridCellUnsizedAxes(.vertical) }
                    }
                }.padding(20).background(drawingStyle.fillColor ?? Color.indigo.opacity(0.04), in: RoundedRectangle(cornerRadius: 12))
            } else {
            ForEach(Array(block.parts.enumerated()), id: \.offset) { _, part in
                if let path = part.image, let url = asset(path),
                   let comma = url.firstIndex(of: ","),
                   let data = url[..<comma].contains(";base64") ? Data(base64Encoded: String(url[url.index(after: comma)...])) : String(url[url.index(after: comma)...]).removingPercentEncoding?.data(using: .utf8) {
                    if url.hasPrefix("data:image/svg+xml") || url.hasPrefix("data:application/x-falstad") {
                        let circuit = url.hasPrefix("data:application/x-falstad")
                        ConversationMediaWeb(visual: ConversationVisual(id: path, at: 0, title: part.text, kind: circuit ? "Falstad" : "SVG", drawingStyle: circuit && !drawingStyle.webValue.isEmpty ? drawingStyle : nil),
                                             payload: circuit ? ["falstad": String(decoding: data, as: UTF8.self)] : ["svg": data.base64EncodedString()],
                                             cue: cue, ref: ref, active: scenePhase == .active, retry: {})
                            .frame(height: mediaHeight)
                    } else if let image = UIImage(data: data) {
                        Image(uiImage: image).resizable().scaledToFit().frame(maxHeight: mediaHeight)
                            .overlay {
                                GeometryReader { geometry in
                                    let scale = min(geometry.size.width / image.size.width, geometry.size.height / image.size.height)
                                    let size = CGSize(width: image.size.width * scale, height: image.size.height * scale)
                                    ZStack(alignment: .topLeading) {
                                        if let box = cue?.highlightBox, box.ref == ref, let rect = box.rect(in: size) {
                                            RoundedRectangle(cornerRadius: 5)
                                                .fill(Color(red: 155 / 255, green: 148 / 255, blue: 235 / 255).opacity(0.1))
                                                .overlay { RoundedRectangle(cornerRadius: 5).stroke(Color(red: 155 / 255, green: 148 / 255, blue: 235 / 255), lineWidth: 2).padding(-4) }
                                                .frame(width: rect.width, height: rect.height)
                                                .position(x: rect.midX, y: rect.midY)
                                        }
                                        if let box = cue?.pointBox, box.ref == ref, let rect = box.rect(in: size) {
                                            Circle().fill(Color(red: 79 / 255, green: 70 / 255, blue: 206 / 255))
                                                .frame(width: 12, height: 12)
                                                .background { Circle().fill(Color(red: 79 / 255, green: 70 / 255, blue: 206 / 255).opacity(0.1)).padding(-5) }
                                                .position(x: rect.minX - 8, y: rect.midY)
                                        }
                                    }.frame(width: size.width, height: size.height)
                                        .position(x: geometry.size.width / 2, y: geometry.size.height / 2)
                                }.allowsHitTesting(false).accessibilityHidden(true)
                            }
                            .accessibilityLabel(part.text)
                            .onTapGesture { enlarged = part }
                            .accessibilityAddTraits(.isButton)
                            .accessibilityHint("Zoom diagram")
                    }
                } else if part.image != nil {
                    Label(part.text.isEmpty ? "Image unavailable" : part.text, systemImage: "photo")
                } else if block.code {
                    Text(verbatim: part.text).font(.system(size: 22, design: .monospaced)).padding(20).frame(maxWidth: .infinity, alignment: .leading)
                        .background(drawingStyle.fillColor ?? Color.indigo.opacity(0.06), in: RoundedRectangle(cornerRadius: 12))
                } else {
                    Text((try? AttributedString(markdown: part.text, options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace))) ?? AttributedString(part.text))
                        .font(drawingStyle.font(size: cover && block.heading > 0 ? 64 : block.heading == 1 ? 44 : block.heading == 2 ? 36 : block.heading > 0 ? 30 : 26,
                                      weight: block.heading > 0 ? .bold : .regular))
                        .lineSpacing(block.heading > 0 ? 4 : 8)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
            }
        }
        .sheet(item: $enlarged) { part in
            if let path = part.image, let url = asset(path) {
                ConversationMediaWeb(visual: ConversationVisual(id: path, at: 0, title: part.text, kind: "Image"),
                                     payload: ["src": url], cue: cue, ref: ref, active: scenePhase == .active, retry: {})
                    .presentationDragIndicator(.visible)
            }
        }
        .onChange(of: ref) { enlarged = nil }
    }
}

struct ConversationSlideDeck: Decodable {
    struct Block {
        var text: String
        var heading = 0
        var code = false
        var table: [[String]]? {
            let lines = text.components(separatedBy: "\n")
            guard !code, lines.count > 1, lines[1].range(of: #"^\s*\|?\s*:?-{3,}"#, options: .regularExpression) != nil else { return nil }
            return lines.enumerated().filter { $0.offset != 1 }.map { _, line in
                line.trimmingCharacters(in: CharacterSet(charactersIn: "| ")).components(separatedBy: "|").map { $0.trimmingCharacters(in: .whitespaces) }
            }
        }
        struct Part: Identifiable {
            var text: String
            var image: String?
            var id: String { image ?? text }
        }
        var parts: [Part] {
            guard !code else { return [Part(text: text)] }
            let source = text as NSString
            let regex = try! NSRegularExpression(pattern: #"!\[([^\]]*)\]\(([^\s)]+)(?:\s+\"[^\"]*\")?\)"#)
            var result: [Part] = [], end = 0
            for match in regex.matches(in: text, range: NSRange(location: 0, length: source.length)) {
                if match.range.location > end { result.append(Part(text: source.substring(with: NSRange(location: end, length: match.range.location - end)))) }
                result.append(Part(text: source.substring(with: match.range(at: 1)), image: source.substring(with: match.range(at: 2))))
                end = NSMaxRange(match.range)
            }
            if end < source.length { result.append(Part(text: source.substring(from: end))) }
            return result
        }
    }
    let slides: [[Block]]
    let assets: [String: String]
    let portraitSlides: Set<Int>
    let drawingStyle: ConversationDrawingStyle?
    enum CodingKeys: String, CodingKey { case markdown, assets, drawingStyle }
    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        let assets = try values.decodeIfPresent([String: String].self, forKey: .assets) ?? [:]
        let slides = Self.parse(try values.decode(String.self, forKey: .markdown))
        self.assets = assets; self.slides = slides
        drawingStyle = try? values.decode(ConversationDrawingStyle.self, forKey: .drawingStyle)
        portraitSlides = Set(slides.indices.filter { index in
            let paths = slides[index].flatMap(\.parts).compactMap(\.image)
            guard paths.count == 1, let path = paths.first,
                  let source = assets[path] ?? assets[path.removingPercentEncoding ?? path] ?? (path.hasPrefix("data:image/") ? path : nil),
                  let comma = source.firstIndex(of: ","),
                  let data = source[..<comma].contains(";base64") ? Data(base64Encoded: String(source[source.index(after: comma)...])) : String(source[source.index(after: comma)...]).removingPercentEncoding?.data(using: .utf8) else { return false }
            if let image = UIImage(data: data) { return image.size.height > image.size.width * 1.2 }
            guard source.hasPrefix("data:image/svg+xml") else { return false }
            let svg = String(decoding: data, as: UTF8.self) as NSString
            let pattern = try! NSRegularExpression(pattern: #"\bviewBox\s*=\s*["']\s*[-\d.eE+]+[,\s]+[-\d.eE+]+[,\s]+([\d.eE+]+)[,\s]+([\d.eE+]+)"#)
            guard let match = pattern.firstMatch(in: svg as String, range: NSRange(location: 0, length: svg.length)),
                  let width = Double(svg.substring(with: match.range(at: 1))), let height = Double(svg.substring(with: match.range(at: 2))) else { return false }
            return width > 0 && height > width * 1.2
        })
    }
    static func parse(_ markdown: String) -> [[Block]] {
        var slides: [[Block]] = [], blocks: [Block] = [], lines: [String] = []
        var fence: Character?, fenceLength = 0, notes = false, code = false
        func flush() {
            if !lines.isEmpty { blocks.append(Block(text: lines.joined(separator: "\n"), code: code)); lines = [] }
        }
        for line in markdown.replacingOccurrences(of: "\r\n", with: "\n").components(separatedBy: "\n") {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if let marker = fence {
                if trimmed.prefix(while: { $0 == marker }).count >= fenceLength && trimmed.drop(while: { $0 == marker }).allSatisfy(\.isWhitespace) {
                    if !notes { flush() }; fence = nil; code = false
                } else if !notes { lines.append(line) }
                continue
            }
            if trimmed.hasPrefix("```") || trimmed.hasPrefix("~~~") {
                flush(); fence = trimmed.first; fenceLength = trimmed.prefix(while: { $0 == fence }).count; code = true; continue
            }
            if trimmed == "---" || trimmed == "--" {
                flush(); slides.append(blocks); blocks = []; notes = false; continue
            }
            if trimmed.lowercased().hasPrefix("notes:") || trimmed.lowercased().hasPrefix("note:") { flush(); notes = true }
            if notes { continue }
            if trimmed.isEmpty { flush(); continue }
            if trimmed.hasPrefix("<") { flush(); continue }
            let heading = trimmed.prefix(while: { $0 == "#" }).count
            if heading > 0 && heading <= 6 && trimmed.dropFirst(heading).first == " " {
                flush(); blocks.append(Block(text: String(trimmed.dropFirst(heading + 1)), heading: heading)); continue
            }
            let topLevel = line.prefix(while: { $0 == " " }).count < 2
            let list = topLevel && trimmed.range(of: #"^(?:[-+*]|[0-9]+[.)])\s"#, options: .regularExpression) != nil
            if list || (trimmed.hasPrefix(">") && lines.last?.hasPrefix(">") != true) { flush() }
            let clean = trimmed.replacingOccurrences(of: #"<[^>]*>"#, with: "", options: .regularExpression)
            lines.append(list && ["- ", "+ ", "* "].contains(String(clean.prefix(2))) ? "• " + clean.dropFirst(2) : clean)
        }
        flush(); if !blocks.isEmpty || slides.isEmpty { slides.append(blocks) }
        return slides
    }
}

private struct ConversationMediaWeb: UIViewRepresentable {
    let visual: ConversationVisual
    let payload: [String: String]?
    let cue: ConversationSlideState?
    var ref: String?
    let active: Bool
    let retry: () -> Void

    final class Coordinator: NSObject, WKScriptMessageHandler, WKNavigationDelegate {
        var parent: ConversationMediaWeb
        weak var web: WKWebView?
        var ready = false
        var renderedVisual: ConversationVisual?
        var renderedPayload: [String: String]?
        var renderedActive: Bool?
        var renderedCue: ConversationSlideState?
        var renderedRef: String?

        init(_ parent: ConversationMediaWeb) { self.parent = parent }
        func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
            guard message.frameInfo.isMainFrame else { return }
            if message.body as? String == "ready" { ready = true; update() }
            if message.body as? String == "retry" { parent.retry() }
        }
        func update() {
            guard ready, let web else { return }
            let changedMedia = renderedVisual != parent.visual || renderedPayload != parent.payload
            if changedMedia {
                renderedVisual = parent.visual; renderedPayload = parent.payload
                web.callAsyncJavaScript("window.media.show(visual, data)", arguments: [
                    "visual": parent.visual.webValue,
                    "data": parent.payload as Any? ?? NSNull()
                ], in: nil, in: .page, completionHandler: nil)
            }
            if changedMedia || renderedCue != parent.cue || renderedRef != parent.ref {
                renderedCue = parent.cue; renderedRef = parent.ref
                web.callAsyncJavaScript("window.media.cue(cue)", arguments: ["cue": parent.cue?.webCue(for: parent.ref) ?? ["clear": true]],
                                        in: nil, in: .page, completionHandler: nil)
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
            ready = false; renderedVisual = nil; renderedPayload = nil; renderedActive = nil; renderedCue = nil; renderedRef = nil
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
