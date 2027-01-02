import SwiftUI
import AVFoundation
import Network

struct Chat: Codable, Identifiable {
    let id: String
    let title: String
    var phase: String?
}
struct Message: Codable, Identifiable {
    var id: Int = 0
    let speaker: String
    var text: String?
    var html: String?
    var phoneID: String?
    var files: [ConversationAttachment]?
    enum CodingKeys: String, CodingKey { case speaker, text, html, phoneID, files }
}
struct Snapshot: Decodable {
    struct Voice: Decodable {
        var phase: String
        var message: String
        var interrupt: Bool?
        var listeningPaused: Bool?
        var processing: Bool?
    }
    struct Model: Decodable, Identifiable { var id: String; var name: String }
    struct Approval: Decodable { var id: String; var text: String }
    struct Suggestion: Decodable { var id: String; var text: String }
    var suggestion: Suggestion?
    struct Tool: Decodable { var at: Int; var label: String; var state: String; var detail: String }
    var tools: [Tool]?
    var chat: String
    var voiceStamp: Int?
    var voice: Voice
    var revision: Int
    var messages: [Message]?
    var visuals: [ConversationVisual]?
    var slideState: ConversationSlideState?
    var mediaHidden: Bool?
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
    var supportsSpokenReplies: Bool?
    var queuePaused: Bool?
    var canSelectModel: Bool
    var model: String
    var models: [Model]
    var interruptLabel: String?
    var approval: Approval?
    var start: Int
    var queue: [Queued]?
    struct Queued: Decodable, Identifiable { var id: String; var text: String; var files: [ConversationAttachment]? }
}
struct OutboxMessage: Codable, Identifiable {
    var id = UUID().uuidString
    var chat: String
    var text: String
    var error: String?
    var files: [ConversationAttachment]?
}
struct SavedConversation: Codable {
    var origin = ""
    var chat: String?
    var drafts: [String: String] = [:]
    var draftFiles: [String: [ConversationAttachment]]?
    var outbox: [OutboxMessage] = []
    var messages: [Message]?
    var chats: [Chat] = []
    var transcripts: [String: [Message]] = [:]
    var pendingChats: [String] = []
    static var url: URL { URL.documentsDirectory.appendingPathComponent("conversations.json") }
    func save() throws {
        try JSONEncoder().encode(self).write(to: Self.url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
    }
}

extension SavedConversation {
    init(from decoder: Decoder) throws {
        self.init()
        let values = try decoder.container(keyedBy: CodingKeys.self)
        origin = try values.decode(String.self, forKey: .origin)
        chat = try values.decodeIfPresent(String.self, forKey: .chat)
        drafts = try values.decode([String: String].self, forKey: .drafts)
        draftFiles = try values.decodeIfPresent([String: [ConversationAttachment]].self, forKey: .draftFiles)
        outbox = try values.decode([OutboxMessage].self, forKey: .outbox)
        // The transcript is replaceable; drafts and unsent messages are not.
        messages = try? values.decodeIfPresent([Message].self, forKey: .messages)
        chats = (try? values.decode([Chat].self, forKey: .chats)) ?? []
        transcripts = (try? values.decode([String: [Message]].self, forKey: .transcripts)) ?? [:]
        pendingChats = try values.decodeIfPresent([String].self, forKey: .pendingChats) ?? []
        if let chat, transcripts[chat] == nil { transcripts[chat] = messages }
    }
}

@MainActor @Observable
final class ConversationStore {
    var transport: Transport?
    var snapshot: Snapshot? { didSet { updateSystemControls() } }
    var messages = [Message]()
    var chats = [Chat]()
    var saved = SavedConversation()
    var connected = false { didSet { if connected != oldValue { updateSystemControls() } } }
    var busy = false
    var importingAttachments = false
    private var openingLink = false
    var voiceStarting = false { didSet { updateSystemControls() } }
    var voiceOn = false { didSet { updateSystemControls() } }
    private(set) var captureRunning = false
    private(set) var playbackRunning = false
    private(set) var microphoneMuted = false
    var confirmedVoiceTurn: String?
    private(set) var replyStarting = false
    private(set) var replyOn = false { didSet { updateSystemControls() } }
    private let nowPlaying = SpokenReplyNowPlaying()
    private(set) var speakReplies = false
    private(set) var audioPlaying = false
    private var replyRoute = VoiceAudio.outputRoute
    private var spokenMessages = Set<String>()
    private(set) var handlingSiri = false
    var reconnecting = false { didSet { updateSystemControls() } }
    var notice = ""
    var connectionNotice = ""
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
    var microphone: MicrophoneBuffer? { audio?.microphone }
    private var sessionID: String?
    private var sending: Task<Void, Never>?
    private var acknowledged = Set<String>()
    private var awaitingReply = [String: String]()
    private(set) var cancellingTurn: String?
    private var uploadingMessage: String?
    private var navigating: Task<Void, Never>?
    private var refreshing: (id: UUID, selection: Int, session: String?)?
    private var selection = 0
    private var stopReceipts = [String: [String: String]]()
    private var stopping = [String: Task<Void, Error>]()
    private var pendingMute: Bool?
    private var pendingPause: Bool?
    private var captureLimitReached = false
    private var pendingSave: Task<Void, Never>?
    private var cacheReadable = true
    var draft: String {
        get { saved.drafts[saved.chat ?? ""] ?? "" }
        set {
            saved.drafts[saved.chat ?? ""] = newValue
            saveSoon()
        }
    }
    var phase: String {
        if (voiceStarting || voiceOn), captureLimitReached { return "paused" }
        if voiceStarting { return "starting" }
        if !voiceOn { return "idle" }
        if reconnecting || !connected { return "listening" }
        return snapshot?.voice.phase ?? "listening"
    }
    var voiceTitle: String {
        if (voiceStarting || voiceOn), captureLimitReached { return "Microphone paused" }
        if voiceStarting { return "Voice" }
        if !voiceOn { return "Start voice" }
        if microphoneMuted { return "Muted" }
        if reconnecting || !connected { return "Listening" }
        return snapshot?.voice.message ?? "Listening"
    }
    init() {
        updateReplyPreference()
        if FileManager.default.fileExists(atPath: SavedConversation.url.path) {
            do {
                let cache = try JSONDecoder().decode(SavedConversation.self, from: Data(contentsOf: SavedConversation.url))
                saved = cache
                chats = cache.chats
                messages = (cache.chat.flatMap { cache.transcripts[$0] } ?? []).enumerated().map { index, message in
                    var message = message; message.id = index; return message
                }
            } catch {
                cacheReadable = false
                notice = "Saved messages could not be opened. The original file has been kept."
            }
        }
        stopReceipts = UserDefaults.standard.dictionary(forKey: "voiceStops") as? [String: [String: String]] ?? [:]
        do {
            pairingCommand = try Connection.pairingCommand()
            if let origin = try Connection.storageID(forSavedOrigin: saved.origin), origin != saved.origin {
                saved.origin = origin; persist()
            }
            let connection = try Connection.load()
            if var receipt = UserDefaults.standard.dictionary(forKey: "voiceStop") as? [String: String],
               let id = receipt["session"] {
                let origin = saved.origin.isEmpty ? connection?.storageID : saved.origin
                if let origin, !origin.isEmpty {
                    receipt["origin"] = origin
                    if stopReceipts[id] == nil { stopReceipts[id] = receipt }
                    saveVoiceStops()
                    UserDefaults.standard.removeObject(forKey: "voiceStop")
                }
            }
            if let connection {
                transport = Transport(connection)
                if ![connection.origin.absoluteString, connection.storageID].contains(saved.origin) {
                    saved = SavedConversation(); saved.origin = connection.storageID; messages = []; chats = []
                }
            }
        } catch { notice = error.localizedDescription }
        VoiceLiveActivityController.shared.bind { [weak self] in await self?.stopVoice() }
    }
    private func updateSystemControls() {
        nowPlaying.update(active: replyOn, paused: snapshot?.paused == true,
                          canPause: snapshot?.canPause == true && pendingPause == nil,
                          togglePause: { [weak self] in Task { await self?.action("pause") } },
                          stop: { [weak self] in Task { await self?.stopVoice() } })
        VoiceLiveActivityController.shared.update(active: voiceOn || voiceStarting, phase: phase,
            muted: snapshot?.muted == true, paused: snapshot?.voice.listeningPaused == true)
    }
    func persist() {
        pendingSave?.cancel(); pendingSave = nil
        do { try save(saved) } catch { notice = "Could not save on this iPhone. Keep your message open." }
    }
    func save(_ value: SavedConversation) throws {
        guard cacheReadable else { throw ConversationError("Saved messages could not be opened. The original file has been kept.") }
        try value.save()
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
            var retryMilliseconds = 0
            while !Task.isCancelled {
                guard let self else { return }
                let started = ContinuousClock.now
                await self.refresh()
                let active = self.voiceOn || self.snapshot?.voice.phase == "thinking" || self.snapshot?.canCancel == true
                let interval = self.connected ? (active ? 450 : 900) : retryMilliseconds
                retryMilliseconds = self.connected ? 0 : min(max(50, retryMilliseconds * 2), 2000)
                try? await Task.sleep(until: started.advanced(by: .milliseconds(interval)), clock: .continuous)
            }
        }
    }
    func foreground(_ active: Bool) {
        if active {
            if !voiceOn && !voiceStarting && !replyOn && !replyStarting { transport?.foreground() }
            if polling != nil { Task { await refresh() } }
            replyRouteChanged(); updateSystemControls(); startPolling()
        }
        else {
            persist()
            navigating?.cancel(); navigating = nil
            if !voiceOn && !voiceStarting && !replyOn && !replyStarting { polling?.cancel(); polling = nil }
        }
    }
    private func updateReplyPreference() {
        let outputs = AVAudioSession.sharedInstance().currentRoute.outputs
        let preferences = UserDefaults.standard.dictionary(forKey: "spokenReplyRoutes") as? [String: Bool] ?? [:]
        speakReplies = !outputs.isEmpty && outputs.allSatisfy {
            preferences[$0.uid] ?? VoiceAudio.automaticallySpeaks(port: $0.portType, name: $0.portName)
        }
    }
    func toggleSpeakReplies() {
        speakReplies.toggle()
        var preferences = UserDefaults.standard.dictionary(forKey: "spokenReplyRoutes") as? [String: Bool] ?? [:]
        for output in AVAudioSession.sharedInstance().currentRoute.outputs { preferences[output.uid] = speakReplies }
        UserDefaults.standard.set(preferences, forKey: "spokenReplyRoutes")
        if !speakReplies { stopSpokenReplies() }
    }
    func replyRouteChanged(disconnected: Bool = false) {
        let route = VoiceAudio.outputRoute
        guard disconnected || replyRoute != route else { return }
        replyRoute = route
        stopSpokenReplies()
        updateReplyPreference()
    }
    private func stopSpokenReplies() {
        spokenMessages.removeAll()
        guard replyOn || replyStarting else { return }
        endVoice()
    }
    func handleSiriRequest() async {
        guard !handlingSiri, ReadAloudRequests.shared.request == nil, connected, !busy, !voiceStarting, !replyStarting,
              saved.chat != nil, snapshot?.chat == saved.chat,
              let request = SiriRequests.shared.pending.first else { return }
        handlingSiri = true; defer { handlingSiri = false }
        guard let action = SiriRequests.shared.consume(id: request.id) else { return }
        switch action {
        case .call: startVoice()
        case .ask(let text): await send(text)
        }
    }
    func connect(_ profile: String) async {
        let profile = profile.trimmingCharacters(in: .whitespacesAndNewlines)
        if !profile.hasPrefix("{") { await pair(profile); return }
        guard !busy, !voiceOn, !voiceStarting, !replyOn, !replyStarting else { return }; busy = true; notice = ""
        defer { busy = false }
        let currentSelection = selection
        do {
            let connection = try Connection.profile(profile)
            var sameMac = transport?.connection.storageID == connection.storageID || saved.origin == connection.storageID
            guard sameMac || (saved.outbox.isEmpty && !saved.drafts.values.contains(where: { !$0.isEmpty }) && (saved.draftFiles?.values.allSatisfy { $0.isEmpty } ?? true)) else {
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
                guard sameMac || (saved.outbox.isEmpty && !saved.drafts.values.contains(where: { !$0.isEmpty }) && (saved.draftFiles?.values.allSatisfy { $0.isEmpty } ?? true)) else {
                    throw ConversationError("Send or remove your saved messages before connecting to a different Mac.")
                }
                // Keep the cache's migrated identity durable before replacing its old credential.
                try save(saved)
                try connection.save()
            } catch { candidate.close(); throw error }
            selection += 1; navigating?.cancel(); navigating = nil
            transport?.close(); transport = candidate
            if !sameMac { saved = SavedConversation(); messages = []; chats = [] }
            saved.origin = connection.storageID; persist()
            snapshot = nil; before = nil; renderedBefore = nil
            await refresh(); startPolling()
        } catch is CancellationError { }
        catch { if !Task.isCancelled, currentSelection == selection { notice = friendly(error) } }
    }

    private func pair(_ text: String) async {
        guard !busy, !voiceOn, !voiceStarting, !replyOn, !replyStarting else { return }
        busy = true; notice = ""
        defer { busy = false }
        let currentSelection = selection
        do {
            let link = try PairingLink(text)
            let connection = try await link.exchange()
            try Task.checkCancellation()
            guard currentSelection == selection else { return }
            try savePairing(connection)
            link.rememberServer()
        } catch is CancellationError { return }
        catch {
            if !Task.isCancelled, currentSelection == selection { notice = friendly(error) }
            return
        }
        // The code is consumed. Keep the valid profile even when its first connection fails.
        let candidate = transport
        do { _ = try await candidate?.verify() }
        catch {
            if transport === candidate, !Task.isCancelled { notice = friendly(error) }
        }
        guard transport === candidate, !Task.isCancelled else { return }
        await refresh(); startPolling()
    }

    func savePairing(_ connection: Connection) throws {
        let sameMac = transport?.connection.storageID == connection.storageID || saved.origin == connection.storageID
        guard sameMac || (saved.outbox.isEmpty && !saved.drafts.values.contains(where: { !$0.isEmpty }) && (saved.draftFiles?.values.allSatisfy { $0.isEmpty } ?? true)) else {
            throw ConversationError("Send or remove your saved messages before connecting to a different Mac.")
        }
        // Keep any legacy cache migration durable before replacing the credential.
        try save(saved)
        try connection.save()
        selection += 1; navigating?.cancel(); navigating = nil
        polling?.cancel(); polling = nil
        transport?.close(); transport = Transport(connection)
        if !sameMac { saved = SavedConversation(); messages = []; chats = [] }
        saved.origin = connection.storageID; persist()
        connected = false; snapshot = nil; before = nil; renderedBefore = nil
    }
    func replacePairingIdentity() {
        guard !busy, !voiceOn, !voiceStarting, !replyOn, !replyStarting else { return }
        do {
            try Connection.replaceIdentity()
            pairingCommand = try Connection.pairingCommand()
            notice = ""
        } catch { notice = friendly(error) }
    }
    var screenOrientation: String? {
        guard let scene = UIApplication.shared.connectedScenes.first(where: {
            $0.session.role == .windowApplication &&
                ($0.activationState == .foregroundActive || $0.activationState == .foregroundInactive)
        }) as? UIWindowScene else { return nil }
        switch scene.interfaceOrientation {
        case .portrait, .portraitUpsideDown: return "portrait"
        case .landscapeLeft, .landscapeRight: return "landscape"
        default: return nil
        }
    }
    func call(_ action: String, _ fields: [String: Any] = [:]) async throws -> [String: Any] {
        guard let transport else { throw ConversationError("Connect to your Mac first.") }
        var request: [String: Any] = ["action": action]
        request["chat"] = saved.chat; request["session"] = sessionID
        request["orientation"] = screenOrientation
        request.merge(fields) { _, new in new }
        return try await transport.api(request)
    }
    func refresh() async {
        guard transport != nil, !openingLink, !voiceStarting, !replyStarting,
              refreshing?.selection != selection || refreshing?.session != sessionID else { return }
        let currentSelection = selection, requestedSession = sessionID, wasVoiceOn = voiceOn || replyOn
        let requestedChat = saved.chat, requestedBefore = before
        let refreshID = UUID()
        refreshing = (refreshID, currentSelection, requestedSession)
        defer {
            if refreshing?.id == refreshID { refreshing = nil }
        }
        do {
            retryVoiceStop()
            if let requestedChat { try await ensureChat(requestedChat) }
            guard refreshing?.id == refreshID, currentSelection == selection, requestedSession == sessionID, !Task.isCancelled else { return }
            var fields: [String: Any] = [:]
            fields["chat"] = requestedChat
            fields["before"] = requestedBefore
            if snapshot?.chat == requestedChat, renderedBefore == requestedBefore, let revision = snapshot?.revision { fields["revision"] = revision }
            let value = try await call("state", fields)
            guard refreshing?.id == refreshID, currentSelection == selection, requestedSession == sessionID, !Task.isCancelled else { return }
            var next = try JSONDecoder().decode(Snapshot.self, from: JSONSerialization.data(withJSONObject: value))
            guard requestedChat == nil || next.chat == requestedChat else { throw ConversationError("Your Mac returned a different conversation. Try again.") }
            if snapshot?.chat == next.chat {
                // These fields are omitted when the conversation revision is unchanged.
                next.heading = next.heading ?? snapshot?.heading
                next.hint = next.hint ?? snapshot?.hint
                next.placeholder = next.placeholder ?? snapshot?.placeholder
                next.visuals = next.visuals ?? snapshot?.visuals
                if next.messages == nil { next.tools = snapshot?.tools }
            }
            if pendingMute != nil || microphoneMuted { next.muted = microphoneMuted }
            else if voiceOn {
                microphoneMuted = next.muted
                audio?.microphone.mute(next.muted)
            }
            if let pendingPause { next.paused = pendingPause }
            let changedChat = saved.chat != next.chat
            if changedChat { stopSpokenReplies(); saved.chat = next.chat; saved.messages = nil; messages = []; before = nil }
            if !chats.contains(where: { $0.id == next.chat }) {
                chats.insert(Chat(id: next.chat, title: next.heading ?? "New chat"), at: 0)
                saved.chats = chats
            }
            if let incoming = next.messages {
                messages = incoming.enumerated().map { index, message in
                    var result = message; result.id = next.start + index
                    return result
                }
                // Reading older pages must not replace the latest offline transcript.
                if before == nil {
                    saved.messages = Array(messages.suffix(30))
                    saved.transcripts[next.chat] = saved.messages
                    saveSoon()
                }
            }
            if wasVoiceOn, voiceOn, ["thinking", "speaking"].contains(next.voice.phase),
                requestedSession == sessionID, value["mine"] as? Bool == true,
               let turn = next.turn, turn != snapshot?.turn, turn != confirmedVoiceTurn,
               next.messages?.contains(where: { $0.speaker == "You" && $0.phoneID == turn }) == true,
               !saved.outbox.contains(where: { $0.id == turn }) {
                confirmedVoiceTurn = turn
                UIImpactFeedbackGenerator(style: .light).impactOccurred()
            }
            // Keep optimistic messages until their replacement transcript is on screen.
            let visibleReceipts = Set(messages.compactMap(\.phoneID) + (next.queue ?? []).map(\.id))
            let delivered = Set(saved.outbox.filter { $0.chat == next.chat && acknowledged.contains($0.id) && visibleReceipts.contains($0.id) }.map(\.id))
            if changedChat || !delivered.isEmpty {
                saved.outbox.removeAll { delivered.contains($0.id) }
                acknowledged.subtract(delivered)
                persist()
                pruneAttachmentFiles()
            }
            if let current = snapshot, let stamp = current.voiceStamp, let incoming = next.voiceStamp, incoming < stamp,
               requestedSession != nil, current.chat == next.chat {
                next.voice = current.voice
                next.voiceStamp = stamp
            }
            snapshot = next
            if let cancellingTurn, next.turn != cancellingTurn { self.cancellingTurn = nil }
            if let pending = awaitingReply[next.chat] {
                // The matching receipt transfers progress to server state, including
                // empty completion or a Stop from another device that clears turn.
                if messages.contains(where: { $0.phoneID?.caseInsensitiveCompare(pending) == .orderedSame }) ||
                    next.queue?.contains(where: { $0.id.caseInsensitiveCompare(pending) == .orderedSame }) == true {
                    awaitingReply[next.chat] = nil
                }
            }
            renderedBefore = before
            connectionNotice = ""
            connected = true
            if wasVoiceOn, voiceOn || replyOn, requestedSession == sessionID, value["mine"] as? Bool != true {
                await stopVoice()
            }
            await flush()
        } catch {
            if refreshing?.id == refreshID, currentSelection == selection, requestedSession == sessionID, !Task.isCancelled {
                connected = false
                if !voiceOn, !retryableTransportError(error) { connectionNotice = friendly(error) }
            }
        }
    }
    func page(before: Int?) async {
        guard !busy, connected, before != self.before, before.map({ $0 > 0 }) ?? true else { return }
        busy = true; defer { busy = false }
        refreshing = nil; self.before = before
        let currentSelection = selection
        await refresh()
        if selection == currentSelection { self.before = renderedBefore }
    }
    func history(more: Bool = false) async {
        let currentTransport = transport, currentSelection = selection
        do {
            let result = try await call("list", more ? ["after": chatNext ?? ""] : [:])
            guard transport === currentTransport, selection == currentSelection, !Task.isCancelled else { return }
            let loaded = try JSONDecoder().decode([Chat].self, from: JSONSerialization.data(withJSONObject: result["chats"] ?? []))
            let local = chats.filter { item in saved.pendingChats.contains(item.id) && !loaded.contains(where: { $0.id == item.id }) }
            chats = more ? chats + loaded.filter { item in !chats.contains { $0.id == item.id } } : local + loaded
            saved.chats = chats; saveSoon()
            chatNext = result["next"] as? String
        } catch {
            if transport === currentTransport, selection == currentSelection, !Task.isCancelled {
                if retryableTransportError(error) { connected = false }
                else { notice = friendly(error) }
            }
        }
    }
    func select(_ chat: String?) async {
        let id = chat ?? UUID().uuidString
        var next = saved
        next.chat = id; next.messages = next.transcripts[id]
        if chat == nil {
            next.pendingChats.append(id)
            next.chats.insert(Chat(id: id, title: "New chat"), at: 0)
        }
        do {
            try save(next)
        } catch { notice = "Could not save this conversation on your iPhone. Try again."; return }
        _ = endVoice()
        selection += 1; navigating?.cancel(); refreshing = nil
        pendingSave?.cancel(); pendingSave = nil
        saved = next; chats = next.chats
        messages = (next.messages ?? []).enumerated().map { index, message in
            var message = message; message.id = index; return message
        }
        snapshot = nil; before = nil; renderedBefore = nil; showChats = false; notice = ""; cancellingTurn = nil
        guard transport != nil else { return }
        let currentTransport = transport, currentSelection = selection
        navigating = Task {
            await refresh()
            guard transport === currentTransport, selection == currentSelection, !Task.isCancelled else { return }
            await history()
        }
    }
    func ensureChat(_ chat: String) async throws {
        guard saved.pendingChats.contains(chat) else { return }
        let currentTransport = transport
        let result = try await call("new", ["chat": chat, "message": chat, "session": NSNull()])
        try Task.checkCancellation()
        guard transport === currentTransport else { throw CancellationError() }
        guard result["chat"] as? String == chat else { throw ConversationError("Update Hey Boss on your Mac to create this saved conversation.") }
        var next = saved; next.pendingChats.removeAll { $0 == chat }
        try save(next); saved = next
    }
    @discardableResult
    func open(_ link: ConversationLink) async -> Bool {
        guard !busy, !voiceOn, !voiceStarting, !replyOn, !replyStarting, !handlingSiri,
              SiriRequests.shared.pending.isEmpty, ReadAloudRequests.shared.request == nil, sending == nil,
              let currentTransport = transport else { return false }
        guard link.matches(connection: currentTransport.connection) else {
            notice = "This conversation belongs to a different Mac."
            return false
        }
        busy = true; openingLink = true
        defer { busy = false; openingLink = false }
        selection += 1; refreshing = nil; navigating?.cancel(); navigating = nil
        let currentSelection = selection
        do {
            try save(saved)
            let value = try await currentTransport.api(["action": "state", "chat": link.chat, "format": "markdown"])
            guard transport === currentTransport, selection == currentSelection, !Task.isCancelled else { return false }
            guard SiriRequests.shared.pending.isEmpty, ReadAloudRequests.shared.request == nil,
                  !handlingSiri, !voiceOn, !voiceStarting, !replyOn, !replyStarting else { return false }
            let state = try JSONDecoder().decode(Snapshot.self, from: JSONSerialization.data(withJSONObject: value))
            guard UUID(uuidString: state.chat) == UUID(uuidString: link.chat) else {
                throw ConversationError("This conversation is no longer available on your Mac.")
            }
            let incoming = (state.messages ?? []).enumerated().map { index, message in
                var message = message; message.id = state.start + index; return message
            }
            var next = saved
            next.chat = state.chat; next.messages = Array(incoming.suffix(30))
            try save(next)
            saved = next; messages = incoming; snapshot = state
            before = nil; renderedBefore = nil; connected = true
            showChats = false; showSettings = false; notice = ""; connectionNotice = ""
            return true
        } catch {
            if transport === currentTransport, selection == currentSelection, !Task.isCancelled { notice = friendly(error) }
            return false
        }
    }
    private var consumedSuggestion: String?
    var replyActive: Bool {
        guard let snapshot, snapshot.chat == saved.chat, snapshot.turn != nil else { return false }
        return snapshot.canCancel == true
    }
    var replyInProgress: Bool {
        guard let snapshot, snapshot.chat == saved.chat else { return false }
        return replyActive || snapshot.approval != nil || snapshot.voice.processing == true ||
            ["thinking", "speaking"].contains(snapshot.voice.phase) || (snapshot.paused && snapshot.canPause)
    }
    var responseStatus: String? {
        guard let chat = saved.chat else { return nil }
        if cancellingTurn != nil { return connected ? "Stopping…" : "Reconnecting to stop…" }
        let pending = saved.outbox.filter { item in
            item.chat == chat && item.error == nil &&
                !messages.contains(where: { $0.phoneID?.caseInsensitiveCompare(item.id) == .orderedSame }) &&
                snapshot?.queue?.contains(where: { $0.id.caseInsensitiveCompare(item.id) == .orderedSame }) != true
        }
        if !connected {
            if !pending.isEmpty { return "Saved on iPhone" }
            return nil
        }
        if !pending.isEmpty, saved.outbox.contains(where: { $0.chat == chat && $0.error != nil }) {
            return "Retry or remove the failed message to continue."
        }
        if pending.contains(where: { $0.id == uploadingMessage }) { return "Uploading…" }
        if pending.contains(where: { !acknowledged.contains($0.id) }) { return "Sending…" }
        if snapshot?.approval != nil { return "Needs approval" }
        if snapshot?.paused == true && replyInProgress { return "Reply paused" }
        if snapshot?.voice.phase == "speaking" || (replyOn && playbackRunning) { return "Speaking" }
        if let turn = awaitingReply[chat], snapshot?.turn?.caseInsensitiveCompare(turn) != .orderedSame { return "Sending…" }
        if replyInProgress {
            if snapshot?.tools?.contains(where: { $0.state == "Running" }) == true { return "Working…" }
            return "Thinking…"
        }
        if awaitingReply[chat] != nil { return "Sending…" }
        return importingAttachments ? "Importing attachments…" : nil
    }
    var suggestedMessage: Snapshot.Suggestion? {
        guard connected, !busy, !voiceOn, !voiceStarting, !replyStarting, !playbackRunning, snapshot?.chat == saved.chat,
              draftAttachments.isEmpty, !importingAttachments,
              snapshot?.canSend == true, !replyInProgress, snapshot?.paused != true, snapshot?.voice.phase == "idle",
              draft.isEmpty,
              !saved.outbox.contains(where: { $0.chat == saved.chat }), snapshot?.queue?.isEmpty != false,
              let suggestion = snapshot?.suggestion, !suggestion.text.isEmpty, suggestion.id != consumedSuggestion else { return nil }
        return suggestion
    }
    func send(_ requestedText: String? = nil) async {
        guard requestedText != nil || !importingAttachments else { return }
        let offered = requestedText == nil ? suggestedMessage : nil
        let text = (offered?.text ?? requestedText ?? draft).trimmingCharacters(in: .whitespacesAndNewlines)
        let files = requestedText == nil ? draftAttachments : []
        guard let chat = saved.chat, !text.isEmpty || !files.isEmpty else { return }
        let item = OutboxMessage(chat: chat, text: text, files: files.isEmpty ? nil : files)
        var next = saved; next.outbox.append(item)
        if requestedText == nil { next.drafts[chat] = nil; next.draftFiles?[chat] = nil }
        do {
            try save(next); saved = next; pendingSave?.cancel(); pendingSave = nil
            if speakReplies, !voiceOn, !voiceStarting { spokenMessages.insert(item.id) }
            awaitingReply[chat] = item.id
            if snapshot?.chat == chat { consumedSuggestion = snapshot?.suggestion?.id }
            notice = ""
            if requestedText != nil {
                await sending?.value
                await flush(); await refresh()
            } else { Task { await flush(); await refresh() } }
        }
        catch { notice = "Could not save your message. It is still in the composer." }
    }
    private func flush() async {
        guard connected, !busy, sending == nil, !saved.outbox.isEmpty, let currentTransport = transport else { return }
        let task = Task {
            var blockedChats = Set(saved.outbox.filter { $0.error != nil }.map(\.chat))
            for item in saved.outbox where item.error == nil && !acknowledged.contains(item.id) {
                if busy || Task.isCancelled { break }
                if blockedChats.contains(item.chat) { continue }
                do {
                    try await ensureChat(item.chat)
                    let state = try await call("state", ["chat": item.chat])
                    guard transport === currentTransport, !Task.isCancelled else { break }
                    guard state["chat"] as? String == item.chat else {
                        throw ConversationError("Open this chat on your Mac, then retry the message.")
                    }
                    guard state["queuedSend"] as? Bool == true else {
                        throw ConversationError("Update Hey Boss on your Mac, then retry the message.")
                    }
                    guard state["canSend"] as? Bool == true else {
                        throw ConversationError("Your Mac can’t accept this message. Open its chat on your Mac, then retry.")
                    }
                    if busy || Task.isCancelled { break }
                    let currentSelection = selection
                    if item.files?.isEmpty == false { uploadingMessage = item.id }
                    try await uploadAttachments(item, transport: currentTransport)
                    if uploadingMessage == item.id { uploadingMessage = nil }
                    guard transport === currentTransport, selection == currentSelection, !busy, !Task.isCancelled else { break }
                    if spokenMessages.contains(item.id), item.chat == saved.chat, speakReplies, !voiceOn, !voiceStarting {
                        await startSpokenReplies()
                    }
                    guard transport === currentTransport, selection == currentSelection, !Task.isCancelled else { break }
                    let speak = spokenMessages.contains(item.id) && item.chat == saved.chat && replyOn && speakReplies
                    let result = try await call("queue", ["chat": item.chat, "message": item.id, "text": item.text, "files": (item.files ?? []).map(\.id), "speakReply": speak])
                    guard transport === currentTransport, !Task.isCancelled else { break }
                    guard (result["accepted"] as? String)?.lowercased() == item.id.lowercased() else {
                        throw ConversationError("Your Mac didn’t confirm this message. Retry to check its delivery safely.")
                    }
                    acknowledged.insert(item.id)
                    spokenMessages.remove(item.id)
                    notice = ""
                    if !busy, selection == currentSelection {
                        refreshing = nil // Discard polls captured before this acknowledgement.
                        await refresh()
                    }
                } catch {
                    if uploadingMessage == item.id { uploadingMessage = nil }
                    guard transport === currentTransport, !Task.isCancelled else { break }
                    if retryableTransportError(error) { connected = false; break }
                    if let index = saved.outbox.firstIndex(where: { $0.id == item.id }) {
                        saved.outbox[index].error = friendly(error)
                        awaitingReply[item.chat] = nil
                        persist()
                    }
                    blockedChats.insert(item.chat)
                }
            }
        }
        sending = task; await task.value; sending = nil
    }
    func retryMessage(_ id: String) async {
        guard let index = saved.outbox.firstIndex(where: { $0.id == id }) else { return }
        var next = saved
        next.outbox[index].error = nil
        do { try save(next); saved = next }
        catch { notice = "Could not save your retry. Try again."; return }
        awaitingReply[next.outbox[index].chat] = id
        await refresh()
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
        let currentSelection = selection
        // Reconcile an uncertain send before removing its durable local receipt.
        await sending?.value
        guard transport === currentTransport, selection == currentSelection, !Task.isCancelled else { return }
        do {
            var alreadyStarted = false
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
                guard result["chat"] as? String == chat, result["cancelled"] is Bool else {
                    throw ConversationError("Your Mac has not confirmed removal. Try again.")
                }
                alreadyStarted = result["cancelled"] as? Bool == false
                refreshing = nil // Discard polls captured before the queue changed.
            }
            var next = saved
            next.outbox.removeAll { $0.id.caseInsensitiveCompare(id) == .orderedSame && $0.chat == chat }
            try save(next); saved = next
            pruneAttachmentFiles()
            if awaitingReply[chat]?.caseInsensitiveCompare(id) == .orderedSame { awaitingReply[chat] = nil }
            if snapshot?.chat == chat { snapshot?.queue?.removeAll { $0.id.caseInsensitiveCompare(id) == .orderedSame } }
            notice = ""; await refresh()
            if alreadyStarted, transport === currentTransport, selection == currentSelection {
                notice = snapshot?.turn?.caseInsensitiveCompare(id) == .orderedSame && replyActive
                    ? "This message already started. Use Stop reply to stop it."
                    : "This message has already been sent."
            }
        } catch {
            if transport === currentTransport, selection == currentSelection, !Task.isCancelled {
                if retryableTransportError(error) { connected = false }
                else { notice = friendly(error) }
            }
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
            refreshing = nil
            notice = ""; await refresh()
        } catch {
            if transport === currentTransport, selection == currentSelection, !Task.isCancelled {
                if retryableTransportError(error) { connected = false }
                else { notice = friendly(error) }
            }
        }
    }
    func action(_ action: String, _ fields: [String: Any] = [:]) async {
        let deciding = action == "allow" || action == "decline"
        if deciding {
            guard !busy, let approval = snapshot?.approval, fields["text"] as? String == approval.id else { return }
            busy = true
        }
        defer { if deciding { busy = false } }
        let currentTransport = transport, currentSelection = selection, requestedSession = sessionID
        var fields = fields
        var cancelledTurn: String?
        if action == "cancel" {
            guard replyActive, cancellingTurn == nil, let turn = snapshot?.turn else { return }
            fields["message"] = turn
            cancelledTurn = turn
            cancellingTurn = turn
        }
        defer { if let cancelledTurn, cancellingTurn == cancelledTurn { cancellingTurn = nil } }
        if action == "interrupt", snapshot?.voice.interrupt != true && snapshot?.interruptLabel == nil { return }
        if action == "pause" {
            guard pendingPause == nil, snapshot?.canPause == true else { return }
            let previous = snapshot?.paused == true
            pendingPause = !previous; snapshot?.paused = !previous
            defer {
                if sessionID == requestedSession, selection == currentSelection, transport === currentTransport {
                    pendingPause = nil; updateSystemControls()
                }
            }
            do {
                _ = try await call(action, fields)
                guard sessionID == requestedSession, selection == currentSelection, transport === currentTransport, !Task.isCancelled else { return }
                refreshing = nil; pendingPause = nil
                notice = ""; await refresh()
            } catch {
                guard sessionID == requestedSession, selection == currentSelection, transport === currentTransport, !Task.isCancelled else { return }
                refreshing = nil; pendingPause = nil; snapshot?.paused = previous
                notice = friendly(error)
            }
            return
        }
        if action == "finish", phase != "recording" { return }
        if action == "mute" {
            guard voiceOn || voiceStarting else { return }
            var serverMuted = microphoneMuted
            microphoneMuted.toggle()
            snapshot?.muted = microphoneMuted
            // Mute drops capture immediately; unmute buffers until the Mac confirms.
            audio?.microphone.mute(microphoneMuted)
            guard !voiceStarting, pendingMute == nil, let engine = audio, let id = requestedSession else { return }
            do {
                while serverMuted != microphoneMuted {
                    let target = microphoneMuted
                    pendingMute = target
                    fields["muted"] = target
                    var result = try await call(action, fields)
                    guard sessionID == id, audio === engine, selection == currentSelection, transport === currentTransport, !Task.isCancelled else { return }
                    if result["muted"] == nil {
                        // Older Macs return no mute receipt. Keep PCM buffered
                        // until their state confirms whether capture is allowed.
                        result = try await call("state", ["session": id])
                    }
                    guard sessionID == id, audio === engine, selection == currentSelection, transport === currentTransport, !Task.isCancelled else { return }
                    guard let confirmed = result["muted"] as? Bool else { throw ConversationError("Your Mac couldn’t confirm the microphone change. Start voice again.") }
                    if confirmed != target, confirmed != microphoneMuted {
                        if microphoneMuted {
                            pendingMute = nil; refreshing = nil
                            notice = "Your microphone is muted on this iPhone. Your Mac hasn’t confirmed the change."
                            return
                        }
                        throw ConversationError("Your Mac couldn’t unmute the microphone. Start voice again.")
                    }
                    serverMuted = confirmed
                }
                pendingMute = nil
                refreshing = nil // Discard state captured before the confirmed mute change.
                notice = ""
                await refresh()
            } catch {
                guard sessionID == id, audio === engine, selection == currentSelection, transport === currentTransport, !Task.isCancelled else { return }
                await stopVoice()
                if !voiceStarting, audio == nil, sessionID == nil, selection == currentSelection, transport === currentTransport {
                    if retryableTransportError(error) { connected = false }
                    else { notice = friendly(error) }
                }
            }
            return
        }
        do {
            var result: [String: Any]
            var retryMilliseconds = 250
            while true {
                guard selection == currentSelection, sessionID == requestedSession, transport === currentTransport, !Task.isCancelled else { return }
                if let cancelledTurn, snapshot?.turn != cancelledTurn { return }
                do {
                    result = try await call(action, fields)
                    break
                } catch {
                    // Cancel is scoped to one turn on the Mac. A lost receipt may
                    // be retried; toggles and other actions cannot be replayed.
                    guard cancelledTurn != nil, retryableTransportError(error) else { throw error }
                    guard selection == currentSelection, sessionID == requestedSession, transport === currentTransport, !Task.isCancelled else { return }
                    if let cancelledTurn, snapshot?.turn != cancelledTurn { return }
                    connected = false
                    try await Task.sleep(for: .milliseconds(retryMilliseconds))
                    retryMilliseconds = min(retryMilliseconds * 2, 2000)
                }
            }
            guard selection == currentSelection, sessionID == requestedSession, transport === currentTransport, !Task.isCancelled else { return }
            if let cancelledTurn, snapshot?.turn != cancelledTurn { return }
            if (deciding || cancelledTurn != nil), result["stale"] as? Bool == true {
                refreshing = nil
                await refresh()
                guard selection == currentSelection, sessionID == requestedSession, transport === currentTransport else { return }
                if let cancelledTurn, snapshot?.turn != cancelledTurn { return }
                notice = "The reply changed. Check its current state before trying again."
                return
            }
            if deciding || cancelledTurn != nil { refreshing = nil }
            if let cancelledTurn, let chat = saved.chat, awaitingReply[chat] == cancelledTurn { awaitingReply[chat] = nil }
            notice = ""; await refresh()
        } catch {
            if deciding, snapshot?.approval?.id != fields["text"] as? String { return }
            if let cancelledTurn, snapshot?.turn != cancelledTurn { return }
            if selection == currentSelection, sessionID == requestedSession, transport === currentTransport, !Task.isCancelled {
                if retryableTransportError(error) {
                    connected = false
                    if deciding || cancelledTurn != nil { notice = "Couldn’t reach your Mac. Reconnect, then try again." }
                }
                else { notice = friendly(error) }
            }
        }
    }
    private func startSpokenReplies() async {
        guard ReadAloudRequests.shared.request == nil, let currentTransport = transport, speakReplies, connected, !voiceOn, !voiceStarting, !replyStarting, !replyOn,
              let chat = saved.chat else { return }
        guard snapshot?.supportsSpokenReplies == true else {
            spokenMessages.removeAll()
            notice = "Update Hey Boss on your Mac to speak replies."
            return
        }
        let currentSelection = selection, route = replyRoute
        replyStarting = true
        let engine = await VoiceAudio()
        guard replyStarting, speakReplies, route == replyRoute, selection == currentSelection,
              transport === currentTransport, !voiceOn, !voiceStarting, !Task.isCancelled else {
            await engine.stop(); return
        }
        audio = engine
        let id = UUID().uuidString
        do {
            try await engine.start(playbackOnly: true)
            guard audio === engine, replyStarting, speakReplies, route == replyRoute,
                  transport === currentTransport, selection == currentSelection, !Task.isCancelled else { throw CancellationError() }
            retryVoiceStop()
            guard audio === engine, replyStarting, speakReplies, route == replyRoute,
                  transport === currentTransport, selection == currentSelection, !Task.isCancelled else { throw CancellationError() }
            sessionID = id
            stopReceipts[id] = ["chat": chat, "session": id, "origin": currentTransport.connection.storageID]
            saveVoiceStops()
            let ready = try await call("start", ["chat": chat, "playbackOnly": true])
            guard audio === engine, replyStarting, sessionID == id, speakReplies, route == replyRoute,
                  transport === currentTransport, selection == currentSelection, !Task.isCancelled else { throw CancellationError() }
            guard ready["playbackOnly"] as? Bool == true else { throw ConversationError("Update Hey Boss on your Mac to speak replies.") }
            replyStarting = false; replyOn = true
            pumping = Task { await pump(engine, id: id, chat: chat, inputBytes: 0) }
        } catch {
            guard audio === engine else { await engine.stop(); return }
            await stopVoice()
            if !(error is CancellationError), transport === currentTransport, selection == currentSelection,
               audio == nil, !voiceStarting { notice = friendly(error) }
        }
    }
    func startVoice() {
        guard ReadAloudRequests.shared.request == nil, !openingLink, let currentTransport = transport, !voiceOn, !voiceStarting, let chat = saved.chat else { return }
        if replyOn || replyStarting || audio != nil {
            let engine = audio, currentSelection = selection
            Task {
                guard audio === engine, selection == currentSelection, !voiceOn, !voiceStarting else { return }
                await stopVoice()
                guard selection == currentSelection, !Task.isCancelled else { return }
                startVoice()
            }
            return
        }
        spokenMessages.removeAll()
        let currentSelection = selection
        voiceStarting = true; captureLimitReached = false; notice = ""
        microphoneMuted = false; snapshot?.muted = false
        UIImpactFeedbackGenerator(style: .soft).impactOccurred()
        UIApplication.shared.isIdleTimerDisabled = true
        retryVoiceStop()
        starting = Task {
            guard !Task.isCancelled else { return }
            let currentStart = starting
            let engine = await VoiceAudio { [weak self] playing in
                guard let self, self.starting == currentStart else { return }
                self.playbackRunning = playing
            }
            guard !Task.isCancelled, voiceStarting, audio == nil,
                  transport === currentTransport, selection == currentSelection else {
                if starting == currentStart {
                    starting = nil; voiceStarting = false; microphoneMuted = false
                    UIApplication.shared.isIdleTimerDisabled = false
                }
                await engine.stop(); return
            }
            engine.microphone.mute(microphoneMuted); audio = engine
            let id = UUID().uuidString
            do {
                try await engine.start()
                guard !Task.isCancelled, audio === engine, voiceStarting, sessionID == nil,
                      transport === currentTransport, selection == currentSelection else { throw CancellationError() }
                captureRunning = true
                // Keep capture healthy even when creating the chat or starting
                // the server takes longer than a route reconfiguration.
                pumping = Task {
                    do {
                        while voiceStarting, audio === engine, !Task.isCancelled {
                            _ = try await engine.recoverIfNeeded()
                            guard !Task.isCancelled, audio === engine else { return }
                            updateCaptureLimit(engine)
                            try await Task.sleep(for: .milliseconds(65))
                        }
                    } catch {
                        guard !Task.isCancelled, audio === engine else { return }
                        endVoice()
                        notice = friendly(error)
                    }
                }
                sessionID = id
                // Save before Start; a crash can leave an accepted session on the Mac.
                stopReceipts[id] = ["chat": chat, "session": id, "origin": currentTransport.connection.storageID]
                saveVoiceStops()
                var ready: [String: Any] = [:]
                var retryMilliseconds = 65
                repeat {
                    guard !Task.isCancelled, audio === engine, sessionID == id,
                          transport === currentTransport, selection == currentSelection else { throw CancellationError() }
                    do {
                        try await ensureChat(chat)
                        guard !Task.isCancelled, audio === engine, sessionID == id,
                              transport === currentTransport, selection == currentSelection else { throw CancellationError() }
                        ready = try await call("start", ["chat": chat, "session": id, "duplex": true, "keepRecording": true])
                        retryMilliseconds = 65
                    }
                    catch {
                        guard retryableTransportError(error) else { throw error }
                        ready = ["pending": true]
                        retryMilliseconds = min(max(250, retryMilliseconds * 2), 2000)
                    }
                    if ready["pending"] as? Bool == true { try await Task.sleep(for: .milliseconds(retryMilliseconds)) }
                } while ready["pending"] as? Bool == true
                guard !Task.isCancelled, audio === engine, sessionID == id,
                      transport === currentTransport, selection == currentSelection else { throw CancellationError() }
                if ready["ended"] as? Bool == true { throw CancellationError() }
                guard ready["duplex"] as? Bool == true, ready["inputAcknowledged"] as? Bool == true else { throw ConversationError("Update Hey Boss on your Mac to start voice.") }
                let inputBytes = min(131072, max(4, ready["inputBytes"] as? Int ?? 16384)) / 4 * 4
                try Task.checkCancellation()
                snapshot?.voiceStamp = nil
                snapshot?.voice = Snapshot.Voice(phase: "listening", message: "Listening", interrupt: false, listeningPaused: false)
                snapshot?.paused = false; snapshot?.canPause = false; snapshot?.interruptLabel = nil
                var serverMuted = false
                while serverMuted != microphoneMuted {
                    let target = microphoneMuted
                    var result = try await call("mute", ["chat": chat, "session": id, "muted": target])
                    guard !Task.isCancelled, audio === engine, sessionID == id,
                          transport === currentTransport, selection == currentSelection else { throw CancellationError() }
                    if result["muted"] == nil { result = try await call("state", ["chat": chat, "session": id]) }
                    guard !Task.isCancelled, audio === engine, sessionID == id,
                          transport === currentTransport, selection == currentSelection else { throw CancellationError() }
                    guard let confirmed = result["muted"] as? Bool else { throw ConversationError("Your Mac couldn’t confirm the microphone change. Start voice again.") }
                    if confirmed != target, confirmed != microphoneMuted {
                        if microphoneMuted {
                            notice = "Your microphone is muted on this iPhone. Your Mac hasn’t confirmed the change."
                            break
                        }
                        throw ConversationError("Your Mac couldn’t unmute the microphone. Start voice again.")
                    }
                    serverMuted = confirmed
                }
                voiceStarting = false; voiceOn = true; reconnecting = false
                pumping?.cancel()
                pumping = Task { await pump(engine, id: id, chat: chat, inputBytes: inputBytes) }
                await refresh()
            } catch {
                guard audio === engine else { await engine.stop(); return }
                starting = nil
                await stopVoice()
                if !(error is CancellationError), !voiceStarting, audio == nil, sessionID == nil,
                   transport === currentTransport, selection == currentSelection { notice = friendly(error) }
            }
        }
    }
    private func updateCaptureLimit(_ engine: VoiceAudio) {
        let pausedNotice = "Microphone paused at the offline recording limit. Keep voice open to send buffered speech and hear the reply."
        let resumedNotice = "Buffered speech sent. Microphone resumed."
        let paused = engine.microphone.captureLimitReached
        if paused, !captureLimitReached, notice.isEmpty || notice == resumedNotice {
            notice = pausedNotice
        } else if !paused, captureLimitReached, !microphoneMuted, pendingMute == nil {
            if notice.isEmpty || notice == pausedNotice { notice = resumedNotice }
        }
        captureLimitReached = paused
    }
    private func pump(_ engine: VoiceAudio, id: String, chat: String, inputBytes: Int) async {
        var retryMilliseconds = 0
        var finishedQuiet = false
        while !Task.isCancelled && sessionID == id && audio === engine && (voiceOn || replyOn) {
            do {
                updateCaptureLimit(engine)
                let nextExchange = ContinuousClock.now.advanced(by: .milliseconds(65))
                _ = try await engine.recoverIfNeeded()
                guard !Task.isCancelled, sessionID == id, audio === engine else { return }
                let position = await engine.position
                guard !Task.isCancelled, sessionID == id, audio === engine else { return }
                // A muted server acknowledges and discards PCM. Keep the first
                // unmuted words local until the control request is confirmed.
                audioPlaying = position.received > position.played
                let (pcm, input) = try inputBytes > 0 && pendingMute == nil ? engine.microphone.take(maxBytes: inputBytes) : (Data(), 0)
                var fields: [String: Any] = ["chat": chat, "session": id, "generation": position.generation, "played": position.played, "received": position.received, "playbackMilliseconds": 3000]
                if !pcm.isEmpty { fields["pcm"] = pcm.base64EncodedString(); fields["input"] = input }
                fields["voiceStamp"] = snapshot?.voiceStamp
                let response = try await call("exchange", fields)
                guard !Task.isCancelled, sessionID == id, audio === engine else { return }
                if response["ended"] as? Bool == true {
                    pumping = nil
                    await stopVoice(); await refresh(); return
                }
                let acknowledged = response["input"] as? Int ?? 0
                if inputBytes > 0 {
                    guard response["input"] as? Int != nil else { throw ConversationError("Your Mac couldn’t confirm the audio. Start voice again.") }
                    try engine.microphone.acknowledge(acknowledged)
                }
                // Use the existing audio exchange to refresh on turn boundaries
                // without waiting for the next 450 ms poll or blocking audio.
                if let delta = response["voiceState"] as? [String: Any],
                   let voice = delta["voice"] as? [String: Any],
                   let stamp = delta["voiceStamp"] as? Int, stamp > (snapshot?.voiceStamp ?? -1),
                   let state = try? JSONDecoder().decode(Snapshot.Voice.self, from: JSONSerialization.data(withJSONObject: voice)) {
                    let changed = state.phase != snapshot?.voice.phase
                    snapshot?.voice = state
                    snapshot?.voiceStamp = stamp
                    if changed { Task { await self.refresh() } }
                }
                if snapshot?.voice.phase != "recording" || microphoneMuted {
                    finishedQuiet = false
                } else if !finishedQuiet, acknowledged == input, response["voiceState"] == nil,
                          engine.microphone.acknowledgedQuiet {
                    // Keep the call open. Only finish the current utterance.
                    _ = try await call("finish", ["chat": chat, "session": id])
                    guard !Task.isCancelled, sessionID == id, audio === engine else { return }
                    finishedQuiet = true
                    Task { await self.refresh() }
                }
                let recovered = try await engine.recoverIfNeeded()
                guard !Task.isCancelled, sessionID == id, audio === engine else { return }
                if !recovered {
                    try await engine.playback(response)
                    guard !Task.isCancelled, sessionID == id, audio === engine else { return }
                }
                engine.microphone.mute(inputBytes == 0 || microphoneMuted)
                reconnecting = false; connected = true
                retryMilliseconds = 0
                // Pace blocked input too; network time is part of the interval.
                if inputBytes == 0 || acknowledged != input || engine.microphone.queuedBytes < inputBytes { try await Task.sleep(until: nextExchange, clock: .continuous) }
            } catch {
                if Task.isCancelled || sessionID != id || audio !== engine { return }
                if let failure = error as? ConversationError, !failure.retryable {
                    let currentTransport = transport, currentSelection = selection
                    pumping = nil
                    await stopVoice()
                    if !voiceStarting, audio == nil, sessionID == nil, transport === currentTransport, selection == currentSelection { notice = friendly(error) }
                    return
                }
                connected = false; reconnecting = true
                try? await Task.sleep(for: .milliseconds(retryMilliseconds))
                retryMilliseconds = min(max(50, retryMilliseconds * 2), 2000)
            }
        }
    }
    @discardableResult func endVoice() -> Task<Void, Never> {
        let engine = audio, id = sessionID
        let receipt = id.flatMap { stopReceipts[$0] }
        let currentTransport = transport, currentSelection = selection
        starting?.cancel(); starting = nil; pumping?.cancel(); pumping = nil
        pendingMute = nil; pendingPause = nil
        captureLimitReached = false
        engine?.microphone.mute(true)
        confirmedVoiceTurn = nil
        audio = nil; sessionID = nil; voiceStarting = false; voiceOn = false; reconnecting = false
        captureRunning = false; playbackRunning = false; microphoneMuted = false
        spokenMessages.removeAll()
        replyStarting = false; replyOn = false
        UIApplication.shared.isIdleTimerDisabled = false
        return Task {
            async let stopped: Void? = engine?.stop()
            if let receipt, let currentTransport {
                do { try await finishStop(receipt, using: currentTransport) }
                catch {
                    if id.flatMap({ stopReceipts[$0] }) == receipt, sessionID == nil, !voiceStarting, transport === currentTransport, selection == currentSelection {
                        if !retryableTransportError(error) { notice = friendly(error) }
                    }
                }
            }
            _ = await stopped
            if audio == nil, sessionID == nil { audioPlaying = false }
        }
    }
    func stopVoice() async { await endVoice().value }
    private func saveVoiceStops() {
        if stopReceipts.isEmpty { UserDefaults.standard.removeObject(forKey: "voiceStops") }
        else { UserDefaults.standard.set(stopReceipts, forKey: "voiceStops") }
    }
    func retryVoiceStop() {
        guard let transport else { return }
        // The live session's receipt is for crash recovery, not a pending End.
        for (id, receipt) in stopReceipts where id != sessionID && receipt["origin"] == transport.connection.storageID {
            Task { try? await finishStop(receipt, using: transport) }
        }
    }
    private func finishStop(_ receipt: [String: String], using currentTransport: Transport) async throws {
        guard let id = receipt["session"], stopReceipts[id] == receipt,
              receipt["origin"] == currentTransport.connection.storageID else { return }
        let task: Task<Void, Error>
        if let pending = stopping[id] { task = pending }
        else {
            task = Task {
                var fields: [String: Any] = ["session": id]
                fields["chat"] = receipt["chat"]
                fields["action"] = "stop"
                do { _ = try await currentTransport.api(fields) }
                catch where ["Voice session ended.", "Chat not found."].contains(error.localizedDescription) { }
            }
            stopping[id] = task
        }
        defer { if stopping[id] == task { stopping[id] = nil } }
        try await task.value
        guard stopReceipts[id] == receipt else { return }
        stopReceipts[id] = nil
        saveVoiceStops()
    }
    func interrupted() {
        stopSpokenReplies()
        guard voiceOn || voiceStarting else { return }
        endVoice()
    }
    func disconnect() async {
        selection += 1; navigating?.cancel(); navigating = nil
        let currentTransport = transport, currentSelection = selection
        sending?.cancel()
        await stopVoice()
        guard transport === currentTransport, selection == currentSelection, !Task.isCancelled else { return }
        polling?.cancel(); polling = nil
        do {
            if FileManager.default.fileExists(atPath: SavedConversation.url.path) { try FileManager.default.removeItem(at: SavedConversation.url) }
            cacheReadable = true
            try Connection.forget(); transport?.close(); transport = nil; snapshot = nil; before = nil; renderedBefore = nil; messages = []; chats = []; chatNext = nil; connected = false
            saved = SavedConversation(); acknowledged.removeAll(); awaitingReply.removeAll(); cancellingTurn = nil; persist(); notice = ""; connectionNotice = ""; showSettings = false
            pruneAttachmentFiles()
        } catch { notice = friendly(error) }
    }
    func friendly(_ error: Error) -> String {
        if retryableTransportError(error) { return "Couldn’t reach your Mac. Check that it’s awake and try again." }
        if let failure = error as? ConversationError { return failure.message }
        if error is DecodingError { return "Your Mac’s reply couldn’t be read. Try again." }
        let ns = error as NSError
        if ns.domain == NSURLErrorDomain {
            if [-1200, -1201, -1202, -1203].contains(ns.code) { return "Could not verify the secure connection. Copy a fresh profile from your Mac." }
            return "Couldn’t reach your Mac. Check that it’s awake and try again."
        }
        if ns.domain == NSOSStatusErrorDomain || ns.domain == AVFoundationErrorDomain { return "Audio is unavailable. Try starting voice again." }
        return error.localizedDescription
    }
    private func retryableTransportError(_ error: Error) -> Bool {
        if let failure = error as? ConversationError { return failure.retryable }
        if let failure = error as? NWError {
            switch failure {
            case .posix, .dns: return true
            case .tls: return false
            @unknown default: return false
            }
        }
        if let failure = error as? POSIXError {
            return [.ECONNABORTED, .ECONNRESET, .ECONNREFUSED, .ENETDOWN, .ENETRESET,
                    .ENETUNREACH, .EHOSTDOWN, .EHOSTUNREACH, .ETIMEDOUT, .EPIPE].contains(failure.code)
        }
        let failure = error as NSError
        return failure.domain == NSURLErrorDomain && [NSURLErrorCancelled, NSURLErrorTimedOut,
            NSURLErrorCannotFindHost, NSURLErrorCannotConnectToHost, NSURLErrorNetworkConnectionLost,
            NSURLErrorDNSLookupFailed, NSURLErrorNotConnectedToInternet, NSURLErrorInternationalRoamingOff,
            NSURLErrorCallIsActive, NSURLErrorDataNotAllowed, NSURLErrorSecureConnectionFailed].contains(failure.code)
    }
}
