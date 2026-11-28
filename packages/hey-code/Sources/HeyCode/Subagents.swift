import SwiftUI

public struct SubagentList: View {
    @State private var model: SubagentListModel
    @State private var selection: String?
    @FocusState private var searchFocused: Bool
    private let open: (String) -> Void
    public init(store: HistoryStore, parentID: String, open: @escaping (String) -> Void) {
        _model = State(initialValue: SubagentListModel(store: store, parentID: parentID)); self.open = open
    }
    public var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text("Subagents").font(.system(size: 14, weight: .semibold)); Spacer()
                Button { Task { await model.load() } } label: { Image(nsImage: CodeIcon.refresh).resizable().frame(width: 16, height: 16) }
                    .buttonStyle(.plain).help("Refresh subagents").accessibilityLabel("Refresh subagents").disabled(model.loading)
            }.padding(18)
            HStack { Image(nsImage: CodeIcon.search).resizable().frame(width: 16, height: 16).foregroundStyle(.secondary); TextField("Find a subagent…", text: $model.search).textFieldStyle(.plain).focused($searchFocused).onSubmit(chooseSelection)
                    .onKeyPress(.downArrow) { moveSelection(1); return .handled }
                    .onKeyPress(.upArrow) { moveSelection(-1); return .handled }
            }
                .padding(10).background(.primary.opacity(0.045), in: RoundedRectangle(cornerRadius: 9)).padding(.horizontal, 14)
            ScrollViewReader { scroll in
                List(selection: $selection) {
                    ForEach(model.items) { child in
                        Button { if model.resultsCurrent { open(child.id) } } label: {
                            HStack(spacing: 10) {
                                Image(nsImage: CodeIcon.branch).resizable().frame(width: 16, height: 16).foregroundStyle(.teal)
                                VStack(alignment: .leading, spacing: 4) {
                                    Text(child.title).font(.system(size: 14, weight: .medium)).lineLimit(1)
                                    Text("\(child.provider == "codex" ? "Codex" : "Claude") · \(child.status)").font(.system(size: 12)).foregroundStyle(.secondary)
                                }
                                Spacer()
                            }
                            .padding(.vertical, 6).contentShape(Rectangle())
                        }.buttonStyle(.plain).tag(child.id).accessibilityIdentifier("subagent-\(child.id)")
                    }
                    if model.hasMore { Button("More subagents") { Task { await model.load(append: true) } }.disabled(model.loading) }
                }.listStyle(.plain).scrollContentBackground(.hidden)
                .onChange(of: selection) { _, selection in if let selection { scroll.scrollTo(selection) } }
            }
            if model.resultsCurrent && model.items.isEmpty && !model.loading && model.error == nil { Text("No subagents found").font(.caption).foregroundStyle(.secondary).padding(12) }
            if let error = model.error { Text(error).font(.caption).foregroundStyle(.red).padding(12) }
            Divider()
            HStack {
                Text("\(model.items.count) loaded").font(.system(size: 12)).foregroundStyle(.secondary)
                if model.loading { ProgressView().controlSize(.small) }
                Spacer()
                Button("Open", action: chooseSelection).keyboardShortcut(.defaultAction).disabled(model.items.isEmpty || !model.resultsCurrent)
            }.padding(12)
        }.task { searchFocused = true }.task(id: model.search) {
            try? await Task.sleep(for: .milliseconds(100)); guard !Task.isCancelled else { return }
            await model.load(); selection = model.items.first?.id
        }.accessibilityIdentifier("subagent-selector")
    }
    private func moveSelection(_ direction: Int) {
        guard model.resultsCurrent, !model.items.isEmpty else { return }
        let index = model.items.firstIndex { $0.id == selection } ?? (direction > 0 ? -1 : model.items.count)
        selection = model.items[min(max(0, index + direction), model.items.count - 1)].id
    }
    private func chooseSelection() {
        guard model.resultsCurrent else { return }
        if let child = model.items.first(where: { $0.id == selection }) ?? model.items.first { open(child.id) }
    }
}
