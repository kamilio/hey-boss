import Foundation
import AuthenticationServices
import CryptoKit

@main
struct NativeChecks {
    struct Fixture: Decodable {
        let registration: StoreResult
        let assertion: StoreResult
        let public_key: String
    }
    static func main() throws {
        let fixture = try JSONDecoder().decode(Fixture.self, from: Data(contentsOf: URL(fileURLWithPath: CommandLine.arguments[1])))
        let account = fixture.registration.account!
        let identity = try account.identity()
        precondition(identity.userName == "alice@example.com" && identity.relyingPartyIdentifier == "example.com")
        precondition(identity.userHandle == Data("alice".utf8))
        let registration = ASPasskeyRegistrationCredential(relyingParty: account.site, clientDataHash: Data(repeating: 1,count:32),
            credentialID: identity.credentialID, attestationObject: try Data(base64URL: fixture.registration.attestation_object!))
        precondition(registration.credentialID.count == 32 && registration.attestationObject.count > 100)
        let auth = try Data(base64URL: fixture.assertion.authenticator_data!)
        let signature = try Data(base64URL: fixture.assertion.signature!)
        let publicKey = try P256.Signing.PublicKey(x963Representation: Data(base64URL: fixture.public_key))
        let parsed = try P256.Signing.ECDSASignature(derRepresentation: signature)
        let challenge = Data(repeating: 2,count:32)
        precondition(publicKey.isValidSignature(parsed, for: auth + challenge))
        precondition(!publicKey.isValidSignature(parsed, for: auth + Data(repeating: 3,count:32)))
        precondition(auth.prefix(32) == Data(SHA256.hash(data: Data(account.site.utf8))))
        precondition(auth[32] == 0x0d && auth.count == 37)
        let assertion = ASPasskeyAssertionCredential(userHandle: identity.userHandle, relyingParty: account.site,
            signature: signature, clientDataHash: challenge, authenticatorData: auth, credentialID: identity.credentialID)
        precondition(assertion.credentialID == registration.credentialID)
        precondition(assertion.clientDataHash == challenge)
        for count in 0...128 {
            let data = Data((0..<count).map { UInt8($0) })
            let decoded = try Data(base64URL: data.base64URL)
            precondition(decoded == data)
        }
        do { _ = try Data(base64URL: "invalid!"); preconditionFailure("Malformed encoding accepted") } catch { }
        let automatic: [String:Any] = ["op":"auto_assert", "verification_required":false]
        precondition(automaticAssertionAllowed(automatic, configured: true))
        precondition(!automaticAssertionAllowed(automatic, configured: false))
        precondition(!automaticAssertionAllowed(["op":"auto_assert", "verification_required":true], configured: true))
        precondition(!automaticAssertionAllowed(["op":"register", "verification_required":false], configured: true))
        precondition(!automaticAssertionAllowed(["op":"auto_assert"], configured: true))
        print("Native account mapping, WebAuthn responses, CryptoKit signature verification, challenge binding, and base64url checks passed")
    }
}
