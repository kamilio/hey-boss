// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "hey-camera",
    platforms: [.macOS("26.0")],
    products: [
        .executable(name: "hey-camera", targets: ["HeyCamera"]),
        .executable(name: "hey-camera-extension", targets: ["HeyCameraExtension"]),
    ],
    targets: [
        .target(name: "CameraCore"),
        .target(name: "CameraExtension", dependencies: ["CameraCore"]),
        .executableTarget(name: "HeyCamera", dependencies: ["CameraCore"]),
        .executableTarget(name: "HeyCameraExtension", dependencies: ["CameraExtension"]),
        .testTarget(name: "CameraCoreTests", dependencies: ["CameraCore", "CameraExtension", "HeyCamera"]),
    ],
    swiftLanguageModes: [.v5]
)
