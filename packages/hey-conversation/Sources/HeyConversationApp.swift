import SwiftUI
import AVFoundation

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
    @Environment(\.scenePhase) private var scenePhase
    var body: some Scene {
        WindowGroup {
            if NSClassFromString("XCTestCase") != nil {
                Color.clear
            } else {
            ConversationView(store: store)
                .tint(ConversationColors.accent)
                .task { store.startPolling() }
                .onChange(of: scenePhase) { _, phase in store.foreground(phase == .active) }
                .onReceive(NotificationCenter.default.publisher(for: AVAudioSession.interruptionNotification)) { notification in
                    if notification.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt == AVAudioSession.InterruptionType.began.rawValue { store.interrupted() }
                }
                .onReceive(NotificationCenter.default.publisher(for: AVAudioSession.routeChangeNotification)) { notification in
                    if notification.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt == AVAudioSession.RouteChangeReason.oldDeviceUnavailable.rawValue { store.interrupted() }
                }
                .onReceive(NotificationCenter.default.publisher(for: AVAudioSession.mediaServicesWereResetNotification)) { _ in store.interrupted() }
            }
        }
    }
}

struct ConversationView: View {
    @Bindable var store: ConversationStore
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.horizontalSizeClass) private var sizeClass
    @State private var profile = ""
    @State private var copiedPairingCommand = false
    @State private var updatingConnection = false
    @State private var pairing: Task<Void, Never>?
    @State private var forget = false
    @FocusState private var composerFocused: Bool
    @State private var atLatestMessage = true
    @ScaledMetric(relativeTo: .body) private var messageSize = 16.0
    @ScaledMetric(relativeTo: .headline) private var titleSize = 17.0
    private var wide: Bool { sizeClass == .regular }

    var body: some View {
        ZStack(alignment: .leading) {
            ConversationColors.background.ignoresSafeArea()
                .overlay { RadialGradient(colors: [ConversationColors.blueGlow, .clear], center: UnitPoint(x: 1, y: -0.18), startRadius: 0, endRadius: 650).ignoresSafeArea() }
                .overlay { RadialGradient(colors: [ConversationColors.greenGlow, .clear], center: UnitPoint(x: -0.15, y: 0.95), startRadius: 0, endRadius: 600).ignoresSafeArea() }
            if store.transport == nil { welcome }
            else {
                HStack(spacing: 0) {
                    if wide { history.frame(width: 290); Divider() }
                    VStack(spacing: 0) { header; timeline }
                }.accessibilityHidden(store.showChats && !wide)
                if store.showChats && !wide {
                    Color.black.opacity(0.22).ignoresSafeArea().onTapGesture { store.showChats = false }.accessibilityLabel("Close chats")
                    history.frame(maxWidth: 320).background(ConversationColors.solid)
                        .clipShape(UnevenRoundedRectangle(bottomTrailingRadius: 18, topTrailingRadius: 18))
                        .transition(.move(edge: .leading))
                        .simultaneousGesture(DragGesture().onEnded { if $0.translation.width < -60 && abs($0.translation.width) > abs($0.translation.height) { store.showChats = false } })
                        .accessibilityAction(.escape) { store.showChats = false }
                }
            }
        }
        .foregroundStyle(ConversationColors.text)
        .font(.system(size: messageSize))
        .animation(reduceMotion ? nil : .easeOut(duration: 0.18), value: store.showChats)
        .sheet(isPresented: $store.showSettings) { settings }
        .task(id: wide) { if wide && store.transport != nil { await store.history() } }
    }

    private var welcome: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 0) {
                Image("Brand").resizable().accessibilityHidden(true).frame(width: 36, height: 36)
                    .clipShape(RoundedRectangle(cornerRadius: 9)).padding(.bottom, 16)
                Text(updatingConnection ? "Update connection" : "Connect to your Mac").font(.system(size: titleSize, weight: .semibold)).padding(.bottom, 16)
                Button {
                    UIPasteboard.general.string = store.pairingCommand
                    copiedPairingCommand = true
                } label: {
                    Label(copiedPairingCommand ? "Command copied" : "Copy pairing command", systemImage: copiedPairingCommand ? "checkmark" : "doc.on.doc")
                        .frame(maxWidth: .infinity, minHeight: 44)
                        .background(ConversationColors.accentSoft, in: RoundedRectangle(cornerRadius: 9))
                }.buttonStyle(.plain).accessibilityIdentifier("copyPairingCommand")
                    .contextMenu {
                        Button("Create new pairing identity", systemImage: "arrow.triangle.2.circlepath") {
                            store.replacePairingIdentity()
                            if store.notice.isEmpty { profile = ""; UIPasteboard.general.string = store.pairingCommand; copiedPairingCommand = true }
                        }.disabled(store.busy || store.voiceOn || store.voiceStarting)
                    }
                Text("Run on your Mac, then paste the profile.").font(.footnote).foregroundStyle(ConversationColors.muted).padding(.top, 8).padding(.bottom, 20)
                Text("Connection profile").font(.footnote.weight(.semibold)).padding(.bottom, 8)
                SecureField("Connection profile", text: $profile, prompt: Text("Paste profile").foregroundStyle(ConversationColors.muted))
                    .font(.system(size: messageSize)).autocorrectionDisabled().textInputAutocapitalization(.never)
                    .padding(.horizontal, 12).frame(minHeight: 46)
                    .background(ConversationColors.input, in: RoundedRectangle(cornerRadius: 8))
                    .overlay { RoundedRectangle(cornerRadius: 8).strokeBorder(ConversationColors.line) }
                    .accessibilityIdentifier("connectionProfile")
                Button {
                    pairing = Task {
                        await store.connect(profile)
                        guard !Task.isCancelled else { return }
                        if store.transport != nil && store.notice.isEmpty { profile = ""; updatingConnection = false }
                        pairing = nil
                    }
                } label: {
                    HStack { if store.busy { ProgressView().tint(.white) }; Text(store.busy ? "Connecting…" : "Connect").fontWeight(.semibold) }
                        .frame(maxWidth: .infinity, minHeight: 44).foregroundStyle(.white)
                        .background(ConversationColors.primary, in: RoundedRectangle(cornerRadius: 9))
                }.buttonStyle(.plain).disabled(profile.isEmpty || store.busy)
                    .padding(.top, 14).accessibilityIdentifier("connect")
                if !store.notice.isEmpty { notice(store.notice).padding(.top, 12) }
            }.padding(20).frame(maxWidth: 400)
                .background(ConversationColors.surface, in: RoundedRectangle(cornerRadius: 18))
                .overlay { RoundedRectangle(cornerRadius: 18).strokeBorder(ConversationColors.line) }
                .padding(20).frame(maxWidth: .infinity)
        }.defaultScrollAnchor(.center, for: .alignment).scrollDismissesKeyboard(.interactively)
            .font(.system(size: messageSize)).foregroundStyle(ConversationColors.text)
    }

    private var header: some View {
        HStack(spacing: 4) {
            Image("Brand").resizable().accessibilityHidden(true).frame(width: 24, height: 24).clipShape(RoundedRectangle(cornerRadius: 6)).padding(.trailing, 4)
            Text("Conversations").font(.system(size: titleSize, weight: .semibold)).lineLimit(1)
            Spacer(minLength: 0)
            if !wide { icon("Chats", "sidebar.left") { composerFocused = false; store.showChats = true; Task { await store.history() } } }
            icon("New conversation", "square.and.pencil") { composerFocused = false; Task { await store.select(nil) } }.disabled(store.busy || !store.connected)
            icon("Connection settings", "ellipsis") { composerFocused = false; store.showSettings = true }
        }.padding(.horizontal, 12)
            .background(ConversationColors.header)
            .overlay(alignment: .bottom) { Rectangle().fill(ConversationColors.line).frame(height: 0.5) }
    }

    private var timeline: some View {
        ScrollViewReader { proxy in
            VStack(spacing: 0) {
            GeometryReader { geometry in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 16) {
                        if let start = store.snapshot?.start, start > 0 {
                            Button("Earlier messages") { Task { await store.page(before: start) } }
                                .font(.footnote).frame(maxWidth: .infinity, minHeight: 44)
                                .disabled(store.busy || !store.connected)
                        }
                        if store.messages.isEmpty && store.saved.outbox.filter({ $0.chat == store.saved.chat }).isEmpty && (store.snapshot?.queue?.isEmpty ?? true) && !store.voiceOn && !store.voiceStarting {
                            VStack(spacing: 12) {
                                Image(systemName: "waveform").font(.system(size: 32)).foregroundStyle(ConversationColors.accent)
                                Text(store.snapshot?.heading ?? "Start a conversation").font(.system(size: titleSize, weight: .semibold))
                                if let hint = store.snapshot?.hint, !hint.isEmpty { Text(hint).font(.footnote).foregroundStyle(ConversationColors.muted) }
                            }.multilineTextAlignment(.center).frame(maxWidth: .infinity).frame(minHeight: max(0, geometry.size.height - 41))
                        }
                        ForEach(store.messages) { message in
                            HStack(alignment: .top, spacing: 0) {
                                if message.speaker == "You" { Spacer(minLength: geometry.size.width * 0.16) }
                                if message.speaker == "You" {
                                    Text(message.text ?? "").font(.system(size: messageSize)).lineSpacing(4).textSelection(.enabled)
                                        .padding(.horizontal, 12).padding(.vertical, 9)
                                        .background(ConversationColors.accentSoft, in: RoundedRectangle(cornerRadius: 12))
                                } else {
                                    ConversationMessage(text: message.text ?? "")
                                }
                                if message.speaker != "You" { Spacer(minLength: 0) }
                            }.accessibilityElement(children: .contain).accessibilityLabel(message.speaker)
                        }
                        ForEach(store.saved.outbox.filter { item in item.chat == store.saved.chat && !(store.snapshot?.queue?.contains { $0.id.lowercased() == item.id.lowercased() } ?? false) }) { item in
                            VStack(alignment: .trailing, spacing: 6) {
                                Text(item.text).font(.system(size: messageSize)).padding(.horizontal, 12).padding(.vertical, 9)
                                    .background(ConversationColors.accentSoft, in: RoundedRectangle(cornerRadius: 12))
                                Label("Waiting to send", systemImage: "clock").font(.footnote).foregroundStyle(ConversationColors.muted)
                            }.frame(maxWidth: .infinity, alignment: .trailing)
                                .contextMenu {
                                    Button("Remove queued message", systemImage: "trash", role: .destructive) {
                                        Task { await store.removeQueued(item.id, chat: item.chat) }
                                    }.tint(ConversationColors.danger).disabled(store.busy)
                                }
                                .id("outbox-\(item.id)")
                        }
                        ForEach(store.snapshot?.queue ?? []) { item in
                            VStack(alignment: .trailing, spacing: 6) {
                                Text(item.text).font(.system(size: messageSize)).padding(.horizontal, 12).padding(.vertical, 9)
                                    .background(ConversationColors.accentSoft, in: RoundedRectangle(cornerRadius: 12))
                                Label(store.snapshot?.queuePaused == true ? "Queued · paused" : "Queued", systemImage: "clock").font(.footnote).foregroundStyle(ConversationColors.muted)
                            }
                                .frame(maxWidth: .infinity, alignment: .trailing)
                                .contextMenu {
                                    Button("Remove queued message", systemImage: "trash", role: .destructive) {
                                        if let chat = store.saved.chat { Task { await store.removeQueued(item.id, chat: chat) } }
                                    }.tint(ConversationColors.danger).disabled(store.busy || !store.connected)
                                }
                                .id("queue-\(item.id)")
                        }
                        Color.clear.frame(height: 1).id("bottom")
                    }.padding(.horizontal, 20).padding(.vertical, 12).frame(maxWidth: 768).frame(maxWidth: .infinity).id("top")
                }.scrollDismissesKeyboard(.interactively)
                    .defaultScrollAnchor(.bottom, for: .initialOffset)
                    .onScrollPhaseChange { old, phase, context in
                        if phase == .tracking || phase == .interacting { atLatestMessage = false }
                        else if phase == .idle, old != .animating {
                            atLatestMessage = context.geometry.contentSize.height - context.geometry.visibleRect.maxY < 80
                        }
                    }
                    .onAppear { proxy.scrollTo("bottom", anchor: .bottom) }
                    .onChange(of: geometry.size) { _, _ in
                        if store.before == nil, atLatestMessage { proxy.scrollTo("bottom", anchor: .bottom) }
                    }
                    .onChange(of: store.messages.count + store.saved.outbox.count + (store.snapshot?.queue?.count ?? 0)) { _, _ in
                        if store.before == nil, atLatestMessage { proxy.scrollTo("bottom", anchor: .bottom) }
                    }
                    .onChange(of: store.snapshot?.revision) { _, _ in
                        if store.before == nil, atLatestMessage { proxy.scrollTo("bottom", anchor: .bottom) }
                    }
                    .onChange(of: store.snapshot?.start) { _, _ in
                        if store.before != nil || atLatestMessage {
                            proxy.scrollTo(store.before == nil ? "bottom" : "top", anchor: store.before == nil ? .bottom : .top)
                        }
                    }
                    .onChange(of: store.saved.chat) { _, _ in atLatestMessage = true; proxy.scrollTo("bottom", anchor: .bottom) }
                    .overlay(alignment: .bottom) {
                        if store.before != nil || !atLatestMessage {
                            Button(store.before == nil ? "Back to latest" : "Latest messages") {
                                atLatestMessage = true
                                if store.before != nil { Task { await store.page(before: nil) } }
                                else { withAnimation(reduceMotion ? nil : .easeOut(duration: 0.18)) { proxy.scrollTo("bottom", anchor: .bottom) } }
                            }.disabled(store.before != nil && (store.busy || !store.connected))
                                .font(.footnote).padding(12).background(ConversationColors.solid, in: RoundedRectangle(cornerRadius: 9)).padding(8)
                        }
                    }
            }.clipped()
            composer
            }
        }
    }

    private var composer: some View {
        VStack(alignment: .leading, spacing: 4) {
            if let approval = store.snapshot?.approval {
                ScrollView { Text(approval.text).font(.footnote).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading) }.frame(maxHeight: 160)
                HStack {
                    Button("Decline") { Task { await store.action("decline", ["text": approval.id]) } }.frame(minHeight: 44)
                    Spacer()
                    Button("Allow once") { Task { await store.action("allow", ["text": approval.id]) } }.buttonStyle(.borderedProminent)
                }
                Divider()
            }
            if !store.notice.isEmpty { notice(store.notice) }
            TextField("Message", text: $store.draft, prompt: Text(store.snapshot?.placeholder ?? "Message Hey Boss…").foregroundStyle(ConversationColors.muted), axis: .vertical)
                .font(.system(size: messageSize)).lineLimit(1...6).frame(minHeight: 24, alignment: .topLeading).focused($composerFocused).accessibilityIdentifier("message")
            HStack(spacing: 0) {
                if store.voiceOn || store.voiceStarting {
                    VoiceIndicator(store: store)
                    Spacer(minLength: 0)
                    icon(store.snapshot?.muted == true ? "Unmute microphone" : "Mute microphone", store.snapshot?.muted == true ? "mic.slash" : "mic") { Task { await store.action("mute") } }
                        .foregroundStyle(store.snapshot?.muted == true ? ConversationColors.danger : ConversationColors.muted).disabled(store.voiceStarting)
                    if store.phase == "recording" {
                        icon("Send voice message", "arrow.up") { Task { await store.action("finish") } }
                    } else if store.snapshot?.canPause == true {
                        icon(store.snapshot?.paused == true ? "Resume reply" : "Pause reply", store.snapshot?.paused == true ? "play" : "pause") { Task { await store.action("pause") } }
                    }
                    if store.snapshot?.interruptLabel != nil || store.snapshot?.voice.interrupt == true || store.snapshot?.canCancel == true {
                        Menu {
                            if store.snapshot?.interruptLabel != nil || store.snapshot?.voice.interrupt == true {
                                Button("Speak now", systemImage: "mic") { Task { await store.action("interrupt") } }
                            }
                            if store.snapshot?.canCancel == true {
                                Button("Stop reply", systemImage: "stop") { Task { await store.action("cancel") } }
                            }
                        } label: { Image(systemName: "ellipsis").frame(width: 44, height: 44) }.accessibilityLabel("Reply controls")
                    }
                    icon("End voice", "xmark") { Task { await store.stopVoice() } }.accessibilityIdentifier("endVoice")
                } else {
                    icon("Start voice", "waveform") { composerFocused = false; store.startVoice() }
                        .disabled(!store.connected || store.busy).accessibilityIdentifier("startVoice")
                    Spacer(minLength: 0)
                    if !store.connected { Text("Reconnecting").font(.footnote).foregroundStyle(ConversationColors.muted) }
                }
                if store.snapshot?.queuePaused == true && store.snapshot?.queue?.isEmpty == false {
                    icon("Resume queued messages", "play") { Task { await store.resumeQueue() } }.disabled(!store.connected || store.busy)
                }
                if !store.voiceOn && store.snapshot?.canCancel == true {
                    icon("Stop reply", "stop") { Task { await store.action("cancel") } }
                }
                Button { Task { await store.send() } } label: {
                    Image(systemName: "arrow.up.circle.fill").font(.system(size: 27)).frame(width: 44, height: 44)
                }.buttonStyle(ConversationButtonStyle()).foregroundStyle(ConversationColors.text)
                    .disabled(store.draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || store.saved.chat == nil).accessibilityLabel("Send message")
            }.foregroundStyle(ConversationColors.muted).padding(.horizontal, -6)
        }.padding(.horizontal, 14).padding(.top, 12).padding(.bottom, 4)
            .background(ConversationColors.surface, in: RoundedRectangle(cornerRadius: 18))
            .background(ConversationColors.background, in: RoundedRectangle(cornerRadius: 18))
            .overlay { RoundedRectangle(cornerRadius: 18).strokeBorder(composerFocused ? ConversationColors.accent.opacity(0.35) : ConversationColors.line) }
            .padding(.horizontal, 16).padding(.top, 6).padding(.bottom, 6).frame(maxWidth: 768).frame(maxWidth: .infinity)
    }

    private var history: some View {
        VStack(spacing: 0) {
            HStack { Text("Chats").font(.system(size: titleSize, weight: .semibold)); Spacer(); if !wide { Button("Done") { store.showChats = false }.frame(minHeight: 44) } }.frame(minHeight: 44).padding(.horizontal, 20)
            Button { store.showChats = false; Task { await store.select(nil) } } label: { Label("New chat", systemImage: "plus").frame(maxWidth: .infinity, alignment: .leading).frame(minHeight: 44) }.padding(.horizontal, 20)
            List {
                ForEach(store.chats) { chat in
                    Button { store.showChats = false; if chat.id != store.saved.chat { Task { await store.select(chat.id) } } } label: {
                        HStack {
                            Text(chat.title).lineLimit(2).foregroundStyle(ConversationColors.text)
                            Spacer(minLength: 4)
                            if chat.id == store.saved.chat { Circle().fill(ConversationColors.accent).frame(width: 6, height: 6) }
                        }
                    }.listRowInsets(EdgeInsets(top: 8, leading: 20, bottom: 8, trailing: 20)).listRowBackground(chat.id == store.saved.chat ? ConversationColors.accentSoft : .clear).listRowSeparator(.hidden)
                }
                if store.chatNext != nil { Button("More chats") { Task { await store.history(more: true) } }.listRowBackground(Color.clear) }
            }.environment(\.defaultMinListRowHeight, 44).listStyle(.plain).scrollContentBackground(.hidden).refreshable { await store.history() }
        }.background(ConversationColors.solid).accessibilityIdentifier("chatDrawer")
    }

    private func icon(_ label: String, _ symbol: String, action: @escaping () -> Void) -> some View {
        Button(action: action) { Image(systemName: symbol).font(.system(size: 18, weight: .regular)).frame(width: 44, height: 44) }
            .buttonStyle(ConversationButtonStyle()).accessibilityLabel(label)
    }
    private func notice(_ text: String) -> some View {
        Text(text).font(.footnote).foregroundStyle(ConversationColors.danger).fixedSize(horizontal: false, vertical: true).accessibilityIdentifier("notice")
    }
    private var settings: some View {
        NavigationStack {
            Form {
                if let snapshot = store.snapshot, !snapshot.models.isEmpty {
                    Section {
                        Picker("Model", selection: Binding(get: { store.snapshot?.model ?? "" }, set: { model in Task { await store.action("model", ["text": model]) } })) {
                            ForEach(snapshot.models) { model in Text(model.name).tag(model.id) }
                        }.disabled(!snapshot.canSelectModel)
                    }.listRowBackground(ConversationColors.solid)
                }
                Section {
                    LabeledContent("Connection") {
                        Text(store.connected ? store.transport?.route ?? "Wi-Fi" : "Reconnecting")
                            .foregroundStyle(ConversationColors.muted).accessibilityIdentifier("connectionRoute")
                    }
                    Button("Update connection") { profile = ""; copiedPairingCommand = false; updatingConnection = true }
                        .disabled(store.voiceOn || store.voiceStarting)
                }.listRowBackground(ConversationColors.solid)
                Section {
                    Button(role: .destructive) { forget = true } label: { Text("Disconnect this iPhone").foregroundStyle(ConversationColors.danger) }
                }.listRowBackground(ConversationColors.solid)
            }.font(.system(size: messageSize)).scrollContentBackground(.hidden).background(ConversationColors.background)
                .navigationTitle("Settings").navigationBarTitleDisplayMode(.inline)
                .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { store.showSettings = false } } }
                .confirmationDialog("Disconnect this iPhone?", isPresented: $forget, titleVisibility: .visible) {
                    Button("Disconnect", role: .destructive) { Task { await store.disconnect() } }
                } message: { Text("This removes the saved connection and unsent messages from this iPhone.") }
        }.presentationDetents([.medium, .large]).presentationDragIndicator(.visible)
            .sheet(isPresented: $updatingConnection) {
                NavigationStack {
                    welcome.background(ConversationColors.background).navigationBarTitleDisplayMode(.inline)
                        .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Cancel") { pairing?.cancel(); updatingConnection = false } } }
                        .onDisappear { pairing?.cancel(); pairing = nil; profile = "" }
                }
            }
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
    var body: some View {
        HStack(spacing: 6) {
            if store.voiceStarting { ProgressView().controlSize(.small) }
            else { Image(systemName: store.snapshot?.muted == true ? "mic.slash" : store.phase == "speaking" ? "speaker.wave.2" : "waveform").font(.system(size: 18)) }
            Text(store.voiceTitle).font(.footnote).lineLimit(1)
        }.foregroundStyle(store.reconnecting || store.snapshot?.muted == true ? ConversationColors.muted : ConversationColors.active)
            .frame(minHeight: 44).padding(.horizontal, 6).accessibilityIdentifier("voiceTitle")
    }
}
