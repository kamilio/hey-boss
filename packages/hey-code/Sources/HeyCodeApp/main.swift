import AppKit
import SwiftUI
import HeyCode

@MainActor final class AppDelegate: NSObject, NSApplicationDelegate {
    var window: HeyCodeWindow?
    var navigation: NavigationModel?
    var conversation: ConversationModel?
    var execution: NativeAgentExecution?
    var executionRecovery: Task<Void, Never>?
    var executionDiscovery: Task<Void, Never>?
    var historySynchronization: Task<Void, Never>?
    let args = CommandLine.arguments
    func value(_ flag: String) -> String? { guard let i = args.firstIndex(of: flag), i + 1 < args.count else { return nil }; return args[i+1] }
    func applicationDidFinishLaunching(_ notification: Notification) {
        Task { do {
            let path: String
            if let supplied = value("--database") ?? value("--fixture") { path = supplied }
            else {
                let directory = try FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil, create: true).appendingPathComponent("Hey Code", isDirectory: true)
                try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
                path = directory.appendingPathComponent("history.db").path
            }
            let store = try await HistoryStore(path: path)
            if value("--fixture") != nil { try await seed(store) }
            let navigation = NavigationModel(store: store), conversation = ConversationModel(store: store)
            self.navigation = navigation; self.conversation = conversation
            if value("--fixture") != nil {
                conversation.models = [
                    ChatModel(id: "gpt-6-astra", provider: "codex", title: "6 Astra", efforts: ["low", "medium", "high"]),
                    ChatModel(id: "gpt-6.1-sol", provider: "codex", title: "6.1 Sol", efforts: ["low", "medium", "high"]),
                    ChatModel(id: "claude-opus-5-5", provider: "claude", title: "Opus 5.5", efforts: ["low", "medium", "high", "max"]),
                ]
                conversation.actions.configureModel = { id, model, effort in
                    let detail: ThreadDetail = try await store.call(["op": "thread", "id": id]); guard let thread = detail.thread else { return }
                    try await store.write(["threads": [["id": id, "projectId": thread.projectId ?? "core", "title": thread.title, "provider": thread.provider, "model": model, "effort": effort as Any? ?? NSNull()]]])
                }
                conversation.actions.send = { id, text, _ in
                    try await store.write(["messages": [["threadId": id, "id": UUID().uuidString, "kind": "user", "text": text]]])
                    await conversation.refreshLatest()
                }
                conversation.actions.goal = { id, objective, status in
                    let detail: ThreadDetail = try await store.call(["op": "thread", "id": id])
                    guard let thread = detail.thread else { return }
                    try await store.write(["threads": [["id": id, "projectId": thread.projectId ?? "core", "title": thread.title, "provider": thread.provider, "goal": ["objective": objective, "status": status, "tokensUsed": thread.goal?.tokensUsed as Any? ?? NSNull()]]]])
                    await navigation.refresh(projects: navigation.selectedProjects)
                }
                conversation.actions.stop = { id in
                    let detail: ThreadDetail = try await store.call(["op": "thread", "id": id]); guard let thread = detail.thread else { return }
                    try await store.write(["threads": [["id": id, "projectId": thread.projectId ?? "core", "title": thread.title, "provider": thread.provider, "status": "interrupted"]]]); await conversation.refreshLatest(); await navigation.refresh(projects: navigation.selectedProjects)
                }
                conversation.actions.newThread = { project in
                    let id = UUID().uuidString
                    try await store.write(["threads": [["id": id, "projectId": project, "title": "New conversation", "provider": "codex", "status": "idle", "updatedAt": Int(Date().timeIntervalSince1970)]]]); return id
                }
            }
            if value("--fixture") == nil {
                let execution = NativeAgentExecution(store: store)
                await execution.connectProjectIcons()
                self.execution = execution; conversation.connectExecution(execution)
                conversation.executionDidChange = { [weak navigation] in navigation?.updateExecutionThread($0) }
            }
            let window = HeyCodeWindow(navigation: navigation, conversation: conversation); self.window = window
            if value("--fixture") == nil { window.setFrameAutosaveName("HeyCodeWindow") }
            showWindow(nil)
            if value("--fixture") != nil {
                await navigation.refresh()
                navigation.selectedThreadID = "core-0"; await conversation.open("core-0")
            } else {
                await navigation.restoreProjectSelection()
                if navigation.selectedThreadID == nil, let first = navigation.groups.first?.threads.first?.thread { navigation.selectedThreadID = first.id; await conversation.open(first.id) }
            }
            if let execution {
                executionDiscovery = Task {
                    var targetError: String?
                    while !Task.isCancelled {
                        do {
                            if try await execution.synchronizeTargets() { await navigation.refresh(projects: navigation.selectedProjects) }
                            if navigation.error == targetError { navigation.error = nil }
                            targetError = nil
                        } catch is CancellationError { break }
                        catch {
                            await navigation.refresh(projects: navigation.selectedProjects)
                            targetError = error.localizedDescription; navigation.error = targetError
                        }
                        // Resolve configured project ownership before importing the first history page.
                        if historySynchronization == nil, !Task.isCancelled {
                            historySynchronization = Task {
                                var historyError: String?
                                while !Task.isCancelled {
                                    let update = await execution.synchronizeHistory()
                                    if update.changed {
                                        await navigation.refresh(projects: navigation.selectedProjects)
                                        await conversation.refreshLatest()
                                    }
                                    if let error = update.error { historyError = error; navigation.error = error }
                                    else {
                                        if navigation.error == historyError { navigation.error = nil }
                                        historyError = nil
                                    }
                                    try? await Task.sleep(for: .milliseconds(500))
                                }
                            }
                        }
                        try? await Task.sleep(for: .seconds(30))
                    }
                }
                executionRecovery = Task {
                    while !Task.isCancelled {
                        if let changed = try? await execution.reconcilePending() { for thread in changed { navigation.updateExecutionThread(thread) } }
                        try? await Task.sleep(for: .seconds(5))
                    }
                }
            }
            print("hey-code window \(window.windowNumber)"); fflush(stdout)
            if let output = value("--screenshots") {
                try await screenshots(output, store: store)
                try await conversation.flushDrafts()
                try await navigation.flushProjectSelection()
                exit(EXIT_SUCCESS)
            }
        } catch {
            fputs("hey-code: \(error.localizedDescription)\n", stderr)
            if value("--screenshots") == nil { NSAlert(error: error).runModal() }
            exit(EXIT_FAILURE)
        } }
    }
    @objc func showWindow(_ sender: Any?) {
        guard let window else { return }
        if window.isMiniaturized { window.deminiaturize(sender) }
        window.makeKeyAndOrderFront(sender)
        NSApp.activate(ignoringOtherApps: true)
    }
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        showWindow(nil); return false
    }
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard let conversation else { return .terminateNow }
        Task {
            do {
                try await conversation.flushDrafts()
                try await navigation?.flushProjectSelection()
                executionRecovery?.cancel(); executionDiscovery?.cancel(); historySynchronization?.cancel()
                conversation.suspendExecutionPolling()
                await executionDiscovery?.value
                await historySynchronization?.value
                await execution?.stopHistorySynchronization()
                await execution?.shutdownModelDiscovery()
                await execution?.disconnectProjectIcons()
                sender.reply(toApplicationShouldTerminate: true)
            }
            catch { window?.makeKeyAndOrderFront(nil); sender.reply(toApplicationShouldTerminate: false) }
        }
        return .terminateLater
    }
    func seed(_ store: HistoryStore) async throws {
        let icons = URL(fileURLWithPath: value("--fixture")!).appendingPathExtension("icons")
        let faviconProject = icons.appendingPathComponent("poe")
        try FileManager.default.createDirectory(at: faviconProject.appendingPathComponent("public"), withIntermediateDirectories: true)
        try Data(#"<link rel="icon" href="/brand.svg">"#.utf8).write(to: faviconProject.appendingPathComponent("index.html"))
        let customIcon = icons.appendingPathComponent("orchestrator.svg")
        try Data("<svg xmlns=\"http://www.w3.org/2000/svg\" viewBox=\"0 0 32 32\"><rect width=\"32\" height=\"32\" rx=\"8\" fill=\"#5261d8\"/><path d=\"m12 10-6 6 6 6m8-12 6 6-6 6\" fill=\"none\" stroke=\"white\" stroke-width=\"3\" stroke-linecap=\"round\" stroke-linejoin=\"round\"/></svg>".utf8).write(to: customIcon)
        try Data("<svg xmlns=\"http://www.w3.org/2000/svg\" viewBox=\"0 0 32 32\"><rect width=\"32\" height=\"32\" rx=\"8\" fill=\"#df704c\"/><path d=\"M8 8h16v12H14l-6 5Z\" fill=\"white\"/></svg>".utf8).write(to: faviconProject.appendingPathComponent("public/brand.svg"))
        let titles = ["Orchestrator", "Poe", "Personal tools", "Design system"]
        let ids = ["core", "poe", "tools", "design"]
        let names = [["Project navigation", "Session recovery", "Subagent conversations", "Streaming performance"], ["Polish the composer", "Keyboard focus", "Safari scroll recovery"], ["Calendar sync", "Voice command routing", "Clipboard history"], ["Component colors", "Responsive navigation", "Typography cleanup"]]
        try await store.write(["projects": zip(ids,titles).map { ["id": $0, "title": $1, "path": "~/Workspace/\($0)", "environment": $0 == "tools" ? "Studio" : "MacBook Pro"] }])
        try await store.write(["projects": [
            ["id": "core", "title": "Orchestrator", "iconPath": customIcon.path],
            ["id": "poe", "title": "Poe", "path": faviconProject.path],
        ]])
        for (p, id) in ids.enumerated() {
            for (i, title) in names[p].enumerated() {
                let thread = "\(id)-\(i)"
                var metadata: [String:Any] = ["id": thread, "projectId": id, "title": title, "provider": i % 2 == 0 ? "codex" : "claude", "status": i == 0 && p == 0 ? "running" : "completed", "updatedAt": 100-i]
                metadata["model"] = i % 2 == 0 ? "gpt-6-astra" : "claude-opus-5-5"; metadata["effort"] = "medium"
                if thread == "core-0" { metadata["goal"] = ["objective": "Build fast native project navigation for the agent orchestrator.", "status": "active", "tokensUsed": 14280] }
                try await store.write(["threads": [metadata], "messages": [
                    ["threadId": thread, "id": "u", "kind": "user", "text": "Build the project selector and sidebar natively. Long conversations and thousands of chats must stay fast."],
                    ["threadId": thread, "id": "a", "kind": "assistant", "text": "I’m building the workspace with native macOS controls.\n\nRust indexes your projects and conversation history. Swift and AppKit handle the windows, selection, and visible rows."],
                    ["threadId": thread, "id": "t", "kind": "tool", "text": "Inspect project navigation and transcript storage\nSQLite indexes · paged reads · native table row reuse", "status": "completed"],
                    ["threadId": thread, "id": "b", "kind": "assistant", "text": "**Keeping the workspace responsive**\n\n- Only a bounded page of transcript text crosses into Swift.\n- AppKit reuses the rows visible on screen.\n- Streaming replies do not refresh the project catalog.\n\nOlder messages stay in the indexed history, ready to read when you scroll back."],
                ]])
            }
        }
        try await store.write(["threads": [["id": "child", "projectId": "core", "parentId": "core-0", "title": "Check history paging", "provider": "claude", "status": "completed", "updatedAt": 100]], "messages": [["threadId": "child", "id": "a", "kind": "assistant", "text": "History is fetched in indexed pages. The native transcript holds at most 160 rows."]]])
        let workers = ["Check keyboard navigation", "Measure catalog search", "Profile transcript layout", "Verify scroll recovery", "Check goal controls", "Test large messages", "Inspect row reuse", "Verify project switching", "Check native window corners", "Review accessibility"]
        try await store.write(["threads": workers.enumerated().map { i, title in ["id": "worker-\(i)", "projectId": "core", "parentId": "core-0", "title": title, "provider": i % 2 == 0 ? "codex" : "claude", "status": i > 7 ? "running" : "completed", "updatedAt": 101+i] }])
    }
    func screenshots(_ directory: String, store: HistoryStore) async throws {
        guard let window else { return }
        try FileManager.default.createDirectory(atPath: directory, withIntermediateDirectories: true)
        try await verifyModelPointer(directory)
        try await verifySubagentCommandSearch(directory)
        try await captureWorkspaceScreenshots(directory, window: window)
        try await captureModelScreenshots(directory, window: window)
        try await captureComposerScreenshots(directory, window: window, store: store)
        try await captureCommandScreenshots(directory, window: window)
        try await captureSidebarSearchScreenshots(directory, window: window)
        NSApp.accessibilitySetValue(true, forAttribute: .init(rawValue: "AXEnhancedUserInterface"))
        defer { NSApp.accessibilitySetValue(false, forAttribute: .init(rawValue: "AXEnhancedUserInterface")) }
        try await captureProjectSelectorScreenshots(directory, window: window)
        if value("--fixture") != nil, let navigation, let conversation {
            try await captureFixtureScreenshots(directory, window: window, store: store, navigation: navigation, conversation: conversation)
        }
    }

    func captureWorkspaceScreenshots(_ directory: String, window: NSWindow) async throws {
        // Capture the actual native window, including its material and rounded system edge.
        for (name, appearance) in [("native-workspace-light", NSAppearance.Name.aqua), ("native-workspace-dark", .darkAqua)] {
            window.appearance = NSAppearance(named: appearance)
            try await Task.sleep(for: .milliseconds(700))
            guard let content = window.contentView,
                  let outline = descendants(content).compactMap({ $0 as? NSOutlineView }).first,
                  let node = navigation?.groups.first(where: { $0.project.id == "core" })?.threads.first(where: { $0.thread.id == "core-0" }),
                  let cell = outline.view(atColumn: 0, row: outline.row(forItem: node), makeIfNecessary: false),
                  descendants(cell).compactMap({ $0 as? NSTextField }).contains(where: { $0.accessibilityIdentifier() == "sidebar-thread-status" && $0.stringValue == "Goal" && !$0.isHiddenOrHasHiddenAncestor }) else { throw CodeError(message: "The running goal has no native sidebar badge") }
            guard let breadcrumb = descendants(content).first(where: { $0.accessibilityIdentifier() == "conversation-breadcrumb" }),
                  abs(breadcrumb.frame.height - 52) <= 1 / window.backingScaleFactor,
                  let projectButton = descendants(breadcrumb).compactMap({ $0 as? NSButton }).first(where: { $0.accessibilityIdentifier() == "breadcrumb-project" }),
                  projectButton.accessibilityLabel() == "New thread in Orchestrator",
                  let projectIcon = descendants(projectButton).compactMap({ $0 as? NSImageView }).first(where: { !$0.isHiddenOrHasHiddenAncestor }),
                  projectIcon.image != nil, abs(projectIcon.bounds.width - 14) <= 1 / window.backingScaleFactor, abs(projectIcon.bounds.height - 14) <= 1 / window.backingScaleFactor,
                  let title = descendants(breadcrumb).compactMap({ $0 as? NSTextField }).first(where: { $0.accessibilityIdentifier() == "breadcrumb-title" }),
                  title.stringValue == "Project navigation", title.font?.pointSize == 14,
                  descendants(breadcrumb).compactMap({ $0 as? NSButton }).first(where: { $0.accessibilityIdentifier() == "breadcrumb-parent" })?.isHiddenOrHasHiddenAncestor != false else { throw CodeError(message: "The root conversation breadcrumb is incomplete or incorrectly sized") }
            try await capture(window, path: directory + "/\(name).png")
        }
        if let conversation, let navigation, let id = conversation.thread?.id, let goal = conversation.thread?.goal,
           let project = navigation.groups.first(where: { $0.project.id == conversation.thread?.projectId })?.project {
            let scope = navigation.selectedProjects
            await navigation.refresh(project: project)
            for (status, name) in [("paused", "paused"), (goal.status, "resumed")] {
                await conversation.setGoal(objective: goal.objective, status: status)
                guard conversation.error == nil, conversation.thread?.goal?.tokensUsed == goal.tokensUsed,
                      conversation.thread?.goal?.status == status, navigation.selectedProject?.id == project.id,
                      let node = navigation.groups.first?.threads.first(where: { $0.thread.id == id }), node.thread.goalStatus == status else { throw CodeError(message: "Goal controls lost token usage, sidebar status, or project scope") }
                try await Task.sleep(for: .milliseconds(150))
                guard let content = window.contentView, let outline = descendants(content).compactMap({ $0 as? NSOutlineView }).first,
                      let cell = outline.view(atColumn: 0, row: outline.row(forItem: node), makeIfNecessary: true),
                      descendants(cell).compactMap({ $0 as? NSTextField }).contains(where: { $0.accessibilityIdentifier() == "sidebar-thread-status" && $0.stringValue == (status == "active" ? "Goal" : "Working") }) else { throw CodeError(message: "Goal controls left a stale native sidebar badge") }
                try await capture(window, path: directory + "/native-goal-\(name).png")
            }
            await navigation.refresh(projects: scope)
        }
        if let content = window.contentView, let conversation,
           let editor = descendants(content).compactMap({ $0 as? NSTextView }).first(where: { $0.accessibilityIdentifier() == "message-composer" }) {
            window.makeFirstResponder(editor)
            guard let up = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: window.windowNumber, context: nil, characters: "\u{f700}", charactersIgnoringModifiers: "\u{f700}", isARepeat: false, keyCode: 126) else { throw CodeError(message: "Could not recall a prompt") }
            window.sendEvent(up)
            for (name, appearance) in [("native-composer-history", NSAppearance.Name.darkAqua), ("native-composer-history-light", .aqua)] {
                window.appearance = NSAppearance(named: appearance)
                try await Task.sleep(for: .milliseconds(200))
                try await capture(window, path: directory + "/\(name).png")
            }
            conversation.draft = ""
            window.appearance = NSAppearance(named: .darkAqua)
        }
        if let navigation, let content = window.contentView,
           let group = navigation.groups.first(where: { $0.project.id == "core" }),
           let outline = descendants(content).compactMap({ $0 as? NSOutlineView }).first {
            window.makeFirstResponder(outline)
            for (name, characters, code) in [("native-sidebar-keyboard-project", "\u{f729}", UInt16(115)), ("native-sidebar-keyboard-thread", "\u{f703}", UInt16(124))] {
                guard let event = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: window.windowNumber, context: nil, characters: characters, charactersIgnoringModifiers: characters, isARepeat: false, keyCode: code) else { throw CodeError(message: "Could not navigate sidebar") }
                window.sendEvent(event)
                try await Task.sleep(for: .milliseconds(200))
                try await capture(window, path: directory + "/\(name).png")
            }
            window.appearance = NSAppearance(named: .aqua)
            try await Task.sleep(for: .milliseconds(200))
            try await capture(window, path: directory + "/native-sidebar-keyboard-thread-light.png")
            window.appearance = NSAppearance(named: .darkAqua)
            if let action = descendants(outline).compactMap({ $0 as? NSButton }).first(where: { $0.accessibilityIdentifier() == "project-new-thread-core" }) {
                window.makeFirstResponder(action)
                try await Task.sleep(for: .milliseconds(200))
                try await capture(window, path: directory + "/native-project-action-focus.png")
                window.appearance = NSAppearance(named: .aqua)
                try await Task.sleep(for: .milliseconds(200))
                try await capture(window, path: directory + "/native-project-action-focus-light.png")
                window.appearance = NSAppearance(named: .darkAqua)
            }
            if let composer = descendants(content).compactMap({ $0 as? NSTextView }).first(where: { $0.accessibilityIdentifier() == "message-composer" }) { window.makeFirstResponder(composer) }
            if let row = outline.rowView(atRow: outline.row(forItem: group), makeIfNecessary: false),
               let hover = NSEvent.enterExitEvent(with: .mouseEntered, location: row.convert(NSPoint(x: 40, y: 16), to: nil), modifierFlags: [], timestamp: 0, windowNumber: window.windowNumber, context: nil, eventNumber: 0, trackingNumber: 0, userData: nil),
               let exit = NSEvent.enterExitEvent(with: .mouseExited, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: window.windowNumber, context: nil, eventNumber: 0, trackingNumber: 0, userData: nil) {
                row.mouseEntered(with: hover)
                try await capture(window, path: directory + "/native-project-action-hover.png")
                if let action = descendants(row).compactMap({ $0 as? NSButton }).first(where: { $0.accessibilityIdentifier() == "project-new-thread-core" }) {
                    action.mouseEntered(with: hover)
                    for (name, appearance) in [("native-project-action-button-hover", NSAppearance.Name.darkAqua), ("native-project-action-button-hover-light", .aqua)] {
                        window.appearance = NSAppearance(named: appearance)
                        try await Task.sleep(for: .milliseconds(200))
                        try await capture(window, path: directory + "/\(name).png")
                    }
                    action.mouseExited(with: exit)
                    window.appearance = NSAppearance(named: .darkAqua)
                }
                row.mouseExited(with: exit)
            }
            outline.collapseItem(group)
            try await Task.sleep(for: .milliseconds(200))
            try await capture(window, path: directory + "/native-sidebar-collapsed.png")
            outline.expandItem(group)
            try await Task.sleep(for: .milliseconds(200))
            try await capture(window, path: directory + "/native-sidebar-expanded.png")
        }
        if let navigation, let project = navigation.groups.first(where: { $0.project.id == "core" })?.project {
            await navigation.refresh(project: project)
            try await Task.sleep(for: .milliseconds(300))
            try await capture(window, path: directory + "/native-project-filter.png")
            await navigation.refresh()
        }
    }

    func captureModelScreenshots(_ directory: String, window: NSWindow) async throws {
        if let conversation, !conversation.availableModels.isEmpty {
            let picker = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 320, height: 346), styleMask: [.titled, .closable], backing: .buffered, defer: false)
            picker.title = "Models"; picker.isReleasedWhenClosed = false; picker.appearance = NSAppearance(named: .darkAqua)
            picker.contentView = NSHostingView(rootView: ModelPicker(models: conversation.availableModels, selected: conversation.thread?.model) { _ in })
            preparePreviewWindow(picker); picker.center(); picker.makeKeyAndOrderFront(nil)
            try await Task.sleep(for: .milliseconds(250))
            try await capture(picker, path: directory + "/native-model-picker.png")
            if let search = picker.firstResponder as? NSTextView { search.insertText("sol", replacementRange: NSRange(location: NSNotFound, length: 0)) }
            try await Task.sleep(for: .milliseconds(100))
            try await capture(picker, path: directory + "/native-model-search.png"); picker.close()
            window.makeKeyAndOrderFront(nil)
            guard let shortcut = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [.command, .shift], timestamp: 0, windowNumber: window.windowNumber, context: nil, characters: "M", charactersIgnoringModifiers: "m", isARepeat: false, keyCode: 46), window.performKeyEquivalent(with: shortcut) else { throw CodeError(message: "Model picker shortcut is unavailable") }
            try await Task.sleep(for: .milliseconds(250))
            guard let composerPicker = NSApp.windows.first(where: { candidate in
                candidate !== window && candidate.isVisible && candidate.contentView.map { descendants($0).compactMap { $0 as? NSTextField }.contains { $0.accessibilityIdentifier() == "model-picker-search" } } == true
            }) else { throw CodeError(message: "Composer model picker is unavailable") }
            try await capture(composerPicker, path: directory + "/native-composer-model-picker.png")
            try capture([window, composerPicker], path: directory + "/native-composer-model-workspace.png")
            window.appearance = NSAppearance(named: .aqua)
            try await Task.sleep(for: .milliseconds(200))
            try await capture(composerPicker, path: directory + "/native-composer-model-picker-light.png")
            try capture([window, composerPicker], path: directory + "/native-composer-model-workspace-light.png")
            window.appearance = NSAppearance(named: .darkAqua)
            try await Task.sleep(for: .milliseconds(200))
            guard let modelSearch = composerPicker.firstResponder as? NSTextView else { throw CodeError(message: "Composer model search did not receive focus") }
            guard let nextModel = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: composerPicker.windowNumber, context: nil, characters: "\u{f701}", charactersIgnoringModifiers: "\u{f701}", isARepeat: false, keyCode: 125) else { throw CodeError(message: "Could not highlight the next model") }
            composerPicker.sendEvent(nextModel)
            try await Task.sleep(for: .milliseconds(100))
            try await capture(composerPicker, path: directory + "/native-composer-model-highlight.png")
            modelSearch.insertText("sol", replacementRange: NSRange(location: NSNotFound, length: 0))
            try await Task.sleep(for: .milliseconds(100))
            try await capture(composerPicker, path: directory + "/native-composer-model-search.png")
            modelSearch.selectAll(nil); modelSearch.insertText("  codex  sol  ", replacementRange: NSRange(location: NSNotFound, length: 0))
            try await Task.sleep(for: .milliseconds(100))
            try await capture(composerPicker, path: directory + "/native-composer-model-token-search.png")
            guard let effortShortcut = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [.command, .shift], timestamp: 0, windowNumber: composerPicker.windowNumber, context: nil, characters: "E", charactersIgnoringModifiers: "e", isARepeat: false, keyCode: 14), composerPicker.performKeyEquivalent(with: effortShortcut) else { throw CodeError(message: "Could not focus effort choices") }
            try await Task.sleep(for: .milliseconds(100))
            guard let high = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: composerPicker.windowNumber, context: nil, characters: "h", charactersIgnoringModifiers: "h", isARepeat: false, keyCode: 4) else { throw CodeError(message: "Could not navigate effort choices") }
            composerPicker.sendEvent(high)
            try await Task.sleep(for: .milliseconds(100))
            try await capture(composerPicker, path: directory + "/native-composer-effort-typeahead.png")
            window.appearance = NSAppearance(named: .aqua)
            try await Task.sleep(for: .milliseconds(100))
            try await capture(composerPicker, path: directory + "/native-composer-effort-typeahead-light.png")
            window.appearance = NSAppearance(named: .darkAqua)
            guard let escape = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: composerPicker.windowNumber, context: nil, characters: "\u{1b}", charactersIgnoringModifiers: "\u{1b}", isARepeat: false, keyCode: 53) else { throw CodeError(message: "Could not close model picker") }
            composerPicker.sendEvent(escape)
            try await Task.sleep(for: .milliseconds(150))
        }
    }

    func captureComposerScreenshots(_ directory: String, window: NSWindow, store: HistoryStore) async throws {
        if value("--fixture") != nil, let conversation {
            conversation.draft = "Ask anything…"
            try await Task.sleep(for: .milliseconds(250))
            try await capture(window, path: directory + "/native-composer-first-line.png")
            conversation.draft = "Continue the native input work. Keep the keyboard behavior consistent with T3."
            try await Task.sleep(for: .milliseconds(250))
            try await capture(window, path: directory + "/native-composer-draft.png")
            for (modifiers, name) in [(NSEvent.ModifierFlags.command, "native-composer-command"), ([], "native-composer-released")] {
                guard let event = NSEvent.keyEvent(with: .flagsChanged, location: .zero, modifierFlags: modifiers, timestamp: 0, windowNumber: window.windowNumber, context: nil, characters: "", charactersIgnoringModifiers: "", isARepeat: false, keyCode: 55) else { throw CodeError(message: "Could not change composer modifier") }
                NSApp.sendEvent(event)
                try await Task.sleep(for: .milliseconds(200))
                try await capture(window, path: directory + "/\(name).png")
            }
            conversation.delivery = "queue"
            try await Task.sleep(for: .milliseconds(200))
            try await capture(window, path: directory + "/native-composer-queue.png")
            conversation.delivery = "steer"
            conversation.draft = "Continue the native input work.\nKeep the keyboard behavior consistent with T3."
            try await Task.sleep(for: .milliseconds(200))
            try await capture(window, path: directory + "/native-composer-two-lines.png")
            conversation.draft = "1. Verify keyboard navigation.\n   7. Keep the caret with the edited item.\n2. Check draft recovery."
            try await Task.sleep(for: .milliseconds(200))
            window.contentView?.layoutSubtreeIfNeeded(); window.displayIfNeeded()
            guard let content = window.contentView,
                  let editor = descendants(content).compactMap({ $0 as? NSTextView }).first(where: { $0.accessibilityIdentifier() == "message-composer" }),
                  window.makeFirstResponder(editor),
                  let backTab = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: .shift, timestamp: 0, windowNumber: window.windowNumber, context: nil, characters: "\t", charactersIgnoringModifiers: "\t", isARepeat: false, keyCode: 48) else { throw CodeError(message: "Could not edit the native list fixture") }
            let item = (editor.string as NSString).range(of: "   7. Keep the caret with the edited item.")
            guard item.location != NSNotFound else { throw CodeError(message: "Native list fixture did not reach the composer") }
            editor.setSelectedRange(NSRange(location: NSMaxRange(item), length: 0))
            try await capture(window, path: directory + "/native-composer-list-before.png")
            window.sendEvent(backTab); try await Task.sleep(for: .milliseconds(150))
            guard conversation.draft == "1. Verify keyboard navigation.\n2. Keep the caret with the edited item.\n3. Check draft recovery.", window.firstResponder === editor else { throw CodeError(message: "Native list outdent did not preserve editing focus") }
            try await capture(window, path: directory + "/native-composer-list.png")
            window.appearance = NSAppearance(named: .aqua)
            try await Task.sleep(for: .milliseconds(150)); try await capture(window, path: directory + "/native-composer-list-light.png")
            window.appearance = NSAppearance(named: .darkAqua)
            conversation.draft = "- [x] Verify keyboard navigation."
            try await Task.sleep(for: .milliseconds(150))
            editor.setSelectedRange(NSRange(location: editor.string.utf16.count, length: 0))
            guard let newline = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: .shift, timestamp: 0, windowNumber: window.windowNumber, context: nil, characters: "\r", charactersIgnoringModifiers: "\r", isARepeat: false, keyCode: 36) else { throw CodeError(message: "Could not continue the native list fixture") }
            try await capture(window, path: directory + "/native-composer-newline-before.png")
            window.sendEvent(newline); try await Task.sleep(for: .milliseconds(150))
            guard conversation.draft == "- [x] Verify keyboard navigation.\n- [ ] ", editor.selectedRange() == NSRange(location: conversation.draft.utf16.count, length: 0), window.firstResponder === editor else { throw CodeError(message: "Native task continuation did not preserve the draft and caret") }
            try await capture(window, path: directory + "/native-composer-newline.png")
            window.appearance = NSAppearance(named: .aqua)
            try await Task.sleep(for: .milliseconds(150)); try await capture(window, path: directory + "/native-composer-newline-light.png")
            window.appearance = NSAppearance(named: .darkAqua)
            conversation.draft = "Keep the native input precise.\nHome and End follow the current visual line.\nShift extends selection to the line boundary."
            try await Task.sleep(for: .milliseconds(150))
            let selectedLine = (editor.string as NSString).range(of: "Home and End follow the current visual line.")
            editor.setSelectedRange(NSRange(location: selectedLine.location + 12, length: 0))
            guard let home = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: window.windowNumber, context: nil, characters: "\u{f729}", charactersIgnoringModifiers: "\u{f729}", isARepeat: false, keyCode: 115),
                  let selectEnd = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: .shift, timestamp: 0, windowNumber: window.windowNumber, context: nil, characters: "\u{f72b}", charactersIgnoringModifiers: "\u{f72b}", isARepeat: false, keyCode: 119) else { throw CodeError(message: "Could not navigate the native input") }
            window.sendEvent(home); window.sendEvent(selectEnd)
            guard editor.selectedRange() == selectedLine else { throw CodeError(message: "Home and Shift-End did not select the current line") }
            for (name, appearance) in [("native-composer-line-selection", NSAppearance.Name.darkAqua), ("native-composer-line-selection-light", .aqua)] {
                window.appearance = NSAppearance(named: appearance)
                try await Task.sleep(for: .milliseconds(150)); try await capture(window, path: directory + "/\(name).png")
            }
            window.appearance = NSAppearance(named: .darkAqua)
            conversation.draft = (1...12).map { "\($0). Check input sizing, keyboard focus, and draft recovery." }.joined(separator: "\n")
            try await Task.sleep(for: .milliseconds(250))
            try await capture(window, path: directory + "/native-composer-multiline.png")
            guard let inputScroll = editor.enclosingScrollView, let inputBar = inputScroll.verticalScroller else { throw CodeError(message: "Overflowing input scrollbar is unavailable") }
            for (name, appearance) in [("native-composer-scroll", NSAppearance.Name.darkAqua), ("native-composer-scroll-light", .aqua)] {
                window.appearance = NSAppearance(named: appearance)
                inputScroll.flashScrollers(); try await Task.sleep(for: .milliseconds(150))
                let track = inputBar.convert(inputBar.rect(for: .knobSlot), to: inputScroll)
                guard abs(inputScroll.frame.height - 208) < 1, abs(inputBar.rect(for: .knob).width - 6) < 1,
                      abs(track.minY) < 1, abs(inputScroll.bounds.maxY - track.maxY) < 1 else { throw CodeError(message: "Overflowing input did not preserve its padded viewport and full-height thin scrollbar") }
                try await capture(window, path: directory + "/\(name).png")
            }
            let restoredDraft = conversation.draft
            navigation?.selectedThreadID = "core-1"; await conversation.open("core-1")
            try await Task.sleep(for: .milliseconds(150))
            navigation?.selectedThreadID = "core-0"; await conversation.open("core-0")
            for (name, appearance) in [("native-composer-restored", NSAppearance.Name.darkAqua), ("native-composer-restored-light", .aqua)] {
                window.appearance = NSAppearance(named: appearance)
                try await Task.sleep(for: .milliseconds(150))
                guard let textLayout = editor.layoutManager, let textContainer = editor.textContainer,
                      editor.string == restoredDraft, editor.selectedRange() == NSRange(location: restoredDraft.utf16.count, length: 0),
                      inputScroll.documentVisibleRect.maxY >= textLayout.usedRect(for: textContainer).maxY - 1,
                      window.firstResponder === editor else { throw CodeError(message: "Restoring a long draft did not reveal its ending caret while preserving input focus") }
                try await capture(window, path: directory + "/\(name).png")
            }
            window.appearance = NSAppearance(named: .darkAqua)
            conversation.draft = ""
            let interrupt = conversation.actions.stop
            conversation.actions.stop = { _ in }
            await conversation.stop()
            conversation.actions.stop = interrupt
            try await Task.sleep(for: .milliseconds(200))
            try await capture(window, path: directory + "/native-composer-stopping.png")
            conversation.draft = "Start the next native interface pass."
            try await Task.sleep(for: .milliseconds(200))
            try await capture(window, path: directory + "/native-composer-stopping-draft.png")
            window.appearance = NSAppearance(named: .aqua)
            try await Task.sleep(for: .milliseconds(200))
            try await capture(window, path: directory + "/native-composer-stopping-light.png")
            window.appearance = NSAppearance(named: .darkAqua)
            try await Task.sleep(for: .seconds(10))
            try await capture(window, path: directory + "/native-composer-stop-retry.png")
            let scopeBeforeStop = navigation?.selectedProjects ?? []
            guard let scopedNavigation = navigation, let id = conversation.thread?.id,
                  let stopProject = scopedNavigation.groups.first(where: { $0.project.id == conversation.thread?.projectId })?.project else { throw CodeError(message: "The scoped Stop fixture is unavailable") }
            await scopedNavigation.refresh(project: stopProject)
            try await interrupt?(id)
            guard scopedNavigation.selectedProject?.id == stopProject.id,
                  scopedNavigation.groups.first?.threads.first(where: { $0.thread.id == id })?.thread.status == "interrupted" else { throw CodeError(message: "Stopping a conversation lost its project scope or left the sidebar status stale") }
            await scopedNavigation.refresh(projects: scopeBeforeStop)
            try await Task.sleep(for: .milliseconds(100))
            try await capture(window, path: directory + "/native-composer-stopped-draft.png")
            conversation.draft = ""
            try await Task.sleep(for: .milliseconds(250))
            try await capture(window, path: directory + "/native-composer-idle.png")
            window.appearance = NSAppearance(named: .aqua)
            try await Task.sleep(for: .milliseconds(200))
            try await capture(window, path: directory + "/native-composer-idle-light.png")
            conversation.draft = "Start the next native interface pass."
            try await Task.sleep(for: .milliseconds(200))
            try await capture(window, path: directory + "/native-composer-ready-light.png")
            window.appearance = NSAppearance(named: .darkAqua)
            try await Task.sleep(for: .milliseconds(200))
            try await capture(window, path: directory + "/native-composer-ready.png")
            conversation.draft = ""
            try await store.write(["threads": [["id": "core-0", "projectId": "core", "title": "Project navigation", "provider": "codex", "status": "running"]]])
            await conversation.refreshLatest()
            if let navigation { await navigation.refresh() }
            window.setContentSize(NSSize(width: 800, height: 550))
            try await Task.sleep(for: .milliseconds(250))
            try await capture(window, path: directory + "/native-workspace-narrow.png")
            let models = conversation.models
            conversation.models = models.map { model in
                ChatModel(id: model.id, provider: model.provider, title: model.id == conversation.thread?.model ? "Workspace inference / GPT-6 Astra / Long model alias" : model.title, efforts: model.efforts)
            }
            conversation.draft = "Continue with the next native interface pass."
            try await Task.sleep(for: .milliseconds(200))
            try await capture(window, path: directory + "/native-composer-long-model.png")
            let effort = conversation.thread?.effort
            try await store.write(["threads": [["id": "core-0", "projectId": "core", "title": "Project navigation", "provider": "codex", "effort": "Extended reasoning budget"]]])
            await conversation.refreshLatest()
            for (name, appearance) in [("native-composer-long-labels", NSAppearance.Name.darkAqua), ("native-composer-long-labels-light", .aqua)] {
                window.appearance = NSAppearance(named: appearance)
                try await Task.sleep(for: .milliseconds(200))
                try await capture(window, path: directory + "/\(name).png")
            }
            window.appearance = NSAppearance(named: .darkAqua)
            try await store.write(["threads": [["id": "core-0", "projectId": "core", "title": "Project navigation", "provider": "codex", "effort": effort as Any? ?? NSNull()]]])
            await conversation.refreshLatest()
            conversation.models = models; conversation.draft = ""
            window.setContentSize(NSSize(width: 1260, height: 880))
            if let navigation {
                navigation.selectedThreadID = "core-1"; await conversation.open("core-1")
                try await Task.sleep(for: .milliseconds(250))
                try await capture(window, path: directory + "/native-composer-claude.png")
                navigation.selectedThreadID = "core-0"; await conversation.open("core-0")
            }
        }
    }

    func captureCommandScreenshots(_ directory: String, window: NSWindow) async throws {
        window.makeKeyAndOrderFront(nil)
        guard let commandN = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: .command, timestamp: 0, windowNumber: window.windowNumber, context: nil, characters: "n", charactersIgnoringModifiers: "n", isARepeat: false, keyCode: 45), window.performKeyEquivalent(with: commandN) else { throw CodeError(message: "New thread shortcut is unavailable") }
        try await Task.sleep(for: .milliseconds(400))
        guard let projects = window.attachedSheet, let projectSearch = projects.firstResponder as? NSTextView else { throw CodeError(message: "New thread project picker is unavailable") }
        try await capture(projects, path: directory + "/native-new-thread-projects.png")
        projects.appearance = NSAppearance(named: .aqua)
        try await Task.sleep(for: .milliseconds(200)); try await capture(projects, path: directory + "/native-new-thread-projects-light.png")
        projects.appearance = NSAppearance(named: .darkAqua)
        projectSearch.insertText("Poe", replacementRange: NSRange(location: NSNotFound, length: 0))
        try await Task.sleep(for: .milliseconds(250)); try await capture(projects, path: directory + "/native-new-thread-search.png")
        projectSearch.selectAll(nil); projectSearch.insertText("no-matching-project", replacementRange: NSRange(location: NSNotFound, length: 0))
        try await Task.sleep(for: .milliseconds(250)); try await capture(projects, path: directory + "/native-new-thread-empty.png")
        projectSearch.selectAll(nil); projectSearch.insertText("", replacementRange: NSRange(location: NSNotFound, length: 0))
        try await Task.sleep(for: .milliseconds(150))
        guard let back = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: projects.windowNumber, context: nil, characters: "\u{7f}", charactersIgnoringModifiers: "\u{7f}", isARepeat: false, keyCode: 51),
              let close = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: projects.windowNumber, context: nil, characters: "\u{1b}", charactersIgnoringModifiers: "\u{1b}", isARepeat: false, keyCode: 53) else { throw CodeError(message: "Could not navigate project picker") }
        projects.sendEvent(back); try await Task.sleep(for: .milliseconds(200))
        try await capture(projects, path: directory + "/native-new-thread-back.png")
        projects.sendEvent(close); try await Task.sleep(for: .milliseconds(300))
        guard let commandK = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: .command, timestamp: 0, windowNumber: window.windowNumber, context: nil, characters: "k", charactersIgnoringModifiers: "k", isARepeat: false, keyCode: 40), window.performKeyEquivalent(with: commandK) else { throw CodeError(message: "Command palette shortcut is unavailable") }
        try await Task.sleep(for: .milliseconds(500))
        guard let palette = window.attachedSheet, let search = palette.firstResponder as? NSTextView else { throw CodeError(message: "Command palette search is unavailable") }
        try await capture(palette, path: directory + "/native-command-palette.png")
        palette.appearance = NSAppearance(named: .aqua)
        try await Task.sleep(for: .milliseconds(200)); try await capture(palette, path: directory + "/native-command-palette-light.png")
        guard let commandContent = palette.contentView,
              let commandRows = descendants(commandContent).compactMap({ $0 as? NSTableView }).first(where: { $0.accessibilityIdentifier() == "command-palette-rows" }),
              let commandScroll = commandRows.enclosingScrollView, let commandBar = commandScroll.verticalScroller,
              commandRows.bounds.height > commandScroll.contentView.bounds.height else { throw CodeError(message: "Command scrollbar fixture must overflow") }
        let commandScrollOrigin = commandScroll.contentView.bounds.origin, commandScrollSelection = commandRows.selectedRow
        for (name, appearance) in [("native-scroller-command", NSAppearance.Name.darkAqua), ("native-scroller-command-light", .aqua)] {
            palette.appearance = NSAppearance(named: appearance)
            commandScroll.flashScrollers(); try await Task.sleep(for: .milliseconds(100))
            commandContent.layoutSubtreeIfNeeded(); palette.displayIfNeeded()
            let track = commandBar.convert(commandBar.rect(for: .knobSlot), to: commandScroll)
            let clip = commandScroll.contentView.frame, tolerance = 1 / palette.backingScaleFactor
            let gutter: CGFloat = commandScroll.scrollerStyle == .legacy ? 6 : 0
            guard abs(commandBar.rect(for: .knob).width - 6) <= tolerance,
                  abs(commandScroll.bounds.width - clip.width - gutter) <= tolerance,
                  abs(track.minY - clip.minY - 8) <= tolerance, abs(clip.maxY - track.maxY - 8) <= tolerance else { throw CodeError(message: "Command scrollbar track or native gutter is incorrect") }
            try await capture(palette, path: directory + "/\(name).png")
        }
        guard commandRows.selectedRow == commandScrollSelection, commandScroll.contentView.bounds.origin == commandScrollOrigin else { throw CodeError(message: "Flashing the command scrollbar moved its results") }
        palette.appearance = NSAppearance(named: .darkAqua)
        try await verifyScrollerPointer(palette, rows: commandRows)
        search.insertText("   ", replacementRange: NSRange(location: NSNotFound, length: 0))
        try await Task.sleep(for: .milliseconds(250)); try await capture(palette, path: directory + "/native-command-whitespace.png")
        search.selectAll(nil); search.insertText("  new   thread  ", replacementRange: NSRange(location: NSNotFound, length: 0))
        try await Task.sleep(for: .milliseconds(250))
        guard let enterSubmenu = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: palette.windowNumber, context: nil, characters: "\r", charactersIgnoringModifiers: "\r", isARepeat: false, keyCode: 36),
              let leaveSubmenu = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: palette.windowNumber, context: nil, characters: "\u{7f}", charactersIgnoringModifiers: "\u{7f}", isARepeat: false, keyCode: 51) else { throw CodeError(message: "Could not navigate command submenu") }
        palette.sendEvent(enterSubmenu); try await Task.sleep(for: .milliseconds(250))
        guard search.string.isEmpty else { throw CodeError(message: "Command action did not open project selection") }
        search.insertText("  ", replacementRange: NSRange(location: NSNotFound, length: 0))
        try await Task.sleep(for: .milliseconds(250)); try await capture(palette, path: directory + "/native-command-project-whitespace.png")
        search.selectAll(nil); search.insertText("", replacementRange: NSRange(location: NSNotFound, length: 0))
        palette.sendEvent(leaveSubmenu); try await Task.sleep(for: .milliseconds(250))
        guard search.string == "  new   thread  " else { throw CodeError(message: "Command submenu did not restore its parent query") }
        try await capture(palette, path: directory + "/native-command-restored-query.png")
        search.selectAll(nil); search.insertText("", replacementRange: NSRange(location: NSNotFound, length: 0))
        search.setMarkedText("候補", selectedRange: NSRange(location: 1, length: 0), replacementRange: NSRange(location: 0, length: 0))
        try await Task.sleep(for: .milliseconds(200))
        guard search.hasMarkedText() else { throw CodeError(message: "Command search lost composition during its appearance update") }
        try await capture(palette, path: directory + "/native-command-composition.png")
        search.unmarkText(); search.selectAll(nil)
        search.insertText("native", replacementRange: NSRange(location: NSNotFound, length: 0))
        try await Task.sleep(for: .milliseconds(400))
        try await capture(palette, path: directory + "/native-command-search.png")
        search.selectAll(nil); search.insertText("Orchestrator", replacementRange: NSRange(location: NSNotFound, length: 0))
        try await Task.sleep(for: .milliseconds(300))
        try await capture(palette, path: directory + "/native-command-project.png")
        search.selectAll(nil); search.insertText("no-matching-fixture-result", replacementRange: NSRange(location: NSNotFound, length: 0))
        try await Task.sleep(for: .milliseconds(300))
        try await capture(palette, path: directory + "/native-command-empty.png")
        guard let escape = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: palette.windowNumber, context: nil, characters: "\u{1b}", charactersIgnoringModifiers: "\u{1b}", isARepeat: false, keyCode: 53) else { throw CodeError(message: "Could not close command palette") }
        palette.sendEvent(escape)
        try await Task.sleep(for: .milliseconds(400))
    }

    func captureSidebarSearchScreenshots(_ directory: String, window: NSWindow) async throws {
        if value("--fixture") != nil, let content = window.contentView {
            func toolDisclosure() -> NSButton? { descendants(content).compactMap { $0 as? NSButton }.first { $0.accessibilityIdentifier() == "disclosure-t" } }
            guard let disclosure = toolDisclosure() else { throw CodeError(message: "Fixture tool disclosure is unavailable") }
            disclosure.performClick(nil)
            try await Task.sleep(for: .milliseconds(300)); try await capture(window, path: directory + "/native-tool-expanded.png")
            toolDisclosure()?.performClick(nil)
        }
        if let navigation {
            if let content = window.contentView,
               let field = descendants(content).compactMap({ $0 as? NSTextField }).first(where: { $0.accessibilityIdentifier() == "sidebar-search" }) { window.makeFirstResponder(field) }
            navigation.search = "Typography"; await navigation.searchThreads()
            try await Task.sleep(for: .milliseconds(300))
            try await capture(window, path: directory + "/native-conversation-search.png")
            navigation.search = "native"; await navigation.searchThreads()
            try await Task.sleep(for: .milliseconds(300))
            try await capture(window, path: directory + "/native-sidebar-body-search.png")
            window.appearance = NSAppearance(named: .aqua)
            try await Task.sleep(for: .milliseconds(200))
            try await capture(window, path: directory + "/native-sidebar-search-light.png")
            guard let tabToClear = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: window.windowNumber, context: nil, characters: "\t", charactersIgnoringModifiers: "\t", isARepeat: false, keyCode: 48) else { throw CodeError(message: "Could not focus clear search") }
            window.sendEvent(tabToClear)
            for (name, appearance) in [("native-header-clear-focus", NSAppearance.Name.darkAqua), ("native-header-clear-focus-light", .aqua)] {
                window.appearance = NSAppearance(named: appearance)
                try await Task.sleep(for: .milliseconds(200))
                try await capture(window, path: directory + "/\(name).png")
            }
            if let content = window.contentView,
               let field = descendants(content).compactMap({ $0 as? NSTextField }).first(where: { $0.accessibilityIdentifier() == "sidebar-search" }) { window.makeFirstResponder(field) }
            window.appearance = NSAppearance(named: .darkAqua)
            if let project = navigation.groups.first(where: { $0.project.id == "poe" })?.project {
                await navigation.refresh(project: project)
                try await Task.sleep(for: .milliseconds(200))
                try await capture(window, path: directory + "/native-sidebar-scoped-search.png")
            }
            navigation.search = "no-matching-fixture-result"; await navigation.searchThreads()
            try await Task.sleep(for: .milliseconds(200))
            try await capture(window, path: directory + "/native-sidebar-search-empty.png")
            navigation.search = "   "; await navigation.searchThreads()
            try await Task.sleep(for: .milliseconds(200))
            try await capture(window, path: directory + "/native-sidebar-search-whitespace.png")
            navigation.search = ""; await navigation.refresh()
            try await Task.sleep(for: .milliseconds(200))
            try await capture(window, path: directory + "/native-sidebar-search-cleared.png")
        }
    }

    func captureProjectSelectorScreenshots(_ directory: String, window: NSWindow) async throws {
        var selector = try await openProjectSelector(window)
        try await captureSelector(selector, directory: directory, name: "native-project-selector")
        try capture([window, selector], path: directory + "/native-project-selector-workspace.png")
        try await closeProjectSelector(selector)
        window.appearance = NSAppearance(named: .aqua)
        selector = try await openProjectSelector(window); try await captureSelector(selector, directory: directory, name: "native-project-selector-light")
        try capture([window, selector], path: directory + "/native-project-selector-workspace-light.png")
        try await closeProjectSelector(selector)
        window.appearance = NSAppearance(named: .darkAqua)
        selector = try await openProjectSelector(window)
        guard let selectorContent = selector.contentView,
              let searchField = descendants(selectorContent).compactMap({ $0 as? NSTextField }).first(where: { $0.accessibilityIdentifier() == "project-selector-search" }),
              selector.makeFirstResponder(searchField), let field = selector.firstResponder as? NSTextView else { throw CodeError(message: "Project selector search did not receive focus") }
        field.setMarkedText("候補", selectedRange: NSRange(location: 1, length: 0), replacementRange: NSRange(location: 0, length: 0))
        try await Task.sleep(for: .milliseconds(200))
        guard field.hasMarkedText() else { throw CodeError(message: "Project search lost composition before capture") }
        try await captureSelector(selector, directory: directory, name: "native-project-composition")
        field.unmarkText(); field.selectAll(nil)
        field.insertText("oe", replacementRange: NSRange(location: NSNotFound, length: 0))
        try await Task.sleep(for: .milliseconds(300))
        guard let substringTable = descendants(selectorContent).compactMap({ $0 as? NSTableView }).first,
              let substringCell = substringTable.view(atColumn: 0, row: 0, makeIfNecessary: true) as? NSTableCellView,
              substringCell.textField?.stringValue == "Poe" else { throw CodeError(message: "Project search did not match text within a name") }
        for (theme, appearance) in [("dark", NSAppearance.Name.darkAqua), ("light", .aqua)] {
            window.appearance = NSAppearance(named: appearance)
            try await Task.sleep(for: .milliseconds(150))
            try capture([window, selector], path: directory + "/native-project-substring-\(theme).png")
        }
        window.appearance = NSAppearance(named: .darkAqua)
        field.selectAll(nil)
        field.insertText("Poe", replacementRange: NSRange(location: NSNotFound, length: 0))
        try await Task.sleep(for: .milliseconds(300)); try await captureSelector(selector, directory: directory, name: "native-project-search")
        if let navigation, let project = navigation.groups.first(where: { $0.project.id == "poe" })?.project,
           let icon = navigation.groups.first(where: { $0.project.id == "core" })?.project.iconPath {
            var originalIcon: Data?
            for changed in [false, true] {
                if changed {
                    try await navigation.store.write(["projects": [["id": project.id, "title": "Poe · Studio", "iconPath": icon]]])
                    await navigation.refresh(projects: navigation.selectedProjects)
                }
                for (theme, appearance) in [("dark", NSAppearance.Name.darkAqua), ("light", .aqua)] {
                    window.appearance = NSAppearance(named: appearance)
                    try await Task.sleep(for: .milliseconds(250))
                    guard selector.isVisible, selector.firstResponder === field, field.string == "Poe",
                          let table = descendants(selectorContent).compactMap({ $0 as? NSTableView }).first,
                          let cell = table.view(atColumn: 0, row: 0, makeIfNecessary: false) as? NSTableCellView,
                          cell.textField?.stringValue == (changed ? "Poe · Studio" : project.title),
                          let iconData = cell.imageView?.image?.tiffRepresentation else { throw CodeError(message: "Live project metadata did not reach the open selector without disturbing search") }
                    if changed {
                        guard iconData != originalIcon else { throw CodeError(message: "The open selector retained its old project icon") }
                    } else { originalIcon = iconData }
                    try capture([window, selector], path: directory + "/native-project-live-update-\(changed ? "after" : "before")-\(theme).png")
                }
            }
            try await navigation.store.write(["projects": [["id": project.id, "title": project.title, "iconPath": project.iconPath as Any? ?? NSNull()]]])
            await navigation.refresh(projects: navigation.selectedProjects)
            window.appearance = NSAppearance(named: .darkAqua)
            try await Task.sleep(for: .milliseconds(200))
        }
        field.selectAll(nil); field.insertText("no-matching-fixture-result", replacementRange: NSRange(location: NSNotFound, length: 0))
        try await Task.sleep(for: .milliseconds(300)); try await captureSelector(selector, directory: directory, name: "native-project-empty")
        try await closeProjectSelector(selector)
        try await capture(window, path: directory + "/native-project-selector-keyboard-focus.png")
        guard let tabToNewThread = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: window.windowNumber, context: nil, characters: "\t", charactersIgnoringModifiers: "\t", isARepeat: false, keyCode: 48) else { throw CodeError(message: "Could not focus new thread") }
        window.sendEvent(tabToNewThread)
        for (name, appearance) in [("native-header-new-thread-focus", NSAppearance.Name.darkAqua), ("native-header-new-thread-focus-light", .aqua)] {
            window.appearance = NSAppearance(named: appearance)
            try await Task.sleep(for: .milliseconds(200))
            try await capture(window, path: directory + "/\(name).png")
        }
        window.appearance = NSAppearance(named: .darkAqua)
    }

    func captureFixtureScreenshots(_ directory: String, window: NSWindow, store: HistoryStore, navigation: NavigationModel, conversation: ConversationModel) async throws {
        let children = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 440, height: 460), styleMask: [.titled, .closable], backing: .buffered, defer: false)
        children.title = "Subagents"; children.appearance = NSAppearance(named: .darkAqua); children.isReleasedWhenClosed = false
        children.contentView = NSHostingView(rootView: SubagentList(store: store, parentID: "core-0") { _ in })
        preparePreviewWindow(children)
        children.center(); children.makeKeyAndOrderFront(nil)
        try await Task.sleep(for: .milliseconds(600)); try await capture(children, path: directory + "/native-subagent-selector.png")
        children.appearance = NSAppearance(named: .aqua)
        try await Task.sleep(for: .milliseconds(200)); try await capture(children, path: directory + "/native-subagent-selector-light.png"); children.close()
        navigation.selectedThreadID = "child"; await conversation.open("child")
        window.makeKeyAndOrderFront(nil)
        let breadcrumbFrame = window.frame, breadcrumbScope = navigation.selectedProjects
        let childTitle = conversation.thread?.title ?? "Check history paging", childDraft = conversation.draft
        guard let breadcrumbContent = window.contentView,
              let alternateScope = navigation.groups.first(where: { $0.project.id == "poe" })?.project else { throw CodeError(message: "Breadcrumb action fixture is unavailable") }
        for (name, appearance) in [("native-subagent-chat", NSAppearance.Name.darkAqua), ("native-subagent-chat-light", .aqua)] {
            window.appearance = NSAppearance(named: appearance)
            try await Task.sleep(for: .milliseconds(200))
            guard let parent = descendants(breadcrumbContent).compactMap({ $0 as? NSButton }).first(where: { $0.accessibilityIdentifier() == "breadcrumb-parent" }),
                  !parent.isHiddenOrHasHiddenAncestor, parent.toolTip == conversation.parentTitle,
                  descendants(breadcrumbContent).compactMap({ $0 as? NSTextField }).contains(where: { $0.accessibilityIdentifier() == "breadcrumb-title" && $0.stringValue == childTitle }) else { throw CodeError(message: "The subagent breadcrumb is missing its parent or current title") }
            try await capture(window, path: directory + "/\(name).png")
        }
        let longChildTitle = "Check history paging and preserve the reading position throughout a long-running conversation"
        try await store.write(["threads": [["id": "child", "projectId": "core", "title": longChildTitle, "provider": "claude"]]])
        await conversation.refreshLatest()
        window.setContentSize(NSSize(width: 800, height: 880))
        for (name, appearance) in [("native-subagent-chat-narrow", NSAppearance.Name.darkAqua), ("native-subagent-chat-narrow-light", .aqua)] {
            window.appearance = NSAppearance(named: appearance)
            try await Task.sleep(for: .milliseconds(200))
            guard let parent = descendants(breadcrumbContent).compactMap({ $0 as? NSButton }).first(where: { $0.accessibilityIdentifier() == "breadcrumb-parent" }),
                  parent.title == "..." || descendants(parent).compactMap({ $0 as? NSTextField }).contains(where: { $0.stringValue == "..." }),
                  parent.toolTip == conversation.parentTitle,
                  let title = descendants(breadcrumbContent).compactMap({ $0 as? NSTextField }).first(where: { $0.accessibilityIdentifier() == "breadcrumb-title" }),
                  title.stringValue == longChildTitle, title.bounds.width > 0 else { throw CodeError(message: "The narrow subagent breadcrumb did not abbreviate its parent") }
            try await capture(window, path: directory + "/\(name).png")
        }
        conversation.draft = "Keep this subagent draft."
        await navigation.refresh(project: alternateScope)
        try await Task.sleep(for: .milliseconds(150))
        guard let parentButton = descendants(breadcrumbContent).compactMap({ $0 as? NSButton }).first(where: { $0.accessibilityIdentifier() == "breadcrumb-parent" }) else { throw CodeError(message: "Parent breadcrumb action is unavailable") }
        parentButton.performClick(nil)
        try await Task.sleep(for: .milliseconds(250))
        guard conversation.thread?.id == "core-0", navigation.selectedProject?.id == alternateScope.id else { throw CodeError(message: "Parent breadcrumb did not open the parent while preserving sidebar scope") }
        let createFromBreadcrumb = conversation.actions.newThread
        defer { conversation.actions.newThread = createFromBreadcrumb }
        var requestedProjects: [String] = []
        conversation.actions.newThread = { projectID in requestedProjects.append(projectID); return "core-1" }
        guard let projectButton = descendants(breadcrumbContent).compactMap({ $0 as? NSButton }).first(where: { $0.accessibilityIdentifier() == "breadcrumb-project" }) else { throw CodeError(message: "Project breadcrumb action is unavailable") }
        projectButton.performClick(nil)
        try await Task.sleep(for: .milliseconds(250))
        guard requestedProjects == ["core"], conversation.thread?.id == "core-1", navigation.selectedProject?.id == alternateScope.id else { throw CodeError(message: "Project breadcrumb created in the sidebar filter instead of the conversation project") }
        conversation.actions.newThread = createFromBreadcrumb
        try await store.write(["threads": [["id": "child", "projectId": "core", "title": childTitle, "provider": "claude"]]])
        navigation.selectedThreadID = "child"; await conversation.open("child")
        guard conversation.draft == "Keep this subagent draft." else { throw CodeError(message: "Breadcrumb navigation lost the subagent draft") }
        conversation.draft = childDraft
        await navigation.refresh(projects: breadcrumbScope)
        window.setFrame(breadcrumbFrame, display: true); window.appearance = NSAppearance(named: .darkAqua)
        try await Task.sleep(for: .milliseconds(150))
        guard abs(window.frame.width - breadcrumbFrame.width) <= 1, abs(window.frame.height - breadcrumbFrame.height) <= 1,
              conversation.thread?.id == "child", conversation.thread?.title == childTitle, conversation.draft == childDraft,
              navigation.selectedThreadID == "child", navigation.selectedProjectIDs == Set(breadcrumbScope.map(\.id)),
              let restoredParent = descendants(breadcrumbContent).compactMap({ $0 as? NSButton }).first(where: { $0.accessibilityIdentifier() == "breadcrumb-parent" }),
              descendants(restoredParent).compactMap({ $0 as? NSTextField }).contains(where: { $0.stringValue == conversation.parentTitle }) else { throw CodeError(message: "Breadcrumb checks did not restore the expanded parent or original fixture state") }
        try await captureHistoryScreenshots(directory, window: window, store: store, navigation: navigation, conversation: conversation)
        guard let content = window.contentView,
              let searchField = descendants(content).compactMap({ $0 as? NSTextField }).first(where: { $0.accessibilityIdentifier() == "sidebar-search" }),
              let results = descendants(content).compactMap({ $0 as? NSTableView }).first(where: { $0.accessibilityIdentifier() == "sidebar-search-results" }) else { throw CodeError(message: "Sidebar search selection fixture is unavailable") }
        window.makeFirstResponder(searchField)
        guard results.numberOfRows == 81, results.selectedRow == 0,
              (results.view(atColumn: 0, row: 0, makeIfNecessary: false) as? NSTableCellView)?.textField?.stringValue == "Performance review" else { throw CodeError(message: "A thread ID collided with the sidebar pagination row") }
        for (theme, appearance) in [("dark", NSAppearance.Name.darkAqua), ("light", .aqua)] {
            window.appearance = NSAppearance(named: appearance)
            try await Task.sleep(for: .milliseconds(200))
            try await capture(window, path: directory + "/native-sidebar-search-target-\(theme).png")
        }
        guard let openResult = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: window.windowNumber, context: nil, characters: "\r", charactersIgnoringModifiers: "\r", isARepeat: false, keyCode: 36) else { throw CodeError(message: "Could not open the sidebar search result") }
        window.sendEvent(openResult); try await Task.sleep(for: .milliseconds(250))
        guard conversation.thread?.id == "__more__", navigation.search.isEmpty else { throw CodeError(message: "Return did not open the selected sidebar result") }
        guard let outline = descendants(content).compactMap({ $0 as? NSOutlineView }).first,
              let selected = outline.item(atRow: outline.selectedRow) as? ThreadNode, selected.thread.id == "__more__",
              let parent = outline.parent(forItem: selected) as? ProjectGroup, outline.isItemExpanded(parent),
              outline.visibleRect.contains(outline.rect(ofRow: outline.selectedRow)) else { throw CodeError(message: "The opened chat was not revealed in its project") }
        for (theme, appearance) in [("dark", NSAppearance.Name.darkAqua), ("light", .aqua)] {
            window.appearance = NSAppearance(named: appearance)
            try await Task.sleep(for: .milliseconds(200))
            try await capture(window, path: directory + "/native-sidebar-search-opened-\(theme).png")
        }
        conversation.draft = "Keep this draft"
        try await Task.sleep(for: .milliseconds(150))
        guard let typingComposer = descendants(content).compactMap({ $0 as? NSTextView }).first(where: { $0.accessibilityIdentifier() == "message-composer" }),
              let typingReply = descendants(content).compactMap({ $0 as? NSTextView }).first(where: { !$0.isEditable && $0.string.hasPrefix("Keep long conversations comfortable") }) else { throw CodeError(message: "Typing handoff fixture is unavailable") }
        typingComposer.setSelectedRange(NSRange(location: 0, length: 4))
        guard window.makeFirstResponder(typingReply) else { throw CodeError(message: "Could not focus the reply") }
        typingReply.setSelectedRange(NSRange(location: 0, length: 44))
        for (theme, appearance) in [("dark", NSAppearance.Name.darkAqua), ("light", .aqua)] {
            window.appearance = NSAppearance(named: appearance)
            try await Task.sleep(for: .milliseconds(150))
            try await capture(window, path: directory + "/native-composer-typing-before-\(theme).png")
        }
        guard let typeReply = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: .shift, timestamp: 0, windowNumber: window.windowNumber, context: nil, characters: "!", charactersIgnoringModifiers: "1", isARepeat: false, keyCode: 18) else { throw CodeError(message: "Could not type from the reply") }
        window.sendEvent(typeReply)
        try await Task.sleep(for: .milliseconds(150))
        guard window.firstResponder === typingComposer, conversation.draft == "Keep this draft!",
              typingComposer.selectedRange() == NSRange(location: 16, length: 0) else { throw CodeError(message: "Typing from a reply did not append to the draft") }
        for (theme, appearance) in [("dark", NSAppearance.Name.darkAqua), ("light", .aqua)] {
            window.appearance = NSAppearance(named: appearance)
            try await Task.sleep(for: .milliseconds(150))
            try await capture(window, path: directory + "/native-composer-typing-after-\(theme).png")
        }
        let clipboard = NSPasteboard.general
        let clipboardItems = clipboard.pasteboardItems ?? []
        guard !clipboardItems.isEmpty || (clipboard.types ?? []).isEmpty else { throw CodeError(message: "Could not preserve clipboard items") }
        let savedClipboard = try clipboardItems.map { item in
            let copy = NSPasteboardItem()
            for type in item.types {
                guard let data = item.data(forType: type) else { throw CodeError(message: "Could not preserve clipboard data") }
                copy.setData(data, forType: type)
            }
            return copy
        }
        var clipboardChange = clipboard.changeCount
        defer {
            if clipboard.changeCount == clipboardChange { clipboard.clearContents(); if !savedClipboard.isEmpty { clipboard.writeObjects(savedClipboard) } }
        }
        conversation.draft = "Keep this draft."
        try await Task.sleep(for: .milliseconds(150))
        typingComposer.setSelectedRange(NSRange(location: 0, length: 4))
        window.makeKeyAndOrderFront(nil); window.makeFirstResponder(typingReply)
        typingReply.setSelectedRange(NSRange(location: 0, length: 44))
        for (theme, appearance) in [("dark", NSAppearance.Name.darkAqua), ("light", .aqua)] {
            window.appearance = NSAppearance(named: appearance)
            try await Task.sleep(for: .milliseconds(150))
            try await capture(window, path: directory + "/native-composer-paste-before-\(theme).png")
        }
        clipboard.clearContents(); clipboard.setString("\n\nThe next detail matters.", forType: .string); clipboardChange = clipboard.changeCount
        guard let pasteEvent = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: .command, timestamp: 0, windowNumber: window.windowNumber, context: nil, characters: "v", charactersIgnoringModifiers: "v", isARepeat: false, keyCode: 9),
              NSApp.mainMenu?.performKeyEquivalent(with: pasteEvent) == true else { throw CodeError(message: "Cmd+V did not reach the native Paste action") }
        try await Task.sleep(for: .milliseconds(150))
        guard window.firstResponder === typingComposer, conversation.draft == "Keep this draft.\n\nThe next detail matters." else { throw CodeError(message: "Cmd+V did not append the clipboard text") }
        for (theme, appearance) in [("dark", NSAppearance.Name.darkAqua), ("light", .aqua)] {
            window.appearance = NSAppearance(named: appearance)
            try await Task.sleep(for: .milliseconds(150))
            try await capture(window, path: directory + "/native-composer-paste-after-\(theme).png")
        }
        clipboard.clearContents(); clipboard.setString("\nPasted from Edit → Paste.", forType: .string); clipboardChange = clipboard.changeCount
        guard let transcript = descendants(content).compactMap({ $0 as? NSTableView }).first(where: { $0.accessibilityIdentifier() == "conversation-transcript" }),
              let editMenu = NSApp.mainMenu?.items.compactMap(\.submenu).first(where: { $0.title == "Edit" }),
              let pasteIndex = editMenu.items.firstIndex(where: { $0.action == Selector("paste:") }) else { throw CodeError(message: "Native Edit menu is unavailable") }
        window.makeFirstResponder(transcript); editMenu.update()
        guard editMenu.item(at: pasteIndex)?.isEnabled == true else { throw CodeError(message: "Paste remained disabled for the transcript") }
        editMenu.performActionForItem(at: pasteIndex)
        try await Task.sleep(for: .milliseconds(150))
        guard window.firstResponder === typingComposer, conversation.draft.hasSuffix("\nPasted from Edit → Paste.") else { throw CodeError(message: "Edit menu Paste did not append to the draft") }
        try await verifyComposerEditMenu(window, conversation: conversation)
        guard let refreshIndex = navigation.groups.firstIndex(where: { $0.project.id == "poe" }), refreshIndex >= 6 else { throw CodeError(message: "Refresh fixture must be beyond the initial project prefetch") }
        let refreshProject = navigation.groups[refreshIndex]
        if !refreshProject.loaded { await navigation.load(refreshProject) }
        for group in navigation.groups { outline.collapseItem(group) }
        outline.expandItem(refreshProject)
        await conversation.open("poe-0"); navigation.selectedThreadID = "poe-0"
        try await Task.sleep(for: .milliseconds(150))
        guard let refreshThread = refreshProject.threads.first(where: { $0.thread.id == "poe-0" }),
              let sidebarScroll = outline.enclosingScrollView else { throw CodeError(message: "Expanded refresh fixture has no conversation") }
        window.makeFirstResponder(outline)
        outline.selectRowIndexes(IndexSet(integer: outline.row(forItem: refreshThread)), byExtendingSelection: false)
        sidebarScroll.contentView.scroll(to: NSPoint(x: 0, y: max(0, outline.rect(ofRow: outline.row(forItem: refreshProject)).minY - 20)))
        sidebarScroll.reflectScrolledClipView(sidebarScroll.contentView)
        for (theme, appearance) in [("dark", NSAppearance.Name.darkAqua), ("light", .aqua)] {
            window.appearance = NSAppearance(named: appearance)
            try await Task.sleep(for: .milliseconds(150))
            try await capture(window, path: directory + "/native-sidebar-refresh-before-\(theme).png")
        }
        try await store.write(["threads": [
            ["id": "poe-refresh", "projectId": "poe", "title": "Input refinements", "provider": "claude", "status": "waiting", "updatedAt": 1001],
            ["id": "poe-1", "projectId": "poe", "title": "Keyboard focus verified", "provider": "claude", "status": "running", "updatedAt": 1000],
        ]])
        await navigation.refresh()
        try await Task.sleep(for: .milliseconds(150))
        guard let refreshedProject = navigation.groups.first(where: { $0.project.id == "poe" }), refreshedProject.loaded,
              refreshedProject.threads.first?.thread.id == "poe-refresh", outline.isItemExpanded(refreshedProject),
              refreshedProject.threads.first(where: { $0.thread.id == "poe-1" })?.thread.title == "Keyboard focus verified",
              (outline.item(atRow: outline.selectedRow) as? ThreadNode)?.thread.id == "poe-0" else { throw CodeError(message: "Refresh lost the expanded project or its current rows") }
        for (theme, appearance) in [("dark", NSAppearance.Name.darkAqua), ("light", .aqua)] {
            window.appearance = NSAppearance(named: appearance)
            try await Task.sleep(for: .milliseconds(150))
            try await capture(window, path: directory + "/native-sidebar-refresh-after-\(theme).png")
        }
        try await store.write(["threads": [["id": "archive-150", "projectId": "core", "title": "Archive review", "provider": "codex", "status": "running", "updatedAt": -150]], "messages": [["threadId": "archive-150", "id": "review", "kind": "assistant", "text": "Review the remaining input details and keep the conversation easy to resume."]]])
        await navigation.refresh()
        let archivePage: Page<ThreadSummary> = try await store.call(["op": "threads", "projectId": "core", "limit": 80])
        guard archivePage.items.count == 80, !archivePage.items.contains(where: { $0.id == "archive-150" }) else { throw CodeError(message: "Retained row fixture must start beyond the first conversation page") }
        navigation.search = "Archive review"; await navigation.searchThreads()
        try await Task.sleep(for: .milliseconds(250))
        guard let archiveSearch = descendants(content).compactMap({ $0 as? NSTextField }).first(where: { $0.accessibilityIdentifier() == "sidebar-search" }),
              let archiveResults = descendants(content).compactMap({ $0 as? NSTableView }).first(where: { $0.accessibilityIdentifier() == "sidebar-search-results" }),
              archiveResults.numberOfRows == 1,
              (archiveResults.view(atColumn: 0, row: 0, makeIfNecessary: false) as? NSTableCellView)?.textField?.stringValue == "Archive review" else { throw CodeError(message: "Retained row search fixture is unavailable") }
        window.makeFirstResponder(archiveSearch); window.sendEvent(openResult)
        try await Task.sleep(for: .milliseconds(250))
        guard conversation.thread?.id == "archive-150", navigation.search.isEmpty,
              let retained = outline.item(atRow: outline.selectedRow) as? ThreadNode, retained.thread.id == "archive-150",
              let retainedProject = outline.parent(forItem: retained) as? ProjectGroup, retainedProject.project.id == "core",
              retainedProject.threads.count == 80, !retainedProject.threads.contains(where: { $0.thread.id == "archive-150" }),
              retained.thread.title == "Archive review", retained.thread.status == "running",
              outline.isItemExpanded(retainedProject), outline.visibleRect.insetBy(dx: 0, dy: -1 / window.backingScaleFactor).contains(outline.rect(ofRow: outline.selectedRow)) else { throw CodeError(message: "Search did not reveal the older active conversation outside its first page") }
        for (theme, appearance) in [("dark", NSAppearance.Name.darkAqua), ("light", .aqua)] {
            window.appearance = NSAppearance(named: appearance)
            try await Task.sleep(for: .milliseconds(150))
            try await capture(window, path: directory + "/native-sidebar-retained-refresh-before-\(theme).png")
        }
        let retainedOrigin = sidebarScroll.contentView.bounds.origin
        let retainedOffset = outline.rect(ofRow: outline.selectedRow).minY - retainedOrigin.y
        try await store.write(["threads": [["id": "archive-150", "projectId": "core", "title": "Archive review ready", "provider": "codex", "status": "waiting", "updatedAt": -150]]])
        await conversation.refreshLatest(); await navigation.refresh()
        try await Task.sleep(for: .milliseconds(150))
        let refreshedArchivePage: Page<ThreadSummary> = try await store.call(["op": "threads", "projectId": "core", "limit": 80])
        guard refreshedArchivePage.items.map(\.id) == archivePage.items.map(\.id),
              navigation.selectedThreadID == "archive-150",
              let refreshed = outline.item(atRow: outline.selectedRow) as? ThreadNode, refreshed.thread.id == "archive-150",
              refreshed.thread.title == "Archive review ready", refreshed.thread.status == "waiting", refreshed.thread.updatedAt == -150,
              let refreshedGroup = outline.parent(forItem: refreshed) as? ProjectGroup, outline.isItemExpanded(refreshedGroup),
              refreshedGroup.threads.count == 80, !refreshedGroup.threads.contains(where: { $0.thread.id == "archive-150" }),
              let refreshedCell = outline.view(atColumn: 0, row: outline.selectedRow, makeIfNecessary: false) as? NSTableCellView,
              refreshedCell.textField?.stringValue == "Archive review ready", refreshedCell.accessibilityLabel() == "Archive review ready, waiting",
              abs(outline.rect(ofRow: outline.selectedRow).minY - sidebarScroll.contentView.bounds.minY - retainedOffset) <= 1,
              outline.visibleRect.insetBy(dx: 0, dy: -1 / window.backingScaleFactor).contains(outline.rect(ofRow: outline.selectedRow)) else { throw CodeError(message: "Full refresh did not update the retained row in place") }
        for (theme, appearance) in [("dark", NSAppearance.Name.darkAqua), ("light", .aqua)] {
            window.appearance = NSAppearance(named: appearance)
            try await Task.sleep(for: .milliseconds(150))
            try await capture(window, path: directory + "/native-sidebar-retained-refresh-after-\(theme).png")
        }
        let statusFixtures = [
            ("poe-0", "Composer", "running"), ("poe-refresh", "Input polish", "waiting"),
            ("poe-queued", "Next reply", "queued"), ("poe-starting", "Preparing", "starting"),
            ("poe-1", "Focus check", "failed"), ("poe-2", "Scroll recovery", "completed"),
            ("poe-idle", "Saved draft", "idle"),
        ]
        try await store.write(["threads": statusFixtures.enumerated().map { index, fixture in
            ["id": fixture.0, "projectId": "poe", "title": fixture.1, "provider": "codex", "status": fixture.2, "updatedAt": 2000 - index,
             "goal": fixture.2 == "waiting" ? ["objective": "Input review", "status": "active"] : NSNull()] as [String: Any]
        }])
        await navigation.refresh()
        navigation.selectedThreadID = "poe-0"; await conversation.open("poe-0")
        try await Task.sleep(for: .milliseconds(150))
        guard let statusProject = navigation.groups.first(where: { $0.project.id == "poe" }),
              let split = descendants(content).compactMap({ $0 as? NSSplitView }).first else { throw CodeError(message: "Sidebar status fixture is unavailable") }
        for group in navigation.groups { outline.collapseItem(group) }
        outline.expandItem(statusProject)
        sidebarScroll.contentView.scroll(to: NSPoint(x: 0, y: max(0, outline.rect(ofRow: outline.row(forItem: statusProject)).minY - 12)))
        sidebarScroll.reflectScrolledClipView(sidebarScroll.contentView)
        let normalSidebarWidth = split.arrangedSubviews[0].frame.width
        func verifyStatusRows(_ states: [String: String]) throws {
            guard let group = navigation.groups.first(where: { $0.project.id == "poe" }), outline.isItemExpanded(group),
                  outline.visibleRect.insetBy(dx: 0, dy: -1 / window.backingScaleFactor).contains(outline.rect(ofRow: outline.row(forItem: group))) else { throw CodeError(message: "Status project header is not visible") }
            let tolerance = 1 / window.backingScaleFactor
            for (id, state) in states {
                guard let node = group.threads.first(where: { $0.thread.id == id }), node.thread.status == state,
                      let cell = outline.view(atColumn: 0, row: outline.row(forItem: node), makeIfNecessary: false) as? NSTableCellView,
                      let title = cell.textField else { throw CodeError(message: "Status fixture row is not rendered") }
                let children = descendants(cell)
                let badge = children.compactMap { $0 as? NSTextField }.first { $0.accessibilityIdentifier() == "sidebar-thread-status" }
                let icon = children.first { $0.accessibilityIdentifier() == "sidebar-thread-status-icon" }
                let expected = state == "waiting" ? "Waiting" : state == "failed" ? "Failed" : ["queued", "starting", "running"].contains(state) ? "Working" : nil
                let titleRect = title.convert(title.bounds, to: cell), bounds = cell.bounds.insetBy(dx: -tolerance, dy: -tolerance)
                guard bounds.contains(titleRect), title.bounds.width + tolerance >= title.intrinsicContentSize.width else { throw CodeError(message: "Sidebar status clips the fixture title") }
                if let expected {
                    guard let badge, let icon, !badge.isHiddenOrHasHiddenAncestor, !icon.isHiddenOrHasHiddenAncestor,
                          badge.stringValue == expected, badge.bounds.width + tolerance >= badge.intrinsicContentSize.width,
                          abs(icon.bounds.width - 12) <= tolerance, abs(icon.bounds.height - 12) <= tolerance else { throw CodeError(message: "Sidebar status text or 12-point icon is incorrect") }
                    let badgeRect = badge.convert(badge.bounds, to: cell), iconRect = icon.convert(icon.bounds, to: cell)
                    guard bounds.contains(badgeRect), bounds.contains(iconRect), titleRect.maxX <= min(badgeRect.minX, iconRect.minX) + tolerance,
                          iconRect.maxX <= badgeRect.minX + tolerance else { throw CodeError(message: "Sidebar title and status overlap or clip") }
                } else if badge?.isHiddenOrHasHiddenAncestor == false || icon?.isHiddenOrHasHiddenAncestor == false {
                    throw CodeError(message: "An inactive conversation retained its previous status badge")
                }
            }
        }
        let expectedStatuses = Dictionary(uniqueKeysWithValues: statusFixtures.map { ($0.0, $0.2) })
        for width: CGFloat in [230, 330] {
            split.setPosition(width, ofDividerAt: 0)
            try await Task.sleep(for: .milliseconds(150)); content.layoutSubtreeIfNeeded(); window.displayIfNeeded()
            guard abs(split.arrangedSubviews[0].frame.width - width) <= 1 else { throw CodeError(message: "Sidebar width fixture did not resize") }
            try verifyStatusRows(expectedStatuses)
        }
        split.setPosition(normalSidebarWidth, ofDividerAt: 0)
        try await store.write(["threads": [["id": "poe-1", "projectId": "poe", "title": "Focus check", "provider": "codex", "status": "completed"]]])
        await navigation.refresh(); try await Task.sleep(for: .milliseconds(150))
        var completedStatuses = expectedStatuses; completedStatuses["poe-1"] = "completed"
        try verifyStatusRows(completedStatuses)
        try await store.write(["threads": [["id": "poe-1", "projectId": "poe", "title": "Focus check", "provider": "codex", "status": "failed"]]])
        await navigation.refresh(); try await Task.sleep(for: .milliseconds(150))
        try verifyStatusRows(expectedStatuses)
        for (theme, appearance) in [("dark", NSAppearance.Name.darkAqua), ("light", .aqua)] {
            window.appearance = NSAppearance(named: appearance)
            try await Task.sleep(for: .milliseconds(150))
            try await capture(window, path: directory + "/native-sidebar-status-\(theme).png")
        }
    }

    func captureHistoryScreenshots(_ directory: String, window: NSWindow, store: HistoryStore, navigation: NavigationModel, conversation: ConversationModel) async throws {
        try await store.write(["threads": [["id": "history", "projectId": "core", "title": "Long-running session", "provider": "codex", "status": "running", "updatedAt": 200]], "messages": (0..<240).map { ["threadId": "history", "id": "history-\($0)", "kind": $0 % 4 == 0 ? "user" : "assistant", "text": $0 % 4 == 0 ? "Continue the native performance work." : "Checkpoint \($0): the history stays indexed in Rust. The native transcript retains a bounded window while older messages remain available."] }])
        await navigation.refresh(); navigation.selectedThreadID = "history"; await conversation.open("history")
        await conversation.page(older: true); await conversation.page(older: true)
        try await store.write(["threads": [
            ["id": "history", "projectId": "core", "title": "Long-running session", "provider": "codex", "status": "completed", "updatedAt": 200, "goal": ["objective": "Keep a multi-week session responsive.", "status": "complete"]],
            ["id": "history-child", "projectId": "core", "parentId": "history", "title": "Check history recovery", "provider": "claude", "status": "completed"],
        ], "messages": [["threadId": "history", "id": "history-new", "kind": "assistant", "text": "The latest pass is complete. Your earlier reading position stays in place."]]])
        await conversation.refreshLatest(); await navigation.refresh()
        try await Task.sleep(for: .milliseconds(400))
        try await capture(window, path: directory + "/native-older-history.png")
        try await store.write(["threads": (0..<200).map { ["id": "archive-\($0)", "projectId": "core", "title": "Session \($0 + 1) · Performance checks", "provider": $0 % 2 == 0 ? "codex" : "claude", "status": "completed", "updatedAt": -$0] as [String: Any] }])
        let project = navigation.groups.first { $0.project.id == "core" }?.project
        await navigation.refresh(project: project)
        try await Task.sleep(for: .milliseconds(200))
        if let content = window.contentView {
            let outline = descendants(content).compactMap { $0 as? NSOutlineView }.first
            if let outline { outline.scrollRowToVisible(outline.numberOfRows - 1) }
        }
        try await Task.sleep(for: .milliseconds(200))
        try await capture(window, path: directory + "/native-sidebar-paging.png")
        navigation.search = "Performance"; await navigation.searchThreads()
        try await Task.sleep(for: .milliseconds(200))
        if let content = window.contentView,
           let results = descendants(content).compactMap({ $0 as? NSTableView }).first(where: { $0.accessibilityIdentifier() == "sidebar-search-results" }) {
            results.scrollRowToVisible(results.numberOfRows - 1)
        }
        try await Task.sleep(for: .milliseconds(200))
        try await capture(window, path: directory + "/native-sidebar-search-paging.png")
        navigation.search = ""
        try await store.write(["projects": (0..<200).map { ["id": "catalog-\($0)", "title": String(format: "Workspace %03d", $0), "path": "~/Workspace/catalog-\($0)", "environment": "Local"] }])
        struct ProjectLookup: Decodable { let project: Project? }
        let selected: ProjectLookup = try await store.call(["op": "project", "id": "catalog-199"])
        guard let currentProject = selected.project else { throw CodeError(message: "Fixture project is unavailable") }
        await navigation.refresh(project: currentProject)
        var selector = try await openProjectSelector(window)
        try await captureSelector(selector, directory: directory, name: "native-project-selector-current")
        guard let scrollerContent = selector.contentView,
              let scrollerRows = descendants(scrollerContent).compactMap({ $0 as? NSTableView }).first(where: { $0.accessibilityIdentifier() == "project-selector-rows" }),
              let projectScroll = scrollerRows.enclosingScrollView, let projectBar = projectScroll.verticalScroller,
              scrollerRows.numberOfRows >= 80, scrollerRows.bounds.height > projectScroll.contentView.bounds.height else { throw CodeError(message: "Project scrollbar fixture must contain a long catalog") }
        let projectScrollOrigin = projectScroll.contentView.bounds.origin, projectScrollSelection = scrollerRows.selectedRow
        let projectScrollerAppearance = window.appearance
        for (name, appearance) in [("native-scroller-project", NSAppearance.Name.darkAqua), ("native-scroller-project-light", .aqua)] {
            window.appearance = NSAppearance(named: appearance)
            projectScroll.flashScrollers(); try await Task.sleep(for: .milliseconds(100))
            scrollerContent.layoutSubtreeIfNeeded(); selector.displayIfNeeded()
            let track = projectBar.convert(projectBar.rect(for: .knobSlot), to: projectScroll)
            let clip = projectScroll.contentView.frame, tolerance = 1 / selector.backingScaleFactor
            guard projectScroll.scrollerStyle == .overlay, abs(projectBar.rect(for: .knob).width - 6) <= tolerance,
                  abs(clip.width - projectScroll.bounds.width) <= tolerance,
                  abs(projectScroll.bounds.maxX - track.maxX - 1) <= tolerance,
                  abs(track.minY - clip.minY - 4) <= tolerance, abs(clip.maxY - track.maxY - 4) <= tolerance else { throw CodeError(message: "Project scrollbar did not overlay the full-width list with its expected track insets") }
            try await capture(selector, path: directory + "/\(name).png")
        }
        window.appearance = projectScrollerAppearance
        guard scrollerRows.selectedRow == projectScrollSelection, projectScroll.contentView.bounds.origin == projectScrollOrigin else { throw CodeError(message: "Flashing the project scrollbar moved its catalog") }
        try await verifyScrollerPointer(selector, rows: scrollerRows)
        guard let up = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: selector.windowNumber, context: nil, characters: "\u{f700}", charactersIgnoringModifiers: "\u{f700}", isARepeat: false, keyCode: 126) else { throw CodeError(message: "Could not navigate project picker") }
        selector.sendEvent(up); try await Task.sleep(for: .milliseconds(150))
        try await captureSelector(selector, directory: directory, name: "native-project-selector-badge")
        try await closeProjectSelector(selector)
        window.appearance = NSAppearance(named: .aqua)
        selector = try await openProjectSelector(window)
        guard let lightUp = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: selector.windowNumber, context: nil, characters: "\u{f700}", charactersIgnoringModifiers: "\u{f700}", isARepeat: false, keyCode: 126) else { throw CodeError(message: "Could not navigate project picker") }
        selector.sendEvent(lightUp); try await Task.sleep(for: .milliseconds(150)); try await captureSelector(selector, directory: directory, name: "native-project-selector-badge-light")
        try await closeProjectSelector(selector)
        window.appearance = NSAppearance(named: .darkAqua)
        selector = try await openProjectSelector(window)
        for _ in 0..<82 {
            guard let down = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: selector.windowNumber, context: nil, characters: "\u{f701}", charactersIgnoringModifiers: "\u{f701}", isARepeat: false, keyCode: 125) else { throw CodeError(message: "Could not navigate project picker") }
            selector.sendEvent(down)
        }
        try await Task.sleep(for: .milliseconds(200))
        try await captureSelector(selector, directory: directory, name: "native-project-selector-more")
        guard let enter = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: selector.windowNumber, context: nil, characters: "\r", charactersIgnoringModifiers: "\r", isARepeat: false, keyCode: 36) else { throw CodeError(message: "Could not page project picker") }
        selector.sendEvent(enter)
        try await Task.sleep(for: .milliseconds(300))
        try await captureSelector(selector, directory: directory, name: "native-project-selector-next-page"); try await closeProjectSelector(selector)
        try await store.write(["messages": [["threadId": "core-0", "id": "u", "kind": "user", "text": "Looks good. Keep going."]]])
        await navigation.refresh(); navigation.selectedThreadID = "core-0"; await conversation.open("core-0")
        window.makeKeyAndOrderFront(nil)
        try await Task.sleep(for: .milliseconds(300))
        try await capture(window, path: directory + "/native-short-user-message.png")
        try await store.write(["messages": [["threadId": "core-0", "id": "b", "kind": "assistant", "text": "# A readable workspace\n\nKeep **important details** clear, with comfortable line spacing and `inline code`.\n\n## Pick up where you left off\n\n- Choose a project from the sidebar.\n- Press **⌘K** to find a conversation.\n\n### A small example\n\n```swift\nlet greeting = \"Hello 🦀\"\n\nprint(greeting)\n```\n\n#### Ready for the next step\n\nYour conversation stays available when you return."]]])
        await conversation.refreshLatest()
        for (name, appearance) in [("native-transcript-type-dark", NSAppearance.Name.darkAqua), ("native-transcript-type-light", .aqua)] {
            window.appearance = NSAppearance(named: appearance)
            try await Task.sleep(for: .milliseconds(300))
            try await capture(window, path: directory + "/\(name).png")
        }
        let longReply = (1...90).map { "Checkpoint \($0): keep long conversations responsive." }.joined(separator: "\n") + "\n\nThe latest reply stays visible while you write."
        try await store.write(["messages": [["threadId": "core-0", "id": "b", "kind": "assistant", "text": longReply]]])
        conversation.draft = ""; await conversation.open("core-0")
        for expanded in [false, true] {
            conversation.draft = expanded ? (1...10).map { "Review the next detail in project navigation (\($0))." }.joined(separator: "\n") : ""
            for (theme, appearance) in [("dark", NSAppearance.Name.darkAqua), ("light", .aqua)] {
                window.appearance = NSAppearance(named: appearance)
                try await Task.sleep(for: .milliseconds(300))
                try await capture(window, path: directory + "/native-transcript-follow-\(expanded ? "expanded" : "compact")-\(theme).png")
            }
        }
        conversation.draft = "Keep this draft while reading earlier replies."
        try await Task.sleep(for: .milliseconds(200))
        guard let content = window.contentView,
              let editor = descendants(content).compactMap({ $0 as? NSTextView }).first(where: { $0.accessibilityIdentifier() == "message-composer" }),
              let transcript = descendants(content).compactMap({ $0 as? NSTableView }).first(where: { $0.accessibilityIdentifier() == "conversation-transcript" })?.enclosingScrollView,
              let pageUp = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: window.windowNumber, context: nil, characters: "\u{f72c}", charactersIgnoringModifiers: "\u{f72c}", isARepeat: false, keyCode: 116),
              let pageDown = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: window.windowNumber, context: nil, characters: "\u{f72d}", charactersIgnoringModifiers: "\u{f72d}", isARepeat: false, keyCode: 121),
              let releaseUp = NSEvent.keyEvent(with: .keyUp, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: window.windowNumber, context: nil, characters: "\u{f72c}", charactersIgnoringModifiers: "\u{f72c}", isARepeat: false, keyCode: 116),
              let releaseDown = NSEvent.keyEvent(with: .keyUp, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: window.windowNumber, context: nil, characters: "\u{f72d}", charactersIgnoringModifiers: "\u{f72d}", isARepeat: false, keyCode: 121) else { throw CodeError(message: "Page scrolling fixture is unavailable") }
        window.makeFirstResponder(editor)
        let selection = NSRange(location: 10, length: 5)
        editor.setSelectedRange(selection)
        for (theme, appearance) in [("dark", NSAppearance.Name.darkAqua), ("light", .aqua)] {
            window.appearance = NSAppearance(named: appearance)
            try await Task.sleep(for: .milliseconds(200))
            let latest = transcript.contentView.bounds.minY
            try await capture(window, path: directory + "/native-composer-page-latest-\(theme).png")
            window.sendEvent(pageUp); window.sendEvent(releaseUp)
            try await Task.sleep(for: .milliseconds(60))
            try await capture(window, path: directory + "/native-composer-page-moving-\(theme).png")
            try await Task.sleep(for: .milliseconds(140))
            guard transcript.contentView.bounds.minY < latest - 100, window.firstResponder === editor, editor.selectedRange() == selection else { throw CodeError(message: "PageUp did not preserve editing while reading earlier replies") }
            try await capture(window, path: directory + "/native-composer-page-earlier-\(theme).png")
            window.sendEvent(pageDown); window.sendEvent(releaseDown); try await Task.sleep(for: .milliseconds(200))
            guard abs(transcript.contentView.bounds.minY - latest) < 1, editor.selectedRange() == selection else { throw CodeError(message: "PageDown did not return to the latest reply") }
        }
        // Window activation needs the real application event loop, which XCTest does not run.
        try await store.write(["messages": [["threadId": "core-0", "id": "b", "kind": "assistant", "text": String(repeating: "Keep the conversation ready while reading earlier replies.\n\n", count: 120)]]])
        await conversation.open("core-0")
        window.makeKeyAndOrderFront(nil); window.makeFirstResponder(editor)
        try await Task.sleep(for: .milliseconds(250))
        guard window.isKeyWindow else { throw CodeError(message: "Native page motion check requires an active window") }
        window.sendEvent(pageUp); try await Task.sleep(for: .milliseconds(250))
        guard transcript.contentView.bounds.minY > 100,
              transcript.contentView.bounds.maxY < (transcript.documentView?.bounds.maxY ?? 0) - 100 else { throw CodeError(message: "Held page motion did not remain inside the transcript: viewport=\(transcript.contentView.bounds), document=\(String(describing: transcript.documentView?.bounds)), composerFocused=\(window.firstResponder === editor), editable=\(editor.isEditable), loading=\(conversation.loading)") }
        let other = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 300, height: 200), styleMask: [.titled], backing: .buffered, defer: false)
        other.isReleasedWhenClosed = false; other.makeKeyAndOrderFront(nil)
        guard other.isKeyWindow else { throw CodeError(message: "Native page motion check could not switch windows") }
        let stopped = transcript.contentView.bounds.minY
        try await Task.sleep(for: .milliseconds(250))
        guard abs(transcript.contentView.bounds.minY - stopped) < 1 else { throw CodeError(message: "Held page motion continued in an inactive window") }
        other.close(); window.makeKeyAndOrderFront(nil)
        try await Task.sleep(for: .milliseconds(250))
        guard abs(transcript.contentView.bounds.minY - stopped) < 1 else { throw CodeError(message: "An old held key resumed after returning to its window") }
        window.sendEvent(releaseUp)
        print("NATIVE_PAGE_WINDOW_DEACTIVATION passed")
        try await store.write(["messages": [["threadId": "core-0", "id": "b", "kind": "assistant", "text": longReply]]])
        await conversation.open("core-0")
        let monogramNames = ["नमस्ते", "Aↁz", "A৴z", "A𐄇z", "ᄀ ᅡ", "Café", "Design system"]
        try await store.write(["projects": monogramNames.enumerated().map { ["id": "monogram-\($0.offset)", "title": $0.element, "environment": "Icon typography"] }])
        await navigation.refresh()
        for (theme, appearance) in [("dark", NSAppearance.Name.darkAqua), ("light", .aqua)] {
            window.appearance = NSAppearance(named: appearance)
            selector = try await openProjectSelector(window)
            guard let search = selector.firstResponder as? NSTextView else { throw CodeError(message: "Project icon search did not receive focus") }
            search.insertText("Icon typography", replacementRange: NSRange(location: NSNotFound, length: 0))
            try await Task.sleep(for: .milliseconds(300))
            try await captureSelector(selector, directory: directory, name: "native-project-monograms-\(theme)")
            try await closeProjectSelector(selector)
        }
        try await store.write(["threads": [["id": "__more__", "projectId": "core", "title": "Performance review", "provider": "claude", "status": "completed", "updatedAt": 1000]], "messages": [["threadId": "__more__", "id": "reply", "kind": "assistant", "text": "Keep long conversations comfortable to read.\n\n- Find a session from the sidebar.\n- Return to the draft without losing your place.\n- Keep the interface responsive as history grows."]]])
        await navigation.refresh()
        navigation.search = "Performance"; await navigation.searchThreads()
        try await Task.sleep(for: .milliseconds(250))
    }

    func descendants(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap(descendants) }
    func verifyScrollerPointer(_ target: NSWindow, rows: NSTableView) async throws {
        guard let content = target.contentView, let scroll = rows.enclosingScrollView,
              let bar = scroll.verticalScroller, let search = target.firstResponder as? NSTextView,
              let screen = NSScreen.screens.first else { throw CodeError(message: "Native scrollbar pointer fixture is unavailable") }
        let origin = scroll.contentView.bounds.origin, selection = rows.selectedRowIndexes
        let pointer = NSEvent.mouseLocation, acceptsMovement = target.acceptsMouseMovedEvents
        func warp(_ point: NSPoint) {
            CGWarpMouseCursorPosition(CGPoint(x: point.x, y: screen.frame.maxY - point.y))
        }
        func event(_ type: NSEvent.EventType, _ point: NSPoint) throws -> NSEvent {
            guard let event = NSEvent.mouseEvent(with: type, location: point, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                windowNumber: target.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1) else { throw CodeError(message: "Could not create native scrollbar pointer event") }
            return event
        }
        defer {
            warp(pointer)
            target.acceptsMouseMovedEvents = acceptsMovement
            rows.selectRowIndexes(selection, byExtendingSelection: false)
            scroll.contentView.scroll(to: origin); scroll.reflectScrolledClipView(scroll.contentView)
        }
        NSApp.activate(ignoringOtherApps: true); target.makeKeyAndOrderFront(nil)
        for _ in 0..<40 {
            if NSApp.isActive && target.isKeyWindow { break }
            try await Task.sleep(for: .milliseconds(25))
            NSApp.activate(ignoringOtherApps: true); target.makeKeyAndOrderFront(nil)
        }
        guard NSApp.isActive, target.isKeyWindow else { throw CodeError(message: "Native scrollbar pointer fixture could not activate its popup") }
        target.acceptsMouseMovedEvents = true
        scroll.flashScrollers(); content.layoutSubtreeIfNeeded(); target.displayIfNeeded()
        let viewport = scroll.convert(NSPoint(x: 1, y: 1), to: nil)
        warp(target.convertPoint(toScreen: viewport)); NSApp.sendEvent(try event(.mouseMoved, viewport))
        try await Task.sleep(for: .milliseconds(100))
        let knob = bar.rect(for: .knob)
        let start = bar.convert(NSPoint(x: knob.midX, y: knob.midY), to: nil)
        warp(target.convertPoint(toScreen: start)); NSApp.sendEvent(try event(.mouseMoved, start))
        try await Task.sleep(for: .milliseconds(100))
        guard bar.testPart(start) == .knob,
              content.hitTest(content.superview?.convert(start, from: nil) ?? start) === bar else { throw CodeError(message: "Native pointer hover did not expose the scrollbar thumb to hit testing") }
        let dragSelection = rows.selectedRowIndexes, dragOrigin = scroll.contentView.bounds.origin
        let slot = bar.rect(for: .knobSlot)
        let destination = knob.midY < slot.midY ? slot.maxY - knob.height / 2 : slot.minY + knob.height / 2
        let end = bar.convert(NSPoint(x: knob.midX, y: destination), to: nil)
        NSApp.postEvent(try event(.leftMouseUp, end), atStart: true)
        NSApp.postEvent(try event(.leftMouseDragged, end), atStart: true)
        NSApp.sendEvent(try event(.leftMouseDown, start))
        if let release = NSApp.nextEvent(matching: .leftMouseUp, until: Date(), inMode: .default, dequeue: true) { NSApp.sendEvent(release) }
        try await Task.sleep(for: .milliseconds(100))
        guard abs(scroll.contentView.bounds.minY - dragOrigin.y) > 100,
              rows.selectedRowIndexes == dragSelection, target.firstResponder === search else { throw CodeError(message: "Native thumb dragging did not scroll while preserving selection and search focus") }
    }
    func accessibilityAttribute(_ object: NSObject, _ name: String) -> Any? {
        let selector = NSSelectorFromString(name)
        return object.responds(to: selector) ? object.perform(selector)?.takeUnretainedValue() : nil
    }
    func projectTrigger(_ value: Any) -> NSObject? {
        guard let element = value as? NSObject else { return nil }
        if accessibilityAttribute(element, "accessibilityIdentifier") as? String == "project-selector-trigger" { return element }
        return (accessibilityAttribute(element, "accessibilityChildren") as? [Any] ?? []).lazy.compactMap(projectTrigger).first
    }
    func openProjectSelector(_ window: NSWindow) async throws -> NSWindow {
        NSApp.activate(ignoringOtherApps: true)
        window.makeKeyAndOrderFront(nil)
        window.contentView?.layoutSubtreeIfNeeded(); window.displayIfNeeded()
        _ = projectTrigger(window)
        try await Task.sleep(for: .milliseconds(100))
        for _ in 0..<40 {
            if NSApp.isActive && window.isKeyWindow { break }
            NSApp.activate(ignoringOtherApps: true); window.makeKeyAndOrderFront(nil)
            try await Task.sleep(for: .milliseconds(25))
        }
        guard NSApp.isActive, window.isKeyWindow else { throw CodeError(message: "Project selector capture requires the active workspace window (app active: \(NSApp.isActive), workspace key: \(window.isKeyWindow))") }
        guard let trigger = projectTrigger(window) as? NSAccessibilityElementProtocol else { throw CodeError(message: "Project selector trigger is unavailable") }
        let frame = trigger.accessibilityFrame()
        let point = window.convertPoint(fromScreen: NSPoint(x: frame.midX, y: frame.midY))
        guard let down = NSEvent.mouseEvent(with: .leftMouseDown, location: point, modifierFlags: [], timestamp: 0, windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1),
              let up = NSEvent.mouseEvent(with: .leftMouseUp, location: point, modifierFlags: [], timestamp: 0, windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1) else { throw CodeError(message: "Could not click project selector") }
        NSApp.postEvent(up, atStart: true); NSApp.sendEvent(down)
        if let release = NSApp.nextEvent(matching: .leftMouseUp, until: Date(), inMode: .default, dequeue: true) { NSApp.sendEvent(release) }
        for _ in 0..<40 {
            if let popup = NSApp.windows.first(where: { candidate in
                candidate !== window && candidate.isVisible && candidate.contentView.map { content in
                    descendants(content).contains { ($0 as? NSTextField)?.accessibilityIdentifier() == "project-selector-search" }
                } == true
            }) {
                try await Task.sleep(for: .milliseconds(300))
                guard popup.isVisible, popup.isKeyWindow, popup.firstResponder is NSTextView else { throw CodeError(message: "Project selector lost focus while opening") }
                return popup
            }
            try await Task.sleep(for: .milliseconds(25))
        }
        throw CodeError(message: "Project selector popup did not appear (app active: \(NSApp.isActive), workspace key: \(window.isKeyWindow))")
    }
    func closeProjectSelector(_ popup: NSWindow) async throws {
        guard let escape = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: popup.windowNumber, context: nil, characters: "\u{1b}", charactersIgnoringModifiers: "\u{1b}", isARepeat: false, keyCode: 53) else { throw CodeError(message: "Could not close project selector") }
        popup.sendEvent(escape)
        try await Task.sleep(for: .milliseconds(150))
        guard !popup.isVisible else { throw CodeError(message: "Project selector did not close on Escape") }
    }
    func captureSelector(_ selector: NSWindow, directory: String, name: String) async throws {
        guard selector.isVisible, selector.isKeyWindow else { throw CodeError(message: "Project selector lost focus before \(name)") }
        try await capture(selector, path: directory + "/\(name).png")
    }

    func verifyModelPointer(_ directory: String) async throws {
        guard let screen = NSScreen.screens.first else { throw CodeError(message: "Model pointer check requires a screen") }
        let originalPointer = NSEvent.mouseLocation
        func warp(_ point: NSPoint) { CGWarpMouseCursorPosition(CGPoint(x: point.x, y: screen.frame.maxY - point.y)) }
        defer { warp(originalPointer); window?.makeKeyAndOrderFront(nil) }
        let models = (0..<50).map { ChatModel(id: "m\($0)", provider: "codex", title: String(format: "Model %02d", $0), efforts: []) }
        var selected: [String] = []
        let picker = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 360, height: 346), styleMask: [.titled], backing: .buffered, defer: false)
        picker.isReleasedWhenClosed = false; picker.acceptsMouseMovedEvents = true
        let host = NSHostingView(rootView: ModelPicker(models: models, selected: "m0") { selected.append($0.id) })
        picker.contentView = host; preparePreviewWindow(picker)
        picker.center(); picker.makeKeyAndOrderFront(nil); defer { picker.close() }
        NSApp.activate(ignoringOtherApps: true)
        for _ in 0..<40 {
            if NSApp.isActive && picker.isKeyWindow { break }
            try await Task.sleep(for: .milliseconds(25)); NSApp.activate(ignoringOtherApps: true); picker.makeKeyAndOrderFront(nil)
        }
        guard NSApp.isActive, picker.isKeyWindow else { throw CodeError(message: "Model pointer check requires an active picker") }
        func settle() async throws {
            try await Task.sleep(for: .milliseconds(150)); host.layoutSubtreeIfNeeded(); picker.displayIfNeeded()
        }
        func key(_ characters: String, code: UInt16) async throws {
            guard let event = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: picker.windowNumber, context: nil, characters: characters, charactersIgnoringModifiers: characters, isARepeat: false, keyCode: code) else { throw CodeError(message: "Could not create model navigation key") }
            picker.sendEvent(event); try await settle()
        }
        func move(_ point: NSPoint) async throws {
            warp(picker.convertPoint(toScreen: point))
            guard let event = NSEvent.mouseEvent(with: .mouseMoved, location: point, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: picker.windowNumber, context: nil, eventNumber: 0, clickCount: 0, pressure: 0) else { throw CodeError(message: "Could not move model pointer") }
            NSApp.sendEvent(event); try await settle()
        }
        try await settle()
        guard let editor = picker.firstResponder as? NSTextView else { throw CodeError(message: "Model pointer check needs search focus") }
        let middle = host.convert(NSPoint(x: host.bounds.midX, y: host.bounds.midY), to: nil)
        try await move(NSPoint(x: -20, y: -20)); try await move(middle)
        try await key("\r", code: 36)
        guard let hovered = selected.last, hovered != "m0" else { throw CodeError(message: "Model pointer check did not hover another visible model: \(String(describing: selected.last))") }
        let stationary = NSEvent.mouseLocation
        for (characters, code, expected) in [("\u{f72b}", UInt16(119), "m49"), ("\u{f729}", UInt16(115), "m0")] {
            try await key(characters, code: code)
            try await capture(picker, path: directory + "/native-model-pointer-\(code == 119 ? "end" : "home").png")
            try await key("\r", code: 36)
            guard NSEvent.mouseLocation == stationary, selected.last == expected, picker.firstResponder === editor else { throw CodeError(message: "Stationary model pointer changed keyboard target: expected=\(expected), actual=\(String(describing: selected.last)), pointerMoved=\(NSEvent.mouseLocation != stationary), focused=\(picker.firstResponder === editor)") }
        }
        try await move(NSPoint(x: middle.x + 2, y: middle.y)); try await key("\r", code: 36)
        guard selected.last != "m0", picker.firstResponder === editor, editor.string.isEmpty else { throw CodeError(message: "Model pointer did not take over after moving within its row") }
        print("NATIVE_MODEL_POINTER_HANDOFF passed")
    }
    func verifySubagentCommandSearch(_ directory: String) async throws {
        guard let window else { return }
        NSApp.accessibilitySetValue(true, forAttribute: .init(rawValue: "AXEnhancedUserInterface"))
        defer { NSApp.accessibilitySetValue(false, forAttribute: .init(rawValue: "AXEnhancedUserInterface")) }
        func descendants(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap(descendants) }
        func attribute(_ object: NSObject, _ name: String) -> Any? {
            let selector = NSSelectorFromString(name)
            return object.responds(to: selector) ? object.perform(selector)?.takeUnretainedValue() : nil
        }
        func find(_ value: Any) -> NSObject? {
            guard let element = value as? NSObject else { return nil }
            if attribute(element, "accessibilityRole") as? String == "AXButton", attribute(element, "accessibilityLabel") as? String == "All subagents…" { return element }
            return (attribute(element, "accessibilityChildren") as? [Any] ?? []).lazy.compactMap(find).first
        }
        try await Task.sleep(for: .milliseconds(250))
        guard let button = find(window) as? NSAccessibilityElementProtocol else { throw CodeError(message: "Subagent command check needs the All subagents button") }
        let frame = button.accessibilityFrame(), point = window.convertPoint(fromScreen: NSPoint(x: frame.midX, y: frame.midY))
        func mouse(_ type: NSEvent.EventType) throws -> NSEvent {
            guard let event = NSEvent.mouseEvent(with: type, location: point, modifierFlags: [], timestamp: 0, windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1) else { throw CodeError(message: "Could not click subagent picker") }
            return event
        }
        NSApp.postEvent(try mouse(.leftMouseUp), atStart: true); NSApp.sendEvent(try mouse(.leftMouseDown))
        if let up = NSApp.nextEvent(matching: .leftMouseUp, until: Date(), inMode: .default, dequeue: true) { NSApp.sendEvent(up) }
        try await Task.sleep(for: .milliseconds(250))
        guard let popup = NSApp.windows.first(where: { candidate in
            candidate !== window && candidate.isVisible && candidate.contentView.map { descendants($0).contains { $0.accessibilityIdentifier() == "subagent-search" } } == true
        }), NSApp.isActive, popup.isKeyWindow, let search = popup.firstResponder as? NSTextView else { throw CodeError(message: "Subagent command check needs an active popup with search focus") }
        try await capture(popup, path: directory + "/native-subagent-popover.png")
        search.insertText("Review", replacementRange: NSRange(location: 0, length: 0))
        try await Task.sleep(for: .milliseconds(200))
        guard let command = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: .command, timestamp: 0, windowNumber: popup.windowNumber, context: nil, characters: "k", charactersIgnoringModifiers: "k", isARepeat: false, keyCode: 40) else { throw CodeError(message: "Could not create subagent command shortcut") }
        NSApp.sendEvent(command)
        try await Task.sleep(for: .milliseconds(250))
        guard let palette = window.attachedSheet, !popup.isVisible else { throw CodeError(message: "Cmd+K from active subagent popup did not open command search and dismiss the popup") }
        try await capture(palette, path: directory + "/native-subagent-command-search.png")
        guard let escape = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: palette.windowNumber, context: nil, characters: "\u{1b}", charactersIgnoringModifiers: "\u{1b}", isARepeat: false, keyCode: 53) else { throw CodeError(message: "Could not dismiss command search") }
        NSApp.sendEvent(escape)
        try await Task.sleep(for: .milliseconds(250))
        guard window.attachedSheet == nil else { throw CodeError(message: "Command search did not dismiss after subagent shortcut") }
        print("NATIVE_SUBAGENT_COMMAND_SEARCH passed")
    }
    func preparePreviewWindow(_ window: NSWindow) {
        window.isOpaque = false; window.backgroundColor = .clear
        let frame = window.contentView?.superview
        frame?.wantsLayer = true; frame?.layer?.cornerRadius = 12; frame?.layer?.masksToBounds = true
    }
    func verifyComposerEditMenu(_ window: NSWindow, conversation: ConversationModel) async throws {
        func descendants(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap(descendants) }
        let saved = conversation.draft
        defer { conversation.draft = saved }
        conversation.draft = "- item"
        try await Task.sleep(for: .milliseconds(150))
        window.contentView?.layoutSubtreeIfNeeded()
        guard let content = window.contentView,
              let editor = descendants(content).compactMap({ $0 as? NSTextView }).first(where: { $0.accessibilityIdentifier() == "message-composer" }),
              window.makeFirstResponder(editor),
              let tab = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber, context: nil, characters: "\t", charactersIgnoringModifiers: "\t", isARepeat: false, keyCode: 48) else { throw CodeError(message: "Native edit menu fixture is unavailable") }
        editor.setSelectedRange(NSRange(location: 6, length: 0))
        window.sendEvent(tab)
        try await Task.sleep(for: .milliseconds(50))
        guard conversation.draft == "  - item", editor.selectedRange() == NSRange(location: 8, length: 0), editor.undoManager?.canUndo == true else { throw CodeError(message: "Native edit menu fixture did not register its list edit") }
        let shortcuts: [(redo: Bool, key: String, code: UInt16, modifiers: NSEvent.ModifierFlags)] = [
            (false, "z", 6, .command), (true, "Z", 6, [.command, .shift]),
            (false, "z", 6, .command), (true, "y", 16, .command),
        ]
        for shortcut in shortcuts {
            let redo = shortcut.redo
            guard let event = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: shortcut.modifiers, timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber, context: nil, characters: shortcut.key, charactersIgnoringModifiers: shortcut.key, isARepeat: false, keyCode: shortcut.code),
                  NSApp.mainMenu?.performKeyEquivalent(with: event) == true else { throw CodeError(message: "Native Edit menu did not handle \(shortcut.modifiers.contains(.shift) ? "Shift+" : "")Cmd+\(shortcut.key.uppercased())") }
            try await Task.sleep(for: .milliseconds(50))
            guard conversation.draft == (redo ? "  - item" : "- item"),
                  editor.selectedRange() == NSRange(location: redo ? 8 : 6, length: 0),
                  window.firstResponder === editor else { throw CodeError(message: "Native \(redo ? "Redo" : "Undo") (\(shortcut.key)) did not restore the composer text, caret, and focus: draft=\(String(reflecting: conversation.draft)), selection=\(editor.selectedRange()), focused=\(window.firstResponder === editor), target=\(String(describing: NSApp.target(forAction: Selector(redo ? "redo:" : "undo:"))))") }
        }
        print("NATIVE_COMPOSER_EDIT_MENU passed")
    }
    func capture(_ window: NSWindow, path: String) async throws {
        let bitmap = try captureBitmap(window)
        guard let data = bitmap.representation(using: .png, properties: [:]) else { throw CodeError(message: "Could not encode native capture") }
        try data.write(to: URL(fileURLWithPath: path))
    }
    func captureBitmap(_ window: NSWindow) throws -> NSBitmapImageRep {
        guard let frame = window.contentView?.superview else { throw CodeError(message: "Native window has no frame") }
        frame.layoutSubtreeIfNeeded(); window.displayIfNeeded()
        guard let bitmap = frame.bitmapImageRepForCachingDisplay(in: frame.bounds) else { throw CodeError(message: "Could not allocate native capture") }
        frame.cacheDisplay(in: frame.bounds, to: bitmap)
        return bitmap
    }
    func capture(_ windows: [NSWindow], path: String) throws {
        let captures = try windows.map { (frame: $0.frame, bitmap: try captureBitmap($0)) }
        guard let first = captures.first else { throw CodeError(message: "No native windows to capture") }
        let bounds = captures.dropFirst().reduce(first.frame) { $0.union($1.frame) }
        let scale = captures.map { CGFloat($0.bitmap.pixelsWide) / $0.frame.width }.max() ?? 1
        guard let bitmap = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(ceil(bounds.width * scale)), pixelsHigh: Int(ceil(bounds.height * scale)), bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0),
              let context = NSGraphicsContext(bitmapImageRep: bitmap) else { throw CodeError(message: "Could not allocate native workspace capture") }
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = context
        context.cgContext.scaleBy(x: scale, y: scale)
        context.cgContext.clear(NSRect(origin: .zero, size: bounds.size))
        for capture in captures {
            capture.bitmap.draw(in: capture.frame.offsetBy(dx: -bounds.minX, dy: -bounds.minY), from: .zero, operation: .sourceOver, fraction: 1, respectFlipped: false, hints: nil)
        }
        NSGraphicsContext.restoreGraphicsState()
        guard let data = bitmap.representation(using: .png, properties: [:]) else { throw CodeError(message: "Could not encode native capture") }
        try data.write(to: URL(fileURLWithPath: path))
    }
}
MainActor.assumeIsolated {
let app = NSApplication.shared
app.setActivationPolicy(.regular)
NSWindow.allowsAutomaticWindowTabbing = false
let delegate = AppDelegate(); app.delegate = delegate
let menu = NSMenu(), appItem = NSMenuItem(), appMenu = NSMenu()
appMenu.addItem(withTitle: "About Hey Code", action: #selector(NSApplication.orderFrontStandardAboutPanel(_:)), keyEquivalent: "")
appMenu.addItem(.separator())
appMenu.addItem(withTitle: "Hide Hey Code", action: #selector(NSApplication.hide(_:)), keyEquivalent: "h")
let hideOthers = appMenu.addItem(withTitle: "Hide Others", action: #selector(NSApplication.hideOtherApplications(_:)), keyEquivalent: "h")
hideOthers.keyEquivalentModifierMask = [.command, .option]
appMenu.addItem(withTitle: "Show All", action: #selector(NSApplication.unhideAllApplications(_:)), keyEquivalent: "")
appMenu.addItem(.separator())
appMenu.addItem(withTitle: "Quit Hey Code", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q"); appItem.submenu = appMenu; menu.addItem(appItem)
let fileItem = NSMenuItem(), fileMenu = NSMenu(title: "File")
let openWindow = fileMenu.addItem(withTitle: "Open Window", action: #selector(AppDelegate.showWindow(_:)), keyEquivalent: "0")
openWindow.target = delegate
fileMenu.addItem(withTitle: "Close Window", action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w")
fileItem.submenu = fileMenu; menu.addItem(fileItem)
let editItem = NSMenuItem(), editMenu = NSMenu(title: "Edit")
editMenu.addItem(withTitle: "Undo", action: Selector("undo:"), keyEquivalent: "z")
let redo = editMenu.addItem(withTitle: "Redo", action: Selector("redo:"), keyEquivalent: "Z")
redo.keyEquivalentModifierMask = [.command, .shift]
let alternateRedo = editMenu.addItem(withTitle: "Redo", action: Selector("redo:"), keyEquivalent: "y")
alternateRedo.isHidden = true; alternateRedo.allowsKeyEquivalentWhenHidden = true
editMenu.addItem(.separator())
for (title, action, key) in [("Cut", "cut:", "x"), ("Copy", "copy:", "c"), ("Paste", "paste:", "v"), ("Select All", "selectAll:", "a")] { editMenu.addItem(withTitle: title, action: Selector(action), keyEquivalent: key) }
editItem.submenu = editMenu; menu.addItem(editItem)
let windowItem = NSMenuItem(), windowMenu = NSMenu(title: "Window")
windowMenu.addItem(withTitle: "Minimize", action: #selector(NSWindow.performMiniaturize(_:)), keyEquivalent: "m")
windowMenu.addItem(withTitle: "Zoom", action: #selector(NSWindow.performZoom(_:)), keyEquivalent: "")
windowMenu.addItem(.separator())
windowMenu.addItem(withTitle: "Bring All to Front", action: #selector(NSApplication.arrangeInFront(_:)), keyEquivalent: "")
windowItem.submenu = windowMenu; menu.addItem(windowItem)
app.windowsMenu = windowMenu; app.mainMenu = menu
if CommandLine.arguments.contains("--help") { print("hey-code [--database PATH]\nDefault: ~/Library/Application Support/Hey Code/history.db\nhey-code --fixture PATH [--screenshots DIRECTORY]") } else { app.run() }

}
