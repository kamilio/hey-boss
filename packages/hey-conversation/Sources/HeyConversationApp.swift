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

struct ConversationView: View {
    @Bindable var store: ConversationStore
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.horizontalSizeClass) private var sizeClass
    @State private var link = ""
    @State private var forget = false
    @FocusState private var composerFocused: Bool
    @State private var atLatestMessage = true
    @ScaledMetric(relativeTo: .body) private var messageSize = 15.0
    private var wide: Bool { sizeClass == .regular }

    var body: some View {
        ZStack(alignment: .leading) {
            ConversationColors.background.ignoresSafeArea()
                .overlay { RadialGradient(colors: [ConversationColors.blueGlow, .clear], center: .topTrailing, startRadius: 0, endRadius: 650).ignoresSafeArea() }
                .overlay { RadialGradient(colors: [ConversationColors.greenGlow, .clear], center: .bottomLeading, startRadius: 0, endRadius: 600).ignoresSafeArea() }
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
        .animation(reduceMotion ? nil : .easeOut(duration: 0.18), value: store.showChats)
        .sheet(isPresented: $store.showSettings) { settings }
        .task(id: wide) { if wide && store.transport != nil { await store.history() } }
    }

    private var welcome: some View {
        GeometryReader { geometry in
            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    Image("Brand").resizable().frame(width: 52, height: 52).clipShape(RoundedRectangle(cornerRadius: 15)).padding(.bottom, 24)
                    Text("Connect to your Mac").font(.system(size: 26, weight: .semibold)).padding(.bottom, 24)
                    Text("Sign-in link").font(.system(size: 12, weight: .semibold)).padding(.bottom, 8)
                    SecureField("Sign-in link", text: $link, prompt: Text("Paste your sign-in link").foregroundStyle(ConversationColors.muted))
                        .font(.body).textContentType(.password).autocorrectionDisabled().textInputAutocapitalization(.never)
                        .padding(.horizontal, 12).frame(minHeight: 46)
                        .background(ConversationColors.input, in: RoundedRectangle(cornerRadius: 8))
                        .overlay { RoundedRectangle(cornerRadius: 8).strokeBorder(ConversationColors.line) }
                        .accessibilityIdentifier("signInLink")
                    Button { Task { await store.connect(link); if store.transport != nil { link = "" } } } label: {
                        HStack { if store.busy { ProgressView().tint(.white) }; Text(store.busy ? "Connecting…" : "Connect").font(.system(size: 15, weight: .semibold)) }
                            .frame(maxWidth: .infinity, minHeight: 44).foregroundStyle(.white)
                            .background(ConversationColors.primary, in: RoundedRectangle(cornerRadius: 9))
                    }.buttonStyle(.plain).disabled(link.isEmpty || store.busy).opacity(link.isEmpty ? 0.55 : 1)
                        .padding(.top, 14).accessibilityIdentifier("connect")
                    if !store.notice.isEmpty { notice(store.notice).padding(.top, 12) }
                    Divider().padding(.vertical, 20)
                    DisclosureGroup("Get your sign-in link") {
                        Text("hey-boss chat web --copy-link").font(.system(.footnote, design: .monospaced)).textSelection(.enabled).padding(.top, 10)
                    }.font(.footnote).foregroundStyle(ConversationColors.muted)
                }.padding(26).frame(maxWidth: 400)
                    .background(ConversationColors.surface, in: RoundedRectangle(cornerRadius: 18))
                    .overlay { RoundedRectangle(cornerRadius: 18).strokeBorder(ConversationColors.line) }
                    .padding(20).frame(maxWidth: .infinity).frame(minHeight: geometry.size.height)
            }.scrollDismissesKeyboard(.interactively)
        }
    }

    private var header: some View {
        HStack(spacing: 4) {
            Image("Brand").resizable().accessibilityHidden(true).frame(width: 28, height: 28).clipShape(RoundedRectangle(cornerRadius: 7)).padding(.trailing, 6)
            VStack(alignment: .leading, spacing: 1) {
                Text("Hey Boss").font(.system(size: 17, weight: .semibold))
                Text("Conversations").font(.system(size: 12)).foregroundStyle(ConversationColors.muted)
            }
            Spacer(minLength: 0)
            if !wide { icon("Chats", "sidebar.left") { composerFocused = false; store.showChats = true; Task { await store.history() } } }
            icon("New conversation", "square.and.pencil") { composerFocused = false; Task { await store.select(nil) } }.disabled(store.busy || !store.connected)
            icon("Connection settings", "ellipsis") { composerFocused = false; store.showSettings = true }
        }.padding(.horizontal, 16).padding(.vertical, 4)
            .background(ConversationColors.surface)
            .overlay(alignment: .bottom) { Rectangle().fill(ConversationColors.line).frame(height: 0.5) }
    }

    private var timeline: some View {
        ScrollViewReader { proxy in
            GeometryReader { geometry in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 16) {
                        if store.messages.isEmpty && store.saved.outbox.filter({ $0.chat == store.saved.chat }).isEmpty && !store.voiceOn && !store.voiceStarting {
                            VStack(spacing: 12) {
                                Image(systemName: "waveform").font(.system(size: 32)).foregroundStyle(ConversationColors.accent)
                                Text(store.snapshot?.heading ?? "Start a conversation").font(.system(size: 21, weight: .semibold))
                                if let hint = store.snapshot?.hint, !hint.isEmpty { Text(hint).font(.system(size: 13)).foregroundStyle(ConversationColors.muted) }
                            }.multilineTextAlignment(.center).frame(maxWidth: .infinity).frame(minHeight: max(0, geometry.size.height - 49))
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
                            }
                        }
                        ForEach(store.saved.outbox.filter { $0.chat == store.saved.chat }) { item in
                            VStack(alignment: .trailing, spacing: 6) {
                                Text(item.text).font(.system(size: 16)).padding(.horizontal, 12).padding(.vertical, 9)
                                    .background(ConversationColors.accentSoft, in: RoundedRectangle(cornerRadius: 12))
                                Label("Waiting to send", systemImage: "clock").font(.caption).foregroundStyle(ConversationColors.muted)
                            }.frame(maxWidth: .infinity, alignment: .trailing)
                        }
                        ForEach(store.snapshot?.queue ?? []) { item in
                            VStack(alignment: .trailing, spacing: 6) { Text(item.text); Label("Queued", systemImage: "clock").font(.caption).foregroundStyle(ConversationColors.muted) }
                                .frame(maxWidth: .infinity, alignment: .trailing)
                        }
                        Color.clear.frame(height: 1).id("bottom")
                    }.padding(.horizontal, 20).padding(.vertical, 16).frame(maxWidth: 768).frame(maxWidth: .infinity)
                }.scrollDismissesKeyboard(.interactively)
                    .onScrollGeometryChange(for: Bool.self) { $0.contentSize.height - $0.visibleRect.maxY < 80 } action: { _, latest in atLatestMessage = latest }
                    .onAppear { proxy.scrollTo("bottom", anchor: .bottom) }
                    .onChange(of: store.messages.count + store.saved.outbox.count) { _, _ in
                        if atLatestMessage { proxy.scrollTo("bottom", anchor: .bottom) }
                    }
                    .onChange(of: store.snapshot?.revision) { _, _ in
                        if atLatestMessage { proxy.scrollTo("bottom", anchor: .bottom) }
                    }
                    .onChange(of: store.saved.chat) { _, _ in atLatestMessage = true; proxy.scrollTo("bottom", anchor: .bottom) }
                    .overlay(alignment: .bottom) {
                        if !atLatestMessage {
                            Button("Back to latest") { withAnimation(reduceMotion ? nil : .easeOut(duration: 0.18)) { proxy.scrollTo("bottom", anchor: .bottom) } }
                                .font(.footnote).padding(12).background(ConversationColors.solid, in: RoundedRectangle(cornerRadius: 9)).padding(8)
                        }
                    }
            }
            .safeAreaInset(edge: .bottom, spacing: 0) { composer }
        }
    }

    private var composer: some View {
        VStack(alignment: .leading, spacing: 8) {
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
                .font(.body).lineLimit(1...6).frame(minHeight: 36, alignment: .topLeading).focused($composerFocused).accessibilityIdentifier("message")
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
                    if !store.connected { Text("Reconnecting").font(.caption).foregroundStyle(ConversationColors.muted) }
                }
                if !store.voiceOn && store.snapshot?.canCancel == true {
                    icon("Stop reply", "stop") { Task { await store.action("cancel") } }
                }
                Button { Task { await store.send() } } label: {
                    Image(systemName: "arrow.up.circle.fill").font(.system(size: 27)).frame(width: 44, height: 44)
                }.buttonStyle(ConversationButtonStyle()).foregroundStyle(ConversationColors.text)
                    .disabled(store.draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || store.saved.chat == nil).accessibilityLabel("Send message")
            }.foregroundStyle(ConversationColors.muted).padding(.horizontal, -6)
        }.padding(.horizontal, 14).padding(.top, 14).padding(.bottom, 8)
            .background(ConversationColors.surface, in: RoundedRectangle(cornerRadius: 18))
            .overlay { RoundedRectangle(cornerRadius: 18).strokeBorder(composerFocused ? ConversationColors.accent.opacity(0.35) : ConversationColors.line) }
            .padding(.horizontal, 16).padding(.top, 8).padding(.bottom, 10).frame(maxWidth: 768).frame(maxWidth: .infinity)
    }

    private var history: some View {
        VStack(spacing: 0) {
            HStack { Text("Chats").font(.headline); Spacer(); if !wide { Button("Done") { store.showChats = false }.frame(minHeight: 44) } }.padding(.horizontal, 20).padding(.vertical, 6)
            Button { Task { await store.select(nil) } } label: { Label("New chat", systemImage: "plus").frame(maxWidth: .infinity, alignment: .leading).frame(minHeight: 44) }.padding(.horizontal, 20)
            List {
                ForEach(store.chats) { chat in
                    Button { store.showChats = false; if chat.id != store.saved.chat { Task { await store.select(chat.id) } } } label: {
                        HStack {
                            Text(chat.title).lineLimit(2).foregroundStyle(ConversationColors.text)
                            Spacer(minLength: 4)
                            if chat.id == store.saved.chat { Circle().fill(ConversationColors.accent).frame(width: 6, height: 6) }
                        }.frame(minHeight: 44)
                    }.listRowBackground(chat.id == store.saved.chat ? ConversationColors.accentSoft : .clear).listRowSeparator(.hidden)
                }
                if store.chatNext != nil { Button("More chats") { Task { await store.history(more: true) } }.listRowBackground(Color.clear) }
            }.listStyle(.plain).scrollContentBackground(.hidden).refreshable { await store.history() }
        }.background(ConversationColors.solid).accessibilityIdentifier("chatDrawer")
    }

    private func icon(_ label: String, _ symbol: String, action: @escaping () -> Void) -> some View {
        Button(action: action) { Image(systemName: symbol).font(.system(size: 19, weight: .regular)).frame(width: 44, height: 44) }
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
                Section("Connection") {
                    Label(store.transport?.connection.origin.host ?? "Your Mac", systemImage: "laptopcomputer")
                    LabeledContent("Connection") { Text(store.connected ? store.transport?.route ?? "Wi-Fi" : "Reconnecting").accessibilityIdentifier("connectionRoute") }
                    LabeledContent("Private tunnel", value: store.transport?.connection.remote == nil ? "Not configured" : "Ready")
                    if !store.remoteNotice.isEmpty && store.transport?.connection.remote == nil { Text(store.remoteNotice).font(.footnote).foregroundStyle(ConversationColors.muted) }
                    Button("Check remote access") { Task { await store.setupRemote() } }
                }.listRowBackground(ConversationColors.solid)
                Section { Button("Disconnect this iPhone", role: .destructive) { forget = true } }.listRowBackground(ConversationColors.solid)
            }.scrollContentBackground(.hidden).background(ConversationColors.background)
                .navigationTitle("Conversation settings").navigationBarTitleDisplayMode(.inline)
                .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { store.showSettings = false } } }
                .confirmationDialog("Disconnect this iPhone?", isPresented: $forget, titleVisibility: .visible) {
                    Button("Disconnect", role: .destructive) { Task { await store.disconnect() } }
                } message: { Text("This removes the saved connection and unsent messages from this iPhone.") }
        }.presentationDragIndicator(.visible)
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
            Text(store.voiceTitle).font(.system(size: 12)).lineLimit(1)
        }.foregroundStyle(store.reconnecting || store.snapshot?.muted == true ? ConversationColors.muted : ConversationColors.active)
            .frame(minHeight: 44).padding(.horizontal, 6).accessibilityIdentifier("voiceTitle")
    }
}
