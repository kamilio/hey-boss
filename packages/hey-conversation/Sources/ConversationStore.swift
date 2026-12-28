import SwiftUI
import AVFoundation

struct Chat: Decodable, Identifiable {
    let id: String
    let title: String
    var phase: String?
}
struct Message: Codable, Identifiable {
    var id: Int = 0
    let speaker: String
    var text: String?
    var html: String?
    enum CodingKeys: String, CodingKey { case speaker, text, html }
}
struct Snapshot: Decodable {
    struct Voice: Decodable {
        var phase: String
        var message: String
        var interrupt: Bool?
        var listeningPaused: Bool?
    }
    struct Model: Decodable, Identifiable { var id: String; var name: String }
    struct Approval: Decodable { var id: String; var text: String }
    var chat: String
    var voice: Voice
    var revision: Int
    var messages: [Message]?
    var heading: String?
    var hint: String?
    var placeholder: String?
    var passage: String?
    var muted: Bool
    var paused: Bool
    var canPause: Bool
    var canCancel: Bool?
    var turn: String?
    var canSend: Bool
    var queuedSend: Bool?
    var serverQueue: Bool?
    var queuePaused: Bool?
    var canSelectModel: Bool
    var model: String
    var models: [Model]
    var interruptLabel: String?
    var approval: Approval?
    var start: Int
    var queue: [Queued]?
    struct Queued: Decodable, Identifiable { var id: String; var text: String }
}
struct OutboxMessage: Codable, Identifiable {
    var id = UUID().uuidString
    var chat: String
    var text: String
    var error: String?
}
struct SavedConversation: Codable {
    var origin = ""
    var chat: String?
    var drafts: [String: String] = [:]
    var outbox: [OutboxMessage] = []
    var messages: [Message]?
    static var url: URL { URL.documentsDirectory.appendingPathComponent("conversations.json") }
    func save() throws { try JSONEncoder().encode(self).write(to: Self.url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication]) }
}

@MainActor @Observable
final class ConversationStore {
    var transport: Transport?
    var snapshot: Snapshot?
    var messages = [Message]()
    var chats = [Chat]()
    var saved = SavedConversation()
    var connected = false
    var busy = false
    var voiceStarting = false
    var voiceOn = false
    var reconnecting = false
    var notice = ""
    var pairingCommand = ""
    var showChats = false
    var showSettings = false
    var chatNext: String?
    var before: Int?
    private var renderedBefore: Int?
    private var polling: Task<Void, Never>?
    private var pumping: Task<Void, Never>?
    private var starting: Task<Void, Never>?
    private var audio: VoiceAudio?
    private var sessionID: String?
    private var sending: Task<Void, Never>?
    private var refreshing = false
    private var selection = 0
    private var stopReceipt: [String: String]?
    private var pendingMute: Bool?
    private var pendingSave: Task<Void, Never>?
    var draft: String {
        get { saved.drafts[saved.chat ?? ""] ?? "" }
        set {
            saved.drafts[saved.chat ?? ""] = newValue
            saveSoon()
        }
    }
    var phase: String { voiceStarting ? "starting" : reconnecting ? "reconnecting" : voiceOn ? snapshot?.voice.phase ?? "listening" : "idle" }
    var voiceTitle: String {
        if voiceStarting { return "Starting…" }
        if reconnecting { return "Reconnecting" }
        if !voiceOn { return connected ? "Start voice" : "Connecting…" }
        if snapshot?.muted == true { return "Muted" }
        return snapshot?.voice.message ?? "Listening"
    }
    init() {
        if let data = try? Data(contentsOf: SavedConversation.url), let cache = try? JSONDecoder().decode(SavedConversation.self, from: data) {
            saved = cache
            messages = (cache.chat == nil ? [] : cache.messages ?? []).enumerated().map { index, message in
                var message = message; message.id = index; return message
            }
        }
        do {
            pairingCommand = try Connection.pairingCommand()
            if let connection = try Connection.load() {
                transport = Transport(connection)
                if ![connection.origin.absoluteString, connection.storageID].contains(saved.origin) {
                    saved = SavedConversation(); saved.origin = connection.storageID; messages = []
                }
            }
            stopReceipt = UserDefaults.standard.dictionary(forKey: "voiceStop") as? [String: String]
        } catch { notice = error.localizedDescription }
    }
    func persist() {
        pendingSave?.cancel(); pendingSave = nil
        do { try saved.save() } catch { notice = "Could not save on this iPhone. Keep your message open." }
    }
    private func saveSoon() {
        pendingSave?.cancel()
        pendingSave = Task {
            do { try await Task.sleep(for: .milliseconds(300)) } catch { return }
            persist()
        }
    }
    func startPolling() {
        guard polling == nil, transport != nil else { return }
        polling = Task { [weak self] in
            while !Task.isCancelled {
                guard let self else { return }
                let started = ContinuousClock.now
                await self.refresh()
                let active = self.voiceOn || self.snapshot?.voice.phase == "thinking" || self.snapshot?.canCancel == true
                let interval = self.connected ? (active ? 450 : 900) : 2000
                try? await Task.sleep(until: started.advanced(by: .milliseconds(interval)), clock: .continuous)
            }
        }
    }
    func foreground(_ active: Bool) {
        if active { startPolling() }
        else {
            persist()
            if !voiceOn && !voiceStarting { polling?.cancel(); polling = nil }
        }
    }
    func connect(_ profile: String) async {
        guard !busy else { return }; busy = true; notice = ""
        defer { busy = false }
        let currentSelection = selection
        do {
            let connection = try Connection.profile(profile)
            var sameMac = transport?.connection.storageID == connection.storageID || saved.origin == connection.storageID
            guard sameMac || (saved.outbox.isEmpty && !saved.drafts.values.contains(where: { !$0.isEmpty })) else {
                throw ConversationError("Send or remove your saved messages before connecting to a different Mac.")
            }
            let candidate = Transport(connection)
            do {
                let value = try await candidate.verify()
                try Task.checkCancellation()
                guard currentSelection == selection else { throw CancellationError() }
                let state = try JSONDecoder().decode(Snapshot.self, from: JSONSerialization.data(withJSONObject: value))
                guard !state.chat.isEmpty else { throw ConversationError("Your Mac returned an invalid conversation.") }
                sameMac = transport?.connection.storageID == connection.storageID || saved.origin == connection.storageID
                guard sameMac || (saved.outbox.isEmpty && !saved.drafts.values.contains(where: { !$0.isEmpty })) else {
                    throw ConversationError("Send or remove your saved messages before connecting to a different Mac.")
                }
                try connection.save()
            } catch { candidate.close(); throw error }
            selection += 1
            transport?.close(); transport = candidate
            if !sameMac { saved = SavedConversation(); messages = [] }
            saved.origin = connection.storageID; persist()
            snapshot = nil; before = nil; renderedBefore = nil
            await refresh(); startPolling()
        } catch is CancellationError { }
        catch { if !Task.isCancelled, currentSelection == selection { notice = friendly(error) } }
    }
    func replacePairingIdentity() {
        guard !busy, !voiceOn, !voiceStarting else { return }
        do {
            try Connection.replaceIdentity()
            pairingCommand = try Connection.pairingCommand()
            notice = ""
        } catch { notice = friendly(error) }
    }
    func call(_ action: String, _ fields: [String: Any] = [:]) async throws -> [String: Any] {
        guard let transport else { throw ConversationError("Connect to your Mac first.") }
        var request: [String: Any] = ["action": action]
        request["chat"] = saved.chat; request["session"] = sessionID
        request.merge(fields) { _, new in new }
        return try await transport.api(request)
    }
    func refresh() async {
        guard transport != nil, !refreshing, !voiceStarting else { return }; refreshing = true
        defer { refreshing = false }
        let currentSelection = selection, requestedSession = sessionID, wasVoiceOn = voiceOn, requestedBefore = before
        do {
            try await finishStop()
            var fields: [String: Any] = [:]
            fields["before"] = requestedBefore
            if renderedBefore == requestedBefore, let revision = snapshot?.revision { fields["revision"] = revision }
            var value: [String: Any]
            do { value = try await call("state", fields) }
            catch where error.localizedDescription == "Chat not found." { value = try await call("state", ["chat": NSNull()]) }
            if requestedBefore != nil, let chat = value["chat"] as? String, chat != saved.chat {
                value = try await call("state", ["chat": chat])
            }
            guard currentSelection == selection, requestedSession == sessionID, !Task.isCancelled else { return }
            var next = try JSONDecoder().decode(Snapshot.self, from: JSONSerialization.data(withJSONObject: value))
            if snapshot?.chat == next.chat {
                // These fields are omitted when the conversation revision is unchanged.
                next.heading = next.heading ?? snapshot?.heading
                next.hint = next.hint ?? snapshot?.hint
                next.placeholder = next.placeholder ?? snapshot?.placeholder
            }
            if let pendingMute { next.muted = pendingMute }
            let changedChat = saved.chat != next.chat
            if changedChat { saved.chat = next.chat; saved.messages = nil; messages = []; before = nil }
            if let incoming = next.messages {
                messages = incoming.enumerated().map { index, message in
                    var result = message; result.id = next.start + index
                    return result
                }
                // Reading older pages must not replace the latest offline transcript.
                if before == nil { saved.messages = Array(messages.suffix(30)); saveSoon() }
            }
            if changedChat { persist() }
            snapshot = next
            renderedBefore = before
            if !connected { notice = "" }
            connected = true
            if wasVoiceOn, voiceOn, requestedSession == sessionID, value["mine"] as? Bool != true { await stopVoice(); notice = "Voice ended on your Mac." }
            await flush()
        } catch {
            if currentSelection == selection, requestedSession == sessionID, !Task.isCancelled {
                connected = false
                if !voiceOn, !retryableTransportError(error) { notice = friendly(error) }
            }
        }
    }
    func page(before: Int?) async {
        guard !busy, connected, before != self.before, before.map({ $0 > 0 }) ?? true else { return }
        busy = true; defer { busy = false }
        selection += 1; self.before = before
        await refresh()
    }
    func history(more: Bool = false) async {
        let currentTransport = transport, currentSelection = selection
        do {
            let result = try await call("list", more ? ["after": chatNext ?? ""] : [:])
            guard transport === currentTransport, selection == currentSelection, !Task.isCancelled else { return }
            let loaded = try JSONDecoder().decode([Chat].self, from: JSONSerialization.data(withJSONObject: result["chats"] ?? []))
            chats = more ? chats + loaded.filter { item in !chats.contains { $0.id == item.id } } : loaded
            chatNext = result["next"] as? String
        } catch {
            if transport === currentTransport, selection == currentSelection, !Task.isCancelled { notice = friendly(error) }
        }
    }
    func select(_ chat: String?) async {
        guard !busy else { return }; busy = true; defer { busy = false }
        persist()
        selection += 1
        let currentTransport = transport, currentSelection = selection
        await stopVoice()
        guard transport === currentTransport, selection == currentSelection, !Task.isCancelled else { return }
        do {
            let result = try await call(chat == nil ? "new" : "open", chat.map { ["chat": $0] } ?? [:])
            guard transport === currentTransport, selection == currentSelection, !Task.isCancelled else { return }
            if let id = result["chat"] as? String { saved.chat = id; saved.messages = nil; persist() }
            snapshot = nil; before = nil; renderedBefore = nil; messages = []; showChats = false; notice = ""
            await refresh()
            guard transport === currentTransport, selection == currentSelection, !Task.isCancelled else { return }
            await history()
        } catch {
            if transport === currentTransport, selection == currentSelection, !Task.isCancelled { notice = friendly(error) }
        }
    }
    func send() async {
        let text = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let chat = saved.chat, !text.isEmpty else { return }
        var next = saved; next.outbox.append(OutboxMessage(chat: chat, text: text)); next.drafts[chat] = nil
        do {
            try next.save(); saved = next; pendingSave?.cancel(); pendingSave = nil
            notice = ""; await flush(); await refresh()
        }
        catch { notice = "Could not save your message. It is still in the composer." }
    }
    private func flush() async {
        guard connected, !busy, sending == nil, !saved.outbox.isEmpty, let currentTransport = transport else { return }
        guard snapshot?.queuedSend == true else {
            notice = "Update Hey Boss on your Mac to send saved messages."
            return
        }
        let task = Task {
            for item in saved.outbox where item.error == nil {
                if busy || Task.isCancelled { break }
                do {
                    let state = try await call("state", ["chat": item.chat])
                    guard transport === currentTransport, !Task.isCancelled else { break }
                    guard state["chat"] as? String == item.chat else {
                        notice = "Open the message’s chat on your Mac to send it."
                        continue
                    }
                    guard state["queuedSend"] as? Bool == true else {
                        notice = "Update Hey Boss on your Mac to send saved messages."
                        continue
                    }
                    guard state["canSend"] as? Bool == true else { continue }
                    if busy || Task.isCancelled { break }
                    let result = try await call("send", ["chat": item.chat, "message": item.id, "text": item.text])
                    guard transport === currentTransport, !Task.isCancelled else { break }
                    guard (result["accepted"] as? String)?.lowercased() == item.id.lowercased() else { throw ConversationError("Your Mac has not confirmed this message yet.") }
                    saved.outbox.removeAll { $0.id == item.id }; notice = ""; persist()
                } catch {
                    guard transport === currentTransport, !Task.isCancelled else { break }
                    if retryableTransportError(error) { connected = false }
                    else { notice = friendly(error) }
                    break
                }
            }
        }
        sending = task; await task.value; sending = nil
    }
    func removeQueued(_ id: String, chat: String) async {
        guard !busy else { return }
        let local = saved.outbox.contains { $0.id.caseInsensitiveCompare(id) == .orderedSame && $0.chat == chat }
        let remote = snapshot?.chat == chat && snapshot?.queue?.contains { $0.id.caseInsensitiveCompare(id) == .orderedSame } == true
        guard local || remote else { return }
        guard connected || (snapshot != nil && snapshot?.queuedSend != true) else {
            notice = "Reconnect to remove this message."
            return
        }
        busy = true; defer { busy = false }
        let currentTransport = transport
        var currentSelection = selection
        // Reconcile an uncertain send before removing its durable local receipt.
        await sending?.value
        guard transport === currentTransport, selection == currentSelection, !Task.isCancelled else { return }
        do {
            var alreadySent = false
            var serverQueue = snapshot?.serverQueue == true
            if snapshot == nil {
                let state = try await call("state", ["chat": chat])
                guard transport === currentTransport, selection == currentSelection, !Task.isCancelled else { return }
                guard state["chat"] as? String == chat else { throw ConversationError("Open this chat on your Mac to remove its message.") }
                serverQueue = state["serverQueue"] as? Bool == true
                guard serverQueue || state["queuedSend"] as? Bool != true else {
                    throw ConversationError("Update Hey Boss on your Mac to remove saved messages safely.")
                }
            } else if !serverQueue, snapshot?.queuedSend == true {
                throw ConversationError("Update Hey Boss on your Mac to remove saved messages safely.")
            }
            if remote || serverQueue {
                let result = try await call("cancel_queued", ["chat": chat, "message": id])
                guard transport === currentTransport, selection == currentSelection, !Task.isCancelled else { return }
                guard result["chat"] as? String == chat, let cancelled = result["cancelled"] as? Bool else {
                    throw ConversationError("Your Mac has not confirmed removal. Try again.")
                }
                alreadySent = !cancelled
                selection += 1 // Discard polls captured before the queue changed.
                currentSelection = selection
            }
            var next = saved
            next.outbox.removeAll { $0.id.caseInsensitiveCompare(id) == .orderedSame && $0.chat == chat }
            try next.save(); saved = next
            if snapshot?.chat == chat { snapshot?.queue?.removeAll { $0.id.caseInsensitiveCompare(id) == .orderedSame } }
            notice = ""; await refresh()
            if alreadySent, transport === currentTransport, selection == currentSelection { notice = "This message has already been sent." }
        } catch {
            if transport === currentTransport, selection == currentSelection, !Task.isCancelled { notice = friendly(error) }
        }
    }
    func resumeQueue() async {
        guard !busy, let state = snapshot, state.serverQueue == true, state.queuePaused == true,
              state.queue?.isEmpty == false, state.chat == saved.chat else { return }
        busy = true; defer { busy = false }
        let currentTransport = transport, currentSelection = selection
        do {
            let result = try await call("resume_queue", ["chat": state.chat])
            guard transport === currentTransport, selection == currentSelection, !Task.isCancelled else { return }
            guard result["chat"] as? String == state.chat else { throw ConversationError("Open this chat on your Mac to resume its queue.") }
            selection += 1
            notice = ""; await refresh()
        } catch {
            if transport === currentTransport, selection == currentSelection, !Task.isCancelled { notice = friendly(error) }
        }
    }
    func action(_ action: String, _ fields: [String: Any] = [:]) async {
        let currentTransport = transport, currentSelection = selection, requestedSession = sessionID
        var fields = fields
        if action == "cancel" {
            guard snapshot?.canCancel == true, let turn = snapshot?.turn else { return }
            fields["message"] = turn
        }
        if action == "interrupt", snapshot?.voice.interrupt != true && snapshot?.interruptLabel == nil { return }
        if action == "pause", snapshot?.canPause != true { return }
        if action == "finish", phase != "recording" { return }
        if action == "mute" {
            guard pendingMute == nil, voiceOn, let engine = audio, let id = requestedSession else { return }
            let muted = !(snapshot?.muted ?? false)
            pendingMute = muted
            snapshot?.muted = muted
            // Stop capture on touch, without waiting for a network round trip.
            if muted { engine.microphone.mute(true) }
            defer { if sessionID == id, audio === engine { pendingMute = nil } }
            do {
                _ = try await call(action, fields)
                guard sessionID == id, audio === engine, selection == currentSelection, transport === currentTransport, !Task.isCancelled else { return }
                notice = ""
                await refresh()
                guard sessionID == id, audio === engine, selection == currentSelection, transport === currentTransport, !Task.isCancelled else { return }
                engine.microphone.mute(muted)
            } catch {
                guard sessionID == id, audio === engine, selection == currentSelection, transport === currentTransport, !Task.isCancelled else { return }
                await stopVoice()
                if audio == nil, sessionID == nil, selection == currentSelection, transport === currentTransport { notice = friendly(error) }
            }
            return
        }
        do {
            _ = try await call(action, fields)
            guard selection == currentSelection, sessionID == requestedSession, transport === currentTransport, !Task.isCancelled else { return }
            notice = ""; await refresh()
        } catch {
            if selection == currentSelection, sessionID == requestedSession, transport === currentTransport, !Task.isCancelled { notice = friendly(error) }
        }
    }
    func startVoice() {
        guard connected, !voiceOn, !voiceStarting, let chat = saved.chat else { return }
        voiceStarting = true; notice = ""
        starting = Task {
            let engine = VoiceAudio(); engine.microphone.mute(true); audio = engine
            let id = UUID().uuidString
            do {
                try await engine.start(); try Task.checkCancellation()
                try await finishStop()
                sessionID = id
                UserDefaults.standard.set(["chat": chat, "session": id], forKey: "voiceStop")
                let ready = try await call("start", ["chat": chat, "duplex": false])
                guard ready["inputAcknowledged"] as? Bool == true else { throw ConversationError("Update Hey Boss on your Mac to start voice.") }
                let inputBytes = min(32768, max(2, ready["inputBytes"] as? Int ?? 16384)) / 2 * 2
                try Task.checkCancellation()
                snapshot?.voice = Snapshot.Voice(phase: "listening", message: "Listening", interrupt: false, listeningPaused: false)
                snapshot?.muted = false; snapshot?.paused = false; snapshot?.canPause = false; snapshot?.interruptLabel = nil
                engine.microphone.mute(false); voiceStarting = false; voiceOn = true; reconnecting = false
                UIImpactFeedbackGenerator(style: .soft).impactOccurred()
                UIApplication.shared.isIdleTimerDisabled = true
                pumping = Task { await pump(engine, id: id, chat: chat, inputBytes: inputBytes) }
                await refresh()
            } catch {
                guard audio === engine else { engine.stop(); return }
                starting = nil
                await stopVoice(); if !(error is CancellationError) { notice = friendly(error) }
            }
        }
    }
    private func pump(_ engine: VoiceAudio, id: String, chat: String, inputBytes: Int) async {
        var retryMilliseconds = 250
        while !Task.isCancelled && sessionID == id {
            do {
                let nextExchange = ContinuousClock.now.advanced(by: .milliseconds(65))
                _ = try engine.recoverIfNeeded()
                let (pcm, input) = try engine.microphone.take(maxBytes: inputBytes)
                var fields: [String: Any] = ["chat": chat, "session": id, "generation": engine.generation, "played": engine.played, "received": engine.received, "playbackMilliseconds": 1500]
                if !pcm.isEmpty { fields["pcm"] = pcm.base64EncodedString(); fields["input"] = input }
                let response = try await call("exchange", fields)
                guard !Task.isCancelled, sessionID == id else { return }
                guard let acknowledged = response["input"] as? Int else { throw ConversationError("Missing microphone acknowledgement.") }
                try engine.microphone.acknowledge(acknowledged)
                let recovered = try engine.recoverIfNeeded()
                if !recovered { try engine.playback(response) }
                engine.microphone.mute(pendingMute != nil || snapshot?.muted == true)
                reconnecting = false; connected = true
                retryMilliseconds = 250
                // Network time is part of the interval, not added to it.
                if engine.microphone.queuedBytes < inputBytes { try await Task.sleep(until: nextExchange, clock: .continuous) }
            } catch {
                if Task.isCancelled { return }
                if let failure = error as? ConversationError, !failure.retryable {
                    pumping = nil
                    await stopVoice(); notice = friendly(error); return
                }
                connected = false; reconnecting = true; engine.disconnected()
                try? await Task.sleep(for: .milliseconds(retryMilliseconds))
                retryMilliseconds = min(retryMilliseconds * 2, 2000)
            }
        }
    }
    func stopVoice() async {
        starting?.cancel(); starting = nil; pumping?.cancel(); pumping = nil
        pendingMute = nil
        audio?.stop(); audio = nil; voiceStarting = false; voiceOn = false; reconnecting = false
        UIApplication.shared.isIdleTimerDisabled = false
        guard let id = sessionID else { return }; sessionID = nil
        let receipt = ["chat": saved.chat ?? "", "session": id]
        let currentTransport = transport, currentSelection = selection
        stopReceipt = receipt
        do { try await finishStop() }
        catch {
            if stopReceipt == receipt, sessionID == nil, !voiceStarting, transport === currentTransport, selection == currentSelection {
                notice = "Voice is off on this iPhone. Your Mac will disconnect automatically."
            }
        }
    }
    private func finishStop() async throws {
        guard let receipt = stopReceipt else { return }
        do { _ = try await call("stop", receipt) }
        catch where ["Voice session ended.", "Chat not found."].contains(error.localizedDescription) { }
        guard stopReceipt == receipt else { return }
        stopReceipt = nil
        if UserDefaults.standard.dictionary(forKey: "voiceStop") as? [String: String] == receipt {
            UserDefaults.standard.removeObject(forKey: "voiceStop")
        }
    }
    func interrupted() {
        guard voiceOn || voiceStarting else { return }
        let currentTransport = transport, currentSelection = selection, requestedSession = sessionID
        Task {
            guard voiceOn || voiceStarting, transport === currentTransport, selection == currentSelection, sessionID == requestedSession else { return }
            await stopVoice()
            guard !voiceOn, !voiceStarting, sessionID == nil, transport === currentTransport, selection == currentSelection else { return }
            notice = "Voice paused by your iPhone. Tap Start voice when you’re ready."
        }
    }
    func disconnect() async {
        selection += 1
        sending?.cancel()
        await stopVoice(); polling?.cancel(); polling = nil
        do {
            try Connection.forget(); transport?.close(); transport = nil; snapshot = nil; before = nil; renderedBefore = nil; messages = []; chats = []; chatNext = nil; connected = false
            saved = SavedConversation(); persist(); notice = ""; showSettings = false
        } catch { notice = friendly(error) }
    }
    func friendly(_ error: Error) -> String {
        let ns = error as NSError
        if ns.domain == NSURLErrorDomain {
            if [-1200, -1201, -1202, -1203].contains(ns.code) { return "Could not verify the secure connection. Copy a fresh profile from your Mac." }
            return "Your Mac is out of reach. Keep it awake and check your connection."
        }
        return error.localizedDescription
    }
    private func retryableTransportError(_ error: Error) -> Bool {
        if let failure = error as? ConversationError { return failure.retryable }
        let failure = error as NSError
        return failure.domain == NSURLErrorDomain && [NSURLErrorCancelled, NSURLErrorTimedOut,
            NSURLErrorCannotFindHost, NSURLErrorCannotConnectToHost, NSURLErrorNetworkConnectionLost,
            NSURLErrorDNSLookupFailed, NSURLErrorNotConnectedToInternet, NSURLErrorInternationalRoamingOff,
            NSURLErrorCallIsActive, NSURLErrorDataNotAllowed].contains(failure.code)
    }
}
