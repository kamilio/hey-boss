import AppKit
import CameraCore
import Security
import SystemExtensions

final class ExtensionSetup: NSObject, OSSystemExtensionRequestDelegate {
    func run(activate: Bool) {
        var code: SecCode?
        var staticCode: SecStaticCode?
        var information: CFDictionary?
        SecCodeCopySelf([], &code)
        if let code { SecCodeCopyStaticCode(code, [], &staticCode) }
        if let staticCode { SecCodeCopySigningInformation(staticCode, SecCSFlags(rawValue: kSecCSSigningInformation), &information) }
        guard let info = information as? [String: Any], info[kSecCodeInfoTeamIdentifier as String] != nil else {
            fputs("Hey Camera needs an Apple Developer signing identity before macOS can activate its camera extension. Build with CAMERA_SIGN_IDENTITY, install the signed app in /Applications, then run hey-camera install-extension.\n", stderr)
            exit(1)
        }
        guard Bundle.main.bundleURL.path.hasPrefix("/Applications/") else {
            fputs("Install Hey Camera.app in /Applications before activating the camera extension.\n", stderr); exit(1)
        }
        let request = activate
            ? OSSystemExtensionRequest.activationRequest(forExtensionWithIdentifier: CameraVideo.extensionID, queue: .main)
            : OSSystemExtensionRequest.deactivationRequest(forExtensionWithIdentifier: CameraVideo.extensionID, queue: .main)
        request.delegate = self
        OSSystemExtensionManager.shared.submitRequest(request)
    }
    func requestNeedsUserApproval(_ request: OSSystemExtensionRequest) {
        print("Enable Hey Camera in System Settings → General → Login Items & Extensions → Camera Extensions.")
        fflush(stdout)
    }
    func request(_ request: OSSystemExtensionRequest, actionForReplacingExtension existing: OSSystemExtensionProperties,
                 withExtension ext: OSSystemExtensionProperties) -> OSSystemExtensionRequest.ReplacementAction { .replace }
    func request(_ request: OSSystemExtensionRequest, didFinishWithResult result: OSSystemExtensionRequest.Result) {
        print(result == .completed ? "Camera extension request completed." : "Restart this Mac to finish the camera extension change.")
        exit(0)
    }
    func request(_ request: OSSystemExtensionRequest, didFailWithError error: Error) {
        fputs("Camera extension: \(error.localizedDescription)\n", stderr); exit(1)
    }
}
