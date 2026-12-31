import SwiftUI
import UIKit

private let conversationListMarkerGap = NSAttributedString.Key("ConversationListMarkerGap")

struct ConversationTools: View {
    let tools: [Snapshot.Tool]

    var body: some View {
        let completed = tools.filter { $0.state == "Completed" }
        VStack(alignment: .leading, spacing: 4) {
            if !completed.isEmpty {
                DisclosureGroup {
                    detail(completed.map { [$0.label, $0.detail].filter { !$0.isEmpty }.joined(separator: "\n") }.joined(separator: "\n\n"))
                } label: {
                    Text(completed.count == 1 ? "1 step" : "\(completed.count) steps")
                        .frame(minHeight: 44, alignment: .leading)
                }.foregroundStyle(ConversationColors.muted)
            }
            ForEach(tools.indices, id: \.self) { index in
                if tools[index].state != "Completed" {
                    DisclosureGroup {
                        detail(tools[index].detail)
                    } label: {
                        Text(verbatim: tools[index].label + " · " + tools[index].state)
                            .frame(minHeight: 44, alignment: .leading)
                    }
                }
            }
        }.font(.footnote).tint(ConversationColors.muted)
    }

    private func detail(_ text: String) -> some View {
        Text(verbatim: text).monospaced().textSelection(.enabled)
            .frame(maxWidth: .infinity, alignment: .leading).padding(.bottom, 8)
    }
}

struct ConversationMessage: View {
    let text: String
    var body: some View {
        let blocks = conversationMarkdownBlocks(text)
        VStack(alignment: .leading, spacing: 12) {
            ForEach(blocks.indices, id: \.self) { index in
                switch blocks[index] {
                case .text(let text): ConversationText(text: text)
                case .table(let rows): ConversationTable(rows: rows)
                }
            }
        }
    }
}

enum ConversationMarkdownBlock {
    case text(AttributedString)
    case table([[AttributedString]])
}

func conversationMarkdownBlocks(_ source: String) -> [ConversationMarkdownBlock] {
    guard let parsed = try? AttributedString(markdown: source) else { return [.text(AttributedString(source))] }
    let hasTable = parsed.runs.contains { run in
        (run.presentationIntent?.components ?? []).contains { component in
            if case .table = component.kind { return true }
            return false
        }
    }
    if !hasTable { return parsed.characters.isEmpty ? [] : [.text(parsed)] }
    var blocks: [ConversationMarkdownBlock] = [], text = AttributedString()
    var tableID: Int?, rows: [[AttributedString]] = []
    for run in parsed.runs {
        var id: Int?, columns = 0, row = 0, column = 0
        for component in run.presentationIntent?.components ?? [] {
            switch component.kind {
            case .table(let value): id = component.identity; columns = value.count
            case .tableRow(let value): row = value
            case .tableCell(let value): column = value
            default: break
            }
        }
        if id != tableID {
            if !rows.isEmpty { blocks.append(.table(rows)); rows = [] }
            tableID = id
        }
        let value = AttributedString(parsed[run.range])
        if id != nil {
            if !text.characters.isEmpty { blocks.append(.text(text)); text = AttributedString() }
            while rows.count <= row { rows.append(Array(repeating: AttributedString(), count: columns)) }
            rows[row][column].append(value)
        } else { text.append(value) }
    }
    if !rows.isEmpty { blocks.append(.table(rows)) }
    if !text.characters.isEmpty { blocks.append(.text(text)) }
    return blocks
}

private struct ConversationTable: View {
    let rows: [[AttributedString]]
    @ScaledMetric(relativeTo: .body) private var minimumColumnWidth = 160.0
    @State private var availableWidth = 0.0
    private var columnWidth: Double {
        let width = availableWidth > 0 ? availableWidth : minimumColumnWidth
        return min(width, max(minimumColumnWidth, width / Double(rows.first?.count ?? 1)))
    }
    var body: some View {
        ScrollView(.horizontal) {
            VStack(alignment: .leading, spacing: 0) {
                ForEach(rows.indices, id: \.self) { row in
                    HStack(alignment: .top, spacing: 0) {
                        ForEach(rows[row].indices, id: \.self) { column in
                            ConversationTableText(text: rows[row][column])
                                .frame(width: max(1, columnWidth - 24), alignment: .leading)
                                .padding(12).frame(maxHeight: .infinity, alignment: .topLeading)
                                .background(row == 0 ? ConversationColors.accentSoft : .clear)
                                .overlay { Rectangle().strokeBorder(ConversationColors.line, lineWidth: 0.5) }
                        }
                    }.fixedSize(horizontal: false, vertical: true)
                }
            }
        }.fixedSize(horizontal: false, vertical: true)
            .onGeometryChange(for: Double.self) { $0.size.width } action: { availableWidth = $0 }
            .accessibilityIdentifier("messageTable")
    }
}

private struct ConversationTableText: View {
    let text: AttributedString
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    var body: some View {
        let traits = UITraitCollection(preferredContentSizeCategory: UIContentSizeCategory(dynamicTypeSize))
        let rendered = conversationMarkdown(text, traits: traits)
        let paragraph = rendered.length > 0 ? rendered.attribute(.paragraphStyle, at: 0, effectiveRange: nil) as? NSParagraphStyle : nil
        let alignment: TextAlignment = paragraph?.alignment == .center ? .center : (paragraph?.alignment == .right ? .trailing : .leading)
        var formatted = AttributedString(rendered)
        let links = formatted.runs.filter { $0.link != nil }.map(\.range)
        for range in links {
            formatted[range].foregroundColor = ConversationColors.accent
            formatted[range].underlineStyle = Text.LineStyle(pattern: .solid)
        }
        return Text(formatted).textSelection(.enabled)
            .lineSpacing(paragraph?.lineSpacing ?? 4)
            .multilineTextAlignment(alignment)
            .frame(maxWidth: .infinity, alignment: alignment == .center ? .center : (alignment == .trailing ? .trailing : .leading))
    }
}

private struct ConversationText: UIViewRepresentable {
    let text: AttributedString
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    final class Coordinator {
        var text: AttributedString?
        var size: DynamicTypeSize?
        var measuredSize: CGSize?
    }
    final class TextView: UITextView {
        var listParagraphs: [(range: NSRange, style: NSParagraphStyle, gap: CGFloat)] = []
        var paragraphWidth: CGFloat?
        var indentationScale: CGFloat = 1

        override func layoutSubviews() {
            if bounds.width > 0 { updateParagraphWidth(bounds.width) }
            super.layoutSubviews()
        }
        func updateParagraphWidth(_ width: CGFloat) {
            guard paragraphWidth != width else { return }
            let previousWidth = paragraphWidth ?? width
            paragraphWidth = width
            // Reserve half the line for reading; oversized markers get their own line.
            let scale = listParagraphs.reduce(CGFloat(1)) { scale, paragraph in
                let nesting = paragraph.style.headIndent - paragraph.gap
                guard nesting > 0 else { return scale }
                let available = paragraph.gap > width / 2 ? min(width / 2, max(0, width - paragraph.gap)) : max(0, width / 2 - paragraph.gap)
                return min(scale, available / nesting)
            }
            if scale != indentationScale || listParagraphs.contains(where: { $0.gap > min(width, previousWidth) / 2 }) {
                indentationScale = scale
                textStorage.beginEditing()
                for (range, original, gap) in listParagraphs {
                    let style = original.mutableCopy() as! NSMutableParagraphStyle
                    let separateMarker = gap > width / 2
                    let nesting = (original.headIndent - gap) * scale
                    style.headIndent = nesting + (separateMarker ? 0 : gap)
                    style.firstLineHeadIndent = separateMarker ? nesting : style.headIndent - (original.headIndent - original.firstLineHeadIndent)
                    style.tabStops = original.tabStops.map { NSTextTab(textAlignment: $0.alignment, location: separateMarker ? width : style.headIndent, options: $0.options) }
                    textStorage.addAttribute(.paragraphStyle, value: style, range: range)
                }
                textStorage.endEditing()
            }
        }
    }
    func makeCoordinator() -> Coordinator { Coordinator() }
    func makeUIView(context: Context) -> TextView {
        let view = TextView()
        view.isEditable = false
        view.isScrollEnabled = false
        view.backgroundColor = .clear
        view.textContainerInset = .zero
        view.textContainer.lineFragmentPadding = 0
        view.linkTextAttributes = [.foregroundColor: UIColor(ConversationColors.accent), .underlineStyle: NSUnderlineStyle.single.rawValue]
        view.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        return view
    }
    func updateUIView(_ view: TextView, context: Context) {
        guard context.coordinator.text != text || context.coordinator.size != dynamicTypeSize else { return }
        context.coordinator.text = text
        context.coordinator.size = dynamicTypeSize
        let selection = view.selectedRange
        let previous = view.text ?? ""
        let rendered = conversationMarkdown(text, traits: view.traitCollection)
        view.listParagraphs = []
        view.paragraphWidth = nil
        context.coordinator.measuredSize = nil
        view.indentationScale = 1
        rendered.enumerateAttributes(in: NSRange(location: 0, length: rendered.length)) { attributes, range, _ in
            if let style = attributes[.paragraphStyle] as? NSParagraphStyle,
               let gap = attributes[conversationListMarkerGap] as? CGFloat {
                view.listParagraphs.append((range, style, gap))
            }
        }
        let count = previous.utf16.count
        if selection.length > 0, selection.location <= count, selection.length <= count - selection.location,
           rendered.string.utf16.starts(with: previous.utf16.prefix(NSMaxRange(selection))) {
            // Table recognition can move the suffix into another block. Keep the
            // selected prefix in place, including its native selection menu.
            let retained = rendered.string.utf16.starts(with: previous.utf16) ? count : NSMaxRange(selection)
            view.textStorage.beginEditing()
            rendered.enumerateAttributes(in: NSRange(location: 0, length: retained)) { attributes, range, _ in
                view.textStorage.setAttributes(attributes, range: range)
            }
            if retained < count || retained < rendered.length {
                view.textStorage.replaceCharacters(in: NSRange(location: retained, length: count - retained),
                    with: rendered.attributedSubstring(from: NSRange(location: retained, length: rendered.length - retained)))
            }
            view.textStorage.endEditing()
            if view.selectedRange != selection { view.selectedRange = selection }
        } else { view.attributedText = rendered }
    }
    func sizeThatFits(_ proposal: ProposedViewSize, uiView: TextView, context: Context) -> CGSize? {
        guard let width = proposal.width else { return nil }
        let coordinator = context.coordinator
        uiView.updateParagraphWidth(width)
        if let size = coordinator.measuredSize, size.width == width { return size }
        let size = uiView.sizeThatFits(CGSize(width: width, height: .greatestFiniteMagnitude))
        let measured = CGSize(width: width, height: size.height)
        coordinator.measuredSize = measured
        return measured
    }
}

// Use the same Foundation block intents as Hey Code's TranscriptText renderer.
func conversationMarkdown(_ parsed: AttributedString, traits: UITraitCollection) -> NSAttributedString {
    let paragraph = NSMutableParagraphStyle()
    let metrics = UIFontMetrics(forTextStyle: .body)
    paragraph.lineSpacing = metrics.scaledValue(for: 4, compatibleWith: traits)
    let regular = metrics.scaledFont(for: .systemFont(ofSize: 16), compatibleWith: traits)
    let base: [NSAttributedString.Key: Any] = [
        .font: regular, .foregroundColor: UIColor(ConversationColors.text), .paragraphStyle: paragraph,
    ]
    let result = NSMutableAttributedString(string: "")
    var previousBlock: Int?, previousList: Int?
    var renderedItems: [Int: CGFloat] = [:]
    var style = paragraph
    for run in parsed.runs {
        var text = String(parsed[run.range].characters)
        if run.inlinePresentationIntent?.contains(.inlineHTML) == true,
           text.range(of: #"^(?:</?pronounce\s*>)+$"#, options: [.regularExpression, .caseInsensitive]) != nil { continue }
        let components = run.presentationIntent?.components ?? []
        let block = components.first?.identity
        var list: Int?, ordinal: Int?, item: Int?, heading: Int?, column: Int?
        var columns: [PresentationIntent.TableColumn] = []
        var ordered = false, depth = 0, code = false, quote = false, tableHeader = false
        for component in components {
            switch component.kind {
            case .listItem(let number): if item == nil { ordinal = number; item = component.identity }
            case .orderedList: depth += 1; if list == nil { list = component.identity; ordered = true }
            case .unorderedList: depth += 1; if list == nil { list = component.identity }
            case .header(let level): heading = level
            case .codeBlock: code = true
            case .blockQuote: quote = true
            case .tableHeaderRow: tableHeader = true
            case .tableCell(let value): column = value
            case .table(let value): columns = value
            default: break
            }
        }
        let newBlock = previousBlock != block || result.length == 0
        let newItem = item.map { renderedItems[$0] == nil } ?? false
        if newBlock {
            if result.length > 0 {
                var separator = result.attributes(at: result.length - 1, effectiveRange: nil)
                let lastStyle = (separator[.paragraphStyle] as? NSParagraphStyle)?.mutableCopy() as? NSMutableParagraphStyle ?? NSMutableParagraphStyle()
                lastStyle.paragraphSpacing = metrics.scaledValue(for: heading != nil ? 18 : (list != nil && previousList == list ? 4 : 12), compatibleWith: traits)
                let lastParagraph = (result.string as NSString).paragraphRange(for: NSRange(location: result.length, length: 0))
                result.addAttribute(.paragraphStyle, value: lastStyle, range: lastParagraph)
                separator[.paragraphStyle] = lastStyle
                result.append(NSAttributedString(string: "\n", attributes: separator))
            }
            previousBlock = block; previousList = list
            style = paragraph.mutableCopy() as! NSMutableParagraphStyle
            if let column, columns.indices.contains(column) {
                switch columns[column].alignment {
                case .left: style.alignment = .left
                case .center: style.alignment = .center
                case .right: style.alignment = .right
                @unknown default: style.alignment = .natural
                }
            }
            if list != nil {
                let indent = metrics.scaledValue(for: 20, compatibleWith: traits)
                style.firstLineHeadIndent = CGFloat(max(0, depth - 1)) * indent
                style.headIndent = style.firstLineHeadIndent + (item.flatMap { renderedItems[$0] } ?? indent)
                style.tabStops = [NSTextTab(textAlignment: .left, location: style.headIndent)]
                // A second paragraph within one list item has no repeated marker.
                if !newItem { style.firstLineHeadIndent = style.headIndent }
            } else if quote {
                style.headIndent = 12; style.firstLineHeadIndent = 12
            }
        }
        let inline = run.inlinePresentationIntent
        let monospaced = code || inline?.contains(.code) == true
        let weight: UIFont.Weight = heading != nil || tableHeader || inline?.contains(.stronglyEmphasized) == true ? .semibold : .regular
        let size: CGFloat = heading.map { $0 == 1 ? 24 : ($0 == 2 ? 19 : 16) } ?? (monospaced ? 13 : 16)
        var font = monospaced ? UIFont.monospacedSystemFont(ofSize: size, weight: weight) : UIFont.systemFont(ofSize: size, weight: weight)
        if inline?.contains(.emphasized) == true,
           let descriptor = font.fontDescriptor.withSymbolicTraits(font.fontDescriptor.symbolicTraits.union(.traitItalic)) {
            font = UIFont(descriptor: descriptor, size: size)
        }
        var attributes = base
        attributes[.font] = metrics.scaledFont(for: font, compatibleWith: traits)
        attributes[.paragraphStyle] = style
        if monospaced { attributes[.backgroundColor] = UIColor(ConversationColors.accentSoft) }
        if quote { attributes[.foregroundColor] = UIColor(ConversationColors.muted) }
        if inline?.contains(.strikethrough) == true { attributes[.strikethroughStyle] = NSUnderlineStyle.single.rawValue }
        if let link = run.link { attributes[.link] = link }
        if newBlock && newItem, let ordinal, let item {
            let marker = ordered ? "\(ordinal)." : "•"
            if ordered {
                let font = attributes[.font] as! UIFont
                let gap = max(metrics.scaledValue(for: 20, compatibleWith: traits), ceil(((marker + " ") as NSString).size(withAttributes: [.font: font]).width))
                style.headIndent = style.firstLineHeadIndent + gap
                style.tabStops = [NSTextTab(textAlignment: .left, location: style.headIndent)]
            }
            let gap = style.headIndent - style.firstLineHeadIndent
            renderedItems[item] = gap
            attributes[conversationListMarkerGap] = gap
            var markerAttributes = attributes
            markerAttributes.removeValue(forKey: .link)
            result.append(NSAttributedString(string: marker + "\t", attributes: markerAttributes))
        } else if let item, let gap = renderedItems[item] {
            attributes[conversationListMarkerGap] = gap
        }
        if code && text.hasSuffix("\n") { text.removeLast() }
        result.append(NSAttributedString(string: text, attributes: attributes))
    }
    return result
}
