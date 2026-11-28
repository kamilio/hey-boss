// swift-tools-version: 6.0
import PackageDescription
import Foundation
let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().path
let package = Package(
    name: "hey-code",
    platforms: [.macOS(.v15)],
    products: [.library(name: "HeyCode", targets: ["HeyCode"]), .executable(name: "hey-code", targets: ["HeyCodeApp"])],
    targets: [
        .systemLibrary(name: "HeyCodeCore"),
        .target(name: "HeyCode", dependencies: ["HeyCodeCore"], resources: [.process("Resources")], linkerSettings: [.unsafeFlags(["-L", root + "/.build/rust/release"])]),
        .executableTarget(name: "HeyCodeApp", dependencies: ["HeyCode"]),
        .testTarget(name: "HeyCodeTests", dependencies: ["HeyCode"]),
    ], swiftLanguageModes: [.v5]
)
