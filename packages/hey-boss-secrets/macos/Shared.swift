import Foundation
import AuthenticationServices

let storeService = "local.hey-boss.passkeys.store"
func automaticAssertionAllowed(_ request: [String:Any], configured: Bool) -> Bool {
    configured && request["op"] as? String == "auto_assert" && request["verification_required"] as? Bool == false
}
@objc protocol PasskeyStoreProtocol {
    func request(_ message: Data, reply: @escaping (Data) -> Void)
}
extension Data {
    var base64URL: String { base64EncodedString().replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "") }
    init(base64URL: String) throws {
        let value = base64URL.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        guard let data = Data(base64Encoded: value + String(repeating: "=", count: (4 - value.count % 4) % 4)) else { throw ProviderError("invalid_record") }
        self = data
    }
}
struct ProviderError: LocalizedError {
    let code: String
    init(_ code: String) { self.code = code }
    var errorDescription: String? {
        switch code {
        case "not_initialized": return "Set up secrets with hey-boss secrets install."
        case "not_found": return "This passkey is no longer available. Refresh the account list."
        case "store_unavailable": return "Unlock your login Keychain and try again."
        case "unsupported_algorithm": return "This website does not accept ES256 passkeys."
        case "verification_required": return "This website requires verification with Touch ID or your Mac password."
        case "conflict": return "A passkey for this account already exists."
        case "not_enabled": return "Enable Hey Boss Passkeys in System Settings."
        default: return "Hey Boss could not complete the request (\(code)). Try again."
        }
    }
}
struct Account: Codable, Identifiable, Equatable {
    let id: String
    let site: String
    let username: String
    let display_name: String
    let credential_id: String
    let user_handle: String
    func identity() throws -> ASPasskeyCredentialIdentity {
        ASPasskeyCredentialIdentity(relyingPartyIdentifier: site, userName: username,
            credentialID: try Data(base64URL: credential_id), userHandle: try Data(base64URL: user_handle), recordIdentifier: id)
    }
}
struct StoreResult: Decodable {
    var auto_approve: Bool?
    var accounts: [Account]?
    var account: Account?
    var revision: String?
    var attestation_object: String?
    var authenticator_data: String?
    var signature: String?
}
private struct StoreReply: Decodable {
    let ok: Bool
    let error: String?
    let result: StoreResult?
}
func signingRequirement(for identifiers: [String]) throws -> String {
    guard let team = Bundle.main.object(forInfoDictionaryKey: "PasskeyTeamIdentifier") as? String,
          team.count == 10, team.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber) }) else { throw ProviderError("signing_not_configured") }
    return "anchor apple generic and certificate leaf[subject.OU] = \"\(team)\" and (" + identifiers.map { "identifier \"\($0)\"" }.joined(separator: " or ") + ")"
}
@MainActor
final class StoreClient {
    func call(_ request: [String: Any]) async throws -> StoreResult {
        let message = try JSONSerialization.data(withJSONObject: request)
        guard message.count <= 1024 * 1024 else { throw ProviderError("too_large") }
        let connection = NSXPCConnection(serviceName: storeService)
        connection.setCodeSigningRequirement(try signingRequirement(for: [storeService]))
        connection.remoteObjectInterface = NSXPCInterface(with: PasskeyStoreProtocol.self)
        let bytes: Data = try await withCheckedThrowingContinuation { continuation in
            var finished = false
            let finish: (Result<Data, Error>) -> Void = { result in
                DispatchQueue.main.async {
                    guard !finished else { return }
                    finished = true
                    connection.invalidate()
                    continuation.resume(with: result)
                }
            }
            connection.invalidationHandler = { finish(.failure(ProviderError("service_unavailable"))) }
            connection.interruptionHandler = { finish(.failure(ProviderError("service_unavailable"))) }
            connection.resume()
            let proxy = connection.remoteObjectProxyWithErrorHandler { _ in finish(.failure(ProviderError("service_unavailable"))) } as? PasskeyStoreProtocol
            guard let proxy else { finish(.failure(ProviderError("service_unavailable"))); return }
            proxy.request(message) { finish(.success($0)) }
            DispatchQueue.main.asyncAfter(deadline: .now() + 35) { finish(.failure(ProviderError("service_timeout"))) }
        }
        guard bytes.count <= 2 * 1024 * 1024 else { throw ProviderError("too_large") }
        let response = try JSONDecoder().decode(StoreReply.self, from: bytes)
        guard response.ok, let result = response.result else { throw ProviderError(response.error ?? "invalid_response") }
        return result
    }
    func index(_ accounts: [Account]) async throws {
        let state = await ASCredentialIdentityStore.shared.state()
        guard state.isEnabled else { throw ProviderError("not_enabled") }
        try await ASCredentialIdentityStore.shared.replaceCredentialIdentities(accounts.map { try $0.identity() } as [any ASCredentialIdentity])
    }
    func refreshIndex() async throws -> [Account] {
        guard let accounts = try await call(["op":"list"]).accounts else { throw ProviderError("invalid_response") }
        try await index(accounts)
        return accounts
    }
}
