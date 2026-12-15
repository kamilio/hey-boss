import Foundation
import CryptoKit

// Build real app/extension bundles; signing requires Apple's capability-bearing profiles.
let files = FileManager.default
let source = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
let root = source.deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
let args = Array(CommandLine.arguments.dropFirst())
func require(_ condition: Bool, _ message: String) {
    if !condition { FileHandle.standardError.write(Data((message + "\n").utf8)); exit(1) }
}
require(args.count == 2 || args.count == 5, "Usage: swift build.swift OUTPUT.app HEY_BOSS_CLI [SIGNING_IDENTITY APP_PROFILE PROVIDER_PROFILE]")
let output = URL(fileURLWithPath: args[0]).standardizedFileURL
let cli = URL(fileURLWithPath: args[1]).standardizedFileURL
require(output.pathExtension == "app" && !files.fileExists(atPath: output.path), "Output must be a new .app path")
require(files.isExecutableFile(atPath: cli.path), "Build/install the updated hey-boss CLI first")
func run(_ path: String, _ arguments: [String], capture: Bool = false) throws -> Data {
    let process = Process(); process.executableURL = URL(fileURLWithPath: path); process.arguments = arguments
    let pipe = Pipe(); if capture { process.standardOutput = pipe }
    try process.run()
    let data = capture ? pipe.fileHandleForReading.readDataToEndOfFile() : Data()
    process.waitUntilExit()
    require(process.terminationStatus == 0, "Failed: \(path)")
    return data
}
let appID = "local.hey-boss.passkeys", providerID = "local.hey-boss.passkeys.provider", serviceID = "local.hey-boss.passkeys.store"
var team: String?
if args.count == 5 {
    func profile(_ path: String, id: String) throws -> [String:Any] {
        let data = try run("/usr/bin/security", ["cms", "-D", "-i", path], capture: true)
        guard let profile = try PropertyListSerialization.propertyList(from: data, format: nil) as? [String:Any],
              let entitlements = profile["Entitlements"] as? [String:Any],
              let teams = profile["TeamIdentifier"] as? [String], let profileTeam = teams.first,
              let expiration = profile["ExpirationDate"] as? Date, expiration > Date(),
              entitlements["com.apple.developer.authentication-services.autofill-credential-provider"] as? Bool == true,
              entitlements["com.apple.application-identifier"] as? String == "\(profileTeam).\(id)" else {
            throw NSError(domain: "PasskeysBuild", code: 1, userInfo: [NSLocalizedDescriptionKey:"A valid AutoFill Credential Provider profile for \(id) is required"])
        }
        require(team == nil || team == profileTeam, "App and extension profiles must use the same Apple developer team")
        team = profileTeam
        let certificates = profile["DeveloperCertificates"] as? [Data] ?? []
        let fingerprints = certificates.map { Insecure.SHA1.hash(data: $0).map { String(format:"%02X",$0) }.joined() }
        require(fingerprints.contains(args[2].uppercased()), "Signing identity must be the SHA-1 of a certificate included in both profiles")
        return profile
    }
    _ = try profile(args[3], id: appID)
    _ = try profile(args[4], id: providerID)
}
func writePlist(_ plist: [String:Any], to url: URL) throws {
    try files.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
    try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0).write(to: url)
}
func bundle(_ bundle: URL, id: String, name: String, executable: String, package: String) throws -> [String:Any] {
    try files.createDirectory(at: bundle.appendingPathComponent("Contents/MacOS"), withIntermediateDirectories: true)
    var info: [String:Any] = ["CFBundleIdentifier":id,"CFBundleName":name,"CFBundleDisplayName":name,
        "CFBundleExecutable":executable,"CFBundlePackageType":package,"CFBundleVersion":"1","CFBundleShortVersionString":"1.0",
        "LSMinimumSystemVersion":"15.0","NSHighResolutionCapable":true]
    if let team { info["PasskeyTeamIdentifier"] = team }
    return info
}
#if arch(arm64)
let target = "arm64-apple-macos15.0"
#else
let target = "x86_64-apple-macos15.0"
#endif
func compile(_ sources: [String], to executable: URL, extensionTarget: Bool = false) throws {
    var arguments = ["swiftc", "-swift-version", "5", "-target", target, "-O", "-parse-as-library", "-module-name", "HeyBossPasskeys"]
    if extensionTarget { arguments += ["-application-extension", "-Xlinker", "-e", "-Xlinker", "_NSExtensionMain"] }
    arguments += sources.map { source.appendingPathComponent($0).path } + ["-o", executable.path]
    _ = try run("/usr/bin/xcrun", arguments)
}
let capabilities: [String:Any] = ["ProvidesPasskeys":true,"ProvidesPasswords":false,"ProvidesOneTimeCodes":false,"ShowsConfigurationUI":true]
let provider = output.appendingPathComponent("Contents/PlugIns/Passkeys.appex")
var appInfo = try bundle(output, id: appID, name: "Hey Boss Passkeys", executable: "passkeys", package: "APPL")
appInfo["LSUIElement"] = true
appInfo["CFBundleIconFile"] = "hey-boss.icns"
appInfo["NSExtension"] = ["NSExtensionAttributes":["ASCredentialProviderExtensionCapabilities":capabilities]]
try writePlist(appInfo, to: output.appendingPathComponent("Contents/Info.plist"))
try files.createDirectory(at: output.appendingPathComponent("Contents/Resources"), withIntermediateDirectories: true)
try files.copyItem(at: root.appendingPathComponent("assets/hey-boss.icns"), to: output.appendingPathComponent("Contents/Resources/hey-boss.icns"))
var extensionInfo = try bundle(provider, id: providerID, name: "Hey Boss Passkeys", executable: "provider", package: "XPC!")
extensionInfo["NSExtension"] = ["NSExtensionPointIdentifier":"com.apple.authentication-services-credential-provider-ui",
    "NSExtensionPrincipalClass":"ProviderViewController", "NSExtensionAttributes":["ASCredentialProviderExtensionCapabilities":capabilities,
    "ASCredentialProviderExtensionShowsConfigurationUI":true]]
try writePlist(extensionInfo, to: provider.appendingPathComponent("Contents/Info.plist"))
try compile(["Shared.swift","PasskeyViews.swift","Notifications.swift","App.swift"], to: output.appendingPathComponent("Contents/MacOS/passkeys"))
try compile(["Shared.swift","PasskeyViews.swift","ProviderViewController.swift"], to: provider.appendingPathComponent("Contents/MacOS/provider"), extensionTarget: true)
// A bundled XPC service accesses the existing local store outside the extension sandbox.
let service = output.appendingPathComponent("Contents/XPCServices/PasskeyStore.xpc")
var serviceInfo = try bundle(service, id: serviceID, name: "Passkey Store", executable: "store", package: "XPC!")
serviceInfo["HeyBossCLI"] = cli.path
serviceInfo["XPCService"] = ["ServiceType":"Application", "RunLoopType":"dispatch_main"]
try writePlist(serviceInfo, to: service.appendingPathComponent("Contents/Info.plist"))
try compile(["Shared.swift","StoreService.swift"], to: service.appendingPathComponent("Contents/MacOS/store"))
let extensionService = provider.appendingPathComponent("Contents/XPCServices/PasskeyStore.xpc")
try files.createDirectory(at: extensionService.deletingLastPathComponent(), withIntermediateDirectories: true)
try files.copyItem(at: service, to: extensionService)
if let team {
    func sign(_ bundle: URL, id: String, profile: String? = nil, sandbox: Bool = false) throws {
        var arguments = ["--force", "--sign", args[2], "--options", "runtime", "--timestamp", "--identifier", id]
        let entitlementsURL = bundle.deletingLastPathComponent().appendingPathComponent(id + ".entitlements.plist")
        defer { try? files.removeItem(at: entitlementsURL) }
        if let profile {
            try files.copyItem(at: URL(fileURLWithPath: profile), to: bundle.appendingPathComponent("Contents/embedded.provisionprofile"))
            var entitlements: [String:Any] = ["com.apple.developer.team-identifier":team,
                "com.apple.application-identifier":"\(team).\(id)","com.apple.developer.authentication-services.autofill-credential-provider":true]
            if sandbox { entitlements["com.apple.security.app-sandbox"] = true }
            try writePlist(entitlements, to: entitlementsURL)
            arguments += ["--entitlements", entitlementsURL.path]
        }
        _ = try run("/usr/bin/codesign", arguments + [bundle.path])
    }
    try sign(service,id:serviceID)
    try sign(extensionService,id:serviceID)
    try sign(provider,id:providerID,profile:args[4],sandbox:true)
    try sign(output,id:appID,profile:args[3])
    _ = try run("/usr/bin/codesign",["--verify","--deep","--strict",output.path])
}
print(output.path)
