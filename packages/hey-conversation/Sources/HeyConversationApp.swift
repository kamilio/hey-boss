import SwiftUI
import AVFoundation
import QuickLook

// The shared Conversations tokens in src/issues/web/components.css.
enum ConversationColors {
    static let background = color(0xeef0f4, 0x11151d)
    static let text = color(0x202938, 0xe3e9f2)
    static let muted = color(0x59677c, 0xa2afc1)
    static let accent = color(0x4655b5, 0xa1afff)
    static let active = color(0x168179, 0x80cfca)
    static let danger = color(0xb64559, 0xf298a9)
    static let solid = color(0xffffff, 0x232b38)
    static let header = color(0xffffff, 0x141b27, lightAlpha: 53 / 255, darkAlpha: 69 / 255)
    static let surface = color(0xffffff, 0x202733, lightAlpha: 223 / 255, darkAlpha: 237 / 255)
    static let line = color(0x798ba9, 0xffffff, lightAlpha: 31 / 255, darkAlpha: 18 / 255)
    static let accentSoft = color(0x5367c3, 0xa1afff, lightAlpha: 19 / 255, darkAlpha: 22 / 255)
    static let input = color(0xffffff, 0xffffff, lightAlpha: 166 / 255, darkAlpha: 5 / 255)
    static let blueGlow = color(0xc4d4f4, 0x294679, lightAlpha: 135 / 255, darkAlpha: 69 / 255)
    static let greenGlow = color(0xbedcd5, 0x255a4d, lightAlpha: 72 / 255, darkAlpha: 32 / 255)
    static let primary = color(0x4655b5, 0x5868c6)
    private static func color(_ light: UInt, _ dark: UInt, lightAlpha: Double = 1, darkAlpha: Double = 1) -> Color {
        Color(uiColor: UIColor { traits in
            let value = traits.userInterfaceStyle == .dark ? dark : light
            return UIColor(red: Double((value >> 16) & 255) / 255, green: Double((value >> 8) & 255) / 255,
                           blue: Double(value & 255) / 255, alpha: traits.userInterfaceStyle == .dark ? darkAlpha : lightAlpha)
        })
    }
}

@main
struct HeyConversationApp: App {
    @State private var store = ConversationStore()
    @State private var screenOrientation: String?
    @Environment(\.scenePhase) private var scenePhase
    private var siriReady: Bool {
        scenePhase == .active && store.connected && !store.busy && !store.voiceStarting && !store.replyStarting
            && !store.handlingSiri && store.saved.chat != nil && store.snapshot?.chat == store.saved.chat
            && !SiriRequests.shared.pending.isEmpty
            && ReadAloudRequests.shared.request == nil
    }
    var body: some Scene {
        WindowGroup {
            if NSClassFromString("XCTestCase") != nil {
                Color.clear
            } else {
            ConversationView(store: store)
                .tint(ConversationColors.accent)
                .task { store.startPolling() }
                .onGeometryChange(for: CGSize.self) { $0.size } action: { _ in
                    let orientation = store.screenOrientation
                    guard screenOrientation != orientation else { return }
                    screenOrientation = orientation
                    Task { await store.refresh() }
                }
                .onChange(of: siriReady ? SiriRequests.shared.pending.first?.id : nil, initial: true) { _, request in
                    if request != nil { Task { await store.handleSiriRequest() } }
                }
                .onChange(of: scenePhase) { _, phase in store.foreground(phase == .active) }
                .onReceive(NotificationCenter.default.publisher(for: AVAudioSession.interruptionNotification)) { notification in
                    if notification.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt == AVAudioSession.InterruptionType.began.rawValue { store.interrupted() }
                }
                .onReceive(NotificationCenter.default.publisher(for: AVAudioSession.routeChangeNotification)) { notification in
                    let disconnected = notification.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt == AVAudioSession.RouteChangeReason.oldDeviceUnavailable.rawValue
                    store.replyRouteChanged(disconnected: disconnected)
                    if disconnected { store.interrupted() }
                }
                .onReceive(NotificationCenter.default.publisher(for: AVAudioSession.mediaServicesWereResetNotification)) { _ in store.interrupted() }
            }
        }
    }
}

struct ConversationView: View {
    @Bindable var store: ConversationStore
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.openURL) private var openURL
    private enum AccessibilityTarget: Hashable { case chats, settings, presentation, voice, updateConnection }
    @AccessibilityFocusState(for: .voiceOver) private var accessibilityFocus: AccessibilityTarget?
    @State private var deferredAccessibilityFocus: AccessibilityTarget?
    @State private var announcements = ConversationAnnouncements()
    @State private var microphoneDenied = AVAudioApplication.shared.recordPermission == .denied
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @Environment(\.horizontalSizeClass) private var sizeClass
    @Environment(\.verticalSizeClass) private var verticalSizeClass
    @State private var profile = ""
    @State private var updatingConnection = false
    @State private var pairing: Task<Void, Never>?
    @State private var downloading: String?
    @State private var download: Task<Void, Never>?
    @State private var previewURL: URL?
    @State private var forget = false
    @State private var composerFocused = false
    @FocusState private var profileFocused: Bool
    @State private var welcomeScrollPosition = ScrollPosition()
    @State private var presentingMedia = false
    @State private var selectedVisual: String?
    @State private var atLatestMessage = true
    @State private var latestVisible = true
    @State private var scrollPosition = ScrollPosition(edge: .bottom)
    @State private var visibleQueuedMessages = Set<String>()
    @ScaledMetric(relativeTo: .body) private var messageSize = 16.0
    @ScaledMetric(relativeTo: .headline) private var titleSize = 17.0
    private var approvalMinimumHeight: CGFloat {
        let traits = UITraitCollection(preferredContentSizeCategory: UIContentSizeCategory(dynamicTypeSize))
        return max(44, ceil(UIFont.preferredFont(forTextStyle: .footnote, compatibleWith: traits).lineHeight * 2))
    }
    private var wide: Bool { sizeClass == .regular }
    private var voiceActive: Bool { store.voiceOn || store.voiceStarting }
    private var presenting: Bool { store.snapshot?.approval == nil && presentingMedia }
    private var currentNotice: String { store.notice.isEmpty ? store.connectionNotice : store.notice }
    private var accessibilitySpeaking: Bool { store.audioPlaying || store.replyStarting || ReadAloudRequests.shared.request != nil }
    private var conversationLink: ConversationLink? {
        guard let connection = store.transport?.connection, let chat = store.saved.chat,
              store.snapshot?.chat == chat else { return nil }
        return ConversationLink(connection: connection, chat: chat)
    }
    private var handoffActive: Bool {
        scenePhase == .active && conversationLink != nil && !store.busy && !voiceActive && !store.replyOn
            && !store.replyStarting && !store.handlingSiri && SiriRequests.shared.pending.isEmpty
            && ReadAloudRequests.shared.request == nil
    }
    private var readingRequest: UUID? { scenePhase == .active ? ReadAloudRequests.shared.request?.id : nil }

    private func announce(_ message: String? = nil) {
        guard UIAccessibility.isVoiceOverRunning else {
            announcements.reset(); deferredAccessibilityFocus = nil; return
        }
        if let announcement = announcements.update(message, speaking: accessibilitySpeaking) {
            UIAccessibility.post(notification: .announcement, argument: announcement)
        }
    }
    private func restoreAccessibilityFocus(_ target: AccessibilityTarget) {
        guard UIAccessibility.isVoiceOverRunning, previewURL == nil, ReadAloudRequests.shared.request == nil else { return }
        if target == .updateConnection {
            guard store.showSettings, !updatingConnection else { return }
        } else {
            guard !store.showSettings, !store.showChats, !updatingConnection else { return }
        }
        if accessibilitySpeaking { deferredAccessibilityFocus = target }
        else { accessibilityFocus = target }
    }
    private func openConversationURL(_ url: URL) {
        guard !store.handlingSiri, SiriRequests.shared.pending.isEmpty, ReadAloudRequests.shared.request == nil else { return }
        if let link = ConversationLink(url: url) {
            Task { await store.open(link) }
        } else if let parts = URLComponents(url: url, resolvingAgainstBaseURL: false),
                  parts.scheme == "heyconversation", ["open", "call", "voice"].contains(parts.host ?? ""),
                  parts.path.isEmpty, parts.query == nil, parts.fragment == nil,
                  parts.user == nil, parts.password == nil, parts.port == nil {
            store.showChats = false; store.showSettings = false; composerFocused = false
            presentingMedia = false
        } else if url.scheme == "heyconversation", url.host == "pair", !store.busy {
            profile = ""
            pairing = Task {
                await store.stopVoice()
                await store.connect(url.absoluteString)
                if store.transport != nil { updatingConnection = false }
                pairing = nil
            }
        }
    }

    var body: some View {
        let showChats = store.showChats
        let reader = ReadAloudRequests.shared.request
        ZStack(alignment: .leading) {
            ConversationColors.background.ignoresSafeArea()
                .overlay { RadialGradient(colors: [ConversationColors.blueGlow, .clear], center: UnitPoint(x: 1, y: -0.18), startRadius: 0, endRadius: 650).ignoresSafeArea() }
                .overlay { RadialGradient(colors: [ConversationColors.greenGlow, .clear], center: UnitPoint(x: -0.15, y: 0.95), startRadius: 0, endRadius: 600).ignoresSafeArea() }
            if store.transport == nil { welcome }
            else {
                HStack(spacing: 0) {
                    if wide { history.frame(width: 290); Divider() }
                    VStack(spacing: 0) {
                        header
                        ZStack {
                            timeline.opacity(presenting ? 0 : 1)
                                .allowsHitTesting(!presenting).accessibilityHidden(presenting)
                            if presenting { mediaPresentation.transition(.opacity) }
                        }.animation(reduceMotion ? nil : .easeOut(duration: 0.18), value: presenting)
                        if !presenting || voiceActive || (store.snapshot?.visuals?.isEmpty ?? true) {
                            composer.layoutPriority(1)
                        }
                    }
                }.accessibilityHidden(store.showChats && !wide)
                if !wide {
                    GeometryReader { geometry in
                        ZStack(alignment: .leading) {
                            if showChats {
                                Color.black.opacity(0.22).ignoresSafeArea()
                                    .onTapGesture { store.showChats = false }.accessibilityLabel("Close chats")
                                history.frame(width: min(360, geometry.size.width - 44), height: geometry.size.height)
                                    .background {
                                        UnevenRoundedRectangle(bottomTrailingRadius: 28, topTrailingRadius: 28)
                                            .fill(.regularMaterial).ignoresSafeArea(.container, edges: .vertical)
                                    }
                                    .geometryGroup()
                                    .transition(.move(edge: .leading))
                                    .simultaneousGesture(DragGesture().onEnded {
                                        if $0.translation.width < -60 && abs($0.translation.width) > abs($0.translation.height) { store.showChats = false }
                                    })
                                    .accessibilityAction(.escape) { store.showChats = false }
                            }
                        }
                        .frame(width: geometry.size.width, height: geometry.size.height, alignment: .leading)
                        .animation(reduceMotion ? nil : .easeOut(duration: 0.22), value: showChats)
                    }.ignoresSafeArea(.keyboard, edges: .bottom)
                        .allowsHitTesting(showChats)
                }
            }
        }
        .foregroundStyle(ConversationColors.text)
        .font(.system(size: messageSize))
        .sheet(isPresented: $store.showSettings, onDismiss: { restoreAccessibilityFocus(.settings) }) { settings }
        .sheet(item: Binding(get: { reader }, set: { value in
            if value == nil, let reader { ReadAloudRequests.shared.cancel(id: reader.id) }
        })) { request in
            ReadAloudView(player: request.player, close: { ReadAloudRequests.shared.cancel(id: request.id) })
        }
        .onChange(of: readingRequest, initial: true) { _, id in
            guard let id else { return }
            store.showSettings = false; store.showChats = false; composerFocused = false
            ReadAloudRequests.shared.start(id: id, audioBusy: voiceActive || store.replyOn || store.replyStarting || store.audioPlaying)
        }
        .onOpenURL { openConversationURL($0) }
        .onContinueUserActivity(ConversationLink.activityType) { activity in
            guard let link = ConversationLink(activity: activity) else { return }
            Task { await store.open(link) }
        }
        .userActivity(ConversationLink.activityType, isActive: handoffActive) { activity in conversationLink?.update(activity: activity) }
        .onChange(of: wide) { _, wide in if wide { store.showChats = false } }
        .onChange(of: store.snapshot?.visuals?.last?.id) { _, _ in selectedVisual = nil }
        .onChange(of: store.snapshot?.slideState) { previous, next in
            if next == nil, let previous, selectedVisual == nil || selectedVisual == previous.id {
                presentingMedia = false
            }
            if next != nil || selectedVisual == previous?.id { selectedVisual = nil }
        }
        .quickLookPreview($previewURL)
        .onChange(of: previewURL) { oldURL, _ in
            if let oldURL { try? FileManager.default.removeItem(at: oldURL.deletingLastPathComponent()) }
        }
        .onChange(of: store.saved.chat) { _, _ in
            announcements.reset(); deferredAccessibilityFocus = nil; announce("Conversation opened")
            presentingMedia = false; selectedVisual = nil
            download?.cancel(); previewURL = nil
        }
        .onChange(of: store.voiceOn) { _, active in
            announce(active ? "Voice started" : "Voice ended")
            if !active { restoreAccessibilityFocus(.voice) }
        }
        .onChange(of: store.showChats) { _, shown in
            if shown { deferredAccessibilityFocus = nil }
            else if !wide { restoreAccessibilityFocus(.chats) }
        }
        .onChange(of: store.showSettings) { _, shown in if shown { deferredAccessibilityFocus = nil } }
        .onChange(of: updatingConnection) { _, shown in if shown { deferredAccessibilityFocus = nil } }
        .onChange(of: accessibilitySpeaking) { _, speaking in
            guard !speaking else { return }
            if let target = deferredAccessibilityFocus { deferredAccessibilityFocus = nil; restoreAccessibilityFocus(target) }
            announce()
        }
        .onChange(of: currentNotice) { _, text in
            microphoneDenied = AVAudioApplication.shared.recordPermission == .denied
            if !text.isEmpty { announce(text) }
        }
        .onChange(of: store.connectionInterrupted) { _, interrupted in
            announce(interrupted ? "Reconnecting. Messages are saved on this iPhone." : "Connected")
        }
        .onChange(of: scenePhase) { _, phase in
            if phase == .active { microphoneDenied = AVAudioApplication.shared.recordPermission == .denied }
        }
        .onReceive(NotificationCenter.default.publisher(for: UIAccessibility.voiceOverStatusDidChangeNotification)) { _ in
            announcements.reset(); deferredAccessibilityFocus = nil
        }
        .onChange(of: store.transport.map { ObjectIdentifier($0) }) { _, _ in
            download?.cancel(); previewURL = nil
        }
        .onDisappear { download?.cancel(); previewURL = nil; announcements.reset(); deferredAccessibilityFocus = nil }
        .task(id: [wide || store.showChats, store.connected]) {
            if (wide || store.showChats) && store.transport != nil { await store.history() }
        }
    }

    private var welcome: some View {
        VStack(spacing: 0) {
            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    Image("Brand").resizable().accessibilityHidden(true).frame(width: 36, height: 36)
                        .clipShape(RoundedRectangle(cornerRadius: 9)).padding(.bottom, 16)
                    Text(updatingConnection ? "Update connection" : "Connect to your Mac").font(.system(size: titleSize, weight: .semibold)).padding(.bottom, 16)
                        .accessibilityIdentifier("pairingTitle")
                        .contextMenu {
                            Button("Copy pairing command") { UIPasteboard.general.string = store.pairingCommand }
                                .accessibilityIdentifier("copyPairingCommand")
                            Button("Create new pairing identity") {
                                store.replacePairingIdentity()
                                if store.notice.isEmpty { profile = ""; UIPasteboard.general.string = store.pairingCommand }
                            }
                                .disabled(store.busy || store.voiceOn || store.voiceStarting)
                        }
                    Text("Open the pairing link from your Mac, or paste it below. Use the same Wi-Fi.")
                        .font(.footnote).foregroundStyle(ConversationColors.muted).padding(.bottom, 20)
                    SecureField("Pairing link or code", text: $profile, prompt: Text("Paste link or 8-character code").foregroundStyle(ConversationColors.muted))
                        .font(.system(size: messageSize)).autocorrectionDisabled().textInputAutocapitalization(.never)
                        .focused($profileFocused)
                        .padding(.horizontal, 12).frame(minHeight: 46)
                        .background(ConversationColors.input, in: RoundedRectangle(cornerRadius: 8))
                        .overlay { RoundedRectangle(cornerRadius: 8).strokeBorder(ConversationColors.line) }
                        .accessibilityIdentifier("connectionProfile")
                    if !store.notice.isEmpty { notice(store.notice).padding(.top, 12) }
                }.padding(20).frame(maxWidth: 400)
                    .background(ConversationColors.surface, in: RoundedRectangle(cornerRadius: 18))
                    .overlay { RoundedRectangle(cornerRadius: 18).strokeBorder(ConversationColors.line) }
                    .padding(20).frame(maxWidth: .infinity)
            }
                .defaultScrollAnchor(.center, for: .alignment)
                .defaultScrollAnchor(profileFocused || !store.notice.isEmpty ? .bottom : nil, for: .sizeChanges)
                .scrollPosition($welcomeScrollPosition)
                .onChange(of: store.notice, initial: true) { _, notice in
                    if !notice.isEmpty { welcomeScrollPosition.scrollTo(edge: .bottom) }
                }
                .onReceive(NotificationCenter.default.publisher(for: UIResponder.keyboardDidShowNotification)) { _ in
                    if profileFocused { welcomeScrollPosition.scrollTo(edge: .bottom) }
                }
                .onReceive(NotificationCenter.default.publisher(for: UIResponder.keyboardDidHideNotification)) { _ in
                    if !store.notice.isEmpty { welcomeScrollPosition.scrollTo(edge: .bottom) }
                }
                .scrollDismissesKeyboard(.interactively)
                .clipped()
            Button {
                profileFocused = false
                let input = profile
                profile = ""
                pairing = Task {
                    await store.connect(input)
                    guard !Task.isCancelled else { return }
                    if store.transport != nil && store.notice.isEmpty { profile = ""; updatingConnection = false }
                    pairing = nil
                }
            } label: {
                Text("Connect").fontWeight(.semibold)
                    .frame(maxWidth: .infinity, minHeight: 44).foregroundStyle(.white)
                    .background(ConversationColors.primary, in: RoundedRectangle(cornerRadius: 9))
            }.buttonStyle(ConversationButtonStyle()).disabled(profile.isEmpty || store.busy)
                .accessibilityLabel("Connect")
                .accessibilityIdentifier("connect")
                .padding(.horizontal, 40).padding(.vertical, 12).frame(maxWidth: 480)
                .frame(maxWidth: .infinity)
        }.font(.system(size: messageSize)).foregroundStyle(ConversationColors.text)
    }

    private var header: some View {
        HStack(spacing: 4) {
            Image("Brand").resizable().accessibilityLabel("Conversations").accessibilityHidden(!dynamicTypeSize.isAccessibilitySize)
                .frame(width: 24, height: 24).clipShape(RoundedRectangle(cornerRadius: 6)).padding(.trailing, 4)
            if !dynamicTypeSize.isAccessibilitySize {
                Text("Conversations").font(.system(size: titleSize, weight: .semibold)).lineLimit(1)
            }
            Spacer(minLength: 0)
            if !(store.snapshot?.visuals?.isEmpty ?? true) {
                icon(presenting ? "Back to conversation" : "Show media", presenting ? "text.bubble" : "photo") {
                    composerFocused = false; presentingMedia.toggle(); if !presentingMedia { restoreAccessibilityFocus(.presentation) }
                }.accessibilityIdentifier("maximizeConversation").accessibilityFocused($accessibilityFocus, equals: .presentation)
                    .keyboardShortcut(presenting && !store.showChats && !store.showSettings ? .cancelAction : nil).disabled(store.snapshot?.approval != nil)
            }
            if !wide { icon("Chats", "sidebar.left") { composerFocused = false; store.showChats = true }.accessibilityFocused($accessibilityFocus, equals: .chats) }
            icon("New conversation", "square.and.pencil") { composerFocused = false; Task { await store.select(nil) } }
                .accessibilityIdentifier("newConversation")
            icon("Connection settings", "ellipsis") { composerFocused = false; store.showSettings = true }
                .accessibilityFocused($accessibilityFocus, equals: .settings)
        }.padding(.horizontal, 12)
            .background(ConversationColors.header)
            .overlay(alignment: .bottom) { Rectangle().fill(ConversationColors.line).frame(height: 0.5) }
    }

    private var timeline: some View {
        let tools = Dictionary(grouping: store.snapshot?.tools ?? [], by: \.at)
        return VStack(spacing: 0) {
            GeometryReader { geometry in
                ScrollView {
                    VStack(alignment: .leading, spacing: 16) {
                        if let start = store.snapshot?.start, start > 0 {
                            Button("Earlier messages") { Task { await store.page(before: start) } }
                                .font(.footnote).frame(maxWidth: .infinity, minHeight: 44)
                                .disabled(store.busy)
                        }
                        if store.snapshot != nil && store.messages.isEmpty && store.draftAttachments.isEmpty && tools.isEmpty && (store.snapshot?.visuals?.isEmpty ?? true) && store.draft.isEmpty && store.saved.outbox.filter({ $0.chat == store.saved.chat }).isEmpty && (store.snapshot?.queue?.isEmpty ?? true) && store.snapshot?.approval == nil && !store.voiceOn && !store.voiceStarting && !composerFocused {
                            VStack(spacing: 12) {
                                Image(systemName: "waveform").font(.system(size: 32)).foregroundStyle(ConversationColors.accent)
                                Text(store.snapshot?.heading ?? "Start a conversation").font(.system(size: titleSize, weight: .semibold))
                            }.multilineTextAlignment(.center).frame(maxWidth: .infinity).frame(minHeight: max(0, geometry.size.height - 24))
                        }
                        if let activity = tools[store.snapshot?.start ?? 0] {
                            ConversationTools(tools: activity).id(store.saved.chat)
                        }
                        mediaCards(at: store.snapshot?.start ?? 0)
                        ForEach(store.messages) { message in
                            HStack(alignment: .top, spacing: 0) {
                                if message.speaker == "You" { Spacer(minLength: geometry.size.width * 0.16) }
                                VStack(alignment: .leading, spacing: 8) {
                                    if let text = message.text, !text.isEmpty {
                                        if message.speaker == "You" {
                                            Text(text).font(.system(size: messageSize)).lineSpacing(4).textSelection(.enabled)
                                                .padding(.horizontal, 12).padding(.vertical, 9)
                                                .background(ConversationColors.accentSoft, in: RoundedRectangle(cornerRadius: 12))
                                        } else { ConversationMessage(text: text) }
                                    }
                                    if let files = message.files, !files.isEmpty, let chat = store.saved.chat {
                                        ForEach(files) { file in
                                            Button { openAttachment(file, chat: chat) } label: {
                                                HStack(spacing: 10) {
                                                    ConversationAttachmentLabel(file: file)
                                                    Image(systemName: downloading == file.id ? "ellipsis" : "chevron.right")
                                                        .font(.caption).frame(width: 16)
                                                }.padding(.horizontal, 12).padding(.vertical, 6)
                                                    .background(ConversationColors.accentSoft, in: RoundedRectangle(cornerRadius: 9))
                                            }.buttonStyle(.plain).disabled(download != nil || !store.connected)
                                                .accessibilityLabel("Open attachment: " + file.name)
                                                .accessibilityValue(downloading == file.id ? "Opening" : "")
                                                .accessibilityIdentifier("attachment-" + file.id)
                                                .contextMenu {
                                                    ShareLink(item: SharedConversationAttachment(file: file, chat: chat, store: store), preview: SharePreview(file.name)) {
                                                        Label("Share file", systemImage: "square.and.arrow.up")
                                                    }
                                                }
                                        }
                                    }
                                }
                                if message.speaker != "You" { Spacer(minLength: 0) }
                            }.accessibilityElement(children: .contain).accessibilityLabel(message.speaker)
                                .contextMenu {
                                    if let text = message.text, !text.isEmpty {
                                        ShareLink(item: text) { Label("Share message", systemImage: "square.and.arrow.up") }
                                    }
                                }
                            if let activity = tools[message.id + 1] {
                                ConversationTools(tools: activity).id(store.saved.chat)
                            }
                            mediaCards(at: message.id + 1)
                        }
                        ForEach(store.saved.outbox.filter { item in item.chat == store.saved.chat && !store.messages.contains(where: { $0.phoneID?.caseInsensitiveCompare(item.id) == .orderedSame }) && !(store.snapshot?.queue?.contains { $0.id.lowercased() == item.id.lowercased() } ?? false) }) { item in
                          HStack(alignment: .top, spacing: 0) {
                            Spacer(minLength: geometry.size.width * 0.16)
                            VStack(alignment: .trailing, spacing: 6) {
                                if !item.text.isEmpty {
                                    Text(item.text).font(.system(size: messageSize)).lineSpacing(4).padding(.horizontal, 12).padding(.vertical, 9)
                                        .background(ConversationColors.accentSoft, in: RoundedRectangle(cornerRadius: 12))
                                }
                                ForEach(item.files ?? []) { file in
                                    ConversationAttachmentLabel(file: file).padding(.horizontal, 12).padding(.vertical, 6)
                                        .background(ConversationColors.accentSoft, in: RoundedRectangle(cornerRadius: 9))
                                }
                                if visibleQueuedMessages.contains(item.id), item.error == nil, !store.connected {
                                    Text("Saved on iPhone").font(.footnote).foregroundStyle(ConversationColors.muted)
                                        .accessibilityHint("Sends automatically when connected.")
                                }
                            }
                          }.frame(maxWidth: .infinity, alignment: .trailing)
                                .contextMenu {
                                    Button("Remove queued message", systemImage: "trash", role: .destructive) {
                                        Task { await store.removeQueued(item.id, chat: item.chat) }
                                    }.tint(ConversationColors.danger).disabled(store.busy)
                                }
                                .id("outbox-\(item.id)")
                                .task {
                                    do { try await Task.sleep(for: .seconds(3)) } catch { return }
                                    visibleQueuedMessages.insert(item.id)
                                }
                                .onDisappear { visibleQueuedMessages.remove(item.id) }
                        }
                        ForEach(store.snapshot?.queue ?? []) { item in
                          HStack(alignment: .top, spacing: 0) {
                            Spacer(minLength: geometry.size.width * 0.16)
                            VStack(alignment: .trailing, spacing: 6) {
                                if !item.text.isEmpty {
                                    Text(item.text).font(.system(size: messageSize)).lineSpacing(4).padding(.horizontal, 12).padding(.vertical, 9)
                                        .background(ConversationColors.accentSoft, in: RoundedRectangle(cornerRadius: 12))
                                }
                                ForEach(item.files ?? []) { file in ConversationAttachmentLabel(file: file) }
                                Label(store.snapshot?.queuePaused == true ? "Queued · paused" : "Queued", systemImage: "clock").font(.footnote).foregroundStyle(ConversationColors.muted)
                            }
                          }
                                .frame(maxWidth: .infinity, alignment: .trailing)
                                .contextMenu {
                                    Button("Remove queued message", systemImage: "trash", role: .destructive) {
                                        if let chat = store.saved.chat { Task { await store.removeQueued(item.id, chat: chat) } }
                                    }.tint(ConversationColors.danger).disabled(store.busy || !store.connected)
                                }
                                .id("queue-\(item.id)")
                        }
                        ForEach(store.saved.outbox.filter { $0.chat == store.saved.chat && $0.error != nil }) { item in
                            VStack(alignment: .leading, spacing: 6) {
                                Text(item.error ?? "").font(.footnote).foregroundStyle(ConversationColors.danger)
                                Button("Retry message") { Task { await store.retryMessage(item.id) } }
                                    .frame(minHeight: 44).disabled(store.busy)
                            }.accessibilityIdentifier("sendError-" + item.id)
                        }
                    }.padding(.horizontal, 20).padding(.vertical, 12)
                        .padding(.bottom, store.before == nil ? 0 : 60)
                        .frame(maxWidth: 768).frame(maxWidth: .infinity)
                }.scrollDismissesKeyboard(.interactively)
                    .accessibilityIdentifier("conversationTranscript")
                    .scrollPosition($scrollPosition)
                    .defaultScrollAnchor(.bottom, for: .initialOffset)
                    .defaultScrollAnchor(store.before == nil && atLatestMessage ? .bottom : nil, for: .sizeChanges)
                    .onScrollPhaseChange { old, phase, context in
                        if phase == .tracking || phase == .interacting { atLatestMessage = false }
                        else if phase == .idle, old != .animating {
                            atLatestMessage = context.geometry.contentSize.height - context.geometry.visibleRect.maxY < 80
                        }
                    }
                    .onScrollGeometryChange(for: Bool.self) { geometry in
                        geometry.contentSize.height - geometry.visibleRect.maxY <= 24
                    } action: { _, visible in
                        latestVisible = visible
                    }
                    .onScrollGeometryChange(for: CGFloat.self) { $0.contentSize.height } action: { _, _ in
                        // Native text and diagrams can finish sizing after the snapshot changes.
                        if store.before == nil, atLatestMessage { scrollPosition.scrollTo(edge: .bottom) }
                    }
                    .onAppear { scrollPosition.scrollTo(edge: .bottom) }
                    .onChange(of: geometry.size) { _, _ in
                        if store.before == nil, atLatestMessage { scrollPosition.scrollTo(edge: .bottom) }
                    }
                    .onChange(of: store.messages.count + store.saved.outbox.count + (store.snapshot?.queue?.count ?? 0)) { _, _ in
                        if store.before == nil, atLatestMessage { scrollPosition.scrollTo(edge: .bottom) }
                    }
                    .onChange(of: store.snapshot?.revision) { _, _ in
                        if store.before == nil, atLatestMessage { scrollPosition.scrollTo(edge: .bottom) }
                    }
                    .onChange(of: store.snapshot?.start) { _, _ in
                        if store.before != nil || atLatestMessage {
                            scrollPosition.scrollTo(edge: store.before == nil ? .bottom : .top)
                        }
                    }
                    .onChange(of: store.saved.chat) { _, _ in atLatestMessage = true; scrollPosition.scrollTo(edge: .bottom) }
                    .overlay(alignment: .bottom) {
                        if store.before != nil || !latestVisible {
                            Button {
                                atLatestMessage = true
                                if store.before != nil { Task { await store.page(before: nil) } }
                                else { withAnimation(reduceMotion ? nil : .easeOut(duration: 0.18)) { scrollPosition.scrollTo(edge: .bottom) } }
                            } label: {
                                Image(systemName: "arrow.down").font(.system(size: 18, weight: .semibold)).frame(width: 44, height: 44)
                            }.accessibilityLabel(store.before == nil ? "Back to latest" : "Latest messages")
                                .disabled(store.before != nil && store.busy)
                                .background(ConversationColors.solid, in: Circle()).padding(8)
                        }
                    }
            }.clipped()
            responseActivity
        }
    }

    @ViewBuilder private var responseActivity: some View {
        if let status = store.responseStatus, !voiceActive {
            HStack(spacing: 8) {
                if ["Sending…", "Thinking…", "Working…", "Stopping…", "Uploading…", "Importing attachments…"].contains(status) {
                    if reduceMotion { Image(systemName: "hourglass") }
                    else { ProgressView().tint(ConversationColors.muted) }
                }
                Text(status).font(.footnote).accessibilityIdentifier("responseStatus")
                Spacer(minLength: 0)
                if store.replyActive, !store.draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || !store.draftAttachments.isEmpty || store.importingAttachments {
                    icon("Stop reply", "stop.fill") { Task { await store.action("cancel") } }
                        .accessibilityIdentifier("responseStop")
                        .disabled(store.cancellingTurn != nil)
                }
            }.foregroundStyle(ConversationColors.muted)
                .padding(.horizontal, 20).padding(.vertical, 4)
                .frame(maxWidth: 768).frame(maxWidth: .infinity)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private func openAttachment(_ file: ConversationAttachment, chat: String) {
        guard download == nil else { return }
        downloading = file.id
        download = Task { @MainActor in
            let currentTransport = store.transport
            defer { download = nil; downloading = nil }
            do {
                previewURL = try await conversationAttachmentPreview(file, chat: chat, store: store)
            } catch is CancellationError { }
            catch {
                if !Task.isCancelled, store.transport === currentTransport, store.saved.chat == chat {
                    store.notice = store.friendly(error)
                }
            }
        }
    }

    private func mediaCards(at position: Int) -> some View {
        ForEach((store.snapshot?.visuals ?? []).filter { $0.at == position }) { visual in
            Button {
                selectedVisual = visual.id; presentingMedia = true; composerFocused = false
            } label: {
                Label(visual.title.isEmpty ? "Diagram" : visual.title, systemImage: "photo")
                    .frame(maxWidth: .infinity, alignment: .leading).padding(12)
                    .frame(minHeight: 44).contentShape(Rectangle())
                    .background(ConversationColors.surface, in: RoundedRectangle(cornerRadius: 12))
            }.buttonStyle(.plain).accessibilityLabel("Show media: " + visual.title)
                .accessibilityIdentifier("media-" + visual.id)
        }
    }

    private var mediaPresentation: some View {
        let visuals = store.snapshot?.visuals ?? []
        let visual = visuals.first { $0.id == selectedVisual }
            ?? visuals.first { $0.id == store.snapshot?.slideState?.id }
            ?? visuals.last.flatMap { store.snapshot?.mediaHidden == true || $0.kind == "Slides" ? nil : $0 }
        return VStack(spacing: 8) {
            if visuals.count > 1 {
                Menu {
                    ForEach(visuals) { item in
                        Button(item.title.isEmpty ? "Diagram" : item.title) { selectedVisual = item.id }
                    }
                } label: { Label("Media", systemImage: "square.stack").frame(minHeight: 44) }
                    .accessibilityIdentifier("selectMedia")
            }
            if let visual, let chat = store.saved.chat, let transport = store.transport {
                ConversationMedia(visual: visual, slideState: store.snapshot?.slideState, chat: chat, transport: transport)
                    .id(chat + "/" + visual.id)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }.padding(.horizontal, 12).padding(.top, 8)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .accessibilityElement(children: .contain)
            .accessibilityIdentifier("mediaPresentation")
    }

    private var composer: some View {
        VStack(alignment: .leading, spacing: 4) {
            if let approval = store.snapshot?.approval {
                let sideBySide = voiceActive && verticalSizeClass == .compact
                let layout = sideBySide ? AnyLayout(HStackLayout(alignment: .top, spacing: 16)) : AnyLayout(VStackLayout(alignment: .leading, spacing: 4))
                layout {
                    ScrollView {
                        VStack(alignment: .leading, spacing: 8) {
                            if !currentNotice.isEmpty { notice(currentNotice) }
                            Text(approval.text).font(.footnote).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading)
                        }
                    }.frame(minHeight: approvalMinimumHeight, maxHeight: .infinity)
                        .accessibilityIdentifier("approvalDetails")
                    VStack(spacing: 4) {
                        let actions = dynamicTypeSize.isAccessibilitySize && (verticalSizeClass != .compact || sideBySide) ? AnyLayout(VStackLayout(spacing: 8)) : AnyLayout(HStackLayout())
                        actions {
                            Button { Task { await store.action("decline", ["text": approval.id]) } } label: {
                                Text("Decline").fixedSize(horizontal: false, vertical: true)
                                    .frame(maxWidth: dynamicTypeSize.isAccessibilitySize ? .infinity : nil, minHeight: 44).contentShape(Rectangle())
                            }
                            if !dynamicTypeSize.isAccessibilitySize { Spacer() }
                            Button { Task { await store.action("allow", ["text": approval.id]) } } label: {
                                Text("Allow once").fixedSize(horizontal: false, vertical: true)
                                    .frame(maxWidth: dynamicTypeSize.isAccessibilitySize ? .infinity : nil)
                            }.buttonStyle(.borderedProminent).controlSize(.large).tint(ConversationColors.primary).foregroundStyle(.white)
                        }.disabled(store.busy)
                    }
                    .frame(maxWidth: sideBySide ? 320 : .infinity)
                }
            }
            if store.snapshot?.approval == nil, !currentNotice.isEmpty { notice(currentNotice) }
            if !voiceActive {
                ConversationDraftAttachments(store: store)
                if microphoneDenied { microphoneSettings }
                ConversationComposer(text: $store.draft, focused: $composerFocused, chat: store.saved.chat, font: .systemFont(ofSize: messageSize), placeholder: store.suggestedMessage?.text ?? "")
                    .frame(minHeight: 24, alignment: .topLeading)
            }
            composerControls
        }.padding(.horizontal, 14).padding(.top, 12).padding(.bottom, 4)
            .background(voiceActive ? .clear : ConversationColors.surface, in: RoundedRectangle(cornerRadius: 18))
            .background(voiceActive ? .clear : ConversationColors.background, in: RoundedRectangle(cornerRadius: 18))
            .overlay {
                if !voiceActive { RoundedRectangle(cornerRadius: 18).strokeBorder(composerFocused ? ConversationColors.accent.opacity(0.35) : ConversationColors.line) }
            }
            .padding(.horizontal, 16).padding(.top, 6).padding(.bottom, 6).frame(maxWidth: 768).frame(maxWidth: .infinity)
    }

    private var composerControls: some View {
        HStack(spacing: 4) {
            if voiceActive {
                voiceButtons
            } else {
                icon("Start voice", "waveform") { composerFocused = false; store.startVoice() }
                    .accessibilityIdentifier("startVoice")
                    .accessibilityFocused($accessibilityFocus, equals: .voice)
                ConversationAttachmentPicker(store: store)
                    icon("Speak replies", store.speakReplies ? "speaker.wave.2" : "speaker.slash") { store.toggleSpeakReplies() }
                        .foregroundStyle(store.speakReplies ? ConversationColors.active : ConversationColors.muted)
                        .accessibilityIdentifier("speakReplies")
                        .accessibilityValue(store.speakReplies ? "On" : "Off")
                        .accessibilityHint("Reads new replies to typed messages. Does not turn on the microphone.")
                Spacer(minLength: 0)
            }
            if store.snapshot?.queuePaused == true && store.snapshot?.queue?.isEmpty == false {
                icon("Resume queued messages", "tray.and.arrow.up") { Task { await store.resumeQueue() } }.disabled(store.busy)
            }
            if !voiceActive {
                let hasDraft = !store.draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || !store.draftAttachments.isEmpty
                let stop = !hasDraft && !store.importingAttachments && (store.replyActive || store.cancellingTurn != nil)
                Button {
                    Task { if stop { await store.action("cancel") } else { await store.send() } }
                } label: {
                    Image(systemName: stop ? "stop.circle.fill" : "arrow.up.circle.fill")
                        .font(.system(size: 32)).frame(width: 44, height: 44)
                }.buttonStyle(.plain)
                    .accessibilityLabel(stop ? (store.cancellingTurn == nil ? "Stop reply" : "Stopping reply") : store.suggestedMessage != nil ? "Send suggested message" : store.replyInProgress ? "Queue message" : "Send message")
                    .accessibilityIdentifier("primaryComposerAction")
                    .foregroundStyle(ConversationColors.accent)
                    .disabled(store.saved.chat == nil || (stop ? store.cancellingTurn != nil : (!hasDraft && store.suggestedMessage == nil) || store.importingAttachments))
                    .keyboardShortcut(stop || (store.showChats && !wide) ? nil : KeyboardShortcut(.return, modifiers: .command))
            }
        }.foregroundStyle(ConversationColors.muted)
    }

    private var voiceButtons: some View {
        HStack(spacing: 4) {
            icon(store.microphoneMuted ? "Unmute microphone" : "Mute microphone", store.microphoneMuted ? "mic.slash.fill" : "mic.fill") {
                Task { await store.action("mute") }
            }.foregroundStyle(store.microphoneMuted ? ConversationColors.danger : ConversationColors.active)
                .background(ConversationColors.surface, in: Circle()).accessibilityIdentifier("muteVoice")
            VoiceIndicator(store: store)
            Spacer(minLength: 0)
            if store.replyActive {
                icon("Stop reply", "stop.fill") { Task { await store.action("cancel") } }
                    .foregroundStyle(ConversationColors.text).background(ConversationColors.surface, in: Circle())
                    .disabled(store.cancellingTurn != nil)
            }
            icon("End voice", "phone.down.fill") { store.endVoice() }
                .foregroundStyle(ConversationColors.danger).background(ConversationColors.danger.opacity(0.12), in: Circle())
                .accessibilityIdentifier("endVoice")
        }
    }

    private var history: some View {
        VStack(spacing: 0) {
            HStack(spacing: 4) {
                Text("Chats").font(.title2.bold()).lineLimit(1).accessibilityAddTraits(.isHeader)
                Spacer(minLength: 4)
                icon("New chat", "square.and.pencil") { Task { await store.select(nil) } }
                if !wide { icon("Done", "xmark") { store.showChats = false }.keyboardShortcut(.cancelAction) }
            }.padding(.leading, 20).padding(.trailing, 12).padding(.vertical, 8)
            List {
                if !currentNotice.isEmpty { notice(currentNotice) }
                ForEach(store.chats) { chat in
                    Button { if chat.id != store.saved.chat { Task { await store.select(chat.id) } } else { store.showChats = false } } label: {
                        HStack {
                            Text(chat.title).lineLimit(2)
                                .fontWeight(chat.id == store.saved.chat ? .semibold : .regular)
                            Spacer(minLength: 8)
                            if chat.id == store.saved.chat {
                                Image(systemName: "checkmark").font(.body.weight(.semibold))
                                    .foregroundStyle(ConversationColors.accent).accessibilityHidden(true)
                            }
                        }.padding(.vertical, 4).foregroundStyle(.primary)
                    }.accessibilityIdentifier("chat-\(chat.id)")
                        .accessibilityAddTraits(chat.id == store.saved.chat ? .isSelected : [])
                        .listRowBackground(RoundedRectangle(cornerRadius: 10)
                            .fill(chat.id == store.saved.chat ? ConversationColors.accentSoft : .clear))
                }
                if store.chatNext != nil { Button("More chats") { Task { await store.history(more: true) } }.disabled(store.busy) }
            }.listStyle(.sidebar).scrollContentBackground(.hidden)
                .contentMargins(.top, 8, for: .scrollContent).clipped()
                .refreshable { await store.history() }
        }.font(.body).tint(ConversationColors.accent)
            .accessibilityElement(children: .contain).accessibilityIdentifier("chatDrawer")
    }

    private func icon(_ label: String, _ symbol: String, action: @escaping () -> Void) -> some View {
        Button(action: action) { Image(systemName: symbol).font(.system(size: 18, weight: .regular)).frame(width: 44, height: 44) }
            .buttonStyle(ConversationButtonStyle()).accessibilityLabel(label)
    }
    private func notice(_ text: String) -> some View {
        Text(text).font(.footnote).foregroundStyle(ConversationColors.muted).fixedSize(horizontal: false, vertical: true).accessibilityIdentifier("notice")
    }
    private var microphoneSettings: some View {
        Button("Open Settings", systemImage: "gear") { openURL(URL(string: UIApplication.openSettingsURLString)!) }
            .font(.footnote).frame(minHeight: 44)
            .accessibilityHint("Allow microphone access to start voice.")
            .accessibilityIdentifier("microphoneSettings")
    }
    private var settings: some View {
        let rowLayout = dynamicTypeSize.isAccessibilitySize ? AnyLayout(VStackLayout(alignment: .leading, spacing: 8)) : AnyLayout(HStackLayout())
        return NavigationStack {
            Form {
                if microphoneDenied { Section { microphoneSettings }.listRowBackground(ConversationColors.solid) }
                if let link = conversationLink {
                    Section {
                        Button("Copy conversation link", systemImage: "link") { UIPasteboard.general.url = link.url }
                    }.listRowBackground(ConversationColors.solid)
                }
                if !currentNotice.isEmpty { Section { notice(currentNotice) }.listRowBackground(ConversationColors.solid) }
                if let snapshot = store.snapshot, !snapshot.models.isEmpty {
                    Section {
                        rowLayout {
                            Text("Model")
                            if !dynamicTypeSize.isAccessibilitySize { Spacer() }
                            Picker("Model", selection: Binding(get: { store.snapshot?.model ?? "" }, set: { model in Task { await store.action("model", ["text": model]) } })) {
                                ForEach(snapshot.models) { model in Text(model.name).tag(model.id) }
                            }.labelsHidden().accessibilityLabel("Model").accessibilityIdentifier("modelPicker")
                                .disabled(!snapshot.canSelectModel)
                        }
                    }.listRowBackground(ConversationColors.solid)
                }
                Section {
                    rowLayout {
                        Text("Connection").fixedSize(horizontal: false, vertical: true)
                        if !dynamicTypeSize.isAccessibilitySize { Spacer() }
                        Text(store.connected ? store.transport?.route ?? "Wi-Fi" : "Offline")
                            .fixedSize(horizontal: false, vertical: true)
                            .foregroundStyle(ConversationColors.muted).accessibilityIdentifier("connectionRoute")
                    }
                    Button { profile = ""; updatingConnection = true } label: {
                        Text("Update connection").fixedSize(horizontal: false, vertical: true)
                    }
                        .disabled(store.voiceOn || store.voiceStarting || store.replyOn || store.replyStarting)
                        .accessibilityFocused($accessibilityFocus, equals: .updateConnection)
                }.listRowBackground(ConversationColors.solid)
                Section {
                    Button(role: .destructive) { forget = true } label: { Text("Disconnect this iPhone").foregroundStyle(ConversationColors.danger) }
                } footer: {
                    if let build = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String {
                        Text("Build \(build)").foregroundStyle(ConversationColors.muted)
                    }
                }.listRowBackground(ConversationColors.solid)
            }.font(.system(size: messageSize)).scrollContentBackground(.hidden).background(ConversationColors.background)
                .navigationTitle("Settings").navigationBarTitleDisplayMode(.inline)
                .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { store.showSettings = false }.keyboardShortcut(.cancelAction) } }
                .accessibilityAction(.escape) { store.showSettings = false }
                .sheet(isPresented: $forget) {
                    VStack(spacing: 20) {
                        ScrollView {
                            VStack(alignment: .leading, spacing: 12) {
                                Text("Disconnect?").font(.title2.bold()).accessibilityAddTraits(.isHeader)
                                Text("This removes the saved connection and unsent messages from this iPhone.")
                            }.fixedSize(horizontal: false, vertical: true).frame(maxWidth: .infinity, alignment: .leading)
                        }.accessibilityIdentifier("disconnectWarningScroll")
                        let actions = verticalSizeClass == .compact ? AnyLayout(HStackLayout(spacing: 12)) : AnyLayout(VStackLayout(spacing: 12))
                        actions {
                            Button(role: .cancel) { forget = false } label: {
                                Text("Cancel").fixedSize(horizontal: false, vertical: true).frame(maxWidth: .infinity, minHeight: 44)
                            }.buttonStyle(.bordered)
                            Button(role: .destructive) { forget = false; Task { await store.disconnect() } } label: {
                                Text("Disconnect").fixedSize(horizontal: false, vertical: true).frame(maxWidth: .infinity, minHeight: 44)
                            }.buttonStyle(.borderedProminent).tint(ConversationColors.danger)
                        }.font(.body.weight(.semibold))
                            .fixedSize(horizontal: false, vertical: true).layoutPriority(1)
                    }.font(.body).padding(20).background(ConversationColors.background)
                        .accessibilityElement(children: .contain).accessibilityIdentifier("disconnectConfirmation")
                        .presentationDetents(dynamicTypeSize.isAccessibilitySize ? [.large] : [.medium, .large])
                        .presentationDragIndicator(.visible)
                }
        }.presentationDetents(dynamicTypeSize.isAccessibilitySize ? [.large] : [.medium, .large]).presentationDragIndicator(.visible)
            .sheet(isPresented: $updatingConnection, onDismiss: { restoreAccessibilityFocus(.updateConnection) }) {
                NavigationStack {
                    welcome.background(ConversationColors.background).navigationBarTitleDisplayMode(.inline)
                        .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Cancel") { pairing?.cancel(); updatingConnection = false }.keyboardShortcut(.cancelAction) } }
                        .accessibilityAction(.escape) { pairing?.cancel(); updatingConnection = false }
                        .onDisappear { pairing?.cancel(); pairing = nil; profile = "" }
                }
            }
    }
}

private struct ConversationComposer: UIViewRepresentable {
    @Binding var text: String
    @Binding var focused: Bool
    let chat: String?
    let font: UIFont
    let placeholder: String

    final class TextView: UITextView {
        override var keyCommands: [UIKeyCommand]? {
            let escape = UIKeyCommand(input: UIKeyCommand.inputEscape, modifierFlags: [], action: #selector(closeKeyboard))
            escape.discoverabilityTitle = "Close keyboard"
            return (super.keyCommands ?? []) + [escape]
        }
        @objc private func closeKeyboard() { resignFirstResponder() }
        let hint = UILabel()
        private var laidOutSize = CGSize.zero
        override func layoutSubviews() {
            super.layoutSubviews()
            hint.font = font
            hint.isHidden = !text.isEmpty
            hint.frame = CGRect(origin: bounds.origin, size: hint.sizeThatFits(CGSize(width: bounds.width, height: .greatestFiniteMagnitude)))
            guard bounds.size != laidOutSize else { return }
            laidOutSize = bounds.size
            guard isFirstResponder, let selection = selectedTextRange else { return }
            if selection.isEmpty { scrollRectToVisible(caretRect(for: selection.end), animated: false) }
            else { scrollRangeToVisible(selectedRange) }
        }
    }
    final class Coordinator: NSObject, UITextViewDelegate {
        var parent: ConversationComposer
        var updating = false
        init(_ parent: ConversationComposer) { self.parent = parent }
        func textViewDidChange(_ view: UITextView) {
            guard !updating else { return }
            if parent.text != view.text { parent.text = view.text }
            view.invalidateIntrinsicContentSize()
            view.setNeedsLayout()
        }
        func textViewDidBeginEditing(_ view: UITextView) {
            if !parent.focused { parent.focused = true }
        }
        func textViewDidEndEditing(_ view: UITextView) {
            if parent.focused { parent.focused = false }
        }
    }
    func makeCoordinator() -> Coordinator { Coordinator(self) }
    func makeUIView(context: Context) -> TextView {
        let view = TextView()
        view.delegate = context.coordinator
        view.backgroundColor = .clear
        view.textContainerInset = .zero
        view.textContainer.lineFragmentPadding = 0
        view.textColor = UIColor(ConversationColors.text)
        view.tintColor = UIColor(ConversationColors.accent)
        view.accessibilityLabel = "Message"
        view.accessibilityIdentifier = "message"
        view.hint.numberOfLines = 0
        view.hint.textColor = UIColor(ConversationColors.muted)
        view.hint.isAccessibilityElement = false
        view.addSubview(view.hint)
        view.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        return view
    }
    func updateUIView(_ view: TextView, context: Context) {
        let changedChat = context.coordinator.parent.chat != chat
        context.coordinator.parent = self
        if view.font != font { view.font = font }
        view.hint.font = font
        view.hint.text = placeholder
        view.setNeedsLayout()
        if changedChat || view.text != text {
            context.coordinator.updating = true
            if view.markedTextRange != nil { view.unmarkText() }
            view.text = text
            if changedChat { view.undoManager?.removeAllActions() }
            context.coordinator.updating = false
        }
        view.hint.isHidden = !view.text.isEmpty
        if focused && !view.isFirstResponder { view.becomeFirstResponder() }
        else if !focused && view.isFirstResponder { view.resignFirstResponder() }
    }
    func sizeThatFits(_ proposal: ProposedViewSize, uiView: TextView, context: Context) -> CGSize? {
        guard let width = proposal.width else { return nil }
        let measured = uiView.sizeThatFits(CGSize(width: width, height: .greatestFiniteMagnitude))
        let hintHeight = uiView.text.isEmpty ? uiView.hint.sizeThatFits(CGSize(width: width, height: .greatestFiniteMagnitude)).height : 0
        let height = max(24, min(ceil(max(measured.height, hintHeight)), ceil(font.lineHeight * 6)))
        return CGSize(width: width, height: min(height, max(24, proposal.height ?? height)))
    }
}

private struct ConversationButtonStyle: ButtonStyle {
    @Environment(\.isEnabled) private var enabled
    func makeBody(configuration: Configuration) -> some View {
        configuration.label.contentShape(Rectangle()).background(configuration.isPressed ? ConversationColors.accentSoft : .clear, in: RoundedRectangle(cornerRadius: 9)).opacity(enabled ? 1 : 0.35)
    }
}

private struct VoiceIndicator: View {
    var store: ConversationStore
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    private var capturing: Bool { store.captureRunning && !store.microphoneMuted }
    private var processing: Bool {
        store.voiceOn && (store.snapshot?.voice.processing ?? ["decoding", "thinking"].contains(store.snapshot?.voice.phase ?? ""))
    }
    private var sent: Bool {
        guard store.voiceOn, !store.reconnecting, !store.playbackRunning,
              let turn = store.confirmedVoiceTurn, let snapshot = store.snapshot else { return false }
        return turn == snapshot.turn && ["thinking", "speaking"].contains(snapshot.voice.phase)
    }
    private var title: String {
        if store.playbackRunning { return "Speaking" }
        if store.reconnecting { return "Reconnecting" }
        if store.voiceOn, store.snapshot?.voice.phase == "decoding" { return "Transcribing…" }
        if sent { return "Sent · Waiting for reply" }
        if processing { return "Processing" }
        if store.voiceOn, store.snapshot?.voice.phase == "speaking" { return "Preparing reply" }
        if capturing { return store.voiceOn && store.snapshot?.voice.phase == "recording" ? "Recording" : "Listening" }
        return store.microphoneMuted ? "Microphone muted" : ""
    }
    var body: some View {
        if !title.isEmpty {
            HStack(spacing: 7) {
                Group {
                    if sent {
                        Image(systemName: "checkmark.circle.fill").font(.title2).foregroundStyle(ConversationColors.active)
                    } else if store.reconnecting {
                        Image(systemName: "wifi.exclamationmark")
                    } else if store.snapshot?.voice.phase == "decoding" {
                        Image(systemName: "text.bubble")
                    } else if capturing, let microphone = store.microphone {
                        VoiceWaveform(microphone: microphone).id(ObjectIdentifier(microphone))
                            .foregroundStyle(ConversationColors.active)
                    } else {
                        Image(systemName: "mic.slash")
                    }
                }.frame(width: 54, height: 24)
                if processing || store.playbackRunning || store.snapshot?.voice.phase == "speaking" {
                    Rectangle().fill(ConversationColors.line).frame(width: 1, height: 22)
                    Group {
                        if store.playbackRunning { Image(systemName: "speaker.wave.2") }
                        else if store.snapshot?.paused == true { Image(systemName: "pause.fill") }
                        else if reduceMotion { Image(systemName: "hourglass") }
                        else { ProgressView().tint(ConversationColors.text) }
                    }.frame(width: 20, height: 24).foregroundStyle(ConversationColors.text)
                }
            }.font(.callout).dynamicTypeSize(.medium).padding(.horizontal, 8).frame(height: 44)
                .background(ConversationColors.surface, in: Capsule())
                .overlay(Capsule().strokeBorder(ConversationColors.line, lineWidth: 0.5))
                .accessibilityElement(children: .ignore).accessibilityLabel(title).accessibilityIdentifier("voiceTitle")
                .accessibilityValue(capturing ? "Microphone active" : "Microphone inactive")
        }
    }
}

struct VoiceWaveform: View {
    let microphone: MicrophoneBuffer
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var heights = Array(repeating: 4.0, count: 11)

    var body: some View {
        HStack(spacing: 3) {
            ForEach(heights.indices, id: \.self) { index in
                Capsule().frame(width: 2, height: heights[index])
            }
        }.frame(width: 54, height: 24).accessibilityHidden(true)
            .animation(reduceMotion ? nil : .linear(duration: 0.032), value: heights)
            .task(id: scenePhase) {
                heights = Array(repeating: 4, count: 11)
                guard scenePhase == .active else { return }
                while !Task.isCancelled {
                    let rms = microphone.level
                    // Follow local capture within a frame pair, over the −60…−18 dBFS range.
                    let height = rms > 0 ? 4 + 18 * min(1, max(0, (20 * log10(rms) + 60) / 42)) : 4
                    heights.removeFirst(); heights.append(height)
                    do { try await Task.sleep(for: .milliseconds(32)) }
                    catch { return }
                }
            }
    }
}
