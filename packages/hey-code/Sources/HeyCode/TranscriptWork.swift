import Foundation

/// T3 folds a completed turn's intermediate work, retaining its final answer.
/// Within an open turn, consecutive tool/reasoning entries share one disclosure.
struct TranscriptWork {
    var items: [TranscriptItem] = []
    var groups: [String: [TranscriptItem]] = [:]

    init(items source: [TranscriptItem], turns: [WorkTurn], working: Bool, hasNewer: Bool, expanded: Set<String>) {
        let turnsByID = Dictionary(uniqueKeysWithValues: turns.map { ($0.id, $0) })
        var segment: [TranscriptItem] = [], boundary: TranscriptItem?
        func flush(last: Bool) {
            guard !segment.isEmpty else { return }
            let turn = segment.compactMap(\.turnId).first.flatMap { turnsByID[$0] }
            let active = last && working && !hasNewer
            let failed = segment.contains { $0.status == "failed" } || turn?.status == "failed"
            let final = segment.lastIndex { $0.kind == "assistant" }
            let hidden = segment.enumerated().filter { index, item in
                index != final && item.status != "failed" && ["assistant", "tool", "reasoning"].contains(item.kind)
            }.map(\.element)
            let start = [turn?.startedAt, boundary?.createdAt].compactMap { $0 }.max()
            let end = turn?.completedAt ?? segment.compactMap { $0.completedAt ?? $0.createdAt }.max()
            if !active, !failed, !hidden.isEmpty, turn != nil || boundary != nil || hidden.contains(where: { $0.kind == "tool" || $0.kind == "reasoning" }) {
                let id = "work-turn:" + (boundary?.id ?? turn?.id ?? segment[0].id)
                groups[id] = hidden
                let stopped = turn?.status == "interrupted"
                var header = Self.header(id: id, first: segment[0], label: Self.label(start: start, end: end, active: false, stopped: stopped), active: false)
                header.createdAt = start; header.completedAt = end
                items.append(header)
                if expanded.contains(id) { appendActivity(hidden, active: false, expanded: expanded) }
                let hiddenIDs = Set(hidden.map(\.id))
                items += segment.filter { !hiddenIDs.contains($0.id) }
            } else {
                appendActivity(segment, active: active, expanded: expanded)
            }
            segment = []
        }
        for item in source {
            if item.kind == "user" {
                flush(last: false); items.append(item); boundary = item
            } else {
                if let previous = segment.last?.turnId, let next = item.turnId, previous != next { flush(last: false); boundary = nil }
                segment.append(item)
            }
        }
        flush(last: true)
        if working && !hasNewer {
            let turn = turns.last { $0.status == "running" || $0.status == "waiting" || $0.status == "starting" }
            let start = turn?.startedAt ?? boundary?.createdAt
            let first = source.last ?? TranscriptItem(id: "working", sequence: 0, revision: 0, kind: "work", text: "", status: "", truncated: false)
            var header = Self.header(id: "work-live:" + (turn?.id ?? boundary?.id ?? "current"), first: first, label: Self.label(start: start, end: nil, active: true), active: true)
            header.kind = "working"; header.createdAt = start
            items.append(header)
        }
    }
    private mutating func appendActivity(_ source: [TranscriptItem], active: Bool, expanded: Set<String>) {
        var pending: [TranscriptItem] = []
        func flush() {
            guard let first = pending.first else { return }
            let id = "work-tools:" + first.id
            groups[id] = pending
            let running = active && pending.contains { ["running", "inProgress", "streaming"].contains($0.status) }
            let label = running ? Self.toolLabel(pending.last { ["running", "inProgress"].contains($0.status) } ?? pending.last!) : Self.summary(pending)
            items.append(Self.header(id: id, first: first, label: label, active: running))
            if expanded.contains(id) { items += pending }
            pending = []
        }
        for item in source {
            if ["tool", "reasoning"].contains(item.kind) && item.status != "failed" { pending.append(item) }
            else { flush(); items.append(item) }
        }
        flush()
    }
    private static func header(id: String, first: TranscriptItem, label: String, active: Bool) -> TranscriptItem {
        TranscriptItem(id: id, sequence: first.sequence, revision: first.revision, kind: "work", text: label, status: active ? "running" : "", truncated: false)
    }
    static func label(start: Int64?, end: Int64?, active: Bool, stopped: Bool = false, now: Int64 = Int64(Date().timeIntervalSince1970)) -> String {
        let prefix = active ? "Working" : stopped ? "You stopped" : "Worked"
        guard let start, let finish = active ? now : end, finish >= start else { return prefix }
        return prefix + (stopped ? " after " : " for ") + duration(finish - start)
    }
    static func duration(_ seconds: Int64) -> String {
        if seconds < 60 { return "\(seconds) \(seconds == 1 ? "second" : "seconds")" }
        if seconds < 3600 { let minutes = seconds / 60; return "\(minutes) \(minutes == 1 ? "minute" : "minutes")" }
        let hours = seconds / 3600, minutes = (seconds % 3600) / 60
        return "\(hours) \(hours == 1 ? "hour" : "hours")" + (minutes > 0 ? " \(minutes) \(minutes == 1 ? "minute" : "minutes")" : "")
    }
    static func toolLabel(_ item: TranscriptItem) -> String {
        if item.kind == "reasoning" { return "Thinking" }
        let name = item.toolName ?? item.text.split(separator: "\n", maxSplits: 1).first.map(String.init) ?? "Tool"
        let input = item.toolInput.flatMap { $0.data(using: .utf8) }.flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }
        let detail = ["command", "cmd", "file_path", "path", "pattern", "query", "url"].compactMap { input?[$0] as? String }.first
        let action: String
        switch category(item) {
        case "read": action = "Read"
        case "search": action = "Search"
        case "edit": action = "Edit"
        case "command": action = "Run"
        default: action = name.isEmpty || name.count > 80 ? "Tool" : name
        }
        guard let detail, !detail.isEmpty else { return action }
        return action + " " + detail.split(whereSeparator: \.isNewline).joined(separator: " ").prefix(160)
    }
    static func summary(_ items: [TranscriptItem]) -> String {
        if items.count == 1 { return toolLabel(items[0]) }
        var counts: [String: Int] = [:]
        for item in items { counts[category(item), default: 0] += 1 }
        let parts = [("read", "file read", "files read"), ("search", "search", "searches"), ("edit", "edit", "edits"), ("command", "command", "commands"), ("tool", "tool call", "tool calls")].compactMap { key, singular, plural -> String? in
            guard let count = counts[key] else { return nil }; return "\(count) \(count == 1 ? singular : plural)"
        }
        return parts.isEmpty ? "Thinking" : parts.joined(separator: ", ")
    }
    private static func category(_ item: TranscriptItem) -> String {
        if item.kind == "reasoning" { return "thinking" }
        let name = (item.toolName ?? item.text.split(separator: "\n", maxSplits: 1).first.map(String.init) ?? "").lowercased()
        if ["read", "read_file", "readfile"].contains(name) { return "read" }
        if name.contains("search") || ["grep", "glob"].contains(name) { return "search" }
        if name.contains("edit") || name.contains("patch") || ["write", "file_change"].contains(name) { return "edit" }
        if name.contains("exec") || ["bash", "shell", "terminal"].contains(name) { return "command" }
        return "tool"
    }
}
