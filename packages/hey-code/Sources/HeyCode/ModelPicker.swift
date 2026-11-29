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
    private var canChoose: Bool { model.actions.configureModel != nil && !model.availableModels.isEmpty }
    private var displaysEffort: Bool { (canChoose && !(current?.efforts.isEmpty ?? true)) || model.thread?.effort != nil }
    private var disabled: Bool { model.loading || model.configuringModel || model.pending.contains("send:\(model.thread?.id ?? "")") }
    var body: some View {
        Group {
            if canChoose {
                Button { toggle() } label: { label }
                    .buttonStyle(.plain).focusable(interactions: .edit).disabled(disabled)
                    .onKeyPress(keys: [.space, .return]) { _ in guard !disabled else { return .ignored }; toggle(); return .handled }
                    .keyboardShortcut("m", modifiers: [.command, .shift])
                    .accessibilityLabel("Model: \(title)\(displaysEffort ? ", reasoning effort: \(model.thread?.effort ?? "default")" : "")")
                    .accessibilityIdentifier("model-picker-trigger")
                    .help("Choose model (⇧⌘M) · Reasoning effort (⇧⌘E)")
                    .popover(isPresented: $choosing, arrowEdge: .top) {
                        ModelOptionsPicker(model: model, effortFocusRequest: effortFocusRequest)
                            .frame(width: 512, height: 346)
                            .presentationBackground(Color(nsColor: CodeColor.popover))
                            .background(ModelPickerShortcuts(enabled: !disabled, toggle: toggle) { effortFocusRequest += 1 })
                            .onExitCommand(perform: close)
                    }
                    .background(ModelPickerShortcuts(enabled: !disabled, toggle: toggle) {
                        presentedThreadID = model.thread?.id
                        effortFocusRequest += 1; choosing = true
                    })
            } else { label }
        }.font(.system(size: 14, weight: .medium)).lineLimit(1)
            .frame(height: 28).opacity(disabled ? 0.64 : 1)
            .background(canChoose && !disabled && (hovering || choosing) ? Color(nsColor: CodeColor.commandSelection) : .clear, in: RoundedRectangle(cornerRadius: 8))
            .onHover { hovering = $0 }
            .onChange(of: model.thread?.id) { _, _ in choosing = false }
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
        if presentedThreadID == model.thread?.id && !model.loading { model.composerFocusRequest += 1 }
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
    let toggle: () -> Void
    let open: () -> Void
    func makeNSView(context: Context) -> KeyView { KeyView() }
    func updateNSView(_ view: KeyView, context: Context) { view.open = enabled ? open : nil; view.toggle = enabled ? toggle : nil }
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

struct ModelOptionsPicker: View {
    @Bindable var model: ConversationModel
    let effortFocusRequest: Int
    @FocusState private var searchFocused: Bool
    @FocusState private var effortFocused: Bool
    @State private var presentation = 0
    @State private var searchInteraction = 0
    private var current: ChatModel? { model.availableModels.first { $0.id == model.thread?.model } }
    private var disabled: Bool { model.loading || model.configuringModel || model.pending.contains("send:\(model.thread?.id ?? "")") }
    var body: some View {
        HStack(spacing: 0) {
            ModelPicker(models: model.availableModels, selected: model.thread?.model, enabled: !disabled, searchFocus: $searchFocused, focusEffort: focusEffort, onSearchInteraction: { searchInteraction += 1 }) { choice in
                let effort = model.thread?.effort.flatMap { choice.efforts.contains($0) ? $0 : nil }
                apply(choice.id, effort: effort, moveToEffort: true)
            }.frame(width: 319)
            Divider()
            EffortPicker(modelTitle: current?.title ?? model.thread?.model ?? "", efforts: current?.efforts ?? [], selected: model.thread?.effort, enabled: !disabled, focused: $effortFocused, focusSearch: { searchFocused = true }) { effort in
                guard let current else { return }
                effortFocused = true
                apply(current.id, effort: effort, moveToEffort: false)
            }.frame(width: 192)
        }
            .onAppear { presentation += 1; if effortFocusRequest > 0 { focusEffort() } else { searchFocused = true } }
            .onDisappear { presentation += 1 }
            .onChange(of: searchFocused) { _, isFocused in if isFocused { searchInteraction += 1 } }
            .onChange(of: effortFocusRequest) { _, _ in focusEffort() }
    }
    private func focusEffort() {
        if current?.efforts.isEmpty == false { effortFocused = true }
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
            }.foregroundStyle(.secondary).frame(height: 26).padding(.horizontal, 12).padding(.top, 10).padding(.bottom, 6)
            Divider().padding(.horizontal, 12)
            ScrollViewReader { scroll in
                ScrollView {
                    VStack(spacing: 2) {
                        if options.isEmpty { Text("No effort levels").font(.system(size: 14)).foregroundStyle(.secondary).frame(maxWidth: .infinity, alignment: .leading).frame(height: 32).padding(.horizontal, 8) }
                        ForEach(options.indices, id: \.self) { index in
                            Button { highlighted = index; choose(options[index]) } label: {
                                HStack(spacing: 8) {
                                    Text(options[index]?.capitalized ?? "Default")
                                    Spacer(minLength: 0)
                                    Image(nsImage: CodeIcon.check).resizable().frame(width: 14, height: 14).opacity(options[index] == selected ? 1 : 0)
                                }.font(.system(size: 14)).padding(.horizontal, 8).frame(height: 32).contentShape(Rectangle())
                            }.buttonStyle(.plain).id(index).disabled(!enabled)
                                .accessibilityAddTraits(options[index] == selected ? .isSelected : [])
                                .background((hovered == index || focused && highlighted == index) ? Color.primary.opacity(0.09) : .clear, in: RoundedRectangle(cornerRadius: 4))
                                .onHover { inside in hovered = inside ? index : nil }
                        }
                    }.padding(.horizontal, 8).padding(.top, 10).padding(.bottom, 6)
                }.onChange(of: highlighted) { _, _ in if focused { scroll.scrollTo(highlighted) } }
            }
        }.focusable(!options.isEmpty).focusEffectDisabled().focused($focused)
            .accessibilityElement(children: .contain).accessibilityIdentifier("effort-picker")
            .onAppear { highlighted = options.firstIndex(of: selected) ?? 0 }
            .onChange(of: focused) { _, isFocused in if isFocused { highlighted = options.firstIndex(of: selected) ?? 0 } }
            .onChange(of: efforts) { _, _ in highlighted = options.firstIndex(of: selected) ?? 0 }
            .onChange(of: selected) { _, _ in highlighted = options.firstIndex(of: selected) ?? 0 }
            .onKeyPress(.downArrow) { highlighted = min(max(0, options.count - 1), highlighted + 1); return .handled }
            .onKeyPress(.upArrow) { highlighted = max(0, highlighted - 1); return .handled }
            .onKeyPress(.leftArrow) { focusSearch(); return .handled }
            .onKeyPress(keys: [.return, .space]) { _ in if options.indices.contains(highlighted) { choose(options[highlighted]) }; return .handled }
    }
}

public struct ModelPicker: View {
    let models: [ChatModel]
    let selected: String?
    let choose: (ChatModel) -> Void
    private var enabled = true
    private var searchFocus: FocusState<Bool>.Binding?
    private var focusEffort: (() -> Void)?
    private var onSearchInteraction: (() -> Void)?
    @State private var query = ""
    @State private var highlighted: String?
    @State private var scrollRequest = 0
    @FocusState private var focused: Bool
    private var matches: [ChatModel] { models.filter { query.isEmpty || $0.title.localizedStandardContains(query) || $0.id.localizedStandardContains(query) } }
    public init(models: [ChatModel], selected: String?, choose: @escaping (ChatModel) -> Void) {
        self.models = models; self.selected = selected; self.choose = choose
    }
    init(models: [ChatModel], selected: String?, enabled: Bool, searchFocus: FocusState<Bool>.Binding, focusEffort: @escaping () -> Void, onSearchInteraction: @escaping () -> Void, choose: @escaping (ChatModel) -> Void) {
        self.init(models: models, selected: selected, choose: choose)
        self.enabled = enabled; self.searchFocus = searchFocus; self.focusEffort = focusEffort; self.onSearchInteraction = onSearchInteraction
    }
    public var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                Image(nsImage: CodeIcon.search).resizable().frame(width: 16, height: 16).foregroundStyle(.secondary)
                TextField("Search models…", text: $query).textFieldStyle(.plain).focused(searchFocus ?? $focused).onSubmit(chooseHighlighted)
                    .accessibilityIdentifier("model-picker-search")
                    .onKeyPress(.downArrow) { move(1); return .handled }
                    .onKeyPress(.upArrow) { move(-1); return .handled }
                    .onKeyPress(keys: [.rightArrow]) { press in
                        onSearchInteraction?()
                        guard press.modifiers.intersection([.command, .shift, .option, .control]).isEmpty, let focusEffort else { return .ignored }
                        guard (NSApp.keyWindow?.firstResponder as? NSTextView)?.hasMarkedText() != true else { return .ignored }
                        if !query.isEmpty {
                            guard let editor = NSApp.keyWindow?.firstResponder as? NSTextView, editor.selectedRange() == NSRange(location: (query as NSString).length, length: 0) else { return .ignored }
                        }
                        if highlighted == selected { focusEffort() } else { chooseHighlighted() }
                        return .handled
                    }
            }.font(.system(size: 14)).frame(height: 26).padding(.horizontal, 12).padding(.top, 10).padding(.bottom, 6)
            Divider().padding(.horizontal, 12)
            ScrollViewReader { scroll in
                ScrollView {
                    LazyVStack(spacing: 0) {
                        ForEach(matches) { model in
                            Button { choose(model) } label: {
                                HStack(spacing: 8) {
                                    Image(nsImage: model.provider == "claude" ? CodeIcon.claude : CodeIcon.openAI).resizable().frame(width: 16, height: 16).foregroundStyle(model.provider == "claude" ? Color(red: 215/255, green: 119/255, blue: 87/255) : .secondary)
                                    Text(model.title).lineLimit(1)
                                    Spacer(minLength: 8)
                                    if selected == model.id { Image(nsImage: CodeIcon.check).resizable().frame(width: 14, height: 14).foregroundStyle(.secondary) }
                                }.font(.system(size: 14)).padding(.horizontal, 8).frame(height: 28).contentShape(Rectangle())
                            }.buttonStyle(.plain).id(model.id).disabled(!enabled)
                                .accessibilityLabel(model.title)
                                .accessibilityAddTraits(selected == model.id ? .isSelected : [])
                                .background(Color.primary.opacity(highlighted == model.id ? 0.09 : selected == model.id ? 0.06 : 0), in: RoundedRectangle(cornerRadius: 4))
                                .onHover { inside in if inside { highlighted = model.id } }
                        }
                    }.padding(4)
                }.overlay(alignment: .top) {
                    if matches.isEmpty { Text("No models found").font(.system(size: 14)).foregroundStyle(.secondary).padding(12) }
                }.onChange(of: scrollRequest) { _, _ in if let highlighted { scroll.scrollTo(highlighted) } }
            }
        }.background(Color(nsColor: CodeColor.popover))
            .onAppear { if searchFocus == nil { focused = true }; highlighted = matches.first { $0.id == selected }?.id ?? matches.first?.id; scrollRequest += 1 }
            .onChange(of: query) { _, _ in onSearchInteraction?(); highlighted = matches.first?.id; scrollRequest += 1 }
    }
    private func move(_ direction: Int) {
        onSearchInteraction?()
        guard !matches.isEmpty else { return }
        let index = matches.firstIndex { $0.id == highlighted } ?? (direction > 0 ? -1 : matches.count)
        highlighted = matches[min(max(0, index + direction), matches.count - 1)].id
        scrollRequest += 1
    }
    private func chooseHighlighted() { if let choice = matches.first(where: { $0.id == highlighted }) { choose(choice) } }
}
