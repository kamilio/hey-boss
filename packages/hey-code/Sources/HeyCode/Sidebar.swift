import SwiftUI
import AppKit

public struct ProjectSidebar: View {
    private enum PaletteMode: String, Identifiable { case commands, projects; var id: String { rawValue } }
    @Bindable var navigation: NavigationModel
    let currentProjectID: String?
    private let open: (String) -> Void
    private let openMessage: ((String, Int64) -> Void)?
    let activate: (String) -> Void
    let newChat: (String?) -> Void
    @State private var searchSelection: SidebarSearchSelection?
    @State private var searchScrollRequest = 0
    @State private var searchHovered = false
    @State private var searchFocused = false
    @FocusState private var clearFocused: Bool
    @FocusState private var projectFocused: Bool
    @FocusState private var newThreadFocused: Bool
    @State private var projectKeyboardFocus = true
    @State private var newThreadKeyboardFocus = true
    @State private var showingHistoryError = false
    @State private var choosing = false
    @State private var palette: PaletteMode?
    @State private var preparingNewThread = false
    @State private var newThreadRequest = 0
    @State private var searchAction: (() -> Void)?
    public init(navigation: NavigationModel, currentProjectID: String? = nil, open: @escaping (String) -> Void, openMessage: ((String, Int64) -> Void)? = nil, activate: ((String) -> Void)? = nil, newChat: @escaping (String?) -> Void) {
        self.currentProjectID = currentProjectID
        self.navigation = navigation; self.open = open; self.openMessage = openMessage; self.activate = activate ?? open; self.newChat = newChat
    }
    public var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text("hey-code").font(.system(size: 14, weight: .medium)).tracking(-0.35)
                Spacer()
            }.padding(.leading, 84).padding(.trailing, 18).frame(height: 52)
            HStack(spacing: 4) {
                HStack(spacing: 8) {
                    Image(nsImage: CodeIcon.search).resizable().frame(width: 16, height: 16).foregroundStyle(Color(nsColor: CodeColor.sidebarIcon))
                    SidebarSearchField(text: $navigation.search, focused: $searchFocused, command: searchCommand).frame(maxWidth: .infinity)
                    if !navigation.search.isEmpty {
                        Button { navigation.search = ""; searchFocused = true } label: {
                            Image(nsImage: CodeIcon.close).resizable().frame(width: 12, height: 12).frame(width: 20, height: 20).contentShape(Rectangle())
                        }.buttonStyle(SidebarHeaderButtonStyle(focused: clearFocused, compact: true))
                            .focusable(interactions: .edit).focusEffectDisabled().focused($clearFocused)
                            .onKeyPress(keys: [.space, .return], phases: [.down, .repeat]) { press in
                                if press.phase == .down { navigation.search = ""; searchFocused = true }
                                return .handled
                            }
                            .accessibilityLabel("Clear thread search")
                            .accessibilityIdentifier("clear-thread-search")
                    }
                }.padding(.horizontal, 8).frame(height: 32)
                    .background(searchFocused || clearFocused || searchHovered ? Color(nsColor: CodeColor.sidebarHover) : .clear, in: RoundedRectangle(cornerRadius: 6))
                    .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(searchFocused || clearFocused ? Color(nsColor: CodeColor.pickerFocusRing).opacity(0.7) : .clear, lineWidth: 1))
                    .onHover { searchHovered = $0 }
                HStack(spacing: 0) {
                    Button { projectKeyboardFocus = NSApp.currentEvent?.type == .keyDown; choosing.toggle() } label: {
                        Group {
                            if navigation.selectedProjects.count > 1 {
                                HStack(spacing: -4) {
                                    ProjectIcon(project: navigation.selectedProjects[0]).frame(width: 14, height: 14)
                                    ProjectIcon(project: navigation.selectedProjects[1]).frame(width: 14, height: 14)
                                        .background(Color(nsColor: CodeColor.sidebar), in: RoundedRectangle(cornerRadius: 3.5))
                                        .background(RoundedRectangle(cornerRadius: 5.5).fill(Color(nsColor: CodeColor.sidebar)).padding(-2))
                                }
                            }
                            else if let project = navigation.selectedProject { ProjectIcon(project: project).frame(width: 16, height: 16) }
                            else { Image(nsImage: CodeIcon.folder).resizable().frame(width: 16, height: 16) }
                        }.frame(width: 28, height: 28).contentShape(Rectangle())
                    }
                        .buttonStyle(SidebarHeaderButtonStyle(focused: projectFocused && projectKeyboardFocus && !choosing))
                        .focusable(interactions: .edit).focusEffectDisabled().focused($projectFocused)
                        .onChange(of: projectFocused) { _, focused in if !focused { projectKeyboardFocus = true } }
                        .onKeyPress(keys: [.space, .return, .upArrow, .downArrow]) { _ in projectKeyboardFocus = true; choosing = true; return .handled }
                        .accessibilityLabel(projectScopeLabel).help(projectScopeLabel)
                        .accessibilityIdentifier("project-selector-trigger")
                        .background(ProjectPopover(presented: $choosing, store: navigation.store, selectedIDs: navigation.selectedProjectIDs, revision: navigation.catalogRevision, choose: { project, toggle in
                            let scope: [Project]
                            if toggle, let project {
                                scope = navigation.selectedProjectIDs.contains(project.id) ? navigation.selectedProjects.filter { $0.id != project.id } : navigation.selectedProjects + [project]
                            } else { scope = project.map { [$0] } ?? [] }
                            Task { await navigation.refresh(projects: scope) }
                        }, restoreFocus: { projectKeyboardFocus = true; projectFocused = true }))
                    Button { newThreadKeyboardFocus = NSApp.currentEvent?.type == .keyDown; activateNewThread() } label: { Image(nsImage: CodeIcon.newThread).resizable().frame(width: 16, height: 16).frame(width: 28, height: 28).contentShape(Rectangle()) }
                        .buttonStyle(SidebarHeaderButtonStyle(focused: newThreadFocused && newThreadKeyboardFocus))
                        .focusable(interactions: .edit).focusEffectDisabled().focused($newThreadFocused)
                        .onChange(of: newThreadFocused) { _, focused in if !focused { newThreadKeyboardFocus = true } }
                        .onKeyPress(keys: [.space, .return], phases: [.down, .repeat]) { press in
                            if press.phase == .down { newThreadKeyboardFocus = true; activateNewThread() }
                            return .handled
                        }
                        .accessibilityLabel("New thread").help("New thread (⌘N)")
                        .accessibilityIdentifier("new-thread-trigger")
                        .disabled(newThreadDisabled)
                }
            }.padding(.horizontal, 8).padding(.bottom, 8)
            ZStack {
                VStack(spacing: 0) {
                    SidebarOutline(model: navigation, open: open, activate: activate, newChat: newChat).padding(.horizontal, 8)
                    if let error = navigation.error ?? navigation.projectSelectionSaveError { Text(error).font(.caption).foregroundStyle(.red).padding(12) }
                    if navigation.hasMoreProjects { Button("More projects") { Task { await navigation.refresh(append: true) } }.buttonStyle(.plain).font(.caption).padding(8).disabled(navigation.isLoading) }
                }.opacity(navigation.searchQuery.isEmpty ? 1 : 0).allowsHitTesting(navigation.searchQuery.isEmpty).accessibilityHidden(!navigation.searchQuery.isEmpty)
                if !navigation.searchQuery.isEmpty {
                    VStack(spacing: 0) {
                        SidebarSearchResults(model: navigation, activate: activate, selection: $searchSelection, scrollRequest: searchScrollRequest)
                            .overlay(alignment: .top) {
                                if navigation.searchResults.isEmpty {
                                    Text(navigation.searchResultsCurrent ? "No matching threads" : "Searching…")
                                        .font(.system(size: 13)).foregroundStyle(Color(nsColor: CodeColor.mutedText)).padding(.top, 18)
                                }
                            }
                        if let error = navigation.searchError ?? navigation.projectSelectionSaveError { Text(error).font(.caption).foregroundStyle(.red).padding(12) }
                    }.padding(.horizontal, 8)
                }
            }
            if let error = navigation.historyError {
                Button { showingHistoryError.toggle() } label: {
                    Label("Some history couldn’t sync", systemImage: "exclamationmark.circle")
                        .font(.system(size: 12)).foregroundStyle(.secondary)
                }.buttonStyle(.plain).padding(12)
                    .popover(isPresented: $showingHistoryError) {
                        VStack(alignment: .leading, spacing: 12) {
                            Text("History sync").font(.headline)
                            Text("Your saved chats are safe. Some external sessions could not be imported.")
                            ScrollView { Text(error).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading) }.frame(maxHeight: 220)
                        }.font(.system(size: 12)).padding(16).frame(width: 360)
                    }
            }
        }.frame(minWidth: 230, idealWidth: 264, maxWidth: 330).foregroundStyle(Color(nsColor: CodeColor.text)).background(Color(nsColor: CodeColor.sidebar))
            .background(SidebarShortcuts(open: {
                newThreadRequest += 1; preparingNewThread = false; palette = .commands
            }, newThread: beginNewThread, newLocalThread: {
                guard !navigation.creatingThread, !navigation.isLoading, !preparingNewThread else { return }
                newChat(nil)
            }))
            .sheet(item: $palette, onDismiss: {
                let action = searchAction; searchAction = nil; action?()
            }) { mode in
                CommandPalette(store: navigation.store, currentProjectID: currentProjectID, startsWithProjects: mode == .projects, catalogRevision: navigation.catalogRevision, open: { id in searchAction = { activate(id) } }, openMessage: openMessage.map { action in { id, sequence in searchAction = { action(id, sequence) } } }, chooseProject: { project in Task { await navigation.refresh(project: project) } }, newThread: { projectID in searchAction = { newChat(projectID) } })
            }
            .task(id: navigation.searchQuery) {
                if !navigation.searchQuery.isEmpty { try? await Task.sleep(for: .milliseconds(100)) }; guard !Task.isCancelled else { return }; await navigation.searchThreads()
            }
            .onDisappear { newThreadRequest += 1; preparingNewThread = false }
    }
    private var newThreadDisabled: Bool {
        preparingNewThread || navigation.creatingThread || navigation.isLoading || (navigation.groups.isEmpty && navigation.selectedProjects.isEmpty && navigation.selectedThreadID == nil)
    }
    private var projectScopeLabel: String {
        navigation.selectedProjects.isEmpty ? "Projects" : "Projects: " + navigation.selectedProjects.map(\.title).joined(separator: ", ")
    }
    private func activateNewThread() {
        guard !newThreadDisabled else { return }
        if NSApp.currentEvent?.modifierFlags.contains(.shift) == true { newChat(nil) }
        else if let project = navigation.selectedProject { newChat(project.id) }
        else { beginNewThread() }
    }
    private func beginNewThread() {
        guard !navigation.creatingThread, !navigation.isLoading, !preparingNewThread, palette == nil else { return }
        if navigation.selectedProjects.count > 1 { palette = .projects; return }
        preparingNewThread = true
        newThreadRequest += 1
        let request = newThreadRequest, scope = navigation.selectedProjectIDs, selection = navigation.selectedThreadID, query = navigation.searchQuery
        Task {
            defer { if request == newThreadRequest { preparingNewThread = false } }
            do {
                let page: Page<Project> = try await navigation.store.call(["op": "projects", "workspace": true, "limit": 2])
                guard request == newThreadRequest, scope == navigation.selectedProjectIDs, selection == navigation.selectedThreadID, query == navigation.searchQuery, !navigation.creatingThread, palette == nil else { return }
                if page.items.count == 1, !page.hasMore { newChat(page.items[0].id) }
                else { palette = .projects }
            } catch { if request == newThreadRequest { navigation.error = error.localizedDescription } }
        }
    }
    private func searchCommand(_ command: Selector) -> Bool {
        switch command {
        case #selector(NSResponder.moveDown(_:)), #selector(NSResponder.moveUp(_:)):
            guard navigation.searchResultsCurrent, !navigation.searchResults.isEmpty else { return false }
            moveSearchSelection(command == #selector(NSResponder.moveDown(_:)) ? 1 : -1); return true
        case #selector(NSResponder.insertNewline(_:)):
            activateSearchSelection(); return true
        case #selector(NSResponder.cancelOperation(_:)):
            guard !navigation.search.isEmpty else { return false }
            navigation.search = ""; return true
        default: return false
        }
    }
    private func moveSearchSelection(_ direction: Int) {
        guard navigation.searchResultsCurrent else { return }
        let count = navigation.searchResults.count + (navigation.hasMoreSearchResults ? 1 : 0)
        guard count > 0 else { return }
        let index: Int?
        switch searchSelection {
        case .thread(let id)?: index = navigation.searchResultIndices[id]
        case .more?: index = navigation.hasMoreSearchResults ? navigation.searchResults.count : nil
        case nil: index = nil
        }
        let next = ((index ?? (direction > 0 ? -1 : count)) + direction + count) % count
        searchSelection = next < navigation.searchResults.count ? .thread(navigation.searchResults[next].id) : .more
        searchScrollRequest += 1
    }
    private func activateSearchSelection() {
        guard navigation.searchResultsCurrent else { return }
        if searchSelection == .more, navigation.hasMoreSearchResults { Task { await navigation.searchThreads(append: true) } }
        else if case let .thread(id)? = searchSelection, navigation.searchResultIndices[id] != nil { navigation.search = ""; activate(id) }
    }

}

private struct SidebarHeaderButtonStyle: ButtonStyle {
    var focused = false
    var compact = false
    @State private var hovered = false
    @Environment(\.isEnabled) private var enabled
    func makeBody(configuration: Configuration) -> some View {
        let highlighted = enabled && (hovered || configuration.isPressed)
        let surface = compact ? CodeColor.sidebarControlHover : configuration.isPressed ? CodeColor.sidebarSelection : CodeColor.sidebarHover
        return configuration.label
            .foregroundStyle(Color(nsColor: highlighted ? CodeColor.sidebarText : compact ? CodeColor.mutedText : CodeColor.sidebarIcon))
            .background(highlighted ? Color(nsColor: surface) : .clear, in: RoundedRectangle(cornerRadius: compact ? 4 : 8))
            .overlay(RoundedRectangle(cornerRadius: compact ? 4 : 8).inset(by: compact ? 1 : 0).strokeBorder(enabled && focused ? Color(nsColor: CodeColor.pickerFocusRing) : .clear, lineWidth: 2))
            .opacity(enabled ? 1 : 0.64)
            .onHover { hovered = $0 }
    }
}

public struct ProjectSelector: View {
    private typealias Selection = ProjectPickerSelection
    let store: HistoryStore
    let selectedIDs: Set<String>
    let choose: (Project?, Bool) -> Void
    var dismiss: () -> Void = {}
    var maximumHeight: CGFloat = 368
    var catalogRevision: Int64 = 0
    @State private var query: NSString = ""
    @State private var searchFocused = true
    @State private var projects: [Project] = []
    @State private var projectIndices: [String: Int] = [:]
    @State private var projectsRevision = 0
    @State private var cursor: Project?
    @State private var selection: Selection?
    @State private var keyboardPointerPosition: NSPoint? = NSEvent.mouseLocation
    @State private var scrollRequest = 0
    @State private var loadedQuery: NSString?
    @State private var hasMore = false
    @State private var loading = false
    @State private var requestGeneration = 0
    @State private var loadedRevision: Int64?
    @State private var requestedRevision: Int64 = 0
    @State private var error: (message: String, append: Bool, refresh: Bool)?
    private var searchQuery: String { (query as String).trimmingCharacters(in: .whitespacesAndNewlines) }
    private var resultsCurrent: Bool { loadedQuery == (searchQuery as NSString) }
    private var initialSelection: Selection? {
        if !searchQuery.isEmpty { return projects.first.map { .project($0.id) } }
        if selectedIDs.isEmpty { return .all }
        if selectedIDs.count == 1, let id = selectedIDs.first, projectIndices[id] != nil { return .project(id) }
        return nil
    }
    private var listHeight: CGFloat { min(max(40, maximumHeight - 43), max(40, CGFloat(projects.count + (loadedQuery?.length == 0 ? 1 : 0) + (hasMore || error != nil ? 1 : 0)) * 32 + 8)) }
    public init(store: HistoryStore, selected: String?, choose: @escaping (Project?) -> Void) {
        self.init(store: store, selectedIDs: Set(selected.map { [$0] } ?? []), choose: { project, _ in choose(project) })
    }
    public init(store: HistoryStore, selectedIDs: Set<String>, choose: @escaping (Project?, Bool) -> Void) {
        self.store = store; self.selectedIDs = selectedIDs; self.choose = choose
    }
    public var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 4) { Image(nsImage: CodeIcon.search).resizable().frame(width: 16, height: 16).foregroundStyle(Color(nsColor: CodeColor.mutedText).opacity(0.55)).offset(y: 1)
                PickerSearchField(text: Binding(get: { query as String }, set: { query = $0 as NSString }), label: "Search projects", placeholder: "Search projects...", identifier: "project-selector-search", focused: $searchFocused, command: searchCommand).frame(maxWidth: .infinity)
            }
                .frame(height: 26).padding(.horizontal, 12).padding(.top, 10).padding(.bottom, 6).offset(y: -1)
            Rectangle().fill(Color(nsColor: searchFocused ? CodeColor.pickerFocusRing : CodeColor.pickerBorder))
                .frame(height: 1).padding(.horizontal, 12).offset(y: -1)
            ProjectSelectorRows(projects: projects, indices: projectIndices, revision: projectsRevision,
                selectedIDs: selectedIDs, selection: selection, showsAll: loadedQuery?.length == 0,
                hasMore: hasMore, error: error?.message, loading: loading, resultsCurrent: resultsCurrent,
                scrollRequest: scrollRequest, choose: { value, toggle in
                    if !toggle { selection = value }
                    chooseSelection(value, toggle: toggle)
                }, hover: hover)
                .overlay {
                    if error == nil && resultsCurrent && projects.isEmpty && !searchQuery.isEmpty {
                        Text("No matching projects.").font(.system(size: 14)).foregroundStyle(Color(nsColor: CodeColor.mutedText)).frame(maxWidth: .infinity, maxHeight: .infinity)
                    }
                }.frame(height: listHeight)
        }.frame(width: 288).foregroundStyle(Color(nsColor: CodeColor.text)).background(Color(nsColor: CodeColor.popover)).presentationBackground(Color(nsColor: CodeColor.popover))
            .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(Color(nsColor: CodeColor.text).opacity(0.1), lineWidth: 1))
            .onChange(of: query) { _, _ in
                keyboardPointerPosition = NSEvent.mouseLocation
                if searchQuery.isEmpty && resultsCurrent {
                    selection = initialSelection; scrollRequest += 1
                }
            }
            .task(id: searchQuery as NSString) {
                if !searchQuery.isEmpty { try? await Task.sleep(for: .milliseconds(100)) }
                guard !Task.isCancelled else { return }; await load()
            }
            .onChange(of: catalogRevision, initial: true) { _, revision in
                requestedRevision = revision
                Task { await refreshCatalog() }
            }
            .accessibilityIdentifier("project-selector")
    }
    private func searchCommand(_ command: Selector) -> Bool {
        keyboardPointerPosition = NSEvent.mouseLocation
        switch command {
        case #selector(NSResponder.moveDown(_:)): moveSelection(1)
        case #selector(NSResponder.moveUp(_:)): moveSelection(-1)
        case #selector(NSResponder.scrollToBeginningOfDocument(_:)), #selector(NSResponder.scrollToEndOfDocument(_:)):
            guard resultsCurrent || error != nil else { return true }
            selection = nil
            moveSelection(command == #selector(NSResponder.scrollToBeginningOfDocument(_:)) ? 1 : -1)
        case #selector(NSResponder.insertNewline(_:)), #selector(NSResponder.insertLineBreak(_:)), #selector(NSResponder.insertNewlineIgnoringFieldEditor(_:)):
            let modifiers = NSApp.currentEvent?.modifierFlags.intersection([.shift, .command, .control, .option]) ?? []
            guard modifiers.isEmpty || modifiers == .shift else { return false }
            if modifiers == .shift { guard case .project = selection else { return true } }
            if selection == nil, resultsCurrent { dismiss(); return true }
            chooseSelection(selection, toggle: modifiers == .shift)
        default: return false
        }
        return true
    }
    private func hover(_ value: Selection?, pointer: NSPoint) {
        guard resultsCurrent || value == .retry else { return }
        // Scrolling rows under a stationary pointer must not undo keyboard navigation.
        guard keyboardPointerPosition == nil || keyboardPointerPosition != pointer else { return }
        keyboardPointerPosition = nil
        if selection != value { selection = value }
    }
    private func chooseSelection(_ value: Selection?, toggle: Bool = false) {
        if value == .retry { retry(); return }
        guard resultsCurrent else { return }
        switch value {
        case .all: if searchQuery.isEmpty { choose(nil, false) }
        case .project(let id): if let index = projectIndices[id] { choose(projects[index], toggle) }
        case .more: Task { await load(append: true) }
        case .retry, nil: break
        }
    }
    private func retry() {
        guard let error, !loading else { return }
        Task {
            if error.refresh { await refreshCatalog() }
            else { await load(append: error.append) }
        }
    }
    private func moveSelection(_ direction: Int) {
        let retryCount = error == nil ? 0 : 1
        let allCount = resultsCurrent && searchQuery.isEmpty ? 1 : 0
        let projectCount = resultsCurrent ? projects.count : 0
        let moreCount = resultsCurrent && hasMore && error == nil ? 1 : 0
        let projectStart = retryCount + allCount, count = projectStart + projectCount + moreCount
        guard count > 0 else { return }
        let index: Int?
        switch selection {
        case .retry: index = retryCount == 1 ? 0 : nil
        case .all: index = allCount == 1 ? retryCount : nil
        case .project(let id): index = resultsCurrent ? projectIndices[id].map { projectStart + $0 } : nil
        case .more: index = moreCount == 1 ? count - 1 : nil
        case nil: index = nil
        }
        let next = ((index ?? (direction > 0 ? -1 : count)) + direction + count) % count
        if next < retryCount { selection = .retry }
        else if next < projectStart { selection = .all }
        else if next < projectStart + projectCount { selection = .project(projects[next - projectStart].id) }
        else { selection = .more }
        scrollRequest += 1
    }
    private func load(append: Bool = false) async {
        guard !append || (!loading && resultsCurrent) else { return }
        requestGeneration += 1; let generation = requestGeneration, current = searchQuery
        let appending = append && loadedQuery == (current as NSString)
        loading = true; error = nil
        defer { if generation == requestGeneration { loading = false } }
        do {
            var request: [String: Any] = ["op": "projects", "workspace": true, "query": current, "limit": 80]
            if appending, let last = cursor { request["afterTitle"] = last.title; request["afterId"] = last.id }
            let page: ProjectPage = try await store.call(request)
            guard generation == requestGeneration, (current as NSString).isEqual(to: searchQuery), !Task.isCancelled else { return }
            var firstAdded: String?
            if appending {
                var existing = projectIndices
                var merged = projects
                for project in page.items {
                    if let index = existing[project.id] { merged[index] = project }
                    else {
                        existing[project.id] = merged.count
                        merged.append(project)
                        if firstAdded == nil { firstAdded = project.id }
                    }
                }
                projects = merged; projectIndices = existing
            } else {
                projects = page.items
                projectIndices = Dictionary(uniqueKeysWithValues: projects.enumerated().map { ($0.element.id, $0.offset) })
            }
            projectsRevision += 1
            cursor = page.items.last ?? (appending ? cursor : nil)
            hasMore = page.hasMore; error = nil; loadedQuery = current as NSString
            if !appending {
                loadedRevision = page.revision
                selection = initialSelection
                scrollRequest += 1
            } else if selection == .more || selection == .retry {
                if let firstAdded { selection = .project(firstAdded) }
                else if hasMore { selection = .more }
                else { selection = projects.last.map { .project($0.id) } }
                scrollRequest += 1
            }
        } catch {
            if generation == requestGeneration, (current as NSString).isEqual(to: searchQuery), !Task.isCancelled {
                self.error = (error.localizedDescription, appending, false); selection = .retry; scrollRequest += 1
            }
        }
        if generation == requestGeneration {
            loading = false
            if error == nil { await refreshCatalog() }
        }
    }
    private func refreshCatalog() async {
        guard !loading, resultsCurrent, let baseline = loadedRevision,
              requestedRevision > baseline || error?.refresh == true else { return }
        requestGeneration += 1
        let generation = requestGeneration, current = searchQuery
        loading = true; error = nil
        defer { if generation == requestGeneration { loading = false } }
        do {
            var after = baseline, changes: [ProjectChange] = []
            while true {
                var request: [String: Any] = ["op": "projectChanges", "workspace": true, "afterRevision": after, "query": current]
                if let cursor { request["afterTitle"] = cursor.title; request["afterId"] = cursor.id }
                let page: ProjectChanges = try await store.call(request)
                guard generation == requestGeneration, (current as NSString).isEqual(to: searchQuery), !Task.isCancelled else { return }
                changes += page.items
                if !page.hasMore { after = page.revision; break }
                guard let last = page.items.last else { throw CodeError(message: "Project changes did not advance") }
                after = last.revision
            }
            var updated = projects, indices = projectIndices, removed: Set<String> = [], changed = false
            let previousIndex: Int?
            if case .project(let id) = selection { previousIndex = indices[id] } else { previousIndex = nil }
            for change in changes {
                let project = change.project
                if let index = indices[project.id] {
                    if change.matches {
                        removed.remove(project.id)
                        if updated[index] != project { updated[index] = project; changed = true }
                    } else { removed.insert(project.id); changed = true }
                } else if change.matches && (!hasMore || change.beforeCursor) {
                    indices[project.id] = updated.count; updated.append(project); changed = true
                }
            }
            if changed {
                if !removed.isEmpty { updated.removeAll { removed.contains($0.id) } }
                projects = updated
                projectIndices = Dictionary(uniqueKeysWithValues: updated.enumerated().map { ($0.element.id, $0.offset) })
                projectsRevision += 1
                if case .project(let id) = selection, projectIndices[id] == nil {
                    selection = updated.isEmpty ? (current.isEmpty ? .all : nil) : .project(updated[min(previousIndex ?? 0, updated.count - 1)].id)
                }
            }
            if selection == .retry {
                selection = initialSelection
            }
            loadedRevision = after
        } catch {
            if generation == requestGeneration, (current as NSString).isEqual(to: searchQuery), !Task.isCancelled {
                self.error = (error.localizedDescription, false, true)
            }
        }
        if generation == requestGeneration, error == nil, !Task.isCancelled {
            loading = false
            if let loadedRevision, requestedRevision > loadedRevision { await refreshCatalog() }
        }
    }
}

private struct SidebarOutline: NSViewRepresentable {
    let model: NavigationModel
    let open: (String) -> Void
    let activate: (String) -> Void
    let newChat: (String?) -> Void
    func makeCoordinator() -> Coordinator { Coordinator(self) }
    func makeNSView(context: Context) -> NSScrollView {
        // T3's sidebar hides scrollbars, keeping row width stable as the catalog grows.
        let scroll = NSScrollView(); scroll.drawsBackground = false
        let outline = Outline(); outline.headerView = nil
        outline.style = .plain; outline.backgroundColor = .clear; outline.rowHeight = 36; outline.usesAutomaticRowHeights = false; outline.intercellSpacing = NSSize(width: 0, height: 1)
        outline.indentationPerLevel = 0; outline.selectionHighlightStyle = .regular; outline.allowsEmptySelection = true; outline.focusRingType = .none
        outline.columnAutoresizingStyle = .lastColumnOnlyAutoresizingStyle
        let column = NSTableColumn(identifier: .init("conversation")); column.resizingMask = .autoresizingMask; outline.addTableColumn(column); outline.outlineTableColumn = column
        outline.delegate = context.coordinator; outline.dataSource = context.coordinator
        outline.setAccessibilityIdentifier("project-sidebar-tree"); scroll.documentView = outline; context.coordinator.outline = outline
        return scroll
    }
    func updateNSView(_ scroll: NSScrollView, context: Context) {
        let c = context.coordinator; c.owner = self
        guard let outline = c.outline else { return }
        let focusedAction = outline.window?.firstResponder as? ProjectNewThreadButton
        let focusedActionProject = focusedAction.flatMap { (outline.item(atRow: outline.row(for: $0)) as? ProjectGroup)?.project.id }
        let canCreate = !model.creatingThread && !model.isLoading
        let creationChanged = c.canCreate != canCreate
        if creationChanged {
            c.canCreate = canCreate
            if model.isLoading, let focusedActionProject { c.refreshActionFocus = focusedActionProject }
            // Disabling the focused control can rebuild AppKit's key loop. Let the hosting update finish first.
            DispatchQueue.main.async { [weak c] in
                guard let c else { return }
                c.outline?.enumerateAvailableRowViews { row, _ in
                    for case let cell as SidebarCell in row.subviews { cell.newThreadButton?.isEnabled = c.canCreate }
                }
            }
        }
        let changed = c.revision != model.revision, activeChanged = c.selectedID != model.selectedThreadID
        let reveal = c.revealRequest != model.revealRequest
        let focusedItem = outline.item(atRow: outline.selectedRow), focusedRow = outline.selectedRow
        let focusedProjectID = (focusedItem as? ThreadNode)?.thread.projectId ?? (focusedItem as? MoreNode)?.group?.project.id
        let sameContext = c.projectIDs == model.selectedProjectIDs
        if !sameContext { c.refreshActionFocus = nil }
        var navigationChanged = false
        var offset = scroll.contentView.bounds.origin
        c.applying = true; defer { c.applying = false }
        if c.revision != model.revision {
            if !sameContext { scroll.contentView.scroll(to: .zero) }
            let visible = outline.rows(in: scroll.contentView.bounds)
            let row = visible.location != NSNotFound && visible.length > 0 ? visible.location : -1
            let anchor = sameContext && offset.y > 0 && row >= 0 ? outline.item(atRow: row) : nil
            let inset = row >= 0 ? offset.y - outline.rect(ofRow: row).minY : 0
            let expanded = Set((c.roots + c.groups).filter { outline.isItemExpanded($0) }.map { $0.project.id })
            let regrouped = c.regroup()
            if !regrouped && c.groups.elementsEqual(model.groups, by: { $0 === $1 }) {
                for group in model.groups where c.groupRevisions[group.project.id] != group.revision {
                    navigationChanged = true
                    outline.reloadItem(group, reloadChildren: true)
                    if group.loaded && !c.collapsed.contains(group.project.id) { outline.expandItem(group) }
                }
            } else {
                navigationChanged = true
                outline.reloadData()
                // Restore expansion together; per-project layout creates transient offscreen rows.
                outline.beginUpdates()
                for group in c.roots + model.groups where expanded.contains(group.project.id) || (!c.collapsed.contains(group.project.id) && (group.loaded || c.repositoryChildren[group.project.id]?.contains(where: { expanded.contains($0.project.id) }) == true)) { outline.expandItem(group) }
                outline.endUpdates()
            }
            if !sameContext { offset.y = 0 }
            else if let anchor {
                let item: Any?
                if let thread = anchor as? ThreadNode {
                    item = model.groups.first { $0.project.id == thread.thread.projectId }?.thread(id: thread.thread.id)
                } else if let group = anchor as? ProjectGroup {
                    item = (c.roots + model.groups).first { $0.project.id == group.project.id }
                } else { item = nil }
                if let item {
                    let restored = outline.row(forItem: item)
                    if restored >= 0 { offset.y = outline.rect(ofRow: restored).minY + inset }
                }
            }
            c.groups = model.groups
            c.groupRevisions = Dictionary(uniqueKeysWithValues: model.groups.map { ($0.project.id, $0.revision) })
            c.projectIDs = model.selectedProjectIDs
            c.revision = model.revision
        }
        guard changed || activeChanged || reveal || creationChanged else { return }
        c.selectedID = model.selectedThreadID
        c.revealRequest = model.revealRequest
        var selectedRow = -1
        if reveal || (activeChanged && (outline.window?.firstResponder !== outline || focusedItem == nil)), let id = model.selectedThreadID {
            for group in model.groups {
                if let thread = group.thread(id: id) {
                    if reveal {
                        if let parent = c.repositoryParent[group.project.id] { c.collapsed.remove(parent.project.id); outline.expandItem(parent) }
                        if !outline.isItemExpanded(group) { navigationChanged = true }
                        c.collapsed.remove(group.project.id); outline.expandItem(group)
                    }
                    selectedRow = outline.row(forItem: thread); break
                }
            }
        }
        if selectedRow < 0, sameContext, let restored = c.restoredItem(focusedItem, projectID: focusedProjectID) { selectedRow = outline.row(forItem: restored) }
        if selectedRow < 0, sameContext {
            if let group = model.groups.first(where: { $0.project.id == focusedProjectID }) { selectedRow = outline.row(forItem: group) }
        }
        if selectedRow < 0, sameContext, focusedRow >= 0, outline.numberOfRows > 0 { selectedRow = min(focusedRow, outline.numberOfRows - 1) }
        if selectedRow >= 0 {
            if outline.selectedRow != selectedRow { outline.selectRowIndexes(IndexSet(integer: selectedRow), byExtendingSelection: false) }
        } else { outline.deselectAll(nil) }
        if changed {
            outline.layoutSubtreeIfNeeded()
            scroll.contentView.scroll(to: offset); scroll.reflectScrolledClipView(scroll.contentView)
        }
        if reveal, selectedRow >= 0 { outline.scrollRowToVisible(selectedRow) }
        outline.enumerateAvailableRowViews { row, index in
            (row as? SidebarRow)?.isCurrent = (outline.item(atRow: index) as? ThreadNode)?.thread.id == model.selectedThreadID && model.selectedThreadID != nil
        }
        (outline as? Outline)?.updateFocusAppearance()
        if navigationChanged { c.rebuildThreadNavigation() }
        let actionProject = focusedActionProject ?? c.refreshActionFocus
        if !model.isLoading { c.refreshActionFocus = nil }
        if canCreate, changed || creationChanged, sameContext, let id = actionProject,
           let window = outline.window,
           window.firstResponder === window || window.firstResponder === focusedAction {
            let responder = window.firstResponder, scope = c.projectIDs
            // Reloading a row removes its focused control. Restore after the hosting update,
            // only if no intervening interaction has moved focus or changed project scope.
            DispatchQueue.main.async { [weak window, weak outline, weak c] in
                guard let window, let outline, let c, window.firstResponder === responder,
                      c.canCreate, c.projectIDs == scope,
                      let group = (c.roots + c.groups).first(where: { $0.project.id == id }) else { return }
                let row = outline.row(forItem: group)
                guard row >= 0 else { return }
                outline.scrollRowToVisible(row)
                guard let button = (outline.view(atColumn: 0, row: row, makeIfNecessary: true) as? SidebarCell)?.newThreadButton,
                      button.window === window, button.isEnabled else { return }
                window.makeFirstResponder(button)
            }
        }
    }
    private final class Outline: NSOutlineView {
        var clicking = false, keyboardFocus = true
        override func performKeyEquivalent(with event: NSEvent) -> Bool {
            guard event.modifierFlags.intersection([.command, .shift, .option, .control]) == [.command, .shift],
                  !event.isARepeat, event.window == nil || event.window === window, window?.attachedSheet == nil,
                  (window?.firstResponder as? NSTextView)?.hasMarkedText() != true else { return super.performKeyEquivalent(with: event) }
            let direction: Int
            switch event.charactersIgnoringModifiers {
            case "[", "{": direction = -1
            case "]", "}": direction = 1
            default: return super.performKeyEquivalent(with: event)
            }
            return (delegate as? Coordinator)?.navigateThread(direction) ?? false
        }
        func updateFocusAppearance() {
            let visible = keyboardFocus && window?.firstResponder === self
            enumerateAvailableRowViews { row, _ in (row as? SidebarRow)?.showsKeyboardFocus = visible }
        }
        override func becomeFirstResponder() -> Bool {
            let result = super.becomeFirstResponder()
            if result { if !clicking { keyboardFocus = true }; updateFocusAppearance() }
            return result
        }
        override func resignFirstResponder() -> Bool {
            let result = super.resignFirstResponder()
            if result { enumerateAvailableRowViews { row, _ in (row as? SidebarRow)?.showsKeyboardFocus = false } }
            return result
        }
        private func contentRect(atRow row: Int) -> NSRect {
            var rect = rect(ofRow: row)
            rect.size.height -= intercellSpacing.height
            if let group = item(atRow: row) as? ProjectGroup, let c = delegate as? Coordinator {
                let inset = c.topInset(group); rect.origin.y += inset; rect.size.height -= inset
            }
            return rect
        }
        override func frameOfCell(atColumn column: Int, row: Int) -> NSRect {
            var rect = contentRect(atRow: row)
            if let group = item(atRow: row) as? ProjectGroup {
                rect.size.width -= 24
                if (delegate as? Coordinator)?.repositoryParent[group.project.id] != nil { rect.origin.x += 20; rect.size.width -= 20 }
            }
            else if item(atRow: row) is MoreNode { rect.origin.x += 36; rect.size.width -= 36 }
            return rect
        }
        override func frameOfOutlineCell(atRow row: Int) -> NSRect {
            guard item(atRow: row) is ProjectGroup else { return .zero }
            let rect = contentRect(atRow: row)
            return NSRect(x: rect.maxX - 22, y: rect.midY - 6, width: 12, height: 12)
        }
        override func mouseDown(with event: NSEvent) {
            clicking = true; keyboardFocus = false; updateFocusAppearance()
            defer { clicking = false }
            let point = convert(event.locationInWindow, from: nil)
            let clickedRow = row(at: point)
            if let group = item(atRow: clickedRow) as? ProjectGroup,
               contentRect(atRow: clickedRow).contains(point), !frameOfOutlineCell(atRow: clickedRow).contains(point) {
                window?.makeFirstResponder(self); selectRowIndexes(IndexSet(integer: clickedRow), byExtendingSelection: false)
                if isItemExpanded(group) { collapseItem(group) } else { expandItem(group) }
                return
            }
            super.mouseDown(with: event)
            let row = row(at: convert(event.locationInWindow, from: nil))
            if row == selectedRow, let node = item(atRow: row) as? ThreadNode {
                (delegate as? Coordinator)?.owner.activate(node.thread.id)
            }
        }
        override func keyDown(with event: NSEvent) {
            guard event.modifierFlags.intersection([.command, .control, .option, .shift]).isEmpty else { super.keyDown(with: event); return }
            keyboardFocus = true; updateFocusAppearance()
            let item = item(atRow: selectedRow)
            switch event.charactersIgnoringModifiers {
            case "\t":
                if let cell = view(atColumn: 0, row: selectedRow, makeIfNecessary: false) as? SidebarCell,
                   let button = cell.newThreadButton, button.isEnabled { window?.makeFirstResponder(button) }
                else { super.keyDown(with: event) }
            case "\r", "\u{3}", " ":
                if let group = item as? ProjectGroup {
                    if isItemExpanded(group) { collapseItem(group) } else { expandItem(group) }
                } else if let node = item as? ThreadNode { (delegate as? Coordinator)?.owner.activate(node.thread.id) }
                else if let more = item as? MoreNode { (delegate as? Coordinator)?.loadPage(more) }
            case "\u{f703}":
                if let group = item as? ProjectGroup {
                    if !isItemExpanded(group) { expandItem(group) }
                    else if numberOfChildren(ofItem: group) > 0 { focusRow(selectedRow + 1) }
                }
            case "\u{f702}":
                if let group = item as? ProjectGroup, isItemExpanded(group) { collapseItem(group) }
                else if let item, let parent = parent(forItem: item) { focusRow(row(forItem: parent)) }
            case "\u{f729}": focusRow(0)
            case "\u{f72b}": focusRow(numberOfRows - 1)
            default: super.keyDown(with: event)
            }
        }
        private func focusRow(_ row: Int) {
            guard row >= 0, row < numberOfRows else { return }
            selectRowIndexes(IndexSet(integer: row), byExtendingSelection: false); scrollRowToVisible(row)
        }
    }
    @MainActor final class Coordinator: NSObject, NSOutlineViewDataSource, NSOutlineViewDelegate {
        var owner: SidebarOutline
        weak var outline: NSOutlineView?
        var revision = -1, applying = false
        var canCreate = true
        var refreshActionFocus: String?
        var groups: [ProjectGroup] = []
        var roots: [ProjectGroup] = []
        var repositories: [String: ProjectGroup] = [:]
        var repositoryChildren: [String: [ProjectGroup]] = [:]
        var repositoryParent: [String: ProjectGroup] = [:]
        func regroup() -> Bool {
            let previous = roots.map(\.project.id), oldParents = repositoryParent.mapValues { $0.project.id }
            let byRepository = Dictionary(grouping: owner.model.groups.filter { $0.project.iconSource?.repository.isEmpty == false }, by: { $0.project.iconSource!.repository })
            repositoryChildren = [:]; repositoryParent = [:]; roots = []
            var added = Set<String>()
            for group in owner.model.groups {
                guard let repository = group.project.iconSource?.repository, let checkouts = byRepository[repository], checkouts.count > 1 else { roots.append(group); continue }
                let id = "repository:" + repository
                let root = repositories[id] ?? ProjectGroup(group.project)
                root.project = group.project; root.project.id = id; root.project.environment = ""; root.project.path = ""
                repositories[id] = root; repositoryChildren[id] = checkouts; repositoryParent[group.project.id] = root
                if added.insert(id).inserted { roots.append(root) }
            }
            repositories = repositories.filter { repositoryChildren[$0.key] != nil }
            return previous != roots.map(\.project.id) || oldParents != repositoryParent.mapValues { $0.project.id }
        }
        func topInset(_ group: ProjectGroup) -> CGFloat { group === roots.first || repositoryParent[group.project.id] != nil ? 0 : 8 }
        var groupRevisions: [String: Int] = [:]
        var selectedID: String?
        var revealRequest = 0
        var projectIDs: Set<String> = []
        var collapsed = Set<String>()
        private var threadOrder: [String] = []
        private var threadIndices: [String: Int] = [:]
        private var collapsedThreadOffsets: [String: Int] = [:]
        init(_ owner: SidebarOutline) { self.owner = owner }
        func rebuildThreadNavigation() {
            threadOrder.removeAll(keepingCapacity: true); threadIndices.removeAll(keepingCapacity: true); collapsedThreadOffsets.removeAll(keepingCapacity: true)
            for group in roots.flatMap({ repositoryChildren[$0.project.id] ?? [$0] }) {
                let expanded = outline?.isItemExpanded(group) == true && (outline?.row(forItem: group) ?? -1) >= 0, offset = threadOrder.count
                func include(_ node: ThreadNode) {
                    let id = node.thread.id
                    if expanded { threadIndices[id] = threadOrder.count; threadOrder.append(id) }
                    else { collapsedThreadOffsets[id] = offset }
                }
                for node in group.threads { include(node) }
                if let revealed = group.revealedThread { include(revealed) }
            }
        }
        func navigateThread(_ direction: Int) -> Bool {
            guard !owner.model.isLoading else { return false }
            let next: Int
            if let id = owner.model.selectedThreadID {
                if let index = threadIndices[id] { next = index + direction }
                // T3 keeps the current chat navigable inside an otherwise collapsed project.
                else if let offset = collapsedThreadOffsets[id] { next = offset - (direction < 0 ? 1 : 0) }
                else { return false }
            } else { next = direction > 0 ? 0 : threadOrder.count - 1 }
            guard threadOrder.indices.contains(next) else { return false }
            owner.open(threadOrder[next]); return true
        }
        func restoredItem(_ item: Any?, projectID: String?) -> Any? {
            if let group = item as? ProjectGroup { return (roots + owner.model.groups).first { $0.project.id == group.project.id } }
            if let node = item as? ThreadNode {
                return owner.model.groups.first { $0.project.id == node.thread.projectId }?.thread(id: node.thread.id)
            }
            if item is MoreNode, let group = owner.model.groups.first(where: { $0.project.id == projectID }), group.hasMore || !group.loaded { return group.more }
            return nil
        }
        func outlineView(_ outlineView: NSOutlineView, numberOfChildrenOfItem item: Any?) -> Int {
            guard let group = item as? ProjectGroup else { return roots.count }
            if let checkouts = repositoryChildren[group.project.id] { return checkouts.count }
            return group.threads.count + (group.revealedThread == nil ? 0 : 1) + (group.hasMore || !group.loaded ? 1 : 0)
        }
        func outlineView(_ outlineView: NSOutlineView, child index: Int, ofItem item: Any?) -> Any {
            guard let group = item as? ProjectGroup else { return roots[index] }
            if let checkouts = repositoryChildren[group.project.id] { return checkouts[index] }
            if index < group.threads.count { return group.threads[index] }
            if index == group.threads.count, let revealed = group.revealedThread { return revealed }
            return group.more
        }
        func outlineView(_ outlineView: NSOutlineView, isItemExpandable item: Any) -> Bool { item is ProjectGroup }
        func outlineView(_ outlineView: NSOutlineView, heightOfRowByItem item: Any) -> CGFloat {
            guard let group = item as? ProjectGroup else { return 36 }
            return 32 + topInset(group)
        }
        func outlineView(_ outlineView: NSOutlineView, rowViewForItem item: Any) -> NSTableRowView? {
            let row = SidebarRow(); row.selectionIsFocus = true
            row.isCurrent = (item as? ThreadNode)?.thread.id == owner.model.selectedThreadID && owner.model.selectedThreadID != nil
            row.showsKeyboardFocus = (outlineView as? Outline)?.keyboardFocus == true && outlineView.window?.firstResponder === outlineView
            if let group = item as? ProjectGroup { row.topInset = topInset(group); row.cornerRadius = 8 }
            return row
        }
        func outlineViewItemDidExpand(_ notification: Notification) {
            guard !applying, let group = notification.userInfo?["NSObject"] as? ProjectGroup else { return }
            collapsed.remove(group.project.id)
            rebuildThreadNavigation()
            if repositoryChildren[group.project.id] == nil && !group.loaded { Task { await owner.model.load(group) } }
        }
        func outlineViewItemDidCollapse(_ notification: Notification) {
            if !applying, let group = notification.userInfo?["NSObject"] as? ProjectGroup { collapsed.insert(group.project.id); rebuildThreadNavigation() }
        }
        func outlineView(_ outlineView: NSOutlineView, shouldSelectItem item: Any) -> Bool { true }
        func loadPage(_ more: MoreNode) {
            guard !applying, let group = more.group else { return }
            Task { await owner.model.load(group, append: group.loaded) }
        }
        @objc func loadPageFromButton(_ sender: NSButton) {
            guard let outline, let more = outline.item(atRow: outline.row(for: sender)) as? MoreNode else { return }
            loadPage(more)
        }
        @objc func newThread(_ sender: NSButton) {
            guard !owner.model.creatingThread, !owner.model.isLoading,
                  let outline, let group = outline.item(atRow: outline.row(for: sender)) as? ProjectGroup else { return }
            if let checkouts = repositoryChildren[group.project.id] {
                let menu = NSMenu()
                for checkout in checkouts {
                    let title = checkout.project.environment.isEmpty ? "This Mac" : checkout.project.environment
                    let item = NSMenuItem(title: title + " — " + checkout.project.path, action: #selector(newThreadInCheckout(_:)), keyEquivalent: "")
                    item.target = self; item.representedObject = checkout.project.id; menu.addItem(item)
                }
                menu.popUp(positioning: nil, at: NSPoint(x: 0, y: sender.bounds.maxY), in: sender)
                return
            }
            owner.newChat(group.project.id)
        }
        @objc func newThreadInCheckout(_ sender: NSMenuItem) {
            guard !owner.model.creatingThread, !owner.model.isLoading, let id = sender.representedObject as? String else { return }
            owner.newChat(id)
        }
        func outlineViewSelectionDidChange(_ notification: Notification) { (outline as? Outline)?.updateFocusAppearance() }
        func outlineView(_ outlineView: NSOutlineView, viewFor tableColumn: NSTableColumn?, item: Any) -> NSView? {
            if let more = item as? MoreNode {
                let identifier = NSUserInterfaceItemIdentifier("more-conversations")
                let button = (outlineView.makeView(withIdentifier: identifier, owner: self) as? NSButton) ?? NSButton(title: "", target: nil, action: nil)
                button.identifier = identifier; button.isBordered = false; button.alignment = .left
                button.font = .systemFont(ofSize: 12)
                button.title = more.group?.loaded == true ? "More conversations…" : "Load conversations…"
                button.setAccessibilityElement(true); button.setAccessibilityRole(.button); button.setAccessibilityLabel(button.title)
                button.image = CodeIcon.more; button.imagePosition = .imageLeft
                button.target = self; button.action = #selector(loadPageFromButton(_:))
                return button
            }
            let identifier = NSUserInterfaceItemIdentifier(item is ProjectGroup ? "project-row" : "row")
            let cell = (outlineView.makeView(withIdentifier: identifier, owner: self) as? SidebarCell) ?? SidebarCell()
            cell.identifier = identifier
            if let group = item as? ProjectGroup {
                var project = group.project
                if repositoryParent[project.id] != nil { project.title = project.environment.isEmpty ? "This Mac" : project.environment }
                cell.configure(project: project)
                cell.newThreadButton?.target = self; cell.newThreadButton?.action = #selector(newThread(_:))
                cell.newThreadButton?.isEnabled = canCreate
                cell.toolTip = [group.project.title, group.project.environment, group.project.path].joined(separator: "\n")
            } else if let node = item as? ThreadNode {
                cell.configure(thread: node.thread)
                cell.toolTip = "\(node.thread.title)\n\(node.thread.provider) · \(node.thread.status)"
            }
            return cell
        }
    }
}

final class SidebarRow: NSTableRowView {
    var topInset: CGFloat = 0
    var cornerRadius: CGFloat = 6
    var drawsSelectionBorder = true
    var selectionIsFocus = false
    var isCurrent = false { didSet { if oldValue != isCurrent { updateContentStyle(); needsDisplay = true } } }
    var showsKeyboardFocus = false { didSet { if oldValue != showsKeyboardFocus { updateContentStyle(); needsDisplay = true } } }
    private var hovered = false
    override var interiorBackgroundStyle: NSView.BackgroundStyle { isCurrent || hovered || (isSelected && (!selectionIsFocus || showsKeyboardFocus)) ? .emphasized : .normal }
    override var isSelected: Bool { didSet { updateContentStyle(); needsDisplay = true } }
    override func didAddSubview(_ subview: NSView) {
        super.didAddSubview(subview)
        (subview as? NSTableCellView)?.backgroundStyle = interiorBackgroundStyle
        (subview as? SidebarCell)?.newThreadButton?.rowHovered = hovered
    }
    private func updateContentStyle() {
        for case let cell as NSTableCellView in subviews {
            cell.backgroundStyle = interiorBackgroundStyle
            (cell as? SidebarCell)?.newThreadButton?.rowHovered = hovered
        }
    }
    private var surface: NSRect {
        var rect = NSRect(x: visibleRect.minX, y: bounds.minY, width: visibleRect.width, height: bounds.height - topInset)
        if isFlipped { rect.origin.y += topInset }
        return rect
    }
    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        for area in trackingAreas { removeTrackingArea(area) }
        addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect], owner: self))
    }
    override func mouseEntered(with event: NSEvent) { hovered = true; updateContentStyle(); needsDisplay = true }
    override func mouseExited(with event: NSEvent) { hovered = false; updateContentStyle(); needsDisplay = true }
    override func drawSelection(in dirtyRect: NSRect) {
        if selectionIsFocus {
            if showsKeyboardFocus {
                NSColor.keyboardFocusIndicatorColor.setStroke()
                let ring = NSBezierPath(roundedRect: surface.insetBy(dx: 1, dy: 1), xRadius: cornerRadius - 1, yRadius: cornerRadius - 1)
                ring.lineWidth = 2; ring.stroke()
            }
            return
        }
        drawActiveSurface()
    }
    private func drawActiveSurface() {
        CodeColor.sidebarSelection.setFill()
        NSBezierPath(roundedRect: surface, xRadius: cornerRadius, yRadius: cornerRadius).fill()
        guard drawsSelectionBorder else { return }
        CodeColor.sidebarSelectionBorder.setStroke()
        let border = NSBezierPath(roundedRect: surface.insetBy(dx: 0.5, dy: 0.5), xRadius: cornerRadius - 0.5, yRadius: cornerRadius - 0.5)
        border.lineWidth = 1; border.stroke()
    }
    override func drawBackground(in dirtyRect: NSRect) {
        if isCurrent { drawActiveSurface() }
        else if hovered && (selectionIsFocus || !isSelected) {
            CodeColor.sidebarHover.setFill()
            NSBezierPath(roundedRect: surface, xRadius: cornerRadius, yRadius: cornerRadius).fill()
        }
    }
}

final class SidebarLabel: NSTextField {
    override func draw(_ dirtyRect: NSRect) {
        guard let context = NSGraphicsContext.current?.cgContext else { super.draw(dirtyRect); return }
        context.saveGState()
        // Match T3's antialiased text without macOS's heavier font smoothing.
        context.setShouldSmoothFonts(false)
        super.draw(dirtyRect)
        context.restoreGState()
    }
}

private final class SidebarCell: NSTableCellView {
    let label = SidebarLabel(labelWithString: ""), glyph = ProjectIconView()
    let statusLabel = SidebarLabel(labelWithString: ""), statusIcon = NSImageView()
    var newThreadButton: ProjectNewThreadButton?
    var bold = false, attention = false
    private var working = false
    private var statusWidth: CGFloat = 0
    override var backgroundStyle: NSView.BackgroundStyle {
        didSet { updateTextColor(); statusIcon.cell?.backgroundStyle = .normal }
    }
    override init(frame: NSRect) {
        super.init(frame: frame); label.lineBreakMode = .byTruncatingTail; label.maximumNumberOfLines = 1
        statusLabel.font = .systemFont(ofSize: 12, weight: .medium)
        statusLabel.setAccessibilityIdentifier("sidebar-thread-status")
        statusIcon.setAccessibilityIdentifier("sidebar-thread-status-icon")
        statusLabel.setAccessibilityElement(false); statusIcon.setAccessibilityElement(false)
        statusIcon.imageScaling = .scaleProportionallyUpOrDown
        addSubview(glyph); addSubview(label); addSubview(statusLabel); addSubview(statusIcon); textField = label; imageView = glyph
    }
    convenience init() { self.init(frame: .zero) }
    required init?(coder: NSCoder) { fatalError() }
    override func viewWillMove(toSuperview newSuperview: NSView?) {
        if newSuperview == nil { newThreadButton?.resetHover() }
        super.viewWillMove(toSuperview: newSuperview)
    }
    func configure(project: Project? = nil, thread: ThreadSummary? = nil) {
        let title = project?.title ?? thread?.title ?? "", status = thread?.status
        bold = project != nil; attention = status == "failed"; label.stringValue = title
        working = ["running", "starting", "queued", "waiting"].contains(status ?? "")
        let waiting = status == "waiting"
        statusLabel.stringValue = waiting ? "Waiting" : working ? ((thread?.goal?.status ?? thread?.goalStatus) == "active" ? "Goal" : "Working") : attention ? "Failed" : ""
        statusLabel.textColor = waiting ? CodeColor.mutedText : attention ? CodeColor.failed : CodeColor.working
        statusIcon.image = waiting ? CodeIcon.waiting : working ? CodeIcon.working : attention ? CodeIcon.failed : nil
        statusIcon.contentTintColor = statusLabel.textColor
        statusLabel.isHidden = statusLabel.stringValue.isEmpty; statusIcon.isHidden = statusLabel.isHidden
        statusWidth = statusLabel.isHidden ? 0 : statusLabel.intrinsicContentSize.width + 16
        updateTextColor()
        glyph.isHidden = !bold
        if let project {
            glyph.configure(project)
            if newThreadButton == nil {
                let button = ProjectNewThreadButton(); addSubview(button); newThreadButton = button
            }
            newThreadButton?.setAccessibilityLabel("New thread in \(title)")
            newThreadButton?.setAccessibilityIdentifier("project-new-thread-\(project.id)")
            newThreadButton?.toolTip = "New thread in \(title)"
        }
        else { glyph.reset() }
        setAccessibilityLabel(status.map { "\(title), \($0)" } ?? title)
        needsLayout = true
    }
    private func updateTextColor() {
        alphaValue = working && backgroundStyle != .emphasized ? 0.7 : 1
        label.font = .systemFont(ofSize: 14, weight: bold || attention || (superview as? SidebarRow)?.isCurrent == true ? .medium : .regular)
        label.textColor = backgroundStyle == .emphasized || attention ? CodeColor.sidebarText : CodeColor.sidebarText.withAlphaComponent(bold ? 0.9 : 0.75)
    }
    override func layout() {
        super.layout(); glyph.frame = NSRect(x: 10, y: (bounds.height - 16) / 2, width: 16, height: 16)
        let trailing = min(bounds.maxX, visibleRect.maxX)
        let height = label.alignmentRect(forFrame: NSRect(origin: .zero, size: label.intrinsicContentSize)).height
        label.frame = label.frame(forAlignmentRect: NSRect(x: 36, y: (bounds.height - height) / 2, width: max(0, trailing - 36 - (bold ? 28 : statusWidth > 0 ? statusWidth + 18 : 10)), height: height))
        newThreadButton?.frame = NSRect(x: trailing - 24, y: (bounds.height - 24) / 2, width: 24, height: 24)
        guard statusWidth > 0 else { return }
        statusIcon.frame = NSRect(x: trailing - 10 - statusWidth, y: (bounds.height - 12) / 2, width: 12, height: 12)
        let statusHeight = statusLabel.alignmentRect(forFrame: NSRect(origin: .zero, size: statusLabel.intrinsicContentSize)).height
        statusLabel.frame = statusLabel.frame(forAlignmentRect: NSRect(x: statusIcon.frame.maxX + 4, y: (bounds.height - statusHeight) / 2, width: max(0, statusWidth - 16), height: statusHeight))
    }
}

private final class ProjectNewThreadButton: NSButton {
    var rowHovered = false { didSet { if oldValue != rowHovered { needsDisplay = true } } }
    private var hovered = false
    override var acceptsFirstResponder: Bool { isEnabled }
    override var canBecomeKeyView: Bool { isEnabled && !isHiddenOrHasHiddenAncestor }
    override init(frame: NSRect) {
        super.init(frame: frame)
        title = ""; isBordered = false; focusRingType = .none
        image = CodeIcon.newThread.copy() as? NSImage; image?.size = NSSize(width: 14, height: 14)
        imagePosition = .imageOnly; contentTintColor = CodeColor.mutedText
        setAccessibilityRole(.button)
    }
    convenience init() { self.init(frame: .zero) }
    required init?(coder: NSCoder) { fatalError() }
    override func becomeFirstResponder() -> Bool { let result = super.becomeFirstResponder(); needsDisplay = true; return result }
    override func resignFirstResponder() -> Bool { let result = super.resignFirstResponder(); needsDisplay = true; return result }
    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        for area in trackingAreas { removeTrackingArea(area) }
        addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect], owner: self))
    }
    override func mouseEntered(with event: NSEvent) { hovered = true; needsDisplay = true }
    override func mouseExited(with event: NSEvent) { hovered = false; needsDisplay = true }
    func resetHover() { hovered = false; rowHovered = false; needsDisplay = true }
    override func keyDown(with event: NSEvent) {
        if event.keyCode == 48, event.modifierFlags.intersection([.command, .control, .option, .shift]) == .shift {
            var ancestor = superview
            while let view = ancestor {
                if let outline = view as? NSOutlineView {
                    let row = outline.row(for: self)
                    if row >= 0 { outline.selectRowIndexes(IndexSet(integer: row), byExtendingSelection: false) }
                    window?.makeFirstResponder(outline); return
                }
                ancestor = view.superview
            }
        }
        if ["\r", " "].contains(event.charactersIgnoringModifiers ?? ""), event.modifierFlags.intersection([.command, .control, .option, .shift]).isEmpty {
            performClick(nil); return
        }
        super.keyDown(with: event)
    }
    override func draw(_ dirtyRect: NSRect) {
        let focused = window?.firstResponder === self
        guard rowHovered || hovered || focused else { return }
        if hovered || isHighlighted {
            CodeColor.sidebarHover.setFill()
            NSBezierPath(roundedRect: bounds, xRadius: 8, yRadius: 8).fill()
        }
        // The custom row surface never uses AppKit's emphasized selection fill.
        cell?.backgroundStyle = .normal
        super.draw(dirtyRect)
        if focused {
            NSColor.keyboardFocusIndicatorColor.setStroke()
            let ring = NSBezierPath(roundedRect: bounds.insetBy(dx: 1, dy: 1), xRadius: 7, yRadius: 7)
            ring.lineWidth = 2; ring.stroke()
        }
    }
}

private struct SidebarShortcuts: NSViewRepresentable {
    let open: () -> Void
    let newThread: () -> Void
    let newLocalThread: () -> Void
    func makeNSView(context: Context) -> KeyView { KeyView() }
    func updateNSView(_ view: KeyView, context: Context) { view.open = open; view.newThread = newThread; view.newLocalThread = newLocalThread }
    final class KeyView: NSView {
        var open: (() -> Void)?
        var newThread: (() -> Void)?
        var newLocalThread: (() -> Void)?
        override func hitTest(_ point: NSPoint) -> NSView? { nil }
        override func performKeyEquivalent(with event: NSEvent) -> Bool {
            let modifiers = event.modifierFlags.intersection([.command, .shift, .option, .control])
            let action: (() -> Void)?
            switch (event.charactersIgnoringModifiers?.lowercased(), modifiers) {
            case ("k", .command): action = open
            case ("n", .command), ("o", [.command, .shift]): action = newThread
            case ("n", [.command, .shift]): action = newLocalThread
            default: return false
            }
            guard let action else { return false }
            if !event.isARepeat { action() }
            return true
        }
    }
}
