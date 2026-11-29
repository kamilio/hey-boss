import SwiftUI
import Observation

struct SearchThread: Decodable, Identifiable {
    let id: String
    let title: String
    let provider: String
    let status: String
    let updatedAt: Int64
    let projectId: String
    let projectTitle: String
    let path: String
    let environment: String
    let iconPath: String?
}

@MainActor @Observable final class CommandPaletteModel {
    enum More { case projects, threads }
    let store: HistoryStore
    var query = ""
    private(set) var projects: [Project] = []
    private(set) var threads: [SearchThread] = []
    private(set) var moreProjects = false
    private(set) var moreThreads = false
    private(set) var loading = false
    private(set) var error: String?
    private var loadedQuery: String?
    private var projectCursor: Project?
    private var threadCursor: SearchThread?
    private var generation = 0
    var resultsCurrent: Bool { query == loadedQuery }
    init(store: HistoryStore) { self.store = store }
    func load(more: More? = nil) async {
        guard more == nil || (!loading && resultsCurrent) else { return }
        generation += 1; let current = generation, search = query
        loading = true
        defer { if generation == current { loading = false } }
        do {
            var projectPage: Page<Project>?, threadPage: Page<SearchThread>?
            if more != .threads && !search.isEmpty {
                var request: [String: Any] = ["op": "projects", "query": search, "limit": 8]
                if more == .projects, let cursor = projectCursor { request["afterTitle"] = cursor.title; request["afterId"] = cursor.id }
                projectPage = try await store.call(request)
            }
            guard current == generation, query == search, !Task.isCancelled else { return }
            if more != .projects {
                var request: [String: Any] = ["op": "searchThreads", "query": search, "limit": 80]
                if more == .threads, let cursor = threadCursor { request["afterTime"] = cursor.updatedAt; request["afterId"] = cursor.id }
                threadPage = try await store.call(request)
            }
            guard current == generation, query == search, !Task.isCancelled else { return }
            if more == nil { projects = []; threads = []; moreProjects = false; moreThreads = false; projectCursor = nil; threadCursor = nil }
            if let page = projectPage {
                let existing = Dictionary(uniqueKeysWithValues: projects.enumerated().map { ($0.element.id, $0.offset) })
                for project in page.items {
                    if let index = existing[project.id] { projects[index] = project } else { projects.append(project) }
                }
                projectCursor = page.items.last ?? projectCursor; moreProjects = page.hasMore
            }
            if let page = threadPage {
                let existing = Dictionary(uniqueKeysWithValues: threads.enumerated().map { ($0.element.id, $0.offset) })
                for thread in page.items {
                    if let index = existing[thread.id] { threads[index] = thread } else { threads.append(thread) }
                }
                threadCursor = page.items.last ?? threadCursor; moreThreads = page.hasMore
            }
            loadedQuery = search; error = nil
        } catch { if current == generation, query == search { self.error = error.localizedDescription } }
    }
}

public struct CommandPalette: View {
    private enum Selection: Hashable { case newThread, allProjects, project(String), thread(String), moreProjects, moreThreads }
    @State private var model: CommandPaletteModel
    @State private var selection: Selection?
    @State private var scrollRequest = 0
    @FocusState private var focused: Bool
    @Environment(\.dismiss) private var dismiss
    private let open: (String) -> Void
    private let chooseProject: (Project?) -> Void
    private let newThread: () -> Void
    public init(store: HistoryStore, open: @escaping (String) -> Void, chooseProject: @escaping (Project?) -> Void, newThread: @escaping () -> Void) {
        _model = State(initialValue: CommandPaletteModel(store: store))
        self.open = open; self.chooseProject = chooseProject; self.newThread = newThread
    }
    private var actions: [Selection] {
        var result: [Selection] = []
        if model.query.isEmpty || "New thread".localizedStandardContains(model.query) { result.append(.newThread) }
        if model.query.isEmpty || "All projects".localizedStandardContains(model.query) { result.append(.allProjects) }
        return result
    }
    private var choices: [Selection] {
        actions + model.projects.map { .project($0.id) } + (model.moreProjects ? [.moreProjects] : []) + model.threads.map { .thread($0.id) } + (model.moreThreads ? [.moreThreads] : [])
    }
    public var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                Image(nsImage: CodeIcon.search).resizable().frame(width: 16, height: 16).foregroundStyle(.secondary)
                TextField("Search commands, projects, and threads…", text: $model.query)
                    .textFieldStyle(.plain).font(.system(size: 14)).focused($focused).onSubmit(activateSelection)
                    .accessibilityIdentifier("command-palette-search")
                    .onKeyPress(.downArrow) { move(1); return .handled }
                    .onKeyPress(.upArrow) { move(-1); return .handled }
            }.padding(.horizontal, 16).frame(height: 48)
            Divider().opacity(0.5).padding(.horizontal, 16)
            ScrollViewReader { scroll in
                List {
                    if !actions.isEmpty {
                        heading("Actions")
                        if actions.contains(.newThread) { row(.newThread, title: "New thread", icon: CodeIcon.newThread, shortcut: "⌘N") }
                        if actions.contains(.allProjects) { row(.allProjects, title: "All projects", icon: CodeIcon.folder) }
                    }
                    if !model.projects.isEmpty {
                        heading("Projects")
                        ForEach(model.projects) { project in
                            row(.project(project.id), title: project.title, detail: [project.environment, project.path].filter { !$0.isEmpty }.joined(separator: " · "), icon: CodeIcon.folder, project: project)
                        }
                        if model.moreProjects { row(.moreProjects, title: "More projects…", icon: CodeIcon.folder).disabled(model.loading) }
                    }
                    if !model.threads.isEmpty {
                        heading(model.query.isEmpty ? "Recent Threads" : "Threads")
                        ForEach(model.threads) { thread in
                            row(.thread(thread.id), title: thread.title, detail: [thread.projectTitle, thread.environment, thread.provider == "codex" ? "Codex" : "Claude"].filter { !$0.isEmpty }.joined(separator: " · "), icon: CodeIcon.conversation)
                        }
                        if model.moreThreads { row(.moreThreads, title: "More threads…", icon: CodeIcon.conversation).disabled(model.loading) }
                    }
                }.listStyle(.plain).scrollContentBackground(.hidden).environment(\.defaultMinListRowHeight, 28)
                    .padding(.vertical, 8)
                    .overlay(alignment: .top) {
                        if model.resultsCurrent && choices.isEmpty { Text("No results found").font(.system(size: 14)).foregroundStyle(.secondary).padding(16) }
                    }
                    .onChange(of: scrollRequest) { _, _ in if let selection { scroll.scrollTo(selection) } }
            }
            if let error = model.error { Text(error).font(.system(size: 12)).foregroundStyle(.red).padding(12) }
            Divider().opacity(0.5)
            HStack(spacing: 5) {
                Text("↑ ↓").padding(.horizontal, 4).background(.primary.opacity(0.06), in: RoundedRectangle(cornerRadius: 3)); Text("Navigate").padding(.trailing, 8)
                Text("Enter").padding(.horizontal, 4).background(.primary.opacity(0.06), in: RoundedRectangle(cornerRadius: 3)); Text("Select").padding(.trailing, 8)
                Button { dismiss() } label: { HStack(spacing: 4) { Text("Esc").padding(.horizontal, 4).background(.primary.opacity(0.06), in: RoundedRectangle(cornerRadius: 3)); Text("Close") } }.buttonStyle(.plain).keyboardShortcut(.cancelAction)
                Spacer()
                if model.loading { ProgressView().controlSize(.small) }
            }.font(.system(size: 12)).foregroundStyle(.secondary).padding(.horizontal, 16).frame(height: 40).background(.primary.opacity(0.025))
        }.frame(width: 576, height: 420).background(Color(nsColor: CodeColor.popover), in: RoundedRectangle(cornerRadius: 12))
            .presentationBackground(.clear).presentationCornerRadius(12)
            .task { focused = true }
            .task(id: model.query) {
                try? await Task.sleep(for: .milliseconds(100)); guard !Task.isCancelled else { return }
                await model.load(); guard model.resultsCurrent, !Task.isCancelled else { return }; selection = choices.first; scrollRequest += 1
            }
            .onExitCommand { dismiss() }
            .accessibilityIdentifier("command-palette")
    }
    private func heading(_ title: String) -> some View {
        Text(title).font(.system(size: 12, weight: .medium)).foregroundStyle(.secondary)
            .frame(maxWidth: .infinity, alignment: .leading).frame(height: 28)
            .accessibilityAddTraits(.isHeader)
            .listRowInsets(EdgeInsets(top: 0, leading: 8, bottom: 0, trailing: 8)).listRowSeparator(.hidden)
    }
    private func row(_ value: Selection, title: String, detail: String? = nil, icon: NSImage, shortcut: String? = nil, project: Project? = nil) -> some View {
        Button { activate(value) } label: {
            HStack(spacing: 8) {
                if let project { ProjectIcon(project: project).frame(width: 16, height: 16) }
                else { Image(nsImage: icon).resizable().frame(width: 16, height: 16).foregroundStyle(.secondary) }
                VStack(alignment: .leading, spacing: 2) {
                    Text(title).font(.system(size: 14)).lineLimit(1)
                    if let detail { Text(detail).font(.system(size: 12)).foregroundStyle(.secondary).lineLimit(1) }
                }
                Spacer(minLength: 8)
                if let shortcut { Text(shortcut).font(.system(size: 12)).foregroundStyle(.secondary) }
            }.padding(.horizontal, 8).frame(maxWidth: .infinity, alignment: .leading).frame(height: detail == nil ? 32 : 50).contentShape(Rectangle())
        }.buttonStyle(.plain).id(value)
            .accessibilityAddTraits(selection == value ? .isSelected : [])
            .listRowInsets(EdgeInsets(top: 0, leading: 0, bottom: 0, trailing: 0)).listRowSeparator(.hidden)
            .listRowBackground(RoundedRectangle(cornerRadius: 4).fill(Color.primary.opacity(selection == value ? 0.09 : 0)).padding(.horizontal, 8))
            .onHover { inside in if inside && model.resultsCurrent { selection = value } }
    }
    private func move(_ direction: Int) {
        guard model.resultsCurrent else { return }
        let entries = choices
        guard !entries.isEmpty else { return }
        let index = selection.flatMap { entries.firstIndex(of: $0) } ?? (direction > 0 ? -1 : entries.count)
        selection = entries[min(max(0, index + direction), entries.count - 1)]; scrollRequest += 1
    }
    private func activateSelection() { if let selection { activate(selection) } }
    private func activate(_ selection: Selection) {
        guard model.resultsCurrent else { return }
        switch selection {
        case .newThread: dismiss(); newThread()
        case .allProjects: dismiss(); chooseProject(nil)
        case .project(let id): if let project = model.projects.first(where: { $0.id == id }) { dismiss(); chooseProject(project) }
        case .thread(let id): if model.threads.contains(where: { $0.id == id }) { dismiss(); open(id) }
        case .moreProjects: loadMore(.projects)
        case .moreThreads: loadMore(.threads)
        }
    }
    private func loadMore(_ more: CommandPaletteModel.More) {
        Task {
            guard model.resultsCurrent, !model.loading else { return }
            let query = model.query, count = more == .projects ? model.projects.count : model.threads.count
            let loadingRow: Selection = more == .projects ? .moreProjects : .moreThreads
            let index = choices.firstIndex(of: loadingRow) ?? 0
            await model.load(more: more)
            guard model.resultsCurrent, model.query == query, selection == loadingRow else { return }
            if more == .projects, model.projects.count > count { selection = .project(model.projects[count].id) }
            else if more == .threads, model.threads.count > count { selection = .thread(model.threads[count].id) }
            else {
                let entries = choices
                if !entries.contains(loadingRow) { selection = entries.isEmpty ? nil : entries[min(index, entries.count - 1)] }
            }
            scrollRequest += 1
        }
    }
}
