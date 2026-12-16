import CameraExtension
import CoreMediaIO

let source = try CameraProvider(clientQueue: DispatchQueue(label: "local.hey-camera.extension", qos: .userInteractive))
CMIOExtensionProvider.startService(provider: source.provider)
CFRunLoopRun()
