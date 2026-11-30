import SwiftUI
import AppKit

enum SubagentSelection: Hashable { case child(String), more }

public struct SubagentList: View {
    @State private var model: SubagentListModel
    @State private var selection: SubagentSelection?
    @State private var scrollRequest = 0
    @State private var keyboardPointerPosition: NSPoint?
    private let open: (String) -> Void
    public init(store: HistoryStore, parentID: String, open: @escaping (String) -> Void) {
        _model = State(initialValue: SubagentListModel(store: store, parentID: parentID)); self.open = open
    }
    public var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text("Subagents").font(.system(size: 14, weight: .medium)); Spacer()
                Button(action: refresh) { Image(nsImage: CodeIcon.refresh).resizable().frame(width: 16, height: 16) }
                    .buttonStyle(.plain).help("Refresh subagents").accessibilityLabel("Refresh subagents").accessibilityIdentifier("subagent-refresh").disabled(model.loading)
            }.padding(.horizontal, 16).frame(height: 44)
            HStack(spacing: 8) { Image(nsImage: CodeIcon.search).resizable().frame(width: 16, height: 16).foregroundStyle(.secondary)
                PickerSearchField(text: $model.search, label: "Find a subagent", placeholder: "Find a subagent…", identifier: "subagent-search", command: command)
            }
                .padding(.horizontal, 16).frame(height: 40)
            Divider().opacity(0.5).padding(.horizontal, 16)
            SubagentRows(items: model.items, indices: model.indices, revision: model.revision, hasMore: model.hasMore, loading: model.loading, resultsCurrent: model.resultsCurrent, selection: selection, scrollRequest: scrollRequest, choose: { value in selection = value; chooseSelection() }, hover: hover)
                .padding(8)
                .overlay(alignment: .top) {
                    if model.resultsCurrent && model.items.isEmpty && !model.loading && model.error == nil { Text("No subagents found").font(.system(size: 14)).foregroundStyle(.secondary).padding(16) }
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
            .task(id: model.search) {
                try? await Task.sleep(for: .milliseconds(100)); guard !Task.isCancelled else { return }
                await model.load(); guard model.resultsCurrent, !Task.isCancelled else { return }
                selection = model.items.first.map { .child($0.id) }; scrollRequest += 1
            }.accessibilityIdentifier("subagent-selector")
    }
    private func command(_ command: Selector) -> Bool {
        switch command {
        case #selector(NSResponder.moveDown(_:)): moveSelection(1)
        case #selector(NSResponder.moveUp(_:)): moveSelection(-1)
        case #selector(NSResponder.insertNewline(_:)): chooseSelection()
        default: return false
        }
        return true
    }
    private func hover(_ value: SubagentSelection?, pointer: NSPoint) {
        guard let value, model.resultsCurrent, keyboardPointerPosition == nil || keyboardPointerPosition != pointer else { return }
        keyboardPointerPosition = nil
        if selection != value { selection = value }
    }
    private func moveSelection(_ direction: Int) {
        guard model.resultsCurrent else { return }
        let count = model.items.count + (model.hasMore ? 1 : 0)
        guard count > 0 else { return }
        let index: Int?
        switch selection {
        case .child(let id): index = model.indices[id]
        case .more: index = model.hasMore ? model.items.count : nil
        case nil: index = nil
        }
        let next = min(max(0, (index ?? (direction > 0 ? -1 : count)) + direction), count - 1)
        keyboardPointerPosition = NSEvent.mouseLocation
        selection = next < model.items.count ? .child(model.items[next].id) : .more; scrollRequest += 1
    }
    private func chooseSelection() {
        guard model.resultsCurrent else { return }
        switch selection {
        case .child(let id): if model.indices[id] != nil { open(id) }
        case .more: loadMore()
        case nil: break
        }
    }
    private func refresh() {
        Task {
            let query = model.search
            await model.load()
            guard model.resultsCurrent, model.search == query, model.error == nil else { return }
            let valid: Bool
            switch selection {
            case .child(let id): valid = model.indices[id] != nil
            case .more: valid = model.hasMore
            case nil: valid = false
            }
            if !valid { selection = model.items.first.map { .child($0.id) } }
            scrollRequest += 1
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
