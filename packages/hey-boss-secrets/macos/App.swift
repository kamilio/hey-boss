import AppKit
import AuthenticationServices
import SwiftUI

@MainActor
final class LibraryModel: ObservableObject {
    @Published var accounts: [Account] = []
    @Published var enabled = false
    @Published var busy = false
    @Published var error: String?
    private var revision: String?
    private let store = StoreClient()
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
    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            HStack(spacing: 12) {
                Image(systemName: "person.badge.key.fill").font(.system(size: 32)).foregroundStyle(.tint)
                VStack(alignment: .leading, spacing: 3) {
                    Text("Hey Boss Passkeys").font(.title2.bold())
                    Text("Your accounts, across your machines.").foregroundStyle(.secondary)
                }
                Spacer()
                if model.busy { ProgressView().controlSize(.small) }
            }
            if !model.enabled {
                HStack {
                    Text("Enable the native provider to save and use passkeys.").font(.callout)
                    Spacer()
                    Button("Enable") { Task { await model.enable() } }.buttonStyle(.borderedProminent)
                }.padding(12).background(.quaternary, in: RoundedRectangle(cornerRadius: 12))
            }
            if let error = model.error { Text(error).foregroundStyle(.red).font(.callout) }
            if model.accounts.isEmpty {
                VStack(spacing: 12) {
                    Image(systemName: "key.horizontal").font(.largeTitle).foregroundStyle(.secondary)
                    Text("No passkeys yet").font(.headline)
                    Text("Create a passkey in a website’s account settings, then choose Hey Boss to save it.")
                        .foregroundStyle(.secondary).multilineTextAlignment(.center).frame(maxWidth: 330)
                }.frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                List(model.accounts) { account in
                    HStack {
                        VStack(alignment: .leading, spacing: 4) {
                            Text(account.site).fontWeight(.medium)
                            Text(account.username).font(.callout).foregroundStyle(.secondary).lineLimit(2)
                        }
                        Spacer()
                        Button { deleting = account } label: { Image(systemName: "trash") }
                            .buttonStyle(.borderless).help("Delete passkey").accessibilityLabel("Delete passkey for \(account.username) at \(account.site)")
                    }.padding(.vertical, 5)
                }.listStyle(.inset).scrollContentBackground(.hidden)
            }
            HStack {
                Text("Encrypted sync · Passkeys only").font(.caption).foregroundStyle(.secondary)
                Spacer()
                Button("Settings") { ASSettingsHelper.openCredentialProviderAppSettings(completionHandler: nil) }
                Button("Refresh") { Task { await model.refresh() } }.disabled(model.busy)
            }
        }.padding(24).frame(minWidth: 520, minHeight: 400).background(.regularMaterial)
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
final class AppDelegate: NSObject, NSApplicationDelegate {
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
    func show() {
        if window == nil {
            let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 580, height: 480),
                styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView], backing: .buffered, defer: false)
            window.title = "Hey Boss Passkeys"
            window.titlebarAppearsTransparent = true
            window.isReleasedWhenClosed = false
            window.contentView = NSHostingView(rootView: LibraryView(model: model).padding(.top, 24))
            window.center(); self.window = window
        }
        window?.makeKeyAndOrderFront(nil)
        NSApplication.shared.activate(ignoringOtherApps: true)
    }
}
@main
struct PasskeysApp {
    @MainActor static func main() {
        let app = NSApplication.shared
        let delegate = AppDelegate()
        app.setActivationPolicy(.accessory)
        app.delegate = delegate
        app.run()
        withExtendedLifetime(delegate) {}
    }
}
