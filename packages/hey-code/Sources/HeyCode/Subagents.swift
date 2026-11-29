import SwiftUI

public struct SubagentList: View {
    private enum Selection: Hashable { case child(String), more }
    @State private var model: SubagentListModel
    @State private var selection: Selection?
    @State private var scrollRequest = 0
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
                        }.buttonStyle(.plain).id(Selection.child(child.id)).accessibilityIdentifier("subagent-\(child.id)")
                            .accessibilityAddTraits(selection == .child(child.id) ? .isSelected : [])
                            .listRowInsets(EdgeInsets(top: 0, leading: 0, bottom: 0, trailing: 0)).listRowSeparator(.hidden)
                            .listRowBackground(RoundedRectangle(cornerRadius: 4).fill(Color.primary.opacity(selection == .child(child.id) ? 0.09 : 0)).padding(.horizontal, 8))
                            .onHover { inside in if inside && model.resultsCurrent { selection = .child(child.id) } }
                    }
                    if model.hasMore {
                        Button(action: loadMore) { HStack(spacing: 8) { Image(nsImage: CodeIcon.more).resizable().frame(width: 16, height: 16).foregroundStyle(.secondary); Text("More subagents").font(.system(size: 14)); Spacer() }
                                .padding(.horizontal, 8).frame(maxWidth: .infinity, alignment: .leading).frame(height: 32).contentShape(Rectangle())
                        }.buttonStyle(.plain).disabled(model.loading || !model.resultsCurrent).id(Selection.more)
                            .accessibilityAddTraits(selection == .more ? .isSelected : [])
                            .listRowInsets(EdgeInsets(top: 0, leading: 0, bottom: 0, trailing: 0)).listRowSeparator(.hidden)
                            .listRowBackground(RoundedRectangle(cornerRadius: 4).fill(Color.primary.opacity(selection == .more ? 0.09 : 0)).padding(.horizontal, 8))
                            .onHover { inside in if inside && model.resultsCurrent { selection = .more } }
                    }
                }.listStyle(.plain).scrollContentBackground(.hidden).environment(\.defaultMinListRowHeight, 32)
                .padding(.vertical, 8)
                .overlay(alignment: .top) {
                    if model.resultsCurrent && model.items.isEmpty && !model.loading && model.error == nil { Text("No subagents found").font(.system(size: 14)).foregroundStyle(.secondary).padding(16) }
                }
                .onChange(of: scrollRequest) { _, _ in if let selection { scroll.scrollTo(selection) } }
            }
            if let error = model.error { Text(error).font(.caption).foregroundStyle(.red).padding(12) }
            Divider().opacity(0.5)
            HStack {
                Text("\(model.items.count) loaded").font(.system(size: 12)).foregroundStyle(.secondary)
                if model.loading { ProgressView().controlSize(.small) }
                Spacer()
                Button(selection == .more ? "Load more" : "Open", action: chooseSelection).keyboardShortcut(.defaultAction).disabled(model.items.isEmpty || !model.resultsCurrent || (selection == .more && model.loading))
            }.padding(.horizontal, 16).padding(.vertical, 12)
        }.background(Color(nsColor: CodeColor.popover)).presentationBackground(Color(nsColor: CodeColor.popover))
            .task { searchFocused = true }.task(id: model.search) {
                try? await Task.sleep(for: .milliseconds(100)); guard !Task.isCancelled else { return }
                await model.load(); guard model.resultsCurrent, !Task.isCancelled else { return }
                selection = model.items.first.map { .child($0.id) }; scrollRequest += 1
            }.accessibilityIdentifier("subagent-selector")
    }
    private func moveSelection(_ direction: Int) {
        guard model.resultsCurrent else { return }
        let choices = model.items.map { Selection.child($0.id) } + (model.hasMore ? [.more] : [])
        guard !choices.isEmpty else { return }
        let index = selection.flatMap { choices.firstIndex(of: $0) } ?? (direction > 0 ? -1 : choices.count)
        selection = choices[min(max(0, index + direction), choices.count - 1)]; scrollRequest += 1
    }
    private func chooseSelection() {
        guard model.resultsCurrent else { return }
        switch selection {
        case .child(let id): if model.items.contains(where: { $0.id == id }) { open(id) }
        case .more: loadMore()
        case nil: break
        }
    }
    private func loadMore() {
        Task {
            guard model.resultsCurrent, !model.loading, model.hasMore else { return }
            let query = model.search, count = model.items.count
            await model.load(append: true)
            guard model.resultsCurrent, model.search == query, selection == .more else { return }
            if model.items.count > count { selection = .child(model.items[count].id) }
            else if !model.hasMore { selection = model.items.last.map { .child($0.id) } }
            scrollRequest += 1
        }
    }
}
