import SwiftUI
import AVFoundation

@main
struct HeyConversationApp: App {
    @State private var store = ConversationStore()
    @Environment(\.scenePhase) private var scenePhase
    var body: some Scene {
        WindowGroup {
            ConversationView(store: store)
                .tint(.mint)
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
    @Environment(\.colorScheme) private var scheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var link = ""
    @State private var forget = false
    @FocusState private var composerFocused: Bool
    @State private var atLatestMessage = true
    private var background: Color { scheme == .dark ? Color(red: 0.055, green: 0.071, blue: 0.10) : Color(red: 0.945, green: 0.954, blue: 0.967) }
    private var accent: Color { scheme == .dark ? Color(red: 0.60, green: 0.89, blue: 0.80) : Color(red: 0.13, green: 0.40, blue: 0.36) }

    var body: some View {
        ZStack {
            background.ignoresSafeArea()
            if store.transport == nil { welcome }
            else { conversation }
        }
        .tint(accent)
        .sheet(isPresented: $store.showChats) { history }
        .sheet(isPresented: $store.showTranscript) { transcript }
        .sheet(isPresented: $store.showSettings) { settings }
        .animation(reduceMotion ? nil : .easeInOut(duration: 0.22), value: store.voiceOn)
        .animation(reduceMotion ? nil : .easeInOut(duration: 0.22), value: store.connected)
    }
    private var welcome: some View {
        ScrollView {
            VStack(spacing: 28) {
                brand.padding(.top, 30)
                VoiceMark(active: false, level: 0, accent: accent).frame(height: 210).padding(.top, 28)
                VStack(spacing: 14) {
                    Text("A little space.\nA real conversation.")
                        .font(.system(size: 36, weight: .medium, design: .serif)).multilineTextAlignment(.center).tracking(-1)
                    Text("Talk things through with Hey Boss.\nYour conversations, connected to your Mac.")
                        .font(.subheadline).foregroundStyle(.secondary).multilineTextAlignment(.center).lineSpacing(4)
                }
                VStack(alignment: .leading, spacing: 14) {
                    Text("CONNECT YOUR MAC").font(.caption2.weight(.semibold)).tracking(2).foregroundStyle(.secondary)
                    SecureField("Paste your sign-in link", text: $link)
                        .textContentType(.password).autocorrectionDisabled().textInputAutocapitalization(.never)
                        .padding(18).background(.primary.opacity(0.045), in: RoundedRectangle(cornerRadius: 18))
                        .accessibilityIdentifier("signInLink")
                    Button { Task { await store.connect(link); if store.transport != nil { link = "" } } } label: {
                        HStack(spacing: 10) {
                            if store.busy { ProgressView().tint(background) }
                            Text(store.busy ? "Connecting…" : "Connect to your Mac").fontWeight(.semibold)
                            if !store.busy { Image(systemName: "arrow.right") }
                        }.frame(maxWidth: .infinity).padding(.vertical, 19)
                    }.buttonStyle(.plain).foregroundStyle(background).background(accent, in: Capsule())
                        .disabled(link.isEmpty || store.busy).opacity(link.isEmpty ? 0.55 : 1).accessibilityIdentifier("connect")
                    if !store.notice.isEmpty { notice(store.notice) }
                    DisclosureGroup("Get your sign-in link") {
                        VStack(alignment: .leading, spacing: 10) {
                            Text("On your Mac, run:")
                            Text("hey-boss chat web --copy-link").font(.system(.footnote, design: .monospaced)).textSelection(.enabled)
                            Text("Paste the copied link above while you’re on the same Wi-Fi. Use the same trusted Wi-Fi certificate as the website.")
                        }.font(.footnote).foregroundStyle(.secondary).padding(.top, 12)
                    }.font(.subheadline).padding(.horizontal, 4)
                }.padding(.top, 8)
                Label("Private by design. Connected to your Mac.", systemImage: "lock.shield")
                    .font(.caption).foregroundStyle(.tertiary).padding(.bottom, 20)
            }.padding(.horizontal, 30).frame(maxWidth: 520).frame(maxWidth: .infinity)
        }.scrollDismissesKeyboard(.interactively)
    }
    private var brand: some View {
        VStack(spacing: 4) {
            Text("HEY CONVERSATION").font(.system(size: 11, weight: .semibold)).tracking(3.5)
            Text(store.transport == nil ? "A voice for your thoughts" : store.title).font(.caption).foregroundStyle(.secondary).lineLimit(1)
        }.accessibilityElement(children: .combine)
    }
    private var conversation: some View {
        VStack(spacing: 0) {
            HStack {
                circle("Conversations", "sidebar.left") { store.showChats = true; Task { await store.history() } }
                Spacer(); brand; Spacer()
                circle("Connection settings", "ellipsis") { store.showSettings = true }
            }.padding(.horizontal, 22).padding(.top, 8)
            ScrollView {
                VStack(spacing: 0) {
                    HStack(spacing: 7) {
                        Circle().fill(store.connected ? accent : .orange).frame(width: 5, height: 5)
                        Text(store.connected ? store.transport?.route ?? "Connected" : "Connecting to your Mac")
                            .accessibilityIdentifier("connectionRoute")
                    }.font(.caption).foregroundStyle(.secondary).padding(.horizontal, 14).padding(.vertical, 9)
                        .background(.primary.opacity(0.035), in: Capsule()).padding(.top, 38)
                    VoiceMark(active: store.voiceOn && !store.reconnecting && store.snapshot?.muted != true,
                              level: store.level, accent: accent).frame(height: 250).padding(.top, 8)
                    VStack(spacing: 14) {
                        Text(store.voiceTitle).font(.system(size: 34, weight: .medium, design: .serif)).tracking(-0.8)
                            .multilineTextAlignment(.center).accessibilityIdentifier("voiceTitle")
                        Text(subtitle).font(.subheadline).foregroundStyle(.secondary).multilineTextAlignment(.center)
                            .lineSpacing(4).frame(maxWidth: 310).frame(minHeight: 44)
                    }.padding(.horizontal, 28)
                    if let passage = store.snapshot?.passage, !passage.isEmpty, store.voiceOn {
                        Text(passage).font(.body).lineSpacing(5).multilineTextAlignment(.center).lineLimit(4)
                            .padding(22).frame(maxWidth: 420).transition(.opacity)
                    }
                    if let approval = store.snapshot?.approval {
                        VStack(alignment: .leading, spacing: 12) {
                            Label("Your approval", systemImage: "hand.raised").font(.headline)
                            Text(approval.text).font(.footnote).lineLimit(8)
                            HStack {
                                Button("Decline") { Task { await store.action("decline", ["text": approval.id]) } }
                                Spacer()
                                Button("Allow once") { Task { await store.action("allow", ["text": approval.id]) } }.buttonStyle(.borderedProminent)
                            }
                        }.padding(20).background(.regularMaterial, in: RoundedRectangle(cornerRadius: 22)).padding(22)
                    }
                    if !store.notice.isEmpty { notice(store.notice).padding(.horizontal, 28).padding(.top, 20) }
                }.frame(maxWidth: 600).frame(maxWidth: .infinity)
            }.scrollIndicators(.hidden)
            controls.padding(.horizontal, 28).padding(.top, 16)
            Button { store.showTranscript = true } label: {
                Label(store.messages.isEmpty ? "Or write a message" : "View conversation", systemImage: "text.bubble")
                    .font(.subheadline.weight(.medium)).foregroundStyle(.secondary).frame(minHeight: 54)
            }.buttonStyle(.plain).padding(.top, 8).padding(.bottom, 8).accessibilityIdentifier("transcript")
        }
    }
    private var subtitle: String {
        if store.voiceStarting { return "Opening your microphone and connecting to your Mac." }
        if store.reconnecting { return "Your microphone is paused while the connection returns." }
        if !store.voiceOn { return "Bring a question, an idea,\nor just start talking." }
        if store.snapshot?.muted == true { return "Take a quiet moment.\nUnmute whenever you’re ready." }
        if store.phase == "recording" { return "Pause naturally when you’re done,\nor tap to send." }
        return "You can interrupt at any time.\nThis is your space." 
    }
    @ViewBuilder private var controls: some View {
        if store.voiceOn || store.voiceStarting {
            HStack(spacing: 24) {
                VStack(spacing: 8) {
                    circle(store.snapshot?.muted == true ? "Unmute microphone" : "Mute microphone", store.snapshot?.muted == true ? "mic.slash.fill" : "mic.fill", size: 60) {
                        Task { await store.action("mute"); store.notice = "" }
                    }.disabled(store.voiceStarting)
                    Text(store.snapshot?.muted == true ? "Unmute" : "Mute").font(.caption).foregroundStyle(.secondary)
                }
                VStack(spacing: 8) {
                    Button { Task { await store.stopVoice() } } label: {
                        Image(systemName: "phone.down.fill").font(.title2).frame(width: 82, height: 64)
                            .foregroundStyle(Color(red: 0.95, green: 0.49, blue: 0.44))
                            .background(Color.red.opacity(0.10), in: Capsule())
                    }.buttonStyle(.plain).accessibilityLabel("End voice").accessibilityIdentifier("endVoice")
                    Text("End").font(.caption).foregroundStyle(.secondary)
                }
                VStack(spacing: 8) {
                    circle(store.phase == "recording" ? "Send voice message" : store.snapshot?.canPause == true ? "Pause or resume reply" : "Interrupt reply",
                           store.phase == "recording" ? "arrow.up" : store.snapshot?.paused == true ? "play.fill" : store.snapshot?.canPause == true ? "pause.fill" : "waveform", size: 60) {
                        Task { await store.action(store.phase == "recording" ? "finish" : store.snapshot?.canPause == true ? "pause" : "interrupt") }
                    }.disabled(store.voiceStarting || (store.phase != "recording" && store.snapshot?.canPause != true && store.snapshot?.interruptLabel == nil))
                    Text(store.phase == "recording" ? "Send" : store.snapshot?.paused == true ? "Resume" : store.snapshot?.canPause == true ? "Pause" : "Interrupt")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }.frame(maxWidth: .infinity)
        } else {
            Button { store.startVoice() } label: {
                HStack(spacing: 12) { Image(systemName: "waveform").font(.title3); Text("Start voice").font(.headline) }
                    .frame(maxWidth: .infinity).padding(.vertical, 22)
                    .foregroundStyle(background).background(accent, in: Capsule())
            }.buttonStyle(.plain).disabled(!store.connected || store.busy).opacity(store.connected ? 1 : 0.5).accessibilityIdentifier("startVoice")
        }
    }
    private func circle(_ label: String, _ symbol: String, size: CGFloat = 44, action: @escaping () -> Void) -> some View {
        Button(action: action) { Image(systemName: symbol).font(.system(size: size == 44 ? 18 : 22, weight: .medium))
            .frame(width: size, height: size).background(.primary.opacity(0.045), in: Circle()) }
            .buttonStyle(.plain).accessibilityLabel(label)
    }
    private func notice(_ text: String) -> some View {
        HStack(alignment: .top, spacing: 9) { Image(systemName: "info.circle"); Text(text).fixedSize(horizontal: false, vertical: true) }
            .font(.footnote).foregroundStyle(.secondary).accessibilityIdentifier("notice")
    }
    private var history: some View {
        NavigationStack {
            List {
                Button { Task { await store.select(nil) } } label: { Label("New conversation", systemImage: "plus") }.padding(.vertical, 8)
                if store.chats.isEmpty {
                    ContentUnavailableView("Your conversations", systemImage: "bubble.left.and.bubble.right", description: Text("The conversations you start appear here."))
                }
                ForEach(store.chats) { chat in
                    Button { Task { await store.select(chat.id) } } label: {
                        HStack(spacing: 12) {
                            Image(systemName: chat.id == store.saved.chat ? "waveform.circle.fill" : "bubble.left").foregroundStyle(accent)
                            Text(chat.title).foregroundStyle(.primary).lineLimit(2)
                            Spacer()
                            if chat.id == store.saved.chat { Image(systemName: "checkmark").font(.caption.weight(.semibold)) }
                        }.padding(.vertical, 10)
                    }
                }
                if store.chatNext != nil { Button("Earlier conversations") { Task { await store.history(more: true) } } }
                if !store.notice.isEmpty { notice(store.notice) }
            }.navigationTitle("Conversations").scrollContentBackground(.hidden).background(background)
                .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { store.showChats = false } } }
                .refreshable { await store.history() }
        }.presentationDragIndicator(.visible)
    }
    private var transcript: some View {
        NavigationStack {
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 28) {
                        if store.messages.isEmpty { ContentUnavailableView("A fresh conversation", systemImage: "text.bubble", description: Text("Speak your mind, or write your first message.")) }
                        ForEach(store.messages) { message in
                            VStack(alignment: .leading, spacing: 9) {
                                Text(message.speaker == "You" ? "YOU" : "HEY BOSS").font(.caption2.weight(.semibold)).tracking(2).foregroundStyle(.secondary)
                                Text(message.content).font(.body).lineSpacing(5).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading)
                            }.padding(message.speaker == "You" ? 18 : 0)
                                .background(message.speaker == "You" ? accent.opacity(0.07) : .clear, in: RoundedRectangle(cornerRadius: 20))
                        }
                        ForEach(store.saved.outbox.filter { $0.chat == store.saved.chat }) { item in
                            VStack(alignment: .leading, spacing: 8) {
                                Text(item.text).font(.body)
                                Label("Saved on this iPhone · waiting to send", systemImage: "clock").font(.caption).foregroundStyle(.secondary)
                            }.padding(18).frame(maxWidth: .infinity, alignment: .leading).background(.primary.opacity(0.04), in: RoundedRectangle(cornerRadius: 20))
                        }
                        ForEach(store.snapshot?.queue ?? []) { item in
                            VStack(alignment: .leading, spacing: 8) { Text(item.text); Label("Queued on your Mac", systemImage: "clock").font(.caption).foregroundStyle(.secondary) }
                        }
                        Color.clear.frame(height: 1).id("bottom")
                    }.padding(24)
                }.onAppear { proxy.scrollTo("bottom") }
                    .scrollDismissesKeyboard(.interactively)
                    .onScrollGeometryChange(for: Bool.self) { geometry in geometry.contentSize.height - geometry.visibleRect.maxY < 80 } action: { _, latest in atLatestMessage = latest }
                    .onChange(of: store.messages.count) { _, _ in
                        if atLatestMessage { withAnimation(reduceMotion ? nil : .easeOut(duration: 0.2)) { proxy.scrollTo("bottom", anchor: .bottom) } }
                    }
                    .safeAreaInset(edge: .bottom) {
                        HStack(alignment: .bottom, spacing: 12) {
                            TextField("Message Hey Boss…", text: $store.draft, axis: .vertical).lineLimit(1...6).padding(14).focused($composerFocused).accessibilityIdentifier("message")
                            Button { composerFocused = false; Task { await store.send() } } label: { Image(systemName: "arrow.up.circle.fill").font(.system(size: 36)).padding(7) }
                                .disabled(store.draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || store.saved.chat == nil).accessibilityLabel("Send message")
                        }.background(.regularMaterial, in: RoundedRectangle(cornerRadius: 26)).padding(.horizontal, 18).padding(.vertical, 10)
                    }
            }.background(background).navigationTitle("Conversation").navigationBarTitleDisplayMode(.inline)
                .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { store.showTranscript = false } } }
        }.presentationDragIndicator(.visible)
    }
    private var settings: some View {
        NavigationStack {
            Form {
                Section("Connected Mac") {
                    Label(store.transport?.connection.origin.host ?? "Your Mac", systemImage: "laptopcomputer")
                    LabeledContent("Connection", value: store.connected ? store.transport?.route ?? "Wi-Fi" : "Reconnecting")
                    LabeledContent("Private tunnel", value: store.transport?.connection.remote == nil ? "Not configured" : "Ready")
                    if !store.remoteNotice.isEmpty { Text(store.remoteNotice).font(.footnote).foregroundStyle(.secondary) }
                    Button("Check remote access") { Task { await store.setupRemote() } }
                }
                if let snapshot = store.snapshot, !snapshot.models.isEmpty {
                    Section("Conversation") {
                        Picker("Model", selection: Binding(get: { store.snapshot?.model ?? "" }, set: { model in Task { await store.action("model", ["text": model]) } })) {
                            ForEach(snapshot.models) { model in Text(model.name).tag(model.id) }
                        }.disabled(!snapshot.canSelectModel)
                    }
                }
                Section {
                    Label("Your microphone is on only during voice.", systemImage: "mic")
                    Label("Credentials stay in this iPhone’s Keychain.", systemImage: "lock.shield")
                }.font(.footnote).foregroundStyle(.secondary)
                Section {
                    Button("Disconnect this iPhone", role: .destructive) { forget = true }
                } footer: { Text("With a free Apple account, reconnect to your Mac and reinstall every 7 days. Reinstall over the existing app to keep your connection and drafts.") }
            }.navigationTitle("Connection").navigationBarTitleDisplayMode(.inline)
                .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { store.showSettings = false } } }
                .confirmationDialog("Disconnect this iPhone?", isPresented: $forget, titleVisibility: .visible) {
                    Button("Disconnect", role: .destructive) { Task { await store.disconnect() } }
                } message: { Text("This removes the saved connection and unsent messages from this iPhone. Your Mac’s conversations stay saved.") }
        }.presentationDragIndicator(.visible)
    }
}

struct VoiceMark: View {
    var active: Bool
    var level: Float
    var accent: Color
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    var body: some View {
        TimelineView(.animation(minimumInterval: 1.0 / 30, paused: !active || reduceMotion)) { context in
            let time = active && !reduceMotion ? context.date.timeIntervalSinceReferenceDate : 0
            ZStack {
                Circle().fill(RadialGradient(colors: [accent.opacity(0.12), accent.opacity(0.025), .clear], center: .center, startRadius: 25, endRadius: 125)).frame(width: 250, height: 250)
                Circle().strokeBorder(accent.opacity(0.08), lineWidth: 1).frame(width: 174, height: 174)
                Circle().fill(accent.opacity(0.055)).frame(width: 140, height: 140)
                HStack(spacing: 7) {
                    ForEach(0..<7) { index in
                        let center = 1 - abs(Double(index) - 3) / 4
                        let motion = active ? (sin(time * 3.2 + Double(index) * 0.8) + 1) * 9 + Double(level) * 36 : 0
                        Capsule().fill(accent.opacity(0.65 + center * 0.35))
                            .frame(width: 6, height: 14 + center * 35 + motion * center)
                    }
                }
            }.frame(maxWidth: .infinity, maxHeight: .infinity)
        }.accessibilityHidden(true)
    }
}
