import AppKit
import Observation

@MainActor public final class ProjectGroup: NSObject {
    public internal(set) var project: Project
    public var threads: [ThreadNode] = []
    var revealedThread: ThreadNode?
    public var loaded = false
    public var hasMore = false
    public var loading = false
    var revision = 0
    var request = 0
    var cursor: ThreadSummary?
    lazy var more = MoreNode(self)
    public init(_ project: Project) { self.project = project }
    func thread(id: String) -> ThreadNode? {
        threads.first { $0.thread.id == id } ?? (revealedThread?.thread.id == id ? revealedThread : nil)
    }
}
@MainActor public final class ThreadNode: NSObject {
    public let thread: ThreadSummary
    public init(_ thread: ThreadSummary) { self.thread = thread }
}
@MainActor final class MoreNode: NSObject { weak var group: ProjectGroup?; init(_ group: ProjectGroup) { self.group = group } }

@MainActor @Observable public final class NavigationModel {
    public let store: HistoryStore
    public private(set) var groups: [ProjectGroup] = []
    public private(set) var sidebarThreads: [SidebarThread] = []
    private(set) var sidebarRevision = 0
    private(set) var hasMoreThreads = false
    private(set) var loadingThreads = false
    private var sidebarCursor: ThreadSummary?
    private var sidebarGeneration = 0
    public private(set) var revision = 0
    private(set) var catalogRevision: Int64 = 0
    public var selectedThreadID: String? { didSet { if oldValue != selectedThreadID { navigationContext += 1; navigationIntent += 1; clearReveal() } } }
    private(set) var revealRequest = 0
    public private(set) var selectedProjects: [Project] = []
    public private(set) var selectedProjectIDs: Set<String> = []
    public var selectedProject: Project? { selectedProjects.count == 1 ? selectedProjects.first : nil }
    public private(set) var projectSelectionSaveError: String?
    public var error: String?
    public var search = "" {
        didSet {
            guard oldValue.trimmingCharacters(in: .whitespacesAndNewlines) != searchQuery else { return }
            navigationContext += 1; navigationIntent += 1; searchGeneration += 1; searching = false; searchError = nil
            if searchQuery.isEmpty {
                searchResults = []; hasMoreSearchResults = false; searchCursor = nil; loadedSearchQuery = nil
                searchResultsRevision += 1
            }
        }
    }
    var searchQuery: String { search.trimmingCharacters(in: .whitespacesAndNewlines) }
    private(set) var searchResults: [SearchThread] = [] {
        didSet { searchResultIndices = Dictionary(uniqueKeysWithValues: searchResults.enumerated().map { ($0.element.id, $0.offset) }) }
    }
    @ObservationIgnored private(set) var searchResultIndices: [String: Int] = [:]
    private(set) var searchResultsRevision = 0
    private(set) var hasMoreSearchResults = false
    private(set) var searching = false
    private(set) var searchError: String?
    var searchResultsCurrent: Bool { !searchQuery.isEmpty && loadedSearchQuery == searchQuery && loadedSearchProjectIDs == selectedProjectIDs }
    public var hasMoreProjects = false
    public var isLoading = false
    public private(set) var creatingThread = false
    private var projectCursor: Project?
    private var loadedSearchQuery: String?
    private var loadedSearchProjectIDs: Set<String> = []
    private var searchCursor: SearchThread?
    @ObservationIgnored private var searchGeneration = 0
    @ObservationIgnored private var generation = 0
    @ObservationIgnored private(set) var navigationContext = 0
    // Ownership reconciliation updates navigation without canceling an in-flight creation.
    @ObservationIgnored private var navigationIntent = 0
    @ObservationIgnored private var revealTarget: (project: Project, node: ThreadNode)?
    @ObservationIgnored private var extraProject: ProjectGroup?
    @ObservationIgnored private var savedProjectSelectionIDs: Set<String> = []
    @ObservationIgnored private var projectSelectionDirty = false
    @ObservationIgnored private var projectSelectionTask: Task<Void, Error>?
    @ObservationIgnored private var projectSelectionRestoreGeneration: Int?
    public init(store: HistoryStore) { self.store = store }
    public func restoreProjectSelection() async {
        guard !projectSelectionDirty, projectSelectionTask == nil, projectSelectionRestoreGeneration == nil else { return }
        let current = generation, context = navigationContext
        projectSelectionRestoreGeneration = current
        defer { if projectSelectionRestoreGeneration == current { projectSelectionRestoreGeneration = nil } }
        var projects: [Project]?, failure: String?
        do {
            struct Selection: Decodable { let items: [Project] }
            let selection: Selection = try await store.call(["op": "projectSelection"])
            projects = selection.items
        } catch is CancellationError { return }
        catch { failure = "Could not restore project selection: \(error.localizedDescription)" }
        guard projectSelectionRestoreGeneration == current, generation == current,
              !projectSelectionDirty, !Task.isCancelled else { return }
        projectSelectionRestoreGeneration = nil
        if navigationContext == context, let projects {
            savedProjectSelectionIDs = Set(projects.flatMap(\.scopeIDs))
            await refresh(projects: projects)
        } else { await refresh(projects: selectedProjects) }
        if let failure, generation == current + 1, navigationContext == context { error = failure }
    }
    private func saveProjectSelection() -> Task<Void, Error> {
        if let projectSelectionTask { return projectSelectionTask }
        let task = Task<Void, Error> {
            defer { projectSelectionTask = nil }
            do {
                while projectSelectionDirty {
                    let ids = selectedProjects.map(\.id), selected = selectedProjectIDs
                    try await store.write(["projectSelection": ids])
                    savedProjectSelectionIDs = selected
                    if selectedProjectIDs == selected { projectSelectionDirty = false }
                }
                projectSelectionSaveError = nil
            } catch {
                projectSelectionSaveError = "Could not save project selection: \(error.localizedDescription)"
                throw error
            }
        }
        projectSelectionTask = task; return task
    }
    /// Hosts await this before closing their store or terminating the application.
    public func flushProjectSelection() async throws {
        while projectSelectionDirty || projectSelectionTask != nil {
            try await saveProjectSelection().value
        }
    }
    private static func projectPrecedes(_ lhs: Project, _ rhs: Project) -> Bool {
        // Match SQLite NOCASE: only ASCII letters fold, then IDs break title ties.
        let left = lhs.title.utf8.lazy.map { (65...90).contains($0) ? $0 + 32 : $0 }
        let right = rhs.title.utf8.lazy.map { (65...90).contains($0) ? $0 + 32 : $0 }
        return left.elementsEqual(right) ? lhs.id.utf8.lexicographicallyPrecedes(rhs.id.utf8) : left.lexicographicallyPrecedes(right)
    }
    private var sidebarRevealID: String?
    private func clearReveal() {
        var changed = false
        if let target = revealTarget, let group = groups.first(where: { $0.project.id == target.project.id }), group.revealedThread != nil {
            group.revealedThread = nil; group.revision += 1; changed = true
        }
        if let extraProject { groups.removeAll { $0 === extraProject }; changed = true }
        extraProject = nil; revealTarget = nil
        if changed { revision += 1 }
        if let id = sidebarRevealID { sidebarThreads.removeAll { $0.thread.id == id }; sidebarRevealID = nil; sidebarRevision += 1 }
    }
    private func includeRevealedThread() {
        guard let target = revealTarget, selectedThreadID == target.node.thread.id,
              selectedProjectIDs.isEmpty || selectedProjectIDs.contains(target.project.id) else { return }
        let group: ProjectGroup
        if let existing = groups.first(where: { $0.project.id == target.project.id }) { group = existing }
        else { group = ProjectGroup(target.project); groups.append(group); extraProject = group }
        revealTarget?.project = group.project
        let node = group.threads.contains { $0.thread.id == target.node.thread.id } ? nil : target.node
        if group.revealedThread !== node { group.revealedThread = node; group.revision += 1 }
    }
    private func refreshedReveal(_ node: ThreadNode, thread: ThreadSummary?, projects: [ProjectGroup]) async throws -> (project: Project, node: ThreadNode)? {
        let updated: ThreadSummary?
        if let thread { updated = thread }
        else {
            let detail: ThreadDetail = try await store.call(["op": "thread", "id": node.thread.id])
            updated = detail.thread
        }
        guard let updated, updated.parentId == nil, let projectID = updated.projectId else { return nil }
        let project: Project?
        if let fresh = projects.first(where: { $0.project.id == projectID }) { project = fresh.project }
        else {
            struct Lookup: Decodable { let project: Project? }
            let lookup: Lookup = try await store.call(["op": "project", "id": projectID])
            project = lookup.project
        }
        return project.map { ($0, ThreadNode(updated)) }
    }
    private func updateReveal(_ target: (project: Project, node: ThreadNode)?) {
        if revealTarget?.project.id != target?.project.id { clearReveal() }
        revealTarget = target
        if let target {
            if let group = groups.first(where: { $0.project.id == target.project.id }), group.project != target.project {
                group.project = target.project; group.revision += 1
            }
            if let index = selectedProjects.firstIndex(where: { $0.id == target.project.id }), selectedProjects[index] != target.project {
                selectedProjects[index] = target.project; selectedProjects.sort(by: Self.projectPrecedes)
            }
        }
    }
    func reveal(_ thread: ThreadSummary) async {
        guard selectedThreadID == thread.id, thread.parentId == nil, let projectID = thread.projectId,
              selectedProjectIDs.isEmpty || selectedProjectIDs.contains(projectID) else { return }
        let context = navigationContext
        do {
            let project: Project
            if let existing = groups.first(where: { $0.project.id == projectID }) { project = existing.project }
            else {
                struct Lookup: Decodable { let project: Project? }
                let lookup: Lookup = try await store.call(["op": "project", "id": projectID])
                guard let found = lookup.project else { return }; project = found
            }
            guard context == navigationContext, selectedThreadID == thread.id, !Task.isCancelled else { return }
            if revealTarget?.project.id != projectID { clearReveal() }
            revealTarget = (project, ThreadNode(thread))
            includeRevealedThread()
            if !sidebarThreads.contains(where: { $0.thread.id == thread.id }) {
                sidebarThreads.append(SidebarThread(thread: thread, project: project)); sidebarRevealID = thread.id
                sortSidebarThreads(); sidebarRevision += 1
            }
            revealRequest += 1; revision += 1
        } catch is CancellationError {
        } catch { if context == navigationContext { self.error = error.localizedDescription } }
    }
    public func refresh(project: Project? = nil, append: Bool = false) async {
        await refresh(projects: append && project == nil ? selectedProjects : project.map { [$0] } ?? [], append: append)
    }
    private func updateProjectSelection(_ projects: [Project], ids: Set<String>, reconciling: Bool = false) {
        let changedScope = ids != selectedProjectIDs
        if selectedProjects != projects { selectedProjects = projects.sorted(by: Self.projectPrecedes) }
        selectedProjectIDs = ids
        if changedScope && (ids != savedProjectSelectionIDs || projectSelectionDirty) {
            projectSelectionDirty = true; _ = saveProjectSelection()
        }
        if changedScope {
            navigationContext += 1
            if !reconciling { navigationIntent += 1 }
            sidebarGeneration += 1; sidebarThreads = []; sidebarCursor = nil; hasMoreThreads = false; loadingThreads = false; sidebarRevealID = nil; sidebarRevision += 1
            groups = []; extraProject = nil; hasMoreProjects = false; projectCursor = nil; revision += 1
            searchGeneration += 1; searching = false; loadedSearchQuery = nil; searchError = nil
            searchResults = []; hasMoreSearchResults = false; searchCursor = nil
            searchResultsRevision += 1
        }
    }
    public func refresh(projects: [Project], append: Bool = false) async {
        var projectIDs = Set<String>()
        var projects = projects.filter { project in
            let fresh = !projectIDs.contains(project.id)
            projectIDs.formUnion(project.scopeIDs)
            return fresh
        }
        let changedScope = projectIDs != selectedProjectIDs
        guard !append || !isLoading || changedScope else { return }
        let interruptedRestore = projectSelectionRestoreGeneration != nil
        projectSelectionRestoreGeneration = nil
        generation += 1; let current = generation
        let appending = append && !changedScope
        updateProjectSelection(projects, ids: projectIDs)
        if interruptedRestore {
            projectSelectionDirty = true; _ = saveProjectSelection()
        }
        if !appending && !changedScope {
            searchGeneration += 1; searching = false; loadedSearchQuery = nil; searchError = nil
        }
        isLoading = true
        defer { if current == generation { isLoading = false } }
        do {
            var selectionRevision: Int64?
            if !appending, !projects.isEmpty {
                struct Selection: Decodable { let items: [Project]; let revision: Int64 }
                let selection: Selection = try await store.call(["op": "resolveProjectSelection", "projectIds": projects.map(\.id)])
                guard current == generation, !Task.isCancelled else { return }
                projects = selection.items; projectIDs = Set(projects.flatMap(\.scopeIDs))
                updateProjectSelection(projects, ids: projectIDs, reconciling: true)
                selectionRevision = selection.revision
            }
            let target = appending ? nil : revealTarget, context = navigationContext
            let next: [ProjectGroup], more: Bool, cursor: Project?, catalogRevision: Int64
            if projectIDs.count == 1, let project = projects.first, let selectionRevision {
                next = [ProjectGroup(project)]; more = false; cursor = nil
                catalogRevision = selectionRevision
            } else if projectIDs.count == 1, let project = projects.first {
                let lookup: ProjectLookup = try await store.call(["op": "project", "id": project.id])
                guard current == generation, !Task.isCancelled else { return }
                let refreshed = lookup.project ?? project
                selectedProjects = [refreshed]
                next = [ProjectGroup(refreshed)]; more = false; cursor = nil
                catalogRevision = lookup.revision
            } else {
                var request: [String: Any] = ["op": "projects", "workspace": true, "limit": 80]
                if !projects.isEmpty { request["projectIds"] = Array(projectIDs) }
                if appending, let last = projectCursor { request["afterTitle"] = last.title; request["afterId"] = last.id }
                let page: ProjectPage = try await store.call(request)
                next = page.items.map(ProjectGroup.init); more = page.hasMore
                cursor = page.items.last ?? (appending ? projectCursor : nil)
                catalogRevision = page.revision
            }
            // Publish fresh first pages together. Unopened projects stay lazy.
            var refreshed = target
            if !appending {
                let previous = Dictionary(uniqueKeysWithValues: groups.map { ($0.project.id, $0) })
                let initial = Set(next.prefix(6).map { $0.project.id })
                var pendingTarget = target
                // Recheck live groups after each await so an expansion during refresh is included.
                while true {
                    guard current == generation, !Task.isCancelled else { return }
                    if let group = next.first(where: { !$0.loaded && (initial.contains($0.project.id)
                        || previous[$0.project.id]?.loaded == true || previous[$0.project.id]?.loading == true) }) {
                        let page: Page<ThreadSummary> = try await store.call(["op": "threads", "workspace": true, "projectId": group.project.id, "limit": 80])
                        group.threads = page.items.map(ThreadNode.init)
                        group.cursor = page.items.last
                        group.loaded = true; group.hasMore = page.hasMore
                    } else if let target = pendingTarget, context == navigationContext, target.node === revealTarget?.node {
                        pendingTarget = nil
                        let thread = next.lazy.flatMap(\.threads).first { $0.thread.id == target.node.thread.id }?.thread
                        refreshed = try await refreshedReveal(target.node, thread: thread, projects: next)
                    } else { break }
                }
            }
            guard current == generation, !Task.isCancelled else { return }
            if appending {
                let existing = Dictionary(uniqueKeysWithValues: groups.map { ($0.project.id, $0) })
                let extra = extraProject
                if let extra { groups.removeAll { $0 === extra }; extraProject = nil }
                var additions: [ProjectGroup] = []
                for group in next {
                    if let loaded = existing[group.project.id] {
                        if loaded.project != group.project { loaded.project = group.project; loaded.revision += 1 }
                        if loaded === extra { additions.append(loaded) }
                    } else { additions.append(group) }
                }
                groups += additions
                if let extra, !groups.contains(where: { $0 === extra }) { groups.append(extra); extraProject = extra }
            } else { groups = next; extraProject = nil }
            if !selectedProjects.isEmpty {
                let refreshedProjects = Dictionary(uniqueKeysWithValues: next.map { ($0.project.id, $0.project) })
                let refreshedSelection = selectedProjects.map { project in
                    var refreshed = refreshedProjects[project.id] ?? project
                    refreshed.projectIds = project.projectIds
                    return refreshed
                }
                if refreshedSelection != selectedProjects { selectedProjects = refreshedSelection.sorted(by: Self.projectPrecedes) }
            }
            if let target, context == navigationContext, selectedThreadID == target.node.thread.id, target.node === revealTarget?.node {
                updateReveal(refreshed)
            }
            includeRevealedThread()
            projectCursor = cursor
            hasMoreProjects = more; revision += 1; error = nil
            self.catalogRevision = catalogRevision
        } catch is CancellationError {
        } catch { if current == generation { self.error = error.localizedDescription }; return }
        if !appending, current == generation, !Task.isCancelled {
            await loadSidebarThreads(); await searchThreads()
        }
    }
    private func sortSidebarThreads() {
        sidebarThreads.sort { ($0.thread.sidebarAt ?? 0) != ($1.thread.sidebarAt ?? 0) ? ($0.thread.sidebarAt ?? 0) > ($1.thread.sidebarAt ?? 0) : $0.thread.id < $1.thread.id }
    }
    func loadSidebarThreads(append: Bool = false) async {
        guard !append || (!loadingThreads && hasMoreThreads) else { return }
        sidebarGeneration += 1; let requestID = sidebarGeneration, scope = selectedProjectIDs
        loadingThreads = true
        defer { if requestID == sidebarGeneration { loadingThreads = false } }
        do {
            var request: [String: Any] = ["op": "sidebarThreads", "limit": append ? 80 : max(80, sidebarThreads.count - (sidebarRevealID == nil ? 0 : 1))]
            if !scope.isEmpty { request["projectIds"] = Array(scope) }
            if append, let cursor = sidebarCursor { request["afterTime"] = cursor.sidebarAt ?? 0; request["afterId"] = cursor.id }
            let page: Page<SidebarThread> = try await store.call(request)
            guard requestID == sidebarGeneration, scope == selectedProjectIDs, !Task.isCancelled else { return }
            if append {
                if let id = sidebarRevealID { sidebarThreads.removeAll { $0.thread.id == id } }
                let incoming = Set(page.items.map { $0.thread.id })
                sidebarThreads.removeAll { incoming.contains($0.thread.id) }; sidebarThreads += page.items
            } else { sidebarThreads = page.items }
            sidebarCursor = page.items.last?.thread ?? (append ? sidebarCursor : nil)
            sidebarRevealID = nil
            if let target = revealTarget, selectedThreadID == target.node.thread.id,
               scope.isEmpty || scope.contains(target.project.id), !sidebarThreads.contains(where: { $0.thread.id == target.node.thread.id }) {
                sidebarThreads.append(SidebarThread(thread: target.node.thread, project: target.project)); sidebarRevealID = target.node.thread.id
            }
            sortSidebarThreads(); hasMoreThreads = page.hasMore; sidebarRevision += 1; error = nil
        } catch is CancellationError {} catch { if requestID == sidebarGeneration { self.error = error.localizedDescription } }
    }
    /// Update only a loaded project's rows when execution metadata changes.
    public func updateExecutionThread(_ thread: ThreadSummary) {
        if let index = sidebarThreads.firstIndex(where: { $0.thread.id == thread.id }), sidebarThreads[index].thread != thread {
            sidebarThreads[index] = SidebarThread(thread: thread, project: sidebarThreads[index].project); sortSidebarThreads(); sidebarRevision += 1
        }
        guard let group = groups.first(where: { $0.project.id == thread.projectId }), thread.parentId == nil else { return }
        if let index = group.threads.firstIndex(where: { $0.thread.id == thread.id }) {
            let previous = group.threads[index].thread
            guard previous.status != thread.status || previous.provider != thread.provider || previous.title != thread.title || previous.goal != thread.goal else { return }
            group.threads[index] = ThreadNode(thread)
            if previous.updatedAt != thread.updatedAt {
                group.threads.sort { ($0.thread.updatedAt ?? 0) != ($1.thread.updatedAt ?? 0) ? ($0.thread.updatedAt ?? 0) > ($1.thread.updatedAt ?? 0) : $0.thread.id < $1.thread.id }
                group.cursor = group.threads.last?.thread
            }
        } else if group.revealedThread?.thread.id == thread.id {
            let node = ThreadNode(thread); group.revealedThread = node
            if revealTarget?.node.thread.id == thread.id { revealTarget = (group.project, node) }
        } else { return }
        group.revision += 1; revision += 1
    }
    public func load(_ group: ProjectGroup, append: Bool = false) async {
        guard !group.loading else { return }
        let appending = append && group.loaded
        group.request += 1; let current = group.request
        let target = !appending && revealTarget?.project.id == group.project.id ? revealTarget : nil, context = navigationContext
        group.loading = true
        defer { if group.request == current { group.loading = false } }
        do {
            var request: [String: Any] = ["op": "threads", "workspace": true, "projectId": group.project.id, "limit": 80]
            if appending, let last = group.cursor { request["afterTime"] = last.updatedAt ?? 0; request["afterId"] = last.id }
            let page: Page<ThreadSummary> = try await store.call(request)
            guard current == group.request, !Task.isCancelled, groups.contains(where: { $0 === group }) else { return }
            var refreshed = target
            if let target, context == navigationContext, target.node === revealTarget?.node {
                refreshed = try await refreshedReveal(target.node, thread: page.items.first { $0.id == target.node.thread.id }, projects: [])
            }
            guard current == group.request, !Task.isCancelled, groups.contains(where: { $0 === group }) else { return }
            if appending {
                let existing = Dictionary(uniqueKeysWithValues: group.threads.enumerated().map { ($0.element.thread.id, $0.offset) })
                for thread in page.items {
                    if let index = existing[thread.id] { group.threads[index] = ThreadNode(thread) }
                    else { group.threads.append(ThreadNode(thread)) }
                }
            } else { group.threads = page.items.map(ThreadNode.init) }
            group.cursor = page.items.last ?? (appending ? group.cursor : nil)
            if let target, context == navigationContext, selectedThreadID == target.node.thread.id, target.node === revealTarget?.node {
                updateReveal(refreshed)
            }
            includeRevealedThread()
            group.loaded = true; group.hasMore = page.hasMore; group.revision += 1; revision += 1
        } catch is CancellationError {
        } catch {
            if current == group.request, groups.contains(where: { $0 === group }) { self.error = error.localizedDescription }
        }
    }
    public func searchThreads(append: Bool = false) async {
        guard !searchQuery.isEmpty, !searching else { return }
        if append { guard searchResultsCurrent, hasMoreSearchResults else { return } }
        else if searchResultsCurrent && searchError == nil { return }
        searchGeneration += 1; let current = searchGeneration, query = searchQuery, projectIDs = selectedProjectIDs
        searching = true
        defer { if current == searchGeneration { searching = false } }
        do {
            var request: [String: Any] = ["op": "searchThreads", "query": query, "limit": 80]
            if !projectIDs.isEmpty { request["projectIds"] = Array(projectIDs) }
            if append, let cursor = searchCursor { request["afterTime"] = cursor.updatedAt; request["afterId"] = cursor.id }
            let page: Page<SearchThread> = try await store.call(request)
            guard current == searchGeneration, query == searchQuery, projectIDs == selectedProjectIDs, !Task.isCancelled else { return }
            if append {
                var merged = searchResults
                for thread in page.items {
                    if let index = searchResultIndices[thread.id] { merged[index] = thread }
                    else { merged.append(thread) }
                }
                searchResults = merged
            } else { searchResults = page.items }
            searchCursor = page.items.last ?? (append ? searchCursor : nil)
            hasMoreSearchResults = page.hasMore; loadedSearchQuery = query; loadedSearchProjectIDs = projectIDs; searchError = nil
            searchResultsRevision += 1
        } catch is CancellationError {
        } catch {
            if current == searchGeneration, query == searchQuery, projectIDs == selectedProjectIDs { searchError = error.localizedDescription }
        }
    }
    public func createThread(projectID requestedProjectID: String? = nil, using create: ((String) async throws -> String)?) async -> String? {
        guard !creatingThread else { return nil }
        guard let create else { error = "Connect the orchestrator to create conversations."; return nil }
        creatingThread = true; error = nil
        defer { creatingThread = false }
        let selection = selectedThreadID
        var intent = navigationIntent
        do {
            var projectID = requestedProjectID
            if projectID == nil, let selection {
                let detail: ThreadDetail = try await store.call(["op": "thread", "id": selection])
                guard let id = detail.thread?.projectId else { throw CodeError(message: "The selected conversation is no longer available.") }
                projectID = id
            }
            if projectID == nil {
                let page: Page<Project> = try await store.call(["op": "projects", "workspace": true, "limit": 1])
                projectID = page.items.first?.id
            }
            guard let projectID else { throw CodeError(message: "Choose a project before starting a conversation.") }
            guard navigationIntent == intent else { return nil }
            let id = try await create(projectID)
            guard navigationIntent == intent else { return nil }
            search = ""; intent = navigationIntent
            if let group = groups.first(where: { $0.project.id == projectID }) {
                group.request += 1; group.loading = false
            }
            let created: ThreadDetail = try await store.call(["op": "thread", "id": id])
            guard navigationIntent == intent else { return nil }
            let createdProjectID = created.thread?.projectId ?? projectID
            if let group = groups.first(where: { $0.project.id == createdProjectID }) {
                group.loading = false
                await load(group)
                await loadSidebarThreads()
            } else {
                await refresh(projects: selectedProjects)
            }
            guard navigationIntent == intent else { return nil }
            selectedThreadID = id
            return id
        } catch {
            if navigationIntent == intent { self.error = error.localizedDescription }
            return nil
        }
    }
}

@MainActor public struct ChatActions {
    public var send: ((String, String, String) async throws -> Void)?
    public var acknowledgeSend: ((String, String, Bool) async throws -> Void)?
    public var stop: ((String) async throws -> Void)?
    public var goal: ((String, String, String) async throws -> Void)?
    public var newThread: ((String) async throws -> String)?
    public var resume: ((String) async throws -> Void)?
    public var respond: ((String, String, Bool?, String?) async throws -> Void)?
    public var configureProvider: ((String, String) async throws -> Void)?
    public var configureModel: ((String, String, String?) async throws -> Void)?
    public init() {}
}

public struct ChatModel: Identifiable, Equatable, Sendable {
    public let id: String
    public let provider: String
    public let title: String
    public let efforts: [String]
    public init(id: String, provider: String, title: String, efforts: [String]) {
        self.id = id; self.provider = provider; self.title = title; self.efforts = efforts
    }
}

@MainActor @Observable public final class SubagentListModel {
    public let store: HistoryStore
    public let parentID: String
    public var search = ""
    public private(set) var items: [ThreadSummary] = [] {
        didSet { indices = Dictionary(uniqueKeysWithValues: items.enumerated().map { ($0.element.id, $0.offset) }); revision += 1 }
    }
    @ObservationIgnored private(set) var indices: [String: Int] = [:]
    private(set) var revision = 0
    public private(set) var hasMore = false
    public private(set) var loading = false
    public private(set) var error: String?
    private var loadedQuery: String?
    public var resultsCurrent: Bool { loadedQuery == search }
    @ObservationIgnored private var generation = 0
    public init(store: HistoryStore, parentID: String) { self.store = store; self.parentID = parentID }
    public func load(append: Bool = false) async {
        guard !append || !loading else { return }
        generation += 1; let current = generation, query = search
        let appending = append && loadedQuery == query
        loading = true
        defer { if current == generation { loading = false } }
        do {
            var request: [String: Any] = ["op": "subagents", "parentId": parentID, "query": query, "limit": 80]
            if appending, let last = items.last {
                guard let sequence = last.sequence else { throw CodeError(message: "Subagent paging cursor is unavailable") }
                request["before"] = sequence
            }
            let page: Page<ThreadSummary> = try await store.call(request)
            guard current == generation, query == search, !Task.isCancelled else { return }
            items = appending ? items + page.items : page.items; hasMore = page.hasMore; loadedQuery = query; error = nil
        } catch is CancellationError {
        } catch { if current == generation, query == search, !Task.isCancelled { self.error = error.localizedDescription } }
    }
}

@MainActor @Observable public final class ConversationModel {
    public let store: HistoryStore
    public var actions = ChatActions()
    public var executionDidChange: ((ThreadSummary) -> Void)?
    public var models: [ChatModel] = []
    private(set) var loadingModels = false
    private(set) var modelCatalogError: String?
    private(set) var modelCatalogGeneration = 0
    private(set) var searchingModels = false
    private var modelCatalogLoaded: [String: Date] = [:]
    private var modelCatalogErrors: [String: String] = [:]
    private var nativeModelCatalogs: [String: NativeModelCatalog] = [:]
    private var browsedModelProvider: String?
    var modelPickerProvider: String { browsedModelProvider ?? thread?.provider ?? "codex" }
    var modelPickerModels: [ChatModel] { thread == nil ? [] : models(for: modelPickerProvider) }
    var modelSearchModels: [ChatModel] { usesNativeModelCatalog ? ["codex", "claude"].flatMap { models(for: $0) } : availableModels }
    @ObservationIgnored private var modelCatalogTasks: [String: Task<Void, Never>] = [:]
    var usesNativeModelCatalog: Bool { execution != nil }
    var canChooseModel: Bool {
        guard actions.configureModel != nil else { return false }
        return usesNativeModelCatalog ? thread?.canConfigureProvider == true : !availableModels.isEmpty
    }
    public private(set) var agentRequests: [AgentRequest] = []
    var agentAnswers: [String: [String: String]] = [:]
    public private(set) var nativeGoalAvailable = false
    public private(set) var canResumeExecution = false
    public var canChooseProvider: Bool { thread?.canConfigureProvider == true && actions.configureProvider != nil }
    public var canSend: Bool { thread?.canExecute != false && actions.send != nil }
    public var canStop: Bool { thread?.canExecute != false && actions.stop != nil }
    public var canSetGoal: Bool { thread?.canExecute != false && actions.goal != nil && (execution == nil || nativeGoalAvailable || thread?.provider == "codex") }
    @ObservationIgnored private var execution: NativeAgentExecution?
    @ObservationIgnored private var executionPoll: Task<Void, Never>?
    public func connectExecution(_ execution: NativeAgentExecution) {
        self.execution = execution
        invalidateModelCatalog()
        actions.configureProvider = { try await execution.configureProvider($0, provider: $1) }
        actions.configureModel = { [weak self] id, model, effort in
            guard let thread = self?.thread, thread.id == id, let catalog = self?.nativeModelCatalogs[thread.provider] else { throw CodeError(message: "This model choice no longer belongs to the current conversation.") }
            try await execution.configureModel(id, provider: thread.provider, model: model, effort: effort, node: catalog.node, cwd: catalog.cwd)
        }
        actions.newThread = { try await execution.newThread(project: $0) }
        actions.send = { try await execution.send($0, text: $1, mode: $2) }
        actions.acknowledgeSend = { try await execution.acknowledgeSend($0, text: $1, clearDraft: $2) }
        actions.stop = { try await execution.interrupt($0) }
        actions.goal = { try await execution.goal($0, objective: $1, status: $2) }
        actions.resume = { try await execution.resume($0) }
        actions.respond = { try await execution.respond($0, request: $1, allow: $2, answer: $3) }
        pollExecution()
    }
    public func suspendExecutionPolling() { executionPoll?.cancel(); executionPoll = nil }
    private func pollExecution() {
        executionPoll?.cancel()
        guard let execution, let id = thread?.id else { return }
        executionPoll = Task { [weak self] in
            var pollingError: String?
            while !Task.isCancelled {
                do {
                    guard let snapshot = try await execution.refresh(id), !Task.isCancelled, let self, self.thread?.id == id else { return }
                    self.agentRequests = snapshot.requests
                    let requestIDs = Set(snapshot.requests.map(\.id))
                    self.agentAnswers = self.agentAnswers.filter { requestIDs.contains($0.key) }
                    self.nativeGoalAvailable = snapshot.canSetGoal; self.canResumeExecution = snapshot.canResume
                    if let error = snapshot.error { self.error = error; pollingError = error }
                    else {
                        if self.error == pollingError { self.error = nil }
                        pollingError = nil
                    }
                    await self.refreshLatest()
                    try await Task.sleep(for: snapshot.hasMore ? .milliseconds(20) : snapshot.active ? .milliseconds(700) : .seconds(5))
                } catch is CancellationError { return }
                catch {
                    guard !Task.isCancelled, let self, self.thread?.id == id else { return }
                    pollingError = error.localizedDescription; self.error = pollingError
                    try? await Task.sleep(for: .seconds(5))
                }
            }
        }
    }
    public func resumeExecution() async {
        guard let id = thread?.id, canResumeExecution, let resume = actions.resume, !pending.contains("resume:\(id)") else { return }
        let lock = "resume:\(id)"; pending.insert(lock); defer { pending.remove(lock); if thread?.id == id { pollExecution() } }
        do { try await resume(id); if thread?.id == id { error = nil } }
        catch { if thread?.id == id { self.error = error.localizedDescription } }
    }
    public func respond(to request: AgentRequest, allow: Bool? = nil, answers: [String: String]? = nil) async {
        guard let id = thread?.id, let respond = actions.respond, agentRequests.contains(request), !pending.contains("request:\(request.id)") else { return }
        let lock = "request:\(request.id)"; pending.insert(lock); defer { pending.remove(lock) }
        do {
            if let allow { guard allow ? request.canAllow : request.canDecline else { throw CodeError(message: "This decision was not offered by the agent") } }
            else if answers == nil && !request.canCancel { throw CodeError(message: "This request cannot be declined here") }
            let answer: String?
            if let answers {
                guard request.canAnswer, Set(answers.keys) == Set(request.questions.map(\.id)), answers.values.allSatisfy({ !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }) else { throw CodeError(message: "Answer every question before continuing") }
                answer = String(data: try JSONSerialization.data(withJSONObject: answers), encoding: .utf8)
            } else { answer = nil }
            try await respond(id, request.id, allow, answer)
            if thread?.id == id { error = nil; pollExecution() }
        } catch { if thread?.id == id { self.error = error.localizedDescription } }
    }
    public private(set) var thread: ThreadSummary? {
        didSet {
            updateStopPhase(previousThreadID: oldValue?.id)
            if usesNativeModelCatalog && (oldValue?.id != thread?.id || (oldValue?.provider != thread?.provider && !searchingModels && browsedModelProvider != thread?.provider) || oldValue?.canConfigureProvider != thread?.canConfigureProvider) { invalidateModelCatalog() }
        }
    }
    public private(set) var project: Project? {
        didSet {
            if usesNativeModelCatalog && (oldValue?.id != project?.id || oldValue?.path != project?.path || oldValue?.iconSource?.nodeId != project?.iconSource?.nodeId || oldValue?.iconSource?.cwd != project?.iconSource?.cwd) { invalidateModelCatalog() }
        }
    }
    public private(set) var parentTitle: String?
    public private(set) var subagents: [ThreadSummary] = []
    public private(set) var hasMoreSubagents = false
    private(set) var workTurns: [WorkTurn] = []
    public private(set) var items: [TranscriptItem] = []
    public private(set) var hasOlder = false
    public private(set) var hasNewer = false
    public private(set) var revision = 0
    public private(set) var scrollToLatest = true
    struct MessageReveal { let token: UUID; let itemID: String }
    private(set) var messageReveal: MessageReveal?
    public private(set) var loading = false
    private(set) var opening = false
    public var error: String?
    public var delivery = "steer"
    var composerFocusRequest = 0
    public private(set) var draftSaveError: String?
    public private(set) var pending = Set<String>()
    enum StopPhase { case pending, timedOut, landed }
    private(set) var stopPhase: StopPhase?
    @ObservationIgnored private var stopTimer: Task<Void, Never>?
    @ObservationIgnored private var stopRequests: [String: UUID] = [:]
    @ObservationIgnored private(set) var generation = 0
    private var drafts: [String: (text: String, revision: Int)] = [:]
    @ObservationIgnored private var dirtyDrafts = Set<String>()
    @ObservationIgnored private var draftSaveTask: Task<Void, Error>?
    @ObservationIgnored private var draftSaveDelay: Task<Void, Never>?
    @ObservationIgnored private var refreshing = false
    @ObservationIgnored private var refreshAgain = false
    @ObservationIgnored private var refreshAfterLoading = false
    @ObservationIgnored var followsLatest = true
    public var draft: String {
        get { thread.flatMap { drafts[$0.id]?.text } ?? "" }
        set { if let id = thread?.id { setDraft(newValue, for: id) } }
    }
    private func setDraft(_ text: String, for id: String) {
        // A normalization-only edit still needs its own saved draft revision.
        if let previous = drafts[id]?.text, (previous as NSString).isEqual(to: text) { return }
        drafts[id] = (text, (drafts[id]?.revision ?? 0) + 1)
        dirtyDrafts.insert(id); _ = saveDrafts()
    }
    private func discardSavedDraft(_ id: String) {
        if thread?.id != id && !dirtyDrafts.contains(id) && !pending.contains("send:\(id)") { drafts.removeValue(forKey: id) }
    }
    private func saveDrafts() -> Task<Void, Error> {
        if let draftSaveTask { return draftSaveTask }
        // Flush wakes only the coalescing timer; an in-flight write must finish.
        let delay = Task { try? await Task.sleep(for: .milliseconds(250)); return }
        draftSaveDelay = delay
        let task = Task<Void, Error> {
            defer { draftSaveTask = nil }
            do {
                // Coalesce input without waiting for the user to stop typing.
                await delay.value
                draftSaveDelay = nil
                while !dirtyDrafts.isEmpty {
                    let snapshot = Dictionary(uniqueKeysWithValues: dirtyDrafts.compactMap { id in drafts[id].map { (id, $0) } })
                    try await store.write(["drafts": snapshot.map { ["threadId": $0.key, "text": $0.value.text] }])
                    for (id, saved) in snapshot {
                        if drafts[id]?.revision == saved.revision { dirtyDrafts.remove(id) }
                        discardSavedDraft(id)
                    }
                }
                draftSaveError = nil
            } catch {
                draftSaveError = "Could not save draft: \(error.localizedDescription)"
                throw error
            }
        }
        draftSaveTask = task; return task
    }
    /// Hosts await this before closing their store or terminating the application.
    public func flushDrafts() async throws {
        while !dirtyDrafts.isEmpty || draftSaveTask != nil {
            let task = saveDrafts()
            draftSaveDelay?.cancel()
            try await task.value
        }
    }
    public init(store: HistoryStore) { self.store = store }
    deinit { stopTimer?.cancel(); executionPoll?.cancel(); for task in modelCatalogTasks.values { task.cancel() } }
    public var active: Bool { ["running", "starting", "queued", "waiting"].contains(thread?.status ?? "") }
    public var availableModels: [ChatModel] {
        guard let provider = thread?.provider else { return [] }
        return models(for: provider)
    }
    private func models(for provider: String) -> [ChatModel] {
        if usesNativeModelCatalog && thread?.canConfigureProvider != true { return [] }
        var choices = models.filter { $0.provider == provider }
        if usesNativeModelCatalog, let thread, thread.provider == provider, let id = thread.model, !choices.contains(where: { $0.id == id }) {
            choices.insert(ChatModel(id: id, provider: thread.provider, title: id, efforts: []), at: 0)
        }
        return choices
    }
    public var configuringModel: Bool { pending.contains("model:\(thread?.id ?? "")") }
    private func invalidateModelCatalog() {
        modelCatalogGeneration += 1
        for task in modelCatalogTasks.values { task.cancel() }
        modelCatalogTasks = [:]
        models = []; loadingModels = false; modelCatalogLoaded = [:]; modelCatalogErrors = [:]; modelCatalogError = nil
        nativeModelCatalogs = [:]; browsedModelProvider = nil; searchingModels = false
    }
    func browseModels(provider: String) {
        guard usesNativeModelCatalog, canChooseModel, !opening, !configuringModel,
              !pending.contains("send:\(thread?.id ?? "")"), ["codex", "claude"].contains(provider) else { return }
        if modelPickerProvider != provider {
            modelCatalogGeneration += 1
        }
        browsedModelProvider = provider
        loadModels()
    }
    func searchModels(_ query: String) {
        guard usesNativeModelCatalog else { return }
        let searching = !query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        guard searching != searchingModels else { return }
        if searching { browsedModelProvider = modelPickerProvider }
        searchingModels = searching; modelCatalogGeneration += 1
        if searching { loadModels() } else { updateModelCatalogState() }
    }
    private func updateModelCatalogState() {
        let providers = searchingModels ? ["codex", "claude"] : [modelPickerProvider]
        loadingModels = providers.contains { modelCatalogTasks[$0] != nil }
        let errors = providers.compactMap { provider -> String? in
            guard let error = modelCatalogErrors[provider] else { return nil }
            return searchingModels ? "\(provider == "claude" ? "Claude" : "Codex"): \(error)" : error
        }
        modelCatalogError = errors.isEmpty ? nil : errors.joined(separator: "\n")
    }
    func loadModels(refresh: Bool = false) {
        guard let execution, canChooseModel, !opening, let thread, let projectID = thread.projectId else { return }
        let providers = searchingModels ? ["codex", "claude"] : [modelPickerProvider]
        if refresh { modelCatalogGeneration += 1 }
        for provider in providers {
            if refresh {
                modelCatalogTasks[provider]?.cancel(); modelCatalogTasks[provider] = nil
            } else if modelCatalogTasks[provider] != nil { continue }
            else if modelCatalogLoaded[provider].map({ Date().timeIntervalSince($0) < (modelCatalogErrors[provider] == nil ? 300 : 15) }) == true { continue }
            modelCatalogErrors[provider] = nil
            modelCatalogTasks[provider] = Task { [weak self, execution] in
                defer {
                    if !Task.isCancelled {
                        self?.modelCatalogTasks[provider] = nil
                        self?.updateModelCatalogState()
                    }
                }
                do {
                    let catalog = try await execution.modelCatalog(project: projectID, provider: provider, refresh: refresh)
                    guard !Task.isCancelled, let self, self.execution === execution, self.canChooseModel,
                          self.thread?.id == thread.id, self.project?.id == projectID else { return }
                    self.nativeModelCatalogs[provider] = catalog
                    self.models.removeAll { $0.provider == provider }; self.models += catalog.models
                    self.modelCatalogErrors[provider] = catalog.error; self.modelCatalogLoaded[provider] = Date()
                } catch is CancellationError {
                } catch {
                    guard !Task.isCancelled, let self, self.execution === execution, self.canChooseModel,
                          self.thread?.id == thread.id, self.project?.id == projectID else { return }
                    self.modelCatalogErrors[provider] = error.localizedDescription; self.modelCatalogLoaded[provider] = Date()
                }
            }
        }
        updateModelCatalogState()
    }
    public func open(_ id: String, messageSequence: Int64? = nil) async {
        generation += 1; let current = generation
        loading = true; opening = true; error = nil; messageReveal = nil
        if usesNativeModelCatalog && thread?.id != id { invalidateModelCatalog() }
        if !dirtyDrafts.isEmpty { _ = saveDrafts() }
        defer { finishLoading(current) }
        do {
            let detail: ThreadDetail = try await store.call(["op": "openThread", "id": id])
            var request: [String: Any] = ["op": "messages", "threadId": id, "limit": 80]
            if let messageSequence {
                guard messageSequence > 0 else { throw CodeError(message: "This message is no longer available") }
                request["after"] = messageSequence - 1
            }
            let page: TranscriptPage = try await store.call(request)
            if let messageSequence, page.items.first?.sequence != messageSequence { throw CodeError(message: "This message is no longer available") }
            let saved: DraftText? = drafts[id] == nil ? try await store.call(["op": "draft", "threadId": id]) : nil
            guard current == generation, !Task.isCancelled else { return }
            guard let thread = detail.thread else { throw CodeError(message: "This conversation is no longer available") }
            let previousID = self.thread?.id
            self.thread = thread; project = detail.project; parentTitle = detail.parentTitle
            if previousID != id { agentRequests = []; agentAnswers = [:]; nativeGoalAvailable = false; canResumeExecution = false }
            pollExecution()
            subagents = detail.subagents; hasMoreSubagents = detail.hasMoreSubagents; items = page.items; workTurns = page.turns ?? []
            if drafts[id] == nil { drafts[id] = (saved?.text ?? "", 0) }
            if let previousID { discardSavedDraft(previousID) }
            hasOlder = page.hasOlder; hasNewer = page.hasNewer
            followsLatest = messageSequence == nil; scrollToLatest = messageSequence == nil
            if messageSequence != nil, let target = page.items.first { messageReveal = MessageReveal(token: UUID(), itemID: target.id) }
            revision += 1
        } catch is CancellationError {
        } catch { if current == generation { self.error = error.localizedDescription } }
    }
    /// Keep a maximum of 160 transcript rows in Swift, regardless of history size.
    public func page(older: Bool) async {
        guard let id = thread?.id, !loading else { return }
        generation += 1; let current = generation; loading = true; messageReveal = nil
        defer { finishLoading(current) }
        do {
            var request: [String: Any] = ["op": "messages", "threadId": id, "limit": 80]
            if older { request["before"] = items.first?.sequence ?? Int64.max }
            else { request["after"] = items.last?.sequence ?? 0 }
            let page: TranscriptPage = try await store.call(request)
            guard current == generation else { return }
            if older {
                let combined = page.items + items; items = Array(combined.prefix(160))
                hasOlder = page.hasOlder; hasNewer = hasNewer || combined.count > 160
            } else {
                let combined = items + page.items; items = Array(combined.suffix(160))
                hasNewer = page.hasNewer; hasOlder = hasOlder || combined.count > 160
            }
            let retainedTurns = Set(items.compactMap(\.turnId))
            let incomingTurns = page.turns ?? []
            workTurns = workTurns.filter { turn in retainedTurns.contains(turn.id) && !incomingTurns.contains(where: { $0.id == turn.id }) } + incomingTurns
            followsLatest = false; scrollToLatest = false; revision += 1
        } catch is CancellationError {
        } catch { if current == generation { self.error = error.localizedDescription } }
    }
    private func finishLoading(_ current: Int) {
        guard current == generation else { return }
        loading = false; opening = false
        if refreshAfterLoading {
            refreshAfterLoading = false
            Task { await refreshLatest() }
        }
    }
    /// Host publishes persisted activity here; it does not refresh project navigation.
    public func refreshLatest() async {
        if refreshing { refreshAgain = true; return }
        refreshing = true
        defer {
            refreshing = false
            if refreshAgain { Task { await refreshLatest() } }
        }
        repeat {
            refreshAgain = false
            // Coalesce token bursts before crossing the Rust/Swift boundary.
            try? await Task.sleep(for: .milliseconds(16))
            guard !Task.isCancelled else { return }
            await readLatest()
        } while refreshAgain && !Task.isCancelled
    }
    private func readLatest() async {
        guard let id = thread?.id else { return }
        let current = generation, version = revision
        do {
            let detail: ThreadDetail = try await store.call(["op": "thread", "id": id])
            guard current == generation, version == revision else { refreshAgain = refreshAgain || (thread?.id == id); return }
            let previous = thread
            thread = detail.thread; project = detail.project; parentTitle = detail.parentTitle
            if let thread, previous?.status != thread.status || previous?.provider != thread.provider || previous?.title != thread.title || previous?.goal != thread.goal {
                executionDidChange?(thread)
            }
            subagents = detail.subagents; hasMoreSubagents = detail.hasMoreSubagents
            guard !loading else { refreshAfterLoading = true; return }
            let follow = followsLatest && !hasNewer
            var request: [String: Any] = ["op": "messages", "threadId": id, "limit": follow ? max(80, items.count) : max(1, items.count)]
            if !follow, let first = items.first { request["after"] = first.sequence - 1 }
            request["known"] = Dictionary(uniqueKeysWithValues: items.map { (String($0.sequence), $0.revision) })
            let page: TranscriptPage = try await store.call(request)
            guard current == generation, version == revision else { refreshAgain = refreshAgain || (thread?.id == id); return }
            guard follow == (followsLatest && !hasNewer) else { refreshAgain = true; return }
            var merged = Dictionary(uniqueKeysWithValues: items.map { ($0.sequence, $0) })
            for item in page.items { merged[item.sequence] = item }
            let next = try page.order.map { sequence in
                guard let item = merged[sequence] else { throw CodeError(message: "The history refresh is missing a message") }
                return item
            }
            if items != next || workTurns != (page.turns ?? []) || previous?.status != thread?.status { items = next; workTurns = page.turns ?? []; revision += 1 }
            hasOlder = page.hasOlder; hasNewer = page.hasNewer; scrollToLatest = false
        } catch is CancellationError {
        } catch { if current == generation { self.error = error.localizedDescription } }
    }
    public func send(alternate: Bool = false) async {
        guard canSend, !opening, !configuringModel, let thread, let send = actions.send, !pending.contains("send:\(thread.id)") else { return }
        let text = draft; guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        let draftRevision = drafts[thread.id]?.revision
        defer { if self.thread?.id == thread.id { pollExecution() } }
        let lock = "send:\(thread.id)"; pending.insert(lock); error = nil; defer { pending.remove(lock); discardSavedDraft(thread.id) }
        let selectedDelivery = alternate ? (delivery == "queue" ? "steer" : "queue") : delivery
        let mode = active ? (thread.provider == "codex" ? selectedDelivery : "queue") : "send"
        do {
            if actions.acknowledgeSend != nil { try await flushDrafts() }
            try await send(thread.id, text, mode)
            if let acknowledge = actions.acknowledgeSend {
                try await flushDrafts()
                try await acknowledge(thread.id, text, drafts[thread.id]?.revision == draftRevision)
            }
            if drafts[thread.id]?.revision == draftRevision { setDraft("", for: thread.id) }
        } catch { if self.thread?.id == thread.id { self.error = error.localizedDescription } }
    }
    public func stop() async {
        guard canStop, !opening, let id = thread?.id, let stop = actions.stop, active || stopPhase == .timedOut,
              stopPhase != .pending, !pending.contains("stop:\(id)") || stopPhase == .timedOut else { return }
        let request = UUID(), lock = "stop:\(id)"
        stopRequests[id] = request; pending.insert(lock); error = nil; setStopPhase(.pending)
        defer { if stopRequests[id] == request { stopRequests.removeValue(forKey: id); pending.remove(lock) } }
        defer { if thread?.id == id { pollExecution() } }
        do { try await stop(id) }
        catch { if thread?.id == id, stopRequests[id] == request { self.error = error.localizedDescription } }
    }
    private func updateStopPhase(previousThreadID: String?) {
        if previousThreadID != thread?.id {
            setStopPhase(thread.map { pending.contains("stop:\($0.id)") } == true ? .pending : nil)
        }
        if !active && (stopPhase == .pending || stopPhase == .timedOut) {
            if let id = thread?.id { stopRequests.removeValue(forKey: id); pending.remove("stop:\(id)") }
            setStopPhase(.landed)
        } else if active && stopPhase == .landed { setStopPhase(nil) }
    }
    private func setStopPhase(_ phase: StopPhase?) {
        stopTimer?.cancel(); stopTimer = nil; stopPhase = phase
        guard phase == .pending || phase == .landed else { return }
        stopTimer = Task { [weak self] in
            do { try await Task.sleep(for: phase == .pending ? .seconds(10) : .milliseconds(500)) }
            catch { return }
            guard !Task.isCancelled else { return }
            self?.setStopPhase(phase == .pending ? .timedOut : nil)
        }
    }
    @discardableResult public func configureProvider(_ provider: String) async -> Bool {
        guard canChooseProvider, !opening, !configuringModel, let thread,
              !pending.contains("send:\(thread.id)"), ["codex", "claude"].contains(provider),
              let configure = actions.configureProvider else { return false }
        if thread.provider == provider { return true }
        let lock = "model:\(thread.id)"; pending.insert(lock); error = nil; defer { pending.remove(lock) }
        do {
            try await configure(thread.id, provider)
            let detail: ThreadDetail = try await store.call(["op": "thread", "id": thread.id])
            guard let updated = detail.thread else { throw CodeError(message: "This conversation is no longer available") }
            executionDidChange?(updated)
            guard self.thread?.id == thread.id else { return false }
            self.thread = updated
            return updated.provider == provider
        } catch {
            if self.thread?.id == thread.id { self.error = error.localizedDescription }
            return false
        }
    }
    public func configureModel(id: String, effort: String?, provider: String? = nil) async {
        guard (!usesNativeModelCatalog || canChooseModel), !opening, !configuringModel, let thread, !pending.contains("send:\(thread.id)"),
              let configure = actions.configureModel,
              let choice = models(for: provider ?? thread.provider).first(where: { $0.id == id }),
              usesNativeModelCatalog || choice.provider == thread.provider,
              effort.map(choice.efforts.contains) ?? true else { return }
        guard thread.provider != choice.provider || thread.model != id || thread.effort != effort else { return }
        let lock = "model:\(thread.id)"; pending.insert(lock); error = nil; defer { pending.remove(lock) }
        do {
            if choice.provider != thread.provider, let execution {
                guard let catalog = nativeModelCatalogs[choice.provider] else { throw CodeError(message: "Reload this provider's models before selecting.") }
                try await execution.configureModel(thread.id, provider: choice.provider, model: id, effort: effort, node: catalog.node, cwd: catalog.cwd, expectedProvider: thread.provider)
            } else {
                try await configure(thread.id, id, effort)
            }
            let detail: ThreadDetail = try await store.call(["op": "thread", "id": thread.id])
            guard let updated = detail.thread else { throw CodeError(message: "This conversation is no longer available") }
            executionDidChange?(updated)
            if self.thread?.id == thread.id { self.thread = updated }
        } catch { if self.thread?.id == thread.id { self.error = error.localizedDescription } }
    }
    public func setGoal(objective: String, status: String) async {
        guard canSetGoal, let id = thread?.id, let goal = actions.goal, !pending.contains("goal:\(id)") else { return }
        let lock = "goal:\(id)"; pending.insert(lock); error = nil; defer { pending.remove(lock) }
        defer { if thread?.id == id { pollExecution() } }
        do { try await goal(id, objective, status); if thread?.id == id { await refreshLatest() } }
        catch { if thread?.id == id { self.error = error.localizedDescription } }
    }
}
