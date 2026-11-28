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
                Text("Subagents").font(.system(size: 14, weight: .medium)); Spacer()
                Button { Task { await model.load() } } label: { Image(nsImage: CodeIcon.refresh).resizable().frame(width: 16, height: 16) }
                    .buttonStyle(.plain).help("Refresh subagents").accessibilityLabel("Refresh subagents").disabled(model.loading)
            }.padding(.horizontal, 16).frame(height: 44)
            HStack(spacing: 8) { Image(nsImage: CodeIcon.search).resizable().frame(width: 16, height: 16).foregroundStyle(.secondary); TextField("Find a subagent…", text: $model.search).textFieldStyle(.plain).font(.system(size: 14)).focused($searchFocused).onSubmit(chooseSelection)
                    .onKeyPress(.downArrow) { moveSelection(1); return .handled }
                    .onKeyPress(.upArrow) { moveSelection(-1); return .handled }
            }
                .padding(.horizontal, 16).frame(height: 40)
            Divider().opacity(0.5).padding(.horizontal, 16)
            ScrollViewReader { scroll in
                List {
                    ForEach(model.items) { child in
                        Button { if model.resultsCurrent { open(child.id) } } label: {
                            HStack(spacing: 8) {
                                Image(nsImage: CodeIcon.branch).resizable().frame(width: 16, height: 16).foregroundStyle(.secondary)
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(child.title).font(.system(size: 14)).lineLimit(1)
                                    Text("\(child.provider == "codex" ? "Codex" : "Claude") · \(child.status)").font(.system(size: 12)).foregroundStyle(.secondary)
                                }
                                Spacer()
                            }
                            .padding(.horizontal, 8).frame(maxWidth: .infinity, alignment: .leading).frame(height: 50).contentShape(Rectangle())
                        }.buttonStyle(.plain).id(child.id).accessibilityIdentifier("subagent-\(child.id)")
                            .accessibilityAddTraits(selection == child.id ? .isSelected : [])
                            .listRowInsets(EdgeInsets(top: 0, leading: 0, bottom: 0, trailing: 0)).listRowSeparator(.hidden)
                            .listRowBackground(RoundedRectangle(cornerRadius: 4).fill(Color.primary.opacity(selection == child.id ? 0.09 : 0)).padding(.horizontal, 8))
                            .onHover { inside in if inside && model.resultsCurrent { selection = child.id } }
                    }
                    if model.hasMore { Button("More subagents") { Task { await model.load(append: true) } }.disabled(model.loading) }
                }.listStyle(.plain).scrollContentBackground(.hidden).environment(\.defaultMinListRowHeight, 32)
                .padding(.vertical, 8)
                .overlay(alignment: .top) {
                    if model.resultsCurrent && model.items.isEmpty && !model.loading && model.error == nil { Text("No subagents found").font(.system(size: 14)).foregroundStyle(.secondary).padding(16) }
                }
                .onChange(of: selection) { _, selection in if let selection { scroll.scrollTo(selection) } }
            }
            if let error = model.error { Text(error).font(.caption).foregroundStyle(.red).padding(12) }
            Divider().opacity(0.5)
            HStack {
                Text("\(model.items.count) loaded").font(.system(size: 12)).foregroundStyle(.secondary)
                if model.loading { ProgressView().controlSize(.small) }
                Spacer()
                Button("Open", action: chooseSelection).keyboardShortcut(.defaultAction).disabled(model.items.isEmpty || !model.resultsCurrent)
            }.padding(.horizontal, 16).padding(.vertical, 12)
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
