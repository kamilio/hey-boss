import SwiftUI
import AppKit

struct ModelControl: View {
    @Bindable var model: ConversationModel
    @State private var choosing = false
    @State private var effortFocusRequest = 0
    @State private var presentedThreadID: String?
    @State private var hovering = false
    private var current: ChatModel? { model.availableModels.first { $0.id == model.thread?.model } }
    private var title: String { current?.title ?? model.thread?.model ?? (model.thread?.provider == "claude" ? "Claude" : "Codex") }
    private var canChooseModel: Bool { model.canChooseModel }
    private var canChooseEffort: Bool { canChooseModel && current?.efforts.isEmpty == false }
    private var canChoose: Bool { canChooseModel || model.canChooseProvider }
    private var displaysEffort: Bool { (canChoose && !(current?.efforts.isEmpty ?? true)) || model.thread?.effort != nil }
    private var disabled: Bool { model.opening || model.configuringModel || model.pending.contains("send:\(model.thread?.id ?? "")") }
    var body: some View {
        Group {
            if canChoose {
                Button { toggle() } label: { label }
                    .buttonStyle(.plain).focusable(interactions: .edit).disabled(disabled)
                    .onKeyPress(keys: [.space, .return]) { _ in guard !disabled else { return .ignored }; toggle(); return .handled }
                    .keyboardShortcut("m", modifiers: [.command, .shift])
                    .accessibilityLabel(canChooseModel ? "Model: \(title)\(displaysEffort ? ", reasoning effort: \(model.thread?.effort ?? "default")" : "")" : "Agent: \(title)")
                    .accessibilityIdentifier("model-picker-trigger")
                    .help(canChooseEffort ? "Choose model (⇧⌘M) · Reasoning effort (⇧⌘E)" : canChooseModel ? "Choose model (⇧⌘M)" : "Choose agent (⇧⌘M)")
                    .background(ModelPopover(presented: $choosing, model: model, effortFocusRequest: effortFocusRequest, restoreFocus: restoreFocus))
                    .background(ModelPickerShortcuts(enabled: !disabled, effortEnabled: canChooseEffort, toggle: toggle) {
                        presentedThreadID = model.thread?.id
                        effortFocusRequest += 1; choosing = true
                    })
            } else { label }
        }.font(.system(size: 14, weight: .medium)).lineLimit(1)
            .frame(height: 28).opacity(disabled ? 0.64 : 1)
            .background(canChoose && !disabled && (hovering || choosing) ? Color(nsColor: CodeColor.commandSelection) : .clear, in: RoundedRectangle(cornerRadius: 8))
            .onHover { hovering = $0 }
            .onChange(of: model.thread?.id) { _, _ in choosing = false }
            .onChange(of: canChoose) { _, available in if !available { choosing = false } }
    }
    private var label: some View {
        HStack(spacing: 6) {
            Group {
                if model.configuringModel { ProgressView().controlSize(.small) }
                else { Image(nsImage: model.thread?.provider == "claude" ? CodeIcon.claude : CodeIcon.openAI).resizable().foregroundStyle(model.thread?.provider == "claude" ? Color(red: 215/255, green: 119/255, blue: 87/255) : Color(nsColor: CodeColor.mutedText)) }
            }.frame(width: 16, height: 16)
            ModelLabelWidth(maximum: 224) {
                Text(title).foregroundStyle(Color(nsColor: CodeColor.text).opacity(hovering || choosing ? 1 : 0.8))
            }
            if displaysEffort {
                ModelLabelWidth(maximum: 96) {
                    Text(model.thread?.effort?.capitalized ?? "Default").foregroundStyle(Color(nsColor: hovering || choosing ? CodeColor.text : CodeColor.mutedText))
                }.padding(.leading, -2)
            }
        }.padding(.horizontal, 9).frame(height: 28).contentShape(Rectangle())
    }
    private func toggle() {
        if choosing { close() }
        else { presentedThreadID = model.thread?.id; effortFocusRequest = 0; choosing = true }
    }
    private func close() {
        choosing = false
        restoreFocus()
    }
    private func restoreFocus() {
        if presentedThreadID == model.thread?.id && !model.opening { model.composerFocusRequest += 1 }
    }
}

// A maximum frame expands short names; keep their natural width while allowing compression.
private struct ModelLabelWidth: Layout {
    let maximum: CGFloat
    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        guard let label = subviews.first else { return .zero }
        let width = min(maximum, proposal.width ?? label.sizeThatFits(.unspecified).width)
        return label.sizeThatFits(ProposedViewSize(width: width, height: proposal.height))
    }
    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        subviews.first?.place(at: bounds.origin, proposal: ProposedViewSize(bounds.size))
    }
}

private struct ModelPickerShortcuts: NSViewRepresentable {
    let enabled: Bool
    let effortEnabled: Bool
    let toggle: () -> Void
    let open: () -> Void
    func makeNSView(context: Context) -> KeyView { KeyView() }
    func updateNSView(_ view: KeyView, context: Context) { view.open = enabled && effortEnabled ? open : nil; view.toggle = enabled ? toggle : nil }
    final class KeyView: NSView {
        var open: (() -> Void)?
        var toggle: (() -> Void)?
        override func hitTest(_ point: NSPoint) -> NSView? { nil }
        override func performKeyEquivalent(with event: NSEvent) -> Bool {
            guard event.modifierFlags.intersection([.command, .shift, .option, .control]) == [.command, .shift] else { return false }
            if event.charactersIgnoringModifiers?.lowercased() == "e", let open { if !event.isARepeat { open() }; return true }
            if event.charactersIgnoringModifiers?.lowercased() == "m", let toggle { if !event.isARepeat { toggle() }; return true }
            return false
        }
    }
}

struct ProviderOptionsPicker: View {
    @Bindable var model: ConversationModel
    let close: () -> Void
    @State private var highlighted = 0
    @State private var keyboardPointerPosition: NSPoint? = NSEvent.mouseLocation
    @FocusState private var focused: Bool
    private let providers = ["codex", "claude"]
    private var disabled: Bool { !model.canChooseProvider || model.opening || model.configuringModel || model.pending.contains("send:\(model.thread?.id ?? "")") }
    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text("Agent").font(.system(size: 12)).foregroundStyle(Color(nsColor: CodeColor.mutedText)).padding(.horizontal, 8).frame(height: 22)
            ForEach(providers.indices, id: \.self) { index in
                let provider = providers[index]
                Button { choose(provider) } label: {
                    HStack(spacing: 8) {
                        Image(nsImage: provider == "claude" ? CodeIcon.claude : CodeIcon.openAI).resizable().frame(width: 16, height: 16)
                            .foregroundStyle(provider == "claude" ? Color(red: 215/255, green: 119/255, blue: 87/255) : Color(nsColor: CodeColor.mutedText))
                        Text(provider == "claude" ? "Claude" : "Codex")
                        if model.thread?.provider == provider { Image(nsImage: CodeIcon.check).resizable().frame(width: 14, height: 14).foregroundStyle(Color(nsColor: CodeColor.mutedText)) }
                        Spacer(minLength: 8)
                    }.font(.system(size: 14)).padding(.horizontal, 8).frame(height: 32).contentShape(Rectangle())
                }.buttonStyle(.plain).focusable(false).disabled(disabled)
                    .accessibilityIdentifier("provider-choice-\(provider)")
                    .accessibilityAddTraits(model.thread?.provider == provider ? .isSelected : [])
                    .background(highlighted == index ? Color(nsColor: CodeColor.text).opacity(0.09) : .clear, in: RoundedRectangle(cornerRadius: 4))
                    .onContinuousHover { phase in
                        guard !disabled, case .active = phase, keyboardPointerPosition == nil || keyboardPointerPosition != NSEvent.mouseLocation else { return }
                        keyboardPointerPosition = nil; highlighted = index
                    }
            }
            Text("Uses the configured model.").font(.system(size: 11)).foregroundStyle(Color(nsColor: CodeColor.mutedText)).padding(.horizontal, 8).frame(height: 22)
        }.padding(7).frame(width: 288).foregroundStyle(Color(nsColor: CodeColor.text)).background(Color(nsColor: CodeColor.modelPicker))
            .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(Color(nsColor: CodeColor.text).opacity(0.1)))
            .focusable().focusEffectDisabled().focused($focused)
            .onAppear { highlighted = model.thread?.provider == "claude" ? 1 : 0; focused = true }
            .onKeyPress(.escape) { close(); return .handled }
            .onKeyPress(.downArrow) { move(1) }
            .onKeyPress(.upArrow) { move(-1) }
            .onKeyPress(keys: [.return, .space]) { _ in guard !disabled else { return .handled }; choose(providers[highlighted]); return .handled }
            .accessibilityIdentifier("provider-picker")
    }
    private func move(_ offset: Int) -> KeyPress.Result {
        guard !disabled else { return .handled }
        keyboardPointerPosition = NSEvent.mouseLocation
        highlighted = (highlighted + offset + providers.count) % providers.count; return .handled
    }
    private func choose(_ provider: String) {
        guard !disabled, let id = model.thread?.id else { return }
        Task {
            guard model.thread?.id == id else { return }
            if await model.configureProvider(provider), model.thread?.id == id { close() }
        }
    }
}

struct NativeModelOptionsPicker: View {
    @Bindable var model: ConversationModel
    @State private var searchFocused = false
    private var disabled: Bool { model.opening || model.configuringModel || model.pending.contains("send:\(model.thread?.id ?? "")") }
    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 4) {
                ForEach(["codex", "claude"], id: \.self) { provider in
                    Button {
                        let threadID = model.thread?.id
                        Task { if model.thread?.id == threadID { await model.configureProvider(provider) } }
                    } label: {
                        HStack(spacing: 7) {
                            Image(nsImage: provider == "claude" ? CodeIcon.claude : CodeIcon.openAI).resizable().frame(width: 15, height: 15)
                                .foregroundStyle(provider == "claude" ? Color(red: 215/255, green: 119/255, blue: 87/255) : Color(nsColor: CodeColor.mutedText))
                            Text(provider == "claude" ? "Claude" : "Codex")
                        }.font(.system(size: 13, weight: .medium)).frame(maxWidth: .infinity).frame(height: 28).contentShape(Rectangle())
                    }.buttonStyle(.plain).disabled(disabled || !model.canChooseProvider)
                        .background(model.thread?.provider == provider ? Color(nsColor: CodeColor.text).opacity(0.09) : .clear, in: RoundedRectangle(cornerRadius: 5))
                        .accessibilityIdentifier("provider-choice-\(provider)")
                        .accessibilityAddTraits(model.thread?.provider == provider ? .isSelected : [])
                }
            }.padding(8)
            Rectangle().fill(Color(nsColor: CodeColor.pickerBorder)).frame(height: 1)
            ModelPicker(models: model.availableModels, selected: model.thread?.model, enabled: !disabled, searchFocus: $searchFocused, emptyMessage: model.loadingModels ? "" : model.modelCatalogError == nil ? "No models available" : "") { choice in
                let threadID = model.thread?.id, generation = model.modelCatalogGeneration
                Task {
                    guard model.thread?.id == threadID, model.modelCatalogGeneration == generation else { return }
                    await model.configureModel(id: choice.id, effort: nil)
                }
            }
            if model.loadingModels {
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text("Loading models…").font(.system(size: 12))
                    Spacer()
                }.padding(.horizontal, 12).padding(.vertical, 10)
            } else if let error = model.modelCatalogError {
                HStack(alignment: .top, spacing: 8) {
                    Text(error).font(.system(size: 12)).lineLimit(3).help(error).frame(maxWidth: .infinity, alignment: .leading)
                    Button("Retry") { model.loadModels(refresh: true) }.buttonStyle(.plain).font(.system(size: 12, weight: .medium))
                        .accessibilityIdentifier("model-catalog-retry")
                }.padding(12)
            }
        }.foregroundStyle(Color(nsColor: CodeColor.text)).frame(width: 360, height: 346).padding(1)
            .background(Color(nsColor: CodeColor.modelPicker))
            .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(Color(nsColor: CodeColor.text).opacity(0.1)))
            .onAppear { searchFocused = true; model.loadModels() }
            .onChange(of: model.modelCatalogGeneration) { _, _ in model.loadModels() }
    }
}

struct ModelOptionsPicker: View {
    @Bindable var model: ConversationModel
    let effortFocusRequest: Int
    @State private var searchFocused = false
    @FocusState private var effortFocused: Bool
    @State private var presentation = 0
    @State private var searchInteraction = 0
    private var current: ChatModel? { model.availableModels.first { $0.id == model.thread?.model } }
    private var disabled: Bool { model.opening || model.configuringModel || model.pending.contains("send:\(model.thread?.id ?? "")") }
    var body: some View {
        HStack(spacing: 0) {
            ModelPicker(models: model.availableModels, selected: model.thread?.model, enabled: !disabled, searchFocus: $searchFocused, focusEffort: focusEffort, onSearchInteraction: { searchInteraction += 1 }) { choice in
                let effort = model.thread?.effort.flatMap { choice.efforts.contains($0) ? $0 : nil }
                apply(choice.id, effort: effort, moveToEffort: true)
            }.frame(width: 360)
            Rectangle().fill(Color(nsColor: CodeColor.pickerBorder)).frame(width: 1).background(Color(nsColor: CodeColor.modelPicker))
            EffortPicker(modelTitle: current?.title ?? model.thread?.model ?? "", efforts: current?.efforts ?? [], selected: model.thread?.effort, enabled: !disabled, focused: $effortFocused, focusRequest: effortFocusRequest, focusSearch: { effortFocused = false; searchFocused = true }) { effort in
                guard let current else { return }
                effortFocused = true
                apply(current.id, effort: effort, moveToEffort: false)
            }.frame(width: 191)
        }
            .frame(height: 346).padding(1)
            .background(Color(nsColor: CodeColor.popover))
            .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(Color(nsColor: CodeColor.text).opacity(0.1)))
            .onAppear { presentation += 1; if effortFocusRequest > 0 { focusEffort() } else { searchFocused = true } }
            .onDisappear { presentation += 1 }
            .onChange(of: searchFocused) { _, isFocused in if isFocused { searchInteraction += 1 } }
            .onChange(of: effortFocused) { _, isFocused in if isFocused { searchFocused = false } }
            .onChange(of: effortFocusRequest) { _, _ in focusEffort() }
    }
    private func focusEffort() {
        if current?.efforts.isEmpty == false { searchFocused = false; effortFocused = true }
        else { searchFocused = true }
    }
    private func apply(_ id: String, effort: String?, moveToEffort: Bool) {
        guard !disabled else { return }
        let threadID = model.thread?.id, requestPresentation = presentation, requestInteraction = searchInteraction
        Task {
            guard model.thread?.id == threadID else { return }
            await model.configureModel(id: id, effort: effort)
            guard presentation == requestPresentation, model.thread?.id == threadID, model.thread?.model == id, model.thread?.effort == effort else { return }
            if moveToEffort && searchInteraction == requestInteraction { focusEffort() }
        }
    }
}

private struct EffortPicker: View {
    let modelTitle: String
    let efforts: [String]
    let selected: String?
    let enabled: Bool
    @FocusState.Binding var focused: Bool
    let focusRequest: Int
    let focusSearch: () -> Void
    let choose: (String?) -> Void
    @State private var highlighted = 0
    @State private var hovered: Int?
    private var options: [String?] { efforts.isEmpty ? [] : [nil] + efforts.map(Optional.some) }
    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                Text("Effort").font(.system(size: 14))
                Spacer(minLength: 0)
                Text(modelTitle).font(.system(size: 12)).lineLimit(1)
            }.foregroundStyle(Color(nsColor: CodeColor.mutedText)).frame(height: 26).padding(.horizontal, 12).padding(.top, 10).padding(.bottom, 6).offset(y: -1)
            Rectangle().fill(Color(nsColor: CodeColor.pickerBorder)).frame(height: 1).padding(.horizontal, 12).offset(y: -1)
            ScrollViewReader { scroll in
                ScrollView {
                    VStack(spacing: 2) {
                        if options.isEmpty { Text("No effort levels").font(.system(size: 14)).foregroundStyle(Color(nsColor: CodeColor.mutedText)).frame(maxWidth: .infinity, alignment: .leading).frame(height: 32).padding(.horizontal, 8) }
                        ForEach(options.indices, id: \.self) { index in
                            Button { highlighted = index; choose(options[index]) } label: {
                                HStack(spacing: 8) {
                                    Text(options[index]?.capitalized ?? "Default")
                                    Spacer(minLength: 0)
                                    Image(nsImage: CodeIcon.check).resizable().frame(width: 14, height: 14).opacity(options[index] == selected ? 1 : 0)
                                }.font(.system(size: 14)).padding(.horizontal, 8).frame(height: 32).contentShape(Rectangle())
                            }.buttonStyle(.plain).id(index).disabled(!enabled)
                                .accessibilityAddTraits(options[index] == selected ? .isSelected : [])
                                .background((hovered == index || focused && highlighted == index) ? Color(nsColor: CodeColor.text).opacity(0.09) : .clear, in: RoundedRectangle(cornerRadius: 4))
                                .onHover { inside in hovered = inside ? index : nil }
                        }
                    }.padding(.horizontal, 8).padding(.top, 10).padding(.bottom, 6)
                }.onChange(of: highlighted) { _, _ in if focused { scroll.scrollTo(highlighted) } }
                    .onChange(of: focused ? focusRequest : nil) { _, request in
                        if request != nil {
                            highlighted = options.firstIndex(of: selected) ?? 0
                            scroll.scrollTo(highlighted)
                        }
                    }
            }
        }.foregroundStyle(Color(nsColor: CodeColor.text)).background(Color(nsColor: CodeColor.modelPicker))
            .focusable(!options.isEmpty).focusEffectDisabled().focused($focused)
            .accessibilityElement(children: .contain).accessibilityIdentifier("effort-picker")
            .onAppear { highlighted = options.firstIndex(of: selected) ?? 0 }
            .onChange(of: efforts) { _, _ in highlighted = options.firstIndex(of: selected) ?? 0 }
            .onChange(of: selected) { _, _ in highlighted = options.firstIndex(of: selected) ?? 0 }
            .onKeyPress(.downArrow) { highlighted = min(max(0, options.count - 1), highlighted + 1); return .handled }
            .onKeyPress(.upArrow) { highlighted = max(0, highlighted - 1); return .handled }
            .onKeyPress(keys: [.leftArrow]) { key in
                guard key.modifiers.intersection([.command, .control, .option]).isEmpty else { return .ignored }
                focusSearch(); return .handled
            }
            .onKeyPress(keys: [.return, .space]) { _ in if options.indices.contains(highlighted) { choose(options[highlighted]) }; return .handled }
            .onKeyPress(phases: [.down, .repeat]) { key in
                guard focused, enabled, !options.isEmpty,
                      key.modifiers.intersection([.command, .control, .option]).isEmpty,
                      key.characters.utf16.count == 1, !key.characters.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                      (NSApp.keyWindow?.firstResponder as? NSTextInputClient)?.hasMarkedText() != true else { return .ignored }
                for offset in 1...options.count {
                    let index = (highlighted + offset) % options.count
                    if (options[index] ?? "default").lowercased().hasPrefix(key.characters.lowercased()) {
                        highlighted = index; return .handled
                    }
                }
                return .ignored
            }
    }
}

public struct ModelPicker: View {
    let models: [ChatModel]
    let selected: String?
    let choose: (ChatModel) -> Void
    private var enabled = true
    private var searchFocus: Binding<Bool>?
    private var focusEffort: (() -> Void)?
    private var onSearchInteraction: (() -> Void)?
    private var emptyMessage = "No models found"
    @State private var query = ""
    @State private var highlighted: String?
    @State private var scrollRequest = 0
    @State private var focused = false
    @State private var keyboardPointerPosition: NSPoint? = NSEvent.mouseLocation
    private var matches: [ChatModel] { Self.matchingModels(models, query: query) }
    public init(models: [ChatModel], selected: String?, choose: @escaping (ChatModel) -> Void) {
        self.models = models; self.selected = selected; self.choose = choose
    }
    init(models: [ChatModel], selected: String?, enabled: Bool, searchFocus: Binding<Bool>, focusEffort: @escaping () -> Void, onSearchInteraction: @escaping () -> Void, choose: @escaping (ChatModel) -> Void) {
        self.init(models: models, selected: selected, choose: choose)
        self.enabled = enabled; self.searchFocus = searchFocus; self.focusEffort = focusEffort; self.onSearchInteraction = onSearchInteraction
    }
    init(models: [ChatModel], selected: String?, enabled: Bool, searchFocus: Binding<Bool>, emptyMessage: String, choose: @escaping (ChatModel) -> Void) {
        self.init(models: models, selected: selected, choose: choose)
        self.enabled = enabled; self.searchFocus = searchFocus; self.emptyMessage = emptyMessage
    }
    public var body: some View {
        let matches = self.matches
        VStack(spacing: 0) {
            HStack(spacing: 4) {
                Image(nsImage: CodeIcon.search).resizable().frame(width: 16, height: 16).foregroundStyle(Color(nsColor: CodeColor.mutedText).opacity(0.55)).offset(y: 1)
                PickerSearchField(text: $query, label: "Search models", identifier: "model-picker-search", focused: searchFocus ?? $focused, command: searchCommand)
            }.font(.system(size: 14)).frame(height: 26).padding(.horizontal, 12).padding(.top, 10).padding(.bottom, 6).offset(y: -1)
            Rectangle().fill(Color(nsColor: (searchFocus?.wrappedValue ?? focused) ? CodeColor.pickerFocusRing : CodeColor.pickerBorder))
                .frame(height: 1).padding(.horizontal, 12).offset(y: -1)
            ScrollViewReader { scroll in
                ScrollView {
                    LazyVStack(spacing: 2) {
                        ForEach(matches) { model in
                            Button { choose(model) } label: {
                                HStack(spacing: 8) {
                                    Image(nsImage: model.provider == "claude" ? CodeIcon.claude : CodeIcon.openAI).resizable().frame(width: 16, height: 16).foregroundStyle(model.provider == "claude" ? Color(red: 215/255, green: 119/255, blue: 87/255) : Color(nsColor: CodeColor.mutedText))
                                    Text(model.title).lineLimit(1)
                                    if selected == model.id { Image(nsImage: CodeIcon.check).resizable().frame(width: 14, height: 14).foregroundStyle(Color(nsColor: CodeColor.mutedText)) }
                                    Spacer(minLength: 8)
                                }.font(.system(size: 14)).padding(.horizontal, 8).frame(height: 32).contentShape(Rectangle())
                            }.buttonStyle(.plain).id(model.id).disabled(!enabled)
                                .accessibilityLabel(model.title)
                                .accessibilityAddTraits(selected == model.id ? .isSelected : [])
                                .background(highlighted == model.id ? Color(nsColor: CodeColor.text).opacity(0.09) : .clear, in: RoundedRectangle(cornerRadius: 4))
                                .onContinuousHover { phase in
                                    guard case .active = phase, highlighted != model.id,
                                          keyboardPointerPosition == nil || keyboardPointerPosition != NSEvent.mouseLocation else { return }
                                    keyboardPointerPosition = nil
                                    highlighted = model.id
                                }
                        }
                    }.padding(.horizontal, 8).padding(.vertical, 6)
                }.overlay(alignment: .top) {
                    if matches.isEmpty && !emptyMessage.isEmpty { Text(query.isEmpty ? emptyMessage : "No models found").font(.system(size: 14)).foregroundStyle(Color(nsColor: CodeColor.mutedText)).padding(12) }
                }.onChange(of: scrollRequest) { _, _ in if let highlighted { scroll.scrollTo(highlighted) } }
            }
        }.foregroundStyle(Color(nsColor: CodeColor.text)).background(Color(nsColor: CodeColor.modelPicker))
            .onAppear { if searchFocus == nil { focused = true }; highlighted = matches.first { $0.id == selected }?.id ?? matches.first?.id; scrollRequest += 1 }
            .onChange(of: models) { previous, _ in
                guard let index = Self.matchingModels(previous, query: query).firstIndex(where: { $0.id == highlighted }) else {
                    highlighted = matches.first { $0.id == selected }?.id ?? matches.first?.id; return
                }
                highlighted = matches.indices.contains(index) ? matches[index].id : nil
            }
            .onChange(of: query) { _, _ in
                keyboardPointerPosition = NSEvent.mouseLocation
                onSearchInteraction?()
                let current = query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? selected : nil
                highlighted = matches.first { $0.id == current }?.id ?? matches.first?.id
                scrollRequest += 1
            }
    }
    private func searchCommand(_ command: Selector) -> Bool {
        keyboardPointerPosition = NSEvent.mouseLocation
        switch command {
        case #selector(NSResponder.moveDown(_:)): move(1); return true
        case #selector(NSResponder.moveUp(_:)): move(-1); return true
        case #selector(NSResponder.scrollToBeginningOfDocument(_:)), #selector(NSResponder.scrollToEndOfDocument(_:)):
            onSearchInteraction?()
            let matches = self.matches
            highlighted = command == #selector(NSResponder.scrollToBeginningOfDocument(_:)) ? matches.first?.id : matches.last?.id
            scrollRequest += 1
            return true
        case #selector(NSResponder.insertNewline(_:)), #selector(NSResponder.insertLineBreak(_:)), #selector(NSResponder.insertNewlineIgnoringFieldEditor(_:)):
            guard command == #selector(NSResponder.insertNewline(_:)) || [36, 76].contains(NSApp.currentEvent?.keyCode ?? 0) else { return false }
            chooseHighlighted(); return true
        case #selector(NSResponder.moveRight(_:)):
            onSearchInteraction?()
            guard NSApp.currentEvent?.modifierFlags.intersection([.command, .shift, .option, .control]).isEmpty == true, let focusEffort else { return false }
            if !query.isEmpty {
                guard let editor = NSApp.keyWindow?.firstResponder as? NSTextView, editor.selectedRange() == NSRange(location: (query as NSString).length, length: 0) else { return false }
            }
            if highlighted == nil || highlighted == selected { focusEffort() } else { chooseHighlighted() }
            return true
        default: return false
        }
    }
    private func move(_ direction: Int) {
        onSearchInteraction?()
        let matches = self.matches
        guard !matches.isEmpty else { return }
        let index = matches.firstIndex { $0.id == highlighted } ?? (direction > 0 ? -1 : matches.count)
        highlighted = matches[(index + direction + matches.count) % matches.count].id
        scrollRequest += 1
    }
    private func chooseHighlighted() { if let choice = matches.first(where: { $0.id == highlighted }) { choose(choice) } }

    static func matchingModels(_ models: [ChatModel], query: String) -> [ChatModel] {
        let tokens = query.lowercased().split(whereSeparator: \.isWhitespace).map(String.init)
        guard !tokens.isEmpty else { return models }
        let phrase = tokens.joined(separator: " ")
        func score(_ token: String, in field: String, base: Int) -> Int? {
            if field == token { return base }
            if field.hasPrefix(token) { return base + 2 }
            if [" ", "-", "_", "/"].contains(where: { field.contains($0 + token) }) { return base + 4 }
            if field.contains(token) { return base + 6 }
            guard token.utf16.count >= 3 else { return nil }
            var remaining = token.utf16.makeIterator(), next = remaining.next(), previous: Int?, gaps = 0
            for (index, unit) in field.utf16.enumerated() where unit == next {
                if let previous { gaps += index - previous - 1 }
                next = remaining.next()
                if next == nil { return base + 100 + gaps * 4 }
                previous = index
            }
            return nil
        }
        return models.enumerated().compactMap { index, model -> (score: Int, index: Int, model: ChatModel)? in
            let title = model.title.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            if title.split(whereSeparator: \.isWhitespace).joined(separator: " ") == phrase { return (-1000, index, model) }
            // Keep identifier search available after display name and provider matches.
            var fields = [title, model.provider.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(), model.id.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()]
            fields.append(fields.joined(separator: " "))
            var total = 0
            for token in tokens {
                guard let best = fields.enumerated().compactMap({ score(token, in: $0.element, base: $0.offset * 10) }).min() else { return nil }
                total += best
            }
            return (total, index, model)
        }.sorted { $0.score == $1.score ? $0.index < $1.index : $0.score < $1.score }.map(\.model)
    }
}
