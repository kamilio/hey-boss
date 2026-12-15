import AppKit
import AuthenticationServices
import LocalAuthentication
import SwiftUI
import Combine

@MainActor
final class PasskeyScreen: ObservableObject {
    @Published var title = "Hey Boss Passkeys"
    @Published var detail = ""
    @Published var site: String?
    @Published var username = ""
    @Published var accounts: [Account] = []
    @Published var busy = false
    @Published var error: String?
    @Published var actionTitle: String?
    var action: (() -> Void)?
    var choose: ((Account) -> Void)?
    var cancel: (() -> Void)?
}
struct PasskeyPanel: View {
    @ObservedObject var screen: PasskeyScreen
    var body: some View {
        VStack(alignment: .leading, spacing: 20) {
            HStack(spacing: 13) {
                PasskeyMark()
                VStack(alignment: .leading, spacing: 5) {
                    Text("HEY BOSS").font(.system(size: 10, weight: .semibold)).tracking(1.5).foregroundStyle(.secondary)
                    Text(screen.title).font(.system(size: 21, weight: .semibold))
                }
            }
            if let site = screen.site, screen.accounts.isEmpty {
                PasskeyAccountLabel(site: site, username: screen.username)
                    .padding(15).background(.background.opacity(0.7), in: RoundedRectangle(cornerRadius: 13))
                    .overlay(RoundedRectangle(cornerRadius: 13).strokeBorder(.primary.opacity(0.06)))
            }
            if !screen.accounts.isEmpty {
                ScrollView {
                    VStack(spacing: 1) {
                        ForEach(screen.accounts) { account in
                            Button { screen.choose?(account) } label: {
                                HStack {
                                    PasskeyAccountLabel(site: account.site, username: account.username.isEmpty ? account.display_name : account.username)
                                    Image(systemName: "chevron.right").font(.system(size: 11, weight: .semibold)).foregroundStyle(.secondary)
                                }.padding(13).contentShape(Rectangle())
                            }.buttonStyle(.plain).disabled(screen.busy)
                            if account.id != screen.accounts.last?.id { Divider().padding(.leading, 68) }
                        }
                    }
                }.frame(height: min(CGFloat(screen.accounts.count) * 70, 224))
                    .background(.background.opacity(0.7), in: RoundedRectangle(cornerRadius: 13))
            }
            if !screen.detail.isEmpty {
                Text(screen.detail).font(.system(size: 12)).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            if let error = screen.error { PasskeyError(message: error) }
            HStack {
                Button("Cancel") { screen.cancel?() }.buttonStyle(PasskeyButtonStyle()).keyboardShortcut(.cancelAction)
                Spacer()
                if screen.busy { ProgressView().controlSize(.small) }
                if let title = screen.actionTitle {
                    Button(title) { screen.action?() }.buttonStyle(PasskeyButtonStyle(primary: true)).keyboardShortcut(.defaultAction).disabled(screen.busy)
                }
            }.padding(.top, 2)
        }.padding(24).frame(width: 420).fixedSize(horizontal: false, vertical: true)
            .background(passkeySurface.opacity(0.94)).background(.ultraThinMaterial).tint(passkeyAccent)
    }
}

@MainActor
@objc(ProviderViewController)
final class ProviderViewController: ASCredentialProviderViewController {
    private let screen = PasskeyScreen()
    private let store = StoreClient()
    private var work: Task<Void, Never>?
    private var authentication: LAContext?
    private var sizing: AnyCancellable?
    override func loadView() {
        view = NSHostingView(rootView: PasskeyPanel(screen: screen))
        preferredContentSize = view.fittingSize
        sizing = screen.objectWillChange.sink { [weak self] in
            DispatchQueue.main.async {
                guard let self else { return }
                self.view.layoutSubtreeIfNeeded()
                self.preferredContentSize = self.view.fittingSize
            }
        }
        screen.cancel = { [weak self] in self?.cancel() }
    }
    override func viewWillDisappear() {
        super.viewWillDisappear()
        work?.cancel(); authentication?.invalidate()
    }
    private func cancel() {
        work?.cancel(); authentication?.invalidate()
        extensionContext.cancelRequest(withError: NSError(domain: ASExtensionErrorDomain, code: ASExtensionError.userCanceled.rawValue))
    }
    private func fail(_ code: ASExtensionError.Code) {
        extensionContext.cancelRequest(withError: NSError(domain: ASExtensionErrorDomain, code: code.rawValue))
    }
    private func run(_ operation: @escaping () async throws -> Void) {
        guard !screen.busy else { return }
        screen.busy = true; screen.error = nil
        work = Task {
            defer { screen.busy = false; authentication = nil }
            do { try await operation() }
            catch is CancellationError { }
            catch let error as LAError where [.userCancel, .systemCancel, .appCancel].contains(error.code) { fail(.userCanceled) }
            catch let error as ProviderError where error.code == "not_found" { fail(.credentialIdentityNotFound) }
            catch let error as ProviderError where error.code == "conflict" { fail(.matchedExcludedCredential) }
            catch { screen.error = error.localizedDescription }
        }
    }
    private func verify(_ preference: ASAuthorizationPublicKeyCredentialUserVerificationPreference, site: String) async throws -> Bool {
        if preference == .discouraged { return false }
        let context = LAContext(); authentication = context
        guard context.canEvaluatePolicy(.deviceOwnerAuthentication, error: nil) else {
            if preference == .required { throw ProviderError("verification_required") }
            return false
        }
        let verified = try await context.evaluatePolicy(.deviceOwnerAuthentication, localizedReason: "Use your passkey for \(site)")
        try Task.checkCancellation()
        return verified
    }
    override func provideCredentialWithoutUserInteraction(for credentialRequest: any ASCredentialRequest) {
        // Apple calls this after the user selects a credential in the system picker.
        // Config can skip our confirmation, but cannot satisfy required user verification.
        guard let request = credentialRequest as? ASPasskeyCredentialRequest,
              let identity = request.credentialIdentity as? ASPasskeyCredentialIdentity,
              let id = identity.recordIdentifier,
              request.userVerificationPreference != .required else { fail(.userInteractionRequired); return }
        work = Task {
            do {
                let result = try await store.call(["op":"auto_assert", "id":id, "site":identity.relyingPartyIdentifier,
                    "client_data_hash":request.clientDataHash.base64URL, "verified":false, "verification_required":false,
                    "allowed":[identity.credentialID.base64URL]])
                try Task.checkCancellation()
                try completeAssertion(result, site: identity.relyingPartyIdentifier, hash: request.clientDataHash)
            } catch { fail(.userInteractionRequired) }
        }
    }
    override func prepareInterfaceToProvideCredential(for credentialRequest: any ASCredentialRequest) {
        _ = view
        guard let request = credentialRequest as? ASPasskeyCredentialRequest,
              let identity = request.credentialIdentity as? ASPasskeyCredentialIdentity,
              let id = identity.recordIdentifier else { fail(.credentialIdentityNotFound); return }
        screen.title = "Sign in with a passkey"
        screen.site = identity.relyingPartyIdentifier
        screen.username = identity.userName
        screen.detail = "Use your saved passkey to continue."
        screen.actionTitle = "Sign In"
        screen.action = { [weak self] in
            guard let self else { return }
            self.run {
                try await self.assertion(id: id, site: identity.relyingPartyIdentifier, hash: request.clientDataHash,
                    preference: request.userVerificationPreference, allowed: [identity.credentialID])
            }
        }
    }
    override func prepareCredentialList(for serviceIdentifiers: [ASCredentialServiceIdentifier], requestParameters: ASPasskeyCredentialRequestParameters) {
        _ = view
        screen.title = "Choose a passkey"
        screen.detail = "Choose the account you want to use."
        screen.choose = { [weak self] account in
            guard let self else { return }
            self.run {
                try await self.assertion(id: account.id, site: requestParameters.relyingPartyIdentifier,
                    hash: requestParameters.clientDataHash, preference: requestParameters.userVerificationPreference,
                    allowed: requestParameters.allowedCredentials)
            }
        }
        run {
            let accounts = try await self.store.refreshIndex()
            self.screen.accounts = try accounts.filter { account in
                guard account.site == requestParameters.relyingPartyIdentifier else { return false }
                if requestParameters.allowedCredentials.isEmpty { return true }
                return requestParameters.allowedCredentials.contains(try Data(base64URL: account.credential_id))
            }
            if self.screen.accounts.isEmpty { self.screen.detail = "No saved passkeys for \(requestParameters.relyingPartyIdentifier). Create one in the website’s account settings." }
        }
    }
    override func prepareCredentialList(for serviceIdentifiers: [ASCredentialServiceIdentifier]) {
        fail(.credentialIdentityNotFound)
    }
    private func assertion(id: String, site: String, hash: Data, preference: ASAuthorizationPublicKeyCredentialUserVerificationPreference, allowed: [Data]) async throws {
        let verified = try await verify(preference, site: site)
        try Task.checkCancellation()
        let result = try await store.call(["op":"assert", "id":id, "site":site, "client_data_hash":hash.base64URL,
            "verified":verified, "verification_required":preference == .required, "allowed":allowed.map(\.base64URL)])
        try Task.checkCancellation()
        try completeAssertion(result, site: site, hash: hash)
    }
    private func completeAssertion(_ result: StoreResult, site: String, hash: Data) throws {
        guard let account = result.account, let signature = result.signature, let auth = result.authenticator_data else { throw ProviderError("invalid_response") }
        extensionContext.completeAssertionRequest(using: ASPasskeyAssertionCredential(userHandle: try Data(base64URL: account.user_handle),
            relyingParty: site, signature: try Data(base64URL: signature), clientDataHash: hash,
            authenticatorData: try Data(base64URL: auth), credentialID: try Data(base64URL: account.credential_id)), completionHandler: nil)
    }
    override func prepareInterface(forPasskeyRegistration registrationRequest: any ASCredentialRequest) {
        _ = view
        guard let request = registrationRequest as? ASPasskeyCredentialRequest,
              let identity = request.credentialIdentity as? ASPasskeyCredentialIdentity else { fail(.failed); return }
        screen.title = "Save a passkey"
        screen.site = identity.relyingPartyIdentifier
        screen.username = identity.userName
        screen.detail = "Saved in Hey Boss and available across your machines."
        screen.actionTitle = "Save Passkey"
        screen.action = { [weak self] in
            guard let self else { return }
            self.run {
                let verified = try await self.verify(request.userVerificationPreference, site: identity.relyingPartyIdentifier)
                try Task.checkCancellation()
                let result = try await self.store.call(["op":"register", "site":identity.relyingPartyIdentifier,
                    "username":identity.userName, "display_name":identity.userName, "user_handle":identity.userHandle.base64URL,
                    "client_data_hash":request.clientDataHash.base64URL, "algorithms":request.supportedAlgorithms.map(\.rawValue),
                    "verified":verified, "verification_required":request.userVerificationPreference == .required,
                    "exclude":(request.excludedCredentials ?? []).map { $0.credentialID.base64URL }])
                guard let account = result.account, let attestation = result.attestation_object else { throw ProviderError("invalid_response") }
                // A canceled/failed registration must not leave an unusable account in the picker.
                do {
                    try Task.checkCancellation()
                    try await ASCredentialIdentityStore.shared.saveCredentialIdentities([try account.identity()] as [any ASCredentialIdentity])
                    try Task.checkCancellation()
                } catch {
                    _ = try? await self.store.call(["op":"delete", "id":account.id])
                    try? await ASCredentialIdentityStore.shared.removeCredentialIdentities([try account.identity()] as [any ASCredentialIdentity])
                    throw error
                }
                self.extensionContext.completeRegistrationRequest(using: ASPasskeyRegistrationCredential(relyingParty: account.site,
                    clientDataHash: request.clientDataHash, credentialID: try Data(base64URL: account.credential_id),
                    attestationObject: try Data(base64URL: attestation)), completionHandler: nil)
            }
        }
    }
    override func prepareInterfaceForExtensionConfiguration() {
        _ = view
        screen.title = "Hey Boss Passkeys"
        screen.detail = "Use passkeys from your encrypted Hey Boss store."
        screen.actionTitle = "Continue"
        screen.action = { [weak self] in
            guard let self else { return }
            self.run {
                _ = try await self.store.refreshIndex()
                self.extensionContext.completeExtensionConfigurationRequest()
            }
        }
    }
}
