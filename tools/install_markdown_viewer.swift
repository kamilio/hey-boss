import AppKit
import CoreServices
import UniformTypeIdentifiers

func run(_ executable: String, _ arguments: [String]) throws {
    let process = Process(); process.executableURL = URL(fileURLWithPath: executable); process.arguments = arguments
    try process.run(); process.waitUntilExit()
    guard process.terminationStatus == 0 else { throw NSError(domain: "MarkdownViewer", code: Int(process.terminationStatus), userInfo: [NSLocalizedDescriptionKey: "\(executable) failed"]) }
}
let files = FileManager.default
let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
let destination = files.homeDirectoryForCurrentUser.appendingPathComponent("Applications/Hey Boss Markdown.app")
let staging = root.appendingPathComponent(".build/markdown-viewer-\(UUID().uuidString)")
defer { try? files.removeItem(at: staging) }
let app = staging.appendingPathComponent("Hey Boss Markdown.app"), contents = app.appendingPathComponent("Contents")
try files.createDirectory(at: contents.appendingPathComponent("MacOS"), withIntermediateDirectories: true)
try files.createDirectory(at: contents.appendingPathComponent("Resources"), withIntermediateDirectories: true)
try run("/usr/bin/xcrun", ["swiftc", "-O", root.appendingPathComponent("assets/markdown-viewer.swift").path, "-o", contents.appendingPathComponent("MacOS/MarkdownViewer").path])
try files.copyItem(at: root.appendingPathComponent("assets/hey-boss.icns"), to: contents.appendingPathComponent("Resources/Markdown.icns"))
let identifier = "local.hey-boss.markdown", extensions = ["md", "markdown", "mdown", "mkd"]
let info: [String: Any] = [
    "CFBundleIdentifier": identifier, "CFBundleName": "Hey Boss Markdown", "CFBundleExecutable": "MarkdownViewer",
    "CFBundlePackageType": "APPL", "CFBundleVersion": "2", "CFBundleIconFile": "Markdown.icns", "LSUIElement": true,
    "CFBundleDocumentTypes": [["CFBundleTypeName": "Markdown", "CFBundleTypeRole": "Viewer", "LSHandlerRank": "Owner", "LSItemContentTypes": ["net.daringfireball.markdown"], "CFBundleTypeExtensions": extensions, "CFBundleTypeIconFile": "Markdown.icns"]],
    "UTImportedTypeDeclarations": [["UTTypeIdentifier": "net.daringfireball.markdown", "UTTypeConformsTo": ["public.plain-text"], "UTTypeDescription": "Markdown", "UTTypeIconFile": "Markdown.icns", "UTTypeTagSpecification": ["public.filename-extension": extensions, "public.mime-type": "text/markdown"]]]
]
try PropertyListSerialization.data(fromPropertyList: info, format: .xml, options: 0).write(to: contents.appendingPathComponent("Info.plist"))
let identity = try String(contentsOf: root.appendingPathComponent("assets/signing-identity.sha1"), encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines)
try run("/usr/bin/codesign", ["--force", "--sign", identity, "--timestamp=none", "--options", "runtime", app.path])
try run("/usr/bin/codesign", ["--verify", "--strict", app.path])
try files.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
if files.fileExists(atPath: destination.path) { _ = try files.replaceItemAt(destination, withItemAt: app) }
else { try files.moveItem(at: app, to: destination) }
let registered = LSRegisterURL(destination as CFURL, true)
guard registered == noErr else { fatalError("Could not register Markdown viewer: \(registered)") }
let types = Set(extensions.compactMap { UTType(filenameExtension: $0)?.identifier } + ["net.daringfireball.markdown"])
for type in types {
    guard !["public.plain-text", "public.text", "public.data"].contains(type) else { fatalError("Refusing to change the default for non-Markdown text") }
    let status = LSSetDefaultRoleHandlerForContentType(type as CFString, .all, identifier as CFString)
    guard status == noErr else { fatalError("Could not set \(type): \(status)") }
}
for ext in extensions {
    let type = UTType(filenameExtension: ext)!.identifier
    var handler = LSCopyDefaultRoleHandlerForContentType(type as CFString, .viewer)?.takeRetainedValue() as String?
    let deadline = Date().addingTimeInterval(3)
    while handler != identifier && Date() < deadline {
        RunLoop.current.run(until: Date().addingTimeInterval(0.1))
        handler = LSCopyDefaultRoleHandlerForContentType(type as CFString, .viewer)?.takeRetainedValue() as String?
    }
    guard handler == identifier else { fatalError("Default handler verification failed for .\(ext)") }
    print(".\(ext) → Hey Boss Markdown")
}
