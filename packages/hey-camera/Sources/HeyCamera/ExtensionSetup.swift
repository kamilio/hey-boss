import AppKit
import CameraCore
import SystemExtensions

final class ExtensionSetup: NSObject, OSSystemExtensionRequestDelegate {
    func run(activate: Bool) {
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
        let error = error as NSError
        fputs("Camera extension: \(error.localizedDescription) (\(error.domain) \(error.code))\n", stderr); exit(1)
    }
}
