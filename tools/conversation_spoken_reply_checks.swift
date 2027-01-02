// Build with hey_boss_daemon.swift and TalkCore/{Core,Transport,Transcription}.swift, -D HEY_BOSS_AUDIT.
import AppKit
import AVFoundation
import ScreenCaptureKit

func audit() {
    let app = NSApplication.shared
    app.setActivationPolicy(.accessory); app.finishLaunching()
    let root = URL(fileURLWithPath: ProcessInfo.processInfo.environment["HEY_BOSS_SPOKEN_CHECK_ROOT"]!)
    let chat = VoiceConversation(cli: "/usr/bin/false", saveURL: root.appendingPathComponent(UUID().uuidString).appendingPathComponent("current.json"))
    func call(_ action: String, _ fields: [String:Any] = [:]) throws -> [String:Any] {
        let data = try JSONSerialization.data(withJSONObject: fields.merging(["action":action]) { _,n in n })
        return try chat.phone(JSONDecoder().decode(PhoneRequest.self, from: data))
    }
    do {
        let target = try call("state")["chat"] as! String
        var session = UUID().uuidString
        func state() throws -> [String:Any] { try call("state", ["chat":target,"session":session]) }
        func accept() {
            chat.event(["InputAccepted":["message":try! state()["turn"] as! String]])
            let deadline = Date().addingTimeInterval(2)
            while chat.reply != nil, Date() < deadline { RunLoop.main.run(until: Date(timeIntervalSinceNow:0.01)) }
            precondition(chat.reply == nil)
        }
        let wire = Pipe(); chat.process = Process(); chat.writer = wire.fileHandleForWriting
        precondition(!chat.speakReplies && chat.audio == nil)
        chat.append("An old answer must stay silent.", from:"Hey Boss")
        let start = try call("start", ["chat":target,"session":session,"playbackOnly":true,"keepRecording":true])
        precondition(start["playbackOnly"] as? Bool == true)
        precondition(chat.audio?.playbackOnly == true && chat.standby == nil && !chat.audio!.engine.isRunning)
        precondition(try! state()["passage"] as? String == "")
        precondition(chat.voiceStatus["microphone"] as? Bool == false && chat.phase == .idle)
        let retained = chat.audio!
        retained.auditPhoneAway(121)
        precondition(chat.audio === retained && !retained.stopped && (try! state()["mine"] as? Bool) == true)
        precondition(!chat.endVoice.isHidden && !chat.speakRepliesButton.isEnabled && chat.muteMic.isHidden)
        precondition((try? call("exchange", ["chat":target,"session":session,"pcm":"AAA="])) == nil)
        chat.receive(.began)
        precondition(chat.phase == .idle && chat.recording == nil)
        let message = UUID().uuidString
        let payload: [String:Any] = ["chat":target,"session":session,"message":message,"text":"Typed request","speakReply":true]
        _ = try call("send", payload)
        accept()
        chat.event(["TextDelta":["text":"Here is the new answer. More detail follows.\n\n"]])
        precondition(!(try! state()["passage"] as! String).isEmpty)
        let passage = try! state()["passage"] as! String
        let count = chat.conversationHistory.count
        for _ in 0..<3 { _ = try call("send", payload) }
        precondition(chat.conversationHistory.count == count && (try! state()["passage"] as! String) == passage)
        precondition(chat.voiceStatus["microphone"] as? Bool == false)
        retained.auditPhoneAway(121)
        precondition(!chat.endVoice.isHidden && chat.endVoice.isEnabled && !chat.caption.isVisible)
        let size = chat.window.contentView!.frame.size
        for width in [640, 410] {
            chat.window.setContentSize(NSSize(width: width, height: 600))
            chat.window.contentView!.layoutSubtreeIfNeeded()
            let visible = [chat.meter, chat.speakRepliesButton, chat.pauseReply, chat.stopReply, chat.endVoice, chat.send].filter { !$0.isHidden }
            let bounds = visible.map { $0.convert($0.bounds, to: chat.window.contentView) }
            for (index, rect) in bounds.enumerated() {
                precondition(chat.window.contentView!.bounds.contains(rect), "Clipped phone playback control")
                for other in bounds.dropFirst(index + 1) { precondition(!rect.intersects(other), "Overlapping phone playback controls") }
            }
        }
        chat.window.setContentSize(size)
        let process = chat.process, writer = chat.writer, turn = try state()["turn"] as? String
        precondition(process != nil && writer != nil && turn != nil)
        chat.endVoice.performClick(nil)
        precondition(chat.audio == nil && retained.stopped && chat.phase == .thinking && chat.process === process && chat.writer === writer)
        precondition(chat.endVoice.isHidden && chat.speakRepliesButton.isEnabled && (try! state()["mine"] as? Bool) == false)
        precondition((try! state()["turn"] as? String) == turn && chat.voiceStatus["microphone"] as? Bool == false)
        chat.event(["TurnCompleted":["status":"Completed","output":"Here is the new answer. More detail follows."]])
        precondition(chat.phase == .idle && chat.conversationHistory.last?["content"] == "Here is the new answer. More detail follows.")
        session = UUID().uuidString
        _ = try call("start", ["chat":target,"session":session,"playbackOnly":true])
        _ = try call("send", payload)
        precondition(try! state()["passage"] as? String == "")
        _ = try call("send", ["chat":target,"session":session,"message":UUID().uuidString,"text":"Silent typed request"])
        accept()
        chat.event(["TurnCompleted":["status":"Completed","output":"This answer stays on screen."]])
        precondition(chat.phase == .idle && (try! state()["passage"] as? String) == "")
        _ = try call("stop", ["chat":target,"session":session])
        _ = try call("send", ["chat":target,"message":UUID().uuidString,"text":"Already underway"])
        accept()
        session = UUID().uuidString
        _ = try call("start", ["chat":target,"session":session,"playbackOnly":true])
        chat.event(["TurnCompleted":["status":"Completed","output":"Enabling midway must not read this answer."]])
        precondition(try! state()["passage"] as? String == "")
        _ = try call("send", ["chat":target,"session":session,"message":UUID().uuidString,"text":"Before the queued reply"])
        accept()
        let queued = UUID().uuidString
        _ = try call("queue", ["chat":target,"session":session,"message":queued,"text":"Queued spoken request","speakReply":true])
        _ = try call("stop", ["chat":target,"session":session])
        chat.event(["TurnCompleted":["status":"Completed","output":"Queue can now continue."]])
        session = UUID().uuidString
        _ = try call("start", ["chat":target,"session":session,"playbackOnly":true])
        _ = try call("resume_queue", ["chat":target,"session":session])
        accept()
        chat.event(["TurnCompleted":["status":"Completed","output":"The old queue must not speak in the replacement session."]])
        precondition(try! state()["passage"] as? String == "")
        _ = try call("stop", ["chat":target,"session":session])
        chat.toggleSpeakReplies()
        precondition(chat.speakReplies && chat.standby == nil)
        chat.input.stringValue = "Desktop typed request"; chat.sendTyped()
        accept()
        precondition(chat.audio?.playbackOnly == true && chat.voiceStatus["microphone"] as? Bool == false)
        precondition(chat.endVoice.isHidden && chat.speakRepliesButton.isEnabled)
        chat.event(["TextDelta":["text":"A fresh desktop reply. More detail follows.\n\n"]])
        precondition(!(try! state()["passage"] as! String).isEmpty)
        chat.toggleSpeakReplies()
        precondition(chat.audio == nil && chat.phase == .thinking && !chat.speakReplies)
        chat.stop("Done")
        chat.toggleSpeakReplies()
        chat.window.makeKeyAndOrderFront(nil)
        chat.window.contentView?.layoutSubtreeIfNeeded()
        var captured = false
        Task { @MainActor in
            do {
                let windows = try await SCShareableContent.currentProcess.windows
                let filter = SCContentFilter(desktopIndependentWindow: windows.first { $0.windowID == UInt32(chat.window.windowNumber) }!)
                let config = SCStreamConfiguration(); config.showsCursor = false; config.ignoreShadowsSingleWindow = true
                config.width = Int(chat.window.frame.width); config.height = Int(chat.window.frame.height)
                let image = try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: config)
                try NSBitmapImageRep(cgImage:image).representation(using:.png,properties:[:])!.write(to:root.appendingPathComponent("desktop.png"))
            } catch { preconditionFailure(error.localizedDescription) }
            captured = true
        }
        while !captured { RunLoop.main.run(until: Date(timeIntervalSinceNow:0.03)) }
        chat.window.orderOut(nil)
        let headset = ReviewAudio(); chat.audio = headset
        let headsetWire = Pipe(); chat.process = Process(); chat.writer = headsetWire.fileHandleForWriting
        chat.state(.thinking, "Thinking…")
        precondition(!chat.endVoice.isHidden)
        chat.endVoice.performClick(nil)
        precondition(headset.stopped && chat.audio == nil && chat.phase == .idle && chat.process == nil)
        print("PASS spoken replies: default off, no microphone/detector, opt-in typed replies, retry receipts, no history replay, mid-turn enable, desktop end releases retained phone playback and preserves text, queued session ownership, desktop toggle, headset end")
    } catch { preconditionFailure(error.localizedDescription) }
}
