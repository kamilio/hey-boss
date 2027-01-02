import AppKit
import ScreenCaptureKit

func audit() {
    guard #available(macOS 26, *) else { return }
    let app = NSApplication.shared
    app.setActivationPolicy(.regular); app.finishLaunching()
    let root = URL(fileURLWithPath: CommandLine.arguments[1])
    try! FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    let desktop = VoiceConversation(cli: "/usr/bin/false", saveURL: root.appendingPathComponent("phone/current.json"))
    let sessions = VoiceConversation.Sessions(desktop)
    func phone(_ action: String, _ fields: [String:Any] = [:]) -> [String:Any] {
        let data = try! JSONSerialization.data(withJSONObject: fields.merging(["action":action]) { _, next in next })
        return try! sessions.phone(JSONDecoder().decode(PhoneRequest.self, from: data))
    }
    let phoneID = phone("new")["chat"] as! String, turnID = UUID().uuidString
    _ = phone("send", ["chat":phoneID,"message":turnID,"text":"Why do retries duplicate messages?"])
    let background = sessions.active.first!
    let phoneWire = Pipe(); background.process = Process(); background.writer = phoneWire.fileHandleForWriting
    background.event(["AgentAccepted":["message":turnID]])
    background.event(["TurnCompleted":["status":"Completed","output":"Retries allocate a new ID."]])
    precondition(background.process != nil, "Phone chat retired its agent before the prediction finished")
    let request = try! JSONSerialization.jsonObject(with: phoneWire.fileHandleForReading.availableData) as! [String:Any]
    precondition(request["suggest"] as? String == turnID)
    background.event(["Suggestion":["message":turnID,"text":"Fix it and test reconnecting."]])
    precondition(background.process == nil, "Idle phone agent should close after prediction")
    precondition((phone("state", ["chat":phoneID])["suggestion"] as? [String:String])?["text"] == "Fix it and test reconnecting.", "Phone polling must retain the prediction")
    precondition(sessions.current === desktop, "Phone predictions must not switch the Mac chat")
    background.stop("Audit finished")
    let nextTurn = UUID().uuidString
    _ = phone("send", ["chat":phoneID,"message":nextTurn,"text":"Thanks"])
    let emptyWire = Pipe(); background.process = Process(); background.writer = emptyWire.fileHandleForWriting
    background.event(["AgentAccepted":["message":nextTurn]])
    background.event(["TurnCompleted":["status":"Completed","output":"You're welcome."]])
    background.event(["Suggestion":["message":turnID,"text":"Late prediction"]])
    precondition(background.process != nil, "A stale result must not retire a new prediction")
    background.event(["Suggestion":["message":nextTurn,"text":""]])
    precondition(background.process == nil, "Empty predictions must release idle agents")
    precondition(phone("state", ["chat":phoneID])["suggestion"] is NSNull)
    background.stop("Audit finished")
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
    precondition(chat.input.placeholderString == "Fix it and test reconnecting.")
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
    print("Native suggestions passed: background phone lifetime and polling, empty prediction cleanup, stale result, empty Send, exact text, duplicate Send, new turn and chat reset")
}
