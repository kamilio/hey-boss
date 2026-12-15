import AppKit
import AuthenticationServices
import SwiftUI
import UserNotifications

@MainActor
final class LibraryModel: ObservableObject {
    @Published var accounts: [Account] = []
    @Published var enabled = false
    @Published var busy = false
    @Published var error: String?
    private var revision: String?
    private let store = StoreClient()
    private var requestedNotifications = false
    func refresh() async {
        guard !busy else { return }
        busy = true
        defer { busy = false }
        do {
            let state = await ASCredentialIdentityStore.shared.state()
            if enabled != state.isEnabled { revision = nil }
            enabled = state.isEnabled
            var request: [String:Any] = ["op":"list"]
            if let revision { request["since"] = revision }
            let result = try await store.call(request)
            if let accounts = result.accounts {
                self.accounts = accounts.sorted { ($0.site, $0.username) < ($1.site, $1.username) }
                if enabled { try await store.index(accounts) }
            }
            revision = result.revision
            error = nil
            if try await store.call(["op":"policy"]).auto_approve == true {
                if NSApplication.shared.isActive && !requestedNotifications {
                    requestedNotifications = true
                    _ = try await PasskeyNotifications.requestPermission()
                }
                if !(await PasskeyNotifications.authorized()) {
                    error = "Allow notifications for Hey Boss Passkeys to use automatic sign-in approval."
                }
            }
        } catch { self.error = error.localizedDescription; revision = nil }
    }
    func enable() async {
        ASSettingsHelper.requestToTurnOnCredentialProviderExtension { _ in Task { await self.refresh() } }
    }
    func delete(_ account: Account) async {
        do {
            _ = try await store.call(["op":"delete", "id":account.id])
            revision = nil
            await refresh()
        } catch { self.error = error.localizedDescription }
    }
}
struct LibraryView: View {
    @ObservedObject var model: LibraryModel
    @State private var deleting: Account?
    @State private var search = ""
    private var filtered: [Account] {
        model.accounts.filter { search.isEmpty || $0.site.localizedCaseInsensitiveContains(search) || $0.username.localizedCaseInsensitiveContains(search) }
    }
    var body: some View {
        VStack(alignment: .leading, spacing: 22) {
            HStack(spacing: 14) {
                PasskeyMark()
                VStack(alignment: .leading, spacing: 4) {
                    Text("HEY BOSS").font(.system(size: 10, weight: .semibold)).tracking(1.8).foregroundStyle(.secondary)
                    Text("Passkeys").font(.system(size: 27, weight: .semibold))
                }
                Spacer()
                if model.enabled {
                    Label("Enabled", systemImage: "checkmark.circle.fill").font(.system(size: 11, weight: .medium)).foregroundStyle(.secondary)
                }
                Button { ASSettingsHelper.openCredentialProviderAppSettings(completionHandler: nil) } label: {
                    Image(systemName: "gearshape").font(.system(size: 15)).frame(width: 28, height: 28)
                }.buttonStyle(.plain).foregroundStyle(.secondary).help("Provider settings").accessibilityLabel("Provider settings")
            }
            if !model.enabled {
                HStack(spacing: 16) {
                    VStack(alignment: .leading, spacing: 4) {
                        Text("Ready when you are").font(.system(size: 13, weight: .semibold))
                        Text("Enable Hey Boss to save and use passkeys.").font(.system(size: 12)).foregroundStyle(.secondary)
                    }
                    Spacer(minLength: 0)
                    Button("Enable") { Task { await model.enable() } }.buttonStyle(PasskeyButtonStyle(primary: true))
                }.padding(16).background(passkeyAccent.opacity(0.06), in: RoundedRectangle(cornerRadius: 13))
            }
            if let error = model.error { PasskeyError(message: error) }
            if !model.accounts.isEmpty {
                HStack(spacing: 9) {
                    Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                    TextField("Find an account", text: $search).textFieldStyle(.plain).font(.system(size: 13)).accessibilityLabel("Find an account")
                    if !search.isEmpty {
                        Button { search = "" } label: { Image(systemName: "xmark.circle.fill") }
                            .buttonStyle(.plain).foregroundStyle(.secondary).accessibilityLabel("Clear search")
                    }
                }.padding(.horizontal, 13).frame(height: 38)
                    .background(.background.opacity(0.7), in: RoundedRectangle(cornerRadius: 10))
                    .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(.primary.opacity(0.08)))
            }
            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    Text("SAVED ACCOUNTS").font(.system(size: 10, weight: .semibold)).tracking(1.3)
                    Spacer()
                    Text("\(model.accounts.count)").font(.system(size: 11, weight: .medium)).monospacedDigit()
                }.foregroundStyle(.secondary)
                if filtered.isEmpty {
                    VStack(spacing: 10) {
                        Image(systemName: search.isEmpty ? "key.horizontal" : "magnifyingglass").font(.system(size: 28, weight: .light)).foregroundStyle(passkeyAccent)
                        Text(search.isEmpty ? "Your next sign-in starts here" : "No matching accounts").font(.system(size: 15, weight: .semibold))
                        Text(search.isEmpty ? "Create a passkey on a website, then choose Hey Boss to save it." : "Try a different website or username.")
                            .font(.system(size: 12)).foregroundStyle(.secondary).multilineTextAlignment(.center).frame(maxWidth: 270)
                    }.frame(maxWidth: .infinity, maxHeight: .infinity).padding(20)
                } else {
                    ScrollView {
                        LazyVStack(spacing: 0) {
                            ForEach(filtered) { account in
                                HStack(spacing: 12) {
                                    PasskeyAccountLabel(site: account.site, username: account.username)
                                    Button { deleting = account } label: {
                                        Image(systemName: "trash").font(.system(size: 12)).frame(width: 28, height: 28)
                                    }.buttonStyle(.plain).foregroundStyle(.tertiary).help("Delete passkey")
                                        .accessibilityLabel("Delete passkey for \(account.username) at \(account.site)")
                                }.padding(.horizontal, 16).padding(.vertical, 13)
                                if account.id != filtered.last?.id { Divider().padding(.leading, 71).padding(.trailing, 16) }
                            }
                        }
                    }.background(.background.opacity(0.72), in: RoundedRectangle(cornerRadius: 14))
                        .overlay(RoundedRectangle(cornerRadius: 14).strokeBorder(.primary.opacity(0.06)))
                }
            }.frame(maxHeight: .infinity)
            HStack {
                Label("Available across your Hey Boss machines", systemImage: "laptopcomputer.and.iphone")
                    .font(.system(size: 11)).foregroundStyle(.secondary)
                Spacer()
                if model.busy { ProgressView().controlSize(.mini) }
                Button { Task { await model.refresh() } } label: { Image(systemName: "arrow.clockwise").frame(width: 24, height: 24) }
                    .buttonStyle(.plain).foregroundStyle(.secondary).disabled(model.busy).help("Refresh passkeys").accessibilityLabel("Refresh passkeys")
            }
        }.padding(.horizontal, 28).padding(.top, 48).padding(.bottom, 20)
            .frame(minWidth: 500, minHeight: 430).background(passkeySurface.opacity(0.94)).background(.ultraThinMaterial).tint(passkeyAccent)
        .alert("Delete this passkey?", isPresented: Binding(get: { deleting != nil }, set: { if !$0 { deleting = nil } })) {
            Button("Cancel", role: .cancel) { deleting = nil }
            Button("Delete", role: .destructive) {
                if let account = deleting { Task { await model.delete(account) } }
                deleting = nil
            }
        } message: {
            Text("It will be removed from your enrolled Hey Boss machines. This does not remove it from the website’s account settings.")
        }
    }
}
@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, UNUserNotificationCenterDelegate {
    let model = LibraryModel()
    var window: NSWindow?
    var timer: Timer?
    func applicationDidFinishLaunching(_ notification: Notification) {
        if CommandLine.arguments.contains("--check") {
            ASCredentialIdentityStore.shared.getState { state in
                print("{\"provider_enabled\":\(state.isEnabled)}")
                exit(0)
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 10) { exit(1) }
            return
        }
        if !CommandLine.arguments.contains("--background") { show() }
        Task { await model.refresh() }
        timer = Timer.scheduledTimer(withTimeInterval: 30, repeats: true) { _ in Task { @MainActor in await self.model.refresh() } }
    }
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool { show(); return true }
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }
    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification, withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void) {
        completionHandler([.banner, .list])
    }
    func show() {
        if window == nil {
            let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 560, height: 520),
                styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView], backing: .buffered, defer: false)
            window.title = "Hey Boss Passkeys"
            window.titleVisibility = .hidden
            window.titlebarAppearsTransparent = true
            window.titlebarSeparatorStyle = .none
            window.isOpaque = false
            window.backgroundColor = .clear
            window.minSize = NSSize(width: 500, height: 430)
            window.isReleasedWhenClosed = false
            let host = NSHostingView(rootView: LibraryView(model: model))
            host.sizingOptions = []; host.safeAreaRegions = []
            host.wantsLayer = true; host.layer?.backgroundColor = NSColor.clear.cgColor
            host.layer?.cornerRadius = 16; host.layer?.masksToBounds = true
            host.frame = window.contentView?.bounds ?? .zero; host.autoresizingMask = [.width, .height]
            window.contentView = host
            window.center(); self.window = window
        }
        window?.makeKeyAndOrderFront(nil)
        NSApplication.shared.activate(ignoringOtherApps: true)
        Task { await model.refresh() }
    }
}
@main
struct PasskeysApp {
    @MainActor static func main() {
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)
        if PasskeyNotifications.handleCommand() { app.run(); return }
        let delegate = AppDelegate()
        UNUserNotificationCenter.current().delegate = delegate
        app.delegate = delegate
        app.run()
        withExtendedLifetime(delegate) {}
    }
}
