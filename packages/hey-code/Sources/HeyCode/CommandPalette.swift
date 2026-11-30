import SwiftUI
import Observation

struct SearchThread: Decodable, Identifiable, Equatable {
    struct BodyMatch: Decodable, Equatable, Hashable, Sendable {
        let seq: Int64
        let token: Int64
        let generation: Int64
    }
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
    var localFilesAvailable: Bool?
    var iconSource: ProjectIconSource?
    var matchSource: String?
    var bodyMatch: BodyMatch?
}

@MainActor @Observable final class CommandPaletteModel {
    enum More { case projects, threads }
    private struct ThreadPage: Decodable {
        let items: [SearchThread]
        let hasMore: Bool
        let revision: Int64
    }
    let store: HistoryStore
    let currentProjectID: String?
    // Search windows use UTF-16 length, so canonically equivalent edits differ.
    private(set) var queryText: NSString = "" {
        didSet {
            if queryText != oldValue {
                searchQuery = query.split(whereSeparator: \.isWhitespace).joined(separator: " ")
                generation += 1; loading = false
                threadRefreshPending = false; staleRefreshRevision = nil
            }
        }
    }
    var query: String {
        get { queryText as String }
        set { queryText = newValue as NSString }
    }
    private(set) var searchQuery = ""
    private(set) var projectsOnly: Bool { didSet { if projectsOnly != oldValue { generation += 1; loading = false; threadRefreshPending = false; staleRefreshRevision = nil } } }
    private(set) var t3Import = false
    private var t3ParentProjects = false
    private var t3ParentQuery = ""
    private(set) var importingThread = false
    private(set) var importedItems = 0
    private(set) var projects: [Project] = []
    private(set) var threads: [SearchThread] = []
    private(set) var messageStartIndex: Int?
    private(set) var visibleProjects: [Project] = []
    private(set) var resultsRevision = 0
    @ObservationIgnored private(set) var projectIndices: [String: Int] = [:]
    @ObservationIgnored private(set) var threadIndices: [String: Int] = [:]
    private(set) var moreProjects = false
    private(set) var moreThreads = false
    private(set) var loading = false
    private(set) var error: String?
    private(set) var loadedQuery: NSString?
    private var loadedProjectsOnly: Bool?
    private(set) var currentProject: Project?
    private var projectCursor: Project?
    private var threadCursor: SearchThread?
    private var generation = 0
    private var parentQuery = ""
    private var projectRevision: Int64?
    private var requestedRevision: Int64 = 0
    private var threadRefreshPending = false
    private var staleRefreshRevision: Int?
    var resultsCurrent: Bool { queryText == loadedQuery && projectsOnly == loadedProjectsOnly }
    init(store: HistoryStore, currentProjectID: String? = nil, startsWithProjects: Bool = false) {
        self.store = store; self.currentProjectID = currentProjectID; projectsOnly = startsWithProjects
    }
    func back() {
        if t3Import { t3Import = false; projectsOnly = t3ParentProjects; query = t3ParentQuery; loadedQuery = nil; generation += 1 }
        else { projectsOnly = false; query = parentQuery }
    }
    func beginT3Import() {
        guard !importingThread else { return }
        t3ParentProjects = projectsOnly; t3ParentQuery = query
        t3Import = true; projectsOnly = false; query = ""; loadedQuery = nil; generation += 1
    }
    func importT3Thread(_ id: String) async -> String? {
        guard t3Import, resultsCurrent, !loading, !importingThread else { return nil }
        importingThread = true; importedItems = 0; error = nil
        defer { importingThread = false }
        do {
            while true {
                try Task.checkCancellation()
                let progress: ImportProgress = try await store.call(["op": "importT3Thread", "threadId": id])
                importedItems += progress.records
                if !progress.hasMore { return progress.threadId }
                await Task.yield()
            }
        } catch is CancellationError {
        } catch { self.error = error.localizedDescription }
        return nil
    }
    func cancel() { generation += 1; loading = false; threadRefreshPending = false; staleRefreshRevision = nil }
    func beginNewThread() async -> String? {
        guard resultsCurrent, !loading else { return nil }
        generation += 1; let current = generation, search = query, mode = projectsOnly
        loading = true
        defer { if generation == current { loading = false } }
        do {
            let page: Page<Project> = try await store.call(["op": "projects", "workspace": true, "limit": 2])
            guard current == generation, queryText.isEqual(to: search), projectsOnly == mode, !Task.isCancelled else { return nil }
            if page.items.count == 1, !page.hasMore { return page.items[0].id }
            if !mode { parentQuery = search }
            projectsOnly = true; query = ""; error = nil
        } catch is CancellationError {
        } catch { if current == generation { self.error = error.localizedDescription } }
        return nil
    }
    func load(more: More? = nil) async {
        guard more == nil || (!loading && resultsCurrent) else { return }
        guard !projectsOnly || more != .threads else { return }
        generation += 1; let current = generation, search = query, mode = projectsOnly
        let normalizedSearch = searchQuery
        loading = true
        defer { if generation == current { loading = false } }
        do {
            var projectPage: ProjectPage?, threadPage: ThreadPage?, pinned = currentProject
            if !t3Import && more != .threads && (mode || !normalizedSearch.isEmpty) {
                var request: [String: Any] = ["op": "projects", "workspace": true, "query": search.trimmingCharacters(in: .whitespacesAndNewlines), "limit": mode ? 80 : 8]
                if more == .projects, let cursor = projectCursor { request["afterTitle"] = cursor.title; request["afterId"] = cursor.id }
                projectPage = try await store.call(request)
            }
            guard current == generation, queryText.isEqual(to: search), projectsOnly == mode, !Task.isCancelled else { return }
            if more == nil || projectPage != nil { pinned = try await resolvedCurrentProject(in: projectPage?.items ?? []) }
            guard current == generation, queryText.isEqual(to: search), projectsOnly == mode, !Task.isCancelled else { return }
            if !mode && more != .projects {
                var request: [String: Any] = ["op": t3Import ? "searchT3Threads" : "searchThreads", "query": normalizedSearch, "limit": 80]
                if more == .threads, let cursor = threadCursor { request["afterTime"] = cursor.updatedAt; request["afterId"] = cursor.id }
                threadPage = try await store.call(request)
            }
            guard current == generation, queryText.isEqual(to: search), projectsOnly == mode, !Task.isCancelled else { return }
            if more == nil { projects = []; threads = []; messageStartIndex = nil; threadIndices = [:]; moreProjects = false; moreThreads = false; projectCursor = nil; threadCursor = nil }
            if let page = projectPage {
                let existing = Dictionary(uniqueKeysWithValues: projects.enumerated().map { ($0.element.id, $0.offset) })
                var merged = projects
                for project in page.items {
                    if let index = existing[project.id] { merged[index] = project } else { merged.append(project) }
                }
                projects = merged; projectCursor = page.items.last ?? projectCursor; moreProjects = page.hasMore
            }
            if let page = threadPage {
                var existing = threadIndices
                var merged = threads
                for thread in page.items {
                    if let index = existing[thread.id] { merged[index] = thread } else { existing[thread.id] = merged.count; merged.append(thread) }
                }
                publishThreads(merged); threadCursor = page.items.last ?? threadCursor; moreThreads = page.hasMore
            }
            if projectPage != nil || more == nil {
                if mode, normalizedSearch.isEmpty, let pinned { visibleProjects = [pinned] + projects.filter { $0.id != pinned.id } }
                else { visibleProjects = projects }
                projectIndices = Dictionary(uniqueKeysWithValues: visibleProjects.enumerated().map { ($0.element.id, $0.offset) })
            }
            currentProject = pinned; loadedQuery = search as NSString; loadedProjectsOnly = mode; error = nil
            if more == nil { projectRevision = projectPage?.revision ?? threadPage?.revision }
            resultsRevision += 1
        } catch is CancellationError {
        } catch { if current == generation, queryText.isEqual(to: search), projectsOnly == mode { self.error = error.localizedDescription } }
        if current == generation, !Task.isCancelled {
            loading = false
            if error == nil { await refreshCatalog() }
        }
    }
    @discardableResult private func publishThreads(_ items: [SearchThread]) -> Bool {
        let normal = items.filter { $0.matchSource != "message" }, messages = items.filter { $0.matchSource == "message" }
        let ordered = messages.isEmpty ? normal : normal + messages
        guard threads != ordered else { return false }
        threads = ordered; messageStartIndex = messages.isEmpty ? nil : normal.count
        threadIndices = Dictionary(uniqueKeysWithValues: ordered.enumerated().map { ($0.element.id, $0.offset) })
        return true
    }
    private func resolvedCurrentProject(in projects: [Project]) async throws -> Project? {
        guard projectsOnly, let currentProjectID else { return nil }
        if let project = projects.first(where: { $0.id == currentProjectID }) { return project }
        struct Lookup: Decodable { let project: Project? }
        let lookup: Lookup = try await store.call(["op": "project", "id": currentProjectID])
        guard lookup.project != nil else { return nil }
        struct Selection: Decodable { let items: [Project] }
        let resolved: Selection = try await store.call(["op": "resolveProjectSelection", "projectIds": [currentProjectID]])
        return resolved.items.first { $0.id == currentProjectID } ?? (resolved.items.count == 1 ? resolved.items.first : nil)
    }
    func updateCatalog(revision: Int64) async {
        requestedRevision = max(requestedRevision, revision)
        await refreshCatalog()
    }
    func refreshStaleSearchResults(query: String, revision: Int) async {
        guard resultsCurrent, !projectsOnly, queryText.isEqual(to: query), resultsRevision == revision,
              staleRefreshRevision != revision else { return }
        staleRefreshRevision = revision; threadRefreshPending = true
        await refreshCatalog()
    }
    private func refreshCatalog() async {
        guard !t3Import, !loading, resultsCurrent,
              let baseline = projectRevision, requestedRevision > baseline || threadRefreshPending else { return }
        generation += 1; let current = generation, search = query, mode = projectsOnly
        threadRefreshPending = false
        loading = true
        defer { if current == generation { loading = false } }
        do {
            var after = baseline, changes: [ProjectChange] = []
            while requestedRevision > after && (mode || !searchQuery.isEmpty) {
                var request: [String: Any] = ["op": "projectChanges", "workspace": true, "afterRevision": after, "query": search.trimmingCharacters(in: .whitespacesAndNewlines)]
                if let projectCursor { request["afterTitle"] = projectCursor.title; request["afterId"] = projectCursor.id }
                let page: ProjectChanges = try await store.call(request)
                guard current == generation, queryText.isEqual(to: search), projectsOnly == mode, !Task.isCancelled else { return }
                changes += page.items
                if !page.hasMore { after = page.revision; break }
                guard let last = page.items.last else { throw CodeError(message: "Project changes did not advance") }
                after = last.revision
            }
            let refreshedThreads: ThreadPage?
            if !mode {
                let page: ThreadPage = try await store.call(["op": "refreshSearchThreads", "query": searchQuery, "retainedCount": max(80, threads.count)])
                refreshedThreads = page
                guard current == generation, queryText.isEqual(to: search), projectsOnly == mode, !Task.isCancelled else { return }
                if searchQuery.isEmpty { after = page.revision }
            } else { refreshedThreads = nil }
            var updated = projects, indices = Dictionary(uniqueKeysWithValues: projects.enumerated().map { ($0.element.id, $0.offset) }), removed: Set<String> = []
            for change in changes {
                let project = change.project
                if let index = indices[project.id] {
                    if change.matches { updated[index] = project; removed.remove(project.id) }
                    else { removed.insert(project.id) }
                } else if change.matches && (!moreProjects || change.beforeCursor) {
                    indices[project.id] = updated.count; updated.append(project)
                }
            }
            if !removed.isEmpty { updated.removeAll { removed.contains($0.id) } }
            let pinned = try await resolvedCurrentProject(in: updated)
            guard current == generation, queryText.isEqual(to: search), projectsOnly == mode, !Task.isCancelled else { return }
            let visible = searchQuery.isEmpty ? pinned.map { pin in [pin] + updated.filter { $0.id != pin.id } } ?? updated : updated
            projects = updated; currentProject = pinned
            if visibleProjects != visible {
                visibleProjects = visible
                projectIndices = Dictionary(uniqueKeysWithValues: visible.enumerated().map { ($0.element.id, $0.offset) })
                resultsRevision += 1
            }
            if let page = refreshedThreads {
                if publishThreads(page.items) { resultsRevision += 1 }
                threadCursor = page.items.last; moreThreads = page.hasMore
            }
            projectRevision = after; error = nil
        } catch is CancellationError {
        } catch { if current == generation, queryText.isEqual(to: search), projectsOnly == mode { self.error = error.localizedDescription } }
        if current == generation, error == nil, !Task.isCancelled {
            loading = false
            if let projectRevision, requestedRevision > projectRevision || threadRefreshPending { await refreshCatalog() }
        }
    }
}

public struct CommandPalette: View {
    private typealias Selection = CommandPaletteSelection
    @State private var model: CommandPaletteModel
    @State private var selection: Selection?
    @State private var queryClearedSelection = false
    @State private var keyboardPointerPosition: NSPoint? = NSEvent.mouseLocation
    @State private var scrollRequest = 0
    @State private var searchFocusRequest = 0
    @State private var paging: CommandPaletteModel.More?
    @State private var importTask: Task<Void, Never>?
    @Environment(\.dismiss) private var dismiss
    private let open: (String) -> Void
    private let openMessage: ((String, Int64) -> Void)?
    private let chooseProject: (Project?) -> Void
    private let newThread: (String?) -> Void
    private let catalogRevision: Int64
    public init(store: HistoryStore, currentProjectID: String? = nil, startsWithProjects: Bool = false, catalogRevision: Int64 = 0, open: @escaping (String) -> Void, openMessage: ((String, Int64) -> Void)? = nil, chooseProject: @escaping (Project?) -> Void, newThread: @escaping (String?) -> Void) {
        _model = State(initialValue: CommandPaletteModel(store: store, currentProjectID: currentProjectID, startsWithProjects: startsWithProjects))
        self.open = open; self.openMessage = openMessage; self.chooseProject = chooseProject; self.newThread = newThread; self.catalogRevision = catalogRevision
    }
    private var actions: [Selection] {
        guard !model.t3Import else { return [] }
        var result: [Selection] = []
        let terms = model.searchQuery.split(separator: " ")
        if !terms.isEmpty && terms.allSatisfy({ "Import T3 threads".localizedStandardContains($0) }) { result.append(.importT3) }
        guard !model.projectsOnly else { return result }
        if terms.allSatisfy({ "New thread in…".localizedStandardContains($0) }) { result.append(.newThread) }
        if terms.allSatisfy({ "All projects".localizedStandardContains($0) }) { result.append(.allProjects) }
        return result
    }
    private var choiceCount: Int {
        actions.count + model.visibleProjects.count + (model.moreProjects ? 1 : 0) + (model.projectsOnly ? 0 : model.threads.count + (model.moreThreads ? 1 : 0))
    }
    private func index(of value: Selection) -> Int? {
        let projectStart = actions.count, projectEnd = projectStart + model.visibleProjects.count
        let threadStart = projectEnd + (model.moreProjects ? 1 : 0)
        switch value {
        case .newThread, .allProjects, .importT3: return actions.firstIndex(of: value)
        case .project(let id): return model.projectIndices[id].map { projectStart + $0 }
        case .moreProjects: return model.moreProjects ? projectEnd : nil
        case .thread(let id): return model.projectsOnly ? nil : model.threadIndices[id].map { threadStart + $0 }
        case .moreThreads: return !model.projectsOnly && model.moreThreads ? threadStart + model.threads.count : nil
        }
    }
    private func choice(at index: Int) -> Selection? {
        guard index >= 0 else { return nil }
        let actions = self.actions
        if actions.indices.contains(index) { return actions[index] }
        let projectIndex = index - actions.count
        if model.visibleProjects.indices.contains(projectIndex) { return .project(model.visibleProjects[projectIndex].id) }
        if model.moreProjects && projectIndex == model.visibleProjects.count { return .moreProjects }
        guard !model.projectsOnly else { return nil }
        let threadIndex = projectIndex - model.visibleProjects.count - (model.moreProjects ? 1 : 0)
        if model.threads.indices.contains(threadIndex) { return .thread(model.threads[threadIndex].id) }
        return model.moreThreads && threadIndex == model.threads.count ? .moreThreads : nil
    }
    private var height: CGFloat {
        let projectCount = model.visibleProjects.count, threadCount = model.projectsOnly ? 0 : model.threads.count
        let headings = (actions.isEmpty ? 0 : 1) + (model.projectsOnly && actions.isEmpty || projectCount > 0 ? 1 : 0) + (threadCount > 0 ? 1 : 0) + (!model.projectsOnly && (model.messageStartIndex ?? 0) > 0 ? 1 : 0)
        let more = (model.moreProjects ? 1 : 0) + (!model.projectsOnly && model.moreThreads ? 1 : 0)
        let rows = headings * 28 + max(0, headings - 1) * 6 + (actions.count + more) * 32 + (projectCount + threadCount) * 48
        return min(420, 48 + 16 + CGFloat(max(choiceCount == 0 ? 96 : 0, rows)) + 41 + 2 + (model.error == nil ? 0 : 40))
    }
    public var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                if model.projectsOnly || model.t3Import {
                    Button(action: back) { Image(nsImage: CodeIcon.send).resizable().frame(width: 16, height: 16).rotationEffect(.degrees(-90)) }
                        .buttonStyle(.plain).foregroundStyle(Color(nsColor: CodeColor.mutedText)).accessibilityLabel("Back to commands")
                } else { Image(nsImage: CodeIcon.search).resizable().frame(width: 16, height: 16).foregroundStyle(Color(nsColor: CodeColor.mutedText)) }
                PickerSearchField(text: Binding(get: { model.query }, set: { query in
                    if !model.queryText.isEqual(to: query) { selection = nil; queryClearedSelection = true }
                    model.query = query
                }), label: "Search", placeholder: model.t3Import ? "Search T3 on this Mac by title or thread ID..." : model.projectsOnly ? "Search..." : "Search commands, projects, and threads...", identifier: "command-palette-search", focusRequest: searchFocusRequest, command: searchCommand).frame(maxWidth: .infinity)
            }.padding(.horizontal, 16).frame(height: 48).disabled(model.importingThread)
            CommandPaletteRows(model: model, actions: actions, selection: selection, scrollRequest: scrollRequest, activate: activate) { value in
                guard model.resultsCurrent, keyboardPointerPosition == nil || keyboardPointerPosition != NSEvent.mouseLocation else { return }
                keyboardPointerPosition = nil
                queryClearedSelection = false
                if selection != value { selection = value }
            }
                .overlay(alignment: .top) {
                    if model.resultsCurrent && choiceCount == 0 { Text("No results found").font(.system(size: 14)).foregroundStyle(Color(nsColor: CodeColor.mutedText)).padding(.horizontal, 16).padding(.top, model.projectsOnly ? 44 : 16) }
                }
            if let error = model.error { Text(error).font(.system(size: 12)).foregroundStyle(.red).padding(12) }
            Divider().opacity(0.5)
            HStack(spacing: 12) {
                HStack(spacing: 4) { keycap("↑"); keycap("↓"); Text("Navigate") }
                HStack(spacing: 4) { keycap("Enter"); Text("Select") }
                if model.projectsOnly || model.t3Import {
                    Button(action: back) { HStack(spacing: 4) { keycap("Backspace"); Text("Back") } }.buttonStyle(.plain).disabled(model.importingThread)
                }
                Button(action: close) { HStack(spacing: 4) { keycap("Esc"); Text("Close") } }.buttonStyle(.plain).keyboardShortcut(.cancelAction)
                Spacer()
                if model.importingThread { Text("Importing \(model.importedItems) items…").font(.system(size: 11)); ProgressView().controlSize(.small) }
                else if model.loading { ProgressView().controlSize(.small) }
            }.font(.system(size: 14, weight: .medium)).foregroundStyle(Color(nsColor: CodeColor.mutedText)).padding(.horizontal, 16).frame(height: 40).background(Color(nsColor: CodeColor.text).opacity(0.025))
        }.frame(width: 576, height: height).foregroundStyle(Color(nsColor: CodeColor.text)).background(Color(nsColor: CodeColor.popover), in: RoundedRectangle(cornerRadius: 16))
            .overlay(RoundedRectangle(cornerRadius: 16).strokeBorder(Color(nsColor: .separatorColor).opacity(0.5), lineWidth: 1))
            .presentationBackground(.clear).presentationCornerRadius(16)
            .background(PaletteWindow { close(); newThread(nil) })
            .onChange(of: model.queryText) { _, _ in keyboardPointerPosition = NSEvent.mouseLocation }
            .onChange(of: catalogRevision, initial: true) { _, revision in Task { await model.updateCatalog(revision: revision) } }
            .onChange(of: model.resultsRevision) { _, _ in
                if case .project(let id) = selection, model.projectIndices[id] == nil { selection = nil }
                if case .thread(let id) = selection, model.threadIndices[id] == nil { selection = nil }
            }
            .onChange(of: model.moreThreads) { _, more in
                if !more, selection == .moreThreads, paging != .threads { selection = nil }
            }
            .task(id: ((model.t3Import ? "t3:" : model.projectsOnly ? "projects:" : "main:") + model.query) as NSString) {
                let selectFirst = !queryClearedSelection
                if !model.searchQuery.isEmpty { try? await Task.sleep(for: .milliseconds(100)) }
                guard !Task.isCancelled else { return }
                await model.load(); guard model.resultsCurrent, !Task.isCancelled else { return }
                if model.projectsOnly { selection = nil }
                else if selection == nil, selectFirst, !queryClearedSelection { selection = choice(at: 0) }
                scrollRequest += 1
            }
            .onExitCommand(perform: close)
            .onDisappear { importTask?.cancel(); model.cancel() }
            .accessibilityIdentifier("command-palette")
    }
    private func keycap(_ label: String) -> some View {
        Group {
            if label == "↑" || label == "↓" { Image(nsImage: CodeIcon.send).resizable().frame(width: 12, height: 12).rotationEffect(.degrees(label == "↑" ? 0 : 180)).accessibilityLabel(label) }
            else { Text(label) }
        }.font(.system(size: 12, weight: .medium)).padding(.horizontal, 4).frame(minWidth: 20).frame(height: 20)
            .foregroundStyle(Color(nsColor: CodeColor.text))
            .background(Color(nsColor: CodeColor.text).opacity(0.08), in: RoundedRectangle(cornerRadius: 4))
    }
    private func move(_ direction: Int) {
        guard model.resultsCurrent else { return }
        let count = choiceCount
        guard count > 0 else { return }
        queryClearedSelection = false
        let current = selection.flatMap { index(of: $0) } ?? (direction > 0 ? -1 : count)
        selection = choice(at: (current + direction + count) % count); scrollRequest += 1
    }
    private func searchCommand(_ command: Selector) -> Bool {
        keyboardPointerPosition = NSEvent.mouseLocation
        switch command {
        case #selector(NSResponder.moveDown(_:)): move(1)
        case #selector(NSResponder.moveUp(_:)): move(-1)
        case #selector(NSResponder.scrollToBeginningOfDocument(_:)), #selector(NSResponder.scrollToEndOfDocument(_:)):
            guard model.resultsCurrent else { return true }
            selection = choice(at: command == #selector(NSResponder.scrollToBeginningOfDocument(_:)) ? 0 : choiceCount - 1)
            if selection != nil { queryClearedSelection = false }
            scrollRequest += 1
        case #selector(NSResponder.insertNewline(_:)):
            guard NSApp.currentEvent?.modifierFlags.intersection([.command, .control, .option, .shift]).isEmpty != false else { return true }
            activateSelection()
        case #selector(NSResponder.deleteBackward(_:)):
            guard model.projectsOnly || model.t3Import, model.query.isEmpty else { return false }
            back()
        default: return false
        }
        return true
    }
    private func back() { guard !model.importingThread else { return }; selection = nil; queryClearedSelection = false; model.back(); searchFocusRequest += 1 }
    private func close() { importTask?.cancel(); model.cancel(); dismiss() }
    private func activateSelection() {
        if let selection { activate(selection) }
        else if queryClearedSelection, let first = choice(at: 0) { activate(first) }
        else if model.projectsOnly, let first = model.visibleProjects.first { activate(.project(first.id)) }
    }
    private func activate(_ selection: Selection) {
        guard model.resultsCurrent, !model.importingThread else { return }
        queryClearedSelection = false
        switch selection {
        case .importT3:
            selectionResetForImport()
        case .newThread:
            Task {
                if let projectID = await model.beginNewThread() { close(); newThread(projectID) }
            }
        case .allProjects: close(); chooseProject(nil)
        case .project(let id):
            if let index = model.projectIndices[id] {
                let project = model.visibleProjects[index]
                close()
                if model.projectsOnly { newThread(project.id) } else { chooseProject(project) }
            }
        case .thread(let id):
            guard let index = model.threadIndices[id] else { return }
            let thread = model.threads[index]
            if model.t3Import {
                importTask = Task {
                    if let imported = await model.importT3Thread(id), !Task.isCancelled { close(); open(imported) }
                }
                return
            }
            close()
            if thread.matchSource == "message", let match = thread.bodyMatch, let openMessage { openMessage(id, match.seq) }
            else { open(id) }
        case .moreProjects: loadMore(.projects)
        case .moreThreads: loadMore(.threads)
        }
    }
    private func selectionResetForImport() {
        selection = nil; queryClearedSelection = false; model.beginT3Import(); searchFocusRequest += 1
    }
    private func loadMore(_ more: CommandPaletteModel.More) {
        Task {
            guard model.resultsCurrent, !model.loading else { return }
            paging = more
            defer { paging = nil }
            let query = model.query, mode = model.projectsOnly, count = more == .projects ? model.visibleProjects.count : model.threads.count
            let previousThreads = model.threadIndices
            let loadingRow: Selection = more == .projects ? .moreProjects : .moreThreads
            let previousIndex = index(of: loadingRow) ?? 0
            await model.load(more: more)
            guard model.resultsCurrent, model.queryText.isEqual(to: query), model.projectsOnly == mode, selection == loadingRow else { return }
            if more == .projects, model.visibleProjects.count > count { selection = .project(model.visibleProjects[count].id) }
            else if more == .threads, let added = model.threads.first(where: { previousThreads[$0.id] == nil }) { selection = .thread(added.id) }
            else {
                if index(of: loadingRow) == nil { selection = choice(at: min(previousIndex, choiceCount - 1)) }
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
