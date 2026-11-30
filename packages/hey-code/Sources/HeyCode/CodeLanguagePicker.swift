import AppKit

struct CodeLanguage: Equatable {
    let id: String
    let label: String
    let icon: String
    let light: UInt32
    let dark: UInt32

    static let catalog = [
        CodeLanguage(id: "", label: "Plain text", icon: "text", light: 0x84848a, dark: 0xadadb1),
        CodeLanguage(id: "asm", label: "Assembly", icon: "default", light: 0x84848a, dark: 0xadadb1),
        CodeLanguage(id: "bash", label: "Bash", icon: "bash", light: 0x199f43, dark: 0x5ecc71),
        CodeLanguage(id: "c", label: "C", icon: "c", light: 0x1a85d4, dark: 0x69b1ff),
        CodeLanguage(id: "cpp", label: "C++", icon: "cpp", light: 0x1a85d4, dark: 0x69b1ff),
        CodeLanguage(id: "csharp", label: "C#", icon: "csharp", light: 0x693acf, dark: 0x9d6afb),
        CodeLanguage(id: "css", label: "CSS", icon: "css", light: 0x693acf, dark: 0x9d6afb),
        CodeLanguage(id: "dart", label: "Dart", icon: "dart", light: 0x1ca1c7, dark: 0x68cdf2),
        CodeLanguage(id: "diff", label: "Diff", icon: "diff", light: 0x199f43, dark: 0x5ecc71),
        CodeLanguage(id: "dockerfile", label: "Dockerfile", icon: "docker", light: 0x1a85d4, dark: 0x69b1ff),
        CodeLanguage(id: "elixir", label: "Elixir", icon: "elixir", light: 0xa631be, dark: 0xd568ea),
        CodeLanguage(id: "go", label: "Go", icon: "go", light: 0x1ca1c7, dark: 0x68cdf2),
        CodeLanguage(id: "graphql", label: "GraphQL", icon: "graphql", light: 0xd32a61, dark: 0xff678d),
        CodeLanguage(id: "haskell", label: "Haskell", icon: "haskell", light: 0x693acf, dark: 0x9d6afb),
        CodeLanguage(id: "html", label: "HTML", icon: "html", light: 0xd47628, dark: 0xffa359),
        CodeLanguage(id: "java", label: "Java", icon: "java", light: 0xd47628, dark: 0xffa359),
        CodeLanguage(id: "javascript", label: "JavaScript", icon: "javascript", light: 0xd5a910, dark: 0xffd452),
        CodeLanguage(id: "json", label: "JSON", icon: "json", light: 0xd47628, dark: 0xffa359),
        CodeLanguage(id: "jsx", label: "JSX", icon: "react", light: 0x1ca1c7, dark: 0x68cdf2),
        CodeLanguage(id: "kotlin", label: "Kotlin", icon: "kotlin", light: 0x693acf, dark: 0x9d6afb),
        CodeLanguage(id: "lua", label: "Lua", icon: "lua", light: 0x1a85d4, dark: 0x69b1ff),
        CodeLanguage(id: "markdown", label: "Markdown", icon: "markdown", light: 0x199f43, dark: 0x5ecc71),
        CodeLanguage(id: "php", label: "PHP", icon: "php", light: 0x693acf, dark: 0x9d6afb),
        CodeLanguage(id: "powershell", label: "PowerShell", icon: "powershell", light: 0x1a85d4, dark: 0x69b1ff),
        CodeLanguage(id: "python", label: "Python", icon: "python", light: 0x1a85d4, dark: 0x69b1ff),
        CodeLanguage(id: "r", label: "R", icon: "r", light: 0x1a85d4, dark: 0x69b1ff),
        CodeLanguage(id: "ruby", label: "Ruby", icon: "ruby", light: 0xd52c36, dark: 0xff6762),
        CodeLanguage(id: "rust", label: "Rust", icon: "rust", light: 0xd47628, dark: 0xffa359),
        CodeLanguage(id: "scala", label: "Scala", icon: "scala", light: 0xd52c36, dark: 0xff6762),
        CodeLanguage(id: "scss", label: "SCSS", icon: "sass", light: 0xd32a61, dark: 0xff678d),
        CodeLanguage(id: "sql", label: "SQL", icon: "database", light: 0xa631be, dark: 0xd568ea),
        CodeLanguage(id: "svelte", label: "Svelte", icon: "svelte", light: 0xd52c36, dark: 0xff6762),
        CodeLanguage(id: "swift", label: "Swift", icon: "swift", light: 0xd47628, dark: 0xffa359),
        CodeLanguage(id: "systemverilog", label: "SystemVerilog", icon: "default", light: 0x84848a, dark: 0xadadb1),
        CodeLanguage(id: "toml", label: "TOML", icon: "toml", light: 0x84848a, dark: 0xadadb1),
        CodeLanguage(id: "tsx", label: "TSX", icon: "react", light: 0x1ca1c7, dark: 0x68cdf2),
        CodeLanguage(id: "typescript", label: "TypeScript", icon: "typescript", light: 0x1a85d4, dark: 0x69b1ff),
        CodeLanguage(id: "verilog", label: "Verilog", icon: "default", light: 0x84848a, dark: 0xadadb1),
        CodeLanguage(id: "vhdl", label: "VHDL", icon: "default", light: 0x84848a, dark: 0xadadb1),
        CodeLanguage(id: "vue", label: "Vue", icon: "vue", light: 0x199f43, dark: 0x5ecc71),
        CodeLanguage(id: "xml", label: "XML", icon: "xml", light: 0xd47628, dark: 0xffa359),
        CodeLanguage(id: "yaml", label: "YAML", icon: "yml", light: 0xd52c36, dark: 0xff6762),
        CodeLanguage(id: "zig", label: "Zig", icon: "zig", light: 0xd47628, dark: 0xffa359),
    ]
    private static let aliases = [
        "assembly": "asm",
        "cs": "csharp",
        "c++": "cpp",
        "js": "javascript",
        "md": "markdown",
        "plaintext": "",
        "py": "python",
        "rb": "ruby",
        "rs": "rust",
        "s": "asm",
        "sh": "bash",
        "shell": "bash",
        "sv": "systemverilog",
        "system-verilog": "systemverilog",
        "text": "",
        "ts": "typescript",
        "txt": "",
        "yml": "yaml",
    ]

    // ECMAScript whitespace, shared with the reference lexer request path.
    static let whitespace = CharacterSet(charactersIn: "\u{0009}\u{000A}\u{000B}\u{000C}\u{000D}\u{0020}\u{00A0}\u{1680}\u{2000}\u{2001}\u{2002}\u{2003}\u{2004}\u{2005}\u{2006}\u{2007}\u{2008}\u{2009}\u{200A}\u{2028}\u{2029}\u{202F}\u{205F}\u{3000}\u{FEFF}")
    private static func tokenRange(in source: NSString) -> NSRange {
        let start = source.rangeOfCharacter(from: whitespace.inverted).location
        guard start != NSNotFound else { return NSRange(location: source.length, length: 0) }
        let separator = source.rangeOfCharacter(from: whitespace, options: [], range: NSRange(location: start, length: source.length - start)).location
        return NSRange(location: start, length: (separator == NSNotFound ? source.length : separator) - start)
    }
    static func token(in rawInfo: String) -> String {
        let source = rawInfo as NSString
        return source.substring(with: tokenRange(in: source))
    }
    static func current(_ rawInfo: String) -> CodeLanguage {
        let token = token(in: rawInfo), key = token.lowercased()
        let canonical = aliases[key] ?? key
        return catalog.first { $0.id == canonical }
            ?? CodeLanguageIcons.unlisted(token)
    }
    static func choices(rawInfo: String, query: String) -> [CodeLanguage] {
        let selected = current(rawInfo)
        let entries = catalog.contains(where: { $0.id == selected.id }) ? catalog : [selected] + catalog
        let query = query.trimmingCharacters(in: whitespace).lowercased()
        return query.isEmpty ? entries : entries.filter { $0.label.lowercased().contains(query) || $0.id.contains(query) }
    }
    static func replacingInfo(_ rawInfo: String, with id: String) -> String? {
        guard current(rawInfo).id != id else { return nil }
        let source = rawInfo as NSString, token = tokenRange(in: source)
        if !id.isEmpty { return source.replacingCharacters(in: token, with: id) }
        let suffix = source.substring(from: NSMaxRange(token))
        return suffix.trimmingCharacters(in: whitespace).isEmpty ? "" : source.replacingCharacters(in: token, with: "text")
    }
    var color: NSColor {
        NSColor(name: nil) { appearance in
            let rgb = appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua ? dark : light
            return NSColor(srgbRed: CGFloat((rgb >> 16) & 255) / 255, green: CGFloat((rgb >> 8) & 255) / 255,
                           blue: CGFloat(rgb & 255) / 255, alpha: 1)
        }
    }
    @MainActor private static var images: [String: NSImage] = [:]
    @MainActor func image(for appearance: NSAppearance) -> NSImage {
        let multicolor = icon == "pnpm"
        let name = icon + (multicolor ? (appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua ? "-dark" : "-light") : "")
        if let image = Self.images[name] { return image }
        let image = NSImage(contentsOf: CodeIcon.resources.url(forResource: "code-language-" + name, withExtension: "pdf")!)!
        image.size = NSSize(width: 14, height: 14); image.isTemplate = !multicolor
        Self.images[name] = image
        return image
    }
}

final class CodeLanguageButton: NSButton {
    var rawInfo = "" {
        didSet { guard !(oldValue as NSString).isEqual(to: rawInfo) else { return }; closePicker(); refresh() }
    }
    var choose: ((String) -> Void)?
    override var isEnabled: Bool {
        didSet { if !isEnabled { closePicker() }; alphaValue = isEnabled ? 1 : 0.64 }
    }
    private let glyph = NSImageView(), label = LanguageLabel(labelWithString: "")
    private var panel: ProjectPopover.Panel?
    private var monitor: Any?
    private var tracking: NSTrackingArea?
    private var hovered = false
    private var contentWidth: CGFloat = 44
    private var labelHeight: CGFloat = 0
    override var isFlipped: Bool { true }
    override var intrinsicContentSize: NSSize {
        NSSize(width: contentWidth, height: 24)
    }

    override init(frame: NSRect) {
        super.init(frame: frame)
        isBordered = false; title = ""; focusRingType = .exterior
        setButtonType(.momentaryChange); target = self; action = #selector(togglePicker)
        glyph.imageScaling = .scaleProportionallyUpOrDown
        label.font = .systemFont(ofSize: 12, weight: .medium); label.lineBreakMode = .byTruncatingTail
        label.maximumNumberOfLines = 1
        addSubview(glyph); addSubview(label)
        glyph.setAccessibilityElement(false); label.setAccessibilityElement(false)
        setAccessibilityIdentifier("code-language-button")
        refresh()
    }
    required init?(coder: NSCoder) { fatalError() }
    private func refresh() {
        let language = CodeLanguage.current(rawInfo)
        glyph.image = language.image(for: effectiveAppearance); glyph.contentTintColor = glyph.image?.isTemplate == true ? language.color : nil
        label.stringValue = language.label
        contentWidth = 44 + min(160, (language.label as NSString).size(withAttributes: [.font: label.font!]).width)
        labelHeight = label.alignmentRect(forFrame: NSRect(origin: .zero, size: label.intrinsicContentSize)).height
        setAccessibilityLabel("Code language: " + language.label)
        invalidateIntrinsicContentSize(); needsLayout = true; needsDisplay = true
    }
    override func layout() {
        super.layout()
        glyph.frame = NSRect(x: 6, y: 5, width: 14, height: 14)
        label.frame = label.frame(forAlignmentRect: NSRect(x: 22, y: (24 - labelHeight) / 2, width: max(0, bounds.width - 44), height: labelHeight))
        positionPicker()
    }
    override func draw(_ dirtyRect: NSRect) {
        let active = isEnabled && (hovered || panel != nil || isHighlighted)
        if active { CodeColor.sidebarControlHover.setFill(); NSBezierPath(roundedRect: bounds, xRadius: 8, yRadius: 8).fill() }
        label.textColor = active ? CodeColor.text : CodeColor.mutedText
        (active ? CodeColor.text : CodeColor.mutedText).withAlphaComponent(0.6).setStroke()
        let x = bounds.width - 20
        let path = NSBezierPath(); path.move(to: NSPoint(x: x + 3.5, y: 10.25))
        path.line(to: NSPoint(x: x + 7, y: 13.75)); path.line(to: NSPoint(x: x + 10.5, y: 10.25))
        path.lineWidth = 14 / 12; path.lineCapStyle = .round; path.lineJoinStyle = .round; path.stroke()
    }
    override func hitTest(_ point: NSPoint) -> NSView? { super.hitTest(point) == nil ? nil : self }
    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let tracking { removeTrackingArea(tracking) }
        let tracking = NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect], owner: self)
        addTrackingArea(tracking); self.tracking = tracking
    }
    override func mouseEntered(with event: NSEvent) { hovered = true; needsDisplay = true }
    override func mouseExited(with event: NSEvent) { hovered = false; needsDisplay = true }
    override func keyDown(with event: NSEvent) {
        if event.keyCode == 48, event.modifierFlags.intersection([.command, .control, .option, .shift]).isEmpty,
           let panel, let content = panel.contentView as? CodeLanguagePicker {
            panel.makeKey(); content.focusSearch(); return
        }
        if [125, 126].contains(event.keyCode), event.modifierFlags.intersection([.command, .control, .option, .shift]).isEmpty {
            showPicker(); return
        }
        super.keyDown(with: event)
    }
    override func resignFirstResponder() -> Bool {
        let accepted = super.resignFirstResponder()
        if accepted, window?.isKeyWindow == true { closePicker() }
        return accepted
    }
    override func viewDidMoveToWindow() { super.viewDidMoveToWindow(); if window == nil { closePicker() } }
    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance(); panel?.appearance = effectiveAppearance; refresh()
    }
    @objc private func togglePicker() { if panel == nil { showPicker() } else { closePicker() } }
    private func showPicker() {
        guard isEnabled, panel == nil, let window else { return }
        let panel = LanguagePanel(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        panel.isReleasedWhenClosed = false; panel.isOpaque = false; panel.backgroundColor = .clear
        panel.hasShadow = true; panel.hidesOnDeactivate = false; panel.animationBehavior = .none; panel.appearance = effectiveAppearance
        panel.dismiss = { [weak self] keyboard in
            guard let self else { return }
            // The trigger belongs to the popup's focus region, as in T3's nonmodal combobox.
            if !keyboard, self.window?.isKeyWindow == true, self.window?.firstResponder === self { return }
            self.dismissPicker(restoreFocus: keyboard)
        }
        let content = CodeLanguagePicker(rawInfo: rawInfo)
        content.traverse = { [weak self] backward in
            guard let self, let parent = self.window else { return }
            if !backward { self.closePicker() }
            parent.makeKey()
            if backward { parent.makeFirstResponder(self) }
            else { parent.selectKeyView(following: self) }
        }
        content.choose = { [weak self] id in
            guard let self else { return }
            let info = CodeLanguage.replacingInfo(self.rawInfo, with: id)
            self.dismissPicker(restoreFocus: true)
            if let info { self.choose?(info) }
        }
        content.resultsChanged = { [weak self, weak content] in self?.positionPicker(); content?.scrollSelectionIntoView() }
        panel.contentView = content; self.panel = panel
        window.addChildWindow(panel, ordered: .above)
        positionPicker(); content.scrollSelectionIntoView()
        panel.makeKeyAndOrderFront(nil); panel.makeFirstResponder(content.search)
        needsDisplay = true
        monitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown, .otherMouseDown]) { [weak self] event in
            guard let self, let panel = self.panel, event.window !== panel else { return event }
            if event.window === self.window, self.bounds.contains(self.convert(event.locationInWindow, from: nil)) { return event }
            self.closePicker()
            if event.window === self.window { self.window?.makeKey() }
            return event
        }
        NotificationCenter.default.addObserver(self, selector: #selector(positionPicker), name: NSWindow.didMoveNotification, object: window)
        NotificationCenter.default.addObserver(self, selector: #selector(positionPicker), name: NSWindow.didResizeNotification, object: window)
        NotificationCenter.default.addObserver(self, selector: #selector(closePicker), name: NSWindow.willCloseNotification, object: window)
        NotificationCenter.default.addObserver(self, selector: #selector(parentResignedKey), name: NSWindow.didResignKeyNotification, object: window)
        NotificationCenter.default.addObserver(self, selector: #selector(closePicker), name: NSApplication.didResignActiveNotification, object: NSApp)
    }
    @objc private func parentResignedKey() {
        DispatchQueue.main.async { [weak self] in
            guard let self, let panel = self.panel, !panel.isKeyWindow, self.window?.isKeyWindow != true else { return }
            self.closePicker()
        }
    }
    @objc private func positionPicker() {
        guard let window, let panel, let content = panel.contentView as? CodeLanguagePicker else { return }
        let anchor = window.convertToScreen(convert(bounds, to: nil))
        guard let screen = NSScreen.screens.first(where: { $0.frame.contains(NSPoint(x: anchor.midX, y: anchor.midY)) }) ?? window.screen else { return }
        let limit = screen.visibleFrame.insetBy(dx: 8, dy: 8)
        let below = max(0, anchor.minY - 4 - limit.minY), above = max(0, limit.maxY - anchor.maxY - 4)
        let size = NSSize(width: min(224, limit.width), height: min(content.preferredHeight, 368, max(below, above)))
        let x = min(max(anchor.minX, limit.minX), limit.maxX - size.width)
        let y = below >= size.height ? anchor.minY - 4 - size.height : min(anchor.maxY + 4, limit.maxY - size.height)
        let frame = NSRect(origin: NSPoint(x: x, y: max(limit.minY, y)), size: size)
        if panel.frame != frame { panel.setFrame(frame, display: true); panel.invalidateShadow() }
    }
    @objc func closePicker() { dismissPicker(restoreFocus: false) }
    private func dismissPicker(restoreFocus: Bool) {
        guard let panel else { return }
        self.panel = nil; panel.dismiss = nil
        if let monitor { NSEvent.removeMonitor(monitor); self.monitor = nil }
        NotificationCenter.default.removeObserver(self)
        let parent = panel.parent; parent?.removeChildWindow(panel); panel.close()
        if restoreFocus, parent?.attachedSheet == nil { parent?.makeKey(); parent?.makeFirstResponder(self) }
        needsDisplay = true
    }
    deinit { if let monitor { NSEvent.removeMonitor(monitor) } }
}

private final class LanguagePanel: ProjectPopover.Panel {
    private func navigate(_ event: NSEvent) -> Bool {
        guard event.type == .keyDown, [125, 126].contains(event.keyCode),
              let editor = firstResponder as? NSTextView, !editor.hasMarkedText() else { return false }
        editor.doCommand(by: event.keyCode == 125 ? #selector(NSResponder.moveDown(_:)) : #selector(NSResponder.moveUp(_:)))
        return true
    }
    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if navigate(event) { return true }
        if [36, 76].contains(event.keyCode), event.modifierFlags.contains(.command) { return true }
        return super.performKeyEquivalent(with: event)
    }
    override func sendEvent(_ event: NSEvent) {
        if navigate(event) { return }
        if event.type == .keyDown, let editor = firstResponder as? NSTextView, !editor.hasMarkedText() {
            let modifiers = event.modifierFlags.intersection([.command, .control, .option, .shift])
            if [36, 76].contains(event.keyCode), !modifiers.isEmpty { return }
            if event.keyCode == 48, modifiers.isEmpty || modifiers == .shift {
                editor.doCommand(by: modifiers == .shift ? #selector(NSResponder.insertBacktab(_:)) : #selector(NSResponder.insertTab(_:)))
                return
            }
        }
        super.sendEvent(event)
    }
}

private final class CodeLanguagePicker: NSView, NSTextFieldDelegate, NSTableViewDataSource, NSTableViewDelegate {
    let search = NSTextField()
    var choose: ((String) -> Void)?
    var resultsChanged: (() -> Void)?
    var traverse: ((Bool) -> Void)?
    private var searchSelection = NSRange(location: 0, length: 0)
    private let rawInfo: String, selected: String
    private var choices: [CodeLanguage]
    private let scroll = CodeScrollView(), table = LanguageTable(), searchIcon = NSImageView()
    private let empty = LanguageLabel(labelWithString: "No matching languages.")
    var preferredHeight: CGFloat { 43 + 8 + (choices.isEmpty ? 36 : CGFloat(choices.count) * 28) }
    override var isFlipped: Bool { true }
    init(rawInfo: String) {
        self.rawInfo = rawInfo; selected = CodeLanguage.current(rawInfo).id
        choices = CodeLanguage.choices(rawInfo: rawInfo, query: "")
        super.init(frame: .zero)
        wantsLayer = true; layer?.cornerRadius = 8; layer?.masksToBounds = true
        let cell = SearchTextFieldCell(textCell: "")
        cell.markedTextChanged = { [weak self] in self?.filter($0) }; search.cell = cell
        search.isEditable = true; search.isSelectable = true; search.isBordered = false; search.isBezeled = false
        search.drawsBackground = false; search.focusRingType = .none; search.usesSingleLineMode = true
        search.font = .systemFont(ofSize: 14); search.textColor = CodeColor.text
        search.placeholderAttributedString = NSAttributedString(string: "Search languages", attributes: [.font: NSFont.systemFont(ofSize: 14), .foregroundColor: CodeColor.mutedText])
        search.delegate = self; search.setAccessibilityLabel("Search languages"); search.setAccessibilityIdentifier("code-language-search")
        searchIcon.image = CodeIcon.search; searchIcon.contentTintColor = CodeColor.mutedText.withAlphaComponent(0.55)
        searchIcon.imageScaling = .scaleProportionallyUpOrDown; searchIcon.setAccessibilityElement(false)
        scroll.drawsBackground = false; scroll.hasVerticalScroller = true; scroll.autohidesScrollers = true
        scroll.scrollerStyle = .overlay; scroll.verticalScroller = CodeScroller(); scroll.automaticallyAdjustsContentInsets = false
        scroll.contentInsets = NSEdgeInsets(top: 4, left: 4, bottom: 4, right: 4)
        table.headerView = nil; table.style = .plain; table.backgroundColor = .clear
        table.rowHeight = 28; table.usesAutomaticRowHeights = false; table.intercellSpacing = .zero
        table.columnAutoresizingStyle = .lastColumnOnlyAutoresizingStyle
        table.allowsMultipleSelection = false; table.allowsEmptySelection = true; table.focusRingType = .none
        let column = NSTableColumn(identifier: .init("language")); column.resizingMask = .autoresizingMask; table.addTableColumn(column)
        table.dataSource = self; table.delegate = self
        table.activate = { [weak self] in self?.activate($0) }
        scroll.documentView = table
        empty.font = .systemFont(ofSize: 14); empty.textColor = CodeColor.mutedText; empty.alignment = .center; empty.isHidden = true
        addSubview(search); addSubview(searchIcon); addSubview(scroll); addSubview(empty)
        table.reloadData(); highlight(choices.firstIndex { $0.id == selected } ?? 0)
    }
    required init?(coder: NSCoder) { fatalError() }
    override func layout() {
        super.layout()
        search.frame = NSRect(x: 32, y: 9, width: max(0, bounds.width - 44), height: 26)
        searchIcon.frame = NSRect(x: 12, y: 15, width: 16, height: 16)
        scroll.frame = NSRect(x: 0, y: 43, width: bounds.width, height: max(0, bounds.height - 43))
        empty.frame = NSRect(x: 8, y: 55, width: max(0, bounds.width - 16), height: 20)
    }
    override func draw(_ dirtyRect: NSRect) {
        CodeColor.popover.setFill(); NSBezierPath(roundedRect: bounds, xRadius: 8, yRadius: 8).fill()
        CodeColor.pickerBorder.setStroke(); let border = NSBezierPath(roundedRect: bounds.insetBy(dx: 0.5, dy: 0.5), xRadius: 7.5, yRadius: 7.5)
        border.lineWidth = 1; border.stroke()
        (search.currentEditor() == nil ? CodeColor.pickerBorder : CodeColor.pickerFocusRing).setFill()
        NSRect(x: 12, y: 41, width: max(0, bounds.width - 24), height: 1).fill()
    }
    func controlTextDidBeginEditing(_ obj: Notification) { needsDisplay = true }
    func controlTextDidEndEditing(_ obj: Notification) { needsDisplay = true }
    func focusSearch() {
        window?.makeFirstResponder(search)
        (search.currentEditor() as? NSTextView)?.setSelectedRange(searchSelection)
    }
    func controlTextDidChange(_ obj: Notification) { filter(search.stringValue) }
    private func filter(_ query: String) {
        table.pointerNavigation = false
        choices = CodeLanguage.choices(rawInfo: rawInfo, query: query)
        table.reloadData(); empty.isHidden = !choices.isEmpty
        highlight(query.trimmingCharacters(in: CodeLanguage.whitespace).isEmpty ? choices.firstIndex { $0.id == selected } ?? 0 : 0)
        resultsChanged?()
    }
    private func highlight(_ row: Int) {
        guard choices.indices.contains(row) else { table.deselectAll(nil); return }
        table.selectRowIndexes(IndexSet(integer: row), byExtendingSelection: false)
    }
    func scrollSelectionIntoView() {
        layoutSubtreeIfNeeded(); scroll.layoutSubtreeIfNeeded()
        if table.selectedRow >= 0 { table.scrollRowToVisible(table.selectedRow) }
    }
    private func activate(_ row: Int) {
        guard (search.currentEditor() as? NSTextView)?.hasMarkedText() != true else { return }
        guard choices.indices.contains(row) else { (window as? ProjectPopover.Panel)?.dismiss?(true); return }
        choose?(choices[row].id)
    }
    private func move(_ direction: Int) {
        guard !choices.isEmpty else { return }
        let row = table.selectedRow < 0 ? (direction > 0 ? 0 : choices.count - 1) : (table.selectedRow + direction + choices.count) % choices.count
        highlight(row); scrollSelectionIntoView()
    }
    func control(_ control: NSControl, textView: NSTextView, doCommandBy command: Selector) -> Bool {
        table.pointerNavigation = false
        if textView.hasMarkedText() {
            if command == #selector(NSResponder.cancelOperation(_:)) { textView.inputContext?.discardMarkedText(); textView.unmarkText(); return true }
            return false
        }
        switch command {
        case #selector(NSResponder.moveDown(_:)): move(1); return true
        case #selector(NSResponder.moveUp(_:)): move(-1); return true
        case #selector(NSResponder.insertNewline(_:)): activate(table.selectedRow); return true
        case #selector(NSResponder.insertTab(_:)): traverse?(false); return true
        case #selector(NSResponder.insertBacktab(_:)):
            searchSelection = textView.selectedRange(); traverse?(true); return true
        case #selector(NSResponder.cancelOperation(_:)): (window as? ProjectPopover.Panel)?.dismiss?(true); return true
        case #selector(NSResponder.scrollToBeginningOfDocument(_:)), #selector(NSResponder.scrollToEndOfDocument(_:)):
            highlight(command == #selector(NSResponder.scrollToBeginningOfDocument(_:)) ? 0 : choices.count - 1)
            scrollSelectionIntoView(); return true
        default: return false
        }
    }
    func numberOfRows(in tableView: NSTableView) -> Int { choices.count }
    func tableView(_ tableView: NSTableView, shouldSelectRow row: Int) -> Bool { false }
    func tableView(_ tableView: NSTableView, rowViewForRow row: Int) -> NSTableRowView? { LanguageRow() }
    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        let identifier = NSUserInterfaceItemIdentifier("code-language-choice")
        let cell = tableView.makeView(withIdentifier: identifier, owner: self) as? LanguageCell ?? LanguageCell()
        cell.identifier = identifier
        let language = choices[row]
        cell.configure(language, selected: language.id == selected)
        cell.press = { [weak self] in guard let self, self.choices.indices.contains(row), self.choices[row].id == language.id else { return false }; self.activate(row); return true }
        return cell
    }
}

private final class LanguageTable: NSTableView {
    var activate: ((Int) -> Void)?
    var pointerNavigation = true
    private var tracking: NSTrackingArea?
    private var pressed = -1
    override var acceptsFirstResponder: Bool { false }
    override var canBecomeKeyView: Bool { false }
    override func hitTest(_ point: NSPoint) -> NSView? { super.hitTest(point) == nil ? nil : self }
    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let tracking { removeTrackingArea(tracking) }
        let tracking = NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .mouseMoved, .activeInKeyWindow, .inVisibleRect], owner: self)
        addTrackingArea(tracking); self.tracking = tracking
    }
    override func mouseMoved(with event: NSEvent) {
        pointerNavigation = true
        let row = row(at: convert(event.locationInWindow, from: nil))
        if row >= 0 { selectRowIndexes(IndexSet(integer: row), byExtendingSelection: false) }
        else { deselectAll(nil) }
    }
    override func mouseExited(with event: NSEvent) {
        if pointerNavigation { deselectAll(nil) }
    }
    override func mouseDown(with event: NSEvent) { pressed = row(at: convert(event.locationInWindow, from: nil)) }
    override func mouseUp(with event: NSEvent) {
        let row = row(at: convert(event.locationInWindow, from: nil))
        if row >= 0, row == pressed { activate?(row) }; pressed = -1
    }
}
private final class LanguageRow: NSTableRowView {
    override func drawSelection(in dirtyRect: NSRect) {
        CodeColor.text.withAlphaComponent(0.09).setFill(); NSBezierPath(roundedRect: bounds, xRadius: 4, yRadius: 4).fill()
    }
}
private final class LanguageCell: NSTableCellView {
    private let label = LanguageLabel(labelWithString: ""), glyph = NSImageView(), check = NSImageView()
    private var current = false
    private var language: CodeLanguage?
    var press: (() -> Bool)?
    override var isFlipped: Bool { true }
    override init(frame: NSRect) {
        super.init(frame: frame)
        label.font = .systemFont(ofSize: 14); label.textColor = CodeColor.text; label.lineBreakMode = .byTruncatingTail
        glyph.imageScaling = .scaleProportionallyUpOrDown
        check.image = CodeIcon.check; check.contentTintColor = CodeColor.mutedText; check.imageScaling = .scaleProportionallyUpOrDown
        addSubview(label); addSubview(glyph); addSubview(check); textField = label; imageView = glyph
        setAccessibilityElement(true); setAccessibilityRole(.button)
        label.setAccessibilityElement(false); glyph.setAccessibilityElement(false); check.setAccessibilityElement(false)
    }
    convenience init() { self.init(frame: .zero) }
    required init?(coder: NSCoder) { fatalError() }
    func configure(_ language: CodeLanguage, selected: Bool) {
        self.language = language
        label.stringValue = language.label; glyph.image = language.image(for: effectiveAppearance); glyph.contentTintColor = glyph.image?.isTemplate == true ? language.color : nil
        current = selected; check.isHidden = !selected
        setAccessibilityLabel(language.label); setAccessibilitySelected(selected); needsDisplay = true; needsLayout = true
    }
    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        if let language { glyph.image = language.image(for: effectiveAppearance) }
    }
    override func draw(_ dirtyRect: NSRect) {
        if current, (superview as? NSTableRowView)?.isSelected != true {
            CodeColor.text.withAlphaComponent(0.06).setFill(); NSBezierPath(roundedRect: bounds, xRadius: 4, yRadius: 4).fill()
        }
    }
    override func layout() {
        super.layout()
        glyph.frame = NSRect(x: 8, y: 7, width: 14, height: 14)
        let height = label.alignmentRect(forFrame: NSRect(origin: .zero, size: label.intrinsicContentSize)).height
        label.frame = label.frame(forAlignmentRect: NSRect(x: 30, y: (28 - height) / 2, width: max(0, bounds.width - 38 - (current ? 24 : 0)), height: height))
        check.frame = NSRect(x: bounds.width - 24, y: 6, width: 16, height: 16)
    }
    override func accessibilityPerformPress() -> Bool { press?() ?? false }
}

private final class LanguageLabel: NSTextField {
    override func draw(_ dirtyRect: NSRect) {
        let context = NSGraphicsContext.current?.cgContext
        context?.saveGState(); context?.setShouldSmoothFonts(false)
        super.draw(dirtyRect); context?.restoreGState()
    }
}
