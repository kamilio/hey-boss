import SwiftUI
import AppKit

public struct ProjectSidebar: View {
    private enum PaletteMode: String, Identifiable { case commands, projects; var id: String { rawValue } }
    @Bindable var navigation: NavigationModel
    let currentProjectID: String?
    let activate: (String) -> Void
    let newChat: (String?) -> Void
    @State private var searchSelection: String?
    @State private var searchScrollRequest = 0
    @State private var searchHovered = false
    @FocusState private var searchFocused: Bool
    @FocusState private var projectFocused: Bool
    @State private var projectKeyboardFocus = true
    @State private var projectHovered = false
    @State private var choosing = false
    @State private var palette: PaletteMode?
    @State private var preparingNewThread = false
    @State private var newThreadRequest = 0
    @State private var searchAction: (() -> Void)?
    public init(navigation: NavigationModel, currentProjectID: String? = nil, open: @escaping (String) -> Void, activate: ((String) -> Void)? = nil, newChat: @escaping (String?) -> Void) {
        self.currentProjectID = currentProjectID
        self.navigation = navigation; self.activate = activate ?? open; self.newChat = newChat
    }
    public var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text("hey-code").font(.system(size: 14, weight: .medium)).tracking(-0.35)
                Spacer()
            }.padding(.leading, 84).padding(.trailing, 18).frame(height: 52)
            HStack(spacing: 4) {
                HStack(spacing: 8) {
                    Image(nsImage: CodeIcon.search).resizable().frame(width: 16, height: 16).foregroundStyle(Color(nsColor: CodeColor.mutedText))
                    TextField("Search", text: $navigation.search, prompt: Text("Search").foregroundStyle(Color(nsColor: CodeColor.mutedText))).textFieldStyle(.plain)
                        .font(.system(size: 14, weight: .medium)).focused($searchFocused)
                        .accessibilityLabel("Search threads").accessibilityIdentifier("sidebar-search")
                        .onSubmit(activateSearchSelection)
                        .onKeyPress(.downArrow) { moveSearchSelection(1); return .handled }
                        .onKeyPress(.upArrow) { moveSearchSelection(-1); return .handled }
                        .onKeyPress(.escape) {
                            guard !navigation.search.isEmpty else { return .ignored }
                            navigation.search = ""; return .handled
                        }
                    if !navigation.search.isEmpty {
                        Button { navigation.search = ""; searchFocused = true } label: {
                            Image(systemName: "xmark").resizable().frame(width: 12, height: 12)
                        }.buttonStyle(.plain).foregroundStyle(Color(nsColor: CodeColor.mutedText)).accessibilityLabel("Clear thread search")
                    }
                }.padding(.horizontal, 8).frame(height: 32)
                    .background(Color.primary.opacity(searchFocused ? 0.045 : searchHovered ? 0.025 : 0), in: RoundedRectangle(cornerRadius: 6))
                    .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(searchFocused ? Color.accentColor.opacity(0.5) : .clear, lineWidth: 1))
                    .onHover { searchHovered = $0 }
                HStack(spacing: 0) {
                    Button { projectKeyboardFocus = NSApp.currentEvent?.type == .keyDown; choosing.toggle() } label: {
                        Group {
                            if let project = navigation.selectedProject { ProjectIcon(project: project).frame(width: 16, height: 16) }
                            else { Image(nsImage: CodeIcon.folder).resizable().frame(width: 16, height: 16) }
                        }.frame(width: 28, height: 28).contentShape(Rectangle())
                    }
                        .buttonStyle(.plain).foregroundStyle(Color(nsColor: projectHovered ? CodeColor.sidebarText : CodeColor.mutedText))
                        .background(projectHovered ? Color(nsColor: CodeColor.sidebarHover) : .clear, in: RoundedRectangle(cornerRadius: 8))
                        .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(projectFocused && projectKeyboardFocus && !choosing ? Color.accentColor : .clear, lineWidth: 2))
                        .onHover { projectHovered = $0 }
                        .focusable(interactions: .edit).focusEffectDisabled().focused($projectFocused)
                        .onChange(of: projectFocused) { _, focused in if !focused { projectKeyboardFocus = true } }
                        .onKeyPress(keys: [.space, .return, .upArrow, .downArrow]) { _ in projectKeyboardFocus = true; choosing = true; return .handled }
                        .accessibilityLabel("Projects").help(navigation.selectedProject?.title ?? "All projects")
                        .accessibilityIdentifier("project-selector-trigger")
                        .background(ProjectPopover(presented: $choosing, store: navigation.store, selected: navigation.selectedProject?.id, choose: { project in
                            Task { await navigation.refresh(project: project) }
                        }, restoreFocus: { projectKeyboardFocus = true; projectFocused = true }))
                    Button {
                        if NSApp.currentEvent?.modifierFlags.contains(.shift) == true { newChat(nil) }
                        else if let project = navigation.selectedProject { newChat(project.id) }
                        else { beginNewThread() }
                    } label: { Image(nsImage: CodeIcon.newThread).resizable().frame(width: 16, height: 16).frame(width: 28, height: 28).contentShape(Rectangle()) }
                        .buttonStyle(.plain).foregroundStyle(Color(nsColor: CodeColor.mutedText)).accessibilityLabel("New thread").help("New thread (⌘N)")
                        .accessibilityIdentifier("new-thread-trigger")
                        .disabled(preparingNewThread || navigation.creatingThread || navigation.isLoading || (navigation.groups.isEmpty && navigation.selectedProject == nil && navigation.selectedThreadID == nil))
                }
            }.padding(.horizontal, 8).padding(.bottom, 8)
            ZStack {
                VStack(spacing: 0) {
                    SidebarOutline(model: navigation, activate: activate, newChat: newChat).padding(.horizontal, 8)
                    if let error = navigation.error { Text(error).font(.caption).foregroundStyle(.red).padding(12) }
                    if navigation.hasMoreProjects { Button("More projects") { Task { await navigation.refresh(append: true) } }.buttonStyle(.plain).font(.caption).padding(8).disabled(navigation.isLoading) }
                }.opacity(navigation.search.isEmpty ? 1 : 0).allowsHitTesting(navigation.search.isEmpty).accessibilityHidden(!navigation.search.isEmpty)
                if !navigation.search.isEmpty {
                    VStack(spacing: 0) {
                        SidebarSearchResults(model: navigation, activate: activate, selection: $searchSelection, scrollRequest: searchScrollRequest)
                            .overlay(alignment: .top) {
                                if navigation.searchResults.isEmpty {
                                    Text(navigation.searchResultsCurrent ? "No matching threads" : "Searching…")
                                        .font(.system(size: 13)).foregroundStyle(Color(nsColor: CodeColor.mutedText)).padding(.top, 18)
                                }
                            }
                        if let error = navigation.searchError { Text(error).font(.caption).foregroundStyle(.red).padding(12) }
                    }.padding(.horizontal, 8)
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
                CommandPalette(store: navigation.store, currentProjectID: currentProjectID, startsWithProjects: mode == .projects, open: { id in searchAction = { activate(id) } }, chooseProject: { project in Task { await navigation.refresh(project: project) } }, newThread: { projectID in searchAction = { newChat(projectID) } })
            }
            .task(id: navigation.search) {
                if !navigation.search.isEmpty { try? await Task.sleep(for: .milliseconds(100)) }; guard !Task.isCancelled else { return }; await navigation.searchThreads()
            }
            .onDisappear { newThreadRequest += 1; preparingNewThread = false }
    }
    private func beginNewThread() {
        guard !navigation.creatingThread, !navigation.isLoading, !preparingNewThread, palette == nil else { return }
        preparingNewThread = true
        newThreadRequest += 1
        let request = newThreadRequest, scope = navigation.selectedProject?.id, selection = navigation.selectedThreadID, query = navigation.search
        Task {
            defer { if request == newThreadRequest { preparingNewThread = false } }
            do {
                let page: Page<Project> = try await navigation.store.call(["op": "projects", "limit": 2])
                guard request == newThreadRequest, scope == navigation.selectedProject?.id, selection == navigation.selectedThreadID, query == navigation.search, !navigation.creatingThread, palette == nil else { return }
                if page.items.count == 1, !page.hasMore { newChat(page.items[0].id) }
                else { palette = .projects }
            } catch { if request == newThreadRequest { navigation.error = error.localizedDescription } }
        }
    }
    private func moveSearchSelection(_ direction: Int) {
        guard navigation.searchResultsCurrent else { return }
        let choices = navigation.searchResults.map(\.id) + (navigation.hasMoreSearchResults ? [SidebarSearchResults.moreID] : [])
        guard !choices.isEmpty else { return }
        let index = searchSelection.flatMap { choices.firstIndex(of: $0) } ?? (direction > 0 ? -1 : choices.count)
        searchSelection = choices[min(max(0, index + direction), choices.count - 1)]
        searchScrollRequest += 1
    }
    private func activateSearchSelection() {
        guard navigation.searchResultsCurrent else { return }
        if searchSelection == SidebarSearchResults.moreID { Task { await navigation.searchThreads(append: true) } }
        else if let id = searchSelection, navigation.searchResults.contains(where: { $0.id == id }) { activate(id) }
    }

}

public struct ProjectSelector: View {
    private enum Selection: Hashable { case all, project(String), more, retry }
    let store: HistoryStore
    let selected: String?
    let choose: (Project?) -> Void
    var maximumHeight: CGFloat = 368
    @State private var query = ""
    @State private var projects: [Project] = []
    @State private var currentProject: Project?
    @State private var cursor: Project?
    @State private var selection: Selection?
    @State private var scrollRequest = 0
    @State private var loadedQuery: String?
    @State private var hasMore = false
    @State private var loading = false
    @State private var requestGeneration = 0
    @State private var error: (message: String, append: Bool)?
    private var searchQuery: String { query.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var resultsCurrent: Bool { loadedQuery == searchQuery }
    private var visibleProjects: [Project] {
        guard loadedQuery?.isEmpty == true, let currentProject else { return projects }
        return [currentProject] + projects.filter { $0.id != currentProject.id }
    }
    private var listHeight: CGFloat { min(max(40, maximumHeight - 43), max(40, CGFloat(visibleProjects.count + (loadedQuery?.isEmpty == true ? 1 : 0) + (hasMore || error != nil ? 1 : 0)) * 32 + 8)) }
    private var selectedBadge: some View {
        Image(nsImage: CodeIcon.check).resizable().frame(width: 8, height: 8).foregroundStyle(.white)
            .frame(width: 12, height: 12).background(Color.blue, in: Circle())
            .background(Circle().fill(Color(nsColor: CodeColor.popover)).padding(-2))
            .offset(x: 4, y: 4).accessibilityHidden(true)
    }
    public init(store: HistoryStore, selected: String?, choose: @escaping (Project?) -> Void) { self.store = store; self.selected = selected; self.choose = choose }
    public var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) { Image(nsImage: CodeIcon.search).resizable().frame(width: 16, height: 16).foregroundStyle(Color(nsColor: CodeColor.mutedText))
                ProjectSearchField(text: $query, move: moveSelection, submit: chooseSelection).frame(maxWidth: .infinity)
            }
                .frame(height: 26).padding(.horizontal, 12).padding(.top, 10).padding(.bottom, 6)
            Divider().opacity(0.5).frame(height: 1).padding(.horizontal, 12)
            ScrollViewReader { scroll in
                List {
                    if let error {
                        Button(action: retry) {
                            HStack(spacing: 8) {
                                Image(nsImage: CodeIcon.refresh).resizable().frame(width: 16, height: 16)
                                Text("Couldn’t load projects").font(.system(size: 14)).lineLimit(1)
                                Spacer(minLength: 0)
                                Text("Retry").font(.system(size: 12))
                            }.foregroundStyle(Color(nsColor: CodeColor.destructive))
                                .frame(maxWidth: .infinity, alignment: .leading).frame(height: 32).contentShape(Rectangle())
                        }.buttonStyle(.plain).disabled(loading).id(Selection.retry).help(error.message)
                            .accessibilityLabel("Couldn’t load projects. Retry").accessibilityIdentifier("project-selector-retry")
                            .listRowInsets(EdgeInsets(top: 0, leading: 0, bottom: 0, trailing: 0)).listRowSeparator(.hidden)
                            .listRowBackground(RoundedRectangle(cornerRadius: 4).fill(Color.primary.opacity(selection == .retry ? 0.09 : 0)))
                            .onHover { inside in if inside { selection = .retry } }
                    }
                    if loadedQuery?.isEmpty == true {
                        Button { if resultsCurrent { choose(nil) } } label: {
                            HStack(spacing: 8) {
                                Image(nsImage: CodeIcon.folder).resizable().frame(width: 16, height: 16).foregroundStyle(Color(nsColor: CodeColor.mutedText))
                                    .overlay(alignment: .bottomTrailing) { if selected == nil { selectedBadge } }
                                Text("All projects").font(.system(size: 14)).lineLimit(1); Spacer()
                            }
                                .frame(maxWidth: .infinity, alignment: .leading).frame(height: 32).contentShape(Rectangle())
                        }.buttonStyle(.plain).id(Selection.all)
                            .accessibilityAddTraits(selected == nil ? .isSelected : [])
                            .listRowInsets(EdgeInsets(top: 0, leading: 0, bottom: 0, trailing: 0)).listRowSeparator(.hidden)
                            .listRowBackground(RoundedRectangle(cornerRadius: 4).fill(Color.primary.opacity(selection == .all ? 0.09 : 0)))
                            .onHover { inside in if inside && resultsCurrent { selection = .all } }
                    }
                    ForEach(visibleProjects) { project in
                        Button { if resultsCurrent { choose(project) } } label: {
                            HStack(spacing: 8) {
                                ProjectIcon(project: project).frame(width: 16, height: 16)
                                    .overlay(alignment: .bottomTrailing) { if project.id == selected { selectedBadge } }
                                Text(project.title).font(.system(size: 14)).lineLimit(1)
                                Spacer(minLength: 0)
                            }.frame(maxWidth: .infinity, alignment: .leading).frame(height: 32).contentShape(Rectangle())
                        }.buttonStyle(.plain).id(Selection.project(project.id))
                            .help(([project.title, project.environment, project.path].filter { !$0.isEmpty }).joined(separator: " · "))
                            .accessibilityHint(([project.environment, project.path].filter { !$0.isEmpty }).joined(separator: " · "))
                            .accessibilityAddTraits(project.id == selected ? .isSelected : [])
                            .listRowInsets(EdgeInsets(top: 0, leading: 0, bottom: 0, trailing: 0)).listRowSeparator(.hidden)
                            .listRowBackground(RoundedRectangle(cornerRadius: 4).fill(Color.primary.opacity(selection == .project(project.id) ? 0.09 : 0)))
                            .onHover { inside in if inside && resultsCurrent { selection = .project(project.id) } }
                    }
                    if hasMore && error == nil {
                        Button { Task { await load(append: true) } } label: {
                            HStack(spacing: 8) { Image(nsImage: CodeIcon.more).resizable().frame(width: 16, height: 16).foregroundStyle(Color(nsColor: CodeColor.mutedText)); Text("More projects").font(.system(size: 14)); Spacer() }
                                .frame(maxWidth: .infinity, alignment: .leading).frame(height: 32).contentShape(Rectangle())
                        }.buttonStyle(.plain).disabled(loading || !resultsCurrent).id(Selection.more)
                            .accessibilityAddTraits(selection == .more ? .isSelected : [])
                            .listRowInsets(EdgeInsets(top: 0, leading: 0, bottom: 0, trailing: 0)).listRowSeparator(.hidden)
                            .listRowBackground(RoundedRectangle(cornerRadius: 4).fill(Color.primary.opacity(selection == .more ? 0.09 : 0)))
                            .onHover { inside in if inside && resultsCurrent { selection = .more } }
                    }
                }.id(loadedQuery).listStyle(.plain).scrollContentBackground(.hidden).environment(\.defaultMinListRowHeight, 32)
                .padding(4)
                .overlay(alignment: .top) {
                    if error == nil && resultsCurrent && projects.isEmpty && !searchQuery.isEmpty { Text("No matching projects.").font(.system(size: 14)).foregroundStyle(Color(nsColor: CodeColor.mutedText)).frame(maxWidth: .infinity, maxHeight: .infinity) }
                }
                .onChange(of: scrollRequest) { _, _ in if let selection { scroll.scrollTo(selection) } }
            }.frame(height: listHeight)
        }.frame(width: 288).foregroundStyle(Color(nsColor: CodeColor.text)).background(Color(nsColor: CodeColor.popover)).presentationBackground(Color(nsColor: CodeColor.popover))
            .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(Color(nsColor: CodeColor.text).opacity(0.1), lineWidth: 1))
            .onChange(of: query) { _, _ in
                if searchQuery.isEmpty && resultsCurrent {
                    selection = currentProject.map { .project($0.id) } ?? .all; scrollRequest += 1
                }
            }
            .task(id: searchQuery) {
                if !searchQuery.isEmpty { try? await Task.sleep(for: .milliseconds(100)) }
                guard !Task.isCancelled else { return }; await load()
            }.accessibilityIdentifier("project-selector")
    }
    private func chooseSelection() {
        if selection == .retry { retry(); return }
        guard resultsCurrent else { return }
        switch selection {
        case .all: if searchQuery.isEmpty { choose(nil) }
        case .project(let id): if let project = visibleProjects.first(where: { $0.id == id }) { choose(project) }
        case .more: Task { await load(append: true) }
        case .retry, nil: break
        }
    }
    private func retry() {
        guard let error, !loading else { return }
        Task { await load(append: error.append) }
    }
    private func moveSelection(_ direction: Int) {
        let choices: [Selection] = (error == nil ? [] : [.retry]) + (resultsCurrent ? (searchQuery.isEmpty ? [.all] : []) + visibleProjects.map { .project($0.id) } + (hasMore && error == nil ? [.more] : []) : [])
        guard !choices.isEmpty else { return }
        let index = selection.flatMap { choices.firstIndex(of: $0) } ?? (direction > 0 ? -1 : choices.count)
        selection = choices[(index + direction + choices.count) % choices.count]
        scrollRequest += 1
    }
    private func load(append: Bool = false) async {
        guard !append || (!loading && resultsCurrent) else { return }
        requestGeneration += 1; let generation = requestGeneration, current = searchQuery
        let appending = append && loadedQuery == current
        loading = true; error = nil
        defer { if generation == requestGeneration { loading = false } }
        do {
            var request: [String: Any] = ["op": "projects", "query": current, "limit": 80]
            if appending, let last = cursor { request["afterTitle"] = last.title; request["afterId"] = last.id }
            let page: Page<Project> = try await store.call(request)
            guard generation == requestGeneration, current == searchQuery, !Task.isCancelled else { return }
            var picked = currentProject
            if appending, let updated = page.items.first(where: { $0.id == currentProject?.id }) { picked = updated }
            if !appending {
                picked = nil
                if current.isEmpty, let selected {
                    picked = page.items.first { $0.id == selected }
                    if picked == nil {
                        struct Lookup: Decodable { let project: Project? }
                        let lookup: Lookup = try await store.call(["op": "project", "id": selected])
                        picked = lookup.project
                    }
                }
            }
            guard generation == requestGeneration, current == searchQuery, !Task.isCancelled else { return }
            currentProject = picked
            var firstAdded: String?
            if appending {
                let existing = Dictionary(uniqueKeysWithValues: projects.enumerated().map { ($0.element.id, $0.offset) })
                var merged = projects
                for project in page.items {
                    if let index = existing[project.id] { merged[index] = project }
                    else {
                        merged.append(project)
                        if firstAdded == nil, project.id != picked?.id { firstAdded = project.id }
                    }
                }
                projects = merged
            } else { projects = page.items }
            cursor = page.items.last ?? (appending ? cursor : nil)
            hasMore = page.hasMore; error = nil; loadedQuery = current
            if !appending {
                if current.isEmpty { selection = currentProject.map { .project($0.id) } ?? .all }
                else { selection = projects.first.map { .project($0.id) } }
                scrollRequest += 1
            } else if selection == .more || selection == .retry {
                if let firstAdded { selection = .project(firstAdded) }
                else if hasMore { selection = .more }
                else { selection = visibleProjects.last.map { .project($0.id) } }
                scrollRequest += 1
            }
        } catch {
            if generation == requestGeneration, current == searchQuery, !Task.isCancelled {
                self.error = (error.localizedDescription, appending); selection = .retry; scrollRequest += 1
            }
        }
    }
}

private struct ProjectSearchField: NSViewRepresentable {
    @Binding var text: String
    let move: (Int) -> Void
    let submit: () -> Void
    func makeCoordinator() -> Coordinator { Coordinator(self) }
    func makeNSView(context: Context) -> Field {
        let field = Field()
        field.isBordered = false; field.isBezeled = false; field.drawsBackground = false; field.focusRingType = .none
        field.font = .systemFont(ofSize: 14); field.textColor = CodeColor.text
        field.placeholderAttributedString = NSAttributedString(string: "Search projects…", attributes: [.font: NSFont.systemFont(ofSize: 14), .foregroundColor: CodeColor.mutedText])
        field.usesSingleLineMode = true; field.lineBreakMode = .byClipping
        field.delegate = context.coordinator; field.setAccessibilityLabel("Search projects"); field.setAccessibilityIdentifier("project-selector-search")
        return field
    }
    func updateNSView(_ field: Field, context: Context) {
        context.coordinator.owner = self
        if field.stringValue != text { field.stringValue = text }
    }
    final class Field: NSTextField {
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            guard let window else { return }
            DispatchQueue.main.async { [weak self, weak window] in
                guard let self, let window, self.window === window else { return }
                window.makeFirstResponder(self)
            }
        }
    }
    final class Coordinator: NSObject, NSTextFieldDelegate {
        var owner: ProjectSearchField
        init(_ owner: ProjectSearchField) { self.owner = owner }
        func controlTextDidChange(_ notification: Notification) {
            if let field = notification.object as? NSTextField { owner.text = field.stringValue }
        }
        func control(_ control: NSControl, textView: NSTextView, doCommandBy command: Selector) -> Bool {
            guard !textView.hasMarkedText() else { return false }
            switch command {
            case #selector(NSResponder.moveDown(_:)): owner.move(1)
            case #selector(NSResponder.moveUp(_:)): owner.move(-1)
            case #selector(NSResponder.insertNewline(_:)): owner.submit()
            default: return false
            }
            return true
        }
    }
}

private struct SidebarOutline: NSViewRepresentable {
    let model: NavigationModel
    let activate: (String) -> Void
    let newChat: (String?) -> Void
    func makeCoordinator() -> Coordinator { Coordinator(self) }
    func makeNSView(context: Context) -> NSScrollView {
        let scroll = NSScrollView(); scroll.drawsBackground = false; scroll.hasVerticalScroller = true; scroll.autohidesScrollers = true; scroll.scrollerStyle = .overlay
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
        let canCreate = !model.creatingThread && !model.isLoading
        if c.canCreate != canCreate {
            c.canCreate = canCreate
            // Disabling the focused control can rebuild AppKit's key loop. Let the hosting update finish first.
            DispatchQueue.main.async { [weak c] in
                guard let c else { return }
                c.outline?.enumerateAvailableRowViews { row, _ in
                    for case let cell as SidebarCell in row.subviews { cell.newThreadButton?.isEnabled = c.canCreate }
                }
            }
        }
        let changed = c.revision != model.revision, activeChanged = c.selectedID != model.selectedThreadID
        let focusedItem = outline.item(atRow: outline.selectedRow), focusedRow = outline.selectedRow
        let focusedProjectID = (focusedItem as? ThreadNode)?.thread.projectId ?? (focusedItem as? MoreNode)?.group?.project.id
        let sameContext = c.projectID == model.selectedProject?.id
        var offset = scroll.contentView.bounds.origin
        c.applying = true; defer { c.applying = false }
        if c.revision != model.revision {
            if !sameContext { scroll.contentView.scroll(to: .zero) }
            let visible = outline.rows(in: scroll.contentView.bounds)
            let row = visible.location != NSNotFound && visible.length > 0 ? visible.location : -1
            let anchor = sameContext && offset.y > 0 && row >= 0 ? outline.item(atRow: row) : nil
            let inset = row >= 0 ? offset.y - outline.rect(ofRow: row).minY : 0
            if c.groups.elementsEqual(model.groups, by: { $0 === $1 }) {
                for group in model.groups where c.groupRevisions[group.project.id] != group.revision {
                    outline.reloadItem(group, reloadChildren: true)
                    if group.loaded && !c.collapsed.contains(group.project.id) { outline.expandItem(group) }
                }
            } else {
                let expanded = Set(model.groups.filter { outline.isItemExpanded($0) }.map { $0.project.id })
                outline.reloadData()
                for group in model.groups where expanded.contains(group.project.id) || (group.loaded && !c.collapsed.contains(group.project.id)) { outline.expandItem(group) }
            }
            if !sameContext { offset.y = 0 }
            else if let anchor {
                let item: Any?
                if let thread = anchor as? ThreadNode {
                    item = model.groups.first { $0.project.id == thread.thread.projectId }?.threads.first { $0.thread.id == thread.thread.id }
                } else if let group = anchor as? ProjectGroup {
                    item = model.groups.first { $0.project.id == group.project.id }
                } else { item = nil }
                if let item {
                    let restored = outline.row(forItem: item)
                    if restored >= 0 { offset.y = outline.rect(ofRow: restored).minY + inset }
                }
            }
            c.groups = model.groups
            c.groupRevisions = Dictionary(uniqueKeysWithValues: model.groups.map { ($0.project.id, $0.revision) })
            c.projectID = model.selectedProject?.id
            c.revision = model.revision
        }
        guard changed || activeChanged else { return }
        c.selectedID = model.selectedThreadID
        var selectedRow = -1
        if activeChanged, outline.window?.firstResponder !== outline || focusedItem == nil, let id = model.selectedThreadID {
            for group in model.groups {
                if let thread = group.threads.first(where: { $0.thread.id == id }) { selectedRow = outline.row(forItem: thread); break }
            }
        }
        if selectedRow < 0, sameContext, let restored = c.restoredItem(focusedItem, projectID: focusedProjectID) { selectedRow = outline.row(forItem: restored) }
        if selectedRow < 0, sameContext {
            if let group = model.groups.first(where: { $0.project.id == focusedProjectID }) { selectedRow = outline.row(forItem: group) }
        }
        if selectedRow < 0, outline.numberOfRows > 0 { selectedRow = sameContext ? min(max(0, focusedRow), outline.numberOfRows - 1) : 0 }
        if selectedRow >= 0 {
            if outline.selectedRow != selectedRow { outline.selectRowIndexes(IndexSet(integer: selectedRow), byExtendingSelection: false) }
        } else { outline.deselectAll(nil) }
        if changed {
            outline.layoutSubtreeIfNeeded()
            scroll.contentView.scroll(to: offset); scroll.reflectScrolledClipView(scroll.contentView)
        }
        outline.enumerateAvailableRowViews { row, index in
            (row as? SidebarRow)?.isCurrent = (outline.item(atRow: index) as? ThreadNode)?.thread.id == model.selectedThreadID && model.selectedThreadID != nil
        }
        (outline as? Outline)?.updateFocusAppearance()
    }
    private final class Outline: NSOutlineView {
        var clicking = false, keyboardFocus = true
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
            if row > 0, item(atRow: row) is ProjectGroup { rect.origin.y += 8; rect.size.height -= 8 }
            return rect
        }
        override func frameOfCell(atColumn column: Int, row: Int) -> NSRect {
            var rect = contentRect(atRow: row)
            if item(atRow: row) is ProjectGroup { rect.size.width -= 24 }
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
        var groups: [ProjectGroup] = []
        var groupRevisions: [String: Int] = [:]
        var selectedID: String?
        var projectID: String?
        var collapsed = Set<String>()
        init(_ owner: SidebarOutline) { self.owner = owner }
        func restoredItem(_ item: Any?, projectID: String?) -> Any? {
            if let group = item as? ProjectGroup { return owner.model.groups.first { $0.project.id == group.project.id } }
            if let node = item as? ThreadNode {
                return owner.model.groups.first { $0.project.id == node.thread.projectId }?.threads.first { $0.thread.id == node.thread.id }
            }
            if item is MoreNode, let group = owner.model.groups.first(where: { $0.project.id == projectID }), group.hasMore || !group.loaded { return group.more }
            return nil
        }
        func outlineView(_ outlineView: NSOutlineView, numberOfChildrenOfItem item: Any?) -> Int {
            guard let group = item as? ProjectGroup else { return owner.model.groups.count }
            return group.threads.count + (group.hasMore || !group.loaded ? 1 : 0)
        }
        func outlineView(_ outlineView: NSOutlineView, child index: Int, ofItem item: Any?) -> Any {
            guard let group = item as? ProjectGroup else { return owner.model.groups[index] }
            return index < group.threads.count ? group.threads[index] : group.more
        }
        func outlineView(_ outlineView: NSOutlineView, isItemExpandable item: Any) -> Bool { item is ProjectGroup }
        func outlineView(_ outlineView: NSOutlineView, heightOfRowByItem item: Any) -> CGFloat {
            guard let group = item as? ProjectGroup else { return 36 }
            return group === owner.model.groups.first ? 32 : 40
        }
        func outlineView(_ outlineView: NSOutlineView, rowViewForItem item: Any) -> NSTableRowView? {
            let row = SidebarRow(); row.selectionIsFocus = true
            row.isCurrent = (item as? ThreadNode)?.thread.id == owner.model.selectedThreadID && owner.model.selectedThreadID != nil
            row.showsKeyboardFocus = (outlineView as? Outline)?.keyboardFocus == true && outlineView.window?.firstResponder === outlineView
            if let group = item as? ProjectGroup { row.topInset = group === owner.model.groups.first ? 0 : 8; row.cornerRadius = 8 }
            return row
        }
        func outlineViewItemDidExpand(_ notification: Notification) {
            guard !applying, let group = notification.userInfo?["NSObject"] as? ProjectGroup else { return }
            collapsed.remove(group.project.id)
            if !group.loaded { Task { await owner.model.load(group) } }
        }
        func outlineViewItemDidCollapse(_ notification: Notification) {
            if !applying, let group = notification.userInfo?["NSObject"] as? ProjectGroup { collapsed.insert(group.project.id) }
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
            owner.newChat(group.project.id)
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
                cell.configure(title: group.project.title, status: nil, project: group.project)
                cell.newThreadButton?.target = self; cell.newThreadButton?.action = #selector(newThread(_:))
                cell.newThreadButton?.isEnabled = canCreate
                cell.toolTip = [group.project.title, group.project.environment, group.project.path].joined(separator: "\n")
            } else if let node = item as? ThreadNode {
                cell.configure(title: node.thread.title, status: node.thread.status)
                cell.toolTip = "\(node.thread.title)\n\(node.thread.provider) · \(node.thread.status)"
            }
            return cell
        }
    }
}

final class SidebarRow: NSTableRowView {
    var topInset: CGFloat = 0
    var cornerRadius: CGFloat = 6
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

private final class SidebarCell: NSTableCellView {
    let label = NSTextField(labelWithString: ""), glyph = ProjectIconView(), dot = NSView()
    var newThreadButton: ProjectNewThreadButton?
    var bold = false, active = false, attention = false
    override var backgroundStyle: NSView.BackgroundStyle {
        didSet { updateTextColor() }
    }
    override init(frame: NSRect) {
        super.init(frame: frame); label.lineBreakMode = .byTruncatingTail; label.maximumNumberOfLines = 1
        dot.wantsLayer = true; dot.layer?.cornerRadius = 2.5
        addSubview(glyph); addSubview(label); addSubview(dot); textField = label; imageView = glyph
    }
    convenience init() { self.init(frame: .zero) }
    required init?(coder: NSCoder) { fatalError() }
    override func viewWillMove(toSuperview newSuperview: NSView?) {
        if newSuperview == nil { newThreadButton?.resetHover() }
        super.viewWillMove(toSuperview: newSuperview)
    }
    func configure(title: String, status: String?, project: Project? = nil) {
        bold = project != nil; active = ["running", "starting", "queued", "waiting", "failed"].contains(status ?? "")
        attention = ["waiting", "failed"].contains(status ?? ""); label.stringValue = title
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
        dot.isHidden = !active
        dot.layer?.backgroundColor = (status == "waiting" ? NSColor.systemOrange : status == "failed" ? .systemRed : .systemGreen).cgColor
        setAccessibilityLabel(status.map { "\(title), \($0)" } ?? title)
    }
    private func updateTextColor() {
        label.font = .systemFont(ofSize: 14, weight: bold || attention || (superview as? SidebarRow)?.isCurrent == true ? .medium : .regular)
        label.textColor = backgroundStyle == .emphasized || attention ? CodeColor.sidebarText : CodeColor.sidebarText.withAlphaComponent(bold ? 0.9 : 0.75)
    }
    override func layout() {
        super.layout(); glyph.frame = NSRect(x: 10, y: (bounds.height - 16) / 2, width: 16, height: 16)
        let trailing = min(bounds.maxX, visibleRect.maxX)
        label.frame = NSRect(x: 36, y: (bounds.height - 20) / 2, width: max(0, trailing - 36 - (bold ? 28 : active ? 24 : 10)), height: 20)
        newThreadButton?.frame = NSRect(x: trailing - 24, y: (bounds.height - 24) / 2, width: 24, height: 24)
        dot.frame = NSRect(x: trailing - 15, y: (bounds.height - 5) / 2, width: 5, height: 5)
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
            NSBezierPath(roundedRect: bounds, xRadius: 4, yRadius: 4).fill()
        }
        super.draw(dirtyRect)
        if focused {
            NSColor.keyboardFocusIndicatorColor.setStroke()
            let ring = NSBezierPath(roundedRect: bounds.insetBy(dx: 1, dy: 1), xRadius: 3, yRadius: 3)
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
            case ("n", .command): action = newThread
            case ("n", [.command, .shift]): action = newLocalThread
            default: return false
            }
            guard let action else { return false }
            if !event.isARepeat { action() }
            return true
        }
    }
}
