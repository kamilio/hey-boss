import SwiftUI

struct ModelControl: View {
    @Bindable var model: ConversationModel
    @State private var choosing = false
    @State private var choosingEffort = false
    @State private var hovering = false
    private var current: ChatModel? { model.availableModels.first { $0.id == model.thread?.model } }
    private var title: String { current?.title ?? model.thread?.model ?? (model.thread?.provider == "claude" ? "Claude" : "Codex") }
    private var canChoose: Bool { model.actions.configureModel != nil && !model.availableModels.isEmpty }
    private var displaysEffort: Bool { (canChoose && !(current?.efforts.isEmpty ?? true)) || model.thread?.effort != nil }
    private var disabled: Bool { model.loading || model.configuringModel || model.pending.contains("send:\(model.thread?.id ?? "")") }
    var body: some View {
        HStack(spacing: 0) {
            if model.configuringModel { ProgressView().controlSize(.small) }
            if canChoose {
                Button { choosing.toggle() } label: { label.padding(.leading, 8).padding(.trailing, displaysEffort ? 2 : 8).frame(height: 28).contentShape(Rectangle()) }
                    .buttonStyle(.plain).focusable(interactions: .edit).disabled(disabled)
                    .onKeyPress(keys: [.space, .return]) { _ in guard !disabled else { return .ignored }; choosing.toggle(); return .handled }
                    .keyboardShortcut("m", modifiers: [.command, .shift])
                    .accessibilityLabel("Model: \(title)").accessibilityIdentifier("model-picker-trigger")
                    .help("Choose model (⇧⌘M)")
                    .popover(isPresented: $choosing, arrowEdge: .top) {
                        ModelPicker(models: model.availableModels, selected: model.thread?.model) { choice in
                            let effort = model.thread?.effort.flatMap { choice.efforts.contains($0) ? $0 : nil }
                            apply(choice.id, effort: effort)
                        }.frame(width: 320, height: 346)
                    }
            } else { label.padding(.leading, 8).padding(.trailing, displaysEffort ? 2 : 8) }
            if canChoose, let current, !current.efforts.isEmpty {
                Button { choosingEffort.toggle() } label: { Text(model.thread?.effort?.capitalized ?? "Default").foregroundStyle(hovering || choosingEffort ? .primary : .secondary).padding(.leading, 2).padding(.trailing, 8).frame(height: 28).contentShape(Rectangle()) }
                    .buttonStyle(.plain).fixedSize().focusable(interactions: .edit)
                    .onKeyPress(keys: [.space, .return]) { _ in guard !disabled else { return .ignored }; choosingEffort.toggle(); return .handled }
                    .disabled(disabled).keyboardShortcut("e", modifiers: [.command, .shift])
                    .accessibilityLabel("Reasoning effort: \(model.thread?.effort ?? "default")")
                    .accessibilityIdentifier("effort-picker-trigger").help("Reasoning effort (⇧⌘E)")
                    .popover(isPresented: $choosingEffort, arrowEdge: .top) {
                        EffortPicker(efforts: current.efforts, selected: model.thread?.effort) { effort in apply(current.id, effort: effort) }
                    }
            } else if let effort = model.thread?.effort { Text(effort.capitalized).foregroundStyle(.secondary).padding(.leading, 2).padding(.trailing, 8) }
        }.font(.system(size: 14, weight: .medium)).lineLimit(1)
            .frame(height: 28).opacity(disabled ? 0.64 : 1)
            .background(canChoose && !disabled && (hovering || choosing || choosingEffort) ? Color.primary.opacity(0.07) : .clear, in: RoundedRectangle(cornerRadius: 6))
            .onHover { hovering = $0 }
            .onChange(of: model.thread?.id) { _, _ in choosing = false; choosingEffort = false }
    }
    private var label: some View {
        HStack(spacing: 6) {
            Image(nsImage: model.thread?.provider == "claude" ? CodeIcon.claude : CodeIcon.openAI).resizable().frame(width: 16, height: 16).foregroundStyle(model.thread?.provider == "claude" ? Color(red: 215/255, green: 119/255, blue: 87/255) : .secondary)
            Text(title).foregroundStyle(Color.primary.opacity(hovering || choosing ? 1 : 0.8))
        }.contentShape(Rectangle())
    }
    private func apply(_ id: String, effort: String?) {
        choosing = false; choosingEffort = false
        let threadID = model.thread?.id
        Task { guard model.thread?.id == threadID else { return }; await model.configureModel(id: id, effort: effort) }
    }
}

private struct EffortPicker: View {
    let efforts: [String]
    let selected: String?
    let choose: (String?) -> Void
    @State private var highlighted = 0
    @FocusState private var focused: Bool
    private var options: [String?] { [nil] + efforts.map(Optional.some) }
    var body: some View {
        VStack(spacing: 2) {
            ForEach(options.indices, id: \.self) { index in
                Button { choose(options[index]) } label: {
                    HStack(spacing: 8) {
                        Image(nsImage: CodeIcon.check).resizable().frame(width: 14, height: 14).opacity(options[index] == selected ? 1 : 0)
                        Text(options[index]?.capitalized ?? "Default")
                        Spacer(minLength: 0)
                    }.font(.system(size: 14)).padding(.horizontal, 8).frame(height: 32).contentShape(Rectangle())
                }.buttonStyle(.plain)
                    .accessibilityAddTraits(options[index] == selected ? .isSelected : [])
                    .background(highlighted == index ? Color.primary.opacity(0.07) : .clear, in: RoundedRectangle(cornerRadius: 6))
                    .onHover { inside in if inside { highlighted = index } }
            }
        }.padding(6).frame(width: 160).focusable().focusEffectDisabled().focused($focused)
            .accessibilityElement(children: .contain)
            .accessibilityIdentifier("effort-picker")
            .onAppear { highlighted = options.firstIndex(of: selected) ?? 0; focused = true }
            .onChange(of: efforts) { _, _ in highlighted = options.firstIndex(of: selected) ?? 0 }
            .onKeyPress(.downArrow) { highlighted = min(options.count - 1, highlighted + 1); return .handled }
            .onKeyPress(.upArrow) { highlighted = max(0, highlighted - 1); return .handled }
            .onKeyPress(.return) { if options.indices.contains(highlighted) { choose(options[highlighted]) }; return .handled }
    }
}

public struct ModelPicker: View {
    let models: [ChatModel]
    let selected: String?
    let choose: (ChatModel) -> Void
    @State private var query = ""
    @State private var highlighted: String?
    @State private var scrollRequest = 0
    @FocusState private var focused: Bool
    private var matches: [ChatModel] { models.filter { query.isEmpty || $0.title.localizedStandardContains(query) || $0.id.localizedStandardContains(query) } }
    public init(models: [ChatModel], selected: String?, choose: @escaping (ChatModel) -> Void) {
        self.models = models; self.selected = selected; self.choose = choose
    }
    public var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                Image(nsImage: CodeIcon.search).resizable().frame(width: 16, height: 16).foregroundStyle(.secondary)
                TextField("Search models…", text: $query).textFieldStyle(.plain).focused($focused).onSubmit(chooseHighlighted)
                    .accessibilityIdentifier("model-picker-search")
                    .onKeyPress(.downArrow) { move(1); return .handled }
                    .onKeyPress(.upArrow) { move(-1); return .handled }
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
                            }.buttonStyle(.plain).id(model.id)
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
        }.onAppear { focused = true; highlighted = matches.first { $0.id == selected }?.id ?? matches.first?.id; scrollRequest += 1 }
            .onChange(of: query) { _, _ in highlighted = matches.first?.id; scrollRequest += 1 }
    }
    private func move(_ direction: Int) {
        guard !matches.isEmpty else { return }
        let index = matches.firstIndex { $0.id == highlighted } ?? (direction > 0 ? -1 : matches.count)
        highlighted = matches[min(max(0, index + direction), matches.count - 1)].id
        scrollRequest += 1
    }
    private func chooseHighlighted() { if let choice = matches.first(where: { $0.id == highlighted }) { choose(choice) } }
}
