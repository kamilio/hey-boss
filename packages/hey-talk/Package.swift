// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "hey-talk",
    platforms: [.macOS(.v15)],
    products: [.library(name: "TalkCore", targets: ["TalkCore"]), .executable(name: "hey-talk", targets: ["HeyTalk"])],
    targets: [
        .target(name: "TalkCore"),
        .target(name: "CSherpa", publicHeadersPath: "include"),
        .target(name: "COrukeet", publicHeadersPath: "include"),
        .executableTarget(name: "HeyTalk", dependencies: ["TalkCore", "CSherpa", "COrukeet"], resources: [.process("Prompts"), .copy("speech-model.json")]),
        .testTarget(name: "TalkCoreTests", dependencies: ["TalkCore"]),
        .testTarget(name: "HeyTalkTests", dependencies: ["HeyTalk"]),
    ],
    swiftLanguageModes: [.v5]
)
