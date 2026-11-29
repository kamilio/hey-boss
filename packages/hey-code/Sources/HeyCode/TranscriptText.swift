import AppKit

/// Render only the excerpt retained by the transcript; the row coordinator caches this result.
func transcriptText(_ source: String, kind: String) -> NSAttributedString {
    let paragraph = NSMutableParagraphStyle()
    paragraph.minimumLineHeight = 22.75; paragraph.maximumLineHeight = 22.75
    if kind == "tool" { paragraph.minimumLineHeight = 0; paragraph.maximumLineHeight = 0; paragraph.lineSpacing = 6 }
    var base: [NSAttributedString.Key: Any] = [
        .font: kind == "tool" ? NSFont.monospacedSystemFont(ofSize: 12, weight: .regular) : NSFont.systemFont(ofSize: 14),
        .foregroundColor: kind == "assistant" ? CodeColor.text.withAlphaComponent(0.9) : CodeColor.text,
        .paragraphStyle: paragraph,
    ]
    if kind != "tool" { base[.baselineOffset] = 3 }
    guard kind == "assistant", let parsed = try? AttributedString(markdown: source) else {
        return NSAttributedString(string: source, attributes: base)
    }
    let result = NSMutableAttributedString(string: "")
    let regularFont = NSFont.systemFont(ofSize: 14)
    let boldFont = NSFontManager.shared.convert(regularFont, toHaveTrait: .boldFontMask)
    let codeFont = NSFont.monospacedSystemFont(ofSize: 12, weight: .regular)
    let blockCodeFont = NSFont.monospacedSystemFont(ofSize: 13, weight: .regular)
    var previousBlock: Int?, previousList: Int?, previousRow: Int?, previousItem: Int?
    var style = paragraph
    for run in parsed.runs {
        let components = run.presentationIntent?.components ?? []
        let block = components.first?.identity
        var list: Int?, ordinal: Int?, item: Int?, ordered = false, depth = 0
        var heading: Int?, code = false, quote = false, tableRow: Int?
        for component in components {
            switch component.kind {
            case .listItem(let number): if item == nil { ordinal = number; item = component.identity }
            case .orderedList: depth += 1; if list == nil { list = component.identity; ordered = true }
            case .unorderedList: depth += 1; if list == nil { list = component.identity }
            case .header(let level): heading = level
            case .codeBlock: code = true
            case .blockQuote: quote = true
            case .tableHeaderRow, .tableRow: tableRow = component.identity
            default: break
            }
        }
        let newBlock = previousBlock != block || result.length == 0
        let newItem = item != previousItem
        if newBlock {
            let sameRow = tableRow != nil && previousRow == tableRow
            if result.length > 0 {
                let spacing: CGFloat = heading != nil ? 20 : (list != nil && previousList == list ? 4 : 10.4)
                var separatorAttributes = result.attributes(at: result.length - 1, effectiveRange: nil)
                if !sameRow {
                    let style = (separatorAttributes[.paragraphStyle] as? NSParagraphStyle)?.mutableCopy() as? NSMutableParagraphStyle ?? NSMutableParagraphStyle()
                    style.paragraphSpacing = spacing
                    // Internal newlines in fenced code must keep the code's own leading.
                    let lastParagraph = (result.string as NSString).paragraphRange(for: NSRange(location: result.length, length: 0))
                    result.addAttribute(.paragraphStyle, value: style, range: lastParagraph)
                    separatorAttributes[.paragraphStyle] = style
                }
                result.append(NSAttributedString(string: sameRow ? "\t" : "\n", attributes: separatorAttributes))
            }
            previousBlock = block; previousList = list; previousRow = tableRow; previousItem = item
            style = paragraph.mutableCopy() as! NSMutableParagraphStyle
            if list != nil {
                style.firstLineHeadIndent = CGFloat(max(0, depth - 1)) * 20
                style.headIndent = style.firstLineHeadIndent + 20
                style.tabStops = [NSTextTab(textAlignment: .left, location: style.headIndent)]
            } else if quote { style.headIndent = 12; style.firstLineHeadIndent = 12 }
        }
        let inline = run.inlinePresentationIntent
        let monospaced = code || inline?.contains(.code) == true
        var font = code ? blockCodeFont : (monospaced ? codeFont : (inline?.contains(.stronglyEmphasized) == true ? boldFont : regularFont))
        let headingFont = heading.map { NSFont.systemFont(ofSize: $0 == 1 ? 20 : ($0 == 2 ? 18 : ($0 == 3 ? 16 : 14)), weight: .semibold) }
        if let headingFont { font = monospaced ? NSFont.monospacedSystemFont(ofSize: headingFont.pointSize * 0.85, weight: .semibold) : headingFont }
        if inline?.contains(.emphasized) == true { font = NSFontManager.shared.convert(font, toHaveTrait: .italicFontMask) }
        var attributes = base
        if heading != nil || code {
            let blockFont = headingFont ?? blockCodeFont
            let lineHeight = headingFont.map { $0.pointSize * 1.3 } ?? 17.875
            style.minimumLineHeight = lineHeight; style.maximumLineHeight = lineHeight
            attributes[.baselineOffset] = max(0, (lineHeight - blockFont.ascender + blockFont.descender) / 2)
        }
        attributes[.font] = font; attributes[.paragraphStyle] = style
        if monospaced {
            attributes[.foregroundColor] = CodeColor.text
            if !code { attributes[.backgroundColor] = CodeColor.text.withAlphaComponent(0.1) }
        }
        if quote { attributes[.foregroundColor] = NSColor.secondaryLabelColor }
        if inline?.contains(.strikethrough) == true { attributes[.strikethroughStyle] = NSUnderlineStyle.single.rawValue }
        if let link = run.link { attributes[.link] = link }
        if newBlock && newItem, let ordinal { result.append(NSAttributedString(string: ordered ? "\(ordinal).\t" : "•\t", attributes: attributes)) }
        var text = String(parsed[run.range].characters)
        // Markdown's code-block terminator is structural; interior blank lines are content.
        if code && text.hasSuffix("\n") { text.removeLast() }
        result.append(NSAttributedString(string: text, attributes: attributes))
    }
    return result
}
