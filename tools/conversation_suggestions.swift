import AppKit
import ScreenCaptureKit

func audit() {
    guard #available(macOS 26, *) else { return }
    let app = NSApplication.shared
    app.setActivationPolicy(.regular); app.finishLaunching()
    let root = URL(fileURLWithPath: CommandLine.arguments[1])
    try! FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    let chat = VoiceConversation(cli: "/usr/bin/false", saveURL: root.appendingPathComponent("current.json"))
    let wire = Pipe(); chat.process = Process(); chat.writer = wire.fileHandleForWriting
    func call(_ action: String, _ fields: [String:Any] = [:]) -> [String:Any] {
        let data = try! JSONSerialization.data(withJSONObject: fields.merging(["action":action]) { _, next in next })
        return try! chat.phone(JSONDecoder().decode(PhoneRequest.self, from: data))
    }
    let id = UUID().uuidString, target = call("state")["chat"] as! String
    _ = call("send", ["chat":target,"message":id,"text":"Why do retries duplicate messages?"])
    chat.event(["AgentAccepted":["message":id]])
    chat.event(["TurnCompleted":["status":"Completed","output":"Retries allocate a new ID."]])
    chat.event(["Suggestion":["message":UUID().uuidString,"text":"Stale prediction"]])
    precondition(call("state")["suggestion"] is NSNull)
    chat.event(["Suggestion":["message":id,"text":"Fix it and test reconnecting."]])
    precondition((call("state")["suggestion"] as? [String:String])?["text"] == "Fix it and test reconnecting.")
    precondition(chat.input.stringValue.isEmpty && chat.send.isEnabled)
    chat.window.makeKeyAndOrderFront(nil); chat.window.contentView?.layoutSubtreeIfNeeded()
    var captured = false
    Task { @MainActor in
        try! await Task.sleep(for: .milliseconds(300))
        let windows = try! await SCShareableContent.currentProcess.windows
        let filter = SCContentFilter(desktopIndependentWindow: windows.first { $0.windowID == UInt32(chat.window.windowNumber) }!)
        let config = SCStreamConfiguration(); config.showsCursor = false; config.ignoreShadowsSingleWindow = true
        config.width = Int(chat.window.frame.width); config.height = Int(chat.window.frame.height)
        let image = try! await SCScreenshotManager.captureImage(contentFilter: filter, configuration: config)
        try! NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:])!.write(to: root.appendingPathComponent("native-mac.png"))
        captured = true
    }
    while !captured { RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.03)) }
    chat.sendTyped(); chat.sendTyped()
    precondition(chat.conversationHistory.filter { $0["content"] == "Fix it and test reconnecting." }.count == 1)
    chat.event(["Suggestion":["message":id,"text":"Late prediction"]])
    precondition(call("state")["suggestion"] is NSNull)
    chat.clearTurns()
    precondition(call("state")["suggestion"] is NSNull)
    chat.window.orderOut(nil)
    print("Native suggestions passed: stale result, empty Send, exact text, duplicate Send, new turn and chat reset")
}
