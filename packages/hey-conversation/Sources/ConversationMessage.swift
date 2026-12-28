import SwiftUI
import UIKit

struct ConversationMessage: UIViewRepresentable {
    let text: String
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    final class Coordinator {
        var text: String?
        var size: DynamicTypeSize?
    }
    func makeCoordinator() -> Coordinator { Coordinator() }
    func makeUIView(context: Context) -> UITextView {
        let view = UITextView()
        view.isEditable = false
        view.isScrollEnabled = false
        view.backgroundColor = .clear
        view.textContainerInset = .zero
        view.textContainer.lineFragmentPadding = 0
        view.linkTextAttributes = [.foregroundColor: UIColor(ConversationColors.accent), .underlineStyle: NSUnderlineStyle.single.rawValue]
        view.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        return view
    }
    func updateUIView(_ view: UITextView, context: Context) {
        guard context.coordinator.text != text || context.coordinator.size != dynamicTypeSize else { return }
        context.coordinator.text = text
        context.coordinator.size = dynamicTypeSize
        view.attributedText = conversationMarkdown(text, traits: view.traitCollection)
    }
    func sizeThatFits(_ proposal: ProposedViewSize, uiView: UITextView, context: Context) -> CGSize? {
        guard let width = proposal.width else { return nil }
        return uiView.sizeThatFits(CGSize(width: width, height: .greatestFiniteMagnitude))
    }
}

// Use the same Foundation block intents as Hey Code's TranscriptText renderer.
private func conversationMarkdown(_ source: String, traits: UITraitCollection) -> NSAttributedString {
    let paragraph = NSMutableParagraphStyle()
    let metrics = UIFontMetrics(forTextStyle: .body)
    paragraph.lineSpacing = metrics.scaledValue(for: 4, compatibleWith: traits)
    let regular = metrics.scaledFont(for: .systemFont(ofSize: 15), compatibleWith: traits)
    let base: [NSAttributedString.Key: Any] = [
        .font: regular, .foregroundColor: UIColor(ConversationColors.text), .paragraphStyle: paragraph,
    ]
    guard let parsed = try? AttributedString(markdown: source) else {
        return NSAttributedString(string: source, attributes: base)
    }
    let result = NSMutableAttributedString(string: "")
    var previousBlock: Int?, previousList: Int?, previousRow: Int?
    var renderedItems = Set<Int>()
    var style = paragraph
    for run in parsed.runs {
        let components = run.presentationIntent?.components ?? []
        let block = components.first?.identity
        var list: Int?, ordinal: Int?, item: Int?, heading: Int?, tableRow: Int?
        var ordered = false, depth = 0, code = false, quote = false, tableHeader = false
        for component in components {
            switch component.kind {
            case .listItem(let number): if item == nil { ordinal = number; item = component.identity }
            case .orderedList: depth += 1; if list == nil { list = component.identity; ordered = true }
            case .unorderedList: depth += 1; if list == nil { list = component.identity }
            case .header(let level): heading = level
            case .codeBlock: code = true
            case .blockQuote: quote = true
            case .tableHeaderRow: tableRow = component.identity; tableHeader = true
            case .tableRow: tableRow = component.identity
            default: break
            }
        }
        let newBlock = previousBlock != block || result.length == 0
        let newItem = item.map { !renderedItems.contains($0) } ?? false
        if newBlock {
            let sameRow = tableRow != nil && previousRow == tableRow
            if result.length > 0 {
                var separator = result.attributes(at: result.length - 1, effectiveRange: nil)
                if !sameRow {
                    let lastStyle = (separator[.paragraphStyle] as? NSParagraphStyle)?.mutableCopy() as? NSMutableParagraphStyle ?? NSMutableParagraphStyle()
                    lastStyle.paragraphSpacing = metrics.scaledValue(for: heading != nil ? 18 : (list != nil && previousList == list ? 4 : 12), compatibleWith: traits)
                    let lastParagraph = (result.string as NSString).paragraphRange(for: NSRange(location: result.length, length: 0))
                    result.addAttribute(.paragraphStyle, value: lastStyle, range: lastParagraph)
                    separator[.paragraphStyle] = lastStyle
                }
                result.append(NSAttributedString(string: sameRow ? "\t" : "\n", attributes: separator))
            }
            previousBlock = block; previousList = list; previousRow = tableRow
            style = paragraph.mutableCopy() as! NSMutableParagraphStyle
            if list != nil {
                let indent = metrics.scaledValue(for: 20, compatibleWith: traits)
                style.firstLineHeadIndent = CGFloat(max(0, depth - 1)) * indent
                style.headIndent = style.firstLineHeadIndent + indent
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
        let size: CGFloat = heading.map { $0 == 1 ? 24 : ($0 == 2 ? 19 : ($0 == 3 ? 16 : 15)) } ?? (monospaced ? 13 : 15)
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
            renderedItems.insert(item)
            result.append(NSAttributedString(string: ordered ? "\(ordinal).\t" : "•\t", attributes: attributes))
        }
        var text = String(parsed[run.range].characters)
        if code && text.hasSuffix("\n") { text.removeLast() }
        result.append(NSAttributedString(string: text, attributes: attributes))
    }
    return result
}
