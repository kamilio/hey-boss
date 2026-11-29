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
    let currentProjectID: String?
    var query = "" { didSet { if query != oldValue { generation += 1; loading = false } } }
    private(set) var projectsOnly: Bool { didSet { if projectsOnly != oldValue { generation += 1; loading = false } } }
    private(set) var projects: [Project] = []
    private(set) var threads: [SearchThread] = []
    private(set) var moreProjects = false
    private(set) var moreThreads = false
    private(set) var loading = false
    private(set) var error: String?
    private(set) var loadedQuery: String?
    private var loadedProjectsOnly: Bool?
    private var currentProject: Project?
    private var projectCursor: Project?
    private var threadCursor: SearchThread?
    private var generation = 0
    var resultsCurrent: Bool { query == loadedQuery && projectsOnly == loadedProjectsOnly }
    var visibleProjects: [Project] {
        guard loadedProjectsOnly == true, loadedQuery?.isEmpty == true, let currentProject else { return projects }
        return [currentProject] + projects.filter { $0.id != currentProject.id }
    }
    init(store: HistoryStore, currentProjectID: String? = nil, startsWithProjects: Bool = false) {
        self.store = store; self.currentProjectID = currentProjectID; projectsOnly = startsWithProjects
    }
    func back() { projectsOnly = false; query = "" }
    func cancel() { generation += 1; loading = false }
    func beginNewThread() async -> String? {
        guard resultsCurrent, !loading else { return nil }
        generation += 1; let current = generation, search = query, mode = projectsOnly
        loading = true
        defer { if generation == current { loading = false } }
        do {
            let page: Page<Project> = try await store.call(["op": "projects", "limit": 2])
            guard current == generation, query == search, projectsOnly == mode, !Task.isCancelled else { return nil }
            if page.items.count == 1, !page.hasMore { return page.items[0].id }
            projectsOnly = true; query = ""; error = nil
        } catch is CancellationError {
        } catch { if current == generation { self.error = error.localizedDescription } }
        return nil
    }
    func load(more: More? = nil) async {
        guard more == nil || (!loading && resultsCurrent) else { return }
        guard !projectsOnly || more != .threads else { return }
        generation += 1; let current = generation, search = query, mode = projectsOnly
        loading = true
        defer { if generation == current { loading = false } }
        do {
            var projectPage: Page<Project>?, threadPage: Page<SearchThread>?, pinned = currentProject
            if more != .threads && (mode || !search.isEmpty) {
                var request: [String: Any] = ["op": "projects", "query": search, "limit": mode ? 80 : 8]
                if more == .projects, let cursor = projectCursor { request["afterTitle"] = cursor.title; request["afterId"] = cursor.id }
                projectPage = try await store.call(request)
            }
            guard current == generation, query == search, projectsOnly == mode, !Task.isCancelled else { return }
            if mode, search.isEmpty, let currentProjectID {
                if let refreshed = projectPage?.items.first(where: { $0.id == currentProjectID }) { pinned = refreshed }
                else if more == nil {
                    struct Lookup: Decodable { let project: Project? }
                    let lookup: Lookup = try await store.call(["op": "project", "id": currentProjectID])
                    pinned = lookup.project
                }
            } else { pinned = nil }
            guard current == generation, query == search, projectsOnly == mode, !Task.isCancelled else { return }
            if !mode && more != .projects {
                var request: [String: Any] = ["op": "searchThreads", "query": search, "limit": 80]
                if more == .threads, let cursor = threadCursor { request["afterTime"] = cursor.updatedAt; request["afterId"] = cursor.id }
                threadPage = try await store.call(request)
            }
            guard current == generation, query == search, projectsOnly == mode, !Task.isCancelled else { return }
            if more == nil { projects = []; threads = []; moreProjects = false; moreThreads = false; projectCursor = nil; threadCursor = nil }
            if let page = projectPage {
                let existing = Dictionary(uniqueKeysWithValues: projects.enumerated().map { ($0.element.id, $0.offset) })
                var merged = projects
                for project in page.items {
                    if let index = existing[project.id] { merged[index] = project } else { merged.append(project) }
                }
                projects = merged; projectCursor = page.items.last ?? projectCursor; moreProjects = page.hasMore
            }
            if let page = threadPage {
                let existing = Dictionary(uniqueKeysWithValues: threads.enumerated().map { ($0.element.id, $0.offset) })
                var merged = threads
                for thread in page.items {
                    if let index = existing[thread.id] { merged[index] = thread } else { merged.append(thread) }
                }
                threads = merged; threadCursor = page.items.last ?? threadCursor; moreThreads = page.hasMore
            }
            currentProject = pinned; loadedQuery = search; loadedProjectsOnly = mode; error = nil
        } catch is CancellationError {
        } catch { if current == generation, query == search, projectsOnly == mode { self.error = error.localizedDescription } }
    }
}

public struct CommandPalette: View {
    private enum Selection: Hashable { case newThread, allProjects, project(String), thread(String), moreProjects, moreThreads }
    @State private var model: CommandPaletteModel
    @State private var selection: Selection?
    @State private var keyboardPointerPosition: NSPoint? = NSEvent.mouseLocation
    @State private var scrollRequest = 0
    @State private var searchFocusRequest = 0
    @Environment(\.dismiss) private var dismiss
    private let open: (String) -> Void
    private let chooseProject: (Project?) -> Void
    private let newThread: (String?) -> Void
    public init(store: HistoryStore, currentProjectID: String? = nil, startsWithProjects: Bool = false, open: @escaping (String) -> Void, chooseProject: @escaping (Project?) -> Void, newThread: @escaping (String?) -> Void) {
        _model = State(initialValue: CommandPaletteModel(store: store, currentProjectID: currentProjectID, startsWithProjects: startsWithProjects))
        self.open = open; self.chooseProject = chooseProject; self.newThread = newThread
    }
    private var actions: [Selection] {
        guard !model.projectsOnly else { return [] }
        var result: [Selection] = []
        if model.query.isEmpty || "New thread in…".localizedStandardContains(model.query) { result.append(.newThread) }
        if model.query.isEmpty || "All projects".localizedStandardContains(model.query) { result.append(.allProjects) }
        return result
    }
    private var choices: [Selection] {
        actions + model.visibleProjects.map { .project($0.id) } + (model.moreProjects ? [.moreProjects] : []) + (model.projectsOnly ? [] : model.threads.map { .thread($0.id) } + (model.moreThreads ? [.moreThreads] : []))
    }
    private var height: CGFloat {
        let projectCount = model.visibleProjects.count, threadCount = model.projectsOnly ? 0 : model.threads.count
        let headings = (actions.isEmpty ? 0 : 1) + (model.projectsOnly || projectCount > 0 ? 1 : 0) + (threadCount > 0 ? 1 : 0)
        let more = (model.moreProjects ? 1 : 0) + (!model.projectsOnly && model.moreThreads ? 1 : 0)
        let rows = headings * 28 + (actions.count + more) * 32 + (projectCount + threadCount) * 48
        return min(420, 48 + 16 + CGFloat(max(choices.isEmpty ? 96 : 0, rows)) + 41 + 2 + (model.error == nil ? 0 : 40))
    }
    public var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                if model.projectsOnly {
                    Button(action: back) { Image(nsImage: CodeIcon.send).resizable().frame(width: 16, height: 16).rotationEffect(.degrees(-90)) }
                        .buttonStyle(.plain).foregroundStyle(Color(nsColor: CodeColor.mutedText)).accessibilityLabel("Back to commands")
                } else { Image(nsImage: CodeIcon.search).resizable().frame(width: 16, height: 16).foregroundStyle(Color(nsColor: CodeColor.mutedText)) }
                PickerSearchField(text: $model.query, label: "Search", identifier: "command-palette-search", focusRequest: searchFocusRequest, command: searchCommand).frame(maxWidth: .infinity)
            }.padding(.horizontal, 16).frame(height: 48)
            ScrollViewReader { scroll in
                List {
                    if !actions.isEmpty {
                        heading("Actions")
                        if actions.contains(.newThread) { row(.newThread, title: "New thread in…", icon: CodeIcon.newThread, shortcut: "⌘N") }
                        if actions.contains(.allProjects) { row(.allProjects, title: "All projects", icon: CodeIcon.folder) }
                    }
                    if model.projectsOnly || !model.visibleProjects.isEmpty {
                        heading("Projects")
                        ForEach(model.visibleProjects) { project in
                            row(.project(project.id), title: project.title, detail: model.projectsOnly ? [project.id == model.currentProjectID ? "Current" : "", project.environment.isEmpty ? "Local" : project.environment, project.path].filter { !$0.isEmpty }.joined(separator: " · ") : [project.environment, project.path].filter { !$0.isEmpty }.joined(separator: " · "), icon: CodeIcon.folder, project: project)
                        }
                        if model.moreProjects { row(.moreProjects, title: "More projects…", icon: CodeIcon.folder).disabled(model.loading) }
                    }
                    if !model.projectsOnly && !model.threads.isEmpty {
                        heading(model.query.isEmpty ? "Recent Threads" : "Threads")
                        ForEach(model.threads) { thread in
                            row(.thread(thread.id), title: thread.title, detail: [thread.projectTitle, thread.environment, thread.provider == "codex" ? "Codex" : "Claude"].filter { !$0.isEmpty }.joined(separator: " · "), icon: CodeIcon.conversation)
                        }
                        if model.moreThreads { row(.moreThreads, title: "More threads…", icon: CodeIcon.conversation).disabled(model.loading) }
                    }
                }.id((model.projectsOnly ? "projects:" : "main:") + (model.loadedQuery ?? "")).listStyle(.plain).scrollContentBackground(.hidden).environment(\.defaultMinListRowHeight, 28)
                    .padding(.vertical, 8)
                    .overlay(alignment: .top) {
                        if model.resultsCurrent && choices.isEmpty { Text("No results found").font(.system(size: 14)).foregroundStyle(Color(nsColor: CodeColor.mutedText)).padding(.horizontal, 16).padding(.top, model.projectsOnly ? 44 : 16) }
                    }
                    .onChange(of: scrollRequest) { _, _ in if let selection { scroll.scrollTo(selection) } }
            }
            if let error = model.error { Text(error).font(.system(size: 12)).foregroundStyle(.red).padding(12) }
            Divider().opacity(0.5)
            HStack(spacing: 12) {
                HStack(spacing: 4) { keycap("↑"); keycap("↓"); Text("Navigate") }
                HStack(spacing: 4) { keycap("Enter"); Text("Select") }
                if model.projectsOnly {
                    Button(action: back) { HStack(spacing: 4) { keycap("Backspace"); Text("Back") } }.buttonStyle(.plain)
                }
                Button(action: close) { HStack(spacing: 4) { keycap("Esc"); Text("Close") } }.buttonStyle(.plain).keyboardShortcut(.cancelAction)
                Spacer()
                if model.loading { ProgressView().controlSize(.small) }
            }.font(.system(size: 14, weight: .medium)).foregroundStyle(Color(nsColor: CodeColor.mutedText)).padding(.horizontal, 16).frame(height: 40).background(Color(nsColor: CodeColor.text).opacity(0.025))
        }.frame(width: 576, height: height).foregroundStyle(Color(nsColor: CodeColor.text)).background(Color(nsColor: CodeColor.popover), in: RoundedRectangle(cornerRadius: 16))
            .overlay(RoundedRectangle(cornerRadius: 16).strokeBorder(Color(nsColor: .separatorColor).opacity(0.5), lineWidth: 1))
            .presentationBackground(.clear).presentationCornerRadius(16)
            .background(PaletteWindow { close(); newThread(nil) })
            .onChange(of: model.query) { _, _ in keyboardPointerPosition = NSEvent.mouseLocation }
            .task(id: (model.projectsOnly ? "projects:" : "main:") + model.query) {
                if !model.query.isEmpty { try? await Task.sleep(for: .milliseconds(100)) }
                guard !Task.isCancelled else { return }
                await model.load(); guard model.resultsCurrent, !Task.isCancelled else { return }; selection = model.projectsOnly ? nil : choices.first; scrollRequest += 1
            }
            .onExitCommand(perform: close)
            .onDisappear { model.cancel() }
            .accessibilityIdentifier("command-palette")
    }
    private func heading(_ title: String) -> some View {
        Text(title).font(.system(size: 12, weight: .medium)).foregroundStyle(Color(nsColor: CodeColor.mutedText))
            .frame(maxWidth: .infinity, alignment: .leading).frame(height: 28)
            .accessibilityAddTraits(.isHeader)
            .listRowInsets(EdgeInsets(top: 0, leading: 8, bottom: 0, trailing: 8)).listRowSeparator(.hidden)
    }
    private func keycap(_ label: String) -> some View {
        Group {
            if label == "↑" || label == "↓" { Image(nsImage: CodeIcon.send).resizable().frame(width: 12, height: 12).rotationEffect(.degrees(label == "↑" ? 0 : 180)).accessibilityLabel(label) }
            else { Text(label) }
        }.font(.system(size: 12, weight: .medium)).padding(.horizontal, 4).frame(minWidth: 20).frame(height: 20)
            .foregroundStyle(Color(nsColor: CodeColor.text))
            .background(Color(nsColor: CodeColor.text).opacity(0.08), in: RoundedRectangle(cornerRadius: 4))
    }
    private func row(_ value: Selection, title: String, detail: String? = nil, icon: NSImage, shortcut: String? = nil, project: Project? = nil) -> some View {
        Button { activate(value) } label: {
            HStack(alignment: .top, spacing: 8) {
                Group {
                    if let project { ProjectIcon(project: project) }
                    else { Image(nsImage: icon).resizable().foregroundStyle(Color(nsColor: CodeColor.mutedText)) }
                }.frame(width: 16, height: 16).padding(.top, 2)
                VStack(alignment: .leading, spacing: 0) {
                    Text(title).font(.system(size: 14)).lineLimit(1).frame(height: 20)
                    if let detail { Text(detail).font(.system(size: 12)).foregroundStyle(Color(nsColor: CodeColor.mutedText).opacity(0.7)).lineLimit(1).frame(height: 16) }
                }
                Spacer(minLength: 8)
                if let shortcut { Text(shortcut).font(.system(size: 12, weight: .medium)).tracking(1.2).foregroundStyle(Color(nsColor: CodeColor.mutedText)).frame(height: 20) }
            }.padding(.horizontal, 8).frame(maxWidth: .infinity, alignment: .leading).frame(height: detail == nil ? 32 : 48).contentShape(Rectangle())
        }.buttonStyle(.plain).id(value)
            .accessibilityAddTraits(selection == value ? .isSelected : [])
            .listRowInsets(EdgeInsets(top: 0, leading: 0, bottom: 0, trailing: 0)).listRowSeparator(.hidden)
            .listRowBackground(RoundedRectangle(cornerRadius: 4).fill(selection == value ? Color(nsColor: CodeColor.commandSelection) : .clear).padding(.horizontal, 8))
            .onContinuousHover { phase in
                if case .active = phase, model.resultsCurrent,
                   keyboardPointerPosition == nil || keyboardPointerPosition != NSEvent.mouseLocation {
                    keyboardPointerPosition = nil
                    if selection != value { selection = value }
                }
            }
    }
    private func move(_ direction: Int) {
        guard model.resultsCurrent else { return }
        let entries = choices
        guard !entries.isEmpty else { return }
        let index = selection.flatMap { entries.firstIndex(of: $0) } ?? (direction > 0 ? -1 : entries.count)
        selection = entries[(index + direction + entries.count) % entries.count]; scrollRequest += 1
    }
    private func searchCommand(_ command: Selector) -> Bool {
        keyboardPointerPosition = NSEvent.mouseLocation
        switch command {
        case #selector(NSResponder.moveDown(_:)): move(1)
        case #selector(NSResponder.moveUp(_:)): move(-1)
        case #selector(NSResponder.insertNewline(_:)): activateSelection()
        case #selector(NSResponder.deleteBackward(_:)):
            guard model.projectsOnly, model.query.isEmpty else { return false }
            back()
        default: return false
        }
        return true
    }
    private func back() { selection = nil; model.back(); searchFocusRequest += 1 }
    private func close() { model.cancel(); dismiss() }
    private func activateSelection() {
        if let selection { activate(selection) }
        else if model.projectsOnly, let first = model.visibleProjects.first { activate(.project(first.id)) }
    }
    private func activate(_ selection: Selection) {
        guard model.resultsCurrent else { return }
        switch selection {
        case .newThread:
            Task {
                if let projectID = await model.beginNewThread() { close(); newThread(projectID) }
            }
        case .allProjects: close(); chooseProject(nil)
        case .project(let id):
            if let project = model.visibleProjects.first(where: { $0.id == id }) {
                close()
                if model.projectsOnly { newThread(project.id) } else { chooseProject(project) }
            }
        case .thread(let id): if model.threads.contains(where: { $0.id == id }) { close(); open(id) }
        case .moreProjects: loadMore(.projects)
        case .moreThreads: loadMore(.threads)
        }
    }
    private func loadMore(_ more: CommandPaletteModel.More) {
        Task {
            guard model.resultsCurrent, !model.loading else { return }
            let query = model.query, mode = model.projectsOnly, count = more == .projects ? model.visibleProjects.count : model.threads.count
            let loadingRow: Selection = more == .projects ? .moreProjects : .moreThreads
            let index = choices.firstIndex(of: loadingRow) ?? 0
            await model.load(more: more)
            guard model.resultsCurrent, model.query == query, model.projectsOnly == mode, selection == loadingRow else { return }
            if more == .projects, model.visibleProjects.count > count { selection = .project(model.visibleProjects[count].id) }
            else if more == .threads, model.threads.count > count { selection = .thread(model.threads[count].id) }
            else {
                let entries = choices
                if !entries.contains(loadingRow) { selection = entries.isEmpty ? nil : entries[min(index, entries.count - 1)] }
            }
            scrollRequest += 1
        }
    }
}

private struct PaletteWindow: NSViewRepresentable {
    let newLocalThread: () -> Void
    func makeNSView(context: Context) -> KeyView { KeyView() }
    func updateNSView(_ view: KeyView, context: Context) { view.newLocalThread = newLocalThread }
    final class KeyView: NSView {
        var newLocalThread: (() -> Void)?
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            DispatchQueue.main.async { [weak self] in
                guard let window = self?.window, window.sheetParent != nil else { return }
                window.isOpaque = false; window.backgroundColor = .clear
                let frame = window.contentView?.superview
                frame?.wantsLayer = true; frame?.layer?.cornerRadius = 16; frame?.layer?.masksToBounds = true
            }
        }
        override func hitTest(_ point: NSPoint) -> NSView? { nil }
        override func performKeyEquivalent(with event: NSEvent) -> Bool {
            guard event.modifierFlags.intersection([.command, .shift, .option, .control]) == [.command, .shift],
                  event.charactersIgnoringModifiers?.lowercased() == "n", let newLocalThread else { return false }
            if !event.isARepeat { newLocalThread() }
            return true
        }
    }
}
