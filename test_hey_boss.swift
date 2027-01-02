import AVFoundation
import AppKit
import ScreenCaptureKit
import Foundation
import Darwin
import ImageIO
import zlib
import SQLite3
import Carbon
import WebKit

func audit() {
    // Preserve the last completed check in CI logs if an optimized precondition traps.
    setbuf(stdout, nil)
    let app = NSApplication.shared
    app.setActivationPolicy(.accessory)
    if #available(macOS 26, *), let path = ProcessInfo.processInfo.environment["HEY_BOSS_AUDIT_MESSAGE_STATES"] {
        app.finishLaunching(); try! auditMessageStates(path); return
    }
    if #available(macOS 26, *), let path = ProcessInfo.processInfo.environment["HEY_BOSS_AUDIT_WATCHDOG"] {
        app.finishLaunching(); try! auditWatchdogSpokenReply(path); return
    }
    if let path = ProcessInfo.processInfo.environment["HEY_BOSS_AUDIT_SYNTHESIS_INTERRUPTION"] {
        app.finishLaunching(); try! auditSynthesisInterruption(path); return
    }
    if #available(macOS 26, *), let path = ProcessInfo.processInfo.environment["HEY_BOSS_AUDIT_SLIDES"] {
        Task { @MainActor in try! await auditPresentation(path); exit(0) }
        app.run(); return
    }
    if #available(macOS 26, *), let path = ProcessInfo.processInfo.environment["HEY_BOSS_AUDIT_SLIDE_NARRATION"] {
        app.finishLaunching(); try! auditSlideNarration(path); return
    }
    if #available(macOS 26, *), let path = ProcessInfo.processInfo.environment["HEY_BOSS_AUDIT_SPEECH"] {
        app.finishLaunching(); try! auditSpeechConfiguration(path); return
    }
    if #available(macOS 26, *), let path = ProcessInfo.processInfo.environment["HEY_BOSS_AUDIT_SPEAK"] {
        app.finishLaunching(); try! auditSpeak(path); return
    }
    if #available(macOS 26, *), let root = ProcessInfo.processInfo.environment["HEY_BOSS_AUDIT_PHONE_WATCH"] {
        let chat = VoiceConversation(cli:"/usr/bin/false", saveURL:URL(fileURLWithPath:root).appendingPathComponent("current.json"))
        let sessions = VoiceConversation.Sessions(chat)
        let session = UUID()
        var pair = [Int32](repeating:0,count:2)
        precondition(socketpair(AF_UNIX, SOCK_STREAM, 0, &pair) == 0)
        let request = try! JSONDecoder().decode(Request.self, from:Data("""
        {"command":"chat_phone","sync":false,"phone":{"action":"watch","session":"\(session.uuidString)"}}
        """.utf8))
        chat.handleChat(request, Reply(pair[0]))
        func receive() -> [[String:Any]] {
            RunLoop.main.run(until: Date().addingTimeInterval(0.15))
            var bytes = [UInt8](repeating:0,count:8192)
            let count = recv(pair[1], &bytes, bytes.count, MSG_DONTWAIT)
            if count < 0 { return [] }
            return Data(bytes.prefix(count)).split(separator:10).map { try! JSONSerialization.jsonObject(with:$0) as! [String:Any] }
        }
        precondition(receive().first?["ready"] as? Bool == true)
        VoiceConversation.phoneAudioChanged(UUID())
        let state = try! JSONDecoder().decode(PhoneRequest.self, from:Data(#"{"action":"state"}"#.utf8))
        _ = try! sessions.phone(state)
        precondition(receive().isEmpty)
        chat.append("hello", from:"You")
        chat.state(.thinking,"Thinking…")
        VoiceConversation.phoneAudioChanged(session)
        let events = receive()
        precondition(events.count == 1 && ["state","list","audio"].allSatisfy { events[0][$0] as? Bool == true })
        precondition(receive().isEmpty)
        close(pair[1])
        print("Phone watch ready, quiet reads, coalesced chat, list and session audio passed")
        exit(0)
    }
    if #available(macOS 26, *), let root = ProcessInfo.processInfo.environment["HEY_BOSS_AUDIT_CIRCUIT"] {
        app.setActivationPolicy(.regular)
        Task { @MainActor in await auditConversationCircuit(root); exit(0) }
        app.run(); return
    }
    if ProcessInfo.processInfo.environment["HEY_BOSS_AUDIT_PHONE_CONTINUITY"] != nil {
        app.finishLaunching(); auditPhoneContinuity(); return
    }
    if ProcessInfo.processInfo.environment["HEY_BOSS_AUDIT_PHONE_HANDOFF"] != nil {
        let start = try! JSONDecoder().decode(PhoneRequest.self, from: Data(#"{"action":"start","keepRecording":true}"#.utf8))
        let legacyRequest = try! JSONDecoder().decode(PhoneRequest.self, from: Data(#"{"action":"exchange"}"#.utf8))
        let disabled = try! JSONDecoder().decode(PhoneRequest.self, from: Data(#"{"action":"start","keepRecording":false}"#.utf8))
        precondition(start.keepRecording == true && legacyRequest.keepRecording == nil && disabled.keepRecording == false)
        let audio = ReviewAudio(), pipe = Pipe()
        audio.phoneSession = UUID(); audio.phoneDuplex = true
        audio.phoneKeepRecording = start.keepRecording == true
        let session = audio.phoneSession
        audio.failed = { message in preconditionFailure(message) }
        let writer = pipe.fileHandleForWriting, reader = pipe.fileHandleForReading
        for file in [writer, reader] { _ = fcntl(file.fileDescriptor, F_SETFL, fcntl(file.fileDescriptor, F_GETFL) | O_NONBLOCK) }
        audio.auditPhoneInput(writer)
        func exchange(_ sequence: Int, _ bytes: Data, capture: Bool = true) -> Int {
            let data = try! JSONSerialization.data(withJSONObject: ["action":"exchange", "input":sequence, "pcm":bytes.base64EncodedString()])
            let request = try! JSONDecoder().decode(PhoneRequest.self, from:data)
            return try! audio.exchange(request, capture:capture)["input"] as! Int
        }
        func drain() -> Data {
            var output = Data(), buffer = [UInt8](repeating:0,count:16384)
            while true {
                let count = Darwin.read(reader.fileDescriptor, &buffer, buffer.count)
                if count <= 0 { break }
                output.append(contentsOf:buffer.prefix(count))
            }
            return output
        }
        // A full detector pipe must retain the packet without acknowledging it.
        let filler = [UInt8](repeating:0x7f,count:Int(PIPE_BUF))
        while Darwin.write(writer.fileDescriptor, filler, filler.count) == filler.count {}
        let first = Data((0..<131072).map { UInt8($0 % 251) })
        precondition(first.count == ReviewAudio.phoneInputBytes)
        precondition(exchange(1, first) == 0)
        precondition(exchange(2, Data(repeating:0x35,count:5120)) == 0, "A newer sequence must not replace blocked capture")
        let changed = try! JSONDecoder().decode(PhoneRequest.self, from:JSONSerialization.data(withJSONObject:
            ["action":"exchange", "input":1, "pcm":Data(repeating:0,count:first.count).base64EncodedString()]))
        precondition((try? audio.exchange(changed)) == nil, "A retry cannot change retained bytes")
        let oversized = try! JSONDecoder().decode(PhoneRequest.self, from:JSONSerialization.data(withJSONObject:
            ["action":"exchange", "input":2, "pcm":Data(count:first.count + 4).base64EncodedString()]))
        precondition((try? audio.exchange(oversized)) == nil, "Retained input must remain bounded")
        let capacity = drain().count
        precondition(capacity >= 2 * filler.count && capacity < first.count)
        // Leave exactly one atomic write free, forcing a partial packet receipt.
        for _ in 0..<(capacity / filler.count - 1) { precondition(Darwin.write(writer.fileDescriptor, filler, filler.count) == filler.count) }
        precondition(exchange(1, first) == 0)
        precondition(exchange(2, Data(repeating:0x35,count:5120)) == 0, "A newer sequence must not abandon a partially written packet")
        let partial = drain()
        precondition(partial.count == capacity && partial.suffix(filler.count) == first.prefix(filler.count))
        precondition(audio.auditPhoneActive)
        audio.auditPhoneAway(119)
        precondition(audio.auditPhoneActive, "A brief gap must not release the sleep assertion")
        for seconds in [120.0, 3600, 86400] {
            audio.auditPhoneAway(seconds)
            precondition(!audio.stopped && !audio.suspended && !audio.auditPhoneActive && audio.phoneSession == session)
        }
        var captured = Data(first.prefix(filler.count))
        let deadline = Date().addingTimeInterval(2)
        while captured.count < first.count && Date() < deadline {
            // No exchanges or retries: pipe readiness must finish the retained packet.
            RunLoop.current.run(until:Date().addingTimeInterval(0.001))
            captured.append(drain())
        }
        precondition(captured == first, "Readiness drain lost, repeated or stalled capture")
        precondition(try! audio.exchange(legacyRequest)["input"] as! Int == 1, "Only a fully written packet may be acknowledged")
        precondition(audio.auditPhoneActive, "The returning phone must reacquire its sleep assertion")
        audio.auditPhoneAway(3600)
        precondition(exchange(1, first) == 1 && drain().isEmpty, "Lost reply replayed accepted capture")
        let second = Data(repeating:0x35,count:5120)
        precondition(exchange(2, second) == 2 && drain() == second, "Deferred next sequence must be accepted exactly once after recovery")
        precondition(exchange(2, second) == 2 && drain().isEmpty, "A duplicate next sequence must not write twice")
        precondition(exchange(3, second, capture:false) == 3 && drain().isEmpty, "Old chat audio reached the new chat")
        precondition(exchange(1, first) == 3 && drain().isEmpty, "Late old packet was replayed")
        audio.muteInput(true)
        audio.auditPhoneAway(3600)
        precondition(exchange(4, second) == 4 && drain().isEmpty && audio.inputMuted, "Reconnection must honor explicit mute")
        audio.muteInput(false)
        precondition(exchange(4, second) == 4 && drain().isEmpty, "Unmuting must not replay discarded capture")
        precondition(exchange(5, second) == 5 && drain() == second)
        while Darwin.write(writer.fileDescriptor, filler, filler.count) == filler.count {}
        precondition(exchange(6, first) == 5)
        audio.muteInput(true)
        precondition(drain().count == capacity)
        RunLoop.current.run(until:Date().addingTimeInterval(0.01))
        audio.muteInput(false)
        precondition(exchange(6, first) == 6 && drain().isEmpty, "Mute must cancel the pending readiness drain")
        let legacyPCM = try! JSONDecoder().decode(PhoneRequest.self, from:JSONSerialization.data(withJSONObject:
            ["action":"exchange", "pcm":second.base64EncodedString()]))
        _ = try! audio.exchange(legacyPCM)
        precondition(drain() == second, "Unsequenced legacy microphone input must still write immediately")
        while Darwin.write(writer.fileDescriptor, filler, filler.count) == filler.count {}
        precondition(exchange(7, first) == 6)
        _ = try! audio.exchange(legacyRequest, capture:false)
        precondition(drain().count == capacity)
        RunLoop.current.run(until:Date().addingTimeInterval(0.01))
        precondition(exchange(7, first) == 7 && drain().isEmpty, "Changing chats must cancel retained capture even without new PCM")
        print("Phone capture drains a bounded 128 KiB packet between exchanges and survives backpressure, lost replies, next sequences and mute")
        for suspend in [false, true] {
            let closing = ReviewAudio(), closingPipe = Pipe()
            closing.phoneSession = UUID(); closing.phoneDuplex = true
            let closingWriter = closingPipe.fileHandleForWriting, closingReader = closingPipe.fileHandleForReading
            for file in [closingWriter, closingReader] { _ = fcntl(file.fileDescriptor, F_SETFL, fcntl(file.fileDescriptor, F_GETFL) | O_NONBLOCK) }
            closing.auditPhoneInput(closingWriter)
            while Darwin.write(closingWriter.fileDescriptor, filler, filler.count) == filler.count {}
            let request = try! JSONDecoder().decode(PhoneRequest.self, from:JSONSerialization.data(withJSONObject:
                ["action":"exchange", "input":1, "pcm":first.base64EncodedString()]))
            precondition(try! closing.exchange(request)["input"] as! Int == 0)
            if suspend { closing.suspend() } else { closing.stop() }
            var buffer = [UInt8](repeating:0,count:16384), discarded = 0
            while true {
                let count = Darwin.read(closingReader.fileDescriptor, &buffer, buffer.count)
                if count <= 0 { break }
                discarded += count
            }
            precondition(discarded == capacity, "Closing the detector must discard pending capture")
            RunLoop.current.run(until:Date().addingTimeInterval(0.01))
            precondition(Darwin.read(closingReader.fileDescriptor, &buffer, 1) == 0, "Closing the detector must cancel readiness and close its duplicate descriptor")
            closing.stop()
        }
        let format = AVAudioFormat(standardFormatWithSampleRate:16000, channels:1)!
        let buffer = AVAudioPCMBuffer(pcmFormat:format, frameCapacity:48000)!
        buffer.frameLength = 48000
        buffer.floatChannelData![0].initialize(repeating:0, count:48000)
        audio.auditPhonePlayback(buffer)
        func fetch(_ received: Int, _ played: Int, _ window: Int? = nil) -> Int {
            var fields: [String:Any] = ["action":"exchange","generation":0,"received":received,"played":played]
            fields["playbackMilliseconds"] = window
            let request = try! JSONDecoder().decode(PhoneRequest.self, from:JSONSerialization.data(withJSONObject:fields))
            let reply = try! audio.exchange(request)
            let frames = ((reply["pcm"] as? String).flatMap { Data(base64Encoded:$0) }?.count ?? 0) / 2
            let room = played + 16 * min(3000, max(500, window ?? 500))
            precondition((reply["moreAudio"] as? Bool == true) == (frames > 0 && received + frames < min(48000, room)))
            guard let encoded = reply["pcm"] as? String else { return 0 }
            precondition(reply["offset"] as? Int == received)
            return Data(base64Encoded:encoded)!.count / 2
        }
        precondition(fetch(0, 0, 1500) == 8000)
        precondition(fetch(0, 0, Int.min) == 8000)
        precondition(fetch(8000, 0) == 0)
        precondition(fetch(8000, 0, 1500) == 16000)
        precondition(fetch(24000, 0, Int.max) == 24000)
        precondition(fetch(24000, 0, 1500) == 0)
        precondition(fetch(24000, 3200, 1500) == 3200)
        audio.auditPhoneAway(86400)
        precondition(fetch(3200, 3200, 1500) == 24000, "Reconnection must replay unheard frames from the retained passage")
        audio.pause()
        audio.auditPhoneAway(3600)
        precondition(fetch(3200, 3200, 1500) == 0, "Reconnection must honor explicit playback pause")
        audio.resume()
        precondition(fetch(3200, 3200, 1500) == 24000)
        print("Phone playback reserve respects legacy, packet and heard-frame limits")
        for rate in [16000, 22050, 24000, 44100, 48000] {
            for (window, milliseconds, startup, cadence): (Int?, Int, Int, Int) in [
                (nil, 500, 500, 200), (500, 500, 500, 200), (1500, 1500, 500, 800),
                (1501, 1501, 1500, 1200), (3000, 3000, 1500, 1200),
                (Int.min, 500, 500, 200), (Int.max, 3000, 1500, 1200)
            ] {
                let slow = ReviewAudio()
                slow.phoneSession = UUID()
                let format = AVAudioFormat(standardFormatWithSampleRate:Double(rate), channels:1)!
                let longBuffer = AVAudioPCMBuffer(pcmFormat:format, frameCapacity:AVAudioFrameCount(rate * 20))!
                longBuffer.frameLength = longBuffer.frameCapacity
                longBuffer.floatChannelData![0].initialize(repeating:0, count:Int(longBuffer.frameLength))
                slow.auditPhonePlayback(longBuffer)
                let reserve = rate * milliseconds / 1000
                let first = rate * startup / 1000
                let consumed = rate * cadence / 1000
                var received = 0, played = 0
                // Fill the reserve, verify a full reserve sends nothing, then
                // replenish actual PCM consumed between slower exchanges.
                for exchange in 0..<11 {
                    if exchange >= 3 {
                        precondition(received - played >= consumed, "Playback reserve ran out between exchanges")
                        played += consumed
                    }
                    var fields: [String:Any] = ["action":"exchange", "generation":0, "received":received, "played":played]
                    fields["playbackMilliseconds"] = window
                    let request = try! JSONDecoder().decode(PhoneRequest.self, from:JSONSerialization.data(withJSONObject:fields))
                    let reply = try! slow.exchange(request)
                    let frames = ((reply["pcm"] as? String).flatMap { Data(base64Encoded:$0) }?.count ?? 0) / 2
                    precondition(frames == (exchange == 0 ? first : exchange == 1 ? reserve - first : exchange == 2 ? 0 : consumed))
                    if frames > 0 {
                        precondition(reply["offset"] as? Int == received && reply["rate"] as? Int == rate)
                    }
                    precondition((reply["moreAudio"] as? Bool == true) == (exchange == 0 && first < reserve), "Only an unfilled available reserve should immediately repoll")
                    received += frames
                    precondition(received - played <= reserve, "Server exceeded the negotiated reserve")
                    if exchange >= 1 { precondition(received - played == reserve) }
                }
                slow.stopPlayback(); slow.auditPhonePlayback(longBuffer)
                var fields: [String:Any] = ["action":"exchange", "generation":0, "received":received, "played":received]
                fields["playbackMilliseconds"] = window
                let stale = try! JSONDecoder().decode(PhoneRequest.self, from:JSONSerialization.data(withJSONObject:fields))
                let restarted = try! slow.exchange(stale)
                precondition(restarted["generation"] as? Int == 1 && restarted["offset"] as? Int == 0)
                precondition(Data(base64Encoded:restarted["pcm"] as! String)!.count / 2 == first, "Stale cursors must not skip a new generation's first packet")
                slow.stop()
            }
        }
        print("Phone playback preserves legacy startup and bounds cellular reserves across sample rates")
        audio.stop()
        precondition(!audio.auditPhoneActive && audio.stopped)
        precondition((try? audio.exchange(legacyRequest)) == nil && !audio.auditPhoneActive, "A stopped session must not reconnect")
        for keepRecording in [legacyRequest.keepRecording, disabled.keepRecording] {
            let legacy = ReviewAudio()
            legacy.phoneSession = UUID(); legacy.phoneKeepRecording = keepRecording == true
            var failures = 0
            legacy.failed = { message in
                precondition(message == "Phone disconnected. Start voice again to reconnect.")
                failures += 1; legacy.stop()
            }
            _ = try! legacy.exchange(legacyRequest)
            legacy.auditPhoneAway(119)
            precondition(failures == 0 && legacy.auditPhoneActive)
            legacy.auditPhoneAway(120)
            precondition(failures == 1 && legacy.stopped && !legacy.auditPhoneActive)
            legacy.failed = { _ in }
        }
        print("Phone opt-in survives day-long outages with partial input, deduplication, playback, mute, stop and sleep assertion recovery; legacy timeout retained")
        return
    }
    if #available(macOS 26, *), let path = ProcessInfo.processInfo.environment["HEY_BOSS_AUDIT_CHAT_OPEN"] {
        setenv("HEY_BOSS_STATE_DIR", path, 1)
        let overview = AgentsOverview(present: false), ui = Interface(present: false)
        let lock = try! DesktopApplication.chats.listen { overview.handleConversation($0, $1, ui: ui) }
        var maximum = 0.0
        // Keep the UI thread blocked throughout. Neither cold conversation creation nor a busy UI may delay acceptance.
        withExtendedLifetime(lock) {
            for command in ["conversation_start", "conversation_context"] {
                for _ in 0..<20 {
                    let fd = socket(AF_UNIX, SOCK_STREAM, 0)
                    precondition(fd >= 0)
                    defer { Darwin.close(fd) }
                    var address = sockaddr_un()
                    address.sun_family = sa_family_t(AF_UNIX); address.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
                    let socketPath = DesktopApplication.chats.socketPath
                    precondition(socketPath.utf8.count < MemoryLayout.size(ofValue: address.sun_path))
                    withUnsafeMutableBytes(of: &address.sun_path) { bytes in socketPath.utf8CString.withUnsafeBytes { bytes.copyMemory(from: $0) } }
                    let start = DispatchTime.now().uptimeNanoseconds
                    precondition(withUnsafePointer(to: &address) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) } } == 0)
                    let request = try! JSONSerialization.data(withJSONObject: ["command": command, "sync": false])
                    precondition(request.withUnsafeBytes { Darwin.write(fd, $0.baseAddress, $0.count) } == request.count)
                    shutdown(fd, SHUT_WR)
                    var response = Data(), bytes = [UInt8](repeating: 0, count: 256)
                    while true {
                        let remaining = 200 - Int((DispatchTime.now().uptimeNanoseconds - start) / 1_000_000)
                        var descriptor = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
                        precondition(remaining > 0 && poll(&descriptor, 1, Int32(remaining)) > 0, "Opening chat must reply within 200 ms while the UI thread is busy")
                        let count = Darwin.read(fd, &bytes, bytes.count)
                        precondition(count >= 0)
                        if count == 0 { break }
                        response.append(contentsOf: bytes.prefix(count))
                    }
                    let elapsed = Double(DispatchTime.now().uptimeNanoseconds - start) / 1_000_000
                    precondition(elapsed < 200)
                    precondition((try! JSONSerialization.jsonObject(with: response) as! [String: String]) == ["status": "ok"])
                    maximum = max(maximum, elapsed)
                }
            }
        }
        precondition(overview.conversationStatus["active"] as? Bool == false, "Acceptance must not wait for conversation creation")
        print("PASS chat open: 40 socket requests with the UI thread blocked, maximum \(maximum) ms")
        return
    }
    if #available(macOS 26, *), let path = ProcessInfo.processInfo.environment["HEY_BOSS_AUDIT_CHAT_ACTIVATION"] {
        app.setActivationPolicy(.regular)
        Task { @MainActor in
            let root = URL(fileURLWithPath: path)
            try! FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            let note = root.appendingPathComponent("note.md")
            try! "An unrelated document".write(to: note, atomically: true, encoding: .utf8)
            let editor = NativeArtifactEditor(launch: ArtifactLaunch(project: "global", file: note.path), journalRoot: root)
            let delegate = ArtifactEditors()
            delegate.windows = [editor]
            editor.show()
            let chat = VoiceConversation(cli: "/usr/bin/false", saveURL: root.appendingPathComponent("current.json"))
            chat.input.stringValue = "Keep my draft"
            chat.window.makeKeyAndOrderFront(nil)
            app.activate(ignoringOtherApps: true)
            for _ in 0..<100 where !chat.window.isKeyWindow { try? await Task.sleep(for: .milliseconds(50)) }
            chat.window.makeFirstResponder(chat.input)
            precondition(chat.window.isKeyWindow, "The chat must be active before testing reopen")
            let responder = chat.window.firstResponder
            let frame = chat.window.frame
            precondition(delegate.applicationShouldHandleReopen(app, hasVisibleWindows: true))
            precondition(chat.window.isKeyWindow, "Reopening the app must not replace a visible chat with an editor")
            precondition(chat.window.firstResponder === responder && chat.input.stringValue == "Keep my draft")
            precondition(chat.window.frame == frame && chat.window.level == .normal)
            precondition(!chat.window.hidesOnDeactivate && chat.window.styleMask.contains(.miniaturizable))
            chat.window.miniaturize(nil)
            try? await Task.sleep(for: .seconds(1))
            chat.show()
            try? await Task.sleep(for: .seconds(1))
            precondition(!chat.window.isMiniaturized && chat.window.isVisible && chat.input.stringValue == "Keep my draft")
            chat.window.close(); editor.window.close()
            print("PASS chat activation: visible window, keyboard focus, draft, frame, and minimize/restore")
            exit(0)
        }
        app.run(); return
    }
    if #available(macOS 26, *), let root = ProcessInfo.processInfo.environment["HEY_BOSS_AUDIT_NOTEBOOK"] {
        app.finishLaunching(); auditNotebook(root); return
    }
    if #available(macOS 26, *), let root = ProcessInfo.processInfo.environment["HEY_BOSS_AUDIT_MODELS"] {
        app.finishLaunching(); try! auditConversationModels(root); return
    }
    if ProcessInfo.processInfo.environment["HEY_BOSS_AUDIT_HOST_PRESSURE"] == "1" { auditHostPressure(); return }
    if #available(macOS 26, *), let path = ProcessInfo.processInfo.environment["HEY_BOSS_AUDIT_T3_WATCH"] {
        let root = URL(fileURLWithPath: path)
        let target = try! JSONSerialization.jsonObject(with: Data(contentsOf: root.appendingPathComponent("thread.json"))) as! [String: String]
        let saved = root.appendingPathComponent("current.json")
        try! JSONSerialization.data(withJSONObject: ["messages":[["speaker":"Hey Boss","text":"Already read."]],"t3Thread":target["link"]!,"t3LastUpdate":target["key"]!]).write(to: saved)
        let chat = VoiceConversation(cli: "/usr/bin/false", saveURL: saved)
        chat.state(.listening, "Listening")
        RunLoop.main.run(until: Date().addingTimeInterval(5))
        precondition(chat.voiceStatus["detail"] as? String == "Listening", "The T3 listener must stay connected with the desktop's restricted PATH")
        precondition(chat.conversationHistory.count == 1, "The listener must not repeat the recap already read")
        chat.stop("Ready")
        print("PASS T3 listener: desktop PATH, live connection, and read-update deduplication")
        return
    }
    if #available(macOS 26, *), let path = ProcessInfo.processInfo.environment["HEY_BOSS_AUDIT_T3_VOICE"] {
        let root = URL(fileURLWithPath: path)
        try! FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let saved = root.appendingPathComponent("current.json")
        let link = "t3code://threads/00000000-0000-0000-0000-000000000001/simulated"
        let fixture: [String: Any] = ["messages": [
            ["speaker":"T3", "text":"Thread update", "capture":["source":"T3", "text":"Saved result"]],
            ["speaker":"Hey Boss", "text":"Tests passed."]
        ], "t3Thread":link, "t3LastUpdate":"already-announced"]
        try! JSONSerialization.data(withJSONObject: fixture).write(to: saved)
        let chat = VoiceConversation(cli: "/usr/bin/false", saveURL: saved)
        precondition(chat.conversationHistory.first?["role"] == "user", "Thread context must not become an assistant instruction")
        chat.stop("Ready")
        func latest() -> [String: Any] {
            let index = try! JSONSerialization.jsonObject(with: Data(contentsOf: saved)) as! [String: Any]
            let journal = root.appendingPathComponent((index["selected"] as! String) + ".jsonl")
            let line = try! Data(contentsOf: journal).split(separator: 10).last!
            return (try! JSONSerialization.jsonObject(with: Data(line)) as! [String: Any])["added"] as! [String: Any]
        }
        precondition(latest()["t3Thread"] as? String == link && latest()["t3LastUpdate"] as? String == "already-announced", "Stopping preserves attachment and announcement cursor")
        let restored = VoiceConversation(cli: "/usr/bin/false", saveURL: saved)
        precondition(restored.conversationHistory.count == 2, "An attached chat must reopen even before the user speaks")
        restored.stop("Ready")
        precondition(latest()["t3Thread"] as? String == link)
        precondition(restored.selectDirectory(nil))
        restored.append("New ordinary conversation", from: "You")
        restored.stop("Ready")
        precondition(latest()["t3Thread"] == nil && latest()["t3LastUpdate"] == nil, "New conversations must not inherit the attached thread")
        let spoken = root.appendingPathComponent("spoken.json")
        try! JSONSerialization.data(withJSONObject: ["messages":[["speaker":"Hey Boss", "text":"Fixed. Tests passed."]], "t3Thread":link, "t3LastUpdate":"read-update"]).write(to: spoken)
        let afterReading = VoiceConversation(cli: "/usr/bin/false", saveURL: spoken)
        precondition(afterReading.conversationHistory == [["role":"assistant", "content":"Fixed. Tests passed."]], "The recap already heard belongs in history, not in the user's next message")
        afterReading.stop("Ready")
        print("PASS T3 attachment: restore, stop, cursor, context role, and new-chat isolation")
        return
    }
    if ProcessInfo.processInfo.environment["HEY_BOSS_AUDIT_NOTIFICATION_AGES"] == "1" { auditNotificationAges(); return }
    if #available(macOS 26, *), let path = ProcessInfo.processInfo.environment["HEY_BOSS_AUDIT_CHAT_SWITCHING"] {
        app.finishLaunching(); try! auditChatSwitching(path); return
    }
    if #available(macOS 26, *), let path = ProcessInfo.processInfo.environment["HEY_BOSS_AUDIT_CHAT_SIDEBAR"] {
        app.finishLaunching()
        let root = URL(fileURLWithPath: path), index = root.appendingPathComponent("current.json")
        try! FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let chats: [[String:Any]] = (0..<40).map { i in
            ["id":UUID().uuidString, "title":["Release notes", "Inbox shortcuts", "Review the parser", "Speech settings"][i % 4],
             "workspace":"GPT-6.1 Sol", "updated":Date().timeIntervalSinceReferenceDate, "archived":i == 39]
        }
        let fixture: [String:Any] = ["selected":UUID().uuidString, "chats":chats, "draftText":"Compare these changes.",
                                     "draftCapture":["source":"Editor", "text":"Current file"]]
        try! JSONSerialization.data(withJSONObject: fixture).write(to: index)
        let chat = VoiceConversation(cli: "/usr/bin/false", saveURL: index)
        for text in ["Original draft of the message", "Keep this quote"] {
            _ = chat.addSelection(chat: nil, time: 1, source: "Notes", text: text)
        }
        let view = chat.window.contentView!
        view.layoutSubtreeIfNeeded()
        func descendants(_ v: NSView) -> [NSView] { [v] + v.subviews.flatMap(descendants) }
        let filter = descendants(view).compactMap { $0 as? NSPopUpButton }.first { $0.itemTitles == ["Chats", "Archived"] }!
        precondition(chat.historyList.enclosingScrollView?.scrollerStyle == .overlay && chat.historyList.numberOfRows == 30)
        filter.selectItem(at: 1); filter.sendAction(filter.action!, to: filter.target)
        precondition(chat.historyList.numberOfRows == 1)
        filter.selectItem(at: 0); filter.sendAction(filter.action!, to: filter.target)
        precondition(chat.historyList.numberOfRows == 30)
        func remove(_ tag: Int) {
            let close = descendants(view).compactMap { $0 as? NSButton }.first { $0.toolTip == "Remove attachment" && $0.tag == tag }!
            precondition(!close.isHiddenOrHasHiddenAncestor && close.bounds.width >= 20)
            close.performClick(nil)
            view.layoutSubtreeIfNeeded()
        }
        remove(0); remove(-1)
        let saved = try! JSONSerialization.jsonObject(with: Data(contentsOf: index)) as! [String:Any]
        precondition(saved["draftCapture"] == nil && saved["draftText"] as? String == "Compare these changes.")
        precondition((saved["draftSelections"] as? [[String:Any]])?.compactMap { $0["text"] as? String } == ["Keep this quote"])
        precondition(descendants(view).compactMap { $0 as? NSButton }.contains { $0.title == "[1] Keep this quote" })
        print("PASS sidebar filtering and individual attachment removal, renumbering and draft persistence")
        chat.window.makeKeyAndOrderFront(nil)
        let split = chat.window.contentViewController as! NSSplitViewController
        for input in [["description": String(repeating: "Inspect a long tool description. ", count: 80)],
                      ["command": String(repeating: "long-command ", count: 80)]] {
            chat.event(["ToolStarted": ["id": UUID().uuidString, "input": input]])
            chat.window.setContentSize(NSSize(width: 860, height: 610))
            RunLoop.main.run(until: Date().addingTimeInterval(0.1))
            precondition(abs(chat.window.frame.width - 860) < 1, "Tool titles must truncate instead of imposing a minimum window width")
            split.splitView.setPosition(190, ofDividerAt: 0)
            view.layoutSubtreeIfNeeded()
            let narrow = split.splitViewItems[0].viewController.view.frame.width
            split.splitView.setPosition(280, ofDividerAt: 0)
            view.layoutSubtreeIfNeeded()
            precondition(split.splitViewItems[0].viewController.view.frame.width > narrow + 60, "Long tool titles must not pin the sidebar divider")
            chat.window.performZoom(nil)
            RunLoop.main.run(until: Date().addingTimeInterval(0.1))
            precondition(chat.window.frame.width <= chat.window.screen!.visibleFrame.width + 1, "Zoom must fit the screen")
        }
        chat.window.close()
        print("PASS long tool descriptions and commands allow window resizing, sidebar resizing and zoom")
        return
    }
    if #available(macOS 26, *), let root = ProcessInfo.processInfo.environment["HEY_BOSS_AUDIT_ASYNC_DELEGATE"] {
        app.finishLaunching(); try! auditAsyncDelegate(root); return
    }
    if #available(macOS 26, *), let root = ProcessInfo.processInfo.environment["HEY_BOSS_AUDIT_PHONE_TRANSITIONS"] {
        app.finishLaunching(); try! auditPhoneTransitions(root); return
    }
    if #available(macOS 26, *), let root = ProcessInfo.processInfo.environment["HEY_BOSS_AUDIT_MUTED_INTERRUPTION"] {
        app.finishLaunching(); try! auditMutedInterruption(root); return
    }
    if #available(macOS 26, *), let root = ProcessInfo.processInfo.environment["HEY_BOSS_AUDIT_ENDED_PHONE_SESSION"] {
        app.finishLaunching(); try! auditEndedPhoneSession(root); return
    }
    if #available(macOS 26, *), let root = ProcessInfo.processInfo.environment["HEY_BOSS_AUDIT_PHONE_QUEUE"] {
        app.finishLaunching(); try! auditPhoneQueue(root); return
    }
    if #available(macOS 26, *), let root = ProcessInfo.processInfo.environment["HEY_BOSS_AUDIT_PHONE"] {
        app.finishLaunching(); try! auditPhone(root); return
    }
    if #available(macOS 26, *), let root = ProcessInfo.processInfo.environment["HEY_BOSS_AUDIT_SESSIONS"] {
        app.finishLaunching(); try! auditConversationSessions(root); return
    }
    if #available(macOS 26, *), let root = ProcessInfo.processInfo.environment["HEY_BOSS_AUDIT_PHONE_PRESENTATION"] {
        app.finishLaunching(); try! auditPhonePresentation(root); return
    }
    if #available(macOS 26, *), let root = ProcessInfo.processInfo.environment["HEY_BOSS_AUDIT_ATTACHMENTS"] {
        app.finishLaunching(); try! auditAttachments(root); return
    }
    if #available(macOS 26, *), let root = ProcessInfo.processInfo.environment["HEY_BOSS_AUDIT_PARALLEL_CHATS"] {
        app.finishLaunching(); try! auditParallelChats(root); return
    }
    if #available(macOS 26, *), let root = ProcessInfo.processInfo.environment["HEY_BOSS_AUDIT_CHAT_MANAGEMENT"] {
        app.finishLaunching(); auditChatManagement(root); return
    }
    if #available(macOS 26, *), let folder = ProcessInfo.processInfo.environment["HEY_BOSS_AUDIT_SELECTION_CHAT"] {
        let url = URL(fileURLWithPath: folder).appendingPathComponent("current.json")
        let chat = VoiceConversation(cli: "/usr/bin/false", saveURL: url)
        precondition(chat.voiceStatus["selection_chat"] == nil && !chat.window.isVisible)
        precondition(chat.addSelection(chat: nil, time: 1.4, source: "PR", text: "    old()") == 1)
        precondition(chat.voiceStatus["selection_chat"] == nil && !chat.window.isVisible)
        chat.connect(ReviewAudio())
        let id = UUID(uuidString: chat.voiceStatus["selection_chat"] as! String)!
        precondition(chat.addSelection(chat: UUID(), time: 1.4, source: "Wrong", text: "stale") == nil)
        precondition(chat.addSelection(chat: id, time: 3.4, source: "cmux", text: "new()\nnext()") == 2)
        let reopened = VoiceConversation(cli: chat.cli, saveURL: url)
        let wire = Pipe(); reopened.writer = wire.fileHandleForWriting
        // A live process tells the sender it already has an agent connection.
        reopened.process = Process()
        reopened.respond("Compare this with that.", ends: [(0.3, 7), (1.2, 12), (2.1, 17), (3.2, 23)])
        let expected = "Compare this [1] with that. [2]\n\n[1] PR\n    old()\n\n[2] cmux\nnew()\nnext()"
        precondition(reopened.rows.last?.stringValue == expected)
        var ready = pollfd(fd: wire.fileHandleForReading.fileDescriptor, events: Int16(POLLIN), revents: 0)
        let sendDeadline = Date().addingTimeInterval(3)
        while poll(&ready, 1, 0) == 0, Date() < sendDeadline {
            RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.02))
        }
        precondition(ready.revents & Int16(POLLIN) != 0, "No message reached the agent")
        let payload = try! JSONSerialization.jsonObject(with: wire.fileHandleForReading.availableData) as! [String:Any]
        precondition(payload["turn"] as? String == expected)
        reopened.process = nil
        let history = VoiceConversation(cli: chat.cli, saveURL: url)
        precondition(history.rows.last?.stringValue == expected && history.conversationHistory.last?["content"] == expected)
        let speechURL = URL(fileURLWithPath: folder).appendingPathComponent("spoken/current.json")
        let spoken = VoiceConversation(cli: chat.cli, saveURL: speechURL)
        spoken.connect(ReviewAudio())
        let spokenID = UUID(uuidString: spoken.voiceStatus["selection_chat"] as! String)!
        let frames = try! Data(contentsOf: URL(fileURLWithPath: folder).appendingPathComponent("selection.pcm"))
        let wire2 = Pipe(); spoken.writer = wire2.fileHandleForWriting; spoken.process = Process()
        spoken.receive(.began); spoken.receive(.pcm(frames))
        let origin = Date().timeIntervalSince1970 - Double(frames.count) / 32000
        precondition(spoken.addSelection(chat: spokenID, time: origin + 2.4, source: "Browser", text: "first snippet") == 1)
        precondition(spoken.addSelection(chat: spokenID, time: Date().timeIntervalSince1970, source: "Terminal", text: "second snippet") == 2)
        spoken.receive(.ended)
        let deadline = Date().addingTimeInterval(35)
        while spoken.rows.isEmpty, Date() < deadline { RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.03)) }
        let turn = spoken.rows.first?.stringValue ?? ""
        guard let first = turn.lowercased().range(of: "apple"), let second = turn.lowercased().range(of: "orange"),
              let marker = turn.range(of: "[1]"), first.lowerBound < marker.lowerBound && marker.lowerBound < second.lowerBound else {
            preconditionFailure("Wrong reference placement in synthesized speech: " + turn)
        }
        spoken.process = nil
        print("PASS: recorded speech, two timed markers, unsent draft restore, actual agent payload and reopened transcript")
        return
    }
    if ProcessInfo.processInfo.environment["HEY_BOSS_AUDIT_TOAST"] == "1" {
        let ui = Interface(present: false)
        let request = try! JSONDecoder().decode(Request.self, from: Data(#"{"command":"selection_notice","sync":false,"title":"cmux","description":"quote","question":"full selection"}"#.utf8))
        ui.onPresented = { _, _ in preconditionFailure("Selection appeared in durable history") }
        ui.onComplete = { _, _ in preconditionFailure("Selection completion went to durable storage") }
        ui.onDismissMany = { _ in preconditionFailure("Selection dismissal went to durable storage") }
        ui.showSelection(request); ui.showSelection(request)
        precondition(ui.cards.count == 1 && ui.cards[0].row.question == "full selection")
        ui.completeNotification(ui.cards[0].row.taskID, nil)
        precondition(ui.cards.isEmpty && ui.pendingCompletions.isEmpty)
        ui.showSelection(request); ui.closeAll.invoke()
        precondition(ui.cards.isEmpty && ui.pendingCompletions.isEmpty)
        let toast = StatusToast()
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        item.button?.title = "T"
        defer { NSStatusBar.system.removeStatusItem(item) }
        toast.show("Sculpt numpad", "Shortcuts on", symbol: "keyboard", below: item.button)
        let number = toast.window.windowNumber
        precondition(item.button!.isHighlighted)
        precondition(toast.window.isVisible && !toast.window.isKeyWindow && toast.window.ignoresMouseEvents)
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 1))
        if let button = item.button, let bar = button.window, let area = bar.screen?.visibleFrame {
            let anchor = bar.convertToScreen(button.convert(button.bounds, to: nil))
            precondition(abs(toast.window.frame.maxY - (min(anchor.minY, area.maxY) - 5)) < 2)
            precondition(toast.window.frame.minX >= area.minX && toast.window.frame.maxX <= area.maxX)
        }
        toast.show("Sculpt numpad", "Number keys on", symbol: "keyboard", below: item.button)
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 1.2))
        precondition(toast.window.isVisible && toast.window.windowNumber == number)
        precondition(toast.label.stringValue == "Number keys on")
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 1.2))
        precondition(!toast.window.isVisible && !item.button!.isHighlighted)
        print("Toast replaced in place and expired without taking focus")
        return
    }
    if ProcessInfo.processInfo.environment["HEY_BOSS_AUDIT_SPEECH_HELPER"] == "1" { auditSpeechHelper(); return }
    if ProcessInfo.processInfo.environment["HEY_BOSS_AUDIT_CLIPBOARD"] == "1" { auditPromptClipboard(); return }
    if let path = ProcessInfo.processInfo.environment["HEY_BOSS_AUDIT_SKILL_EDITOR"] { auditSkillEditor(path); return }
    if ProcessInfo.processInfo.environment["HEY_BOSS_AUDIT_IMAGES"] == "1" { auditImageNotifications(); return }
    if let state = ProcessInfo.processInfo.environment["HEY_BOSS_QUOTA_VISUAL"] { previewSubscriptionQuota(state); return }
    if ProcessInfo.processInfo.environment["HEY_BOSS_AUDIT_REPLAY"] == "1" { auditNotificationReplay(); return }
    if let state = ProcessInfo.processInfo.environment["HEY_BOSS_QUICK_ISSUE_VISUAL"] {
        app.setActivationPolicy(.regular)
        let suite = "hey-boss-quick-visual"
        let prefs = UserDefaults(suiteName: suite)!
        defer { prefs.removePersistentDomain(forName: suite) }
        let ui = NativeQuickIssue(preferences: prefs)
        ui.runner = { _, reply in reply(.success(Data("{\"projects\":[{\"id\":\"named:Visual\",\"name\":\"Visual\"}]}".utf8))) }
        ui.open(cli: nil); ui.current = ui.projects.first
        ui.window.delegate = nil
        ui.window.appearance = NSAppearance(named: state.contains("dark") ? .darkAqua : .aqua)
        ui.input.string = "Fix the screenshot preview @Visual"; ui.changed()
        if state.contains("images") || state.contains("saving") {
            let image = NSImage(size: NSSize(width: 240, height: 120), flipped: false) { rect in
                NSColor.systemIndigo.setFill(); rect.fill()
                NSColor.systemTeal.setFill(); NSBezierPath(roundedRect: rect.insetBy(dx: 30, dy: 25), xRadius: 12, yRadius: 12).fill(); return true
            }
            ui.images = (1...5).map { QuickIssueImage(name: "Screenshot \($0).png", data: Data(), thumbnail: image) }; ui.rebuildImages()
        }
        if state.contains("saving") { ui.saving = true; ui.context.stringValue = "Attaching image 2 of 5…" }
        if state.contains("error") { ui.error.stringValue = "Cannot read this image. Choose an image up to 10 MiB." }
        if state.contains("multiline") { ui.input.string = "Fix reconnect after sleep\n\nSteps to reproduce:\n  - Sleep the Mac\n  - Wake and reconnect 🦀"; ui.changed() }
        if state.contains("long") { ui.input.string = "Long draft\n" + String(repeating: "Keep every line visible while editing.\n", count: 40); ui.changed() }
        if state.contains("empty") { ui.input.string = "" }
        if state.contains("success") { ui.succeeded = true; ui.context.stringValue = "Created #42 in Visual" }
        if state.contains("compact") { ui.window.setContentSize(NSSize(width: 520, height: ui.window.frame.height)) }
        if state.contains("command") { ui.showShortcuts(true) }
        ui.updateEnabled(); ui.layout()
        withExtendedLifetime(ui) { app.run() }; return
    }
    if ProcessInfo.processInfo.environment["HEY_BOSS_AUDIT_AGENTS_ONLY"] == "1" { _ = auditAgentOverview(); return }
    if ProcessInfo.processInfo.environment["HEY_BOSS_AUDIT_NOTIFICATION_AGENTS"] == "1" { auditNotificationAgents(); return }
    if ProcessInfo.processInfo.environment["HEY_BOSS_AUDIT_QUIET_HOURS"] == "1" { auditQuietHours(); return }
    if ProcessInfo.processInfo.environment["HEY_BOSS_AUDIT_PAGING"] == "1" { auditPaging(); return }
    if ProcessInfo.processInfo.environment["HEY_BOSS_AUDIT_ACTIVE_AGENTS_ONLY"] == "1" { auditActiveAgentFilter(); return }
    if ProcessInfo.processInfo.environment["HEY_BOSS_AUDIT_WEB_INBOX_ONLY"] == "1" {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("hb-web-inbox-"+UUID().uuidString)
        try! FileManager.default.createDirectory(at:root,withIntermediateDirectories:true)
        defer { try? FileManager.default.removeItem(at:root) }
        auditWebInbox(root:root); return
    }
    if let path = ProcessInfo.processInfo.environment["HEY_BOSS_ARTIFACT_EDITOR_PREVIEW"] {
        app.setActivationPolicy(.regular)
        let launch = ArtifactLaunch(project: "named:Editor visual test", file: path)
        let editor = NativeArtifactEditor(launch: launch, journalRoot: URL(fileURLWithPath: path).deletingLastPathComponent().appendingPathComponent("drafts"))
        ArtifactEditors.shared.windows = [editor]; app.delegate = ArtifactEditors.shared
        editor.onOpen = { ArtifactEditors.shared.open($0) }
        editor.show()
        withExtendedLifetime(editor) { app.run() }
        return
    }
    if ProcessInfo.processInfo.environment["HEY_BOSS_AUDIT_DESKTOP_ACTIONS_ONLY"] == "1" { auditDesktopActions(); return }
    if ProcessInfo.processInfo.environment["HEY_BOSS_AUDIT_HEADPHONE_ROUTE"] == "1" { auditHeadphoneRoute(); return }
    if ProcessInfo.processInfo.environment["HEY_BOSS_AUDIT_REVIEW_ECHO"] == "1" { auditReviewEcho(); return }
    #if canImport(FoundationModels)
    if #available(macOS 26, *), let root = ProcessInfo.processInfo.environment["HEY_BOSS_AUDIT_PILL_ESCAPE"] {
        Task { @MainActor in await auditPillEscape(root); exit(0) }
        app.run(); return
    }
    if #available(macOS 26, *), let root = ProcessInfo.processInfo.environment["HEY_BOSS_AUDIT_DICTATION_HANDOFF"] {
        app.finishLaunching()
        auditDictationHandoff(root)
        return
    }
    if #available(macOS 26, *), let root = ProcessInfo.processInfo.environment["HEY_BOSS_AUDIT_MEDIA"] {
        app.setActivationPolicy(.regular)
        Task { @MainActor in await auditConversationMedia(root); exit(0) }
        app.run(); return
    }
    if #available(macOS 26, *), let root = ProcessInfo.processInfo.environment["HEY_BOSS_AUDIT_CHAT_POLISH"] {
        app.finishLaunching(); auditChatPolish(root); return
    }
    if #available(macOS 26, *), let root = ProcessInfo.processInfo.environment["HEY_BOSS_AUDIT_AGENT"] {
        app.setActivationPolicy(.regular)
        DispatchQueue.main.async { auditConversationAgent(root); exit(0) }
        app.run(); return
    }
    if #available(macOS 26, *), let root = ProcessInfo.processInfo.environment["HEY_BOSS_AUDIT_SOL"] { auditSolChat(root); return }
    if #available(macOS 26, *), let root = ProcessInfo.processInfo.environment["HEY_BOSS_AUDIT_WORKSPACE_CHAT"] { auditWorkspaceChat(root); return }
    if #available(macOS 26, *), let root = ProcessInfo.processInfo.environment["HEY_BOSS_AUDIT_FOREGROUND_MIC"] {
        app.setActivationPolicy(.regular)
        Task { @MainActor in await auditForegroundMic(root); exit(0) }
        app.run(); return
    }
    if #available(macOS 26, *), let root = ProcessInfo.processInfo.environment["HEY_BOSS_AUDIT_HEADPHONE_INTERRUPT"] { auditHeadphoneInterrupt(root); return }
    if #available(macOS 26, *), let root = ProcessInfo.processInfo.environment["HEY_BOSS_AUDIT_TURN_END"] {
        auditTurnEnd(URL(fileURLWithPath: root)); return
    }
    if #available(macOS 26, *), let root = ProcessInfo.processInfo.environment["HEY_BOSS_AUDIT_DELEGATE"] { auditDelegate(root); return }
    if #available(macOS 26, *), let root = ProcessInfo.processInfo.environment["HEY_BOSS_AUDIT_INTERRUPTED_CHAT"] { auditInterruptedChat(root); return }
    if #available(macOS 26, *), let root = ProcessInfo.processInfo.environment["HEY_BOSS_AUDIT_CONVERSATION"] { auditConversation(root); return }
    #endif
    if let id = ProcessInfo.processInfo.environment["HEY_BOSS_AUDIT_SPOKEN_REVIEW"] { auditSpokenReview(id); return }
    if ProcessInfo.processInfo.environment["HEY_BOSS_AUDIT_DOCUMENT_TABS"] == "1" { app.finishLaunching(); auditDocumentTabs(); return }
    if ProcessInfo.processInfo.environment["HEY_BOSS_AUDIT_ARTIFACT_EDITOR"] == "1" { auditArtifactEditor(); return }
    if let path = ProcessInfo.processInfo.environment["HEY_BOSS_AUDIT_READER_SCROLL"] { auditReaderScrolling(path); return }
    if ProcessInfo.processInfo.environment["HEY_BOSS_AUDIT_FILE_VIEWER"] == "1" { auditFileViewer(); return }
    if let path = ProcessInfo.processInfo.environment["HEY_BOSS_AUDIT_DOCUMENT_SCROLL"] {
        app.setActivationPolicy(.regular)
        Timer.scheduledTimer(withTimeInterval: 0.01, repeats: false) { _ in auditDocumentScroll(path); exit(0) }
        app.run(); return
    }
    if ProcessInfo.processInfo.environment["HEY_BOSS_AUDIT_HTML_READER"] == "1" { auditHTMLReader(); return }
    if ProcessInfo.processInfo.environment["HEY_BOSS_AUDIT_ARTIFACT_LIBRARY"] == "1" { auditArtifactLibrary(); return }
    if let path = ProcessInfo.processInfo.environment["HEY_BOSS_AUDIT_NOVA_CORPUS"] { auditPoeMarkdownCorpus(path); return }
    if ProcessInfo.processInfo.environment["HEY_BOSS_AUDIT_NATIVE_READER"] == "1" {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("hb-native-reader-"+UUID().uuidString)
        try! FileManager.default.createDirectory(at:root,withIntermediateDirectories:true)
        defer { try? FileManager.default.removeItem(at:root) }
        let sample = Record(taskID:"native-sample",kind:"update",question:"# Sample\n\nText",project:"Synthetic",title:"Sample",description:"",options:[],autoclose:nil,linkURL:nil,linkLabel:nil,createdAt:0,presentedAt:nil,expiresAt:nil,status:"pending",result:nil,origin:nil)
        auditNativeMarkdownReader(sample:sample)
        auditLargeNativeMarkdownReader(sample:sample)
        auditDocumentComments(root:root,sample:sample)
        auditReviewImage(sample:sample)
        auditCommentComposer(root:root)
        auditMultilineSourceComment(root:root)
        return
    }
    if ProcessInfo.processInfo.environment["HEY_BOSS_AUDIT_NOTIFICATION_CLICKS"] == "1" { auditNotificationClicks(); return }
    if ProcessInfo.processInfo.environment["HEY_BOSS_AUDIT_LOCAL_COMPLETION"] == "1" {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("hb-local-completion-" + UUID().uuidString)
        try! FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        auditCloseAll(root: root); return
    }
    if ProcessInfo.processInfo.environment["HEY_BOSS_AUDIT_OPTIMISTIC"] == "1" { auditOptimisticNotifications(); return }
    if ProcessInfo.processInfo.environment["HEY_BOSS_AUDIT_ISSUES_SHORTCUT_ONLY"] == "1" { auditIssuesShortcut(); return }
    if ProcessInfo.processInfo.environment["HEY_BOSS_NATIVE_QUICK_ISSUE_PREVIEW"] == "1" {
        let prefs = UserDefaults(suiteName: "hey-boss-issue66-preview")!
        defer { prefs.removePersistentDomain(forName: "hey-boss-issue66-preview") }
        let ui = NativeQuickIssue(preferences: prefs)
        let shortcut = GlobalShortcut(key: kVK_ANSI_I, modifiers: cmdKey | controlKey | optionKey | shiftKey, signature: 0x48425149) { ui.open(cli: nil) }
        ui.open(cli: nil)
        withExtendedLifetime((ui, shortcut)) { app.run() }
        return
    }
    if ProcessInfo.processInfo.environment["HEY_BOSS_AUDIT_QUICK_ISSUE_ONLY"] == "1" { auditQuickIssue(); return }
    if ProcessInfo.processInfo.environment["HEY_BOSS_AUDIT_SECRET_ONLY"] == "1" { auditSecretInput(); return }
    if let appearance = ProcessInfo.processInfo.environment["HEY_BOSS_SECRET_VISUAL"] {
        // Isolated synthetic window for interactive testing; no daemon or store.
        let data = try! JSONSerialization.data(withJSONObject: ["command":"secret", "sync":true, "project":"Synthetic UI test", "title":"Connection credentials"])
        let request = try! JSONDecoder().decode(Request.self, from: data)
        let form = SecretForm(fields: ["LOGIN", "PASSWORD"], login: true, destination: "Synthetic child process · no credentials will be used", reply: true)
        let prompt = SecretPrompt(request: request, form: form) { outcome in
            switch outcome {
            case .replied(let text): print("Synthetic reply received: \(text)")
            case .submitted: print("Synthetic credentials received")
            case .cancelled: print("Synthetic request cancelled")
            case .expired: print("Synthetic request expired")
            }
            NSApp.stop(nil)
        }
        prompt.window.appearance = NSAppearance(named: appearance == "dark" ? .darkAqua : .aqua)
        // This test window contains synthetic inputs only; production remains excluded from capture.
        prompt.window.sharingType = .readOnly
        prompt.show()
        withExtendedLifetime(prompt) { app.run() }; return
    }
    if ProcessInfo.processInfo.environment["HEY_BOSS_AUDIT_SYNC_ONLY"] == "1" { auditFleetSync(); return }
    if ProcessInfo.processInfo.environment["HEY_BOSS_AUDIT_QUOTA_ONLY"] == "1" { auditSubscriptionQuota(); return }
    auditPromptClipboard()
    auditFleetSync()
    auditSubscriptionQuota()
    auditQuickIssue()
    auditArtifactEditor()
    auditArtifactLibrary()
    auditIssuesShortcut()
    auditSecretInput()
    auditHostPressure()
    auditNotificationReplay()
    auditPaging()
    if ProcessInfo.processInfo.environment["HEY_BOSS_PERFORMANCE"] == "1" { auditPerformance(); return }
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("hey-boss-test-\(UUID().uuidString)")
    try! FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try! FileManager.default.removeItem(at: root) }
    let store = try! Store(root.appendingPathComponent("history.db").path)
    let ui = Interface(present: false)
    store.show = { ui.add($0) }
    store.remove = { ui.remove($0) }
    store.removeMany = { ui.remove($0) }
    ui.onComplete = { store.complete($0, $1) }
    ui.onCompleteMany = { store.complete($0) }
    ui.onDismissMany = { store.dismiss($0) }
    ui.onPresented = { store.presented($0, $1) }
    func row(_ kind: String, _ project: String, _ options: [String]) -> Record {
        Record(taskID: UUID().uuidString, kind: kind, question: "# Report\n\n[Read more](https://example.com)\n[WIP](/Users/example/My%20Project/WIP.md)\n[Relative](README.md) [Anchor](#section) [Unsupported](javascript:alert)", project: project, title: "Build complete", description: "All checks passed", options: options, autoclose: nil, linkURL: nil, linkLabel: nil, createdAt: Date().timeIntervalSince1970, presentedAt: nil, expiresAt: nil, status: "pending", result: nil, origin: nil)
    }
    var sourceFixture = row("update", "Sources", [])
    precondition(sourceFixture.sourceLabel == "Source unavailable")
    sourceFixture.sourceHost = "This Mac"
    precondition(sourceFixture.isLocalSource && sourceFixture.sourceLabel == "This Mac")
    sourceFixture.sourceHost = "devbox\n"
    precondition(!sourceFixture.isLocalSource && sourceFixture.sourceLabel == "devbox")
    let restoredSource = try! JSONDecoder().decode(Record.self, from: JSONEncoder().encode(sourceFixture))
    precondition(restoredSource.sourceLabel == "devbox")
    let updates = (0..<3).map { _ in row("update", "Atlas", []) }
    var openedURLs: [URL] = []
    ui.openURL = { openedURLs.append($0) }
    for item in updates.prefix(2) { (try! store.database.save(item)); ui.add(item) }
    precondition(ui.projectGroups.isEmpty)
    (try! store.database.save(updates[2]))
    ui.add(updates[2])
    precondition(ui.projectGroups.count == 1)
    ui.expandedProjects.insert("Atlas")
    ui.layout()
    precondition(ui.cards.allSatisfy { !$0.view.isHidden })
    // AppKit glass containers settle their internal content geometry on the run loop.
    ui.stackContent.layoutSubtreeIfNeeded()
    RunLoop.main.run(until: Date().addingTimeInterval(0.1))
    let readButton = ui.cards[0].link!
    let readPoint = readButton.convert(NSPoint(x: readButton.bounds.midX, y: readButton.bounds.midY), to: ui.cards[0].view.superview)
    let readHit = ui.cards[0].view.hitTest(readPoint)
    print("Read update hit target: \(String(describing: readHit))")
    precondition(readHit === readButton, "Read update must receive actual mouse hit testing")
    let rootPoint = readButton.convert(NSPoint(x: readButton.bounds.midX, y: readButton.bounds.midY), to: ui.stackContent.superview)
    let rootHit = ui.stackContent.hitTest(rootPoint)
    print("Read update root hit target: \(String(describing: rootHit))")
    precondition(rootHit === readButton, "Notification container must route clicks to Read update")
    ui.cards[0].link!.performClick(nil)
    precondition((try! store.database.get(updates[0].taskID)).status == "ok")
    precondition(ui.cards.count == 2 && ui.projectGroups.isEmpty, "Two survivors must no longer be grouped")
    precondition(ui.previews.count == 1)
    let preview = ui.previews[updates[0].taskID]!
    waitForNativeReader(preview)
    var previewLinks: [URL] = []
    preview.text.textStorage!.enumerateAttribute(.link,in:NSRange(location:0,length:preview.text.textStorage!.length)) { value,_,_ in
        if let url = value as? URL, url.scheme != nil { previewLinks.append(url) }
    }
    precondition(previewLinks.count == 2)
    precondition(preview.text.string.contains("Relative Anchor Unsupported"))
    _ = preview.textView(preview.text,clickedOnLink:previewLinks[0],at:0)
    _ = preview.textView(preview.text,clickedOnLink:previewLinks[1],at:0)
    precondition(openedURLs == [URL(string: "https://example.com")!, URL(fileURLWithPath: "/Users/example/My Project/WIP.md")])
    for preview in ui.previews.values { preview.close() }
    for project in ["frontend-web", "frontend-api"] {
        let card = Card(row("alert", project, []), open: {}, openURL: { _ in }, complete: { _, _ in })
        card.configure(grouped: false)
        let required = (card.projectLabel.stringValue as NSString).size(withAttributes: [.font: card.projectLabel.font!]).width
        precondition(card.projectLabel.frame.width >= required)
        precondition(card.header.frame.minX > card.projectLabel.frame.maxX && card.header.frame.width > 60)
    }
    let other = row("alert", "Orion", [])
    (try! store.database.save(other))
    ui.add(other)
    store.complete(Array(updates.dropFirst()).map(\.taskID))
    precondition(ui.cards.count == 1 && ui.cards[0].row.project == "Orion")
    precondition((try! store.database.get(other.taskID)).status == "pending")
    let prompt = row("prompt", "Atlas", [])
    let choice = row("approval", "Atlas", ["PDF", "Markdown"])
    for item in [prompt, choice] { (try! store.database.save(item)); ui.add(item) }
    precondition(ui.field != nil && ui.current!.taskID == prompt.taskID)
    ui.answer("Résumé α")
    precondition(ui.current!.taskID == choice.taskID)
    ui.answer("Markdown")
    precondition(ui.current == nil && ui.question.contentView == nil)
    let reopened = try! Database(root.appendingPathComponent("history.db").path)
    precondition((try! reopened.get(prompt.taskID)).result == "Résumé α")
    precondition((try! reopened.get(choice.taskID)).result == "Markdown")
    precondition((try! reopened.pending()).map(\.taskID) == [other.taskID])
    let attributed = markdown("[Read more](https://example.com)", size: 14, color: .labelColor)
    var links = 0
    attributed.enumerateAttribute(.link, in: NSRange(location: 0, length: attributed.length)) { value, _, _ in if value != nil { links += 1 } }
    precondition(links == 1)
    precondition(markdownLinkURL(URL(string: "file:///tmp/report.md")!)!.isFileURL)
    precondition(markdownLinkURL(URL(string: "//example.com/report")!) == nil)
    auditAppearance(root: root, sample: updates[0])
    auditDismissalAnimation(sample: updates[0])
    auditCloseAll(root: root)
    auditInbox(root: root, sample: updates[0])
    auditWebInbox(root:root)
    auditConnectionSettings()
    auditResilience(root: root)
    auditDesktopActions()
    auditScannerOutput(root: root)
    auditSocketDeadlines()
    auditOverviewExpansionPersistence()
    _ = auditAgentOverview()
    auditNativeMarkdownReader(sample: updates[0])
    auditDocumentComments(root: root, sample: updates[0])
    auditReviewImage(sample: updates[0])
    auditImageNotifications()
    auditCommentComposer(root: root)
    auditMultilineSourceComment(root: root)
    auditOptimisticNotifications()
    auditNotificationClicks()
    print("Passed: grouping threshold, CTA dismissal, preview with local/web/unsupported links, project isolation, queued questions, Unicode answers, durable history, Markdown links")
}


func auditIssuesShortcut() {
    let overview = AgentsOverview(present: false, cli: nil)
    var urls: [URL] = []
    overview.issuesLauncher.probe = { $0(true) }
    overview.issuesLauncher.openURL = { urls.append($0); return true }
    precondition(!overview.issuesMenuItem.menu!.items.contains { $0.title.contains("Mindmap") })
    let item = overview.issuesMenuItem
    precondition(item.keyEquivalent == "o" && item.keyEquivalentModifierMask == [.command, .control, .option, .shift])
    precondition(NSApp.sendAction(item.action!, to: item.target, from: item))
    precondition(urls.count == 1 && urls[0].absoluteString == "http://hey-boss.test/#view=issues", "Issues opens the normal list without imposing filters")
    let shortcut = GlobalShortcut(key: kVK_ANSI_O, modifiers: cmdKey | controlKey | optionKey | shiftKey, signature: 0x4842494F) { overview.showIssues() }
    withExtendedLifetime(shortcut) {
        var event: EventRef?
        precondition(CreateEvent(nil, OSType(kEventClassKeyboard), UInt32(kEventHotKeyPressed), GetCurrentEventTime(), 0, &event) == noErr)
        defer { ReleaseEvent(event) }
        for (signature, id, expected) in [(UInt32(0x4842494F), UInt32(1), 2), (UInt32(0x4842494F), UInt32(2), 2), (UInt32(0x48425149), UInt32(1), 2)] {
            var identity = EventHotKeyID(signature: signature, id: id)
            precondition(SetEventParameter(event, EventParamName(kEventParamDirectObject), EventParamType(typeEventHotKeyID), MemoryLayout<EventHotKeyID>.size, &identity) == noErr)
            _ = SendEventToEventTarget(event, GetApplicationEventTarget())
            precondition(urls.count == expected, "Only the Issues hotkey opens the browser")
            precondition(urls.last?.absoluteString == "http://hey-boss.test/#view=issues", "The global shortcut uses the same unfiltered destination as the menu")
        }
    }
    var failures: [String] = []
    overview.issuesLauncher.probe = { $0(false) }
    overview.issuesLauncher.report = { failures.append($0) }
    overview.showIssues()
    precondition(failures.count == 1 && !overview.issuesLauncher.launching && urls.count == 2)
    let launcher = IssuesLauncher()
    var starts = 0, probes = 0
    launcher.start = { _ in starts += 1 }
    launcher.openURL = { urls.append($0); return true }
    launcher.probe = { probes += 1; $0(probes > 1) }
    launcher.open(cli: "/usr/bin/true")
    precondition(starts == 1 && urls.count == 3 && !launcher.launching, "Start the missing service before opening the browser")
    var ready: ((Bool) -> Void)?
    launcher.probe = { ready = $0 }
    launcher.open(cli: nil); launcher.open(cli: nil)
    ready?(true)
    precondition(starts == 1 && urls.count == 4 && !launcher.launching, "Repeated shortcut activation must reuse the service")
    launcher.report = { failures.append($0) }
    launcher.probe = { $0(true) }
    launcher.openURL = { _ in false }
    launcher.open(cli: nil)
    precondition(failures.count == 2 && failures.last!.contains("http://hey-boss.test/"))
    print("Passed: Issues menu shortcut, global callback, browser destination, unrelated hotkeys, cold start, repeated activation and error recovery")
}

func auditQuickIssue() {
    let overview = AgentsOverview(present: false, cli: nil)
    overview.quickIssue.runner = { _, completion in completion(.success(Data("{\"projects\":[]}".utf8))) }
    overview.showQuickIssue()
    precondition(overview.quickIssue.ready)
    let item = overview.statusMenu.items.first { $0.action == #selector(AgentsOverview.showQuickIssue) }!
    precondition(item.keyEquivalent == "i" && item.keyEquivalentModifierMask == [.command, .control, .option, .shift])
    precondition(NSApp.sendAction(item.action!, to: item.target, from: item))
    auditQuickIssueMedia()
    auditNativeQuickIssue()
    auditQuickIssueController()
    if ProcessInfo.processInfo.environment["HEY_BOSS_QUICK_ISSUE_INTEGRATION"] == "1" { auditQuickIssueMediaIntegration() }
    var calls = 0
    let shortcut = GlobalShortcut(key: kVK_ANSI_I, modifiers: cmdKey | controlKey | optionKey | shiftKey, signature: 0x48425149) { calls += 1 }
    withExtendedLifetime(shortcut) {
        var event: EventRef?
        precondition(CreateEvent(nil, OSType(kEventClassKeyboard), UInt32(kEventHotKeyPressed), GetCurrentEventTime(), 0, &event) == noErr)
        defer { ReleaseEvent(event) }
        var identity = EventHotKeyID(signature: 0x48425149, id: 1)
        precondition(SetEventParameter(event, EventParamName(kEventParamDirectObject), EventParamType(typeEventHotKeyID), MemoryLayout<EventHotKeyID>.size, &identity) == noErr)
        precondition(SendEventToEventTarget(event, GetApplicationEventTarget()) == noErr && calls == 1)
        identity.id = 2
        precondition(SetEventParameter(event, EventParamName(kEventParamDirectObject), EventParamType(typeEventHotKeyID), MemoryLayout<EventHotKeyID>.size, &identity) == noErr)
        _ = SendEventToEventTarget(event, GetApplicationEventTarget())
        precondition(calls == 1, "Other hotkeys must not open quick add")
    }
    print("Passed: quick-add menu, launch destination, global shortcut callback and unrelated hotkeys")
}

func auditNativeQuickIssue() {
    let projects = [QuickIssueProject(id: "github.com/kamilio/hey-boss", name: "hey-boss"), QuickIssueProject(id: "github.com/poe-platform/poe-code", name: "poe-code"), QuickIssueProject(id: "named:Design Team", name: "Design Team"), QuickIssueProject(id: "named:café", name: "café")]
    for (text, expected, destination) in [
        ("Fix reconnect", "Fix reconnect", 0), ("Fix @POE-CODE reconnect", "Fix reconnect", 1),
        ("@github.com/poe-platform/poe-code Fix", "Fix", 1), ("Fix @\"Design Team\" reconnect", "Fix reconnect", 2),
        ("Fix @'Design Team' reconnect", "Fix reconnect", 2), ("Fix @café reconnect", "Fix reconnect", 3),
        ("Email boss@poe-code.com", "Email boss@poe-code.com", 0), ("Document \\@poe-code syntax", "Document @poe-code syntax", 0),
        ("Fix @poe-code. Now", "Fix . Now", 1), ("Fix (@poe-code), reconnect", "Fix (), reconnect", 1),
        ("Fix @poe-code and @poe-code", "Fix and", 1)
    ] {
        let value = try! QuickIssueText.parse(text, projects: projects, current: projects[0])
        precondition(value.title == expected && value.project == projects[destination], text)
    }
    for text in ["@missing Fix", "@poe-code-extra Fix", "@poe-code @hey-boss Fix", "@\"Design Team Fix", "@ Fix", "@poe-code", "   ", "Fix @'Design Team'x"] {
        precondition((try? QuickIssueText.parse(text, projects: projects, current: projects[0])) == nil, text)
    }
    let duplicates = projects + [QuickIssueProject(id: "named:other", name: "poe-code")]
    precondition((try? QuickIssueText.parse("Fix @poe-code", projects: duplicates, current: projects[0])) == nil)
    precondition(QuickIssueText.completion(projects[1], projects: duplicates) == "@github.com/poe-platform/poe-code")
    precondition(QuickIssueText.suggestions(projects, query: "PO") == [projects[1]])
    precondition(QuickIssueText.suggestions(projects, query: "cafe\u{301}") == [projects[3]])
    precondition((try? QuickIssueText.parse("Fix", projects: projects, current: nil)) == nil)
    let longTitle = String(repeating: "é", count: 513)
    precondition(try! QuickIssueText.parse(longTitle, projects: projects, current: projects[0]).title == longTitle, "Pass all text to the Rust title splitter")
    let multiline = try! QuickIssueText.parse("Fix reconnect @poe-code\n\nSteps:\n  - Sleep the Mac\n  - Wake it 🦀", projects: projects, current: projects[0])
    precondition(multiline.title == "Fix reconnect", "The first line is the title; later lines must not be flattened into it")
    precondition(multiline.body == "Steps:\n  - Sleep the Mac\n  - Wake it 🦀" && multiline.project == projects[1])
    let windowsPaste = try! QuickIssueText.parse("Title\r\n\r\nParagraph\r\n\r\n    code", projects: projects, current: projects[0])
    precondition(windowsPaste.title == "Title" && windowsPaste.body == "Paragraph\n\n    code", "Pasted paragraphs and code indentation survive")
    let suite = "hey-boss-native-quick-issue-\(UUID().uuidString)"; let prefs = UserDefaults(suiteName: suite)!
    defer { prefs.removePersistentDomain(forName: suite) }
    let ui = NativeQuickIssue(present: false, preferences: prefs)
    var requests: [[String]] = []; var reply: ((Result<Data, Error>) -> Void)?
    let bootstrap = try! JSONEncoder().encode(["projects": projects])
    ui.runner = { args, completion in
        requests.append(args)
        if args.first == "projects" { completion(.success(bootstrap)) } else { reply = completion }
    }
    ui.open(cli: nil); precondition(ui.ready && ui.current == nil)
    precondition(ui.window.collectionBehavior.contains(.canJoinAllSpaces), "Quick Add must also be visible over the active full-screen app")
    precondition(ui.canvas.bounds.width == ui.window.frame.width && ui.canvas.bounds.height == ui.window.frame.height, "Glass content must fill the quick-add panel")
    ui.current = projects[1]; ui.input.string = "Title"; ui.changed()
    precondition(ui.mediaHint.stringValue == "⌘V Attach image", "Only the attachment hint belongs below the editor")
    let destination = ui.context.attributedStringValue
    let projectRange = (destination.string as NSString).range(of: projects[1].name)
    let destinationFont = destination.attribute(.font, at: projectRange.location, effectiveRange: nil) as! NSFont
    precondition(NSFontManager.shared.traits(of: destinationFont).contains(.boldFontMask), "Emphasize the destination project")
    precondition(ui.bottom.frame.height == ui.submit.frame.height && ui.bottom.bezelStyle == ui.submit.bezelStyle, "Footer actions share one native button style")
    let actionFrames = [ui.bottom.frame, ui.submit.frame]
    func commandHeld(_ held: Bool) {
        let event = NSEvent.keyEvent(with: .flagsChanged, location: .zero, modifierFlags: held ? .command : [], timestamp: 0, windowNumber: ui.window.windowNumber, context: nil, characters: "", charactersIgnoringModifiers: "", isARepeat: false, keyCode: 55)!
        ui.window.sendEvent(event)
    }
    commandHeld(true)
    precondition(ui.submit.title == "Create  ⌘↵" && ui.bottom.title == "Add to bottom  ⌘⇧B", "Holding Command reveals each shortcut on its button")
    precondition([ui.bottom.frame, ui.submit.frame] == actionFrames, "Shortcut disclosure must not shift actions")
    commandHeld(false)
    precondition(ui.submit.title == "Create" && ui.bottom.title == "Add to bottom", "Releasing Command hides shortcuts")
    ui.bottom.performClick(nil)
    precondition(ui.bottom.state == .on && ui.bottom.title == "✓ Add to bottom", "The queue toggle visibly confirms its selected state")
    let toggle = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [.command, .shift], timestamp: 0, windowNumber: ui.window.windowNumber, context: nil, characters: "B", charactersIgnoringModifiers: "b", isARepeat: false, keyCode: 11)!
    ui.window.sendEvent(toggle)
    precondition(ui.bottom.state == .off, "The displayed queue shortcut toggles the same control")
    commandHeld(true); ui.windowDidResignKey(Notification(name: NSWindow.didResignKeyNotification))
    precondition(!ui.bottom.showsShortcut && !ui.submit.showsShortcut, "Losing focus clears held-key hints")
    let compactHeight = ui.window.frame.height
    let originalTop = ui.window.frame.maxY
    ui.window.makeFirstResponder(ui.input)
    ui.input.setSelectedRange(NSRange(location: 5, length: 0))
    precondition(!ui.textView(ui.input, doCommandBy: #selector(NSResponder.insertNewline(_:))), "Enter is native newline editing")
    ui.input.insertNewline(nil)
    precondition(ui.input.string == "Title\n" && requests.count == 1, "Return must add a newline without creating an issue")
    precondition(ui.window.frame.height > compactHeight && ui.window.frame.maxY == originalTop, "New lines expand downward, including the trailing blank line")
    ui.input.insertText("Details 🦀\n\n  - Keep indentation", replacementRange: ui.input.selectedRange())
    ui.create()
    let multilineRequest = requests.last!
    precondition(multilineRequest[multilineRequest.firstIndex(of: "--title")! + 1] == "Title")
    precondition(multilineRequest[multilineRequest.firstIndex(of: "--body")! + 1] == "Details 🦀\n\n  - Keep indentation")
    reply?(.failure(StorageError(description: "Disconnected")))
    ui.create(); precondition(requests.last == multilineRequest, "Multiline retries preserve text and request identity")
    reply?(.failure(StorageError(description: "Disconnected")))
    let draft = ui.input.string
    ui.dismiss(); ui.open(cli: nil)
    precondition(ui.input.string == draft, "Dismissal preserves the entire multiline draft")
    ui.current = projects[1]
    ui.input.string = String(repeating: "Wrapped content 🦀 ", count: 150); ui.changed()
    precondition(ui.inputScroll.frame.height <= 240 && ui.input.frame.height > ui.inputScroll.frame.height, "Large drafts scroll within a bounded editor")
    ui.input.setSelectedRange(NSRange(location: ui.input.string.utf16.count, length: 0))
    ui.input.scrollRangeToVisible(ui.input.selectedRange())
    precondition(ui.inputScroll.contentView.bounds.minY > 0, "The end of a long draft remains reachable")
    ui.input.string = "Short"; ui.changed()
    precondition(ui.window.frame.height == compactHeight && ui.inputScroll.contentView.bounds.minY == 0, "Deleting content restores the compact layout: \(ui.window.frame.height) / \(compactHeight), scroll \(ui.inputScroll.contentView.bounds)")
    ui.input.string = "Heading\nDetails @po"; ui.input.setSelectedRange(NSRange(location: ui.input.string.utf16.count, length: 0)); ui.changed()
    precondition(ui.matches == [projects[1]], "Project completion works on subsequent lines")
    precondition(ui.textView(ui.input, doCommandBy: #selector(NSResponder.insertNewline(_:))))
    precondition(ui.input.string == "Heading\nDetails @poe-code ", "Selecting a project preserves line breaks")
    requests = [requests[0]]; ui.current = nil
    ui.input.string = longTitle + " @poe-code"; ui.changed()
    precondition(ui.submit.isEnabled && !ui.overflowNote.isHidden && ui.error.stringValue.isEmpty)
    ui.create()
    let longRequest = requests.last!
    precondition(longRequest[longRequest.firstIndex(of: "--title")! + 1] == longTitle, "Do not truncate text before sending it to the CLI")
    reply?(.failure(StorageError(description: "Disconnected")))
    ui.create(); precondition(requests.last == longRequest, "Long-title retry must preserve request identity")
    reply?(.failure(StorageError(description: "Disconnected")))
    requests.removeLast(2)
    ui.input.string = "Fix @poe-code reconnect"; ui.changed()
    precondition(ui.overflowNote.isHidden, "Shortening the title hides the note")
    precondition(ui.window.makeFirstResponder(ui.input))
    let editor = ui.input
    editor.setSelectedRange(NSRange(location: 13, length: 0)); ui.updatePicker()
    precondition(ui.matches == [projects[1]], "Test Command+Enter while project suggestions and the field editor are active")
    let repeatedReturn = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: .command, timestamp: 0, windowNumber: ui.window.windowNumber, context: nil, characters: "\r", charactersIgnoringModifiers: "\r", isARepeat: true, keyCode: 36)!
    precondition(ui.window.performKeyEquivalent(with: repeatedReturn) && requests.count == 1, "Held Command+Enter must not submit")
    let commandReturn = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: .command, timestamp: 0, windowNumber: ui.window.windowNumber, context: nil, characters: "\r", charactersIgnoringModifiers: "\r", isARepeat: false, keyCode: 36)!
    editor.setMarkedText("語", selectedRange: NSRange(location: 1, length: 0), replacementRange: NSRange(location: NSNotFound, length: 0))
    precondition(editor.hasMarkedText())
    ui.window.sendEvent(commandReturn)
    precondition(requests.count == 1, "Command+Enter must not submit during input-method composition")
    editor.unmarkText(); ui.input.string = "Fix @poe-code reconnect"
    editor.setSelectedRange(NSRange(location: 13, length: 0)); ui.changed()
    ui.window.sendEvent(commandReturn)
    precondition(ui.saving && !ui.input.isEditable && !ui.closeButton.isEnabled && !ui.bottom.isEnabled)
    precondition(ui.submit.title == "Creating…" && !ui.progress.isHidden)
    precondition(ui.window.contentView is Surface && !ui.window.isOpaque && ui.window.backgroundColor == .clear, "Use the clipped Liquid Glass surface")
    let firstRequest = requests.last!; precondition(firstRequest.contains("--at-top") && firstRequest.contains("human:boss") && firstRequest.contains(projects[1].name))
    ui.create(); precondition(requests.count == 2, "Duplicate Enter while saving")
    precondition(ui.window.performKeyEquivalent(with: commandReturn) && requests.count == 2, "Duplicate Command+Enter while saving")
    ui.dismiss(); precondition(ui.saving, "Cannot close an in-flight mutation")
    reply?(.failure(StorageError(description: "Disconnected")))
    precondition(!ui.saving && ui.input.string == "Fix @poe-code reconnect" && ui.error.stringValue == "Disconnected")
    precondition(ui.submit.title == "Create" && ui.context.stringValue == "Your text is kept", "Failure restores editing and reassures that text is retained")
    let keypadReturn = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: .command, timestamp: 0, windowNumber: ui.window.windowNumber, context: nil, characters: "\u{3}", charactersIgnoringModifiers: "\u{3}", isARepeat: false, keyCode: 76)!
    precondition(ui.window.performKeyEquivalent(with: keypadReturn), "Command+keypad Enter submits too")
    precondition(requests.last == firstRequest, "Retry reuses the mutation ID")
    reply?(.success(Data("{\"issue\":{\"number\":7}}".utf8)))
    precondition(ui.input.string.isEmpty && ui.pending == nil && ui.current == projects[1] && ui.bottom.state == .off)
    precondition(firstRequest[firstRequest.firstIndex(of: "--project")! + 1] == projects[1].name)
    precondition(prefs.string(forKey: "quickIssueProject") == projects[1].id && ui.context.stringValue.contains("#7"))
    precondition(ui.succeeded && ui.input.isHidden && !ui.confirmation.isHidden && ui.submit.isHidden && ui.bottom.isHidden)
    precondition(ui.window.performKeyEquivalent(with: commandReturn) && requests.count == 3, "Success cannot resubmit")
    ui.input.string = "Preserved draft"; ui.bottom.state = .on; ui.dismiss(); ui.open(cli: nil)
    precondition(ui.input.string == "Preserved draft" && ui.bottom.state == .on && ui.current == projects[1])
    ui.create(); precondition(!requests.last!.contains("--at-top"))
    reply?(.failure(StorageError(description: "Retry later")))
    let previous = requests.last!; ui.input.string = "Edited draft"; ui.changed(); ui.create()
    precondition(requests.last!.last != previous.last, "Changed draft gets a fresh request ID")
    reply?(.success(Data("{\"ok\":true}".utf8)))
    precondition(ui.error.stringValue.contains("confirm") && ui.input.string == "Edited draft", "Malformed response preserves draft and request ID")
    ui.input.string = ""; ui.error.stringValue = ""; ui.changed()
    // Render real AppKit controls, not a mock. Screenshots are opt-in and the
    // caller owns cleanup; normal audits leave no visual artifacts behind.
    let renders = ProcessInfo.processInfo.environment["HEY_BOSS_QUICK_ISSUE_RENDERS"]
    if let output = renders ?? ProcessInfo.processInfo.environment["HEY_BOSS_QUICK_ISSUE_SCREENSHOTS"] {
        try! FileManager.default.createDirectory(atPath: output, withIntermediateDirectories: true)
        // Other running apps may take focus during capture; keep this synthetic
        // audit window visible rather than applying production blur dismissal.
        ui.window.delegate = nil
        if renders != nil {
            // Render our own native controls without reading the desktop. Glass
            // needs the window server, so use a plain native surface for this audit.
            ui.canvas.removeFromSuperview(); ui.window.contentView = ui.canvas
            ui.canvas.wantsLayer = true
        }
        ui.window.makeKeyAndOrderFront(nil)
        for dark in [false, true] {
            ui.window.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
            ui.window.appearance?.performAsCurrentDrawingAppearance {
                ui.canvas.layer?.backgroundColor = NSColor.windowBackgroundColor.cgColor
            }
            for state in ["empty", "empty-command", "command", "selected-command", "loading", "projects", "error", "long", "images", "image-error", "saving", "saving-command", "success", "compact", "compact-command", "multiline", "multiline-projects", "multiline-images", "multiline-compact", "scrolling"] {
                ui.images = []; ui.rebuildImages()
                ui.window.setContentSize(NSSize(width: state.contains("compact") ? 520 : 680, height: ui.window.frame.height))
                ui.error.stringValue = ""; ui.overflowNote.stringValue = ""; ui.mention = nil; ui.matches = []; ui.current = projects[1]; ui.showDestination(projects[1])
                ui.showShortcuts(state.contains("command")); ui.bottom.state = state == "selected-command" ? .on : .off
                ui.saving = state.hasPrefix("saving"); ui.succeeded = state == "success"; ui.ready = state != "loading"
                ui.input.string = state.hasPrefix("empty") ? "" : "Fix reconnect @po"
                if state == "loading" { ui.input.string = ""; ui.context.stringValue = "Loading projects…" }
                if state.hasPrefix("saving") { ui.input.string = "Fix reconnect"; ui.context.stringValue = "Creating in poe-code…" }
                if state == "success" { ui.input.string = ""; ui.context.stringValue = "Created #7 in poe-code" }
                if state == "projects" { ui.mention = QuickIssueText.mentions(ui.input.string).first; ui.matches = projects; ui.table.reloadData(); ui.table.selectRowIndexes(IndexSet(integer: 1), byExtendingSelection: false) }
                if state == "error" { ui.error.stringValue = "Unknown project @missing. Use a known name or full project ID."; ui.input.string = "Fix reconnect @missing" }
                if state == "long" { ui.input.string = String(repeating: "Very long issue title ", count: 30); ui.changed() }
                if ["images", "image-error", "saving", "compact"].contains(state) {
                    let image = NSImage(size: NSSize(width: 240, height: 120), flipped: false) { rect in
                        NSColor.systemIndigo.setFill(); rect.fill()
                        NSColor.systemTeal.setFill(); NSBezierPath(roundedRect: rect.insetBy(dx: 30, dy: 25), xRadius: 12, yRadius: 12).fill()
                        return true
                    }
                    ui.images = (1...5).map { QuickIssueImage(name: "Screenshot \($0).png", data: Data(), thumbnail: image) }; ui.rebuildImages()
                    ui.input.string = "Fix the screenshot preview @poe-code"
                }
                if state.hasPrefix("multiline") {
                    ui.input.string = "Fix reconnect after sleep\n\nSteps to reproduce:\n  - Sleep the Mac\n  - Wake and reconnect 🦀"
                    if state == "multiline-images" {
                        let image = NSImage(size: NSSize(width: 240, height: 120), flipped: false) { rect in NSColor.systemTeal.setFill(); rect.fill(); return true }
                        ui.images = [QuickIssueImage(name: "Reconnect.png", data: Data(), thumbnail: image)]; ui.rebuildImages()
                    }
                    if state == "multiline-projects" { ui.input.string += "\n@po"; ui.mention = QuickIssueText.mentions(ui.input.string).last; ui.matches = projects; ui.table.reloadData() }
                }
                if state == "scrolling" { ui.input.string = "Long draft\n" + String(repeating: "Paragraph with preserved indentation.\n", count: 40) }
                if state == "image-error" { ui.fail("Project is unavailable. Nothing was created. You can edit and try again.") }

                ui.updateEnabled(); ui.layout(); ui.window.contentView!.layoutSubtreeIfNeeded()
                if !ui.succeeded { precondition(ui.context.frame.maxX <= ui.bottom.frame.minX && ui.bottom.frame.maxX < ui.submit.frame.minX, "Destination and buttons stay separated even at compact widths") }
                if !ui.submit.isEnabled { precondition(ui.submit.bezelColor == nil, "Disabled Create uses a neutral native surface") }
                if !ui.succeeded { precondition(ui.inputScroll.frame.maxY <= ui.canvas.bounds.height && ui.inputScroll.frame.minY > ui.mediaHint.frame.maxY, "Editor and hint never overlap") }
                if !ui.picker.isHidden { precondition(ui.inputScroll.frame.minY > ui.heading.frame.maxY && ui.picker.frame.minY > ui.hint.frame.maxY) }
                precondition(ui.window.frame.height <= (ui.window.screen?.visibleFrame.height ?? 900) - 24, "Expanded content stays within the display")
                for row in ui.matches.indices { _ = ui.table.view(atColumn: 0, row: row, makeIfNecessary: true) }
                ui.window.displayIfNeeded()
                RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.05))
                let path = URL(fileURLWithPath: output).appendingPathComponent("\(dark ? "dark" : "light")-\(state).png")
                // Capture the actual window: cacheDisplay omits the controls
                // hosted inside NSGlassEffectView and disrupts its backing view.
                if renders != nil {
                    let bitmap = ui.canvas.bitmapImageRepForCachingDisplay(in: ui.canvas.bounds)!
                    ui.canvas.cacheDisplay(in: ui.canvas.bounds, to: bitmap)
                    try! bitmap.representation(using: .png, properties: [:])!.write(to: path)
                } else {
                    let capture = Process(); capture.executableURL = URL(fileURLWithPath: "/usr/sbin/screencapture")
                    capture.arguments = ["-x", "-o", "-l", String(ui.window.windowNumber), path.path]
                    try! capture.run(); capture.waitUntilExit()
                    precondition(capture.terminationStatus == 0, "Window screenshots require Screen Recording access")
                }
                let bitmap = NSBitmapImageRep(data: try! Data(contentsOf: path))!
                for (x, y) in renders != nil ? [] : [(0, 0), (bitmap.pixelsWide - 1, 0), (0, bitmap.pixelsHigh - 1), (bitmap.pixelsWide - 1, bitmap.pixelsHigh - 1)] {
                    precondition(bitmap.colorAt(x: x, y: y)!.alphaComponent == 0, "Panel corners must remain transparent")
                }
            }
        }
    }
    ui.window.close()
    print("Passed: native quick-add parsing, Unicode, project matching, Boss identity, queue placement, in-flight guard, draft retention and idempotent retry")
}

final class QuickIssuePasteAuditText: NSTextView {
    var pasteCalls = 0
    override func paste(_ sender: Any?) { pasteCalls += 1 }
}

func auditQuickIssueMedia() {
    let suite = "hey-boss-media-\(UUID().uuidString)"
    let prefs = UserDefaults(suiteName: suite)!
    defer { prefs.removePersistentDomain(forName: suite) }
    let ui = NativeQuickIssue(present: false, preferences: prefs)
    ui.ready = true; ui.current = QuickIssueProject(id: "named:Media", name: "Media")
    ui.projects = [ui.current!]; ui.input.string = "Fix screenshot"; ui.changed()
    let mediaButtons = ui.canvas.subviews.compactMap { $0 as? NSButton }
    precondition(!mediaButtons.contains { ["Dictate", "Paste image"].contains($0.title) }, "Quick Add keeps screenshot paste on the keyboard without media buttons")
    precondition(ui.mediaHint.frame.minX == ui.context.frame.minX, "The paste hint aligns with the footer destination")
    precondition(ui.window.frame.height == 166, "The keyboard hint uses a compact row")
    let image = NSImage(size: NSSize(width: 240, height: 120), flipped: false) { rect in
        NSColor.systemBlue.setFill(); rect.fill(); return true
    }
    let board = NSPasteboard.withUniqueName()
    defer { board.releaseGlobally() }
    board.writeObjects([image])
    // Exercise the actual shortcut without touching the user's clipboard.
    ui.window.pasteImage = { ui.pasteImages(board) }
    let paste = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: .command, timestamp: 0, windowNumber: ui.window.windowNumber, context: nil, characters: "v", charactersIgnoringModifiers: "v", isARepeat: false, keyCode: 9)!
    ui.window.makeFirstResponder(ui.bottom)
    precondition(ui.window.performKeyEquivalent(with: paste) && ui.images.count == 1, "Command-V attaches with button focus too")
    precondition(ui.input.string == "Fix screenshot", "Image paste preserves the title")
    ui.window.makeFirstResponder(ui.input)
    ui.window.sendEvent(paste)
    precondition(ui.images.count == 2, "Command-V reaches images through the field editor")
    let repeatPaste = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: .command, timestamp: 0, windowNumber: ui.window.windowNumber, context: nil, characters: "v", charactersIgnoringModifiers: "v", isARepeat: true, keyCode: 9)!
    ui.window.sendEvent(repeatPaste)
    precondition(ui.images.count == 2, "Holding Command-V must not duplicate attachments")
    let fallback = QuickIssuePasteAuditText(frame: .zero)
    ui.canvas.addSubview(fallback); ui.window.makeFirstResponder(fallback)
    board.clearContents(); board.setString("ordinary text", forType: .string)
    ui.window.sendEvent(paste)
    precondition(fallback.pasteCalls == 1, "Text-only paste reaches the native editor")
    ui.window.makeFirstResponder(ui.input); fallback.removeFromSuperview()
    board.clearContents(); board.writeObjects([image])
    ui.images = []; ui.rebuildImages()
    precondition(ui.pasteImages(board) && ui.images.count == 1)
    precondition(ui.images[0].name.hasSuffix(".png"), "Clipboard TIFF is normalized for web preview")
    ui.dismiss(); precondition(ui.images.count == 1, "Dismissal retains pasted images")
    var calls: [[String]] = []; var reply: ((Result<Data, Error>) -> Void)?
    ui.runner = { args, completion in calls.append(args); reply = completion }
    ui.create(); precondition(!calls.last!.contains("--draft"), "Image tasks must never be silently converted to drafts")
    precondition(calls.last!.filter { $0 == "--attachment" }.count == 1)
    let rejected = calls.last!
    let rejectedFile = rejected[rejected.firstIndex(of: "--attachment")! + 1]
    reply?(.failure(QuickIssueRequestError(message: "Project is unavailable.", rejected: true)))
    precondition(ui.input.isEditable && ui.bottom.isEnabled, "Rejected saves restore editing")
    precondition(ui.mediaSubmission == nil && ui.images.count == 1 && ui.input.string == "Fix screenshot")
    precondition(ui.error.stringValue.contains("Nothing was created") && !ui.context.stringValue.contains("Draft"))
    precondition(!FileManager.default.fileExists(atPath: rejectedFile))
    ui.input.string = "Fixed screenshot"; ui.changed(); ui.create()
    let save = calls.last!
    let file = save[save.firstIndex(of: "--attachment")! + 1]
    ui.window.sendEvent(paste)
    precondition(ui.images.count == 1, "Cannot add images during submission")
    reply?(.failure(StorageError(description: "Response lost")))
    precondition(!ui.saving && !ui.input.isEditable && ui.images.count == 1 && ui.submit.title == "Retry")
    precondition(!ui.pasteImages(board), "An uncertain submission stays immutable")
    ui.dismiss(); precondition(ui.images.count == 1 && ui.mediaSubmission != nil, "Closing preserves retry state")
    ui.create(); precondition(calls.last! == save, "Retry saves the exact same task and images without duplication")
    reply?(.success(Data("{\"issue\":{\"number\":42}}".utf8)))
    precondition(ui.succeeded && ui.images.isEmpty && ui.mediaSubmission == nil)
    precondition(!FileManager.default.fileExists(atPath: file), "Upload staging files are removed")
    precondition(calls.allSatisfy { $0.first != "undraft" && $0.first != "attachment" }, "No draft or partial upload steps")

    ui.succeeded = false; ui.input.string = "Fix screenshot"; ui.changed()

    board.clearContents(); board.setString("ordinary text", forType: .string)
    precondition(!ui.pasteImages(board), "Plain text keeps normal paste behavior")
    board.clearContents(); board.setData(Data("broken".utf8), forType: .png)
    precondition(ui.pasteImages(board) && ui.images.isEmpty && !ui.error.stringValue.isEmpty)
    board.clearContents(); board.setData(Data(repeating: 0, count: 10 * 1024 * 1024 + 1), forType: .png)
    precondition(ui.pasteImages(board) && ui.images.isEmpty && ui.error.stringValue.contains("10 MiB"))
    let files = FileManager.default.temporaryDirectory.appendingPathComponent("hb-clipboard-files-" + UUID().uuidString)
    try! FileManager.default.createDirectory(at: files, withIntermediateDirectories: false)
    defer { try? FileManager.default.removeItem(at: files) }
    let png = try! ArtifactImageInput(url: nil, bytes: image.tiffRepresentation!, name: "Screenshot.tiff").contents()
    let first = files.appendingPathComponent("Screen one.png"), second = files.appendingPathComponent("Screen two.png")
    try! png.data.write(to: first); try! png.data.write(to: second)
    board.clearContents(); board.writeObjects([first as NSURL, second as NSURL])
    precondition(ui.pasteImages(board) && ui.images.map(\.name) == ["Screen one.png", "Screen two.png"], "Copied Finder images retain filenames and order")
    precondition(ui.images.allSatisfy { $0.data == png.data }, "Image contents survive paste")
    ui.images = []; ui.rebuildImages()
    board.clearContents(); board.writeObjects([image])
    for _ in 0..<8 { precondition(ui.pasteImages(board)) }
    precondition(ui.images.count == 8)
    precondition(ui.pasteImages(board) && ui.images.count == 8 && !ui.error.stringValue.isEmpty)
    let remove = ui.imageCanvas.subviews.compactMap { $0 as? NSButton }.first!
    ui.removeImage(remove); precondition(ui.images.count == 7)
    board.clearContents(); board.writeObjects([first as NSURL, second as NSURL])
    precondition(ui.pasteImages(board) && ui.images.count == 7, "An over-limit batch is rejected without partially adding files")
    while !ui.images.isEmpty {
        ui.removeImage(ui.imageCanvas.subviews.compactMap { $0 as? NSButton }.first!)
    }
    precondition(ui.imageStrip.isHidden && ui.window.frame.height == 166, "Removing all images collapses the preview strip")
    ui.window.pasteImage = nil
    ui.window.close()
    print("Passed: native pasted images, atomic creation, editable rejection, safe retries, cleanup and keyboard-only media controls")

}

func auditQuickIssueMediaIntegration() {
    let database = ProcessInfo.processInfo.environment["HEY_BOSS_ISSUE_DB"]!
    precondition(URL(fileURLWithPath: database).deletingLastPathComponent().standardizedFileURL.path == URL(fileURLWithPath: ProcessInfo.processInfo.environment["TMPDIR"]!).standardizedFileURL.path, "Use an isolated issue store directly inside TMPDIR")
    let initialize = Process()
    initialize.executableURL = URL(fileURLWithPath: ProcessInfo.processInfo.environment["HEY_BOSS_CLI_PATH"]!)
    initialize.arguments = ["project", "init", "--project", "Native media test", "--prs", "false", "--worktree", "false", "--drafts", "false", "--yes", "--json"]
    initialize.currentDirectoryURL = URL(fileURLWithPath: ProcessInfo.processInfo.environment["HEY_BOSS_ISSUE_DB"]!).deletingLastPathComponent()
    initialize.standardOutput = FileHandle.nullDevice
    try! initialize.run(); initialize.waitUntilExit()
    precondition(initialize.terminationStatus == 0, "Initialize only the isolated test project")
    let suite = "hey-boss-quick-integration"; let prefs = UserDefaults(suiteName: suite)!
    defer { prefs.removePersistentDomain(forName: suite) }
    let ui = NativeQuickIssue(present: false, preferences: prefs)
    ui.ready = true; ui.current = QuickIssueProject(id: "named:Native media test", name: "Native media test")
    ui.projects = [ui.current!]; ui.input.string = "Screenshot regression\n\nSteps:\n  - Paste two images\n  - Preserve paragraphs 🦀\n\n    code"; ui.changed()
    let board = NSPasteboard.withUniqueName(); defer { board.releaseGlobally() }
    let sample = NSImage(size: NSSize(width: 120, height: 80), flipped: false) { rect in NSColor.systemTeal.setFill(); rect.fill(); return true }
    board.writeObjects([sample]); precondition(ui.pasteImages(board)); precondition(ui.pasteImages(board))
    func wait(_ condition: () -> Bool) {
        let deadline = Date(timeIntervalSinceNow: 45)
        while !condition() && Date() < deadline { RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.02)) }
        precondition(condition(), "Native CLI operation timed out")
    }
    ui.create()
    wait { !ui.saving }
    precondition(ui.succeeded, ui.error.stringValue)
    var result: Result<Data, Error>?
    ui.request(["view", "1", "--project", "Native media test", "--json"]) { result = $0 }; wait { result != nil }
    let value = try! JSONSerialization.jsonObject(with: result!.get()) as! [String: Any]
    let issue = value["issue"] as! [String: Any]
    precondition(issue["draft"] as? Bool == false && issue["title"] as? String == "Screenshot regression")
    precondition(issue["body"] as? String == "Steps:\n  - Paste two images\n  - Preserve paragraphs 🦀\n\n    code", "The real issue store preserves multiline details")
    result = nil
    ui.request(["attachment", "list", "--issue", "1", "--project", "Native media test", "--json"]) { result = $0 }; wait { result != nil }
    let listed = try! JSONSerialization.jsonObject(with: result!.get()) as! [String: Any]
    let attachments = listed["attachments"] as! [[String: Any]]
    precondition(attachments.count == 2 && attachments.allSatisfy { ($0["name"] as? String)?.hasSuffix(".png") == true })
    ui.succeeded = false; ui.input.string = "Controller bottom"; ui.bottom.state = .on; ui.changed()
    let enter = CGEvent(keyboardEventSource: nil, virtualKey: 36, keyDown: true)!
    enter.flags = []; enter.setIntegerValueField(.eventSourceUserData, value: 0x48544C4B)
    precondition(ui.window.performKeyEquivalent(with: NSEvent(cgEvent: enter)!))
    wait { !ui.saving }; precondition(ui.succeeded, ui.error.stringValue)
    ui.succeeded = false; ui.input.string = "Controller top"; ui.changed(); ui.create()
    wait { !ui.saving }; precondition(ui.succeeded, ui.error.stringValue)
    result = nil
    ui.request(["list", "--project", "Native media test", "--json"]) { result = $0 }; wait { result != nil }
    let queue = try! JSONSerialization.jsonObject(with: result!.get()) as! [String: Any]
    precondition((queue["issues"] as! [[String: Any]]).map { $0["number"] as! Int } == [3, 1, 2], "Voice submission honors bottom placement in the real queue")
    ui.window.close()
    print("Passed: real CLI atomically saves images, and voice submission honors top/bottom queue placement")
}

func auditInbox(root: URL, sample: Record) {
    let overview = AgentsOverview(present: false, cli: nil)
    var openedInbox = 0, openedIssues = 0
    overview.openInbox = { openedInbox += 1 }
    overview.openIssues = { openedIssues += 1 }
    precondition(overview.inboxMenuItem.menu != nil && overview.issuesMenuItem.menu === overview.inboxMenuItem.menu)
    for item in [overview.inboxMenuItem, overview.issuesMenuItem] {
        precondition(overview.validateMenuItem(item))
        precondition(NSApp.sendAction(item.action!, to: item.target, from: item))
    }
    precondition(openedInbox == 1 && openedIssues == 1)
    let launcher = IssuesLauncher()
    var launches = 0, urls: [URL] = [], failures: [String] = []
    launcher.openURL = { urls.append($0); return true }
    launcher.report = { failures.append($0) }
    launcher.start = { _ in launches += 1 }
    launcher.probe = { $0(true) }
    launcher.open(cli: nil)
    precondition(launches == 0 && urls.count == 1 && failures.isEmpty, "Reuse the running issue service")
    launcher.open(cli:nil,page:.inbox)
    precondition(urls.last?.fragment == "view=inbox", "Inbox opens the shared web interface")
    var probes = 0
    launcher.probe = { probes += 1; $0(probes > 1) }
    launcher.open(cli: "/usr/bin/true")
    precondition(launches == 1 && urls.count == 3 && !launcher.launching)
    precondition(urls.last?.path == "/" && urls.last?.fragment == "view=issues", "Issues resets the destination to the normal list")
    launcher.probe = { $0(false) }
    launcher.open(cli: nil)
    precondition(failures.count == 1 && !launcher.launching)
    var ready: ((Bool) -> Void)?
    launcher.probe = { ready = $0 }
    launcher.open(cli: nil); launcher.open(cli: nil, page: .inbox)
    ready?(true)
    precondition(urls.count == 4 && urls.last?.fragment == "view=inbox" && !launcher.launching, "Repeated menu clicks must open the latest destination without starting duplicate servers")
    launcher.probe = { $0(true) }
    launcher.open(cli: nil, page: .quickIssue)
    precondition(urls.last?.fragment == "quick-issue=1" && launches == 1, "Quick add opens above the shared interface without starting another service")
    let store = try! Store(root.appendingPathComponent("inbox-dismiss.db").path)
    let ui = Interface(present: false)
    store.removeMany = { ui.remove($0) }
    ui.onDismissMany = { store.dismiss($0) }
    for n in 0..<3 {
        var row = Record(taskID: "review-close-\(n)", kind: "update", question: "Review", project: nil, title: "Review \(n)", description: "", options: [], autoclose: nil, linkURL: nil, linkLabel: nil, createdAt: Double(n), presentedAt: nil, expiresAt: nil, status: "pending", result: nil, origin: nil)
        row.commentsEnabled = true
        try! store.database.save(row); ui.add(row)
    }
    ui.hideStack.performClick(nil)
    precondition(ui.stackHiddenByUser && ui.cards.count == 3)
    ui.layout()
    precondition(ui.stackHiddenByUser)
    ui.projectGroups["Notifications"]!.clear.performClick(nil)
    precondition(ui.cards.isEmpty && (try! store.database.pending()).isEmpty, "Project dismissal must work for unnamed groups and open document reviews")
    let first = Record(taskID: "first-question", kind: "prompt", question: "First?", project: "Inbox", title: "First", description: "", options: [], autoclose: nil, linkURL: nil, linkLabel: nil, createdAt: 1, presentedAt: nil, expiresAt: nil, status: "pending", result: nil, origin: nil)
    let second = Record(taskID: "second-question", kind: "prompt", question: "Second?", project: "Inbox", title: "Second", description: "", options: [], autoclose: nil, linkURL: nil, linkLabel: nil, createdAt: 2, presentedAt: nil, expiresAt: nil, status: "pending", result: nil, origin: nil)
    ui.add(first); ui.add(second)
    ui.field!.stringValue = "Keep my unfinished answer"
    ui.presentQuestion(second)
    precondition(ui.current?.taskID == second.taskID)
    ui.presentQuestion(first)
    precondition(ui.field?.stringValue == "Keep my unfinished answer" && ui.questions.count == 1)
    print("Passed: web Inbox/Issues menu actions, service reuse/start/errors, grouped review dismissal, hidden stack, question draft preservation")
}

func auditDismissalAnimation(sample: Record) {
    let ui = Interface(present: false)
    let fixtures = (0..<4).map { index -> Record in
        Record(taskID: "animation-\(index)", kind: "update", question: sample.question,
               project: sample.project, title: sample.title, description: sample.description,
               options: [], autoclose: nil, linkURL: nil, linkLabel: nil,
               createdAt: Date().timeIntervalSince1970 + Double(index), presentedAt: nil,
               expiresAt: nil, status: "pending", result: nil, origin: nil)
    }
    for item in fixtures.prefix(3) { ui.add(item) }
    ui.expandedProjects.insert(sample.project!)
    ui.layout()
    let departing = ui.cards.removeFirst()
    let originalParent = departing.view.superview
    ui.finishCardRemoval([departing], animated: true)
    precondition(ui.dismissalAnimations == 1 && departing.view.superview === originalParent)
    // New arrivals must not reparent a grouped card midway through its fade.
    ui.add(fixtures[3])
    precondition(ui.cards.last!.view.isHidden, "Arrival must not flash at an unlaid-out origin")
    precondition(departing.view.superview === originalParent)
    let second = ui.cards.removeFirst()
    ui.finishCardRemoval([second], animated: true)
    precondition(ui.dismissalAnimations == 2)
    let completionDeadline = Date().addingTimeInterval(3)
    while ui.dismissalAnimations > 0 && Date() < completionDeadline {
        RunLoop.main.run(until: Date().addingTimeInterval(0.02))
    }
    print("Animation completion: active=\(ui.dismissalAnimations), departing=\(departing.view.superview != nil), second=\(second.view.superview != nil), cards=\(ui.cards.count), groups=\(ui.projectGroups.count), survivors=\(ui.cards.map { ($0.view.superview === ui.document, $0.view.alphaValue, $0.view.isHidden) })")
    precondition(ui.dismissalAnimations == 0, "Dismissal animations must finish")
    precondition(departing.view.superview == nil && second.view.superview == nil, "Departing cards must detach")
    precondition(ui.cards.count == 2 && ui.projectGroups.isEmpty)
    precondition(ui.cards.allSatisfy { $0.view.superview === ui.document && $0.view.alphaValue == 1 && !$0.view.isHidden }, "Survivors must be visible and correctly parented")
    ui.remove(ui.cards.map { $0.row.taskID })
    precondition(ui.cards.isEmpty && ui.dismissalAnimations == 0)
    print("Passed: overlapping dismissal fades retain grouped views, arrivals wait for fade, grouping threshold settles, survivors stay opaque, immediate nonanimated removal")
}

func auditScannerOutput(root: URL) {
    let path = root.appendingPathComponent("scanner-output")
    precondition(FileManager.default.createFile(atPath: path.path, contents: nil))
    let writer = try! FileHandle(forWritingTo: path)
    try! writer.truncate(atOffset: 8 * 1024 * 1024)
    let reader = try! FileHandle(forReadingFrom: path)
    precondition(try! readScannerOutput(reader).count == 8 * 1024 * 1024)
    try! writer.truncate(atOffset: 8 * 1024 * 1024 + 1)
    try! reader.seek(toOffset: 0)
    do { _ = try readScannerOutput(reader); preconditionFailure("Oversized scanner output accepted") }
    catch { precondition(error is StorageError) }
    try! reader.close(); try! writer.close()
    print("Passed: scanner output accepts its byte boundary and rejects oversized results")
}

func auditSocketDeadlines() {
    for payload in [Data(), Data("not JSON".utf8)] {
        var peers = [Int32](repeating: 0, count: 2)
        precondition(socketpair(AF_UNIX, SOCK_STREAM, 0, &peers) == 0)
        if !payload.isEmpty { _ = payload.withUnsafeBytes { Darwin.write(peers[1], $0.baseAddress, $0.count) } }
        Darwin.close(peers[1])
        let data = try! readRequest(peers[0])
        precondition((try? JSONDecoder().decode(Request.self, from: data)) == nil)
        Darwin.close(peers[0])
    }
    var stalled = [Int32](repeating: 0, count: 2)
    var unread = [Int32](repeating: 0, count: 2)
    precondition(socketpair(AF_UNIX, SOCK_STREAM, 0, &stalled) == 0)
    precondition(socketpair(AF_UNIX, SOCK_STREAM, 0, &unread) == 0)
    var sendBuffer: Int32 = 4096
    precondition(setsockopt(unread[1], SOL_SOCKET, SO_SNDBUF, &sendBuffer, socklen_t(MemoryLayout<Int32>.size)) == 0)
    defer { for fd in stalled { Darwin.close(fd) }; Darwin.close(unread[0]) }
    let reply = Reply(unread[1])
    reply.send(["result":String(repeating: "x", count: 1024 * 1024)])
    let start = DispatchTime.now().uptimeNanoseconds
    do { _ = try readRequest(stalled[0]); preconditionFailure("Stalled request was accepted") }
    catch { precondition(error is StorageError) }
    let seconds = Double(DispatchTime.now().uptimeNanoseconds - start) / 1_000_000_000
    fputs("Socket deadline audit: stalled read \(seconds)s\n", stderr)
    precondition(seconds >= 9 && seconds < 13)
    // The read and write deadlines coincide. Keep the peer unread until the
    // asynchronous write-cancellation callback has had time to run.
    Thread.sleep(forTimeInterval: 1)
    var bytes = [UInt8](repeating: 0, count: 8192)
    var total = 0
    while true {
        var descriptor = pollfd(fd: unread[0], events: Int16(POLLIN), revents: 0)
        let ready = poll(&descriptor, 1, 2000)
        if ready <= 0 { fputs("Socket deadline audit: response still open after \(total) bytes\n", stderr) }
        precondition(ready > 0, "Stalled response did not close")
        let count = Darwin.read(unread[0], &bytes, bytes.count)
        if count == 0 { break }
        precondition(count > 0)
        total += count
    }
    fputs("Socket deadline audit: response closed after \(total) bytes\n", stderr)
    precondition(total > 0 && total < 1024 * 1024)
    withExtendedLifetime(reply) {}
    print("Passed: stalled socket request and unread response close within bounded deadlines")
}

func auditCloseAll(root: URL) {
    let store = try! Store(root.appendingPathComponent("close-all.db").path)
    let ui = Interface(present: false)
    store.show = { ui.add($0) }
    store.remove = { ui.remove($0) }
    store.removeMany = { ui.remove($0) }
    ui.onComplete = { store.complete($0, $1) }
    ui.onCompleteMany = { store.complete($0) }
    ui.onPresented = { store.presented($0, $1) }
    func item(_ kind: String, _ project: String) -> Record {
        Record(taskID: UUID().uuidString, kind: kind, question: "Review item", project: project, title: "Review", description: "Ready to review", options: kind == "approval" ? ["Yes", "No"] : [], autoclose: nil, linkURL: nil, linkLabel: nil, createdAt: 0, presentedAt: nil, expiresAt: nil, status: "pending", result: nil, origin: nil)
    }
    func responseSocket() -> (Reply, FileHandle) {
        var fds: [Int32] = [0, 0]
        precondition(socketpair(AF_UNIX, SOCK_STREAM, 0, &fds) == 0)
        return (Reply(fds[1]), FileHandle(fileDescriptor: fds[0], closeOnDealloc: true))
    }
    func response(_ handle: FileHandle) -> [String: String] {
        try! JSONDecoder().decode([String: String].self, from: handle.readToEnd()!)
    }
    let prompt = item("prompt", "Atlas")
    (try! store.database.save(prompt))
    ui.add(prompt)
    precondition(ui.cards.isEmpty && ui.stackToolbar.window === ui.stack)
    precondition(ui.stackToolbar.frame.maxY <= ui.stack.contentView!.bounds.maxY)
    let approval = item("approval", "Orion")
    let cards = (0..<3).map { _ in item("update", "Atlas") } + [item("alert", "Orion")]
    let visible = cards + [prompt, approval]
    for row in cards + [approval] { (try! store.database.save(row)); ui.add(row) }
    precondition(ui.projectGroups.count == 1 && ui.questions.count == 1)
    ui.openPreview(cards[0])
    let unseen = item("alert", "Unshown")
    var answered = item("approval", "Archive")
    answered.status = "ok"
    answered.result = "Yes"
    for row in [unseen, answered] { (try! store.database.save(row)) }
    let activeWaiter = responseSocket()
    let queuedWaiter = responseSocket()
    store.waiters[prompt.taskID] = [activeWaiter.0]
    store.waiters[approval.taskID] = [queuedWaiter.0]
    var snapshot: [String] = []
    ui.onDismissMany = { snapshot = $0 }
    ui.closeAll.performClick(nil)
    precondition(Set(snapshot) == Set(visible.map(\.taskID)))
    let arriving = item("alert", "New arrival")
    (try! store.database.save(arriving))
    ui.add(arriving)
    store.dismiss(snapshot)
    for row in visible {
        let stored = (try! store.database.get(row.taskID))
        precondition(stored.status == (row.kind == "prompt" || row.kind == "approval" ? "cancelled" : "ok"))
        precondition(stored.result == nil && stored.completedAt != nil)
    }
    for reply in [response(activeWaiter.1), response(queuedWaiter.1)] {
        precondition(reply["status"] == "cancelled" && reply["result"] == nil)
    }
    let laterWait = responseSocket()
    let request = try! JSONDecoder().decode(Request.self, from: JSONSerialization.data(withJSONObject: ["command": "wait", "task_id": prompt.taskID, "sync": false]))
    store.handle(request, laterWait.0)
    precondition(response(laterWait.1)["status"] == "cancelled")
    store.complete(prompt.taskID, "stale answer")
    precondition((try! store.database.get(prompt.taskID)).status == "cancelled")
    precondition(ui.cards.map { $0.row.taskID } == [arriving.taskID])
    precondition(ui.current == nil && ui.questions.isEmpty && ui.question.contentView == nil)
    precondition(ui.previews.count == 1)
    precondition((try! store.database.get(answered.taskID)).result == "Yes")
    var restored: [Record] = []
    store.show = { restored.append($0) }
    store.restore()
    precondition(Set(restored.map(\.taskID)) == Set([unseen.taskID, arriving.taskID]))
    ui.onDismissMany = { store.dismiss($0) }
    ui.closeAll.performClick(nil)
    precondition(ui.cards.isEmpty && !ui.stack.isVisible)
    for preview in ui.previews.values { preview.close() }
    for kind in ["prompt", "approval"] {
        let replayed = item(kind, "Remote hide")
        try! store.database.save(replayed)
        ui.add(replayed)
        let waiter = responseSocket()
        store.waiters[replayed.taskID] = [waiter.0]
        let hidden = responseSocket()
        let hide = try! JSONDecoder().decode(Request.self, from: JSONSerialization.data(withJSONObject: ["command":"hide", "task_id":replayed.taskID, "sync":false]))
        store.handle(hide, hidden.0)
        for result in [response(hidden.1), response(waiter.1)] {
            precondition(result["status"] == "cancelled" && result["result"] == nil)
        }
        precondition(try! store.database.get(replayed.taskID).status == "cancelled")
        precondition(ui.current == nil && ui.questions.isEmpty)
    }
    print("Passed: global Close all, grouped/multi-project dismissal, active/queued cancellation, waiter completion, history/readers preserved, concurrent arrivals retained")
}


func auditNotificationAges() {
    for (elapsed, expected): (Double, String) in [(-1, "now"), (0, "now"), (59, "now"), (60, "1m ago"), (3599, "59m ago"), (3600, "1h ago"), (86399, "23h ago"), (86400, "1d ago"), (604800, "1w ago"), (2592000, "1mo ago"), (31536000, "1y ago")] {
        precondition(relativeTime(0, now: elapsed) == expected)
    }
    precondition(relativeTime(.nan).isEmpty && relativeTime(.infinity).isEmpty)
    let row = Record(taskID: "age", kind: "alert", question: "Notification age", project: "Age audit", title: "Age", description: "", options: [], autoclose: nil, linkURL: nil, linkLabel: nil, createdAt: Date().timeIntervalSince1970 - 60, status: "pending", sourceHost: "build-server-with-a-long-hostname.staging.example.com")
    let ui = Interface(present: true)
    ui.add(row); ui.layout()
    defer { ui.stack.orderOut(nil) }
    let card = ui.cards[0]
    precondition(card.age.stringValue == "1m ago")
    card.refreshAge(now: row.createdAt + 86400)
    precondition(card.age.stringValue == "1d ago")
    precondition(card.age.frame.minY == card.source.frame.minY && card.age.frame.maxX == 328)
    precondition(card.source.frame.maxX + 8 <= card.age.frame.minX)
    ui.ageTimer!.fire()
    precondition(card.age.stringValue == "1m ago", "The shared timer must refresh existing cards")
    print("Passed: relative age boundaries, footer alignment, long source truncation and timer refresh")
}

func auditAppearance(root: URL, sample: Record) {
    auditNotificationAges()
    let legacy = try! JSONDecoder().decode(Record.self, from: JSONEncoder().encode(sample))
    precondition(legacy.visualSeverity == .neutral && legacy.iconData == nil)
    for name in iconSymbols.values { precondition(NSImage(systemSymbolName: name, accessibilityDescription: nil) != nil, "Unavailable symbol: \(name)") }
    var problem = sample
    problem.severity = "error"
    problem.icon = "not.a.real.symbol"
    let fallback = IconBadge(problem, frame: NSRect(x: 0, y: 0, width: 32, height: 32))
    precondition(fallback.imageView.image != nil && fallback.accessibilityLabel() == "Error")
    let customFile = root.appendingPathComponent("icon.png")
    let art = NSImage(size: NSSize(width: 160, height: 120), flipped: false) { rect in
        let shape = NSBezierPath(roundedRect: rect, xRadius: 30, yRadius: 30)
        NSGradient(starting: NSColor(srgbRed: 0.46, green: 0.30, blue: 0.95, alpha: 1), ending: NSColor(srgbRed: 0.20, green: 0.14, blue: 0.55, alpha: 1))!.draw(in: shape, angle: -90)
        ("A" as NSString).draw(in: NSRect(x: 47, y: 16, width: 80, height: 86), withAttributes: [.font: NSFont.systemFont(ofSize: 78, weight: .semibold), .foregroundColor: NSColor.white])
        return true
    }
    let bitmap = NSBitmapImageRep(data: art.tiffRepresentation!)!
    try! bitmap.representation(using: .png, properties: [:])!.write(to: customFile)
    problem.iconData = snapshotIcon(customFile.path)
    precondition(problem.iconData != nil)
    let snapshot = NSBitmapImageRep(data: problem.iconData!)!
    precondition(snapshot.pixelsWide == 128 && snapshot.pixelsHigh == 128)
    precondition(snapshot.colorAt(x: 64, y: 0)!.alphaComponent == 0)
    precondition(snapshot.colorAt(x: 64, y: 64)!.alphaComponent > 0)
    precondition(snapshotIcon(root.appendingPathComponent("missing.png").path) == nil)
    let invalid = root.appendingPathComponent("invalid.png")
    try! Data("not an image".utf8).write(to: invalid)
    precondition(snapshotIcon(invalid.path) == nil)
    // Build a valid, highly compressed 4097×4097 grayscale PNG. Its pixel area
    // exceeds the limit while the compressed file is only a few kilobytes.
    let raw = Data(count: (4097 + 1) * 4097)
    var compressed = Data(count: Int(compressBound(uLong(raw.count))))
    var compressedCount = uLongf(compressed.count)
    let compressedResult = raw.withUnsafeBytes { input in
        compressed.withUnsafeMutableBytes { output in
            compress2(output.bindMemory(to: Bytef.self).baseAddress, &compressedCount, input.bindMemory(to: Bytef.self).baseAddress, uLong(raw.count), Z_BEST_COMPRESSION)
        }
    }
    precondition(compressedResult == Z_OK)
    compressed.count = Int(compressedCount)
    func pngChunk(_ type: String, _ payload: Data) -> Data {
        var length = UInt32(payload.count).bigEndian
        var result = withUnsafeBytes(of: &length) { Data($0) }
        let content = Data(type.utf8) + payload
        result.append(content)
        var checksum = UInt32(content.withUnsafeBytes { crc32(0, $0.bindMemory(to: Bytef.self).baseAddress, uInt(content.count)) }).bigEndian
        result.append(withUnsafeBytes(of: &checksum) { Data($0) })
        return result
    }
    var oversized = Data([137, 80, 78, 71, 13, 10, 26, 10])
    oversized.append(pngChunk("IHDR", Data([0, 0, 16, 1, 0, 0, 16, 1, 8, 0, 0, 0, 0])))
    oversized.append(pngChunk("IDAT", compressed))
    oversized.append(pngChunk("IEND", Data()))
    precondition(oversized.count < 4 * 1024 * 1024)
    let source = CGImageSourceCreateWithData(oversized as CFData, [kCGImageSourceShouldCache: false] as CFDictionary)!
    let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil)! as NSDictionary
    precondition((properties[kCGImagePropertyPixelWidth] as! NSNumber).intValue == 4097)
    precondition((properties[kCGImagePropertyPixelHeight] as! NSNumber).intValue == 4097)
    precondition(boundedIconImage(oversized) == nil)
    let oversizedFile = root.appendingPathComponent("oversized-pixels.png")
    try! oversized.write(to: oversizedFile)
    precondition(snapshotIcon(oversizedFile.path) == nil)
    let pdf = NSView(frame: NSRect(x: 0, y: 0, width: 200, height: 100)).dataWithPDF(inside: NSRect(x: 0, y: 0, width: 200, height: 100))
    precondition(boundedIconImage(pdf) != nil)
    let saved = try! Database(root.appendingPathComponent("appearance.db").path)
    (try! saved.save(problem))
    try! FileManager.default.removeItem(at: customFile)
    let restored = (try! saved.get(problem.taskID))
    precondition(restored.visualSeverity == .error && restored.iconData == problem.iconData)
    let inbox = try! saved.inboxRows()
    precondition(inbox.count == 1)
    precondition(inbox[0]["severity"] as? String == "error")
    precondition(inbox[0]["icon"] as? String == problem.icon)
    precondition(inbox[0]["iconData"] as? String == problem.iconData!.base64EncodedString())
    precondition(inbox[0]["question"] == nil && inbox[0]["attachment"] == nil)

    precondition(IconBadge(restored, frame: NSRect(x: 0, y: 0, width: 32, height: 32)).usesCustomImage)
    var regular = sample
    regular.severity = "info"
    let cards = [regular, problem, sample].map { Card($0, open: {}, openURL: { _ in }, complete: { _, _ in }) }
    cards.forEach { $0.configure(grouped: true) }
    let group = ProjectGroup("Atlas", toggle: {}, clear: {})
    group.update(cards, expanded: false)
    precondition(group.summary.stringValue.hasPrefix("Error · "))
    precondition(group.badge!.row.visualSeverity == .error)
    group.update(cards, expanded: true)
    precondition(group.badge!.isHidden)
    let directory = ProcessInfo.processInfo.environment["HEY_BOSS_AUDIT_SNAPSHOT_DIR"]
    if let directory {
        try! FileManager.default.createDirectory(atPath: directory, withIntermediateDirectories: true)
        for dark in [false, true] { appearanceSnapshot(sample: sample, custom: problem, directory: directory, dark: dark) }
    }
    // Keep geometry coverage in the ordinary audit, even without PNG exports.
    for dark in [false, true] { densitySnapshot(custom: problem, directory: directory, dark: dark) }
    print("Passed: legacy appearance, SF Symbols, safe image fallback, durable custom icon, collapsed error visibility")
}

final class AuditCanvas: NSView {
    override func draw(_ dirtyRect: NSRect) {
        NSColor.windowBackgroundColor.setFill()
        bounds.fill()
        NSColor.controlBackgroundColor.setFill()
        for view in subviews where view is Surface {
            let card = NSBezierPath(roundedRect: view.frame, xRadius: 14, yRadius: 14)
            NSColor.controlBackgroundColor.setFill()
            card.fill()
            NSColor.separatorColor.setStroke()
            card.lineWidth = 0.5
            card.stroke()
        }
    }
}

func densitySnapshot(custom: Record, directory: String?, dark: Bool) {
    func fixture(_ kind: String, _ title: String, _ message: String, severity: String? = nil, options: [String] = []) -> Record {
        var row = Record(taskID: UUID().uuidString, kind: kind, question: kind == "update" ? "# Report" : message, project: "Atlas", title: title, description: kind == "update" ? message : "", options: options, autoclose: nil, linkURL: nil, linkLabel: nil, createdAt: 0, presentedAt: nil, expiresAt: nil, status: "pending", result: nil, origin: nil)
        row.severity = severity
        return row
    }
    let rows = [
        fixture("update", "Review ready", "Three changes are ready for review."),
        fixture("update", "Authentication migration review", "The migration preserves current sessions. Two changes need review before rollout.", severity: "info"),
        fixture("alert", "Dependency warning", "A required package is outdated. Review the compatibility notes before upgrading.", severity: "warning"),
        fixture("update", "Build failed", "Two integration tests failed. Failure logs and a proposed fix are ready.", severity: "error"),
        fixture("alert", "Checks passed", "All 13 tests passed.", severity: "success")
    ]
    var keep: [Card] = []
    let sources: [String?] = ["This Mac", "devbox", nil, "build-server-with-a-long-hostname.staging.example.com", "This Mac"]
    for (index, sample) in rows.enumerated() {
        var row = sample
        row.sourceHost = sources[index]
        row.sourceKnown = sources[index] != nil
        if index == 3 { row.iconData = custom.iconData }
        let card = Card(row, open: {}, openURL: { _ in }, complete: { _, _ in })
        card.configure(grouped: false)
        precondition(card.body.frame.width == 312)
        precondition(card.header.frame.maxX <= card.info.frame.minX)
        if let button = card.link {
            precondition(!card.header.frame.intersects(button.frame))
            precondition(card.body.frame.minY >= button.frame.maxY)
        }
        precondition(!card.header.frame.intersects(card.close.frame))
        precondition(card.body.frame.maxY <= card.header.frame.minY)
        let source = card.view.content.subviews.compactMap { $0 as? NSTextField }.first { $0.stringValue == row.sourceLabel }!
        precondition(!source.isHidden && source.frame.height == 14)
        precondition(source.frame.maxY + 6 <= card.body.frame.minY, "Source attribution must not overlap the summary")
        precondition(source.frame.minY >= 12 && source.frame.maxX <= 328)
        precondition(source.toolTip == (row.isLocalSource || row.sourceHost == nil ? row.sourceLabel : "Sent from server: \(row.sourceLabel)"))
        if let button = card.link {
            precondition(button.frame.maxY + 8 <= source.frame.minY, "Source attribution must clear the action row")
        }
        // A one-line summary, source row and action fit in 125 px. Two-line
        // updates stay within 140 px; alerts without an action stay within 91 px.
        if index == 0 {
            precondition((17...19).contains(card.body.frame.height))
            precondition((123...125).contains(card.view.frame.height), "One-line update density changed")
        }
        if row.kind == "update" { precondition(card.view.frame.height <= 140) }
        if index == 4 { precondition(card.link == nil && card.view.frame.height <= 91) }
        keep.append(card)
    }
    let stackHeight = keep.reduce(CGFloat(0)) { $0 + $1.view.frame.height } + CGFloat(keep.count - 1) * 8
    let canvas = AuditCanvas(frame: NSRect(x: 0, y: 0, width: 920, height: stackHeight + 128 + 64))
    canvas.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
    func caption(_ text: String, _ x: CGFloat, _ y: CGFloat, size: CGFloat = 12) {
        let label = PlainTextField(labelWithString: text)
        label.font = .systemFont(ofSize: size, weight: .medium)
        label.textColor = .secondaryLabelColor
        label.sizeToFit()
        label.frame = NSRect(x: x, y: y, width: min(label.frame.width, canvas.bounds.width - x - 24), height: 22)
        canvas.addSubview(label)
    }
    let height = canvas.bounds.height
    caption("hey-boss · notifications", 24, height - 44, size: 18)
    caption("344 px cards · 8 px gaps", 24, height - 80)
    var top = height - 128
    for card in keep {
        top -= card.view.frame.height
        card.view.frame.origin = NSPoint(x: 24, y: top)
        card.view.drawsSurface = false
        canvas.addSubview(card.view)
        top -= 8
    }
    precondition(keep.last!.view.frame.minY == 64, "The full stack must clear the footer")
    for pair in zip(keep, keep.dropFirst()) {
        precondition(pair.0.view.frame.minY - pair.1.view.frame.maxY == 8)
    }
    caption("Question", 400, height - 80)
    let ui = Interface(present: false)
    ui.onPresented = { _, _ in }
    let question = fixture("approval", "Release", "Which format should the report use?", options: ["Markdown", "PDF"])
    ui.add(question)
    ui.notificationCount.stringValue = "\(rows.count + 1) notifications"
    ui.stackToolbar.frame.origin = NSPoint(x: 24, y: height - 120)
    ui.stackToolbar.drawsSurface = false
    canvas.addSubview(ui.stackToolbar)
    let questionView = ui.question.contentView as! Surface
    precondition(questionView.frame.height < 180)
    questionView.drawsSurface = false
    questionView.frame.origin = NSPoint(x: 400, y: height - 86 - questionView.frame.height)
    canvas.addSubview(questionView)
    let groupRows = [rows[3], rows[0], rows[1]]
    let groupCards = groupRows.map { Card($0, open: {}, openURL: { _ in }, complete: { _, _ in }) }
    groupCards.forEach { $0.configure(grouped: true) }
    let group = ProjectGroup("Atlas", toggle: {}, clear: {})
    group.update(groupCards, expanded: false)
    group.view.drawsSurface = false
    group.view.frame.origin = NSPoint(x: 400, y: questionView.frame.minY - 102)
    canvas.addSubview(group.view)
    caption("Collapsed project · 3 updates", 400, group.view.frame.maxY + 6)
    caption("One-line update: \(Int(keep[0].view.frame.height)) px · source + action", 400, group.view.frame.minY - 44)
    caption("Summary width: 312 px · source row: 14 px", 400, group.view.frame.minY - 68)
    caption("Actual-size layout capture; solid backing replaces compositor glass.", 24, 20, size: 11)
    for view in canvas.subviews {
        precondition(canvas.bounds.contains(view.frame), "Density capture clips a view: \(view.frame)")
    }
    for (index, view) in canvas.subviews.enumerated() {
        for other in canvas.subviews.dropFirst(index + 1) {
            precondition(!view.frame.intersects(other.frame), "Density capture overlaps views")
        }
    }
    print("Compact layout (\(dark ? "dark" : "light")): update=\(Int(keep[0].view.frame.height))px, two-line=\(Int(keep[1].view.frame.height))px, question=\(Int(questionView.frame.height))px, group=\(Int(group.view.frame.height))px; source spacing and canvas bounds passed")
    guard let directory else { return }
    let window = NSWindow(contentRect: canvas.bounds, styleMask: [.borderless], backing: .buffered, defer: false)
    window.isReleasedWhenClosed = false
    defer { window.close() }
    window.contentView = canvas
    window.appearance = canvas.appearance
    canvas.layoutSubtreeIfNeeded()
    let bitmap = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(canvas.bounds.width), pixelsHigh: Int(canvas.bounds.height), bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
    bitmap.size = canvas.bounds.size
    canvas.cacheDisplay(in: canvas.bounds, to: bitmap)
    let path = URL(fileURLWithPath: directory).appendingPathComponent("balanced-\(dark ? "dark" : "light").png")
    try! bitmap.representation(using: .png, properties: [:])!.write(to: path)
    withExtendedLifetime((keep, groupCards, group, ui)) {}
}

func appearanceSnapshot(sample: Record, custom: Record, directory: String, dark: Bool) {
    let canvas = AuditCanvas(frame: NSRect(x: 0, y: 0, width: 1144, height: 688))
    canvas.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
    let heading = PlainTextField(labelWithString: "hey-boss")
    heading.font = .systemFont(ofSize: 26, weight: .semibold)
    heading.frame = NSRect(x: 32, y: 624, width: 1080, height: 36)
    canvas.addSubview(heading)
    let subtitle = PlainTextField(labelWithString: "Updates, without the clutter.")
    subtitle.font = .systemFont(ofSize: 14)
    subtitle.textColor = .secondaryLabelColor
    subtitle.frame = NSRect(x: 32, y: 596, width: 1080, height: 24)
    canvas.addSubview(subtitle)
    let kinds = ["neutral", "info", "success", "warning", "error", "error"]
    let titles = ["Review ready", "Project notes", "Checks passed", "Needs attention", "Build failed", "Custom icon, clear status"]
    let summaries = ["Three changes are ready to review.", "The latest decisions, in one place.", "All tests passed. Ready for review.", "One dependency needs your attention.", "Tests failed. Details are ready.", "Branded artwork. The failure stays visible."]
    var keep: [Card] = []
    for index in kinds.indices {
        var row = Record(taskID: UUID().uuidString, kind: "update", question: "# Report", project: "Atlas", title: titles[index], description: summaries[index], options: [], autoclose: nil, linkURL: nil, linkLabel: nil, createdAt: 0, presentedAt: nil, expiresAt: nil, status: "pending", result: nil, origin: nil)
        if index == 5 { row.iconData = custom.iconData }
        row.severity = kinds[index]
        row.icon = index == 2 ? "test" : nil
        let card = Card(row, open: {}, openURL: { _ in }, complete: { _, _ in })
        card.configure(grouped: false)
        // The offscreen bitmap renderer cannot capture compositor-backed glass.
        // Keep the real content/layout and use the canvas's solid card backing.
        card.view.drawsSurface = false
        card.view.frame.origin = NSPoint(x: 32 + CGFloat(index % 3) * 368, y: 416 - CGFloat(index / 3) * 176)
        canvas.addSubview(card.view)
        keep.append(card)
    }
    for (index, name) in ["info", "success", "warning", "error", "build", "code", "test", "review", "deploy", "docs", "folder", "bell", "question"].enumerated() {
        var row = sample
        row.icon = name
        row.severity = ["info", "success", "warning", "error"].contains(name) ? name : "neutral"
        let x = 32 + CGFloat(index) * 84
        canvas.addSubview(IconBadge(row, frame: NSRect(x: x + 12, y: 132, width: 48, height: 48)))
        let label = PlainTextField(labelWithString: name)
        label.font = .systemFont(ofSize: 11, weight: .medium)
        label.alignment = .center
        label.frame = NSRect(x: x, y: 106, width: 72, height: 20)
        canvas.addSubview(label)
    }
    let note = PlainTextField(labelWithString: "Warning needs attention. Error means a real problem. Custom artwork keeps its colors.")
    note.font = .systemFont(ofSize: 13)
    note.textColor = .secondaryLabelColor
    note.frame = NSRect(x: 32, y: 40, width: 1080, height: 24)
    canvas.addSubview(note)
    let window = NSWindow(contentRect: canvas.bounds, styleMask: [.borderless], backing: .buffered, defer: false)
    window.contentView = canvas
    window.appearance = canvas.appearance
    canvas.layoutSubtreeIfNeeded()
    let bitmap = canvas.bitmapImageRepForCachingDisplay(in: canvas.bounds)!
    canvas.cacheDisplay(in: canvas.bounds, to: bitmap)
    let path = URL(fileURLWithPath: directory).appendingPathComponent("icons-\(dark ? "dark" : "light").png")
    try! bitmap.representation(using: .png, properties: [:])!.write(to: path)
    withExtendedLifetime(keep) {}
}

func makeAgentPreview() -> AgentsOverview {
    let now = Date().timeIntervalSince1970
    let repository: [String: Any] = ["repository_root": "/Users/example/Workspace/hey-boss", "common_dir": "/Users/example/Workspace/hey-boss/.git", "worktree": "/Users/example/Workspace/hey-boss", "branch": "main", "repository_id": "github.com/kamilio/hey-boss", "origin": "github.com/kamilio/hey-boss"]
    var worktree = repository
    worktree["worktree"] = "/Users/example/Workspace/hey-boss-activity"
    worktree["branch"] = "feature/agent-overview"
    let fixture: [String: Any] = ["host": "Fixture Mac", "observed_at": now, "warnings": [], "agents": [
        ["id": "codex-1", "pid": 101, "kind": "Codex", "cwd_source": "turn_context", "cwd": "/Users/example/Workspace/hey-boss", "session_id": "session-codex", "task": "Build a native overview of running agents and their current projects", "update": "I found the new Codex event schema. I’m checking the parser against your live session.", "activity": "Reading session events", "activity_at": now - 8, "state": "Working", "updated_at": now, "evidence": "Session file held open by this process", "git": repository],
        ["id": "codex-2", "pid": 102, "kind": "Codex", "cwd": "/Users/example/Workspace/atlas", "session_id": "session-idle", "task": "Review the release checklist", "update": "The release checks passed. The review is ready.", "activity": "Turn completed", "activity_at": now - 60, "state": "Idle", "updated_at": now - 60, "evidence": "Session file held open by this process"],
        ["id": "claude-1", "pid": 103, "kind": "Claude", "cwd": "/Users/example/Workspace/notes", "state": "Process detected", "evidence": "Running process; session unavailable"],
        ["id": "claude-2", "pid": 104, "kind": "Claude", "cwd": "/Users/example/Workspace/hey-boss-activity", "session_id": "session-claude", "task": "Make the agent activity easier to understand and group sessions by repository", "update": "I’m refining the grouped rows and checking the selection detail in light and dark appearances.", "activity": "Editing AgentsOverview.swift", "activity_at": now - 18, "state": "Working", "updated_at": now, "evidence": "PID-specific Claude metadata; process start verified", "git": worktree]
    ]]
    let overview = AgentsOverview(present: false, cli: nil)
    guard let data = try? JSONSerialization.data(withJSONObject: fixture), let local = AgentSnapshot.decode(data) else {
        overview.scanError = "Preview fixture unavailable"
        overview.rebuild()
        return overview
    }
    overview.local = local
    overview.activeOnly.state = .off
    overview.grouping.selectedSegment = 0
    overview.remote["devbox"] = AgentSnapshot(host: "devbox", observedAt: now - 60, agents: [local.agents[0]], warnings: [])
    overview.knownGroups = Set((local.agents.map { OverviewRow(agent: $0, host: "This Mac", local: true, stale: false) } + [OverviewRow(agent: local.agents[0], host: "devbox", local: false, stale: true)]).map { overview.groupIdentity($0).0 })
    overview.rebuild()
    return overview
}

func auditOverviewExpansionPersistence() {
    let suite = "local.hey-boss.test-expansion-" + UUID().uuidString
    let preferences = UserDefaults(suiteName: suite)!
    defer { preferences.removePersistentDomain(forName: suite) }
    let fixture = makeAgentPreview().local!
    let overview = AgentsOverview(present: false, cli: nil, preferences: preferences)
    overview.local = fixture
    overview.activeOnly.state = .off
    overview.rebuild()
    precondition(overview.items.count == 2 && overview.collapsedGroups.count == 2)
    let key = overview.groupIdentity(overview.rows[0]).0
    let index = overview.items.firstIndex { if case let .group(k, _, _, _) = $0 { return k == key }; return false }!
    let header = overview.tableView(overview.table, viewFor: overview.table.tableColumns[0], row: index) as! OverviewCell
    header.frame = NSRect(x: 0, y: 0, width: 900, height: 42)
    header.layoutSubtreeIfNeeded()
    let button = header.rowButtons[0]
    precondition(header.hitTest(NSPoint(x: 700, y: 20)) === button, "Entire repository header must toggle")
    button.performClick(nil)
    precondition(!overview.collapsedGroups.contains(key))
    let agentIndex = overview.items.firstIndex { if case .agent = $0 { return true }; return false }!
    let agentCell = overview.tableView(overview.table, viewFor: overview.table.tableColumns[0], row: agentIndex) as! OverviewCell
    agentCell.rowButtons[0].performClick(nil)
    overview.expansionPersistenceQueue.sync {}
    let restored = AgentsOverview(present: false, cli: nil, preferences: preferences)
    restored.local = fixture
    restored.activeOnly.state = .off
    restored.rebuild()
    precondition(!restored.collapsedGroups.contains(key) && restored.collapsedGroups.count == 1)
    precondition(restored.expandedAgents == overview.expandedAgents && !restored.expandedAgents.isEmpty)
    let restoredIndex = restored.items.firstIndex { if case let .group(k, _, _, _) = $0 { return k == key }; return false }!
    let restoredHeader = restored.tableView(restored.table, viewFor: restored.table.tableColumns[0], row: restoredIndex) as! OverviewCell
    restoredHeader.rowButtons[0].performClick(nil)
    restored.expansionPersistenceQueue.sync {}
    precondition(preferences.stringArray(forKey: "expandedRepositories")?.isEmpty == true)
    print("Passed: repository groups default collapsed, full-width header hit target, expanded repositories and inline details restored, collapsed preference saved")
}

func auditArrivalLayoutBatching() {
    let ui = Interface(present: false)
    ui.coalescesArrivalLayout = true
    let initial = ui.layoutPasses
    for index in 0..<20 {
        let row = Record(taskID: "burst-\(index)", kind: "update", question: "A short update", project: "Batch", title: "Update \(index)", description: "Ready", options: [], autoclose: nil, linkURL: nil, linkLabel: nil, createdAt: Double(index), presentedAt: nil, expiresAt: nil, status: "pending", result: nil, origin: nil)
        ui.add(row)
    }
    precondition(ui.cards.count == 20 && ui.layoutPasses == initial && ui.arrivalLayoutPending)
    RunLoop.main.run(until: Date().addingTimeInterval(0.05))
    precondition(ui.layoutPasses == initial + 1 && !ui.arrivalLayoutPending)
    print("Passed: 20 notification arrivals coalesce to one layout, all cards retained")
}


func auditAgentControlPanel() {
    let panel = AgentControlPanel()
    var calls: [String] = []
    var done: (([String: Any]) -> Void)?
    panel.perform = { action, input, completion in
        calls.append(action)
        done = completion
    }
    func reply(_ status: String) {
        done?(["ok": true, "goal": ["status": status, "objective": "Build the substantial feature"], "turnId": "turn", "canSteer": true]); done = nil
    }
    precondition(!panel.goalButton.isEnabled)
    panel.connect(); panel.connect()
    precondition(calls == ["inspect"] && panel.busy)
    reply("paused")
    precondition(panel.goalButton.title == "Re-enable goal" && panel.goalButton.isEnabled)
    panel.toggleGoal(); precondition(calls.last == "enable-goal"); reply("active")
    precondition(panel.goalButton.title == "Pause goal")
    panel.toggleGoal(); precondition(calls.last == "disable-goal"); reply("paused")
    print("Passed: saved goal re-enable/pause, pending action isolation")
}

func auditActiveAgentFilter() {
    let preview = makeAgentPreview()
    let overview = AgentsOverview(present: false, cli: nil)
    overview.local = preview.local
    overview.remote = preview.remote
    overview.rebuild()
    precondition(overview.rows.count == 2, "Default overview must hide idle and stale sessions")
    precondition(overview.rows.allSatisfy { !$0.stale && $0.agent.state == "Working" })
    precondition(overview.activeOnly.state == .on && overview.activeOnly.superview != nil)
    precondition(overview.heading.stringValue == "Agents · 2")
    let snapshot = try! JSONSerialization.jsonObject(with: Data(overview.snapshotJSON().utf8)) as! [String: Any]
    precondition(snapshot["filter"] as? String == "active")
    overview.search.stringValue = "release"
    overview.rebuild()
    precondition(overview.rows.isEmpty && !overview.emptyState.isHidden)
    precondition(overview.emptyHint.stringValue.contains("turn off Active only"))
    overview.activeOnly.performClick(nil)
    precondition(overview.rows.count == 1 && overview.rows[0].agent.state == "Idle")
    overview.search.stringValue = ""
    overview.rebuild()
    precondition(overview.rows.count == 4)
    let allSnapshot = try! JSONSerialization.jsonObject(with: Data(overview.snapshotJSON().utf8)) as! [String: Any]
    precondition(allSnapshot["filter"] as? String == "all")
    overview.activeOnly.performClick(nil)
    precondition(overview.rows.count == 2)
    let now = Date().timeIntervalSince1970
    let data = try! JSONSerialization.data(withJSONObject: ["host": "server", "observed_at": now, "warnings": [], "agents":
        ["Working", "Waiting for input", "Idle", "Completed", "Process detected"].enumerated().map { index, state in
            ["id": "remote-\(index)", "pid": index + 200, "kind": "Claude", "session_id": "remote-\(index)", "state": state, "evidence": "Fixture"] as [String: Any]
        }])
    overview.remote = ["server": AgentSnapshot.decode(data)!]
    overview.rebuild()
    precondition(overview.rows.count == 4 && overview.rows.filter { !$0.local }.count == 2)
    overview.window.setContentSize(NSSize(width: 1000, height: 560))
    overview.window.contentView!.layoutSubtreeIfNeeded()
    precondition(overview.activeOnly.frame.minX >= overview.search.frame.maxX)
    precondition(overview.activeOnly.frame.maxX < overview.performanceLabel.frame.minX)
    print("Passed: active default, toggle, search, local/remote states, stale exclusion, JSON filter and compact layout")
}

func auditAgentOverview() -> AgentsOverview {
    auditActiveAgentFilter()
    auditArrivalLayoutBatching()
    auditAgentControlPanel()
    let closedOverview = AgentsOverview(present: true)
    precondition(closedOverview.timer == nil && !closedOverview.scanning && closedOverview.hostScans.isEmpty)
    precondition(!closedOverview.validateMenuItem(NSMenuItem(title: "Refresh agents", action: #selector(AgentsOverview.refreshNow), keyEquivalent: "")))
    closedOverview.refreshNow()
    precondition(!closedOverview.scanning && closedOverview.hostScans.isEmpty)
    closedOverview.presentWindow()
    precondition(NSApplication.shared.activationPolicy() == .regular)
    precondition(closedOverview.window.isVisible)
    closedOverview.window.close()
    precondition(NSApplication.shared.activationPolicy() == .regular, "Closing a worker window must not remove the app from the Dock")
    precondition(!closedOverview.window.isVisible && !closedOverview.scanning && closedOverview.hostScans.isEmpty)
    let ghostData = Data(#"{"host":"test","observed_at":1,"agents":[{"id":"ghost","pid":42,"kind":"Codex","state":"Unknown","evidence":"Live process only"},{"id":"empty","pid":43,"kind":"Codex","session_id":"known-empty-session","state":"Idle","evidence":"Session metadata"}],"warnings":[]}"#.utf8)
    let ghostSnapshot = AgentSnapshot.decode(ghostData)!
    let ghost = OverviewRow(agent: ghostSnapshot.agents[0], host: "test", local: true, stale: false)
    let empty = OverviewRow(agent: ghostSnapshot.agents[1], host: "test", local: true, stale: false)
    precondition(ghost.unattributed && ghost.taskLabel == "Unattributed process")
    precondition(!empty.unattributed && empty.taskLabel == "No task recorded")
    var namedAgent = empty.agent
    namedAgent.title = "Custom chat title"
    let namedRow = OverviewRow(agent: namedAgent, host: "test", local: true, stale: false)
    precondition(namedRow.chatLabel == "Custom chat title" && namedRow.taskLabel == "No task recorded")

    let ghostJSON = try! JSONSerialization.jsonObject(with: JSONEncoder().encode(ghost)) as! [String: Any]
    precondition(ghostJSON["unattributed"] as? Bool == true)

    let inventory = Data(#"{"ssh_hosts":["devbox",{"host":"kamils-macbook-pro.local"},"kamils-macbook-pro.local","-oProxyCommand=bad","bad host",{},42]}"#.utf8)
    precondition(overviewSSHHosts(inventory, excluding: "devbox") == ["kamils-macbook-pro.local"])
    precondition(overviewSSHHosts(Data("invalid".utf8), excluding: nil).isEmpty)
    precondition(overviewSSHHosts(Data(#"{"ssh_hosts":[{"host":"disabled","enabled":false},"enabled"]}"#.utf8), excluding: nil) == ["enabled"])
    precondition(overviewSSHHosts(Data(#"{"ssh_hosts":["one","two"]}"#.utf8), excluding: nil) == ["one", "two"])
    precondition(overviewRetryDelay(1) == 60)
    precondition(overviewRetryDelay(2) == 120)
    precondition(overviewRetryDelay(100) == 900)

    precondition(agentPathName("/home/server/worktree/") == "worktree")
    precondition(agentPathName("/") == "/")
    precondition(agentPathName("") == "")
    precondition(agentPathName("/unavailable-mount/project with spaces") == "project with spaces")
    let futureServer = Data(#"{"host":"server","observed_at":1e308,"agents":[],"warnings":[]}"#.utf8)
    precondition(AgentSnapshot.decode(futureServer) == nil)
    precondition(AgentSnapshot.decode(futureServer, allowClockSkew: true) != nil)
    precondition(agentRelativeTime(-Double.greatestFiniteMagnitude) == nil)
    precondition(agentRelativeTime(Double.greatestFiniteMagnitude) == "Clock ahead")
    precondition(agentRelativeTime(.nan) == nil)
    precondition(agentUpdatedTime(Double.greatestFiniteMagnitude) == "unavailable")
    let overview = makeAgentPreview()
    let local = overview.local!
    precondition(local.agents[0].sessionId == "session-codex")
    precondition(local.agents[0].cwdSource == "turn_context")
    precondition(overview.rows.count == 4 && overview.rows.allSatisfy { !$0.unattributed })
    precondition(overview.rows.filter { $0.stale }.count == 1)
    precondition(overview.rows.first { $0.stale }?.stateLabel == "Offline / stale")
    precondition(OverviewRow(agent: local.agents[0], host: "This Mac", local: true, stale: true).stateLabel == "Discovery stale")
    precondition(overview.summary.stringValue == "4 sessions")
    let remoteIndex = overview.displayIndex(for: overview.rows.first { !$0.local }!.key)!
    overview.table.selectRowIndexes(IndexSet(integer: remoteIndex), byExtendingSelection: false)
    overview.updateSelection()
    precondition(overview.grouping.superview == nil && overview.detailScroll.superview == nil)
    precondition(overview.table.numberOfColumns == 1 && overview.table.headerView == nil)
    func textIn(_ view: NSView) -> String {
        ([ (view as? NSTextField)?.stringValue ?? "" ] + view.subviews.map(textIn)).joined(separator: "\n")
    }
    let collapsed = overview.tableView(overview.table, viewFor: overview.table.tableColumns[0], row: remoteIndex) as! OverviewCell
    precondition(!textIn(collapsed).contains("PID:"))
    let same = overview.tableView(overview.table, viewFor: overview.table.tableColumns[0], row: remoteIndex)!
    precondition(same === collapsed)
    collapsed.rowButtons[0].performClick(nil)
    let expanded = overview.tableView(overview.table, viewFor: overview.table.tableColumns[0], row: remoteIndex) as! OverviewCell
    precondition(textIn(expanded).contains("PID:") && textIn(expanded).contains("session-codex"))
    precondition(overview.tableView(overview.table, heightOfRow: remoteIndex) > 112)
    expanded.rowButtons[0].performClick(nil)
    precondition(overview.tableView(overview.table, heightOfRow: remoteIndex) == 112)
    precondition(overview.performanceMetrics()["rebuild_ms"] != nil)
    do {
        let selected = overview.selectedRow()?.key
        let wasVisible = overview.window.isVisible
        let snapshot = try JSONSerialization.jsonObject(with: Data(overview.snapshotJSON().utf8)) as! [String: Any]
        precondition((snapshot["rows"] as? [[String: Any]])?.count == 4)
        precondition((snapshot["servers"] as? [[String: Any]])?.count == 1)
        precondition((snapshot["local"] as? [String: Any])?["agents"] is [[String: Any]])
        precondition(snapshot["observed_at"] != nil && snapshot["selected_row"] as? String == selected)
        precondition(overview.selectedRow()?.key == selected && overview.window.isVisible == wasVisible)
    } catch { preconditionFailure("Overview snapshot failed: \(error)") }
    overview.search.stringValue = "release"
    overview.rebuild()
    precondition(overview.rows.count == 1 && overview.rows[0].agent.state == "Idle")
    overview.search.stringValue = ""
    precondition(overview.filter.superview == nil && overview.summary.superview == nil)
    overview.search.stringValue = "Claude"
    overview.rebuild()
    precondition(overview.rows.count == 1 && overview.rows.allSatisfy { $0.agent.kind == "Claude" })
    overview.search.stringValue = ""
    overview.rebuild()
    let membership = Set(overview.rows.map(\.key))
    let selectedKey = overview.rows.first { $0.local && $0.agent.kind == "Claude" && $0.agent.sessionId != nil }!.key
    overview.table.selectRowIndexes(IndexSet(integer: overview.displayIndex(for: selectedKey)!), byExtendingSelection: false)
    for mode in 0..<3 {
        overview.grouping.selectedSegment = mode
        overview.rebuild()
        precondition(Set(overview.rows.map(\.key)) == membership)
        precondition(overview.selectedRow()?.key == selectedKey)
        let groupCount = overview.items.filter { if case .group = $0 { return true }; return false }.count
        precondition(groupCount == 2)
    }
    overview.grouping.selectedSegment = 0
    overview.rebuild()
    overview.collapsedGroups = Set(overview.rows.map { overview.groupIdentity($0).0 })
    overview.rebuild()
    precondition(Set(overview.rows.map(\.key)) == membership && overview.items.count == 2)
    precondition(overview.selectedRow() == nil)
    overview.collapsedGroups = []
    overview.search.stringValue = "no-such-agent"
    overview.rebuild()
    precondition(!overview.emptyState.isHidden && overview.emptyTitle.stringValue == "No matching agents")
    overview.search.stringValue = ""
    overview.rebuild()
    precondition(overview.emptyState.isHidden)
    precondition(overview.tableView(overview.table, viewFor: overview.table.tableColumns.first, row: -1) == nil)
    precondition(!overview.tableView(overview.table, shouldSelectRow: 10000))
    for _ in 0..<20 {
        overview.rebuild()
        for index in overview.items.indices {
            _ = overview.tableView(overview.table, viewFor: overview.table.tableColumns[0], row: index)
        }
    }
    let metrics = overview.performanceMetrics()
    print("Overview warm benchmark: \(metrics)")
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent("hey-boss-screenshots")
    do { try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true) }
    catch { print("Screenshot export unavailable: \(error)"); return overview }
    if let row = overview.rows.first(where: { $0.local && $0.agent.kind == "Codex" && $0.agent.sessionId != nil }) {
        let panel = overview.controlPanel(for: row)
        panel.perform = { _, _, completion in completion(["ok": true, "goal": ["status": "paused", "objective": "Build a native overview of running agents and their current projects"], "turnId": "preview-turn", "canSteer": true]) }
        panel.connect()
        overview.expandedAgents.insert(row.key); overview.rebuild()
    }
    for dark in [false, true] {
        overview.window.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
        let canvas = overview.window.contentView!
        canvas.layoutSubtreeIfNeeded()
        for row in overview.items.indices {
            for column in 0..<overview.table.numberOfColumns { _ = overview.table.view(atColumn: column, row: row, makeIfNecessary: true) }
        }
        let bitmap = canvas.bitmapImageRepForCachingDisplay(in: canvas.bounds)!
        canvas.cacheDisplay(in: canvas.bounds, to: bitmap)
        if let data = bitmap.representation(using: .png, properties: [:]) {
            do { try data.write(to: directory.appendingPathComponent("agents-overview-\(dark ? "dark" : "light").png")) }
            catch { print("Screenshot export failed: \(error)") }
        }
    }
    print("Passed: agent snapshot decoding, live/stale counts, task search, agent filter, safe remote selection")
    return overview
}

final class AgentPreviewController: NSObject {
    let overview: AgentsOverview
    let originalLocal: AgentSnapshot
    let originalRemote: [String: AgentSnapshot]
    var usingLive = false
    var serverConnected = false
    var pulse: Timer?
    init(_ overview: AgentsOverview) {
        self.overview = overview
        originalLocal = overview.local ?? AgentSnapshot(host: "Preview", observedAt: Date().timeIntervalSince1970, agents: [], warnings: [])
        originalRemote = overview.remote
        super.init()
        pulse = Timer.scheduledTimer(withTimeInterval: 15, repeats: true) { [weak self] _ in self?.renewFixture() }
    }
    deinit { pulse?.invalidate() }
    func renewFixture() {
        if usingLive { overview.scanLocal(); return }
        guard let local = overview.local else { return }
        let now = Date().timeIntervalSince1970
        overview.local = AgentSnapshot(host: local.host, observedAt: now, agents: local.agents, warnings: local.warnings)
        if serverConnected {
            overview.remote = overview.remote.mapValues { AgentSnapshot(host: $0.host, observedAt: now, agents: $0.agents, warnings: $0.warnings) }
        }
        overview.rebuild()
    }
    func menu() -> NSMenu {
        let root = NSMenu()
        let app = NSMenu(title: "Preview")
        app.addItem(withTitle: "Quit preview", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        let appItem = root.addItem(withTitle: "Preview", action: nil, keyEquivalent: "")
        appItem.submenu = app
        let view = NSMenu(title: "View")
        for (title, action) in [("Light appearance", #selector(light)), ("Dark appearance", #selector(dark)), ("System appearance", #selector(system)), ("Compact window", #selector(compact)), ("Default window", #selector(normal)), ("Wide window", #selector(wide))] {
            view.addItem(withTitle: title, action: action, keyEquivalent: "").target = self
        }
        root.addItem(withTitle: "View", action: nil, keyEquivalent: "").submenu = view
        let fixtures = NSMenu(title: "Fixtures")
        for (title, action) in [("Standard sessions", #selector(standard)), ("Connected server", #selector(connected)), ("Many sessions", #selector(many)), ("No sessions", #selector(empty)), ("Live local sessions", #selector(live))] {
            fixtures.addItem(withTitle: title, action: action, keyEquivalent: "").target = self
        }
        root.addItem(withTitle: "Fixtures", action: nil, keyEquivalent: "").submenu = fixtures
        return root
    }
    @objc func live() {
        usingLive = true
        overview.local = nil
        overview.search.stringValue = ""
        overview.filter.selectedSegment = 0
        overview.remote = [:]
        overview.scanLocal()
    }
    @objc func light() { overview.window.appearance = NSAppearance(named: .aqua) }
    @objc func dark() { overview.window.appearance = NSAppearance(named: .darkAqua) }
    @objc func system() { overview.window.appearance = nil }
    @objc func compact() { overview.window.setContentSize(NSSize(width: 1000, height: 620)) }
    @objc func normal() { overview.window.setContentSize(NSSize(width: 1240, height: 760)) }
    @objc func wide() { overview.window.setContentSize(NSSize(width: 1440, height: 850)) }
    @objc func standard() {
        usingLive = false
        serverConnected = false
        overview.local = AgentSnapshot(host: originalLocal.host, observedAt: Date().timeIntervalSince1970, agents: originalLocal.agents, warnings: originalLocal.warnings)
        overview.remote = originalRemote
        overview.search.stringValue = ""
        overview.filter.selectedSegment = 0
        overview.collapsedGroups = []
        overview.rebuild()
    }
    @objc func connected() {
        standard()
        serverConnected = true
        for snapshot in originalRemote.values { overview.receive(snapshot) }
    }
    @objc func many() {
        standard()
        var agents: [AgentInfo] = []
        guard !originalLocal.agents.isEmpty else { empty(); return }
        for index in 0..<24 {
            let source = originalLocal.agents[index % originalLocal.agents.count]
            agents.append(AgentInfo(id: "many-\(index)", pid: UInt32(100 + index), kind: source.kind, cwd: source.cwd, sessionId: source.sessionId == nil ? nil : "session-\(index)", task: source.task, activity: source.activity, state: source.state, updatedAt: source.updatedAt, evidence: source.evidence, update: source.update, activityAt: source.activityAt, git: source.git))
        }
        overview.local = AgentSnapshot(host: originalLocal.host, observedAt: Date().timeIntervalSince1970, agents: agents, warnings: [])
        overview.rebuild()
    }
    @objc func empty() {
        usingLive = false
        serverConnected = false
        overview.search.stringValue = ""
        overview.local = AgentSnapshot(host: originalLocal.host, observedAt: Date().timeIntervalSince1970, agents: [], warnings: [])
        overview.remote = [:]
        overview.rebuild()
    }
}

func auditHostPressure() {
    let root = URL(fileURLWithPath: FileManager.default.currentDirectoryPath).appendingPathComponent(".pressure-audit-" + UUID().uuidString)
    try! FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try! FileManager.default.removeItem(at: root) }
    let path = root.appendingPathComponent("history.db").path
    var store = try! Store(path)
    store.notificationsMuted = { false }
    var shown: [Record] = [], removed: [String] = []
    store.show = { shown.append($0) }; store.removeMany = { removed += $0 }
    let cpu = HostPressureNotice(host: "node-a", label: "test-machine", kinds: ["cpu"], since: 100)
    try! store.synchronizePressure([cpu, cpu])
    let original = shown.last!
    for _ in 0..<10 { try! store.synchronizePressure([cpu]) }
    precondition(shown.count == 1 && (try! store.database.pendingCount()) == 1, "Repeated samples must not duplicate or redraw")
    precondition(original.autoclose == nil, "Live warnings cannot expire on a timer")
    let ui = Interface(present: false)
    ui.add(original)
    precondition(ui.cards.count == 1 && ui.cards[0].timer == nil)
    var fixes = 0, dismissals = 0
    var finishFix: ((URL?) -> Void)?
    let conversation = URL(string: "http://hey-boss.test/agents/session#host=node-a&run=native:repair-session")!
    var opened: [URL] = []
    let fixCard = Card(original, open: {}, openURL: { opened.append($0) }, fixPressure: { completion in fixes += 1; finishFix = completion }, complete: { _, _ in dismissals += 1 })
    precondition(fixCard.link?.title == "Sending…" && !fixCard.link!.isEnabled)
    fixCard.pressureDelivery(nil)
    fixCard.link!.invoke(); fixCard.link!.invoke()
    precondition(fixes == 1 && dismissals == 0 && !fixCard.link!.isEnabled)
    finishFix!(nil)
    precondition(fixCard.link!.title == "Retry fix" && fixCard.link!.isEnabled)
    fixCard.link!.invoke(); finishFix!(conversation)
    precondition(fixes == 2 && dismissals == 0 && fixCard.link!.title == "View conversation")
    fixCard.link!.invoke()
    precondition(opened == [conversation] && fixes == 2 && dismissals == 0, "Opening the conversation neither dismisses the warning nor launches another agent")

    let fakeCLI = root.appendingPathComponent("cli")
    try! """
    #!/bin/sh
    cd "$(dirname "$0")"
    printf '%s\\n' "$*" >> calls
    cat > input.json
    printf '{"ok":true,"status":"accepted","host":"node-a","session":"repair-session"}\\n'
    """.write(to: fakeCLI, atomically: true, encoding: .utf8)
    try! FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: fakeCLI.path)
    let repair = HostPressureRepair(cli: fakeCLI.path)
    var sent = false
    repair.send(original) { sent = $0 == conversation }
    let deadline = Date().addingTimeInterval(5)
    while !sent && Date() < deadline { RunLoop.current.run(until: Date().addingTimeInterval(0.01)) }
    precondition(sent, "Fix dispatch must complete without blocking the UI")
    repair.send(original)
    repair.queue.sync {}
    let calls = try! String(contentsOf: root.appendingPathComponent("calls"), encoding: .utf8)
    precondition(calls == "health repair\n", "Repeated samples cannot submit duplicate follow-ups")
    let input = try! JSONSerialization.jsonObject(with: Data(contentsOf: root.appendingPathComponent("input.json"))) as! [String: String]
    precondition(input == ["host": cpu.host, "request_id": cpu.episode, "heading": original.heading, "message": original.question], "Dispatch must preserve the exact displayed warning")
    if let directory = ProcessInfo.processInfo.environment["HEY_BOSS_AUDIT_SNAPSHOT_DIR"] {
        for dark in [false, true] {
            let card = Card(original, open: {}, openURL: { _ in }, complete: { _, _ in })
            card.pressureDelivery(conversation)
            card.configure(grouped: false)
            let canvas = AuditCanvas(frame: NSRect(x: 0, y: 0, width: card.view.frame.width + 32, height: card.view.frame.height + 32))
            card.view.frame.origin = NSPoint(x: 16, y: 16); card.view.drawsSurface = false; canvas.addSubview(card.view)
            let window = NSWindow(contentRect: canvas.bounds, styleMask: [.borderless], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false; window.contentView = canvas; window.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
            canvas.layoutSubtreeIfNeeded()
            let bitmap = canvas.bitmapImageRepForCachingDisplay(in: canvas.bounds)!
            canvas.cacheDisplay(in: canvas.bounds, to: bitmap)
            try! bitmap.representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: directory).appendingPathComponent("pressure-\(dark ? "dark" : "light").png"))
            window.close()
        }
    }
    store = try! Store(path); store.notificationsMuted = { false }; store.show = { shown.append($0) }; store.removeMany = { removed += $0 }
    store.restore()
    precondition(shown.count == 1, "Restart must not flash a stale warning")
    try! store.synchronizePressure([cpu])
    precondition(shown.count == 2 && shown.last!.taskID == original.taskID, "Fresh state restores the same card")
    let memory = HostPressureNotice(host: "node-a", label: "test-machine", kinds: ["memory"], since: 120)
    try! store.synchronizePressure([memory])
    precondition(removed.contains(original.taskID) && (try! store.database.get(original.taskID)).status == "ok")
    precondition((try! store.database.pendingCount()) == 1 && shown.last!.pressureEpisode == memory.episode)
    try! store.dismissRecords([shown.last!.taskID])
    let count = shown.count
    try! store.synchronizePressure([memory])
    store = try! Store(path); store.notificationsMuted = { false }; store.show = { shown.append($0) }
    try! store.synchronizePressure([memory])
    precondition(shown.count == count, "Manual dismissal lasts through restarts for this episode")
    try! store.synchronizePressure([])
    let recurrence = HostPressureNotice(host: "node-a", label: "test-machine", kinds: ["memory"], since: 200)
    let other = HostPressureNotice(host: "node-b", label: "other-machine", kinds: ["disk"], since: 200)
    try! store.synchronizePressure([recurrence, other])
    precondition((try! store.database.pendingCount()) == 2)
    try! store.synchronizePressure([other])
    precondition((try! store.database.pending()).map(\.pressureHost) == ["node-b"], "Recovery clears only the recovered machine")
    try! store.synchronizePressure([])
    precondition((try! store.database.pendingCount()) == 0)
    try! store.synchronizePressure([other])
    precondition((try! store.database.pendingCount()) == 1, "Fresh telemetry restores an automatically hidden episode")
    try! store.synchronizePressure([])
    let receiver = HostPressureNotifications()
    var notices: [HostPressureNotice] = []
    receiver.update = { notices = $0 }
    func sample(_ kinds: [String], at: Double) -> [String: Any] {
        ["machines": [["node":"node-a", "hostname":"test-machine", "state":"connected", "pressure":["kinds":kinds, "since":100.0, "observed_at":at]]]]
    }
    let start = receiver.started
    receiver.receive(sample(["cpu"], at: 100), now: start, wallTime: 100)
    precondition(notices.count == 1)
    receiver.receive(nil, now: start + 10, wallTime: 110)
    precondition(notices.count == 1, "Brief disconnection must not flicker")
    receiver.receive(sample(["cpu"], at: 100), now: start + 20, wallTime: 120)
    receiver.receive(sample(["cpu"], at: 100), now: start + 31, wallTime: 131)
    precondition(notices.isEmpty, "Stale samples cannot keep a warning open")
    receiver.receive(sample(["cpu"], at: 140), now: start + 40, wallTime: 140)
    receiver.receive(sample([], at: 145), now: start + 45, wallTime: 145)
    precondition(notices.isEmpty, "Confirmed recovery immediately dismisses")
    var automatic: [Record] = []
    store.pressureWarning = { automatic.append($0) }
    for kind in ["cpu", "memory", "io", "disk"] {
        let notice = HostPressureNotice(host: "node-c", label: "devboxkjopek", kinds: [kind], since: 300)
        try! store.synchronizePressure([notice])
        precondition(automatic.last!.question == notice.message && automatic.last!.title == notice.title)
    }
    precondition(automatic.count == 4 && automatic.last!.title == "Low disk space", "All generated pressure warnings automatically reach the repair dispatcher")
    print("PASS host pressure: automatic dispatch for all warning kinds, retry, exact prompt payload, follow-up deduplication, replacement, recovery, recurrence, restart, dismissal, stale samples, and persistent cards")
}

/// Exercise the native receiver, including its durable state and actual reply sockets.
func auditNotificationReplay() {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("hb-replay-" + UUID().uuidString)
    try! FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try! FileManager.default.removeItem(at: root) }
    let path = root.appendingPathComponent("history.db").path
    var store = try! Store(path)
    var shown: [Record] = []
    store.show = { shown.append($0) }
    func request(_ kind: String, id: String? = nil) -> [String: Any] {
        var body: [String: Any] = ["command":kind, "project":"Replay test", "title":"Delivery recovered", "question":"Synthetic notification", "description":"Connection restored", "source_host":"audit.test", "sync":false]
        if let id { body["task_id"] = id }
        if kind == "ask" { body["options"] = ["Continue", "Cancel"] }
        return body
    }
    func call(_ body: [String: Any]) -> [String: Any] {
        var peers: [Int32] = [0, 0]
        precondition(socketpair(AF_UNIX, SOCK_STREAM, 0, &peers) == 0)
        let reader = FileHandle(fileDescriptor: peers[1], closeOnDealloc: true)
        let decoded = try! JSONDecoder().decode(Request.self, from: JSONSerialization.data(withJSONObject: body))
        store.handle(decoded, Reply(peers[0]))
        return try! JSONSerialization.jsonObject(with: reader.readToEnd()!) as! [String: Any]
    }
    for kind in ["alert", "update", "ask"] {
        let body = request(kind, id: "stable-" + kind)
        let first = call(body)
        let count = shown.count
        let retry = call(body)
        precondition(first["task_id"] as? String == retry["task_id"] as? String, "Replay must return the original native ID")
        precondition(shown.count == count, "Replay must not present again")
        precondition((try! store.database.pendingCount()) == count)
    }
    let question = request("ask", id: "stable-ask")
    let id = call(question)["task_id"] as! String
    try! store.finish(id, "Continue")
    // Mutable record fields (answers, comments, presentation) are not the request fingerprint.
    var sync = question; sync["sync"] = true
    precondition(call(sync)["result"] as? String == "Continue")
    store = try! Store(path)
    store.show = { shown.append($0) }
    precondition(call(question)["task_id"] as? String == id)
    precondition(call(sync)["result"] as? String == "Continue")
    for kind in ["alert", "update"] { _ = call(request(kind, id: "stable-" + kind)) }
    precondition(shown.count == 3, "Restarted receiver must not present a replay")
    var restored: [String] = []
    store.show = { restored.append($0.taskID) }; store.restore()
    precondition(restored.count == 2, "Startup restores only the two pending notices")
    for kind in ["alert", "update", "ask"] { _ = call(request(kind, id: "stable-" + kind)) }
    precondition(restored.count == 2, "Replays must not present another copy after startup restoration")
    store.show = { shown.append($0) }
    let cancelled = request("ask", id: "cancelled")
    let cancelledID = call(cancelled)["task_id"] as! String
    try! store.dismissRecords([cancelledID])
    store = try! Store(path); store.show = { shown.append($0) }
    var cancelledSync = cancelled; cancelledSync["sync"] = true
    precondition(call(cancelledSync)["status"] as? String == "cancelled")
    // Every user-visible payload change must conflict, including identity/provenance.
    for (key, value) in [("question", "Changed"), ("title", "Changed"), ("project", "Other"), ("description", "Changed"), ("command", "update"), ("icon", "warning"), ("document_name", "other.md")] {
        var conflict = question; conflict[key] = value
        precondition(call(conflict)["status"] as? String == "error", "Conflicting \(key) accepted")
    }
    for (key, value) in [("options", ["Different"] as Any), ("autoclose", 10 as Any), ("comments_enabled", true as Any), ("issue", ["project":"named:Other", "number":1] as Any)] {
        var conflict = question; conflict[key] = value
        precondition(call(conflict)["status"] as? String == "error", "Conflicting \(key) accepted")
    }
    var other = question; other["source_host"] = "second.test"
    precondition(call(other)["task_id"] as? String != id, "Different machines must have separate ID scopes")
    let anonymous = request("alert")
    precondition(call(anonymous)["task_id"] as? String != call(anonymous)["task_id"] as? String)
    let beforeFailure = try! store.database.inboxRows().count
    try! store.database.execute("CREATE TRIGGER reject_receipt BEFORE INSERT ON notification_receipts WHEN NEW.request_id='atomic-failure' BEGIN SELECT RAISE(ABORT, 'synthetic receipt failure'); END")
    precondition(call(request("alert", id: "atomic-failure"))["status"] as? String == "error")
    precondition((try! store.database.inboxRows().count) == beforeFailure && shown.count == beforeFailure)
    try! store.database.execute("DROP TRIGGER reject_receipt")
    _ = call(request("alert", id: "atomic-failure"))
    precondition((try! store.database.inboxRows().count) == beforeFailure + 1)
    // Two synchronous retries both receive the answer from one presentation.
    var pendingSync = request("ask", id: "sync-waiters"); pendingSync["sync"] = true
    var readers: [FileHandle] = []
    for _ in 0..<2 {
        var peers: [Int32] = [0, 0]
        precondition(socketpair(AF_UNIX, SOCK_STREAM, 0, &peers) == 0)
        readers.append(FileHandle(fileDescriptor: peers[1], closeOnDealloc: true))
        store.handle(try! JSONDecoder().decode(Request.self, from: JSONSerialization.data(withJSONObject: pendingSync)), Reply(peers[0]))
    }
    let waitingID = shown.last!.taskID
    precondition(store.waiters[waitingID]?.count == 2)
    try! store.finish(waitingID, "Continue")
    for reader in readers {
        let answer = try! JSONSerialization.jsonObject(with: reader.readToEnd()!) as! [String: Any]
        precondition(answer["task_id"] as? String == waitingID && answer["result"] as? String == "Continue")
    }
    let beforeSecret = try! store.database.inboxRows().count
    _ = call(["command":"secret", "task_id":"never-persist", "sync":false])
    precondition((try! store.database.inboxRows().count) == beforeSecret)
    print("Passed: native replay IDs, no duplicate presentation, restart, terminal questions, payload conflicts, source isolation, anonymous callers and secret exclusion")
    auditCompanionNotificationReplay()
}

func auditCompanionNotificationReplay(page: Bool = false) {
    // Keep Unix socket paths below Darwin's 104-byte limit.
    let root = URL(fileURLWithPath: FileManager.default.currentDirectoryPath).appendingPathComponent(".replay-" + String(UUID().uuidString.prefix(8)))
    try! FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try! FileManager.default.removeItem(at: root) }
    try! Data("1".utf8).write(to: root.appendingPathComponent("bridge-protocol"))
    func socketAt(_ name: String, listen: Bool = false) -> Int32 {
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        precondition(fd >= 0)
        var address = sockaddr_un(); address.sun_family = sa_family_t(AF_UNIX)
        let path = root.appendingPathComponent(name).path.utf8CString
        precondition(path.count <= MemoryLayout.size(ofValue: address.sun_path))
        withUnsafeMutableBytes(of: &address.sun_path) { target in target.copyBytes(from: path.map { UInt8(bitPattern: $0) }) }
        let result = withUnsafePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                listen ? Darwin.bind(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) : Darwin.connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        if result != 0 { Darwin.close(fd); return -1 }
        if listen { precondition(Darwin.listen(fd, 16) == 0) }
        return fd
    }
    func write(_ fd: Int32, _ body: [String: Any]) {
        let data = try! JSONSerialization.data(withJSONObject: body)
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: false)
        try! handle.write(contentsOf: data)
        precondition(shutdown(fd, SHUT_WR) == 0)
    }
    let broker = Process()
    broker.executableURL = URL(fileURLWithPath: ProcessInfo.processInfo.environment["HEY_BOSS_CLI_PATH"] ?? FileManager.default.currentDirectoryPath + "/target/debug/hey-boss")
    broker.arguments = ["companion", "serve", "--state", root.path]
    try! broker.run()
    defer { broker.terminate(); broker.waitUntilExit() }
    let deadline = Date().addingTimeInterval(10)
    while true {
        let fd = socketAt("daemon.sock")
        if fd >= 0 { Darwin.close(fd); break }
        precondition(Date() < deadline, "Companion startup timed out")
        Thread.sleep(forTimeInterval: 0.02)
    }
    for kind in ["alert", "update", "ask"] {
        let fd = socketAt("daemon.sock"); precondition(fd >= 0)
        write(fd, ["command":kind, "project":"Replay test", "title":kind.capitalized + " recovered", "question":"Synthetic lost acknowledgement", "description":"One notification after reconnect", "sync":false, "page":page])
        let response = try! JSONSerialization.jsonObject(with: readRequest(fd)) as! [String: Any]
        Darwin.close(fd)
        precondition(response["task_id"] != nil && response["status"] as? String != "error")
    }
    let listener = socketAt("bridge.sock", listen: true); precondition(listener >= 0)
    defer { Darwin.close(listener) }
    let path = root.appendingPathComponent("history.db").path
    var store = try! Store(path)
    store.notificationsMuted = { page }
    var shown: [Record] = []
    store.show = { shown.append($0) }
    var accepted: [String: String] = [:], attempts: [String: Int] = [:]
    while attempts.values.reduce(0, +) < 6 {
        var ready = pollfd(fd: listener, events: Int16(POLLIN), revents: 0)
        precondition(poll(&ready, 1, 15000) > 0, "Companion replay timed out")
        let fd = accept(listener, nil, nil); precondition(fd >= 0)
        let data = try! readRequest(fd)
        let request = try! JSONDecoder().decode(Request.self, from: data)
        if request.command == "agents_snapshot" {
            write(fd, ["task_id":"agents", "status":"ok"]); Darwin.close(fd); continue
        }
        var peers: [Int32] = [0, 0]
        precondition(socketpair(AF_UNIX, SOCK_STREAM, 0, &peers) == 0)
        store.handle(request, Reply(peers[0]))
        let response = try! JSONSerialization.jsonObject(with: readRequest(peers[1])) as! [String: Any]
        Darwin.close(peers[1])
        if ["alert", "update", "ask"].contains(request.command) {
            let key = request.task_id!
            attempts[key, default: 0] += 1
            let id = response["task_id"] as! String
            if attempts[key] == 1 {
                accepted[key] = id
                // Native persistence succeeded, but the bridge disconnects without its ack.
                Darwin.close(fd)
                // Reopen the actual native DB before the broker's reconnect/retry.
                store = try! Store(path); store.show = { shown.append($0) }
                store.notificationsMuted = { page }
                continue
            }
            precondition(id == accepted[key], "Broker retry created another native record")
        }
        write(fd, response); Darwin.close(fd)
    }
    precondition(attempts.count == 3 && attempts.values.allSatisfy { $0 == 2 })
    precondition(shown.count == 3 && Set(shown.map(\.taskID)).count == 3)
    precondition(shown.allSatisfy { ($0.page == true) == page })
    precondition((try! store.database.inboxRows()).count == 3)
    print("Passed: real companion → native Store, lost ack, reconnect and receiver restart: three commands, three rows, three presentations")
    auditReplayPresentation(shown, store: store)
}

func auditReplayPresentation(_ rows: [Record], store: Store) {
    let directory = ProcessInfo.processInfo.environment["HEY_BOSS_AUDIT_SNAPSHOT_DIR"]
    let ui = Interface(present: false)
    ui.notificationsMuted = { rows.allSatisfy { $0.page == true } }
    defer { ui.stack.orderOut(nil); ui.question.orderOut(nil) }
    ui.onComplete = { id, answer in try! store.finish(id, answer); ui.remove(id) }
    ui.onPresented = { store.presented($0, $1) }
    for row in rows { ui.add(row) }
    ui.layout()
    RunLoop.main.run(until: Date().addingTimeInterval(0.15))
    precondition(ui.cards.count == 2 && ui.current?.kind == "prompt")
    func snapshot(_ name: String, _ window: NSWindow) {
        guard let directory else { return }
        try! FileManager.default.createDirectory(atPath: directory, withIntermediateDirectories: true)
        // Offscreen AppKit cannot capture compositor glass. Render the same native
        // controls and geometry over the solid backing used by other visual audits.
        let preview = Interface(present: false)
        for card in ui.cards { preview.add(card.row) }
        if let current = ui.current { preview.add(current) }
        preview.layout()
        let source = window === ui.stack ? preview.stack : preview.question
        let canvas = AuditCanvas(frame: source.contentView!.bounds.insetBy(dx: -8, dy: -8))
        canvas.setBoundsOrigin(.zero)
        let surfaces: [Surface] = window === ui.stack ? [preview.stackToolbar] + preview.cards.map(\.view) : [source.contentView as! Surface]
        let frames = surfaces.map { $0.convert($0.bounds, to: source.contentView) }
        for (surface, frame) in zip(surfaces, frames) {
            surface.drawsSurface = false; canvas.addSubview(surface)
            surface.frame = frame.offsetBy(dx: 8, dy: 8)
            precondition(canvas.bounds.contains(surface.frame), "Replay capture clips a control")
        }
        let capture = NSWindow(contentRect: canvas.bounds, styleMask: [.borderless], backing: .buffered, defer: false)
        capture.isReleasedWhenClosed = false; capture.contentView = canvas; capture.appearance = window.appearance
        defer { capture.close(); preview.stack.orderOut(nil); preview.question.orderOut(nil) }
        canvas.layoutSubtreeIfNeeded()
        let bitmap = canvas.bitmapImageRepForCachingDisplay(in: canvas.bounds)!
        canvas.cacheDisplay(in: canvas.bounds, to: bitmap)
        try! bitmap.representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: directory).appendingPathComponent(name + ".png"))
    }
    for dark in [false, true] {
        let mode = dark ? "dark" : "light"
        ui.stack.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
        ui.question.appearance = ui.stack.appearance
        snapshot("replay-notifications-" + mode, ui.stack)
        snapshot("replay-question-" + mode, ui.question)
    }
    ui.field!.stringValue = "Synthetic answer"
    ui.buttons[0].performClick(nil)
    RunLoop.main.run(until: Date().addingTimeInterval(0.15))
    precondition(ui.current == nil)
    precondition((try! store.database.get(rows.last!.taskID)).result == "Synthetic answer")
    var approval = Record(taskID: "visual-approval", kind: "approval", question: "Choose the synthetic test result", project: "Replay test", title: "Reconnected question", description: "Only one approval is shown", options: ["Continue", "Cancel"], autoclose: nil, linkURL: nil, linkLabel: nil, createdAt: Date().timeIntervalSince1970, presentedAt: nil, expiresAt: nil, status: "pending", result: nil, origin: nil)
    approval.page = rows.first?.page
    try! store.database.save(approval); ui.add(approval)
    for dark in [false, true] {
        ui.question.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
        snapshot("replay-approval-" + (dark ? "dark" : "light"), ui.question)
    }
    ui.buttons.first { $0.title == "Continue" }!.performClick(nil)
    RunLoop.main.run(until: Date().addingTimeInterval(0.15))
    precondition(ui.current == nil && (try! store.database.get(approval.taskID)).result == "Continue")
    print("Passed: native notification stack, free-text and approval interaction, light/dark presentation and terminal dismissal")
}

func auditResilience(root: URL) {
    precondition(notificationTimerInterval(autoclose: 10, expiry: nil, now: 100) == 10)
    precondition(notificationTimerInterval(autoclose: 10, expiry: 105, now: 100) == 5)
    precondition(notificationTimerInterval(autoclose: 10, expiry: Double.greatestFiniteMagnitude, now: 100) == 10)
    precondition(notificationTimerInterval(autoclose: 10, expiry: .infinity, now: 100) == 10)
    precondition(notificationTimerInterval(autoclose: 10, expiry: -Double.greatestFiniteMagnitude, now: 100) == 0.001)
    for invalid in [Double.nan, Double.infinity, -1, 0, Double.greatestFiniteMagnitude] {
        precondition(notificationTimerInterval(autoclose: invalid, expiry: nil, now: 100) == nil)
    }

    let store = try! Store(root.appendingPathComponent("resilience.db").path)
    let bannerStore = try! Store(root.appendingPathComponent("banner-ux.db").path)
    let bannerJSON: [String: Any] = ["taskID":"hidden-banner","kind":"update","question":"Report","project":"Synthetic","title":"Unread update","description":"Ready","options":[],"createdAt":100,"status":"pending"]
    var hidden = try! JSONDecoder().decode(Record.self, from: JSONSerialization.data(withJSONObject: bannerJSON))
    hidden.bannerHidden = true // Legacy unread banner hidden by the old timer.
    try! bannerStore.database.save(hidden)
    var restoredBanners: [String] = []
    bannerStore.show = { restoredBanners.append($0.taskID) }
    bannerStore.restore()
    precondition(restoredBanners == [hidden.taskID])
    let retained = try! bannerStore.database.get(hidden.taskID)
    precondition(retained.status == "pending" && retained.bannerHidden == false)
    let inboxUI = Interface(present: false)
    inboxUI.add(retained)
    precondition(inboxUI.cards.count == 1 && inboxUI.cards[0].timer == nil)
    func rejected(_ body: [String: Any]) {
        var fds: [Int32] = [0, 0]
        precondition(socketpair(AF_UNIX, SOCK_STREAM, 0, &fds) == 0)
        let request = try! JSONDecoder().decode(Request.self, from: JSONSerialization.data(withJSONObject: body))
        store.handle(request, Reply(fds[0]))
        let handle = FileHandle(fileDescriptor: fds[1], closeOnDealloc: true)
        let response = try! JSONDecoder().decode([String: String].self, from: handle.readToEnd()!)
        precondition(response["status"] == "error")
    }
    rejected(["command": "unknown", "sync": false])
    rejected(["command": "status", "task_id": "missing", "sync": false])
    rejected(["command": "alert", "sync": false])
    rejected(["command": "alert", "project": "Test", "title": "Test", "question": "Test", "link_url": "javascript:alert(1)", "link_label": "Open", "sync": false])
    rejected(["command": "alert", "project": "Test", "title": "Test", "question": "Test", "autoclose": -1, "sync": false])
    rejected(["command": "alert", "project": "Test", "title": "Test", "question": "Test", "autoclose": 1e308, "sync": false])
    try! store.database.execute("INSERT INTO dialogs VALUES ('damaged', 'pending', 'broken json')")
    precondition((try! store.database.pending()).isEmpty)
    do { _ = try Database(root.appendingPathComponent("missing/history.db").path); preconditionFailure("Unavailable storage accepted") } catch {}
    let incompatible = root.appendingPathComponent("incompatible.db").path
    do {
        let seed = try! Database(incompatible)
        try! seed.execute("DROP TABLE dialogs; CREATE TABLE dialogs (unexpected TEXT)")
    }
    for _ in 0..<3 {
        do { _ = try Database(incompatible); preconditionFailure("Incompatible schema accepted") } catch {}
    }
    try! store.database.execute("PRAGMA query_only=ON")
    rejected(["command": "alert", "project": "Test", "title": "Test", "question": "Test", "sync": false])
    try! store.database.execute("PRAGMA query_only=OFF")
    precondition((try! store.database.pending()).isEmpty)
    print("Passed: malformed requests, missing tasks, unsafe links, invalid expiry, damaged history, unavailable/read-only storage remain recoverable")
}

func auditConnectionSettings() {
    for domain in ["", ".example.net", "example..net", "-example.net", "example-.net", "example net", String(repeating: "a", count: 64) + ".net"] {
        precondition(ConnectionPreferences(host: "devbox", vpnDomain: domain, enabled: true).validationError != nil)
    }
    precondition(ConnectionPreferences(host: "user@devbox", vpnDomain: "example.net.", enabled: true).validationError == nil)
    precondition(connectionStateDescription(["state":"waiting-for-vpn"], host: "devbox") == "Waiting for VPN")
    precondition(connectionStateDescription(["state":"backoff","retry_at":Double.greatestFiniteMagnitude], host: "devbox").contains("waiting to retry"))
    var calls: [ConnectionPreferences] = []
    var completion: ((String?) -> Void)?
    let settings = ConnectionSettingsController(preferences: ConnectionPreferences(host: "devbox", vpnDomain: "example.net", enabled: true), status: "Automatic connection paused", preview: true) { preferences, callback in
        calls.append(preferences); completion = callback
    }
    settings.host.stringValue = "-bad"
    settings.save()
    precondition(calls.isEmpty && !settings.saving)
    settings.host.stringValue = " devbox "
    settings.vpnDomain.stringValue = " Example.net "
    settings.save()
    settings.save()
    precondition(calls.count == 1 && settings.saving && !settings.saveButton.isEnabled)
    precondition(calls[0].host == "devbox" && calls[0].vpnDomain == "example.net")
    completion?("Synthetic save failure")
    precondition(!settings.saving && settings.saveButton.isEnabled && settings.feedback.stringValue == "Synthetic save failure")
    settings.save()
    completion?(nil)
    completion?("Late duplicate callback")
    precondition(settings.feedback.stringValue.contains("no changes applied"))
    print("Passed: native connection settings, DNS/host validation, normalized inputs, save errors, duplicate callbacks, preview isolation")
}

func waitForNativeReader(_ reader: Preview) {
    let deadline = Date().addingTimeInterval(25)
    while !reader.readerLoaded && Date() < deadline { RunLoop.main.run(until:Date().addingTimeInterval(0.01)) }
    precondition(reader.readerLoaded,"Native Markdown renderer did not finish")
}
func auditNativeMarkdownReader(sample: Record) {
    let source = "---\ntitle: Hidden\n---\n\n# Report 🌍\n\n| Name | Value |\n|---|---:|\n| alpha | 2 |\n\n- [x] **Done**\n  - Nested\n\n> [!WARNING]\n> Review carefully.\n\n```rust\nlet first = true;\n    let next = 2;\n```\n\n<script>literal HTML</script>"
    let row = Record(taskID:"native-reader-audit",kind:"update",question:source,project:"Synthetic",title:"Native Markdown",description:"Fixture",options:[],autoclose:nil,linkURL:nil,linkLabel:nil,createdAt:0,presentedAt:nil,expiresAt:nil,status:"pending",result:nil,origin:nil)
    let start = ProcessInfo.processInfo.systemUptime
    let reader = Preview(row,openURL:{ _ in })
    func snapshot(_ name: String) {
        guard let directory = ProcessInfo.processInfo.environment["HEY_BOSS_AUDIT_SNAPSHOT_DIR"], let view = reader.contentView else { return }
        try! FileManager.default.createDirectory(atPath:directory,withIntermediateDirectories:true)
        view.layoutSubtreeIfNeeded(); view.displayIfNeeded()
        let bitmap = view.bitmapImageRepForCachingDisplay(in:view.bounds)!
        view.cacheDisplay(in:view.bounds,to:bitmap)
        try! bitmap.representation(using:.png,properties:[:])!.write(to:URL(fileURLWithPath:directory).appendingPathComponent(name+".png"))
    }
    precondition(reader.loadingView != nil && reader.text.string.isEmpty && reader.fallbackScroll!.isHidden,"Never expose an intermediate document")
    reader.makeKeyAndOrderFront(nil)
    snapshot("native-markdown-loading")
    waitForNativeReader(reader)
    precondition(reader.loadingView == nil && !reader.fallbackScroll!.isHidden)
    precondition(!reader.contentView!.subviews.contains { $0 is WKWebView },"Document rendering must be native")
    let storage = reader.text.textStorage!
    precondition(storage.string.contains("Report 🌍") && !storage.string.contains("title: Hidden"))
    precondition(storage.string.contains("☑\tDone") && storage.string.contains("Nested"))
    precondition(storage.string.contains("Warning") && storage.string.contains("<script>literal HTML</script>"))
    var table = false, highlighted = false
    storage.enumerateAttributes(in:NSRange(location:0,length:storage.length)) { attributes, _, _ in
        if (attributes[.paragraphStyle] as? NSParagraphStyle)?.textBlocks.contains(where: { $0 is NSTextTableBlock }) == true { table = true }
        if attributes[.nativeCode] as? Bool == true && attributes[.foregroundColor] as? NSColor == .systemPurple { highlighted = true }
    }
    precondition(table && highlighted,"Native tables and highlighted code must retain their structure")
    for phrase in ["Review carefully.", "let first = true;"] {
        let range = (storage.string as NSString).range(of:phrase)
        let layout = reader.text.layoutManager!, container = reader.text.textContainer!
        let glyphs = layout.glyphRange(forCharacterRange:range,actualCharacterRange:nil)
        let bounds = layout.boundingRect(forGlyphRange:glyphs,in:container)
        precondition(bounds.height < 50 && bounds.width > 80,"Native blocks must use the available width: \(phrase) \(bounds)")
    }
    reader.appearance = NSAppearance(named:.aqua); snapshot("native-markdown-light")
    reader.appearance = NSAppearance(named:.darkAqua); snapshot("native-markdown-dark")
    let pasteboard = NSPasteboard(name:.init("hey-boss-copy-audit-"+UUID().uuidString))
    defer { pasteboard.releaseGlobally() }
    reader.text.copyPasteboard = pasteboard
    reader.makeFirstResponder(reader.text)
    let code = "let first = true;\n    let next = 2;\n"
    reader.text.setSelectedRange((storage.string as NSString).range(of:code))
    let copy = NSEvent.keyEvent(with:.keyDown,location:.zero,modifierFlags:.command,timestamp:0,windowNumber:reader.windowNumber,context:nil,characters:"c",charactersIgnoringModifiers:"c",isARepeat:false,keyCode:8)!
    precondition(reader.performKeyEquivalent(with:copy),"Command-C must reach the native selection")
    precondition(pasteboard.string(forType:.string) == code,"Copy changed code indentation or newlines")
    precondition(pasteboard.data(forType:.rtf) != nil,"Copy must include rich text")
    let cells = "Name\nValue\nalpha\n2\n"
    reader.text.setSelectedRange((storage.string as NSString).range(of:cells))
    reader.text.copy(nil)
    precondition(pasteboard.string(forType:.string) == "Name\tValue\nalpha\t2\n","Table selection must paste as TSV")
    reader.text.selectAll(nil); reader.text.copy(nil)
    precondition(pasteboard.string(forType:.string)?.contains("Report 🌍") == true && pasteboard.string(forType:.string)?.contains(code) == true,"Copy must cross every document block")
    for width: CGFloat in [720,420] {
        reader.setContentSize(NSSize(width:width,height:640)); reader.contentView!.layoutSubtreeIfNeeded()
        reader.text.layoutManager!.ensureLayout(for:reader.text.textContainer!)
        precondition(reader.text.frame.width <= reader.fallbackScroll!.contentSize.width+1)
    }
    let savedSelection = reader.text.selectedRange()
    RunLoop.main.run(until:Date().addingTimeInterval(0.2))
    precondition(reader.text.selectedRange() == savedSelection,"A late renderer must not replace an active selection")
    print("Passed: native blocks, stable loading, tables, code, lists, callouts, literal HTML, Unicode and rich copy, exact code whitespace, TSV, cross-block selection; ready_ms=\(Int((ProcessInfo.processInfo.systemUptime-start)*1000))")
    reader.close()
}

func auditLargeNativeMarkdownReader(sample: Record) {
    let paragraph = String(repeating:"Readable **native text** with Unicode 🌍 and selectable words. ",count:6)
    let source = (0..<3000).map { "## Section \($0)\n\n\(paragraph)\n\n" }.joined() + "## Final section\n\nFinal selectable text 🌍.\n"
    let row = Record(taskID:"native-large-audit",kind:"update",question:source,project:"Synthetic",title:"Large document",description:"",options:[],autoclose:nil,linkURL:nil,linkLabel:nil,createdAt:0,presentedAt:nil,expiresAt:nil,status:"pending",result:nil,origin:nil)
    precondition(row.question.utf8.count > 1024*1024)
    let start = ProcessInfo.processInfo.systemUptime
    let reader = Preview(row,openURL:{ _ in })
    precondition(ProcessInfo.processInfo.systemUptime-start < 1,"Opening a large document must not block the UI")
    precondition(reader.loadingView != nil && reader.text.string.isEmpty)
    reader.makeKeyAndOrderFront(nil)
    var ticks = 0
    let timer = Timer.scheduledTimer(withTimeInterval:0.02,repeats:true) { _ in ticks += 1 }
    waitForNativeReader(reader)
    timer.invalidate()
    let renderTime = ProcessInfo.processInfo.systemUptime-start
    precondition(ticks > 0,"Loading must allow the main run loop to process events")
    precondition(!reader.subtitle.contains("Plain text"),"Large Markdown must render natively without fallback")
    let final = "Final selectable text 🌍."
    let range = (reader.text.string as NSString).range(of:final)
    precondition(range.location != NSNotFound,"Large documents must not be truncated")
    reader.text.setSelectedRange(range)
    reader.text.scrollRangeToVisible(range)
    let pasteboard = NSPasteboard(name:.init("hey-boss-large-copy-"+UUID().uuidString))
    defer { pasteboard.releaseGlobally(); reader.close() }
    reader.text.copyPasteboard = pasteboard; reader.text.copy(nil)
    precondition(pasteboard.string(forType:.string) == final)
    print("Passed: large native document bytes=\(row.question.utf8.count), render_ms=\(Int(renderTime*1000)), main_loop_ticks=\(ticks), final section selection/copy")
}

func auditDocumentComments(root: URL, sample: Record) {
    let store = try! Store(root.appendingPathComponent("document-comments.db").path)
    var row = sample
    row.commentsEnabled = true
    row.status = "pending"
    try! store.database.save(row)
    var feedbackPeers: [Int32] = [0, 0]
    precondition(socketpair(AF_UNIX, SOCK_STREAM, 0, &feedbackPeers) == 0)
    let status = try! JSONDecoder().decode(Request.self, from: Data("{\"command\":\"status\",\"task_id\":\"\(row.taskID)\",\"sync\":true}".utf8))
    try! store.process(status, Reply(feedbackPeers[0]))
    precondition(store.feedbackWaiters[row.taskID]?.count == 1)
    let commented = try! store.addComment(row.taskID, text: "  Clarify the rollout 🌍  ", quote: "selected paragraph")
    let feedbackHandle = FileHandle(fileDescriptor: feedbackPeers[1], closeOnDealloc: true)
    let immediate = try! JSONSerialization.jsonObject(with: feedbackHandle.readToEnd()!) as! [String: Any]
    precondition(immediate["review_status"] as? String == "open", "Synchronous status returns when comments arrive without closing the reader")
    precondition((immediate["comments"] as? [[String: Any]])?.first?["text"] as? String == "Clarify the rollout 🌍")
    precondition(store.feedbackWaiters[row.taskID] == nil)
    precondition(commented.comments?.first?.text == "Clarify the rollout 🌍")
    precondition(commented.comments?.first?.quote == "selected paragraph")
    precondition(commented.response["review_status"] as? String == "open")
    precondition((commented.response["comments"] as? [[String: Any]])?.count == 1)
    let reopened = try! Database(root.appendingPathComponent("document-comments.db").path)
    precondition((try! reopened.get(row.taskID)).comments?.first?.text == "Clarify the rollout 🌍")
    do { _ = try store.addComment(row.taskID, text: "   ", quote: nil); preconditionFailure("Empty comment accepted") } catch {}
    var peers: [Int32] = [0, 0]
    precondition(socketpair(AF_UNIX, SOCK_STREAM, 0, &peers) == 0)
    let wait = try! JSONDecoder().decode(Request.self, from: Data("{\"command\":\"wait\",\"task_id\":\"\(row.taskID)\",\"sync\":false}".utf8))
    try! store.process(wait, Reply(peers[0]))
    precondition(store.waiters[row.taskID]?.count == 1)
    try! store.finish(row.taskID, nil)
    let responseHandle = FileHandle(fileDescriptor: peers[1], closeOnDealloc: true)
    let response = try! JSONSerialization.jsonObject(with: responseHandle.readToEnd()!) as! [String: Any]
    precondition(response["status"] as? String == "ok" && response["review_status"] as? String == "finished")
    precondition((response["comments"] as? [[String: Any]])?.first?["text"] as? String == "Clarify the rollout 🌍")
    do { _ = try store.addComment(row.taskID, text: "late", quote: nil); preconditionFailure("Closed review comment accepted") } catch {}
    var ordinary = row; ordinary.commentsEnabled = false
    precondition(ordinary.response["comments"] == nil && ordinary.response["review_status"] == nil)
    let reader = Preview(commented, openURL: { _ in })
    reader.saveComment = { id, text, quote, commentID, selection, completion in
        do { completion(.success(try store.addComment(id, text: text, quote: quote, commentID: commentID, selection: selection))) } catch { completion(.failure(error)) }
    }
    // Test native sidebar geometry with synthetic content; no production data.
    reader.sidebarCollapsed = false
    waitForNativeReader(reader)
    reader.contentView!.layoutSubtreeIfNeeded()
    reader.reviewSidebar!.arrange()
    precondition(reader.reviewSidebar!.bounds.width == 280)
    precondition(reader.fallbackScroll!.frame.maxX <= reader.reviewSidebar!.frame.minX)
    precondition(reader.reviewSidebar!.entries.subviews.count == 1)
    reader.close()
    print("Passed: durable document comments, synchronous status wakes on first comment while reader stays open, async response payload, synchronous review wait, completion payload, disabled comments omitted, native sidebar geometry")
}

func auditImageNotifications() {
    for (name, size) in [("landscape", NSSize(width: 1000, height: 560)), ("portrait", NSSize(width: 320, height: 960)), ("transparent", NSSize(width: 180, height: 180))] {
        let image = NSImage(size: size, flipped: false) { rect in
            if name != "transparent" { NSColor(calibratedRed: 0.12, green: 0.16, blue: 0.28, alpha: 1).setFill(); rect.fill() }
            NSColor.systemTeal.setFill(); NSBezierPath(roundedRect: rect.insetBy(dx: rect.width * 0.12, dy: rect.height * 0.16), xRadius: 24, yRadius: 24).fill()
            NSColor.systemIndigo.setFill(); NSBezierPath(ovalIn: rect.insetBy(dx: rect.width * 0.28, dy: rect.height * 0.3)).fill()
            return true
        }
        let png = NSBitmapImageRep(data: image.tiffRepresentation!)!.representation(using: .png, properties: [:])!
        var row = Record(taskID: "image-" + name, kind: "update", question: "Updated navigation", project: "Design", title: "Layout preview", description: "Updated navigation", options: [], autoclose: nil, linkURL: nil, linkLabel: nil, createdAt: 0, presentedAt: nil, expiresAt: nil, status: "pending", result: nil, origin: nil)
        row.attachment = DocumentAttachment(name: name + ".png", mime: "image/png", data: png.base64EncodedString())
        row.documentName = name + ".png"
        var opened = 0, completed = 0
        let card = Card(row, open: { opened += 1 }, openURL: { _ in }, complete: { _, _ in completed += 1 })
        card.configure(grouped: true)
        precondition(card.link?.title == "View image")
        let deadline = Date().addingTimeInterval(5)
        while card.imagePreview?.image == nil && Date() < deadline { RunLoop.main.run(until: Date().addingTimeInterval(0.02)) }
        precondition(card.imagePreview?.image != nil)
        precondition(card.imagePreview!.frame.maxY < card.header.frame.minY)
        precondition(card.imagePreview!.frame.minY > card.body.frame.maxY)
        precondition(card.imagePreview!.image!.size.width <= 624 && card.imagePreview!.image!.size.height <= 624)
        card.link!.performClick(nil)
        precondition(opened == 1 && completed == 1)
        let reader = Preview(row, openURL: { _ in })
        while !reader.readerLoaded && Date() < deadline { RunLoop.main.run(until: Date().addingTimeInterval(0.02)) }
        precondition(reader.readerLoaded)
        let picture = reader.text.textStorage!.attribute(.attachment, at: 0, effectiveRange: nil) as! NSTextAttachment
        precondition(picture.image != nil && reader.reviewSidebar == nil)
        if let output = ProcessInfo.processInfo.environment["HEY_BOSS_IMAGE_CAPTURES"] {
            let directory = URL(fileURLWithPath: output)
            try! FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            try! png.write(to: directory.appendingPathComponent(name + ".png"))
            let window = NSWindow(contentRect: card.view.bounds.insetBy(dx: -18, dy: -18), styleMask: [.titled], backing: .buffered, defer: false)
            window.contentView = AuditCanvas(frame: window.contentView!.bounds)
            window.contentView!.addSubview(card.view); card.view.setFrameOrigin(NSPoint(x: 18, y: 18))
            for dark in [false, true] {
                window.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
                reader.appearance = window.appearance
                for (suffix, view) in [("card", window.contentView!), ("reader", reader.contentView!)] {
                    view.layoutSubtreeIfNeeded()
                    let bitmap = view.bitmapImageRepForCachingDisplay(in: view.bounds)!
                    view.cacheDisplay(in: view.bounds, to: bitmap)
                    try! bitmap.representation(using: .png, properties: [:])!.write(to: directory.appendingPathComponent("\(name)-\(dark ? "dark" : "light")-\(suffix).png"))
                }
            }
            window.orderOut(nil)
        }
        reader.close()
    }
    print("Passed: image thumbnails, bounded decode, landscape/portrait/transparency, reader and dismiss actions")
}

func auditReviewImage(sample: Record) {
    let bitmap = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 8, pixelsHigh: 8, bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
    for x in 0..<8 { for y in 0..<8 { bitmap.setColor(.white, atX: x, y: y) } }
    let png = bitmap.representation(using: .png, properties: [:])!
    var row = sample
    row.attachment = DocumentAttachment(name: "sample.png", mime: "image/png", data: png.base64EncodedString())
    row.commentsEnabled = true
    _ = try! row.attachment!.validatedImage()
    let reader = Preview(row, openURL: { _ in })
    let deadline = Date().addingTimeInterval(10)
    while !reader.readerLoaded && Date() < deadline { RunLoop.main.run(until: Date().addingTimeInterval(0.05)) }
    precondition(reader.readerLoaded && reader.reviewSidebar != nil)
    let picture = reader.text.textStorage!.attribute(.attachment,at:0,effectiveRange:nil) as! NSTextAttachment
    precondition(picture.image?.size == NSSize(width:8,height:8))
    reader.close()
    let invalid = DocumentAttachment(name: "bad.png", mime: "image/png", data: "not-an-image")
    do { _ = try invalid.validatedImage(); preconditionFailure("Invalid image accepted") } catch {}
    print("Passed: snapshotted image review, native image dimensions and comments sidebar")
}

func auditCommentComposer(root: URL) {
    let store = try! Store(root.appendingPathComponent("composer-review.db").path)
    var row = Record(taskID: "composer-review", kind: "update", question: "# Review\n\nSelected **paragraph**.\nNext line 🌍.\n\n```rust\nlet ready = true; // note\n```", project: "Synthetic", title: "Comment composer", description: "Fixture", options: [], autoclose: nil, linkURL: nil, linkLabel: nil, createdAt: 0, presentedAt: nil, expiresAt: nil, status: "pending", result: nil, origin: nil)
    row.commentsEnabled = true
    try! store.database.save(row)
    let reader = Preview(row, openURL: { _ in })
    reader.saveComment = { id, text, quote, commentID, selection, completion in
        do { completion(.success(try store.addComment(id, text: text, quote: quote, commentID: commentID, selection: selection))) } catch { completion(.failure(error)) }
    }
    reader.finishReview = { id, completion in
        do { try store.finish(id, nil); completion(.success(try store.database.get(id))) } catch { completion(.failure(error)) }
    }
    let deadline = Date().addingTimeInterval(25)
    while !reader.readerLoaded && Date() < deadline { RunLoop.main.run(until: Date().addingTimeInterval(0.05)) }
    precondition(reader.readerLoaded)
    let paragraphRange = (reader.text.string as NSString).range(of:"Selected paragraph.\nNext line 🌍.")
    precondition(paragraphRange.location != NSNotFound)
    reader.text.setSelectedRange(paragraphRange)
    let sidebar = reader.reviewSidebar!
    precondition(reader.sidebarCollapsed && sidebar.isHidden)
    reader.inspectSelection()
    let selectionDeadline = Date().addingTimeInterval(5)
    while reader.selectionAction?.isHidden != false && Date() < selectionDeadline { RunLoop.main.run(until: Date().addingTimeInterval(0.05)) }
    precondition(reader.selectionAction?.isHidden == false)
    reader.selectionAction!.performClick(nil)
    precondition(reader.sidebarCollapsed && sidebar.isHidden)
    precondition(reader.commentEditor?.isVisible == true)
    precondition(sidebar.composerScroll.superview === reader.commentEditor?.contentView)
    precondition(sidebar.composerScroll.superview !== sidebar)
    precondition(sidebar.add.superview == nil && sidebar.finish.superview == nil, "No manual publish or finish controls")
    sidebar.composer.string = "Clarify the selected step."
    reader.textDidChange(Notification(name: NSText.didChangeNotification, object: sidebar.composer))
    while sidebar.comments.isEmpty && Date() < deadline { RunLoop.main.run(until: Date().addingTimeInterval(0.05)) }
    precondition(sidebar.comments.first?.text == "Clarify the selected step.")
    precondition(sidebar.comments.first?.quote?.contains("Selected paragraph.") == true && sidebar.comments.first?.quote?.contains("Next line 🌍.") == true)
    precondition(sidebar.comments.first?.selection?.line_start == 3 && sidebar.comments.first?.selection?.line_end == 4)
    precondition(sidebar.comments.first?.selection?.source_text == "Selected **paragraph**.\nNext line 🌍.\n")
    precondition((try! store.database.get(row.taskID)).response["review_status"] as? String == "open", "Comments available before closing")
    sidebar.composer.string = "Clarify the selected step, including timing."
    reader.textDidChange(Notification(name: NSText.didChangeNotification, object: sidebar.composer))
    RunLoop.main.run(until: Date().addingTimeInterval(1.2))
    precondition(sidebar.comments.count == 1 && sidebar.comments[0].text.contains("timing"), "Autosave must update rather than duplicate")
    sidebar.composer.string = "Submitted using the keyboard, including timing."
    reader.textDidChange(Notification(name: NSText.didChangeNotification, object: sidebar.composer))
    let enter = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: .command, timestamp: 0, windowNumber: reader.commentEditor!.windowNumber, context: nil, characters: "\r", charactersIgnoringModifiers: "\r", isARepeat: false, keyCode: 36)!
    precondition(reader.commentEditor!.performKeyEquivalent(with: enter))
    precondition(reader.commentEditor?.isVisible == false && sidebar.composer.string.isEmpty)
    precondition(sidebar.comments.count == 1 && sidebar.comments[0].text.hasPrefix("Submitted using"))
    reader.commentsToggle!.performClick(nil)
    precondition(!reader.sidebarCollapsed && !sidebar.isHidden)
    sidebar.summaryButtons[0].performClick(nil)
    RunLoop.main.run(until: Date().addingTimeInterval(0.2))
    precondition(reader.commentEditor?.isVisible == true)
    precondition(sidebar.composer.string.contains("timing"))
    reader.commentsToggle!.performClick(nil)
    precondition(reader.sidebarCollapsed && sidebar.isHidden)
    var marks = 0
    reader.text.textStorage!.enumerateAttribute(.reviewComment,in:NSRange(location:0,length:reader.text.textStorage!.length)) { value,_,_ in if value != nil { marks += 1 } }
    precondition(marks > 0,"Saved selection must remain visibly anchored")
    sidebar.composer.string = "Final edit saved on closing."
    reader.textDidChange(Notification(name: NSText.didChangeNotification, object: sidebar.composer))
    reader.performClose(nil)
    RunLoop.main.run(until: Date().addingTimeInterval(1))
    precondition(sidebar.completed && !sidebar.composer.isEditable)
    let closed = try! store.database.get(row.taskID)
    precondition(closed.comments?.count == 1 && closed.comments?.first?.text == "Final edit saved on closing.")
    precondition(closed.response["review_status"] as? String == "finished")
    print("Passed: selection action, floating editor, Cmd+Enter saves/clears/closes, exact multiline Markdown source lines, summary-only collapsible panel, reopen saved comment, debounced automatic publish, immediate status visibility, edits without duplicates, anchored highlights, close flushes and submits")
}

func auditMultilineSourceComment(root: URL) {
    let store = try! Store(root.appendingPathComponent("source-lines.db").path)
    var row = Record(taskID: "source-lines", kind: "update", question: "```rust\nfn main() {\n    let first = true;\n    let next = 2;\n}\n\n```", project: "Synthetic", title: "Source selection", description: "Fixture", options: [], autoclose: nil, linkURL: nil, linkLabel: nil, createdAt: 0, presentedAt: nil, expiresAt: nil, status: "pending", result: nil, origin: nil)
    row.commentsEnabled = true; row.documentName = "fixture.rs"
    try! store.database.save(row)
    let reader = Preview(row, openURL: { _ in })
    var failSave = true
    reader.saveComment = { id, text, quote, commentID, selection, completion in
        if failSave { completion(.failure(StorageError(description: "Synthetic unavailable storage"))); return }
        do { completion(.success(try store.addComment(id, text: text, quote: quote, commentID: commentID, selection: selection))) } catch { completion(.failure(error)) }
    }
    let deadline = Date().addingTimeInterval(25)
    while !reader.readerLoaded && Date() < deadline { RunLoop.main.run(until: Date().addingTimeInterval(0.05)) }
    precondition(reader.readerLoaded)
    precondition(reader.sourceSelection(first: 2, last: 2)?.source_text == "fn main() {\n")
    let sourceRange = (reader.text.string as NSString).range(of:"    let first = true;\n    let next = 2;\n")
    precondition(sourceRange.location != NSNotFound)
    reader.text.setSelectedRange(sourceRange)
    reader.inspectSelection()
    while reader.selectionAction?.isHidden != false && Date() < deadline { RunLoop.main.run(until: Date().addingTimeInterval(0.05)) }
    precondition(reader.selectedSource?.line_start == 2 && reader.selectedSource?.line_end == 3)
    precondition(reader.selectedSource?.source_text == "    let first = true;\n    let next = 2;\n")
    reader.selectionAction!.performClick(nil)
    reader.reviewSidebar!.composer.string = "Use more descriptive variable names."
    reader.textDidChange(Notification(name: NSText.didChangeNotification, object: reader.reviewSidebar!.composer))
    precondition(reader.commentEditor!.sendButton.isEnabled)
    reader.commentEditor!.sendButton.performClick(nil)
    precondition(reader.commentEditor?.isVisible == true && reader.reviewSidebar!.composer.string == "Use more descriptive variable names.", "Failed save must preserve the draft and keep the editor open")
    precondition((try! store.database.get(row.taskID)).comments == nil)
    failSave = false
    reader.commentEditor!.sendButton.performClick(nil)
    precondition(reader.reviewSidebar!.composer.string.isEmpty && reader.commentEditor?.isVisible == false)
    let saved = try! store.database.get(row.taskID)
    precondition(saved.comments?.first?.selection?.source_text == "    let first = true;\n    let next = 2;\n")
    precondition((saved.response["comments"] as? [[String: Any]])?.first?["selection"] is [String: Any])
    let noNewlineRow = Record(taskID: "no-final-newline", kind: "update", question: "```rust\nlast line\n```", project: "Synthetic", title: "No final newline", description: "Fixture", options: [], autoclose: nil, linkURL: nil, linkLabel: nil, createdAt: 0, presentedAt: nil, expiresAt: nil, status: "pending", result: nil, origin: nil)
    var noNewline = noNewlineRow; noNewline.documentName = "fixture.rs"
    let fallback = Preview(noNewline, openURL: { _ in })
    precondition(fallback.sourceSelection(first: 2, last: 2)?.source_text == "last line", "Do not invent a final LF from the display fence")
    fallback.close()
    reader.close()
    print("Passed: failed save retains draft and editor, retry succeeds, absent final newline preserved, multiline source selection, original source line numbers without fence offset, exact whitespace/newlines in agent metadata, visible Send button saves/clears/closes")
}

// Bind synchronously so the audit does not depend on external interpreter startup.
final class ActionHTTPFixture {
    let port: Int
    private let listener: Int32
    private let stopped = DispatchSemaphore(value: 0)

    init() {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        listener = fd
        precondition(fd >= 0)
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_addr.s_addr = inet_addr("127.0.0.1")
        let bound = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        precondition(bound == 0 && listen(fd, 8) == 0)
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        precondition(withUnsafeMutablePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(fd, $0, &length) }
        } == 0)
        port = Int(UInt16(bigEndian: address.sin_port))
        let completion = stopped
        DispatchQueue(label: "audit.action-http").async {
            defer { completion.signal() }
            while true {
                let client = accept(fd, nil, nil)
                guard client >= 0 else { return }
                Self.respond(client)
                Darwin.close(client)
            }
        }
    }

    func stop() {
        shutdown(listener, SHUT_RDWR)
        Darwin.close(listener)
        precondition(stopped.wait(timeout: .now() + 5) == .success)
    }

    private static func respond(_ client: Int32) {
        var noSignal: Int32 = 1
        setsockopt(client, SOL_SOCKET, SO_NOSIGPIPE, &noSignal, socklen_t(MemoryLayout<Int32>.size))
        var timeout = timeval(tv_sec: 5, tv_usec: 0)
        setsockopt(client, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
        var request = Data(), buffer = [UInt8](repeating: 0, count: 4096)
        let separator = Data("\r\n\r\n".utf8)
        while request.count < 262144 {
            let count = recv(client, &buffer, buffer.count, 0)
            guard count > 0 else { return }
            request.append(contentsOf: buffer.prefix(count))
            guard let headerEnd = request.range(of: separator) else { continue }
            let header = String(decoding: request[..<headerEnd.lowerBound], as: UTF8.self)
            let bodyLength = header.components(separatedBy: "\r\n").first {
                $0.lowercased().hasPrefix("content-length:")
            }.flatMap { Int($0.split(separator: ":", maxSplits: 1)[1].trimmingCharacters(in: .whitespaces)) } ?? 0
            guard request.count >= headerEnd.upperBound + bodyLength else { continue }
            let first = header.components(separatedBy: "\r\n")[0].split(separator: " ")
            guard first.count >= 2 else { return }
            var status = "200 OK", extra = ""
            var body = Data("website ready".utf8)
            if first[0] == "POST" {
                status = "201 Created"; extra = "Content-Type: application/json\r\n"
                body = request.subdata(in: headerEnd.upperBound..<(headerEnd.upperBound + bodyLength))
            } else if first[1] == "/large" {
                body = Data(repeating: 120, count: 131073)
            } else if first[1] == "/redirect" {
                status = "302 Found"; extra = "Location: https://example.invalid/blocked\r\n"; body = Data()
            }
            var response = Data("HTTP/1.1 \(status)\r\n\(extra)Content-Length: \(body.count)\r\nConnection: close\r\n\r\n".utf8)
            response.append(body)
            response.withUnsafeBytes { bytes in
                var sent = 0
                while sent < bytes.count {
                    let count = send(client, bytes.baseAddress!.advanced(by: sent), bytes.count - sent, 0)
                    guard count > 0 else { return }
                    sent += count
                }
            }
            return
        }
    }
}

func auditDesktopActions() {
    let server = ActionHTTPFixture()
    defer { server.stop() }
    let port = server.port
    let actions = DesktopActions(cli: nil)
    let pasteboard = NSPasteboard.withUniqueName()
    defer { pasteboard.releaseGlobally() }
    actions.pasteboard = { precondition(Thread.isMainThread); return pasteboard }
    var opened: [URL] = []; var cancelled = 0
    actions.openWebsite = { url, completion in opened.append(url); completion(true) }
    actions.forward = { host, remote, local in precondition(host == "devbox" && remote == 4123 && local == nil); return port }
    actions.cancel = { host, local, remote in precondition(host == "devbox" && local == port && remote == 4123); cancelled += 1 }
    func invoke(_ id: String, _ method: String, _ params: Any, owner: String = "devbox", version: Int = 1, generation: String = "first", remote: Bool = true) -> [String: Any] {
        let payload = try! JSONSerialization.data(withJSONObject: ["version":version,"id":id,"method":method,"params":params], options: [.sortedKeys])
        var fields: [String: Any] = ["command":"action","sync":false,"question":String(decoding:payload,as:UTF8.self)]
        if remote { fields["bridge_host"] = owner; fields["bridge_generation"] = generation }
        let requestData = try! JSONSerialization.data(withJSONObject: fields)
        let request = try! JSONDecoder().decode(Request.self, from: requestData)
        let lock = NSLock(); var response: [String: Any]?
        actions.handle(request) { value in lock.lock(); response = value; lock.unlock() }
        let deadline = Date().addingTimeInterval(8)
        while Date() < deadline {
            lock.lock(); let result = response; lock.unlock()
            if let result {
                let json = try! JSONSerialization.jsonObject(with: Data((result["result"] as! String).utf8)) as! [String: Any]
                if method.hasPrefix("clipboard.") {
                    actions.queue.sync {
                        let key = owner + ":" + generation + ":" + id
                        precondition(actions.completed[key] == nil && !actions.completionOrder.contains(key), "Clipboard payloads and results must never be cached")
                        precondition(!actions.inFlight.contains(key) && actions.requests[key] == nil)
                    }
                }
                return json
            }
            RunLoop.main.run(until: Date().addingTimeInterval(0.01))
        }
        preconditionFailure("Desktop action response timed out")
    }
    let capabilities = invoke("caps", "capabilities", [:])["result"] as! [String: Any]
    precondition((capabilities["methods"] as! [String]).contains("browser.request"))
    precondition((capabilities["methods"] as! [String]).contains("clipboard.copy"))
    precondition((capabilities["methods"] as! [String]).contains("clipboard.paste"))
    precondition(capabilities["clipboard_byte_limit"] as? Int == 128 * 1024)
    let params: [String: Any] = ["url":"http://127.0.0.1:4123/review/token?mode=edit"]
    let first = invoke("open", "browser.open", params)["result"] as! [String: Any]
    let session = first["session"] as! String
    precondition(opened.count == 1 && opened[0].port == port && opened[0].path == "/review/token" && opened[0].query == "mode=edit")
    let duplicate = invoke("open", "browser.open", params)["result"] as! [String: Any]
    precondition(duplicate["session"] as! String == session && opened.count == 1)
    precondition(invoke("open", "browser.open", ["url":"https://example.com"])["error"] != nil)
    let response = invoke("post", "browser.request", ["session":session,"path":"/echo","method":"POST","body":"{\"comment\":\"exact lines 🌍\"}","headers":["Content-Type":"application/json"]])["result"] as! [String: Any]
    precondition(response["status"] as! Int == 201 && response["body"] as! String == "{\"comment\":\"exact lines 🌍\"}")
    precondition(invoke("null-body", "browser.request", ["session":session,"body":NSNull()])["result"] != nil)
    precondition(invoke("bad-body", "browser.request", ["session":session,"body":42])["error"] != nil)
    precondition(invoke("owner", "browser.request", ["session":session], owner:"other.local")["error"] != nil)
    precondition(invoke("escape", "browser.request", ["session":session,"path":"//example.com"])["error"] != nil)
    precondition(invoke("headers", "browser.request", ["session":session,"headers":["Host":"example.com"]])["error"] != nil)
    precondition(invoke("nul", "browser.request", ["session":session,"headers":["X-Header":"bad\u{0}value"]])["error"] != nil)
    precondition(invoke("oversize", "browser.request", ["session":session,"path":"/large"])["error"] != nil)
    let redirect = invoke("redirect", "browser.request", ["session":session,"path":"/redirect"])["result"] as! [String: Any]
    precondition(redirect["status"] as! Int == 302)
    precondition(invoke("future", "capabilities", [:], version:2)["error"] != nil)
    precondition(invoke("unsupported", "system.shell", [:])["error"] != nil)
    precondition(invoke("unsafe", "browser.open", ["url":"file:///tmp/anything"])["error"] != nil)
    precondition(invoke("close", "browser.close", ["session":session])["result"] != nil && cancelled == 1)
    precondition(invoke("closed", "browser.request", ["session":session])["error"] != nil)
    let old = invoke("generation-open", "browser.open", params)["result"] as! [String: Any]
    precondition(invoke("stale", "browser.request", ["session":old["session"]!], generation:"second")["error"] != nil)
    let fresh = invoke("generation-open", "browser.open", params, generation:"second")["result"] as! [String: Any]
    precondition(fresh["session"] as! String != old["session"] as! String)
    precondition(invoke("generation-close", "browser.close", ["session":fresh["session"]!], generation:"second")["result"] != nil)

    // OAuth must keep the authorization URL and redirect port unchanged.
    var callbackForwards = 0; var callbackCancels = 0
    actions.forward = { host, remote, local in
        precondition(host == "devbox" && remote == port && local == port)
        callbackForwards += 1; return port
    }
    actions.cancel = { host, local, remote in
        precondition(host == "devbox" && local == port && remote == port); callbackCancels += 1
    }
    let authorization = "https://signin.example.com/authorize?state=fixture%2Bstate&redirect_uri=http%3A%2F%2F127.0.0.1%3A\(port)%2Foauth%2Fcallback&code_challenge=fixture"
    let authorized = invoke("authorize", "browser.authorize", ["url":authorization])["result"] as! [String: Any]
    let authSession = authorized["session"] as! String
    precondition(opened.last!.absoluteString == authorization && callbackForwards == 1)
    precondition(invoke("authorize", "browser.authorize", ["url":authorization])["result"] != nil && callbackForwards == 1)
    precondition(invoke("authorize-conflict", "browser.authorize", ["url":authorization])["error"] != nil)
    let callbackResponse = invoke("callback", "browser.request", ["session":authSession,"path":"/echo?code=synthetic&state=fixture","method":"POST","body":"callback"])["result"] as! [String: Any]
    precondition(callbackResponse["status"] as! Int == 201 && callbackResponse["body"] as! String == "callback")
    precondition(invoke("callback-owner", "browser.close", ["session":authSession], owner:"other")["error"] != nil)
    precondition(invoke("callback-close", "browser.close", ["session":authSession])["result"] != nil && callbackCancels == 1)
    for redirect in ["https://127.0.0.1:1234/cb", "http://example.com:1234/cb", "http://127.0.0.1/cb", "http://user@127.0.0.1:1234/cb", "http://127.0.0.1:1234/cb#fragment", "http://[::1]:1234/cb"] {
        var url = URLComponents(string: "https://example.com/authorize")!
        url.queryItems = [URLQueryItem(name:"redirect_uri", value:redirect)]
        precondition(invoke("invalid-callback", "browser.authorize", ["url":url.string!])["error"] != nil)
    }
    precondition(invoke("duplicate-callback", "browser.authorize", ["url":authorization + "&redirect_uri=http%3A%2F%2F127.0.0.1%3A1234"])["error"] != nil)
    precondition(invoke("insecure-authorization", "browser.authorize", ["url":authorization.replacingOccurrences(of:"https://", with:"http://")])["error"] != nil)
    precondition(callbackForwards == 1)
    actions.openWebsite = { _, completion in completion(false) }
    precondition(invoke("browser-failed", "browser.authorize", ["url":authorization])["error"] != nil && callbackCancels == 2)
    actions.openWebsite = { url, completion in opened.append(url); completion(true) }
    actions.forward = { _, _, _ in throw StorageError(description:"Port occupied") }
    let opensBeforeFailure = opened.count
    precondition(invoke("tunnel-failed", "browser.authorize", ["url":authorization])["error"] != nil && opened.count == opensBeforeFailure)
    actions.forward = { _, _, _ in port }
    let expiring = invoke("expiring", "browser.authorize", ["url":authorization])["result"] as! [String: Any]
    actions.queue.sync { actions.release(expiring["session"] as! String) }
    precondition(invoke("expired", "browser.request", ["session":expiring["session"]!])["error"] != nil && callbackCancels == 3)
    actions.forward = { _, _, _ in preconditionFailure("Local authorization must not forward") }
    let localAuth = invoke("local-authorize", "browser.authorize", ["url":authorization], remote:false)["result"] as! [String: Any]
    precondition(opened.last!.absoluteString == authorization)
    precondition(invoke("local-close", "browser.close", ["session":localAuth["session"]!], remote:false)["result"] != nil && callbackCancels == 3)
    print("Passed: OAuth URL preservation, exact callback port, callback HTTP, port conflicts, ownership, validation, failed browser/tunnel cleanup, expiry release")

    let cachedBeforeClipboard = actions.queue.sync { actions.completionOrder }
    func copy(_ text: String) {
        let result = invoke("clipboard-copy", "clipboard.copy", ["base64":Data(text.utf8).base64EncodedString()])["result"] as? [String: Bool]
        precondition(result == ["copied":true])
        precondition(Data(pasteboard.string(forType: .string)!.utf8) == Data(text.utf8), "Copy must preserve exact UTF-8 bytes")
    }
    func paste(_ text: String) {
        let result = invoke("clipboard-paste", "clipboard.paste", [:])["result"] as? [String: String]
        precondition(result == ["base64":Data(text.utf8).base64EncodedString()], "Same-ID paste must read the current clipboard, preserving exact bytes")
    }
    let unicode = "Zażółć — 東京 🌍 e\u{301}\n\r\n\t leading and trailing \n"
    copy(unicode); paste(unicode)
    copy("a\u{0}b\t\r\n"); paste("a\u{0}b\t\r\n")
    pasteboard.clearContents(); precondition(pasteboard.setString("changed externally\n", forType: .string))
    paste("changed externally\n")
    // An explicit second copy with the same ID must execute, not replay an old response.
    copy(unicode); paste(unicode)
    copy(""); paste("")
    pasteboard.clearContents(); paste("")
    precondition(pasteboard.setData(Data([0, 1, 2]), forType: .init("org.hey-boss.audit.binary")))
    paste("")

    let limit = 128 * 1024
    let boundary = String(repeating: "🌍", count: limit / 4)
    precondition(boundary.utf8.count == limit)
    copy(String(repeating: "a", count: limit)); paste(String(repeating: "a", count: limit))
    copy(boundary); paste(boundary)
    let marker = Data([3, 2, 1]), markerType = NSPasteboard.PasteboardType("org.hey-boss.audit.marker")
    precondition(pasteboard.setData(marker, forType: markerType))
    let unchanged = pasteboard.changeCount
    func rejected(_ method: String, _ params: Any) {
        let response = invoke("clipboard-rejected", method, params)
        precondition(response["error"] != nil && response["result"] == nil)
        precondition(pasteboard.changeCount == unchanged, "Invalid input must not clear or change the clipboard")
        precondition(Data(pasteboard.string(forType: .string)!.utf8) == Data(boundary.utf8))
        precondition(pasteboard.data(forType: markerType) == marker)
    }
    for invalid in ["%%%", "YQ", "YQ=", "YQ===", "YQ==\n", "Y Q==", "YQ==YQ==", "YR==", "____"] {
        rejected("clipboard.copy", ["base64":invalid])
    }
    for invalid: [UInt8] in [[0xff], [0xc0, 0xaf], [0xe2, 0x82], [0xed, 0xa0, 0x80]] {
        rejected("clipboard.copy", ["base64":Data(invalid).base64EncodedString()])
    }
    rejected("clipboard.copy", ["base64":Data((boundary + "a").utf8).base64EncodedString()])
    rejected("clipboard.copy", ["base64":Data(String(repeating: "a", count: limit + 1).utf8).base64EncodedString()])
    for malformed: [String: Any] in [[:], ["text":"do not copy"], ["base64":42], ["base64":true], ["base64":NSNull()], ["base64":["YQ=="]], ["base64":"", "extra":true]] {
        rejected("clipboard.copy", malformed)
    }
    for malformed: [String: Any] in [["base64":""], ["extra":true]] { rejected("clipboard.paste", malformed) }
    for malformed: Any in [NSNull(), "text", 42, true, [] as [Any]] {
        rejected("clipboard.copy", malformed); rejected("clipboard.paste", malformed)
    }
    // Oversize native text is rejected on paste without changing it or retaining the result.
    pasteboard.clearContents(); precondition(pasteboard.setString(boundary + "a", forType: .string))
    let oversizeChangeCount = pasteboard.changeCount
    precondition(invoke("clipboard-paste", "clipboard.paste", [:])["error"] != nil)
    precondition(pasteboard.changeCount == oversizeChangeCount && Data(pasteboard.string(forType: .string)!.utf8) == Data((boundary + "a").utf8))
    copy("after error"); paste("after error")
    actions.queue.sync {
        precondition(actions.completionOrder == cachedBeforeClipboard)
        precondition(Set(actions.completed.keys) == Set(cachedBeforeClipboard), "Clipboard actions must leave browser caches intact")
    }
    print("Passed: private main-thread clipboard, exact Unicode/newlines/empty text, non-text paste, 128 KiB boundary, invalid base64/UTF-8/params preserve clipboard, uncached same-ID copy/paste, browser cache preservation")
    print("Passed: connection generation isolation, desktop capabilities, remote browser forward, exact path/query, idempotent open, conflicting IDs, Unicode POST round trip, owner/origin isolation, unsafe headers, bounded responses, no cross-origin redirects, unsupported versions/actions, session release")
}

func auditPerformance() {
    let overview = AgentsOverview(present: false, cli: nil, preferences: nil)
    let source = makeAgentPreview().local!.agents[0]
    let now = Date().timeIntervalSince1970
    var agents: [AgentInfo] = []
    for index in 0..<1000 {
        let repo = index % 50
        let git = AgentGit(repositoryRoot: "/work/project-\(repo)", commonDir: "/work/project-\(repo)/.git", worktree: "/work/project-\(repo)", branch: "feature-\(index)", repositoryId: "example.com/project-\(repo)", origin: "example.com/project-\(repo)")
        agents.append(AgentInfo(id: "perf-\(index)", pid: UInt32(100 + index), kind: "Codex", cwd: git.worktree, sessionId: "session-\(index)", task: source.task, activity: source.activity, state: index % 3 == 0 ? "Working" : "Idle", updatedAt: now, evidence: source.evidence, update: source.update, activityAt: now, git: git))
    }
    overview.local = AgentSnapshot(host: "benchmark", observedAt: now, agents: agents, warnings: [])
    var warm: [Double] = [], search: [Double] = []
    for _ in 0..<30 {
        overview.search.stringValue = ""; overview.rebuild(); warm.append(overview.performanceMetrics()["rebuild_ms"]!)
        overview.search.stringValue = "feature-1"; overview.rebuild(); search.append(overview.performanceMetrics()["rebuild_ms"]!)
    }
    func stats(_ samples: [Double]) -> [String: Double] { let sorted = samples.sorted(); return ["median": sorted[sorted.count / 2], "p95": sorted[Int(Double(sorted.count - 1) * 0.95)], "max": sorted.last!] }
    overview.search.stringValue = ""; overview.rebuild()
    var click: [Double] = [], draw: [Double] = []
    for _ in 0..<30 {
        let button = NSButton(); button.tag = 0
        let start = ProcessInfo.processInfo.systemUptime
        overview.toggleGroup(button)
        click.append((ProcessInfo.processInfo.systemUptime - start) * 1000)
        let frameStart = ProcessInfo.processInfo.systemUptime
        overview.window.contentView?.layoutSubtreeIfNeeded()
        overview.window.displayIfNeeded()
        draw.append((ProcessInfo.processInfo.systemUptime - frameStart) * 1000)
    }
    let metrics: [String: Any] = ["click_handler_ms": stats(click), "layout_display_ms": stats(draw), "interaction_metrics": overview.performanceMetrics(), "agents": agents.count, "warm_rebuild_ms": stats(warm), "search_ms": stats(search)]
    print(String(decoding: try! JSONSerialization.data(withJSONObject: metrics, options: [.sortedKeys]), as: UTF8.self))
}

final class HealthAuditTextView: NSTextView {
    var copiedText = ""
    override func copy(_ sender: Any?) { copiedText = (string as NSString).substring(with: selectedRange()) }
    override func paste(_ sender: Any?) { insertText("pasted", replacementRange: selectedRange()) }
}

func auditPromptClipboard() {
    let board = NSPasteboard.general
    let saved = (board.pasteboardItems ?? []).map { item in
        let copy = NSPasteboardItem()
        for type in item.types { if let data = item.data(forType: type) { copy.setData(data, forType: type) } }
        return copy
    }
    defer { board.clearContents(); board.writeObjects(saved) }
    let ui = Interface(present: true)
    defer { ui.question.orderOut(nil) }
    let row = Record(taskID: "clipboard", kind: "prompt", question: "Which change should ship?", project: "Clipboard", title: "Review", description: "Select a passage to reuse in your answer.", options: [], autoclose: nil, linkURL: nil, linkLabel: nil, createdAt: 0, presentedAt: nil, expiresAt: nil, status: "pending", result: nil, origin: nil)
    ui.add(row)
    let window = ui.question, editor = ui.field!.text
    func press(_ key: String, _ code: UInt16) {
        let event = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: .command, timestamp: 0, windowNumber: window.windowNumber, context: nil, characters: key, charactersIgnoringModifiers: key, isARepeat: false, keyCode: code)!
        precondition(window.performKeyEquivalent(with: event), "Prompt must handle Cmd-" + key)
    }
    let title = editor.enclosingScrollView!.superview!.subviews.compactMap { $0 as? NSTextField }.first { $0.stringValue == row.question }!
    title.selectText(nil)
    press("a", 0); press("c", 8)
    precondition(board.string(forType: .string) == row.question)
    precondition(window.makeFirstResponder(editor))
    press("v", 9)
    precondition(editor.string == row.question)
    press("a", 0); press("x", 7)
    precondition(editor.string.isEmpty && board.string(forType: .string) == row.question)
    press("v", 9)
    precondition(editor.string == row.question && ui.current?.taskID == row.taskID)
    let button = ui.field!.superview!.subviews.compactMap { $0 as? InfoButton }.first!
    let copy = button.menu!.item(withTitle: "Copy Text")!
    precondition(NSApp.sendAction(copy.action!, to: copy.target, from: copy))
    precondition(board.string(forType: .string) == [row.heading, row.question, row.description].joined(separator: "\n\n"))

    NativeArtifactEditor.installMenu()
    let settings = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 250, height: 60), styleMask: [.titled], backing: .buffered, defer: false)
    let field = NSTextField(string: "Field editor selection")
    settings.contentView!.addSubview(field); field.sizeToFit()
    NSApp.activate(ignoringOtherApps: true); settings.makeKeyAndOrderFront(nil); field.selectText(nil)
    defer { settings.orderOut(nil) }
    RunLoop.main.run(until: Date().addingTimeInterval(0.1))
    let edit = NSApp.mainMenu!.items.compactMap(\.submenu).first { $0.title == "Edit" }!
    for (key, code) in [("c", 8), ("x", 7), ("v", 9)] {
        let event = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: .command, timestamp: 0, windowNumber: settings.windowNumber, context: nil, characters: key, charactersIgnoringModifiers: key, isARepeat: false, keyCode: UInt16(code))!
        precondition(edit.performKeyEquivalent(with: event))
        precondition(board.string(forType: .string) == "Field editor selection")
        precondition(field.stringValue == (key == "x" ? "" : "Field editor selection"))
    }
    let request = try! JSONDecoder().decode(Request.self, from: Data(#"{"command":"secret","sync":true}"#.utf8))
    let prompt = SecretPrompt(request: request, form: SecretForm(fields: ["KEY"], login: false, destination: "Test")) { _ in }
    defer { prompt.cancel() }
    prompt.show()
    let entry = prompt.entries[0]
    let protectedValue = "synthetic secret"
    board.clearContents(); board.setString(protectedValue, forType: .string)
    func secretKey(_ key: String, _ code: UInt16) {
        let event = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: .command, timestamp: 0, windowNumber: prompt.window.windowNumber, context: nil, characters: key, charactersIgnoringModifiers: key, isARepeat: false, keyCode: code)!
        prompt.window.sendEvent(event)
    }
    secretKey("v", 9)
    precondition(entry.value == protectedValue)
    board.clearContents(); board.setString("keep clipboard", forType: .string)
    secretKey("a", 0); secretKey("c", 8); secretKey("x", 7)
    precondition(board.string(forType: .string) == "keep clipboard" && entry.value == protectedValue)
    print("Passed: copy prompt text, paste, select all, cut and paste in the floating reply editor")
}

func auditSecretInput() {
    let long = String(repeating: "synthetic-key-", count: 2000)
    let editor = GrowingTextInput(frame: NSRect(x: 0, y: 0, width: 432, height: 64))
    var wanted: CGFloat = 0; editor.heightChanged = { wanted = $0 }
    editor.stringValue = long
    precondition(editor.stringValue == long && wanted == 220 && editor.text.frame.height > 220)
    precondition(editor.text.isHorizontallyResizable == false && editor.text.isAutomaticQuoteSubstitutionEnabled == false)
    let requestData = try! JSONSerialization.data(withJSONObject: ["command":"secret", "sync":true, "project":"Synthetic test", "title":"Credentials", "question":"{\"fields\":[\"LOGIN\",\"PASSWORD\"],\"login\":true,\"destination\":\"Synthetic private file\"}"])
    let request = try! JSONDecoder().decode(Request.self, from: requestData)
    var form = SecretForm.decode(request)!
    let legacy = SecretPrompt(request: request, form: form) { _ in }
    precondition(legacy.mode.isHidden, "Old callers cannot receive public replies")
    form.reply = true
    var result: SecretOutcome?
    let prompt = SecretPrompt(request: request, form: form) { result = $0 }
    func capture(_ prompt: SecretPrompt, _ name: String) {
        guard let path = ProcessInfo.processInfo.environment["HEY_BOSS_SECRET_SCREENSHOT"] else { return }
        // Render this in-memory synthetic view only, never the desktop or an
        // installed credential prompt. Print rendering omits compositor-hosted
        // controls; review those interactively when screen capture is available.
        prompt.window.contentView?.layoutSubtreeIfNeeded()
        let view = prompt.window.contentView!
        precondition(view.bounds.contains(prompt.submit.frame), "Submit must remain visible at every size")
        let base = URL(fileURLWithPath: path)
        let url = name.isEmpty ? base : base.deletingPathExtension().appendingPathExtension(name + ".png")
        prompt.window.effectiveAppearance.performAsCurrentDrawingAppearance {
            let pdf = NSImage(data: view.dataWithPDF(inside: view.bounds))!
            let rendered = NSImage(size: view.bounds.size)
            rendered.lockFocus()
            NSColor.windowBackgroundColor.setFill(); view.bounds.fill()
            pdf.draw(in: view.bounds)
            rendered.unlockFocus()
            let bitmap = NSBitmapImageRep(data: rendered.tiffRepresentation!)!
            try! bitmap.representation(using: .png, properties: [:])!.write(to: url)
        }
    }
    precondition(!prompt.entries[0].maskedMode && prompt.entries[1].maskedMode && prompt.window.sharingType == .none)
    precondition(!prompt.submit.isEnabled)
    prompt.window.appearance = NSAppearance(named: .aqua)
    capture(prompt, "empty")
    prompt.entries[0].revealed.stringValue = "synthetic-login"
    prompt.entries[1].masked.stringValue = long
    prompt.entries.forEach { $0.updateCount() }; precondition(prompt.submit.isEnabled)
    prompt.entries[1].toggle.state = .on; prompt.entries[1].toggleVisibility()
    precondition(prompt.entries[1].revealed.stringValue == long && prompt.entries[1].masked.stringValue.isEmpty)
    prompt.window.contentView?.layoutSubtreeIfNeeded()
    capture(prompt, "revealed")
    prompt.window.setContentSize(NSSize(width: 600, height: 420))
    capture(prompt, "compact-revealed")
    prompt.entries[1].toggle.state = .off; prompt.entries[1].toggleVisibility()
    precondition(prompt.entries[1].masked.stringValue == long && prompt.entries[1].revealed.stringValue.isEmpty)
    capture(prompt, "compact-masked")
    prompt.window.setContentSize(NSSize(width: 680, height: 560))
    capture(prompt, "")
    prompt.window.appearance = NSAppearance(named: .darkAqua)
    capture(prompt, "dark")
    // End interactive editing before replacing the entire field programmatically.
    prompt.window.makeFirstResponder(nil)
    prompt.entries[1].masked.stringValue = String(repeating: "x", count: 65537)
    prompt.entries[1].updateCount(); precondition(!prompt.submit.isEnabled)
    capture(prompt, "invalid")
    prompt.finish(); precondition(result == nil, "Invalid input must not deliver")
    prompt.entries[1].masked.stringValue = long; prompt.entries[1].updateCount()
    prompt.finish(); precondition(result == .submitted(["synthetic-login",long]))
    precondition(prompt.entries.allSatisfy { $0.value.isEmpty } && prompt.completion == nil)
    let singleForm = SecretForm(fields: ["API_KEY"], login: false, destination: "Synthetic private file")
    let single = SecretPrompt(request: request, form: singleForm) { result = $0 }
    single.window.appearance = NSAppearance(named: .aqua)
    precondition(single.entries[0].maskedMode && !single.submit.isEnabled)
    capture(single, "single-empty")
    single.entries[0].masked.stringValue = long; single.entries[0].updateCount()
    precondition(single.submit.isEnabled)
    capture(single, "single-masked")
    single.entries[0].toggle.state = .on; single.entries[0].toggleVisibility()
    capture(single, "single-revealed")
    single.cancel(); precondition(single.entries[0].value.isEmpty && result == .cancelled)
    let responseText = "Synthetic reply\nUse the existing configuration 🦀."
    let responsePrompt = SecretPrompt(request: request, form: form) { result = $0 }
    responsePrompt.entries[1].masked.stringValue = long
    responsePrompt.mode.selectedSegment = 1; responsePrompt.changeMode()
    precondition(responsePrompt.credentialContent.isHidden && !responsePrompt.replyContent.isHidden)
    precondition(!responsePrompt.submit.isEnabled && responsePrompt.submit.title == "Send reply")
    responsePrompt.window.appearance = NSAppearance(named: .aqua)
    capture(responsePrompt, "reply-empty")
    for invalid in [" \n\t", String(repeating: "x", count: 8193), "synthetic\u{0}", "synthetic\u{1b}"] {
        responsePrompt.replyInput.stringValue = invalid; responsePrompt.validate()
        precondition(!responsePrompt.submit.isEnabled)
    }
    capture(responsePrompt, "reply-invalid")
    responsePrompt.replyInput.stringValue = responseText; responsePrompt.validate()
    precondition(responsePrompt.submit.isEnabled)
    capture(responsePrompt, "reply-light")
    responsePrompt.window.appearance = NSAppearance(named: .darkAqua)
    capture(responsePrompt, "reply-dark")
    responsePrompt.window.setContentSize(NSSize(width: 600, height: 398))
    capture(responsePrompt, "reply-compact")
    responsePrompt.replyInput.stringValue = String(repeating: "Synthetic long reply line.\n", count: 100)
    responsePrompt.validate(); capture(responsePrompt, "reply-long")
    responsePrompt.mode.selectedSegment = 0; responsePrompt.changeMode()
    precondition(responsePrompt.replyContent.isHidden && responsePrompt.submit.title == "Use credentials")
    precondition(!responsePrompt.submit.isEnabled, "Reply text must never satisfy credential validation")
    responsePrompt.mode.selectedSegment = 1; responsePrompt.changeMode()
    responsePrompt.replyInput.stringValue = responseText; responsePrompt.finish()
    precondition(result == .replied(responseText))
    precondition(responsePrompt.entries.allSatisfy { $0.value.isEmpty } && responsePrompt.replyInput.stringValue.isEmpty)
    responsePrompt.cancel(); precondition(result == .replied(responseText), "Completion is exactly once")
    var cancelled = false
    let discard = SecretPrompt(request: request, form: form) { cancelled = $0 == .cancelled }
    discard.entries[1].masked.stringValue = long; discard.replyInput.stringValue = responseText; discard.cancel()
    precondition(cancelled && discard.entries.allSatisfy { $0.value.isEmpty } && discard.replyInput.stringValue.isEmpty)
    var expired = false
    let timeout = SecretPrompt(request: request, form: form) { expired = $0 == .expired }
    timeout.entries[1].masked.stringValue = long; timeout.replyInput.stringValue = responseText; timeout.complete(.expired)
    precondition(expired && timeout.entries.allSatisfy { $0.value.isEmpty } && timeout.replyInput.stringValue.isEmpty)
    let prompts = SecretPrompts(present: false)
    var peers: [Int32] = [0,0]; precondition(socketpair(AF_UNIX, SOCK_STREAM, 0, &peers) == 0)
    let reply = Reply(peers[1]); shutdown(peers[0], SHUT_WR)
    precondition(reply.isConnected)
    prompts.handle(request, reply)
    let active = prompts.active.values.first!
    active.entries[0].revealed.stringValue = "synthetic-login"
    active.entries[1].masked.stringValue = long
    active.finish()
    let received = FileHandle(fileDescriptor: peers[0], closeOnDealloc: true)
    let response = try! JSONSerialization.jsonObject(with: received.readDataToEndOfFile()) as! [String: Any]
    precondition(response["status"] as? String == "ok" && prompts.active.isEmpty)
    try! received.close()
    precondition(socketpair(AF_UNIX, SOCK_STREAM, 0, &peers) == 0)
    signal(SIGPIPE, SIG_IGN)
    let disconnected = Reply(peers[1]); shutdown(peers[0], SHUT_WR)
    prompts.handle(request, disconnected); let pending = prompts.active.values.first!
    pending.entries[1].masked.stringValue = long
    Darwin.close(peers[0])
    // Wait for the polling callback even when the host is busy compiling.
    // Completion still requires both removal and clearing the synthetic values.
    let disconnectDeadline = Date().addingTimeInterval(10)
    while !prompts.active.isEmpty && Date() < disconnectDeadline {
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
    }
    precondition(prompts.active.isEmpty && pending.entries.allSatisfy { $0.value.isEmpty }, "Disconnected secret requests must be removed and their fields cleared")
    for expected in ["cancelled", "expired", "rejected", "busy", "replied"] {
        precondition(socketpair(AF_UNIX, SOCK_STREAM, 0, &peers) == 0)
        let statusReply = Reply(peers[1]); shutdown(peers[0], SHUT_WR)
        if expected == "rejected" {
            var raw = try! JSONSerialization.jsonObject(with: requestData) as! [String: Any]
            raw["sync"] = false
            let invalid = try! JSONDecoder().decode(Request.self, from: JSONSerialization.data(withJSONObject: raw))
            prompts.handle(invalid, statusReply)
        } else if expected == "busy" {
            // In-memory fixtures only; no extra requests or real secret windows.
            for _ in 0..<4 { prompts.active[UUID()] = SecretPrompt(request: request, form: form) { _ in } }
            prompts.handle(request, statusReply)
            prompts.active.removeAll()
        } else {
            prompts.handle(request, statusReply)
            prompts.active.values.first!.complete(expected == "replied" ? .replied(responseText) : expected == "expired" ? .expired : .cancelled)
        }
        let reader = FileHandle(fileDescriptor: peers[0], closeOnDealloc: true)
        let response = try! JSONSerialization.jsonObject(with: reader.readDataToEndOfFile()) as! [String: Any]
        precondition(response["status"] as? String == expected && response["task_id"] as? String == "secret")
        precondition(prompts.active.isEmpty)
        if expected == "replied" { precondition(response["result"] as? String == responseText) }
        else { precondition(response["result"] == nil) }
        try! reader.close()
    }
    let ui = Interface(present: false)
    let item = Record(taskID: UUID().uuidString, kind: "prompt", question: "Enter a long answer", project: "Synthetic test", title: "Long text", description: "", options: [], autoclose: nil, linkURL: nil, linkLabel: nil, createdAt: Date().timeIntervalSince1970, presentedAt: nil, expiresAt: nil, status: "pending", result: nil, origin: nil)
    ui.add(item); let oldHeight = ui.question.frame.height
    ui.field!.stringValue = long
    precondition(ui.field!.stringValue == long && ui.field!.frame.height == 220 && ui.question.frame.height > oldHeight)
    ui.question.orderOut(nil)
    print("Passed: long wrapping input, masked credential pair, reveal, cancellation and clearing")
}


func auditWebInbox(root:URL) {
    let store=try! Store(root.appendingPathComponent("web-inbox.db").path)
    func request(_ command:String,_ id:String?=nil,_ fields:[String:Any]=[:])->[String:Any] {
        var raw=fields;raw["command"]=command;raw["sync"]=false;if let id { raw["task_id"]=id }
        let decoded=try! JSONDecoder().decode(Request.self,from:JSONSerialization.data(withJSONObject:raw))
        var fds:[Int32]=[0,0];precondition(socketpair(AF_UNIX,SOCK_STREAM,0,&fds)==0)
        store.handle(decoded,Reply(fds[1]))
        let input=FileHandle(fileDescriptor:fds[0],closeOnDealloc:true)
        let response=try! JSONSerialization.jsonObject(with:input.readDataToEndOfFile()) as! [String:Any]
        if response["status"] as? String == "ok" { precondition(!(response["task_id"] as? String ?? "").isEmpty, "Inbox replies must support the CLI response contract") }
        if let result=response["result"] as? String { return try! JSONSerialization.jsonObject(with:Data(result.utf8)) as! [String:Any] }
        return response
    }
    let creation=request("update",nil,["project":"Fixture","title":"Report","question":"# Markdown","description":"Summary","issue":["project":"github.com/example/repo","number":7],"comments_enabled":false])
    let id=creation["task_id"] as! String
    let reference=try! store.database.get(id).issue
    precondition(reference?.number==7)
    let listReply=request("inbox_list")
    let summaries=listReply["tasks"] as! [[String:Any]]
    precondition(summaries.count==1 && summaries[0]["question"]==nil && summaries[0]["attachment"]==nil)
    let countReply=request("inbox_list",nil,["count_only":true])
    precondition(countReply["unread"] as? Int==1 && countReply["tasks"]==nil, "Unread badges must not receive notice rows")
    let historical = Record(taskID:"historical",kind:"update",question:String(repeating:"Archived document body.",count:10000),project:"History only",title:"Old report",description:"",options:[],autoclose:nil,linkURL:nil,linkLabel:nil,createdAt:0,presentedAt:nil,expiresAt:nil,status:"ok",result:nil,origin:nil)
    try! store.database.save(historical)
    try! store.database.execute("INSERT INTO dialogs(id,status,body) VALUES('damaged','ok','invalid json')")
    let unreadReply = request("inbox_unread")
    precondition((unreadReply["tasks"] as! [[String:Any]]).count == 1)
    precondition(unreadReply["unread"] as? Int == 1 && unreadReply["archived"] as? Int == 1)
    precondition((unreadReply["projects"] as! [String]).contains("History only"))
    precondition((try! JSONSerialization.data(withJSONObject:unreadReply)).count < 4096, "Unread must not transfer archived documents")
    try! store.database.execute("DELETE FROM dialogs WHERE id IN ('historical','damaged')")
    precondition((request("inbox_view",id)["task"] as! [String:Any])["status"] as? String=="pending")
    _=request("inbox_link",id,["issue":["project":"github.com/example/repo","number":8]])
    var row=try! store.database.get(id)
    precondition(row.status=="pending" && row.issue?.number==8 && row.question=="# Markdown" && row.completedAt==nil)
    _=request("inbox_link",id);row=try! store.database.get(id);precondition(row.issue==nil && row.status=="pending")
    _=request("inbox_read",id);row=try! store.database.get(id);precondition(row.status=="ok" && row.completedAt != nil)
    _=request("inbox_link",id,["issue":["project":"github.com/example/repo","number":9]])
    precondition((try! store.database.get(id)).status=="ok")
    var question=Record(taskID:"question",kind:"approval",question:"Ship?",project:"Fixture",title:"Ship",description:"Details",options:["Approve","Reject"],autoclose:nil,linkURL:nil,linkLabel:nil,createdAt:1,presentedAt:nil,expiresAt:nil,status:"pending",result:nil,origin:nil)
    try! store.database.save(question)
    _=request("inbox_read","question");precondition((try! store.database.get("question")).status=="pending")
    precondition(request("inbox_respond","question",["question":"Invalid"])["status"] as? String=="error")
    _=request("inbox_respond","question",["question":"Approve"])
    _=request("inbox_respond","question",["question":"Reject"])
    precondition((try! store.database.get("question")).result=="Approve")
    question=Record(taskID:"cancel",kind:"prompt",question:"Why?",project:"Fixture",title:"Why",description:"",options:[],autoclose:nil,linkURL:nil,linkLabel:nil,createdAt:1,presentedAt:nil,expiresAt:nil,status:"pending",result:nil,origin:nil)
    try! store.database.save(question);_=request("inbox_dismiss","cancel")
    precondition((try! store.database.get("cancel")).status=="cancelled" && (try! store.database.get("cancel")).result==nil)
    var review=Record(taskID:"review",kind:"update",question:"# Review",project:"Fixture",title:"Review",description:"",options:[],autoclose:nil,linkURL:nil,linkLabel:nil,createdAt:1,presentedAt:nil,expiresAt:nil,status:"pending",result:nil,origin:nil)
    review.commentsEnabled=true;try! store.database.save(review);_=request("inbox_read","review")
    precondition((try! store.database.get("review")).status=="pending")
    _=request("inbox_comment","review",["question":"**Feedback**","description":"Quoted source"])
    precondition((try! store.database.get("review")).comments?.first?.quote=="Quoted source")
    _=request("inbox_finish_review","review")
    precondition((try! store.database.get("review")).status=="ok")
    precondition(request("inbox_link",id,["issue":["project":"","number":0]])["status"] as? String=="error")
    for (taskID,kind,isReview) in [("clear-update","update",false),("clear-alert","alert",false),("clear-question","approval",false),("clear-prompt","prompt",false),("clear-review","update",true),("new-arrival","alert",false)] {
        var item=Record(taskID:taskID,kind:kind,question:"Body",project:"Fixture",title:taskID,description:"Summary",options:["Approve","Reject"],autoclose:nil,linkURL:nil,linkLabel:nil,createdAt:1,presentedAt:nil,expiresAt:nil,status:"pending",result:nil,origin:nil)
        item.commentsEnabled=isReview
        try! store.database.save(item)
    }
    precondition(request("inbox_clear",nil,["task_ids":["clear-update","missing"]])["status"] as? String=="error")
    precondition((try! store.database.get("clear-update")).status=="pending")
    for ids in [[],[""],["clear-update","clear-update"]] as [[String]] { precondition(request("inbox_clear",nil,["task_ids":ids])["status"] as? String=="error") }
    let winnerEncoder=JSONEncoder();winnerEncoder.outputFormatting = [.sortedKeys]
    let winners=try! winnerEncoder.encode(store.database.get("question"))
    let clearedIDs=["clear-update","clear-alert","clear-question","clear-prompt","clear-review","question",id]
    precondition(request("inbox_clear",nil,["task_ids":clearedIDs])["cleared"] as? Int==5)
    for taskID in clearedIDs.prefix(5) {
        let item=try! store.database.get(taskID)
        precondition(item.status == (taskID=="clear-update" || taskID=="clear-alert" ? "ok" : "cancelled") && item.result==nil && item.completedAt != nil)
    }
    precondition((try! store.database.get("new-arrival")).status=="pending")
    precondition(try! winnerEncoder.encode(store.database.get("question"))==winners)
    precondition(request("inbox_clear",nil,["task_ids":clearedIDs])["cleared"] as? Int==0)
    precondition((try! store.database.pendingCount())==1)
    try! store.database.execute("INSERT INTO dialogs VALUES('damaged','pending','invalid JSON')")
    let finalCount=request("inbox_list",nil,["count_only":true])
    let finalList=request("inbox_list")
    precondition(finalCount["unread"] as? Int==finalList["unread"] as? Int && finalCount["unread"] as? Int==1)
    precondition(finalCount["tasks"]==nil && (try! JSONSerialization.data(withJSONObject:finalCount)).count<100)
    let linked=request("inbox_list",nil,["issue":["project":"github.com/example/repo","number":9]])
    let linkedRows=linked["tasks"] as! [[String:Any]]
    precondition(linkedRows.count==1 && linkedRows[0]["taskID"] as? String==id, "Related notices must exclude other issues and unlinked history")
    precondition(linked["unread"] as? Int==finalCount["unread"] as? Int, "Related reads must keep the global unread total")
    for reference in [["project":"github.com/example/repo","number":8],["project":"github.com/other/repo","number":9],["project":"github.com/example/repo","number":9,"host":"remote"]] as [[String:Any]] {
        precondition((request("inbox_list",nil,["issue":reference])["tasks"] as! [[String:Any]]).isEmpty)
    }
    precondition(request("inbox_list",nil,["issue":["project":"","number":0]])["status"] as? String=="error")
    let relatedReference=IssueReference(project:"github.com/example/repo",number:9,host:nil)
    func relatedReadSteps() -> Int {
        var steps=0
        withUnsafeMutablePointer(to:&steps) { pointer in
            sqlite3_trace_v2(store.database.db,UInt32(SQLITE_TRACE_PROFILE),{ _,context,statement,_ in
                if let context, let statement {
                    context.assumingMemoryBound(to:Int.self).pointee += Int(sqlite3_stmt_status(OpaquePointer(statement),SQLITE_STMTSTATUS_VM_STEP,0))
                }
                return 0
            },pointer)
            defer { sqlite3_trace_v2(store.database.db,0,nil,nil) }
            precondition((try! store.database.inboxRelatedRows(relatedReference)).count==1)
            precondition((try! store.database.inboxUnreadCount())==1)
        }
        return steps
    }
    let stepsBefore=relatedReadSteps()
    try! store.database.execute("WITH RECURSIVE n(x) AS (VALUES(1) UNION ALL SELECT x+1 FROM n WHERE x<8192) INSERT INTO dialogs SELECT 'history-'||x,'ok',json_object('kind','update','title','Unrelated history','issue',json_object('project','other','number',9)) FROM n")
    let stepsAfter=relatedReadSteps()
    precondition(stepsAfter <= stepsBefore+20, "Related reads must not scan unrelated history")
    let scaledUnread = request("inbox_unread")
    precondition((scaledUnread["tasks"] as! [[String:Any]]).count == 1)
    precondition((scaledUnread["archived"] as! Int) >= 8192)
    precondition((try! JSONSerialization.data(withJSONObject:scaledUnread)).count < 4096, "Unread transfer must stay bounded as Activity grows")
    print("Related notice lookup: \(stepsBefore) → \(stepsAfter) VM steps after 8192 unrelated records")
    _=request("inbox_link",id,["issue":["project":"github.com/example/repo","number":9,"host":"remote"]])
    precondition((try! store.database.inboxRelatedRows(relatedReference)).isEmpty)
    precondition((request("inbox_list",nil,["issue":["project":"github.com/example/repo","number":9,"host":"remote"]])["tasks"] as! [[String:Any]]).count==1)
    print("Passed: web Inbox summaries, Markdown, creation links, relationship-only link/unlink, archived linking, read receipts, question read safety, invalid answers, winning answer preservation, cancellation, review comments and finish")
}

func auditOptimisticNotifications() {
    let ui = Interface(present: false)
    func row(_ id: String, kind: String = "alert") -> Record {
        Record(taskID: id, kind: kind, question: "Notification content", project: "Synthetic", title: "Open me", description: "Description", options: [], autoclose: nil, linkURL: nil, linkLabel: nil, createdAt: 1, presentedAt: nil, expiresAt: nil, status: "pending", result: nil, origin: nil)
    }
    let notice = row("notice")
    var sent: [String] = []
    ui.onComplete = { id, _ in sent.append(id) } // Deliberately never acknowledges.
    ui.onDismissMany = { sent += $0 }
    ui.add(notice)
    ui.cards[0].contentClick.activate()
    precondition(ui.previews[notice.taskID] != nil, "Clicking the card must open it")
    precondition(ui.cards.isEmpty && sent == [notice.taskID], "Opening must dismiss immediately without an acknowledgement")
    ui.add(notice)
    precondition(ui.cards.isEmpty, "A stale refresh cannot resurrect an in-flight dismissal")
    ui.retryCompletion([notice.taskID], message: "Synthetic offline response")
    precondition(ui.cards.count == 1, "Failed actions must restore a retryable notice")
    ui.add(row("second")); ui.closeAll.invoke()
    precondition(ui.cards.isEmpty, "Close all must not wait for requests")
    ui.add(row("arrival"))
    ui.remove(notice.taskID) // First acknowledgement succeeded; second failed.
    ui.retryCompletion([notice.taskID, "second"], message: "Synthetic partial failure")
    precondition(Set(ui.cards.map { $0.row.taskID }) == Set(["second", "arrival"]), "Restore only failed notices and preserve concurrent arrivals")
    ui.add(row("question", kind: "prompt"))
    ui.field!.stringValue = "Keep this draft"
    ui.answer("Keep this draft")
    precondition(ui.current == nil, "Submitting moves on before acknowledgement")
    ui.retryCompletion(["question"], message: "Synthetic offline response")
    precondition(ui.current?.taskID == "question" && ui.field?.stringValue == "Keep this draft", "Restore unsent answer text")
    Array(ui.previews.values).forEach { $0.close() }
    var review = row("review-draft",kind:"update")
    review.commentsEnabled = true
    let preview = Preview(review,openURL:{ _ in })
    preview.reviewSidebar!.composer.string = "Retain unsaved review feedback"
    var save: ((Result<Record,Error>) -> Void)?
    preview.saveComment = { _,_,_,_,_,completion in save = completion }
    preview.makeKeyAndOrderFront(nil)
    preview.performClose(nil)
    precondition(!preview.isVisible && save != nil, "Review close waits for draft persistence")
    save?(.failure(StorageError(description:"Synthetic draft save failure")))
    precondition(preview.isVisible && preview.reviewSidebar!.composer.string == "Retain unsaved review feedback", "Failed review save loses the draft")
    preview.close()
    let large = Record(taskID:"large",kind:"update",question:String(repeating:"# A heading\n\nSome **formatted** content with a [link](https://example.com).\n\n",count:15000),project:"Synthetic",title:"Large document",description:"",options:[],autoclose:nil,linkURL:nil,linkLabel:nil,createdAt:1,presentedAt:nil,expiresAt:nil,status:"pending",result:nil,origin:nil)
    let started = ProcessInfo.processInfo.systemUptime
    let largePreview = Preview(large,openURL:{ _ in })
    let elapsed = ProcessInfo.processInfo.systemUptime - started
    precondition(elapsed < 0.5, "Large document opening parses the entire body on the main thread")
    precondition(largePreview.text.string.isEmpty && largePreview.loadingView != nil)
    largePreview.close()
    print("Large document initial preview: \(Int(elapsed * 1000))ms")
    print("Passed: card clicks open immediately; optimistic read, dismiss-all and answers; stale-refresh suppression; partial rollback and draft recovery")
}


func auditNotificationClicks() {
    let window = panel("Synthetic notification click audit")
    window.setFrame(NSRect(x:80,y:100,width:360,height:250),display:true)
    var opens = 0, completions = 0, toggles = 0
    let row = Record(taskID:"click",kind:"update",question:"# Document",project:"Clicks",title:"Clickable title",description:"Clickable notification content",options:[],autoclose:nil,linkURL:nil,linkLabel:nil,createdAt:1,presentedAt:nil,expiresAt:nil,status:"pending",result:nil,origin:nil)
    let card = Card(row,open:{ opens += 1 },openURL:{ _ in },complete:{ _,_ in completions += 1 })
    window.contentView!.addSubview(card.view)
    window.makeKeyAndOrderFront(nil)
    NSApp.activate(ignoringOtherApps:true)
    RunLoop.main.run(until:Date().addingTimeInterval(0.2))
    func snapshot(_ expanded: Bool?) {
        guard let directory = ProcessInfo.processInfo.environment["HEY_BOSS_AUDIT_SNAPSHOT_DIR"] else { return }
        try! FileManager.default.createDirectory(atPath:directory,withIntermediateDirectories:true)
        let state = expanded.map { $0 ? "expanded" : "collapsed" } ?? "card"
        for dark in [false, true] {
            // Bitmap exports need solid backing for compositor-owned glass.
            // Use duplicate views so captures cannot alter the event fixture.
            let sample = Card(row,open:{},openURL:{ _ in },complete:{ _,_ in })
            sample.configure(grouped:expanded != nil)
            sample.view.drawsSurface = false
            let group = ProjectGroup("Clicks",toggle:{},clear:{})
            if let expanded { group.update([sample],expanded:expanded) }
            let surface = expanded == nil ? sample.view : group.view
            surface.drawsSurface = false
            let canvas = AuditCanvas(frame:NSRect(x:0,y:0,width:360,height:surface.frame.height + 16))
            surface.frame.origin = NSPoint(x:8,y:8)
            canvas.addSubview(surface)
            let preview = NSWindow(contentRect:canvas.bounds,styleMask:[.borderless],backing:.buffered,defer:false)
            preview.isReleasedWhenClosed = false
            preview.contentView = canvas
            preview.appearance = NSAppearance(named:dark ? .darkAqua : .aqua)
            canvas.layoutSubtreeIfNeeded()
            let bitmap = canvas.bitmapImageRepForCachingDisplay(in:canvas.bounds)!
            canvas.cacheDisplay(in:canvas.bounds,to:bitmap)
            let path = URL(fileURLWithPath:directory).appendingPathComponent("notification-click-\(state)-\(dark ? "dark" : "light").png")
            try! bitmap.representation(using:.png,properties:[:])!.write(to:path)
            withExtendedLifetime((sample,group)) { preview.close() }
        }
    }
    func click(_ view: NSView, drag: Bool = false) {
        // The audit drives AppKit without NSApplication.run(). Earlier fixtures
        // leave window/activation events queued; dispatch those before timestamping
        // this gesture, just as an idle application's event loop would.
        let readyBy = ProcessInfo.processInfo.systemUptime + 10
        while let event = NSApp.nextEvent(matching:.any,until:.distantPast,inMode:.default,dequeue:true) {
            NSApp.sendEvent(event)
            precondition(ProcessInfo.processInfo.systemUptime < readyBy,"Native event queue did not settle before mouse input")
        }
        window.contentView!.layoutSubtreeIfNeeded()
        let point = view.convert(NSPoint(x:view.bounds.midX,y:view.bounds.midY),to:nil)
        let events: [NSEvent.EventType] = drag ? [.leftMouseDown,.leftMouseDragged,.leftMouseUp] : [.leftMouseDown,.leftMouseUp]
        for (index,type) in events.enumerated() {
            let position = NSPoint(x:point.x + (drag && index > 0 ? 50 : 0),y:point.y)
            let event = NSEvent.mouseEvent(with:type,location:position,modifierFlags:[],timestamp:ProcessInfo.processInfo.systemUptime + Double(index) * 0.02,windowNumber:window.windowNumber,context:nil,eventNumber:index,clickCount:1,pressure:type == .leftMouseUp ? 0 : 1)!
            NSApp.postEvent(event,atStart:false)
        }
        // AppKit's first mouse-down can outlast a short fixed pump interval.
        // Buttons consume mouse-up in their tracking loop, so their action also
        // confirms dispatch. Keep the behavior assertions below independent.
        let before = (opens, completions, toggles)
        let until = ProcessInfo.processInfo.systemUptime + 5
        var dispatched = false
        while !dispatched && ProcessInfo.processInfo.systemUptime < until {
            if let event = NSApp.nextEvent(matching:.any,until:Date().addingTimeInterval(0.005),inMode:.default,dequeue:true) {
                NSApp.sendEvent(event)
                dispatched = event.type == .leftMouseUp && event.windowNumber == window.windowNumber
            }
            RunLoop.main.run(until:Date().addingTimeInterval(0.005))
            dispatched = dispatched || (opens, completions, toggles) != before
        }
        precondition(dispatched, "Native mouse sequence did not finish dispatching")
    }
    snapshot(nil)
    click(card.body)
    precondition(opens == 1 && completions == 1, "Native body mouse click was swallowed")
    click(card.header)
    precondition(opens == 2 && completions == 2, "Title click conflicts with dragging")
    click(card.header,drag:true)
    precondition(opens == 2, "Dragging must not open a notice")
    click(card.link!)
    precondition(opens == 3 && completions == 3, "CTA fired twice through the parent click handler")
    click(card.close)
    precondition(opens == 3 && completions == 4, "Dismiss must not open the notice")
    card.view.removeFromSuperview()
    let group = ProjectGroup("Clicks",toggle:{ toggles += 1 },clear:{})
    group.update([card],expanded:false)
    window.contentView!.addSubview(group.view)
    snapshot(false)
    click(group.summary)
    precondition(toggles == 1, "Group summary must expand on click")
    group.update([card],expanded:true)
    snapshot(true)
    click(card.body)
    precondition(opens == 4 && toggles == 1, "Nested card click must not collapse its group")
    window.close()
    print("Passed: native mouse events open body/title, preserve dragging, avoid duplicate CTA/dismiss actions, expand groups and isolate nested card clicks")
}

// Run every imported document and hand-built renderer node through AppKit.
func auditPoeMarkdownCorpus(_ path: String) {
    let data=try! Data(contentsOf:URL(fileURLWithPath:path))
    let corpus=try! JSONSerialization.jsonObject(with:data) as! [String:Any]
    var cases=corpus["documents"] as! [[String:Any]]
    func adapt(_ original: [String:Any]) -> [String:Any] {
        var node=original
        node["lineStart"]=1; node["lineEnd"]=1
        let type=node["type"] as! String
        var children=(node["children"] as? [[String:Any]] ?? []).map(adapt)
        if type=="alert" {node["value"]=(node["kind"] as? String)?.capitalized}
        if type=="footnoteReference" || type=="footnoteDefinition" {node["value"]=node["label"]}
        if type=="image", let alt=node["alt"] as? String {children=[adapt(["type":"text","value":alt])]}
        if type=="listItem", let checked=node["checked"] as? Bool {children.insert(adapt(["type":"task","checked":checked]),at:0)}
        if type=="list", node["ordered"] as? Bool == false {node.removeValue(forKey:"start")}
        if type=="list", node["ordered"] as? Bool == true && node["start"]==nil {node["start"]=1}
        if type=="table", let align=node["align"] as? [Any] {node["align"]=align.map { $0 as? String ?? "left" }}
        if !children.isEmpty {node["children"]=children}
        return node
    }
    for fixture in corpus["renderNodes"] as! [[String:Any]] {
        cases.append(["name":fixture["test"]!,"ast":adapt(fixture["ast"] as! [String:Any])])
    }
    let pasteboard=NSPasteboard(name:.init("hey-boss-nova-corpus-"+UUID().uuidString))
    defer {pasteboard.releaseGlobally()}
    var count=0
    for fixture in cases {
        autoreleasepool {
            let bytes=try! JSONSerialization.data(withJSONObject:fixture["ast"]!)
            let node=try! JSONDecoder().decode(NativeMarkdownNode.self,from:bytes)
            let rendered=NativeMarkdownRenderer.render(node)
            let text=DocumentText(frame:NSRect(x:0,y:0,width:720,height:640))
            text.isEditable=false; text.isSelectable=true
            text.textStorage!.setAttributedString(rendered)
            text.copyPasteboard=pasteboard
            text.selectAll(nil)
            if rendered.length>0 {
                text.copy(nil)
                precondition(pasteboard.string(forType:.string) != nil,"Copy failed: \(fixture["name"]!)")
                precondition(pasteboard.data(forType:.rtf) != nil,"Rich copy failed: \(fixture["name"]!)")
            }
            func literals(_ node: NativeMarkdownNode, insideTable: Bool = false) -> [String] {
                if ["tableRow","tableCell"].contains(node.type) && !insideTable {return []}
                if ["frontmatter","image"].contains(node.type) {return []}
                if ["text","html","inlineCode","code"].contains(node.type) {return [node.value ?? ""]}
                return (node.children ?? []).flatMap { literals($0,insideTable:insideTable || node.type == "table") }
            }
            let string=rendered.string as NSString
            var cursor=0
            for value in literals(node) where !value.isEmpty {
                let found=string.range(of:value,range:NSRange(location:cursor,length:string.length-cursor))
                precondition(found.location != NSNotFound,"Native rendering lost text \(value.debugDescription) in \(fixture["name"]!)")
                cursor=NSMaxRange(found)
            }
            count += 1
        }
    }
    print("Passed: all \(count) upstream document/renderer inputs retain text order and native plain/rich selection copying")
}

func auditArtifactLibrary() {
    let root = URL(fileURLWithPath: FileManager.default.currentDirectoryPath).appendingPathComponent(".viewer-library-tests-" + UUID().uuidString)
    try! FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let cli = root.appendingPathComponent("fixture")
    try! Data("""
    #!/bin/sh
    case "$*" in
      *projects*) echo '{"projects":[{"id":"named:Atlas","name":"Atlas"},{"id":"named:Studio","name":"Studio"}]}' ;;
      *"--project global"*) exit 1 ;;
      *slow*) sleep 0.3; echo '{"artifacts":[{"id":"stale","title":"Stale response"}]}' ;;
      *"--offset 2"*) echo '{"artifacts":[{"id":"page-two","title":"An older document"}],"more":false}' ;;
      *missing*) echo '{"artifacts":[]}' ;;
      *failure*) exit 1 ;;
      *Studio*) echo '{"artifacts":[{"id":"studio","title":"A different project","preview":"Studio document preview","updated_at":1792079305000}]}' ;;
      *) echo '{"artifacts":[{"id":"atlas","title":"A thoughtful release","preview":"Bring the details together. A calm space for plans, decisions, and the work ahead.","updated_at":1792079305000},{"id":"empty","title":"A fresh page","preview":"","updated_at":1792079305000}],"more":true}' ;;
    esac
    """.utf8).write(to: cli)
    try! FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: cli.path)
    let quickFile = root.appendingPathComponent("Quick.md")
    try! Data("# Quick viewer".utf8).write(to: quickFile)
    let quick = NativeArtifactEditor(launch: ArtifactLaunch(project: "global", file: quickFile.path), journalRoot: root, cli: cli.path, present: false, quickView: true)
    quick.window.orderFront(nil)
    defer { quick.window.close() }
    let editor = NativeArtifactEditor(launch: ArtifactLaunch(project: "named:Atlas", host: "test-host"), journalRoot: root, cli: cli.path, present: false)
    precondition(quick.window.toolbar!.identifier != editor.window.toolbar!.identifier, "Dynamic library controls must not synchronize into CLI windows")
    precondition(quick.window.toolbar!.items.contains { $0.itemIdentifier.rawValue == "catch-up" }, "Opening the library preserves the quick viewer toolbar")
    defer { editor.window.delegate = nil; editor.window.close() }
    func wait(_ condition: () -> Bool) {
        let deadline = Date().addingTimeInterval(5)
        while !condition() && Date() < deadline { RunLoop.main.run(until: Date().addingTimeInterval(0.01)) }
        precondition(condition(), "Library operation completed")
    }
    wait { editor.documents.count == 2 && editor.projectPicker.numberOfItems == 2 }
    precondition(!editor.gallery.isHidden && editor.page.isHidden, "Home displays documents instead of a blank editor")
    precondition(!editor.libraryScroll.isHidden && !editor.libraryHeader.isHidden, "Recent documents remain available on the library screen")
    precondition(editor.window.toolbar!.items.allSatisfy { !["outline", "format", "sharing", "catch-up", "reading"].contains($0.itemIdentifier.rawValue) }, "The library omits document-only controls")
    precondition(editor.documents[0].preview?.contains("calm space") == true, "List previews reach the native gallery without per-document reads")
    precondition(Calendar.current.component(.year, from: editor.documents[0].updatedDate!) == 2026, "Artifact timestamps use milliseconds")
    editor.moreDocuments()
    wait { editor.documents.count == 3 }
    precondition(editor.documents.last?.id == "page-two" && !editor.libraryMore, "Pagination keeps older documents reachable")
    var opened: [ArtifactLaunch] = []
    editor.onOpen = { opened.append($0) }
    editor.gallery.list.selectRowIndexes(IndexSet(integer: 0), byExtendingSelection: false); editor.gallery.activate()
    precondition(opened.count == 1 && opened[0].id == "atlas" && opened[0].host == "test-host")
    editor.projectPicker.selectItem(at: 1); editor.selectProject()
    wait { editor.documents.first?.id == "studio" }
    editor.newDocument()
    precondition(opened.last?.project == "named:Studio" && opened.last?.host == "test-host", "New documents use the selected project and authority")
    precondition(editor.session.launch.project == "named:Atlas", "Browsing another project never retargets an editing session")
    editor.search.stringValue = "slow"; editor.refreshLibrary()
    editor.search.stringValue = ""; editor.refreshLibrary()
    wait { !editor.libraryLoading }
    RunLoop.main.run(until: Date().addingTimeInterval(0.4))
    precondition(editor.documents.first?.id == "studio", "Late search responses cannot replace the current project or query")
    editor.search.stringValue = "missing"; editor.refreshLibrary()
    wait { !editor.libraryLoading }
    precondition(editor.documents.isEmpty && editor.gallery.message.stringValue == "No matching documents")
    editor.search.stringValue = "failure"; editor.refreshLibrary()
    wait { !editor.libraryLoading }
    precondition(editor.gallery.message.stringValue == "Couldn’t load documents" && !editor.gallery.retry.isHidden, "Failures are visible and retryable")
    precondition(editor.gallery.heading.stringValue == "Studio" && editor.gallery.subtitle.stringValue.isEmpty, "A failed request must not claim the project has zero documents")
    editor.search.stringValue = ""; editor.refreshLibrary()
    wait { editor.documents.count == 1 }
    for file in [nil, cli.path] as [String?] {
        let unscoped = NativeArtifactEditor(launch: ArtifactLaunch(project: "global", file: file), journalRoot: root, cli: cli.path, present: false)
        if file != nil {
            precondition(!unscoped.libraryStarted && unscoped.listGeneration == 0, "Opening a file does not fetch the hidden library")
            unscoped.toggleFocus()
        }
        wait { unscoped.documents.count == 2 && !unscoped.libraryLoading }
        precondition(unscoped.libraryProject == "named:Atlas" && !unscoped.libraryFailed, "Local skill files and restored global windows browse a registered project")
        precondition(!unscoped.projectPicker.itemTitles.contains("global") && unscoped.gallery.heading.stringValue == "Atlas" && unscoped.gallery.subtitle.stringValue == "2+ documents")
        precondition(unscoped.session.launch.project == "global" && unscoped.session.launch.file == file, "Resolving the library must not retarget the open file")
        unscoped.window.delegate = nil; unscoped.window.close()
    }
    let history = ArtifactRecentDocuments(root: root)
    let earlierCount = history.read().count
    let local = ArtifactLaunch(project: "global", title: "ignored", body: "private body", file: root.appendingPathComponent("Proposal.md").path, skillSession: "private-session")
    history.record(local, title: "Agent architecture proposal")
    history.record(ArtifactLaunch(project: "named:Atlas", id: "atlas", host: "test-host"), title: "Release notes")
    history.record(local, title: "Architecture proposal")
    let restored = ArtifactRecentDocuments(root: root).read()
    precondition(restored.count == earlierCount + 2 && restored[0].title == "Architecture proposal", "History persists, updates titles, and deduplicates file opens")
    precondition(restored.allSatisfy { $0.body == nil && $0.skillSession == nil && $0.recoveryID == nil }, "History stores navigation metadata only")
    history.record(ArtifactLaunch(project: "named:Atlas", id: "atlas", host: "other-host"), title: "Other authority")
    history.record(ArtifactLaunch(project: "named:Atlas"), title: "Library")
    precondition(history.read().count == earlierCount + 3, "Authorities remain distinct and library opens are not documents")
    editor.search.stringValue = "Architecture"; editor.refreshRecentDocuments()
    precondition(editor.recentDocuments.count == 1 && editor.recentDocuments[0].file == local.file)
    editor.table.selectRowIndexes(IndexSet(integer: 0), byExtendingSelection: false)
    precondition(opened.last?.file == local.file, "Recent local files reopen their original path")
    editor.search.stringValue = ""; editor.refreshRecentDocuments()
    // A large library creates cells only for the visible viewport.
    let many = (0..<10000).map { ArtifactLibraryDocument(id: String($0), title: "Document \($0)", preview: "A short excerpt", updated_at: nil) }
    editor.gallery.update(many, project: "Atlas", query: "", loading: false, failed: false, hasMore: false, open: { _ in })
    editor.window.contentView!.layoutSubtreeIfNeeded()
    var visible = 0
    editor.gallery.list.enumerateAvailableRowViews { _, _ in visible += 1 }
    precondition(visible < 50 && editor.gallery.list.numberOfRows == 10000, "Large libraries reuse only visible native rows")
    editor.renderLibrary()
    if let directory = ProcessInfo.processInfo.environment["HEY_BOSS_LIBRARY_SCREENSHOTS"] {
        try! FileManager.default.createDirectory(atPath: directory, withIntermediateDirectories: true)
        editor.projectPicker.selectItem(at: 0); editor.selectProject()
        wait { editor.documents.count == 2 }
        let samples = editor.documents
        for (name, width, appearance) in [("light", 1100.0, NSAppearance.Name.aqua), ("dark", 1100.0, .darkAqua), ("compact", 720.0, .aqua), ("empty", 960.0, .aqua), ("search", 720.0, .aqua), ("error", 720.0, .darkAqua), ("long", 720.0, .darkAqua)] {
            editor.documents = ["empty", "search", "error"].contains(name) ? [] : samples
            editor.libraryMore = ["light", "dark", "compact"].contains(name)
            editor.search.stringValue = name == "search" ? "unmatched" : ""
            editor.libraryFailed = name == "error"
            if name == "long" {
                editor.documents = [ArtifactLibraryDocument(id: "long", title: "A long title about planning a thoughtful release across every connected device 🦀", preview: String(repeating: "Keep every detail clear, even when ideas take a little more room. ", count: 6), updated_at: nil)]
            }
            editor.table.reloadData(); editor.renderLibrary()
            editor.window.appearance = NSAppearance(named: appearance)
            editor.window.setContentSize(NSSize(width: width, height: 740)); editor.window.orderFront(nil)
            editor.window.contentView!.layoutSubtreeIfNeeded()
            RunLoop.main.run(until: Date().addingTimeInterval(0.1))
            let view = editor.window.contentView!, bitmap = view.bitmapImageRepForCachingDisplay(in: view.bounds)!
            view.cacheDisplay(in: view.bounds, to: bitmap)
            try! bitmap.representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: directory).appendingPathComponent(name + ".png"))
            precondition(editor.gallery.list.tableColumns[0].width <= editor.gallery.scroll.contentView.bounds.width, "Document rows fit the viewport")
        }
    }
    editor.session.adopt(ArtifactDocument(id: "atlas", title: "A thoughtful release", body: "Original", version: 1))
    editor.loaded()
    precondition(!editor.libraryScroll.isHidden && editor.window.toolbar!.items.contains { $0.itemIdentifier.rawValue == "reading" }, "Opening a document restores navigation and reading controls")
    editor.session.writer = { _, _ in }
    editor.text.string = "Unsent changes"; editor.session.change(title: "A thoughtful release", body: editor.text.string)
    editor.showLibrary()
    editor.libraryProject = "named:Atlas"; editor.openDocument("atlas")
    precondition(editor.gallery.isHidden && editor.text.string == "Unsent changes" && editor.session.dirty, "Returning to an open document preserves its draft")
    editor.session.timer?.invalidate()
    print("PASS native library previews, project routing, empty/error recovery, and responsive layout")
}

func auditArtifactEditor() {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("hb-editor-tests-" + UUID().uuidString)
    try! FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let launch = ArtifactLaunch(project: "named:Editor tests", id: "test-doc")
    let session = ArtifactEditingSession(launch: launch, journalRoot: root)
    precondition(!session.dirty, "An unopened library or loading document has nothing to save")
    session.adopt(ArtifactDocument(id: "test-doc", title: "Notes", body: "original", version: 4))
    var requests: [ArtifactSave] = []
    var callbacks: [(Result<ArtifactDocument, Error>) -> Void] = []
    session.writer = { request, completion in requests.append(request); callbacks.append(completion) }
    session.change(title: "Notes", body: "first edit")
    session.flush()
    precondition(requests.count == 1 && requests[0].version == 4)
    session.change(title: "Notes", body: "typed during save")
    session.flush()
    precondition(requests.count == 1, "only one write in flight")
    callbacks.removeFirst()(.success(ArtifactDocument(id: "test-doc", title: "Notes", body: "first edit", version: 5)))
    session.flush()
    precondition(requests.count == 2 && requests[1].version == 5 && requests[1].body == "typed during save")
    callbacks.removeFirst()(.failure(StorageError(description: "Disconnected")))
    let retry = requests[1].requestID
    session.flush()
    precondition(requests[2].requestID == retry, "uncertain writes reuse their durable request ID")
    callbacks.removeFirst()(.success(ArtifactDocument(id: "test-doc", title: "Notes", body: "typed during save", version: 6)))
    precondition(!session.dirty && session.version == 6)
    session.change(title: "", body: "validation draft"); session.flush()
    session.change(title: "Corrected title", body: "validation draft")
    callbacks.removeFirst()(.failure(ArtifactWriteFailure(code: "invalid_input", message: "Title cannot be empty")))
    precondition(requests.last?.title == "Corrected title", "A rejected invalid snapshot cannot pin later valid edits")
    callbacks.removeFirst()(.success(ArtifactDocument(id: "test-doc", title: "Corrected title", body: "validation draft", version: 7)))
    precondition(!session.dirty && session.version == 7)
    let cleanReopen = ArtifactEditingSession(launch: launch, journalRoot: root)
    precondition(!cleanReopen.ready && !cleanReopen.dirty, "A clean recovery snapshot must reload the current document")
    session.change(title: "Recovered", body: "unsent 🦀 draft")
    try! session.persist()
    let recovered = ArtifactEditingSession(launch: launch, journalRoot: root)
    precondition(recovered.body == "unsent 🦀 draft" && recovered.version == 7 && recovered.dirty)
    session.timer?.invalidate(); recovered.timer?.invalidate()
    // A newly created document keeps its journal identity when the server assigns an ID.
    let newNote = ArtifactEditingSession(launch: ArtifactLaunch(project: "named:Editor tests", title: "New note"), journalRoot: root)
    newNote.adopt(ArtifactDocument(id: "assigned-id", title: "New note", body: "saved", version: 1))
    newNote.change(title: "New note", body: "pending after creation")
    try! newNote.persist()
    let reopened = ArtifactEditingSession(launch: newNote.launch, journalRoot: root)
    precondition(reopened.journal == newNote.journal && reopened.body == "pending after creation")
    newNote.timer?.invalidate(); reopened.timer?.invalidate()
    print("PASS artifact autosave serializes writes, retries idempotently and recovers Unicode drafts")

    let text = ArtifactMarkdownText(frame: NSRect(x: 0, y: 0, width: 700, height: 400))
    text.isRichText = false; text.isEditable = true; text.allowsUndo = true
    text.string = "hello 🦀 world"; text.setSelectedRange(NSRange(location: 6, length: 2))
    text.wrap("**")
    precondition(text.string == "hello **🦀** world" && text.selectedRange() == NSRange(location: 8, length: 2))
    text.wrap("**")
    precondition(text.string == "hello 🦀 world")
    text.string = "one\ntwo\n"; text.setSelectedRange(NSRange(location: 0, length: 7))
    text.prefixLines("- ")
    precondition(text.string == "- one\n- two\n")
    text.prefixLines("- ")
    precondition(text.string == "one\ntwo\n")
    text.string = "# Heading 🦀"; text.setSelectedRange(NSRange(location: 4, length: 0))
    text.prefixLines("## ")
    precondition(text.string == "## Heading 🦀" && text.selectedRange() == NSRange(location: 5, length: 0), "Heading commands convert levels and preserve the caret")
    text.string = "- item"; text.setSelectedRange(NSRange(location: 6, length: 0))
    text.prefixLines("- [ ] ")
    precondition(text.string == "- [ ] item" && text.selectedRange() == NSRange(location: 10, length: 0))
    text.string = "- one\n- two"; text.selectAll(nil); text.prefixLines("1. ")
    precondition(text.string == "1. one\n2. two", "Numbered lists convert existing markers and advance numbers")
    text.prefixLines("1. "); precondition(text.string == "one\ntwo")
    text.string = "**bold**"; text.setSelectedRange(NSRange(location: 2, length: 4)); text.wrap("*")
    precondition(text.string == "***bold***", "Italic adds emphasis inside bold")
    text.wrap("*"); precondition(text.string == "**bold**")
    text.string = ""; text.setSelectedRange(NSRange(location: 0, length: 0)); text.prefixLines("- ")
    text.insertText("new", replacementRange: text.selectedRange())
    precondition(text.string == "- new", "Typing after a list command keeps its marker")
    text.string = "3. third"; text.setSelectedRange(NSRange(location: 8, length: 0)); text.insertNewline(nil)
    precondition(text.string == "3. third\n4. ")
    text.insertNewline(nil)
    precondition(text.string == "3. third\n", "Return exits an empty list item")
    print("PASS Markdown formatting preserves Unicode selections and toggles selected lines")

    for marker in ["- ", "* ", "+ ", "1. ", "2. ", "12) ", "- [ ] ", "- [x] ", "2. [X] "] {
        let original = marker + "parent\n" + marker + "child 🦀"
        let nestedMarker = marker.replacingOccurrences(of: #"^[0-9]+"#, with: "1", options: .regularExpression)
        let unindented = marker + "parent\n" + nestedMarker + "child 🦀"
        text.string = original
        let caret = NSRange(location: (original as NSString).length, length: 0)
        text.setSelectedRange(caret); text.insertTab(nil)
        precondition(text.string == marker + "parent\n  " + nestedMarker + "child 🦀", "Tab indents every list marker by two spaces")
        precondition(text.selectedRange().location == (text.string as NSString).length)
        text.insertTab(nil); text.insertBacktab(nil); text.insertBacktab(nil)
        precondition(text.string == unindented && text.selectedRange().location == (unindented as NSString).length, "Repeated nesting preserves Unicode and caret")
        text.insertBacktab(nil)
        precondition(text.string == unindented, "Outdenting a top-level item preserves its marker")
    }
    text.string = "- parent\n- child 🦀\n- sibling\n- untouched"
    let selectedItems = (text.string as NSString).range(of: "- child 🦀\n- sibling\n")
    text.setSelectedRange(selectedItems); text.insertTab(nil)
    precondition(text.string == "- parent\n  - child 🦀\n  - sibling\n- untouched", "A selection ending at the next line excludes that line")
    text.insertBacktab(nil)
    precondition(text.string == "- parent\n- child 🦀\n- sibling\n- untouched" && text.selectedRange() == selectedItems)
    for indent in [" ", "  ", "\t"] {
        text.string = indent + "- [x] task"; text.setSelectedRange(NSRange(location: 1, length: 0)); text.insertBacktab(nil)
        precondition(text.string == "- [x] task" && text.selectedRange().location == 0, "Outdent clamps a caret inside removed indentation")
    }
    text.string = "    - [x] task"; text.setSelectedRange(NSRange(location: 4, length: 0)); text.insertBacktab(nil)
    precondition(text.string == "  - [x] task" && text.selectedRange().location == 2, "Shift-Tab removes one two-space level from existing indentation")
    let preserved = "# Notes 🦀\n\n```swift\n    let value = 1\n\tprint(value)\n```\n\n    indented code\n\n- parent\n    - existing child\n- new child\n"
    text.string = preserved
    text.setSelectedRange(NSRange(location: (preserved as NSString).range(of: "new child").location, length: 0))
    text.insertTab(nil)
    precondition(text.string == preserved.replacingOccurrences(of: "\n- new child", with: "\n  - new child"), "Tab preserves existing list indentation, fenced code, indented code and tabs elsewhere")
    text.insertBacktab(nil)
    precondition(text.string == preserved)
    text.string = "> - parent\r\n> - [ ] child"; text.setSelectedRange(NSRange(location: (text.string as NSString).length, length: 0))
    text.insertTab(nil)
    precondition(text.string == "> - parent\r\n>   - [ ] child", "Quoted lists indent inside the quote and preserve line endings")
    text.insertBacktab(nil)
    precondition(text.string == "> - parent\r\n> - [ ] child")
    let plain = NSTextView(); plain.isRichText = false; plain.string = "plain text"
    plain.setSelectedRange(NSRange(location: 5, length: 0)); plain.insertTab(nil)
    text.string = "plain text"; text.setSelectedRange(NSRange(location: 5, length: 0)); text.insertTab(nil)
    precondition(text.string == plain.string, "Tab outside a list keeps native text insertion")
    print("PASS Tab and Shift-Tab indent bullets, numbers, tasks and selected lines")

    text.string = "# Tasks 🦀\n  - [X] nested\n> - [ ] quoted\n7. [ ] numbered\n```md\n- [ ] example\n```\nordinary [ ] text"
    for word in ["nested", "quoted", "numbered"] {
        let offset = (text.string as NSString).range(of: word).location
        text.setSelectedRange(NSRange(location: offset, length: 0))
        precondition(text.toggleTask(at: offset))
        precondition(text.selectedRange().location == offset)
    }
    precondition(text.string.contains("  - [ ] nested") && text.string.contains("> - [x] quoted") && text.string.contains("7. [x] numbered"))
    precondition(!text.toggleTask(at: (text.string as NSString).range(of: "example").location), "Fenced examples cannot be checked")
    precondition(!text.toggleTask(at: (text.string as NSString).range(of: "ordinary").location), "Ordinary brackets are not tasks")
    text.string = "- [x] done 🦀"; text.setSelectedRange(NSRange(location: (text.string as NSString).length, length: 0)); text.insertNewline(nil)
    precondition(text.string == "- [x] done 🦀\n- [ ] ", "Return continues a checked task as unchecked")
    text.insertNewline(nil)
    precondition(text.string == "- [x] done 🦀\n", "Return exits an empty checklist")

    text.string = "Meet 🦀 today"; text.setSelectedRange(NSRange(location: 5, length: 2))
    let link = text.linkSelection()
    precondition(link.label == "🦀" && link.destination.isEmpty)
    text.replace(link.range, with: ArtifactMarkdownText.markdownLink(link.label, "https://example.com/a b?q=(x)"), selection: NSRange(location: 5, length: 0))
    precondition(text.string == "Meet [🦀](<https://example.com/a%20b?q=(x)>) today")
    text.setSelectedRange(NSRange(location: 7, length: 0))
    let existingLink = text.linkSelection()
    precondition(existingLink.label == "🦀" && existingLink.destination == "https://example.com/a%20b?q=(x)")
    precondition(ArtifactMarkdownText.markdownLink(existingLink.label, existingLink.destination) == "[🦀](<https://example.com/a%20b?q=(x)>)", "Editing a link preserves URL escapes")
    precondition(ArtifactMarkdownText.markdownLink("Section", "https://example.com/#section") == "[Section](<https://example.com/#section>)", "Link fragments retain their delimiter")
    precondition(ArtifactMarkdownText.markdownLink("[label]", "https://example.com/>").contains("\\[label\\]"))
    let clipboard = NSPasteboard.withUniqueName()
    clipboard.setString("plain text", forType: .string)
    precondition(ArtifactImageInput.read(clipboard).isEmpty, "Plain text paste retains native editing behavior")
    let bitmap = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 32, pixelsHigh: 24, bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
    bitmap.setColor(NSColor(deviceRed: 0.2, green: 0.4, blue: 0.9, alpha: 1), atX: 0, y: 0)
    let png = bitmap.representation(using: .png, properties: [:])!
    clipboard.clearContents(); clipboard.setData(png, forType: .png)
    let images = ArtifactImageInput.read(clipboard)
    precondition(images.count == 1 && (try! images[0].contents()).data == png)
    let imported = try! images[0].copy(beside: root.appendingPathComponent("Picture note.md"))
    precondition(imported.hasPrefix("Picture%20note.assets/") && !imported.contains("file:"))
    let copy = root.appendingPathComponent(imported.removingPercentEncoding!)
    precondition(try! Data(contentsOf: copy) == png, "Local images persist beside the Markdown file")
    clipboard.clearContents(); clipboard.writeObjects([copy as NSURL])
    precondition(ArtifactImageInput.containsImages(clipboard) && ArtifactImageInput.read(clipboard).first?.url == copy, "Finder image drops use file URLs")
    let tiff = ArtifactImageInput(url: nil, bytes: bitmap.tiffRepresentation!, name: "Screenshot.tiff")
    precondition(try! tiff.contents().name == "Screenshot.png", "Clipboard TIFF images become web-compatible PNG attachments")
    print("PASS link selection, destination escaping and persistent image paste import")

    let file = root.appendingPathComponent("Keyboard.md")
    try! Data("A native note 🦀\n".utf8).write(to: file)
    let editor = NativeArtifactEditor(launch: ArtifactLaunch(project: "named:Editor tests", file: file.path), journalRoot: root, cli: "/usr/bin/false", present: false)
    func wait(_ condition: () -> Bool) {
        let deadline = Date().addingTimeInterval(5)
        while !condition() && Date() < deadline { RunLoop.main.run(until: Date().addingTimeInterval(0.01)) }
        precondition(condition(), "Native operation completed")
    }
    wait { editor.session.ready }
    precondition(editor.previewing, "Saved Markdown opens in Read")
    editor.writeMode()
    editor.window.makeFirstResponder(editor.text)
    editor.text.setSelectedRange(NSRange(location: 14, length: 2))
    precondition(editor.command("x", shift: true), "Command-Shift-X strikes the selection")
    RunLoop.main.run(until: Date().addingTimeInterval(0.01))
    precondition(editor.text.string == "A native note ~~🦀~~\n")
    precondition(editor.text.layoutManager?.temporaryAttribute(.strikethroughStyle, atCharacterIndex: 16, effectiveRange: nil) as? Int == NSUnderlineStyle.single.rawValue)
    precondition(!editor.command("x", shift: false), "Command-X remains native Cut")
    precondition(editor.command("x", shift: true))
    RunLoop.main.run(until: Date().addingTimeInterval(0.01))
    precondition(editor.text.string == "A native note 🦀\n")
    precondition(editor.text.layoutManager?.temporaryAttribute(.strikethroughStyle, atCharacterIndex: 14, effectiveRange: nil) == nil, "Removing syntax clears the visual strike")
    editor.text.undoManager?.undo()
    precondition(editor.text.string == "A native note ~~🦀~~\n")
    editor.text.undoManager?.undo()
    precondition(editor.text.string == "A native note 🦀\n")
    precondition(editor.command("l", shift: true))
    RunLoop.main.run(until: Date().addingTimeInterval(0.01))
    precondition(editor.text.string == "- [ ] A native note 🦀\n")
    let taskCaret = editor.text.selectedRange()
    let tabKey = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: editor.window.windowNumber, context: nil, characters: "\t", charactersIgnoringModifiers: "\t", isARepeat: false, keyCode: 48)!
    editor.text.keyDown(with: tabKey)
    RunLoop.main.run(until: Date().addingTimeInterval(0.01))
    precondition(editor.text.string == "  - [ ] A native note 🦀\n", "Native Tab dispatch indents the whole list item by two spaces")
    editor.session.flush(); wait { !editor.session.dirty && !editor.session.saving }
    precondition(try! String(contentsOf: file, encoding: .utf8) == editor.text.string, "Autosave preserves the two-space Markdown source")
    editor.text.undoManager?.undo()
    precondition(editor.text.string == "- [ ] A native note 🦀\n", "List indentation is one undoable edit")
    editor.text.setSelectedRange(taskCaret)
    let markerGlyphs = editor.text.layoutManager!.glyphRange(forCharacterRange: NSRange(location: 2, length: 3), actualCharacterRange: nil)
    let markerRect = editor.text.layoutManager!.boundingRect(forGlyphRange: markerGlyphs, in: editor.text.textContainer!)
    let clickPoint = editor.text.convert(NSPoint(x: markerRect.midX + editor.text.textContainerOrigin.x, y: markerRect.midY + editor.text.textContainerOrigin.y), to: nil)
    let checkClick = NSEvent.mouseEvent(with: .leftMouseDown, location: clickPoint, modifierFlags: [], timestamp: 0, windowNumber: editor.window.windowNumber, context: nil, eventNumber: 1, clickCount: 1, pressure: 1)!
    editor.text.mouseDown(with: checkClick)
    RunLoop.main.run(until: Date().addingTimeInterval(0.01))
    precondition(editor.text.string == "- [x] A native note 🦀\n" && editor.text.selectedRange() == taskCaret, "Clicking a Markdown checkbox toggles without moving the caret")
    editor.text.undoManager?.undo()
    precondition(editor.text.string == "- [ ] A native note 🦀\n")
    let keyboardCaret = editor.text.selectedRange()
    let checkKey = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [.command], timestamp: 0, windowNumber: editor.window.windowNumber, context: nil, characters: "\r", charactersIgnoringModifiers: "\r", isARepeat: false, keyCode: 36)!
    precondition(editor.window.performKeyEquivalent(with: checkKey))
    RunLoop.main.run(until: Date().addingTimeInterval(0.01))
    precondition(editor.text.string == "- [x] A native note 🦀\n" && editor.text.selectedRange() == keyboardCaret, "Checking preserves the caret")
    precondition(editor.window.performKeyEquivalent(with: checkKey))
    RunLoop.main.run(until: Date().addingTimeInterval(0.01))
    precondition(editor.text.string == "- [ ] A native note 🦀\n")
    editor.text.undoManager?.undo()
    precondition(editor.text.string.hasPrefix("- [x]"), "Checklist toggles undo independently")
    editor.text.undoManager?.undo(); editor.text.undoManager?.undo()
    precondition(editor.text.string == "A native note 🦀\n")
    precondition(editor.command("l", shift: true))
    RunLoop.main.run(until: Date().addingTimeInterval(0.01))
    let taskNode = NativeMarkdownNode(type: "list", lineStart: 1, lineEnd: 1, children: [
        NativeMarkdownNode(type: "listItem", lineStart: 1, lineEnd: 1, children: [
            NativeMarkdownNode(type: "task", lineStart: 1, lineEnd: 1, checked: false),
            NativeMarkdownNode(type: "text", lineStart: 1, lineEnd: 1, value: "A native note 🦀")
        ])
    ])
    editor.installPreview(taskNode, source: editor.text.string)
    precondition((editor.reader.string as NSString).substring(from: editor.previewTitleLength).hasPrefix("☐\t"))
    precondition(editor.reader.textStorage!.attribute(.nativeTaskLine, at: editor.previewTitleLength, effectiveRange: nil) as? Int == 1)
    let previewLink = editor.reader.textStorage!.attribute(.link, at: editor.previewTitleLength, effectiveRange: nil)!
    precondition(editor.textView(editor.reader, clickedOnLink: previewLink, at: editor.previewTitleLength))
    RunLoop.main.run(until: Date().addingTimeInterval(0.01))
    precondition((editor.reader.string as NSString).substring(from: editor.previewTitleLength).hasPrefix("☑\t") && editor.text.string.hasPrefix("- [x]"), "Read-view checkboxes update both source and preview")
    editor.window.makeFirstResponder(editor.reader); editor.reader.setSelectedRange(NSRange(location: editor.previewTitleLength + 3, length: 0))
    precondition(editor.window.performKeyEquivalent(with: checkKey))
    RunLoop.main.run(until: Date().addingTimeInterval(0.01))
    precondition((editor.reader.string as NSString).substring(from: editor.previewTitleLength).hasPrefix("☐\t") && editor.text.string.hasPrefix("- [ ]"), "Command-Return also toggles from preview text")
    wait { !editor.session.dirty && !editor.session.saving }
    precondition(try! String(contentsOf: file, encoding: .utf8) == editor.text.string, "Read-view completion autosaves")
    editor.previewSource = "stale"
    precondition(!editor.togglePreviewTask(at: editor.previewTitleLength), "An outdated preview cannot change another source line")
    editor.text.undoManager?.undo(); editor.text.undoManager?.undo(); editor.text.undoManager?.undo()
    precondition(editor.text.string == "A native note 🦀\n")
    editor.window.makeFirstResponder(editor.text)
    print("PASS strikethrough, clickable checklists, native shortcuts, preview completion and undo")
    if let cli = ProcessInfo.processInfo.environment["HEY_BOSS_CLI_PATH"] {
        let checklistFile = root.appendingPathComponent("A calmer workday.md")
        let checklistSource = "# A calmer workday\n\nKeep the important things in view.\n\n---\n\n~~Move the meeting to Friday~~\n\n## Today\n\n- [ ] Review the new layout\n- [x] Share the first draft\n  - [ ] Collect feedback 🦀\n\nUse **⌘Return** to check an item, and **⌘⇧L** to start a checklist.\n"
        try! Data(checklistSource.utf8).write(to: checklistFile)
        let checklist = NativeArtifactEditor(launch: ArtifactLaunch(project: "named:Editor tests", file: checklistFile.path), journalRoot: root, cli: cli, present: false)
        wait { checklist.session.ready }
        func snapshot(_ mode: String) {
            guard let directory = ProcessInfo.processInfo.environment["HEY_BOSS_AUDIT_SNAPSHOT_DIR"], let view = checklist.window.contentView else { return }
            try! FileManager.default.createDirectory(atPath: directory, withIntermediateDirectories: true)
            for (name, appearance) in [("light", NSAppearance.Name.aqua), ("dark", NSAppearance.Name.darkAqua)] {
                checklist.window.appearance = NSAppearance(named: appearance)
                view.layoutSubtreeIfNeeded(); view.displayIfNeeded()
                let bitmap = view.bitmapImageRepForCachingDisplay(in: view.bounds)!
                view.cacheDisplay(in: view.bounds, to: bitmap)
                try! bitmap.representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: directory).appendingPathComponent("checklist-\(mode)-\(name).png"))
            }
        }
        checklist.writeMode()
        snapshot("edit")
        checklist.togglePreview()
        wait { checklist.previewSource != nil }
        snapshot("read")
        precondition(checklist.reader.string.components(separatedBy: "A calmer workday").count == 2 && checklist.previewTitleLength == 0, "An existing opening title must be read only once")
        let previewStorage = checklist.reader.textStorage!
        var taskIndices: [Int] = []
        previewStorage.enumerateAttribute(.nativeTaskLine, in: NSRange(location: 0, length: previewStorage.length)) { value, range, _ in
            if value != nil { taskIndices.append(range.location) }
        }
        precondition(taskIndices.count == 3, "The shared parser maps nested checklist markers")
        let nested = taskIndices[2]
        let nestedLink = previewStorage.attribute(.link, at: nested, effectiveRange: nil)!
        precondition(checklist.textView(checklist.reader, clickedOnLink: nestedLink, at: nested))
        precondition(checklist.text.string.contains("  - [x] Collect feedback 🦀"), "A nested preview checkbox changes its exact source line")
        wait { !checklist.session.dirty && !checklist.session.saving }
        precondition(try! String(contentsOf: checklistFile, encoding: .utf8) == checklist.text.string)
        checklist.window.makeFirstResponder(checklist.reader)
        precondition(checklist.command("z", shift: false))
        wait { checklist.previewSource == checklistSource }
        precondition(checklist.text.string == checklistSource && (checklist.reader.string as NSString).substring(with: NSRange(location: nested, length: 1)) == "☐", "Undo from Read restores source and preview")
        precondition(checklist.command("z", shift: true))
        wait { checklist.previewSource == checklist.text.string }
        precondition(checklist.text.string.contains("  - [x] Collect feedback 🦀"))
        checklist.session.flush(); wait { !checklist.session.dirty && !checklist.session.saving }
        checklist.window.close()
        print("PASS real Markdown parser, nested preview checkboxes, read-mode undo/redo and persisted completion")
    }
    editor.text.setSelectedRange(NSRange(location: 2, length: 6))
    precondition(editor.command("k", shift: false) && editor.linkDialog != nil)
    precondition(editor.linkDialog?.buttons[0].isEnabled == false, "A link needs a destination")
    editor.linkURLField!.stringValue = "https://example.com"
    editor.controlTextDidChange(Notification(name: NSControl.textDidChangeNotification, object: editor.linkURLField))
    precondition(editor.linkDialog!.buttons[0].isEnabled)
    editor.window.endSheet(editor.linkDialog!.window, returnCode: .alertFirstButtonReturn)
    wait { editor.linkDialog == nil }
    precondition(editor.text.string == "A [native](<https://example.com>) note 🦀\n")
    editor.text.setSelectedRange(NSRange(location: 5, length: 0)); editor.link()
    precondition(editor.linkURLField?.stringValue == "https://example.com")
    editor.window.endSheet(editor.linkDialog!.window, returnCode: .alertSecondButtonReturn)
    wait { editor.linkDialog == nil }
    precondition(editor.text.string == "A [native](<https://example.com>) note 🦀\n", "Cancelling the popup leaves the document unchanged")
    editor.text.undoManager?.undo()
    precondition(editor.text.string == "A native note 🦀\n", "Inserting a link is one undo operation")

    editor.text.importImages?(images, 2)
    editor.text.setSelectedRange(NSRange(location: 0, length: 0)); editor.text.insertText("Before ", replacementRange: editor.text.selectedRange())
    wait { editor.imageQueue.isEmpty }
    precondition(editor.text.string.hasPrefix("Before A \n![Pasted image.png]"), "Image insertion follows edits made while the file is being copied")
    precondition(editor.text.string.contains("Keyboard.assets/"))
    let imageNode = try! JSONDecoder().decode(NativeMarkdownNode.self, from: JSONSerialization.data(withJSONObject: ["type": "image", "lineStart": 1, "lineEnd": 1, "url": imported, "children": [["type": "text", "value": "Preview", "lineStart": 1, "lineEnd": 1]]]))
    precondition(NativeMarkdownRenderer.render(imageNode).string == "Preview", "Readers without a local image resolver keep alternative text")
    editor.reader.textStorage!.setAttributedString(NativeMarkdownRenderer.render(imageNode, localImages: true))
    editor.loadPreviewImages(generation: editor.renderGeneration)
    wait { !editor.previewImages.isEmpty }
    let attachment = editor.reader.textStorage!.attribute(.attachment, at: 0, effectiveRange: nil) as! NSTextAttachment
    precondition(attachment.image!.size.width == 32, "Reading view loads a real local image")
    editor.text.undoManager?.undo(); editor.text.undoManager?.undo()
    precondition(editor.text.string == "A native note 🦀\n", "Image insertion and intervening typing undo independently")
    editor.text.importImages?([ArtifactImageInput(url: nil, bytes: Data("not an image".utf8), name: "Invalid.png")], 0)
    wait { editor.imageQueue.isEmpty }
    precondition(editor.imageFailure != nil && editor.text.string == "A native note 🦀\n", "Invalid images never insert broken Markdown")
    editor.imageFailure = nil
    wait { !editor.session.dirty && !editor.session.saving }
    precondition(editor.focusMode && editor.split.splitViewItems[0].isCollapsed)
    precondition(editor.window.toolbar?.items.count == 9 && editor.titleField.isDescendant(of: editor.window.contentView!) == false, "Document controls belong to the native window toolbar")
    editor.window.makeFirstResponder(editor.text)
    editor.text.setSelectedRange(NSRange(location: 2, length: 6))
    precondition(editor.command("b", shift: false))
    precondition(editor.text.string == "A **native** note 🦀\n")
    editor.text.undoManager?.undo()
    precondition(editor.text.string == "A native note 🦀\n")
    editor.text.undoManager?.redo()
    precondition(editor.text.string == "A **native** note 🦀\n")
    wait { !editor.session.dirty && !editor.session.saving }
    precondition(try! String(contentsOf: file, encoding: .utf8) == editor.text.string, "No manual save is required")
    precondition(editor.command("p", shift: false) && !editor.focusMode && !editor.split.splitViewItems[0].isCollapsed)
    precondition(editor.command("f", shift: true) && editor.focusMode)
    precondition(editor.command("f", shift: false) && editor.scroll.isFindBarVisible)
    editor.window.makeFirstResponder(editor.text)
    editor.text.setSelectedRange(NSRange(location: 0, length: 0))
    let bulletKey = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [.command, .shift], timestamp: 0, windowNumber: editor.window.windowNumber, context: nil, characters: "*", charactersIgnoringModifiers: "*", isARepeat: false, keyCode: 28)!
    precondition(editor.window.performKeyEquivalent(with: bulletKey) && editor.text.string.hasPrefix("- "), "Shifted number keys reach list shortcuts")
    precondition(editor.window.performKeyEquivalent(with: bulletKey) && !editor.text.string.hasPrefix("- "))
    precondition(editor.command("2", shift: false))
    precondition((editor.text.textStorage?.attribute(.font, at: 3, effectiveRange: nil) as? NSFont)?.pointSize == 22, "Heading typography participates in native text layout")
    editor.text.undoManager?.undo()
    precondition(!editor.text.string.hasPrefix("## "), "Visual styling does not interrupt text undo")
    let beforeRules = editor.text.string
    let ruleSource = "Before\n\n---\n\n* * *\n\n___\n\nHeading\n---\n\n```md\n\n---\n```\n"
    editor.text.replace(NSRange(location: 0, length: (beforeRules as NSString).length), with: ruleSource, selection: NSRange(location: 0, length: 0))
    RunLoop.main.run(until: Date().addingTimeInterval(0.01))
    editor.highlightVisible(NSRect(x: 0, y: 0, width: 900, height: 2000))
    for marker in ["---", "* * *", "___"] {
        let offset = (ruleSource as NSString).range(of: marker).location
        precondition(editor.text.layoutManager?.temporaryAttribute(ArtifactMarkdownText.ruleAttribute, atCharacterIndex: offset, effectiveRange: nil) as? Bool == true, "Thematic breaks draw a native horizontal line")
        precondition(editor.text.layoutManager?.temporaryAttribute(.foregroundColor, atCharacterIndex: offset, effectiveRange: nil) as? NSColor == .clear)
    }
    for context in ["Heading\n", "```md\n\n"] {
        let offset = NSMaxRange((ruleSource as NSString).range(of: context))
        precondition(editor.text.layoutManager?.temporaryAttribute(ArtifactMarkdownText.ruleAttribute, atCharacterIndex: offset, effectiveRange: nil) == nil, "Headings and fenced code are not horizontal rules")
    }
    let ruleOffset = (ruleSource as NSString).range(of: "---").location
    editor.text.replace(NSRange(location: ruleOffset, length: 1), with: "", selection: NSRange(location: ruleOffset, length: 0))
    RunLoop.main.run(until: Date().addingTimeInterval(0.01))
    precondition(editor.text.layoutManager?.temporaryAttribute(ArtifactMarkdownText.ruleAttribute, atCharacterIndex: ruleOffset, effectiveRange: nil) == nil, "Removing a dash removes the rule styling")
    editor.text.undoManager?.undo(); editor.text.undoManager?.undo()
    precondition(editor.text.string == beforeRules, "Horizontal-rule styling preserves source and undo")
    print("PASS editable horizontal rules preserve Markdown and exclude headings and code")
    let large = String(repeating: "A line of Markdown text.\n", count: 42000)
    editor.text.string = large; editor.bodyByteCount = large.utf8.count
    editor.text.setSelectedRange(NSRange(location: (large as NSString).length / 2, length: 0))
    let start = Date()
    for _ in 0..<20 { editor.text.insertText("x", replacementRange: editor.text.selectedRange()) }
    let latency = Date().timeIntervalSince(start) * 1000 / 20
    precondition(latency < 100, "Typing in a 1 MiB note must not stall the main thread")
    print(String(format: "PASS 1 MiB native document: %.2f ms per edit", latency))
    editor.session.flush(); wait { !editor.session.dirty && !editor.session.saving }
    // A concurrent external edit cannot be silently overwritten.
    try! Data("external edit".utf8).write(to: file)
    editor.session.change(title: editor.session.title, body: "my unsent change")
    editor.session.flush()
    wait { editor.session.failure != nil }
    precondition(try! String(contentsOf: file, encoding: .utf8) == "external edit")
    precondition(editor.session.body == "my unsent change")
    editor.session.timer?.invalidate(); editor.window.close()
    let cleanFile = root.appendingPathComponent("Clean reopen.md")
    try! Data("first revision".utf8).write(to: cleanFile)
    let cleanLaunch = ArtifactLaunch(project: "named:Editor tests", file: cleanFile.path)
    let firstOpen = NativeArtifactEditor(launch: cleanLaunch, journalRoot: root, cli: "/usr/bin/false", present: false)
    wait { firstOpen.session.ready }
    firstOpen.window.setFrame(NSRect(x: 80, y: 80, width: 900, height: 680), display: false)
    firstOpen.window.close()
    try! Data("edited elsewhere".utf8).write(to: cleanFile)
    let nextOpen = NativeArtifactEditor(launch: cleanLaunch, journalRoot: root, cli: "/usr/bin/false", present: false)
    wait { nextOpen.session.ready }
    precondition(nextOpen.text.string == "edited elsewhere", "Reopening a saved file reads external changes, not a clean recovery journal")
    precondition(abs(nextOpen.window.frame.width - 900) < 1, "New editor windows restore the last window width")
    nextOpen.window.contentView?.layoutSubtreeIfNeeded()
    precondition(abs(nextOpen.page.frame.width - nextOpen.paper.frame.width) < 1, "Writing uses the available window width")
    let second = NativeArtifactEditor(launch: cleanLaunch, journalRoot: root, cli: "/usr/bin/false", present: false)
    wait { second.session.ready }
    let third = NativeArtifactEditor(launch: cleanLaunch, journalRoot: root, cli: "/usr/bin/false", present: false)
    wait { third.session.ready }
    let manager = ArtifactEditors(); manager.windows = [nextOpen, second, third]
    nextOpen.window.addTabbedWindow(second.window, ordered: .above)
    second.window.addTabbedWindow(third.window, ordered: .above)
    precondition(manager.cycleTab(from: nextOpen.window, backwards: false) === second)
    precondition(manager.cycleTab(from: nextOpen.window, backwards: true) === third)
    precondition(manager.cycleTab(from: third.window, backwards: false) === nextOpen)
    let beforeCycle = nextOpen.text.string
    precondition(nextOpen.command("`", shift: false) && nextOpen.text.string == beforeCycle, "Command-backtick cycles tabs instead of inserting code marks")
    second.window.close()
    precondition(manager.cycleTab(from: nextOpen.window, backwards: false) === third, "Closed tabs are skipped")
    third.window.close()
    nextOpen.window.close()
    print("PASS focus, quick switch, find, undo/redo, automatic disk save and external-edit protection")
}

func auditDocumentTabs() {
    let root = URL(fileURLWithPath: ProcessInfo.processInfo.environment["HEY_BOSS_STATE_DIR"]!)
    try! FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    let manager = ArtifactEditors()
    func wait(_ condition: () -> Bool) {
        let deadline = Date().addingTimeInterval(10)
        while !condition() && Date() < deadline { RunLoop.main.run(until: Date().addingTimeInterval(0.01)) }
        precondition(condition(), "Document tabs finished loading")
    }
    var launches: [ArtifactLaunch] = []
    for (index, title) in ["Release notes", "Design decisions", "Large document"].enumerated() {
        let file = root.appendingPathComponent(title + ".md")
        let body = "# \(title)\n\n" + String(repeating: "Keep every document together.\n\n", count: index == 2 ? 36_000 : 30)
        try! Data(body.utf8).write(to: file)
        launches.append(ArtifactLaunch(project: "global", file: file.path))
        manager.open(launches.last!)
        precondition(manager.windows.count == index + 1)
        let editor = manager.windows.last!
        wait { editor.session.ready && editor.previewSource != nil }
        precondition(!editor.libraryStarted && editor.listGeneration == 0, "Hidden libraries do not start backend requests")
        precondition(editor.window.tabGroup?.windows.count == index + 1, "All documents share one tab group")
        precondition(editor.window.tabGroup?.selectedWindow === editor.window, "New documents select their tab")
    }
    let first = manager.windows[0], second = manager.windows[1], third = manager.windows[2]
    first.togglePreview(); manager.open(launches[0])
    first.text.setSelectedRange(NSRange(location: 3, length: 7))
    let generation = first.renderGeneration, storage = first.reader.textStorage
    let selected = first.text.selectedRange(), body = first.text.string
    var latencies: [Double] = []
    for index in 0..<30 {
        let start = Date()
        manager.open(launches[index % launches.count])
        NSApp.updateWindows()
        latencies.append(Date().timeIntervalSince(start) * 1_000)
    }
    precondition(manager.windows.count == 3, "Reopening a document reuses its tab")
    RunLoop.main.run(until: Date().addingTimeInterval(0.02))
    precondition(NSApp.mainMenu?.items.contains { $0.submenu?.title == "Format" } == true, "Switching tabs keeps the document menus")
    precondition(first.text.string == body && first.text.selectedRange() == selected && first.reader.textStorage === storage && first.renderGeneration == generation, "Tab switches preserve document views and selection without rendering again")
    precondition(latencies.reduce(0, +) / Double(latencies.count) < 100, "Switching loaded tabs must stay responsive")
    print(String(format: "PASS document tabs: %.2f ms average switch, %.2f ms slowest, including a 1 MiB document", latencies.reduce(0, +) / Double(latencies.count), latencies.max()!))
    first.window.tabGroup?.insertWindow(third.window, at: 1)
    precondition(manager.cycleTab(from: first.window, backwards: false) === third, "Keyboard navigation follows the visible tab order")
    second.window.performClose(nil)
    precondition(manager.windows.count == 2 && first.window.tabGroup?.windows.count == 2, "Closing a tab leaves the other documents open")
    manager.open(launches[0])
    third.window.performClose(nil); first.window.performClose(nil)
    precondition(manager.windows.isEmpty)
    manager.open(launches[0])
    wait { manager.windows.first?.session.ready == true }
    precondition(manager.windows.count == 1 && manager.windows[0].window.isVisible, "Opening after the final tab closes creates a usable window")
    manager.windows[0].window.newWindowForTab(nil)
    precondition(manager.windows[0].libraryStarted && !manager.windows[0].gallery.isHidden, "New note offers project selection when a local file has no project")
    manager.windows[0].window.performClose(nil)
}

func auditPaging() {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("hb-page-" + UUID().uuidString)
    try! FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let path = root.appendingPathComponent("history.db").path
    let store = try! Store(path)
    var quiet = true, shown = [String](), removed = [String](), paged = [Record]()
    store.page = { paged.append($0) }
    store.notificationsMuted = { quiet }
    store.show = { shown.append($0.taskID) }
    store.removeMany = { removed += $0 }
    func call(_ payload: [String: Any]) -> [String: Any] {
        let request = try! JSONDecoder().decode(Request.self, from: JSONSerialization.data(withJSONObject: payload.merging(["sync": false]) { a, _ in a }))
        var fds: [Int32] = [0, 0]; precondition(socketpair(AF_UNIX, SOCK_STREAM, 0, &fds) == 0)
        store.handle(request, Reply(fds[1]))
        return try! JSONSerialization.jsonObject(with: FileHandle(fileDescriptor: fds[0], closeOnDealloc: true).readDataToEndOfFile()) as! [String: Any]
    }
    let origin: [String: Any] = ["cwd":"/tmp", "pid":123, "executable":"/bin/hey-boss", "launchers":[], "agent":["id":"paged-agent", "kind":"codex", "machine":"mac", "host":"mac.local"]]
    func send(_ command: String, page: Bool) -> Record {
        let response = call(["command":command, "project":"Synthetic", "title":"Paging test", "question":"Synthetic", "description":"", "origin":origin, "page":page])
        return try! store.database.get(response["task_id"] as! String)
    }
    let ordinary = send("alert", page: false)
    _ = call(["command":"inbox_mute_agent", "task_id":ordinary.taskID, "muted":true])
    let pages = ["alert", "update", "ask"].map { send($0, page: true) }
    precondition(shown == pages.map(\.taskID), "Pages must bypass quiet hours and muted senders")
    precondition(paged.map(\.taskID) == pages.map(\.taskID), "Only pages invoke the hook")
    let remote: [String: Any] = ["command":"alert", "project":"Synthetic", "title":"Remote page", "question":"Quotes: ' \" $(touch unexpected)\nUnicode: ł 🏄", "page":true, "source_host":"remote.test", "task_id":"page-hook-replay"]
    let first = call(remote)
    precondition(call(remote)["task_id"] as? String == first["task_id"] as? String)
    precondition(paged.count == 4, "Companion retry must not invoke the hook twice")
    _ = call(["command":"hide", "task_id":first["task_id"]!])
    let hook = root.appendingPathComponent("page"), received = root.appendingPathComponent("received.json")
    try! "#!/bin/sh\nexec /bin/cat > '\(received.path)'\n".write(to: hook, atomically: true, encoding: .utf8)
    try! FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: hook.path)
    try! runPageHook(paged.last!, executable: hook)
    let delivered = try! JSONDecoder().decode(Record.self, from: Data(contentsOf: received))
    precondition(delivered.taskID == paged.last!.taskID && delivered.question == paged.last!.question)
    try! runPageHook(paged.last!, executable: root.appendingPathComponent("absent"))
    do { try runPageHook(paged.last!, executable: URL(fileURLWithPath: "/usr/bin/false")); preconditionFailure("Hook failure must be reported") }
    catch {}
    quiet = false; store.mutePendingNotifications(); quiet = true; store.mutePendingNotifications()
    _ = call(["command":"inbox_mute_agent", "task_id":ordinary.taskID, "muted":true])
    precondition(pages.allSatisfy { !removed.contains($0.taskID) }, "Settings changes must not hide pages")
    let restarted = try! Store(path)
    restarted.page = { _ in preconditionFailure("Restart must not invoke the hook") }
    restarted.notificationsMuted = { true }
    var restored = [String](); restarted.show = { restored.append($0.taskID) }; restarted.restore()
    precondition(Set(restored) == Set(pages.map(\.taskID)), "Paging must survive persistence and restart")
    let ui = Interface(present: false); ui.notificationsMuted = { true }
    ui.add(ordinary)
    for page in pages { ui.add(page) }
    ui.layout()
    precondition(ui.cards.count == 2 && ui.current?.taskID == pages[2].taskID, "Native cards and questions must bypass quiet hours")
    _ = call(["command":"hide", "task_id":pages[0].taskID])
    precondition(try! store.database.get(pages[0].taskID).status == "ok", "Pages still support explicit dismissal")
    print("PASS paging: delivery, hook JSON, hook failure, deduplication, settings changes, restart, native cards/questions, dismissal")
    auditCompanionNotificationReplay(page: true)
}

func auditQuietHours() {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("hb-quiet-" + UUID().uuidString)
    try! FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    var schedule = NotificationQuietHours(time_zone: "America/Chicago")
    let date = ISO8601DateFormatter()
    for (time, muted) in [("2026-10-02T02:59:59Z", false), ("2026-10-02T03:00:00Z", true), ("2026-10-02T11:59:59Z", true), ("2026-10-02T12:00:00Z", false), ("2026-11-01T07:30:00Z", true)] {
        precondition(schedule.active(at: date.date(from: time)!) == muted)
    }
    schedule.enabled = false
    precondition(!schedule.active(at: date.date(from: "2026-10-02T03:00:00Z")!))
    let store = try! Store(root.appendingPathComponent("history.db").path)
    var muted = true
    store.notificationsMuted = { muted }
    var shown = 0
    store.show = { _ in shown += 1 }
    for kind in ["alert", "update", "prompt", "approval"] {
        var row = Record(taskID: kind, kind: kind, question: "Synthetic", project: "Test", title: "Quiet", description: "", options: [], autoclose: nil, linkURL: nil, linkLabel: nil, createdAt: 0, presentedAt: nil, expiresAt: nil, status: "pending", result: nil, origin: nil)
        row.quietHoursMuted = true
        try! store.database.save(row)
    }
    for command in ["alert", "update", "ask"] {
        let raw: [String: Any] = ["command": command, "project": "Synthetic", "title": "Quiet", "question": "Synthetic", "description": "", "sync": false]
        let request = try! JSONDecoder().decode(Request.self, from: JSONSerialization.data(withJSONObject: raw))
        var fds: [Int32] = [0,0]; precondition(socketpair(AF_UNIX, SOCK_STREAM, 0, &fds) == 0)
        store.handle(request, Reply(fds[1]))
        let input = FileHandle(fileDescriptor: fds[0], closeOnDealloc: true)
        let response = try! JSONSerialization.jsonObject(with: input.readDataToEndOfFile()) as! [String: Any]
        let row = try! store.database.get(response["task_id"] as! String)
        precondition(row.quietHoursMuted == true && row.status == "pending" && row.presentedAt == nil)
    }
    store.restore(); precondition(shown == 0)
    muted = false; store.restore(); precondition(shown == 0)
    precondition(try! store.database.pending().count == 7)
    let ui = Interface(present: false); ui.notificationsMuted = { true }
    ui.add(try! store.database.get("alert")); ui.add(try! store.database.get("prompt"))
    precondition(ui.cards.isEmpty && ui.questions.isEmpty && ui.current == nil)
    print("PASS quiet hours: boundaries, timezone, DST, disabled mode, durable inbox, restart suppression, native surfaces")
}

func auditNotificationAgents() {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("hb-senders-" + UUID().uuidString)
    try! FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let store = try! Store(root.appendingPathComponent("history.db").path)
    func call(_ payload: [String: Any]) -> [String: Any] {
        let request = try! JSONDecoder().decode(Request.self, from: JSONSerialization.data(withJSONObject: payload.merging(["sync": false]) { a, _ in a }))
        var fds: [Int32] = [0, 0]; precondition(socketpair(AF_UNIX, SOCK_STREAM, 0, &fds) == 0)
        store.handle(request, Reply(fds[1]))
        return try! JSONSerialization.jsonObject(with: FileHandle(fileDescriptor: fds[0], closeOnDealloc: true).readDataToEndOfFile()) as! [String: Any]
    }
    func send(_ agent: String, _ machine: String = "mac", _ command: String = "alert") -> Record {
        let origin: [String: Any] = ["cwd":"/tmp/project", "pid":123, "executable":"/bin/hey-boss", "launchers":[], "agent":["id":agent, "kind":"codex", "model":"gpt-6-astra", "machine":machine, "host":"mac.local", "session_id":agent, "source":"CODEX_THREAD_ID", "creation_run":["id":"run-1", "project_id":"named:Trace", "number":1, "started_at":1], "invocation":["offset":42,"call_id":"call-1"]]]
        let reply = call(["command":command,"project":"Trace","title":"Synthetic","question":"Synthetic","description":"Synthetic","origin":origin])
        return try! store.database.get(reply["task_id"] as! String)
    }
    var shown = [String](); store.show = { shown.append($0.taskID) }
    let first = send("agent-1", "mac", "update"), second = send("agent-2")
    let mute = call(["command":"inbox_mute_agent", "task_id":first.taskID, "muted":true])
    precondition(mute["status"] as? String == "ok")
    let suppressed = send("agent-1")
    precondition(shown == [first.taskID,second.taskID], "Muted sender must not show new banners")
    let sameModel = send("agent-2")
    precondition(shown.last == sameModel.taskID && sameModel.agentMuted != true, "Mute must not silence another session of the same model on the same machine")
    precondition(suppressed.status == "pending" && suppressed.agentMuted == true, "Muting keeps history and never answers")
    let question = send("agent-1", "mac", "ask")
    precondition(question.status == "pending" && question.agentMuted == true)
    let otherHost = send("agent-1", "other")
    precondition(shown.last == otherHost.taskID, "Mute identity includes machine")
    let restarted = try! Store(root.appendingPathComponent("history.db").path)
    var restored = [String](); restarted.show = { restored.append($0.taskID) }; restarted.restore()
    precondition(!restored.contains(first.taskID) && !restored.contains(suppressed.taskID))
    _ = call(["command":"inbox_mute_agent", "task_id":first.taskID, "muted":false])
    let unmuted = send("agent-1"); precondition(shown.last == unmuted.taskID)
    precondition(try! store.database.get(suppressed.taskID).agentMuted == true, "Unmute does not replay suppressed notices")
    var links = [URL]()
    let card = Card(first, open: {}, openURL: { links.append($0) }, complete: { _,_ in preconditionFailure("Sender actions must not dismiss") })
    let menu = card.info.menu!
    precondition(menu.items.contains { $0.title.contains("agent-1") })
    precondition(menu.items.contains { $0.title.contains("gpt-6-astra") })
    for title in ["Mute agent", "Open agent"] {
        let item = menu.items.first { $0.title == title }!
        NSApp.sendAction(item.action!, to: item.target, from: item)
    }
    precondition(links.count == 2 && links.allSatisfy { $0.host == "hey-boss.test" })
    precondition(links[1].fragment!.contains("run=run-1") && links[1].fragment!.contains("at=42"))
    card.configure(grouped: false)
    let senderButtons = card.view.content.subviews.compactMap { $0 as? ActionButton }.filter { $0.title.hasSuffix("agent") }
    precondition(senderButtons.isEmpty, "Agent actions must not consume a footer row")
    precondition(card.view.frame.height == card.body.frame.height + 72 + 34)
    precondition(card.view.bounds.contains(card.info.frame) && !card.info.frame.intersects(card.header.frame))
    precondition(launchDetails(first).string.contains("agent-1") && launchDetails(first).string.contains("gpt-6-astra"))
    let ui = Interface(present: false); var questionLinks = [URL]()
    ui.openURL = { questionLinks.append($0) }; ui.add(question)
    let content = (ui.question.contentView as! Surface).content
    let scroll = content.subviews.compactMap { $0 as? NSScrollView }.first!
    precondition(scroll.frame.minY == 0 && scroll.frame.height == content.bounds.height, "Question has no reserved action footer")
    let info = scroll.documentView!.subviews.compactMap { $0 as? InfoButton }.first!
    let open = info.menu!.items.first { $0.title == "Open agent" }!
    NSApp.sendAction(open.action!, to: open.target, from: open)
    precondition(questionLinks.count == 1 && ui.current?.taskID == question.taskID)
    print("PASS sender trace, native web actions, persistent scoped mute, pending questions, unmute without replay")
}

func auditFleetSync() {
    let ui = FleetSyncController()
    let healthy: [String: Any] = ["state": "healthy", "message": "Changes are applied and sync is responding", "last_exchange": Date().timeIntervalSince1970]
    ui.update(["health": healthy])
    precondition(ui.title.stringValue == "Up to date")
    ui.update(["health": ["state": "catching_up", "pending_local": 2, "pending_projection": 7, "outgoing_pending": 1200]])
    precondition(ui.title.stringValue == "Syncing…")
    precondition(ui.detail.stringValue.contains("1,200 to send") && ui.detail.stringValue.contains("7 to apply"))
    ui.update(["health": ["state": "catching_up", "exchange_age_ms": 60_000, "outgoing_pending": 42]])
    precondition(ui.title.stringValue == "Sync incomplete · waiting for a machine", "A disconnected peer's backlog is not active progress")
    ui.update(["health": ["state": "disconnected", "outgoing_pending": 5]])
    precondition(ui.title.stringValue == "Offline · changes kept on this Mac")
    ui.update(["health": ["state": "rejected", "conflicts": 2]])
    precondition(ui.title.stringValue == "Sync needs attention" && ui.detail.stringValue.contains("2 rejected"))
    ui.update(["health": ["state": "error", "outgoing_pending": 9000, "message": "old-mac: Incompatible sync protocol"]])
    precondition(ui.title.stringValue == "Sync needs attention" && ui.detail.stringValue.contains("Incompatible sync protocol"), "Queued counts must not hide a transport failure")
    if let directory = ProcessInfo.processInfo.environment["HEY_BOSS_SYNC_SNAPSHOT_DIR"] {
        for dark in [false, true] {
            ui.content.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
            let bitmap = ui.content.bitmapImageRepForCachingDisplay(in: ui.content.bounds)!
            ui.content.cacheDisplay(in: ui.content.bounds, to: bitmap)
            try! bitmap.representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: directory).appendingPathComponent("sync-error-\(dark ? "dark" : "light").png"))
        }
    }
    ui.update(["health": healthy]); ui.update(nil)
    precondition(ui.title.stringValue == "Sync status unavailable", "A failed read must clear the previous green state")
    ui.update([:])
    precondition(ui.title.stringValue == "Sync status unavailable")
    ui.close(); precondition(ui.timer == nil)
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("hb-sync-" + UUID().uuidString)
    try! FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let cli = root.appendingPathComponent("hey-boss")
    try! "#!/bin/sh\n[ \"$*\" = 'fleet sync-status' ] || exit 1\nprintf '%s' '{\"health\":{\"state\":\"catching_up\",\"outgoing_pending\":42}}'\n".write(to: cli, atomically: true, encoding: .utf8)
    try! FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: cli.path)
    ui.open(cli: cli.path)
    precondition(ui.loading && ui.timer != nil)
    ui.refresh()
    let deadline = Date().addingTimeInterval(5)
    while ui.loading && Date() < deadline { RunLoop.main.run(until: Date().addingTimeInterval(0.01)) }
    precondition(!ui.loading && ui.detail.stringValue.contains("42 to send"), "Read real CLI output asynchronously")
    ui.close(); precondition(ui.timer == nil, "Do not poll while the menu is closed")
    print("Fleet sync status checks passed")
}

func auditSubscriptionQuota() {
    auditNativeBackdrops()
    auditSubscriptionQuotaActions()
    let json = #"{"schema_version":1,"account":{"provider":"codex","id":"work"},"state":"ok","updated_at":2000,"data":{"windows":[{"id":"weekly","label":"Weekly · all models","remaining_percent":90,"resets_at":"2099-10-15T16:42:07Z"}]}}"#
    let reading = try! JSONDecoder().decode(SubscriptionQuotaReading.self, from: Data(json.utf8))
    precondition(reading.isFresh(now: 2005))
    precondition(!reading.isFresh(now: 3000), "Old provider readings must not look current")
    precondition(!reading.isFresh(now: 1000), "Future timestamps are not fresh")
    precondition(reading.data!.windows[0].remaining == 90)
    let unknown = try! JSONDecoder().decode(SubscriptionQuotaReading.self, from: Data(json.replacingOccurrences(of: "90", with: "null").utf8))
    precondition(unknown.data!.windows[0].remaining == nil, "Unknown quota is never 100%")
    let invalid = try! JSONDecoder().decode(SubscriptionQuotaReading.self, from: Data(json.replacingOccurrences(of: "90", with: "120").utf8))
    precondition(invalid.data!.windows[0].remaining == nil)
    let stale = try! JSONDecoder().decode(SubscriptionQuotaReading.self, from: Data(json.replacingOccurrences(of: #""state":"ok""#, with: #""state":"stale""#).utf8))
    precondition(!stale.isFresh(now: 2005))
    let expired = try! JSONDecoder().decode(SubscriptionQuotaReading.self, from: Data(json.replacingOccurrences(of: "2099-10-15T16:42:07Z", with: "1970-01-01T00:33:24Z").utf8))
    precondition(!expired.isFresh(now: 2005), "Crossing reset invalidates the previous reading")
    let ui = SubscriptionQuotaController()
    for (provider, currency, used, paid, expected) in [
        ("claude", "USD", "0", "null", 0.0.formatted(.currency(code: "USD"))),
        ("codex", "Credits", "5943.87", "null", "≈" + 237.75.formatted(.currency(code: "USD"))),
        ("codex", "Credits", "5943.714", "4033.15", "≈" + 161.33.formatted(.currency(code: "USD"))),
        ("codex", "Credits", "5943.87", "0", "≈" + 0.0.formatted(.currency(code: "USD"))),
        ("codex", "Credits", "null", "null", "Not reported")
    ] {
        let fixture = json.replacingOccurrences(of: "codex", with: provider)
            .replacingOccurrences(of: #""windows":"#, with: #""monthly_on_demand_credits":\#(paid),"extra_usage":{"spend":{"period":"monthly","currency":"\#(currency)","used":\#(used)}},"windows":"#)
        let account = try! JSONDecoder().decode(SubscriptionQuotaReading.self, from: Data(fixture.utf8))
        ui.rows = [SubscriptionQuotaRow(account: account.account, reading: account)]
        ui.render()
        let labels = ui.body.subviews.first!.subviews.compactMap { ($0 as? NSTextField)?.stringValue }
        precondition(labels.contains(expected), "Missing provider amount: " + expected)
    }
    ui.rows = []
    var calls: [[String]] = []
    var replies: [(Result<Data, Error>) -> Void] = []
    ui.runner = { args, reply in calls.append(args); replies.append(reply) }
    ui.open(cli: nil)
    precondition(ui.loading && calls.count == 1 && calls[0].contains("--accounts"))
    ui.refresh(); precondition(calls.count == 1, "Refreshes must coalesce")
    replies.removeFirst()(.success(Data(#"{"schema_version":1,"accounts":[{"provider":"codex","id":"work"},{"provider":"claude","id":"personal"},{"provider":"codex","id":"work"}]}"#.utf8)))
    precondition(calls.count == 3 && ui.rows.count == 2, "Fetch every distinct account, including named subscriptions")
    replies.removeFirst()(.success(Data(json.utf8)))
    replies.removeFirst()(.failure(StorageError(description: "Synthetic failure")))
    precondition(!ui.loading && ui.rows[0].reading != nil && ui.rows[1].reading == nil)
    precondition(ui.rows[1].message == "Quota unavailable. Try refreshing.")
    ui.open(cli: nil); precondition(calls.count == 3, "Reopening uses the short-lived cache")
    ui.refresh()
    replies.removeFirst()(.success(Data(#"{"schema_version":1,"accounts":[{"provider":"codex","id":"work"}]}"#.utf8)))
    precondition(ui.rows[0].reading != nil, "Keep existing cards stable while their quota refreshes")
    precondition(ui.subtitle.stringValue == "Subscription quota", "Refresh cached quotas silently")
    replies.removeFirst()(.failure(StorageError(description: "Synthetic refresh failure")))
    precondition(ui.rows[0].reading != nil && !ui.loading && ui.rows[0].reading?.state == "stale", "A failed refresh preserves last-known quota")
    func showsRefreshFailure() -> Bool {
        ui.body.subviews.flatMap { $0.subviews }.compactMap { $0 as? NSTextField }.contains { $0.stringValue == "Refresh failed" }
    }
    precondition(showsRefreshFailure(), "Cached readings must not hide refresh failures")
    ui.refresh()
    replies.removeFirst()(.failure(StorageError(description: "Discovery offline")))
    precondition(ui.rows.count == 1 && ui.rows[0].reading != nil, "Discovery failure preserves cached cards")
    precondition(showsRefreshFailure(), "Discovery failure must remain visible with cached readings")
    ui.refresh()
    replies.removeFirst()(.success(Data(#"{"schema_version":1,"accounts":[{"provider":"codex","id":"work"}]}"#.utf8)))
    replies.removeFirst()(.success(Data(json.utf8)))
    precondition(!showsRefreshFailure() && ui.rows[0].message.isEmpty, "A successful refresh clears the failure")
    ui.refresh()
    replies.removeFirst()(.success(Data(#"{"schema_version":1,"accounts":[{"provider":"codex","id":"work"}]}"#.utf8)))
    replies.removeFirst()(.success(Data(#"{"schema_version":1,"account":{"provider":"codex","id":"work"},"state":"error","updated_at":2000}"#.utf8)))
    precondition(showsRefreshFailure() && ui.rows[0].reading?.data?.windows.count == 1, "Structured failures preserve limits and show the refresh failure")
    ui.refresh()
    replies.removeFirst()(.success(Data(#"{"schema_version":1,"accounts":[{"provider":"claude","id":"work"}]}"#.utf8)))
    replies.removeFirst()(.success(Data(#"{"schema_version":1,"account":{"provider":"claude","id":"work"},"state":"error","error":"Claude OAuth authorization rejected (HTTP 400); run hey-proxy claude-login"}"#.utf8)))
    let signIn = ui.body.subviews.flatMap { $0.subviews }.compactMap { $0 as? NSButton }.first { $0.title == "Sign in…" }
    precondition(signIn != nil, "Rejected authorization offers browser sign-in")
    let login = FileManager.default.temporaryDirectory.appendingPathComponent("quota-login-" + UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: login) }
    try! Data(#"""
    #!/bin/sh
    [ "$#" = 4 ] && [ "$1" = proxy ] && [ "$2" = claude-login ] && [ "$3" = --account ] && [ "$4" = work ]
    """#.utf8).write(to: login)
    try! FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: login.path)
    ui.cli = login.path
    signIn!.performClick(nil)
    let loginDeadline = Date().addingTimeInterval(3)
    while replies.isEmpty && Date() < loginDeadline { RunLoop.main.run(until: Date().addingTimeInterval(0.02)) }
    precondition(replies.count == 1 && calls.last == ["--accounts"], "Successful sign-in refreshes quota")
    replies.removeFirst()(.success(Data(#"{"schema_version":1,"accounts":[]}"#.utf8)))
    precondition(!ui.loading && ui.rows.isEmpty && ui.message == "No subscriptions connected")
    ui.refresh()
    replies.removeFirst()(.success(Data(#"{"schema_version":2,"accounts":[]}"#.utf8)))
    precondition(!ui.loading && ui.message == "Could not load subscriptions")
    let fixture = FileManager.default.temporaryDirectory.appendingPathComponent("quota-cli-" + UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: fixture) }
    try! Data(("#!/bin/sh\nprintf '%s' '" + json + "'\nexit 1\n").utf8).write(to: fixture)
    try! FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: fixture.path)
    let processUI = SubscriptionQuotaController()
    processUI.cli = fixture.path
    var completed = false
    processUI.request(["--provider", "codex", "--account", "work"]) { result in
        let decoded = try! JSONDecoder().decode(SubscriptionQuotaReading.self, from: result.get())
        precondition(decoded.account.id == "work", "Preserve structured readings even when the CLI exits nonzero")
        completed = true
    }
    let deadline = Date().addingTimeInterval(5)
    while !completed && Date() < deadline { _ = RunLoop.main.run(mode: .eventTracking, before: Date().addingTimeInterval(0.01)) }
    precondition(completed, "Background CLI reads must complete while the native menu tracks events")
    let overview = AgentsOverview(present: false)
    precondition(overview.statusMenu.items[1].isSeparatorItem, "Quick add leads directly to navigation without an activity status row")
    overview.updateInboxCount(4)
    precondition(overview.inboxCount == 4 && overview.inboxMenuItem.title == "Inbox · 4 unread…")
    overview.updateInboxCount(0)
    precondition(overview.inboxCount == 0 && overview.inboxMenuItem.title == "Inbox…")
    let item = overview.statusMenu.items.first { $0.view === overview.subscriptionQuota.content }
    precondition(item != nil && item?.submenu == nil, "Quota is visible directly inside the status dropdown")
    var menuCalls = 0
    overview.subscriptionQuota.runner = { _, _ in menuCalls += 1 }
    let opened = ProcessInfo.processInfo.systemUptime
    overview.menuWillOpen(overview.statusMenu)
    precondition(ProcessInfo.processInfo.systemUptime - opened < 0.1 && menuCalls == 1)
    precondition(overview.subscriptionQuota.loading && overview.subscriptionQuota.timer != nil)
    overview.menuDidClose(overview.statusMenu)
    precondition(overview.subscriptionQuota.timer != nil, "Closed menus keep quota warm in the background")
    overview.menuWillOpen(overview.statusMenu)
    precondition(menuCalls == 1, "Reopening during a pending read must coalesce")
    overview.menuDidClose(overview.statusMenu)
    let tracking = AgentsOverview(present: false)
    tracking.subscriptionQuota.runner = { args, reply in
        let payload = args.contains("--accounts") ? #"{"schema_version":1,"accounts":[{"provider":"codex","id":"work"}]}"# : json
        let delivery = Timer(timeInterval: 0.05, repeats: false) { _ in reply(.success(Data(payload.utf8))) }
        RunLoop.main.add(delivery, forMode: .common)
    }
    var tracked = false
    let inspect = Timer(timeInterval: 0.5, repeats: false) { _ in
        let quota = tracking.subscriptionQuota
        precondition(!quota.loading && quota.rows.count == 1, "Quota arrives while the dropdown remains open")
        let menuView = quota.content.window!.contentView!
        let cardRect = quota.content.convert(quota.content.bounds, to: menuView)
        precondition(menuView.bounds.contains(cardRect), "The open menu resizes to fit asynchronous quota content")
        if let directory = ProcessInfo.processInfo.environment["HEY_BOSS_QUOTA_SNAPSHOT_DIR"] {
            let bitmap = menuView.bitmapImageRepForCachingDisplay(in: menuView.bounds)!
            menuView.cacheDisplay(in: menuView.bounds, to: bitmap)
            try! bitmap.representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: directory).appendingPathComponent("tracking-menu.png"))
        }
        tracked = true; tracking.statusMenu.cancelTracking()
    }
    RunLoop.main.add(inspect, forMode: .common)
    NSApp.activate(ignoringOtherApps: true)
    tracking.statusMenu.popUp(positioning: nil, at: NSPoint(x: 100, y: 600), in: nil)
    precondition(tracked && tracking.subscriptionQuota.timer != nil, "Tracking ends cleanly and keeps background refresh")
    let cache = FileManager.default.temporaryDirectory.appendingPathComponent("quota-cache-" + UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: cache) }
    let cached = SubscriptionQuotaController(cacheURL: cache)
    cached.rows = [SubscriptionQuotaRow(account: reading.account, reading: reading)]
    cached.finish()
    let restored = SubscriptionQuotaController(cacheURL: cache)
    precondition(restored.rows.count == 1 && restored.rows[0].reading?.data?.windows[0].remaining == 90, "Cached quota is available before any request after restart")
    var refreshCount = 0
    restored.runner = { _, _ in refreshCount += 1 }
    let reopenStart = ProcessInfo.processInfo.systemUptime
    restored.open(cli: nil)
    precondition(ProcessInfo.processInfo.systemUptime - reopenStart < 0.1 && refreshCount == 1 && restored.rows.count == 1)
    precondition(restored.subtitle.stringValue == "Subscription quota" && restored.loading)
    restored.close(); restored.timer?.fire()
    precondition(refreshCount == 1, "Background refresh coalesces while a request is pending")
    restored.finish(); restored.timer?.fire()
    precondition(refreshCount == 2, "Background refresh runs with the menu closed")
    try! Data("broken cache".utf8).write(to: cache)
    precondition(SubscriptionQuotaController(cacheURL: cache).rows.isEmpty, "Invalid caches recover through normal refresh")
    print("PASS subscription quota: freshness, reset, unknown limits, named accounts, partial failures, cache, empty/error states, async inline menu")
}

func auditSubscriptionQuotaActions() {
    let root = URL(fileURLWithPath: FileManager.default.currentDirectoryPath).appendingPathComponent(".quota-audit-" + UUID().uuidString)
    try! FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let now = Date().timeIntervalSince1970
    func reading(remaining: Double = 0, reset: String? = "2099-01-01T00:00:00Z", state: String = "ok", updatedAt: Double? = nil) -> SubscriptionQuotaReading {
        let value: [String: Any] = ["schema_version":1,"account":["provider":"claude","id":"work"],"state":state,"updated_at":updatedAt ?? now,"data":[
            "windows":[["id":"five_hour","label":"Session","remaining_percent":remaining,"resets_at":reset as Any? ?? NSNull()]],
            "resets":[["id":"grant-1","label":"Full reset","remaining":1,"expires_at":"2099-01-01T00:00:00Z","usable":true]]]]
        return try! JSONDecoder().decode(SubscriptionQuotaReading.self, from: JSONSerialization.data(withJSONObject: value))
    }
    let cache = root.appendingPathComponent("quota.json")
    let ui = SubscriptionQuotaController(cacheURL: cache)
    let initial = reading()
    ui.rows = [SubscriptionQuotaRow(account: initial.account, reading: initial)]
    var receipts: [String] = []
    var delivery: ((Bool) -> Void)?
    ui.notify = { id, title, message, reply in
        precondition(title == "Claude limit reached" && message.contains("Session is fully used"))
        receipts.append(id); delivery = reply
    }
    ui.checkNotifications(); ui.checkNotifications()
    precondition(receipts.count == 1, "Coalesce pending alerts")
    delivery!(false); ui.checkNotifications(); precondition(receipts.count == 2 && receipts[0] == receipts[1], "Retry failed delivery with the same receipt")
    delivery!(true); ui.checkNotifications(); precondition(receipts.count == 2)
    let restored = SubscriptionQuotaController(cacheURL: cache)
    restored.notify = ui.notify; restored.checkNotifications(); precondition(receipts.count == 2, "Restart must not repeat the period alert")
    for reset in ["2099-01-01T00:00:01Z", "2098-12-31T23:59:59.950Z", "2099-01-01T00:02:00Z", nil] as [String?] {
        restored.rows[0].reading = reading(reset: reset)
        restored.checkNotifications()
        precondition(receipts.count == 2, "Reset estimates moving in either direction or disappearing must not repeat an active period alert")
    }
    restored.rows[0].reading = reading(remaining: 10, reset: "2099-01-02T00:00:00Z", state: "stale")
    restored.checkNotifications()
    restored.rows[0].reading = reading(reset: "2099-01-02T00:00:00Z")
    restored.checkNotifications(); precondition(receipts.count == 2, "Stale recovery cannot rearm an alert")
    ui.rows[0].reading = reading(reset: "2099-01-02T00:00:00Z", state: "stale")
    ui.checkNotifications(); precondition(receipts.count == 2, "Stale limits cannot notify")
    ui.rows[0].reading = reading(remaining: 0.1, reset: "2099-01-02T00:00:00Z")
    ui.checkNotifications(); precondition(receipts.count == 2, "Only exhausted limits notify")
    ui.rows[0].reading = reading(reset: "2099-01-02T00:00:00Z")
    ui.checkNotifications(); precondition(receipts.count == 3 && receipts[2] != receipts[0]); delivery!(true)
    let afterReset = initial.data!.windows[0].reset!.timeIntervalSince1970 + 1
    restored.rows[0].reading = reading(reset: "2099-01-02T00:00:00Z", updatedAt: afterReset)
    restored.checkNotifications(now: afterReset)
    precondition(receipts.count == 4, "A new period alerts after the previous reset even when recovery was not polled")
    delivery!(true)
    let unknown = SubscriptionQuotaController()
    unknown.rows = [SubscriptionQuotaRow(account: initial.account, reading: reading(reset: nil))]
    var unknownCount = 0
    unknown.notify = { _, _, _, reply in unknownCount += 1; reply(true) }
    unknown.checkNotifications()
    unknown.rows[0].reading = reading()
    unknown.checkNotifications(); precondition(unknownCount == 1, "Learning the reset time does not create another exhaustion")
    unknown.rows[0].reading = reading(remaining: 10)
    unknown.checkNotifications()
    unknown.rows[0].reading = reading()
    unknown.checkNotifications(); precondition(unknownCount == 2, "Fresh recovery rearms an exhausted limit")
    let store = try! Store(root.appendingPathComponent("history.db").path)
    var shown = 0
    store.show = { _ in shown += 1 }
    try! store.notifyQuota(receipts[0], title: "Quota", message: "Fully used")
    try! store.notifyQuota(receipts[0], title: "Quota", message: "Fully used")
    precondition(shown == 1, "Durable receipts prevent repeats after a lost acknowledgement")
    var calls: [[String]] = []
    var replies: [(Result<Data, Error>) -> Void] = []
    ui.runner = { args, reply in calls.append(args); replies.append(reply) }
    let grant = initial.data!.resets![0]
    ui.confirmReset = { _, _ in false }
    ui.useReset(grant, account: initial.account)
    RunLoop.main.run(until: Date().addingTimeInterval(0.05))
    precondition(calls.isEmpty && !ui.resetting, "Cancel never spends")
    ui.confirmReset = { _, _ in true }; ui.reportReset = { _ in }
    ui.useReset(grant, account: initial.account); ui.useReset(grant, account: initial.account)
    RunLoop.main.run(until: Date().addingTimeInterval(0.05))
    precondition(calls.count == 1 && calls[0] == ["--provider","claude","--account","work","--reset","grant-1","--confirm-reset"], "One explicit account-specific spend")
    replies.removeFirst()(.success(Data(#"{"schema_version":1,"success":false,"message":"Unconfirmed"}"#.utf8)))
    precondition(calls.count == 2 && calls[1] == ["--accounts"] && ui.rows[0].reading?.state == "stale", "Uncertain spends refresh; never automatically retry")
    print("PASS quota actions: confirmation, account selection, duplicate clicks, notification receipts and restart")
}

func auditNativeBackdrops() {
    for backdrop: NSView & BackdropContent in [VibrantBackdrop(), PlainBackdropContainer()] {
        backdrop.frame = NSRect(x: 0, y: 0, width: 200, height: 120)
        let original = NSView(), replacement = NSView()
        backdrop.contentView = original
        precondition(original.superview === backdrop && original.frame == backdrop.bounds)
        backdrop.setFrameSize(NSSize(width: 320, height: 180))
        precondition(original.frame == backdrop.bounds, "Fallback content must resize with its surface")
        backdrop.contentView = replacement
        precondition(original.superview == nil && replacement.superview === backdrop)
        backdrop.contentView = nil
        precondition(replacement.superview == nil, "Detaching content must not leave an invisible interactive view")
    }
    let surface = Surface(frame: NSRect(x: 0, y: 0, width: 320, height: 180))
    let button = NSButton(title: "Test action", target: nil, action: nil)
    surface.content.addSubview(button)
    surface.drawsSurface = false
    precondition(surface.content.superview === surface)
    surface.drawsSurface = true
    precondition(surface.content.superview != nil && button.superview === surface.content)
    for style in [ButtonStyle.primary, .secondary, .quiet, .link] {
        var invoked = false
        let action = ActionButton("Test action", frame: NSRect(x: 0, y: 0, width: 120, height: 44), style: style) { invoked = true }
        action.performClick(nil)
        precondition(invoked && action.frame.height > 0)
    }
    print("PASS native backdrops: resize, content replacement, detach, surface toggling, button actions")
}

func previewSubscriptionQuota(_ state: String) {
    let app = NSApplication.shared
    app.setActivationPolicy(.regular)
    let overview = AgentsOverview(present: false)
    let ui = overview.subscriptionQuota
    let window = NSPanel(contentRect: ui.content.bounds, styleMask: [.titled, .closable], backing: .buffered, defer: false)
    window.isReleasedWhenClosed = false
    if state.contains("menu") {
        window.title = "Quota menu preview"
        let button = NSPopUpButton(frame: NSRect(x: 24, y: 40, width: 280, height: 32), pullsDown: true)
        overview.statusMenu.insertItem(withTitle: "Open status menu", action: nil, keyEquivalent: "", at: 0)
        button.menu = overview.statusMenu; window.contentView!.addSubview(button)
        app.appearance = NSAppearance(named: state.contains("dark") ? .darkAqua : .aqua)
    } else { window.contentView = ui.content }
    if state.contains("live") {
        overview.cli = ProcessInfo.processInfo.environment["HEY_BOSS_CLI_PATH"]
        if !state.contains("menu") { ui.open(cli: overview.cli) }
        window.center(); window.makeKeyAndOrderFront(nil); app.activate(ignoringOtherApps: true)
    }
    else {
        window.appearance = NSAppearance(named: state.contains("dark") ? .darkAqua : .aqua)
        let now = Date().timeIntervalSince1970
        let reset = ISO8601DateFormatter().string(from: Date().addingTimeInterval(7620))
        func reading(_ provider: String, _ id: String, _ status: String, _ windows: [[String: Any]]) -> SubscriptionQuotaRow {
            var data: [String: Any] = ["windows": windows]
            if state.contains("resets") {
                data["resets"] = [["id":"full","label":"One full limit reset (November 2026)","remaining":1,"expires_at":"2026-12-10T22:00:00Z","usable":true], ["id":"fable","label":"New model launch: one Fable reset for Max, Team Premium and Enterprise Premium","remaining":3,"expires_at":"2027-03-09T07:59:00Z","usable":true]]
            }
            let value: [String: Any] = ["schema_version": 1, "account": ["provider": provider, "id": id], "state": status, "updated_at": now - (status == "stale" ? 7200 : 20), "data": data]
            let reading = try! JSONDecoder().decode(SubscriptionQuotaReading.self, from: JSONSerialization.data(withJSONObject: value))
            return SubscriptionQuotaRow(account: reading.account, reading: reading, message: "")
        }
        func limit(_ name: String, _ value: Any) -> [String: Any] { ["label": name, "remaining_percent": value, "resets_at": reset] }
        ui.rows = [reading("codex", "work", "ok", [limit("5-hour · all models", 72), limit("Weekly · all models", 18)]), reading("claude", "personal", "ok", [limit("5-hour · all models", 0), limit("Weekly · Sonnet", 43)])]
        if state.contains("resets") { ui.rows = [reading("claude", "personal", "ok", [limit("Session · 5 hours", 89), limit("Weekly · all models", 68), limit("Weekly · Fable", 85)])] }
        if state.contains("stale") { ui.rows = [reading("codex", "long-account-name-for-the-design-team-with-extra-detail", "stale", [limit("Weekly · all models and a very long provider-reported limit label", 18), limit("Weekly · unknown limit", NSNull())]), reading("claude", "personal", "disabled", [])] }
        if state.contains("many") { ui.rows = (1...12).map { reading("codex", "subscription-\($0)", "ok", [limit("Weekly · all models", 72)]) } }
        if state.contains("empty") { ui.rows = []; ui.message = "No subscriptions connected" }
        if state.contains("cached-error") {
            for index in ui.rows.indices { ui.rows[index].reading?.state = "stale"; ui.rows[index].message = "Could not load subscriptions" }
        } else if state.contains("error") { ui.rows = []; ui.message = "Could not load subscriptions" }
        if state.contains("loading") { ui.rows = []; ui.loading = true }
        ui.runner = { _, _ in }; ui.lastLoaded = Date()
        ui.render(); window.makeKeyAndOrderFront(nil); app.activate(ignoringOtherApps: true)
    }
    if let directory = ProcessInfo.processInfo.environment["HEY_BOSS_QUOTA_SNAPSHOT_DIR"] {
        if state == "live" {
            let deadline = Date().addingTimeInterval(40)
            while ui.loading && Date() < deadline { RunLoop.main.run(until: Date().addingTimeInterval(0.05)) }
            precondition(!ui.loading && !ui.rows.isEmpty && ui.rows.contains { $0.reading?.isFresh() == true }, "Live quota integration requires a fresh provider reading")
            print("PASS live quota: \(ui.rows.count) accounts, background CLI → native panel")
        }
        window.setContentSize(ui.content.frame.size); window.makeKeyAndOrderFront(nil); ui.content.layoutSubtreeIfNeeded()
        let bitmap = ui.content.bitmapImageRepForCachingDisplay(in: ui.content.bounds)!
        ui.content.cacheDisplay(in: ui.content.bounds, to: bitmap)
        let canvas = NSImage(size: ui.content.bounds.size)
        canvas.lockFocus()
        window.effectiveAppearance.performAsCurrentDrawingAppearance { NSColor.windowBackgroundColor.setFill(); ui.content.bounds.fill() }
        NSImage(cgImage: bitmap.cgImage!, size: ui.content.bounds.size).draw(in: ui.content.bounds)
        canvas.unlockFocus()
        let composite = NSBitmapImageRep(data: canvas.tiffRepresentation!)!
        try! composite.representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: directory).appendingPathComponent(state + ".png"))
        window.close(); return
    }
    withExtendedLifetime((overview, window)) { app.run() }
}

func auditReaderScrolling(_ path: String) {
    let root = URL(fileURLWithPath: path)
    try! FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    let section = """
    ## Ownership and conversation files

    People and agents work with durable files, edit together, and retain saved versions. Each file belongs to one organization. A scope has one durable root; reopening it returns the same root.

    The host supplies and validates user, bot and conversation IDs. **Existing files keep their owners.** Access follows the current permissions, including on open handles and saved revisions.

    | Access | Allowed actions |
    | --- | --- |
    | Read | Read content and history, browse granted directories, and share read access. |
    | Write | Read, edit, create, move, and remove granted content. |

    ```rust
    fn read_file(path: &Path) -> Result<Document> {
        let source = std::fs::read_to_string(path)?;
        Ok(Document::parse(&source))
    }
    ```

    """
    let source = "# Shared, versioned filesystem\n\nA durable home for documents and conversations.\n\n" + String(repeating: section, count: 60)
    let file = root.appendingPathComponent("Filesystem design.md")
    try! Data(source.utf8).write(to: file)
    let editor = NativeArtifactEditor(launch: ArtifactLaunch(project: "named:Reader audit", file: file.path), journalRoot: root.appendingPathComponent("drafts"), cli: ProcessInfo.processInfo.environment["HEY_BOSS_CLI_PATH"], present: false)
    func wait(_ condition: () -> Bool) {
        let end = Date().addingTimeInterval(30)
        while !condition() && Date() < end { RunLoop.main.run(until: Date().addingTimeInterval(0.01)) }
        precondition(condition())
    }
    wait { editor.previewSource == source }
    editor.window.setContentSize(NSSize(width: 1440, height: 900))
    editor.window.makeKeyAndOrderFront(nil)
    var results: [[String: Any]] = []
    for mode in ["read", "edit"] {
        if mode == "edit" { editor.writeMode() }
        editor.window.contentView?.layoutSubtreeIfNeeded()
        let view = mode == "read" ? editor.reader : editor.text
        let scroll = mode == "read" ? editor.readerScroll : editor.scroll
        view.setSelectedRange(NSRange(location: 0, length: 0))
        var times: [Double] = []
        for frame in 0..<180 {
            let y = CGFloat(frame < 90 ? frame : 179 - frame) * 48
            let start = ProcessInfo.processInfo.systemUptime
            scroll.contentView.scroll(to: NSPoint(x: 0, y: y)); scroll.reflectScrolledClipView(scroll.contentView)
            editor.window.contentView?.displayIfNeeded()
            times.append((ProcessInfo.processInfo.systemUptime - start) * 1000)
            RunLoop.main.run(until: Date().addingTimeInterval(0.001))
        }
        times.sort()
        let result: [String: Any] = ["mode":mode,"p50_ms":times[times.count / 2],"p95_ms":times[Int(Double(times.count) * 0.95)],"max_ms":times.last!,"characters":view.string.utf16.count]
        results.append(result)
        precondition(editor.text.string == source && view.selectedRange() == NSRange(location: 0, length: 0), "Scrolling must preserve text and selection")
        if let content = editor.window.contentView {
            scroll.contentView.scroll(to: .zero)
            for (name, appearance) in [("light", NSAppearance.Name.aqua), ("dark", NSAppearance.Name.darkAqua)] {
                editor.window.appearance = NSAppearance(named: appearance)
                content.layoutSubtreeIfNeeded(); content.displayIfNeeded()
                let bitmap = content.bitmapImageRepForCachingDisplay(in: content.bounds)!
                content.cacheDisplay(in: content.bounds, to: bitmap)
                try! bitmap.representation(using: .png, properties: [:])!.write(to: root.appendingPathComponent("\(mode)-\(name).png"))
            }
        }
    }
    print(String(decoding: try! JSONSerialization.data(withJSONObject: results, options: [.sortedKeys]), as: UTF8.self))
    editor.window.close()
}

func auditDocumentScroll(_ path: String) {
    let root = URL(fileURLWithPath: FileManager.default.currentDirectoryPath).appendingPathComponent(".scroll-audit-" + UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let editor = NativeArtifactEditor(launch: ArtifactLaunch(project: "global", file: path), journalRoot: root, cli: ProcessInfo.processInfo.environment["HEY_BOSS_CLI_PATH"], present: false, quickView: true)
    defer { editor.window.close() }
    func wait(_ label: String, _ condition: () -> Bool) {
        let deadline = Date().addingTimeInterval(30)
        while !condition() && Date() < deadline { RunLoop.main.run(until: Date().addingTimeInterval(0.01)) }
        precondition(condition(), label)
    }
    wait("Preview", { editor.previewSource != nil })
    editor.window.makeKeyAndOrderFront(nil); NSApp.activate(ignoringOtherApps: true)
    editor.window.contentView?.layoutSubtreeIfNeeded(); editor.window.displayIfNeeded()
    if editor.htmlReader.document != nil {
        wait("HTML loaded", { editor.htmlReader.loaded })
        print("Web viewport: \(editor.htmlReader.view.frame), window \(editor.window.occlusionState), hidden \(editor.htmlReader.view.isHiddenOrHasHiddenAncestor)")
        var finished = false
        editor.htmlReader.view.callAsyncJavaScript("""
        await new Promise(resolve => setTimeout(resolve,1000));
        const deltas=[], steps=[]; let previous=performance.now(), position=scrollY;
        for(let i=0;i<180;i++) {
          await new Promise(requestAnimationFrame);
          const now=performance.now(); deltas.push(now-previous); previous=now;
          window.scrollBy(0,16); steps.push(scrollY-position); position=scrollY;
        }
        deltas.sort((a,b)=>a-b);
        return {median_ms:deltas[90],p95_ms:deltas[171],max_ms:deltas[179],stalls:deltas.filter(x=>x>34).length,travel:steps.reduce((a,b)=>a+b,0),height:document.documentElement.scrollHeight,viewport:innerHeight,frames:document.querySelectorAll('iframe').length};
        """, arguments: [:], in: nil, in: .page) { result in print("HTML scroll cadence: \(result)"); finished = true }
        wait("Scroll benchmark", { finished })
    } else {
        var costs = [Double](), positions = [CGFloat]()
        for i in 0..<180 {
            let start = ProcessInfo.processInfo.systemUptime
            editor.readerScroll.contentView.scroll(to: NSPoint(x: 0, y: CGFloat(i * 16)))
            editor.readerScroll.reflectScrolledClipView(editor.readerScroll.contentView)
            editor.window.displayIfNeeded()
            costs.append((ProcessInfo.processInfo.systemUptime-start)*1000)
            positions.append(editor.readerScroll.contentView.bounds.minY)
            RunLoop.main.run(until: Date().addingTimeInterval(1.0/120))
        }
        costs.sort()
        print("Native scroll draw cost: median \(costs[90])ms p95 \(costs[171])ms max \(costs[179])ms final \(positions.last!)")
    }
}

func auditFileViewer() {
    let root = URL(fileURLWithPath: FileManager.default.currentDirectoryPath).appendingPathComponent(".file-viewer-" + UUID().uuidString)
    try! FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let source = "# A quiet reading space\n\n" + String(repeating: "A paragraph with **emphasis**, a [link](https://example.com), and enough space to read.\n\n", count: 100)
    let file = root.appendingPathComponent("Notes with spaces.md")
    try! Data(source.utf8).write(to: file)
    let editor = NativeArtifactEditor(launch: ArtifactLaunch(project: "global", file: file.path), journalRoot: root.appendingPathComponent("drafts"), cli: ProcessInfo.processInfo.environment["HEY_BOSS_CLI_PATH"], present: false, quickView: true)
    defer { editor.session.timer?.invalidate(); editor.window.close() }
    func wait(_ label: String, _ condition: () -> Bool) {
        let deadline = Date().addingTimeInterval(20)
        while !condition() && Date() < deadline { RunLoop.main.run(until: Date().addingTimeInterval(0.01)) }
        precondition(condition(), label)
    }
    wait("Initial preview", { editor.previewSource == source })
    precondition(editor.catchUpButton.isEnabled && editor.catchUpButton.action == #selector(NativeArtifactEditor.catchUp))
    precondition(editor.window.toolbar!.items.contains { $0 === editor.catchUpButton })
    precondition(editor.catchUpDocument == ["id": file.absoluteString, "title": "Notes with spaces", "text": source])
    editor.window.makeKeyAndOrderFront(nil)
    precondition(editor.focusMode && !editor.window.toolbar!.items.contains { $0.itemIdentifier.rawValue == "library" })
    editor.toggleFocus(); editor.showLibrary(); editor.newDocument()
    precondition(editor.focusMode && editor.gallery.isHidden, "Quick viewer cannot expose the library")
    editor.reader.setSelectedRange(NSRange(location: 40, length: 12))
    editor.readerScroll.contentView.scroll(to: NSPoint(x: 0, y: 250))
    let position = editor.readerScroll.contentView.bounds.origin
    let first = source + "\nAn external append.\n"
    editor.window.lastScroll = ProcessInfo.processInfo.systemUptime
    let handle = try! FileHandle(forWritingTo: file)
    try! handle.seekToEnd(); try! handle.write(contentsOf: Data("\nAn external append.\n".utf8)); try! handle.close()
    editor.refreshLocalFile()
    RunLoop.main.run(until: Date().addingTimeInterval(0.1))
    precondition(editor.previewSource == source, "Live reload waits for the scroll gesture to settle")
    wait("In-place write reloads", { editor.previewSource == first })
    precondition(editor.reader.selectedRange() == NSRange(location: 40, length: 12))
    precondition(abs(editor.readerScroll.contentView.bounds.origin.y - position.y) < 1, "Reload preserves scroll: \(position) → \(editor.readerScroll.contentView.bounds.origin)")
    let generation = editor.renderGeneration
    try! Data(first.utf8).write(to: file, options: .atomic)
    RunLoop.main.run(until: Date().addingTimeInterval(0.3))
    precondition(editor.renderGeneration == generation, "Identical saves do not rerender")
    let second = first + "\nAn atomic save.\n"
    try! Data(second.utf8).write(to: file, options: .atomic)
    wait("Atomic replacement reloads", { editor.previewSource == second })
    try! FileManager.default.removeItem(at: file)
    RunLoop.main.run(until: Date().addingTimeInterval(0.2))
    precondition(editor.previewSource == second && !editor.reader.string.contains("Rendering…"), "Missing files keep their last preview")
    let third = second + "\nRecreated.\n"
    try! Data(third.utf8).write(to: file)
    wait("Recreated file reloads", { editor.previewSource == third })
    editor.writeMode()
    let fourth = third + "\nEdit mode refresh.\n"
    editor.text.setSelectedRange(NSRange(location: 30, length: 5))
    try! Data(fourth.utf8).write(to: file, options: .atomic)
    wait("Edit mode reloads", { editor.text.string == fourth })
    precondition(editor.text.selectedRange() == NSRange(location: 30, length: 5))
    editor.text.insertText("My unsaved draft", replacementRange: NSRange(location: 0, length: 0))
    editor.session.timer?.invalidate()
    let draft = editor.text.string
    precondition(editor.catchUpDocument["text"] == draft && editor.catchUpButton.isEnabled, "Catch Up includes current edits")
    try! Data("# Changed elsewhere\n".utf8).write(to: file, options: .atomic)
    wait("Dirty draft detects conflict", { editor.session.failure != nil })
    precondition(editor.text.string == draft && editor.session.dirty, "Reload must never overwrite a draft")
    precondition((try! String(contentsOf: file, encoding: .utf8)) == "# Changed elsewhere\n")
    // Quick Look uses the same inode-aware watcher for every other file type.
    let image = root.appendingPathComponent("Preview.png")
    let bitmap = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 32, pixelsHigh: 32, bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
    try! bitmap.representation(using: .png, properties: [:])!.write(to: image)
    QuickFilePreview.open(image)
    let quick = QuickFilePreview.windows[image]!
    precondition(quick.preview.frame.width > 500 && quick.preview.frame.height > 500, "Quick Look fills its window")
    QuickFilePreview.open(image)
    precondition(QuickFilePreview.windows[image] === quick, "Opening the same file reuses its window")
    try! bitmap.representation(using: .png, properties: [:])!.write(to: image, options: .atomic)
    RunLoop.main.run(until: Date().addingTimeInterval(0.3))
    quick.window.close()
    precondition(QuickFilePreview.windows[image] == nil && quick.watcher == nil)
    // Restore a clean session before closing the synthetic editor.
    editor.session.adopt(ArtifactDocument(id: "", title: editor.session.title, body: draft, version: 0))
    print("File viewer: sidebar-free, in-place/atomic/recreated reload, selection, scroll, draft protection, and Quick Look passed")
}

func auditHTMLReader() {
    let root = URL(fileURLWithPath: FileManager.default.currentDirectoryPath).appendingPathComponent(".html-native-" + UUID().uuidString)
    try! FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let fixture = URL(fileURLWithPath: FileManager.default.currentDirectoryPath).appendingPathComponent("tests/fixtures/html-render.md")
    let source = (try! String(contentsOf: fixture, encoding: .utf8)) + "\n- [ ] Native checklist\n\n![Local image](pixel.png)\n"
    let pixel = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 2, pixelsHigh: 2, bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
    try! pixel.representation(using: .png, properties: [:])!.write(to: root.appendingPathComponent("pixel.png"))
    let file = root.appendingPathComponent("HTML.md"); try! Data(source.utf8).write(to: file)
    let cli = ProcessInfo.processInfo.environment["HEY_BOSS_CLI_PATH"]!
    let editor = NativeArtifactEditor(launch: ArtifactLaunch(project: "named:HTML audit", file: file.path), journalRoot: root.appendingPathComponent("drafts"), cli: cli, present: false)
    defer { editor.window.close() }
    func wait(_ label: String, _ condition: () -> Bool) {
        let deadline = Date().addingTimeInterval(20)
        while !condition() && Date() < deadline { RunLoop.main.run(until: Date().addingTimeInterval(0.02)) }
        precondition(condition(), label)
    }
    func js(_ expression: String, frame: WKFrameInfo? = nil, reader: ArtifactHTMLReader? = nil) -> Any? {
        var result: Any?, done = false
        (reader ?? editor.htmlReader).view.evaluateJavaScript(expression, in: frame, in: .page) { value in
            switch value { case .success(let value): result = value; case .failure(let error): print("HTML audit JavaScript: \(error)") }
            done = true
        }
        wait("JavaScript finished", { done }); return result
    }
    wait("Document opens", { editor.session.ready })
    editor.window.makeKeyAndOrderFront(nil); precondition(editor.previewing)
    wait("Web reader loads", { editor.htmlReader.loaded && editor.htmlReader.previewFrame != nil })
    precondition(editor.catchUpButton.isEnabled && editor.catchUpDocument["text"] == source, "HTML preview keeps Catch Up available")
    var ready = false
    let deadline = Date().addingTimeInterval(20)
    while !ready && Date() < deadline {
        ready = js("document.querySelector('.html-preview')?.dataset.state") as? String == "ready"
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
    }
    if !ready { print("HTML reader state: \(js("document.body.innerText") ?? "missing")") }
    precondition(ready, "Native HTML frame renders")
    wait("Native preview sizes to its content", { (js("document.querySelector('.html-preview iframe').clientHeight") as? Int ?? 0) > 250 })
    let initialHeight = js("document.querySelector('.html-preview iframe').clientHeight") as! Int
    _ = js("window.scrollHold = setInterval(() => dispatchEvent(new Event('scroll')), 30); dispatchEvent(new Event('scroll'))")
    _ = js("document.querySelector('#extra').style.height='1800px'; document.querySelector('#toggle').click()", frame: editor.htmlReader.previewFrame)
    RunLoop.main.run(until: Date().addingTimeInterval(0.3))
    precondition(js("document.querySelector('.html-preview iframe').clientHeight") as? Int == initialHeight, "Embeds cannot shift document layout during a scroll gesture")
    _ = js("clearInterval(window.scrollHold)")
    wait("Deferred embed size applies after scrolling", { (js("document.querySelector('.html-preview iframe').clientHeight") as? Int ?? 0) > 1800 })
    _ = js("document.querySelector('#toggle').click()", frame: editor.htmlReader.previewFrame)
    wait("Deferred embed restores its height", { (js("document.querySelector('.html-preview iframe').clientHeight") as? Int ?? 0) <= initialHeight + 2 })
    _ = js("document.querySelector('#extra').style.height='2600px'; document.querySelector('#toggle').click()", frame: editor.htmlReader.previewFrame)
    wait("Native preview grows without a height cap", { (js("document.querySelector('.html-preview iframe').clientHeight") as? Int ?? 0) > 2600 })
    _ = js("document.querySelector('#toggle').click()", frame: editor.htmlReader.previewFrame)
    wait("Native preview shrinks", { (js("document.querySelector('.html-preview iframe').clientHeight") as? Int ?? 0) <= initialHeight + 2 })
    precondition(js("document.querySelector('details summary').textContent") as? String == "How this works")
    precondition(js("document.querySelector('#counter').click(); document.querySelector('#counter').textContent", frame: editor.htmlReader.previewFrame) as? String == "1")
    precondition(js("(() => { try { return !!parent.document.body } catch { return false } })()", frame: editor.htmlReader.previewFrame) as? Bool == false, "HTML cannot access the native reader")
    precondition(js("(() => { try { return !!localStorage } catch { return false } })()", frame: editor.htmlReader.previewFrame) as? Bool == false, "HTML has no persistent storage")
    precondition(js("window.exampleMustNotRun === undefined") as? Bool == true)
    _ = editor.command("f", shift: false)
    precondition(!editor.htmlReader.searchBar.isHidden, "Find remains available in the HTML reader")
    editor.htmlReader.search.stringValue = "selectable"; editor.htmlReader.find()
    precondition(editor.text.string == source && (try! String(contentsOf: file, encoding: .utf8)) == source, "Rendering preserves the saved Markdown")
    wait("Local images still load", { js("document.querySelector('article img')?.naturalWidth") as? Int == 2 })
    let navigation = editor.htmlReader.view.url
    _ = js("window.reloadSentinel = 42")
    let refreshed = source + "\nA live external update.\n"
    try! Data(refreshed.utf8).write(to: file, options: .atomic)
    wait("HTML file refreshes in place", { js("document.querySelector('article').textContent.includes('A live external update.')") as? Bool == true })
    precondition(editor.htmlReader.view.url == navigation && js("window.reloadSentinel") as? Int == 42, "Refresh must not navigate the web view")
    precondition(js("document.querySelector('#counter').textContent", frame: editor.htmlReader.previewFrame) as? String == "1", "Unchanged embeds retain their running state")
    try! Data(source.utf8).write(to: file, options: .atomic)
    wait("HTML refresh restores source", { editor.previewSource == source })
    let taskLine = source.components(separatedBy: "\n").firstIndex(of: "- [ ] Native checklist")! + 1
    _ = js("window.webkit.messageHandlers.artifactTask.postMessage({line:\(taskLine),checked:true}); true", frame: editor.htmlReader.previewFrame)
    RunLoop.main.run(until: Date().addingTimeInterval(0.1))
    precondition(editor.text.string == source, "Sandbox cannot invoke native task editing")
    _ = js("document.querySelector('input[data-task-line]').click()")
    wait("Native checklists remain editable", { editor.text.string.contains("- [x] Native checklist") })
    _ = js("document.querySelector('input[data-task-line]').click()")
    wait("Native checklist restores source", { editor.text.string == source })
    if let directory = ProcessInfo.processInfo.environment["HEY_BOSS_AUDIT_SNAPSHOT_DIR"] {
        try! FileManager.default.createDirectory(atPath: directory, withIntermediateDirectories: true)
        editor.htmlReader.closeFind()
        var done = false
        editor.htmlReader.view.takeSnapshot(with: nil) { image, error in
            if let tiff = image?.tiffRepresentation, let bitmap = NSBitmapImageRep(data: tiff) {
                try! bitmap.representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: directory).appendingPathComponent("native-html.png"))
            }
            done = true
        }
        wait("Snapshot completes", { done })
    }
    editor.togglePreview()
    precondition(editor.htmlReader.container.isHidden && editor.htmlReader.document == nil, "Leaving Read stops the HTML document")
    let wholePage = try! String(contentsOf: fixture.deletingLastPathComponent().appendingPathComponent("html-page.html"), encoding: .utf8)
    editor.text.setSelectedRange(NSRange(location: 0, length: (editor.text.string as NSString).length))
    editor.text.insertText(wholePage, replacementRange: editor.text.selectedRange())
    editor.togglePreview()
    wait("Whole HTML document opens", { editor.htmlReader.loaded && editor.htmlReader.previewFrame != nil })
    wait("Whole HTML document uses its full height", { (js("document.querySelector('iframe')?.clientHeight") as? Int ?? 0) > 2800 })
    precondition(js("getComputedStyle(document.documentElement).overflowY", frame: editor.htmlReader.previewFrame) as? String == "hidden", "Only the surrounding page scrolls")
    _ = js("document.querySelector('#toggle').click()", frame: editor.htmlReader.previewFrame)
    wait("Whole HTML document shrinks", { (js("document.querySelector('iframe')?.clientHeight") as? Int ?? 0) < 500 })
    precondition(editor.text.string == wholePage, "Whole HTML source survives reading")
    for name in ["page.html", "page.HTM"] {
        let path = root.appendingPathComponent(name)
        try! Data(wholePage.utf8).write(to: path)
        let imported = NativeArtifactEditor(launch: ArtifactLaunch(project: "named:HTML audit", file: path.path), journalRoot: root.appendingPathComponent("import-drafts"), cli: cli, present: false)
        wait("HTML file opens", { imported.session.ready })
        precondition(imported.text.string == wholePage, "HTML file import preserves source")
        imported.window.makeKeyAndOrderFront(nil); precondition(imported.previewing)
        wait("Imported HTML reader loads", { imported.htmlReader.loaded && imported.htmlReader.previewFrame != nil })
        wait("Imported HTML fills its content height", { (js("document.querySelector('iframe')?.clientHeight", reader: imported.htmlReader) as? Int ?? 0) > 2800 })
        precondition((try! Data(contentsOf: path)) == Data(wholePage.utf8), "Preview never changes the imported file")
        imported.window.close()
    }
    let chart = root.appendingPathComponent("chart with spaces.html")
    try! Data("<!doctype html><button id='counter' onclick='this.textContent++'>0</button>".utf8).write(to: chart)
    let embed = "# Chart\n\n<iframe src=\"\(chart.absoluteString)\" width=\"100%\" height=\"360\"></iframe>"
    editor.togglePreview()
    editor.text.setSelectedRange(NSRange(location: 0, length: (editor.text.string as NSString).length))
    editor.text.insertText(embed, replacementRange: editor.text.selectedRange())
    editor.togglePreview()
    wait("Local iframe loads", { editor.htmlReader.loaded && editor.htmlReader.previewFrame != nil })
    wait("Local iframe content loads", { js("document.querySelector('#counter')?.textContent", frame: editor.htmlReader.previewFrame) as? String == "0" })
    precondition(js("document.querySelector('iframe').clientHeight") as? Int == 360, "Iframe preserves explicit height")
    precondition(js("document.querySelector('iframe').clientWidth <= document.querySelector('article').clientWidth") as? Bool == true, "Iframe fits the reader")
    precondition(js("document.querySelector('#counter').click(); document.querySelector('#counter').textContent", frame: editor.htmlReader.previewFrame) as? String == "1", "Local scripts run")
    precondition(js("(() => { try { return !!parent.document.body } catch { return false } })()", frame: editor.htmlReader.previewFrame) as? Bool == false, "Local HTML cannot access the reader")
    precondition(js("(() => { try { return !!localStorage } catch { return false } })()", frame: editor.htmlReader.previewFrame) as? Bool == false, "Local HTML cannot access storage")
    precondition(editor.text.string == embed, "Iframe source is preserved")
    _ = js("location.href='/html-file?source=file%3A%2F%2F%2Fprivate%2Fother.html'; true", frame: editor.htmlReader.previewFrame)
    RunLoop.main.run(until: Date().addingTimeInterval(0.2))
    precondition(js("document.querySelector('#counter')?.textContent", frame: editor.htmlReader.previewFrame) as? String == "1", "An embedded script cannot open another local file")
    let updatedChart = Data("<!doctype html><div id='chart-state'>v2</div>".utf8)
    try! updatedChart.write(to: chart, options: .atomic)
    wait("Local iframe refreshes on atomic save", { js("document.querySelector('#chart-state')?.textContent", frame: editor.htmlReader.previewFrame) as? String == "v2" })
    try! Data("<!doctype html><div id='chart-state'>v3</div>".utf8).write(to: chart)
    wait("Local iframe refreshes on in-place write", { js("document.querySelector('#chart-state')?.textContent", frame: editor.htmlReader.previewFrame) as? String == "v3" })
    _ = js("document.querySelector('#chart-state').dataset.marker='kept'; true", frame: editor.htmlReader.previewFrame)
    try! Data("<!doctype html><div id='chart-state'>v3</div>".utf8).write(to: chart, options: .atomic)
    RunLoop.main.run(until: Date().addingTimeInterval(0.3))
    precondition(js("document.querySelector('#chart-state')?.dataset.marker", frame: editor.htmlReader.previewFrame) as? String == "kept", "Identical local HTML embed saves do not reload")
    _ = js("document.querySelector('iframe').src='/html-file?source=file%3A%2F%2F%2Fmissing-chart.html'; true")
    wait("Missing local HTML has a visible error", { (js("document.body.textContent", frame: editor.htmlReader.previewFrame) as? String)?.contains("unavailable") == true })
    _ = js("""
    window.scrollTo(0,0);
    window.scrollFixture = height => '<div style="height:'+height+'px">Opening</div><p id="reading-anchor" style="height:500px">Keep this passage</p><div style="height:2000px">Ending</div>';
    HeyBossHTML.update(document.querySelector('article'),scrollFixture(800));
    window.scrollTo(0,950);
    window.anchorTop=document.querySelector('#reading-anchor').getBoundingClientRect().top;
    HeyBossHTML.update(document.querySelector('article'),scrollFixture(1200));
    """)
    precondition(js("Math.abs(document.querySelector('#reading-anchor').getBoundingClientRect().top-anchorTop)<1") as? Bool == true, "Refresh preserves the visible passage when earlier content grows")
    _ = js("""
    dispatchEvent(new Event('scroll'));
    HeyBossHTML.reload('<article>'+scrollFixture(1200)+'<p id="revision">Old update</p></article>');
    HeyBossHTML.reload('<article>'+scrollFixture(1200)+'<p id="revision">Latest update</p></article>');
    """)
    precondition(js("document.querySelector('#revision')===null") as? Bool == true, "Reload does not replace content during scrolling")
    wait("Latest deferred reload appears", { js("document.querySelector('#revision')?.textContent") as? String == "Latest update" })
    precondition(js("Math.abs(document.querySelector('#reading-anchor').getBoundingClientRect().top-anchorTop)<1") as? Bool == true, "Deferred reload keeps the reading position")
    print("PASS native HTML reader, local iframes, whole pages, uncapped height, sandbox, scripts, images, checklists, source fidelity, Find and teardown")
}

func auditSkillEditor(_ path: String) {
    let launch = try! JSONDecoder().decode(ArtifactLaunch.self, from: Data(contentsOf: URL(fileURLWithPath: path)))
    let root = URL(fileURLWithPath: path).deletingLastPathComponent()
    let editor = NativeArtifactEditor(launch: launch, journalRoot: root.appendingPathComponent("native-drafts"))
    editor.show()
    func wait(_ condition: () -> Bool) {
        let until = Date().addingTimeInterval(45)
        while !condition(), Date() < until { RunLoop.main.run(until: Date().addingTimeInterval(0.02)) }
        precondition(condition(), "Native editor did not settle: \(editor.status.stringValue)")
    }
    wait { editor.session.ready && !editor.loading }
    precondition(editor.session.launch.skillSession == launch.skillSession)
    let body = editor.text.string + "\nNative / edit 🦀\n"
    editor.text.string = body
    editor.textDidChange(Notification(name: NSText.didChangeNotification, object: editor.text))
    wait { !editor.session.dirty && !editor.session.saving }
    precondition(editor.session.failure == nil, editor.status.stringValue)
    precondition(editor.status.stringValue.isEmpty, "Successful autosave stays silent")
    if let output = ProcessInfo.processInfo.environment["SKILLS_SCREENSHOTS"], !output.isEmpty {
        for (name, width, appearance) in [("native-light", 1000.0, NSAppearance.Name.aqua), ("native-dark", 1000.0, .darkAqua), ("native-compact", 620.0, .aqua)] {
            editor.window.appearance = NSAppearance(named: appearance)
            editor.window.setContentSize(NSSize(width: width, height: 720))
            RunLoop.main.run(until: Date().addingTimeInterval(0.2))
            editor.window.contentView!.layoutSubtreeIfNeeded()
            let view = editor.window.contentView!.superview!
            let bitmap = view.bitmapImageRepForCachingDisplay(in: view.bounds)!
            view.cacheDisplay(in: view.bounds, to: bitmap)
            try! bitmap.representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: output).appendingPathComponent(name + ".png"))
        }
    }
    editor.window.close()
    print("PASS native skill editor opens, autosaves through Rust, syncs the fleet and reports success")
}

// Runs against a disposable project; narrated audio is muted and microphone
// input is replaced with a known PCM stream at the detector boundary.
func auditSpokenReview(_ id: String) {
    let env = ProcessInfo.processInfo.environment, root = URL(fileURLWithPath: env["HEY_BOSS_FLEET_STATE"]!)
    let editor = NativeArtifactEditor(launch: ArtifactLaunch(project: "named:SpokenReview", id: id), journalRoot: root, present: false)
    func wait(_ label: String, _ ready: () -> Bool) {
        let deadline = Date().addingTimeInterval(30)
        while !ready() && Date() < deadline { RunLoop.current.run(until: Date().addingTimeInterval(0.01)) }
        precondition(ready(), "\(label): \(editor.status.stringValue)")
    }
    wait("load") { editor.session.ready }
    precondition(editor.previewing && editor.reviewButton.title == "Spoken comments")
    wait("render") { !editor.reviewButton.isHidden && editor.reviewButton.isEnabled }
    precondition(editor.reader.selectedRange().location == 0, "The rendering placeholder must not move the reading cursor")
    precondition(editor.micIcon.isHidden && editor.micLabel.isHidden, "Idle reader has no microphone indicator")
    // Time the handoff from the end of one passage to the start of playback
    // for the next. This excludes pauses recorded in the narrator's own audio.
    for useSystemVoice in [false, true] {
        let probe = SpokenReview(editor); editor.review = probe
        if useSystemVoice {
            probe.audio.readerVoice = nil
            ReaderVoice.auditExecutable = root.appendingPathComponent("missing-audit-speech-worker")
        }
        defer { ReaderVoice.auditExecutable = nil }
        probe.audio.engine.attach(probe.audio.player)
        probe.audio.engine.connect(probe.audio.player, to: probe.audio.engine.mainMixerNode, format: nil)
        probe.audio.engine.mainMixerNode.outputVolume = 0
        try! probe.audio.engine.start()
        probe.readNext()
        wait("first passage playing") { probe.audio.player.isPlaying }
        // Measure the narrator's rendered signal too: a playing node can still
        // be delivering several hundred milliseconds of silent PCM.
        let measure = probe.audio.readerVoice != nil
        let lock = NSLock()
        var voiced = [Double](), boundaries = [Double]()
        if measure {
            probe.audio.player.installTap(onBus: 0, bufferSize: 512, format: nil) { buffer, time in
                guard let samples = buffer.floatChannelData?[0], time.isHostTimeValid else { return }
                let start = AVAudioTime.seconds(forHostTime: time.hostTime), rate = buffer.format.sampleRate
                lock.lock(); defer { lock.unlock() }
                for i in stride(from: 0, to: Int(buffer.frameLength), by: 220) {
                    let end = min(i + 220, Int(buffer.frameLength))
                    // Match the worker's audible floor: an RMS gate mistakes
                    // quiet consonants for padding and reports gaps inside speech.
                    if (i..<end).contains(where: { abs(samples[$0]) > 65.0 / 32768 }) {
                        voiced.append(start + Double(i) / rate)
                    }
                }
            }
        }
        var handoffs: [Double] = []
        for _ in 0..<3 {
            let previous = probe.phrase
            wait("next highlighted passage") { probe.phrase != previous }
            boundaries.append(AVAudioTime.seconds(forHostTime: mach_absolute_time()))
            let boundary = ProcessInfo.processInfo.systemUptime
            wait("next passage playing") { probe.audio.player.isPlaying }
            handoffs.append(ProcessInfo.processInfo.systemUptime - boundary)
        }
        if measure {
            let last = boundaries.last!
            wait("audible next passage") { lock.lock(); defer { lock.unlock() }; return (voiced.last ?? 0) > last }
            probe.audio.player.removeTap(onBus: 0)
            lock.lock(); let times = voiced; lock.unlock()
            let gaps = boundaries.map { t in times.first(where: { $0 >= t })! - times.last(where: { $0 < t })! }
            print("Audible passage gaps (ms):", gaps.map { Int($0 * 1000) })
            precondition(gaps.allSatisfy { $0 < 0.30 }, "Excessive silence between passages: \(gaps)")
        }
        // The next passage can finish rendering while playback is interrupted.
        probe.receive(.candidate); probe.receive(.began)
        let anchor = probe.word
        RunLoop.current.run(until: Date(timeIntervalSinceNow: 0.4))
        precondition(probe.holding && !probe.audio.player.isPlaying && probe.word == anchor)
        probe.resume()
        precondition(probe.audio.player.isPlaying)
        editor.endReview()
        print(useSystemVoice ? "System voice handoffs (ms):" : "Reader voice handoffs (ms):", handoffs.map { Int($0 * 1000) })
        precondition(handoffs.allSatisfy { $0 < 0.15 }, "Ready passages should start within 150 ms of finishing the previous one: \(handoffs)")
    }
    let chapter = "DNS\n\nImagine you run a bakery. " + String(repeating: "Your website takes orders. ", count: 9)
    let firstSentence = SpokenReview.passage(in: chapter as NSString, from: 3)!
    precondition((chapter as NSString).substring(with: firstSentence) == "Imagine you run a bakery.",
                 "A short heading must not wait for synthesis of an entire paragraph")
    precondition(editor.reader.string.hasPrefix("First heading"))
    let opening = SpokenReview.passage(in: editor.reader.string as NSString, from: 0)!
    precondition((editor.reader.string as NSString).substring(with: opening) == "First heading")
    editor.reader.setSelectedRange(opening)
    precondition(editor.prepareComments()?.quote != nil, "The opening source heading remains a source comment target")
    let range = (editor.reader.string as NSString).range(of: "Second passage")
    editor.reader.setSelectedRange(NSRange(location: range.location, length: 0))
    let review = SpokenReview(editor); editor.review = review; editor.updateReviewControls()
    let audio = review.audio
    audio.engine.attach(audio.player); audio.engine.connect(audio.player, to: audio.engine.mainMixerNode, format: nil)
    audio.engine.mainMixerNode.outputVolume = 0
    try! audio.engine.start()
    var starts = 0, ends = 0
    audio.failed = { preconditionFailure($0) }
    audio.event = { frame in
        if case .began = frame { starts += 1 }
        if case .ended = frame { ends += 1 }
        review.receive(frame)
    }
    let writer = try! audio.listen(cli: editor.backend.cli, duplex: true)
    let installedVoice = audio.readerVoice
    review.readNext()
    editor.windowDidResignKey(Notification(name: NSWindow.didResignKeyNotification, object: editor.window))
    precondition(!audio.stopped, "Reading continues after switching apps")
    wait("word progress") { review.word.location > range.location }
    precondition(audio.readerVoice === installedVoice, "An available Hey Talk voice must actually produce the narrated words")
    precondition(!editor.micIcon.isHidden && !editor.micLabel.isHidden && editor.micLabel.stringValue == "Listening")
    func dictate(_ name: String) {
        // VoiceProcessingIO on a Razer Kiyo presents eight discrete copies of
        // the microphone. Exercise capture conversion before the real detector.
        let fixture = try! Data(contentsOf: root.appendingPathComponent(name))
        let layout = AVAudioChannelLayout(layoutTag: kAudioChannelLayoutTag_DiscreteInOrder | 8)!
        let source = AVAudioFormat(standardFormatWithSampleRate: 16000, channelLayout: layout)
        let input = AVAudioPCMBuffer(pcmFormat: source, frameCapacity: AVAudioFrameCount(fixture.count / 2))!
        input.frameLength = input.frameCapacity
        fixture.withUnsafeBytes { bytes in
            for i in 0..<Int(input.frameLength) {
                let sample = Float(bytes.loadUnaligned(fromByteOffset: i * 2, as: Int16.self)) / 32768
                for ch in 0..<Int(source.channelCount) { input.floatChannelData![ch][i] = sample }
            }
        }
        let output = AVAudioPCMBuffer(pcmFormat: audio.format, frameCapacity: input.frameLength)!
        try! audio.microphoneConverter(from: source)!.convert(to: output, from: input)
        let captured = Data(bytes: output.int16ChannelData![0], count: Int(output.frameLength) * 2)
        precondition(captured == fixture, "Discrete microphone speech must survive conversion to mono")
        DispatchQueue.global().async {
            for part in [Data(count: 9600), captured, Data(count: 38400)] {
                for start in stride(from: 0, to: part.count, by: 640) {
                    let mic = part[start..<min(start + 640, part.count)]
                    var stereo = Data(count: mic.count * 2)
                    for i in stride(from: 0, to: mic.count, by: 2) {
                        stereo[2*i] = mic[start+i]; stereo[2*i+1] = mic[start+i+1]
                    }
                    do { try writer.write(contentsOf: stereo) }
                    catch { return } // Switching to Edit closes the synthetic input too.
                    Thread.sleep(forTimeInterval: 0.018)
                }
            }
        }
    }
    dictate("voice.pcm")
    wait("interrupt") { review.holding }
    precondition(editor.micLabel.stringValue == "Recording comment")
    let frozen = review.word
    precondition(review.line == 4 && !audio.player.isPlaying)
    wait("endpoint") { ends == 1 }
    precondition(starts == 1 && review.word == frozen && !audio.player.isPlaying)
    wait("submit and resume") { !review.holding && audio.player.isPlaying }
    precondition(!FileManager.default.fileExists(atPath: editor.spokenDraft.path))
    wait("highlight resumes") { review.word != frozen }
    wait("next passage") { review.line == 6 && audio.player.isPlaying }
    dictate("second.pcm")
    wait("second interruption") { starts == 2 && review.holding }
    precondition(review.anchor?.line == 6 && !audio.player.isPlaying)
    wait("second save and resume") { ends == 2 && !review.holding && audio.player.isPlaying }
    editor.togglePreview()
    precondition(audio.stopped && editor.review == nil && editor.reviewButton.isHidden)
    print("PASS spoken review: detected onset and endpoint, paused highlight, on-device transcription, shared comment save, resumed and stopped")

    // Simulate losing the reply after the server committed a second comment.
    // Reopening must offer a retry and must not duplicate that discussion.
    let pending = SpokenComment(requestID: UUID().uuidString, id: id, line: 4, version: 1, quote: "Second passage", text: "Keep this quote.")
    try! JSONEncoder().encode(pending).write(to: editor.spokenDraft, options: .atomic)
    var committed = false
    editor.backend.request(["--request-id", pending.requestID, "rpc"], body: try! pending.operation) { result in
        _ = try! result.get(); committed = true
    }
    wait("uncertain submission") { committed }
    let reopened = NativeArtifactEditor(launch: editor.session.launch, journalRoot: root, present: false)
    wait("reopen") { reopened.pendingSpoken != nil }
    precondition(reopened.previewing)
    wait("retry available") { reopened.reviewButton.isEnabled && reopened.reviewButton.title == "Retry comment" }
    reopened.playReview()
    wait("retry acknowledged") { reopened.pendingSpoken == nil }
    precondition(reopened.review == nil && !FileManager.default.fileExists(atPath: reopened.spokenDraft.path))
    print("PASS uncertain comment recovered and retried without reopening the microphone")

    // Playback can deliver its last sample between first voice and confirmed onset.
    // Reproduce both possible callback orders at that boundary.
    for candidateFirst in [true, false] {
        let last = (reopened.reader.string as NSString).range(of: "Final passage.")
        let ending = SpokenReview(reopened); reopened.review = ending
        ending.phrase = last; ending.word = last; ending.position = (reopened.reader.string as NSString).length
        if candidateFirst { ending.receive(.candidate) }
        ending.readNext()
        if !candidateFirst { ending.receive(.candidate) }
        ending.receive(.began)
        precondition(!ending.audio.stopped && ending.holding && ending.anchor?.line == 6, "A last-word interruption must retain the final source line")
        RunLoop.current.run(until: Date().addingTimeInterval(0.5))
        precondition(!ending.audio.stopped, "The end-of-document timer must not discard a confirmed comment")
        ending.resume()
        wait("finish after final comment") { reopened.review == nil }
    }
    let silent = SpokenReview(reopened); reopened.review = silent
    silent.phrase = (reopened.reader.string as NSString).range(of: "Final passage.")
    silent.position = (reopened.reader.string as NSString).length
    silent.readNext()
    wait("close microphone at silent ending") { reopened.review == nil }
    precondition(reopened.reviewButton.title == "Spoken comments" && reopened.micIcon.isHidden && reopened.micLabel.isHidden)
    let passage = (reopened.reader.string as NSString).range(of: "First passage.")
    reopened.reader.setSelectedRange(passage)
    reopened.window.orderFront(nil); reopened.window.contentView?.layoutSubtreeIfNeeded()
    reopened.commentsButton.performClick(nil)
    let panel = reopened.discussion!
    precondition(reopened.commentPopover.isShown && panel.quote == "First passage.")
    panel.input.string = "Please clarify the opening."; panel.controls()
    reopened.commentPopover.performClose(nil); reopened.showReviewComments()
    precondition(panel.input.string == "Please clarify the opening." && panel.quote == "First passage.")
    panel.send.performClick(nil)
    wait("typed selection saved") { panel.entries.contains { $0.body == "Please clarify the opening." } }
    let thread = panel.entries.first { $0.body == "Please clarify the opening." }!
    precondition(thread.quote == "First passage." && !thread.outdated)
    _ = panel.textView(panel.list, clickedOnLink: "reply:\(thread.id)", at: 0)
    panel.input.string = "Added an example."; panel.submit()
    wait("reply visible") { panel.entries.contains { $0.parent == thread.id && $0.body == "Added an example." } }
    _ = panel.textView(panel.list, clickedOnLink: "resolve:\(thread.id)", at: 0)
    wait("resolved") { panel.entries.contains { $0.id == thread.id && $0.resolved } }
    panel.input.string = "Whole document note."; panel.submit()
    wait("unanchored note") { panel.entries.contains { $0.quote == nil && $0.parent == nil && $0.body == "Whole document note." } }
    reopened.commentPopover.performClose(nil); reopened.window.orderOut(nil)
    reopened.reader.setSelectedRange(NSRange(location: 0, length: 0))
    let intro = SpokenReview(reopened)
    intro.phrase = SpokenReview.passage(in: reopened.reader.string as NSString, from: 0)!
    intro.word = intro.phrase
    intro.receive(.candidate)
    precondition(intro.anchor?.line == 1, "The source heading remains anchored to its Markdown line")
    intro.submit("Shorten the title.")
    wait("title comment saved") { !reopened.postingSpoken && reopened.pendingSpoken == nil }
    intro.stop()
    print("PASS spoken title comment, manual selection, reply, resolve, document comment and microphone states")
    print("PASS final-line interruption and silent completion")
}

func auditSpeechHelper() {
    guard let voice = ReaderVoice() else { preconditionFailure("Install Hey Talk before testing the shared speech helper") }
    defer { voice.stop() }
    for text in ["Hello there. This paragraph can now be read aloud.", "Your appointment is on November 5th at 9:15 p.m. Add one and a half teaspoons of salt."] {
        var done = false, chunks = 0, finishedAudio = false, audible = false
        let started = ProcessInfo.processInfo.systemUptime
        voice.generate(text, audio: { buffer, words, final in
            precondition(!done && !finishedAudio)
            guard let buffer else { preconditionFailure("Shared speech helper did not produce audio") }
            precondition(buffer.format.sampleRate == 24_000 && buffer.frameLength > 0)
            if chunks == 0 { precondition(!words.isEmpty); print("First speech block: " + String(Int((ProcessInfo.processInfo.systemUptime - started) * 1000)) + " ms") }
            audible = audible || (0..<Int(buffer.frameLength)).contains { abs(buffer.floatChannelData![0][$0]) > 0.01 }
            chunks += 1; finishedAudio = final
        }, timing: { _ in
            precondition(chunks > 1 && audible && finishedAudio, "Stream audio before alignment")
            done = true
        })
        let deadline = Date().addingTimeInterval(30)
        while !done && Date() < deadline { RunLoop.current.run(until: Date().addingTimeInterval(0.02)) }
        precondition(done, "Timed out waiting for the installed speech helper")
    }
    print("PASS conversation and reader use the installed shared Pocket TTS helper at 24 kHz")
}

// Opt-in acoustic check: no permission prompts, transcription, files, or posts.
func auditHeadphoneRoute() {
    guard AVCaptureDevice.authorizationStatus(for: .audio) == .authorized else {
        print("SKIP headphone route test: microphone permission required"); exit(77)
    }
    let audio = ReviewAudio()
    defer { audio.stop() }
    audio.conversation = true
    // Reproduce the discrete VoiceProcessingIO format left by the previous input.
    let layout = AVAudioChannelLayout(layoutTag: kAudioChannelLayoutTag_DiscreteInOrder | 9)!
    let previous = AVAudioFormat(standardFormatWithSampleRate: 48000, channelLayout: layout)
    audio.engine.connect(audio.engine.mainMixerNode, to: audio.engine.outputNode, format: previous)
    audio.engine.mainMixerNode.outputVolume = 0
    var ready = false
    try! audio.start(cli: ProcessInfo.processInfo.environment["HEY_BOSS_CLI_PATH"]!) { ready = true }
    guard audio.headphoneOutput else { print("SKIP headphone route test: select headphone output"); return }
    let deadline = Date().addingTimeInterval(5)
    while !ready && Date() < deadline { RunLoop.main.run(until: Date().addingTimeInterval(0.02)) }
    precondition(ready && !audio.engine.inputNode.isVoiceProcessingEnabled)
    let playback = audio.engine.mainMixerNode.outputFormat(forBus: 0)
    let hardware = audio.engine.outputNode.outputFormat(forBus: 0)
    precondition(playback.sampleRate == hardware.sampleRate && playback.channelCount == hardware.channelCount,
                 "Headphone playback retained the old voice-processing format: \(playback); hardware: \(hardware)")
    print("PASS headphone recovery replaces the old nine-channel format with \(hardware)")
}

func auditReviewEcho() {
    guard AVCaptureDevice.authorizationStatus(for: .audio) == .authorized else {
        print("SKIP physical echo test: this app does not have microphone permission."); exit(77)
    }
    let audio = ReviewAudio()
    let voice = ReaderVoice(); audio.readerVoice = voice
    let stimulus = Process(), fixture = ProcessInfo.processInfo.environment["HEY_BOSS_AUDIT_REVIEW_INTERRUPT"]
    var interruptions = 0, done = false, injected = false, paused = false
    audio.event = {
        guard case .began = $0 else { return }; interruptions += 1
        if stimulus.isRunning && audio.player.isPlaying { audio.pause(); paused = !audio.player.isPlaying; done = true }
    }
    audio.failed = { preconditionFailure($0) }
    var ready = 0
    try! audio.start(cli: ProcessInfo.processInfo.environment["HEY_BOSS_CLI_PATH"]!) { ready += 1 }
    let opening = Date().addingTimeInterval(5)
    while ready == 0 && Date() < opening { RunLoop.current.run(until: Date().addingTimeInterval(0.05)) }
    precondition(ready == 1)
    // A configuration notification alone is harmless. When Core Audio actually
    // stops the graph, input must return without starting a second session.
    NotificationCenter.default.post(name: .AVAudioEngineConfigurationChange, object: audio.engine)
    precondition(audio.engine.isRunning && !audio.stopped)
    audio.engine.stop()
    let reconnect = Date().addingTimeInterval(6)
    while !audio.engine.isRunning && Date() < reconnect { RunLoop.current.run(until: Date().addingTimeInterval(0.05)) }
    precondition(audio.engine.isRunning && ready == 1, "Reconnect audio without reopening the chat")
    audio.speak("This is a speaker echo check. The reader should continue when only its own voice is audible.", highlight: { _ in
        guard let fixture, !injected, audio.player.isPlaying else { return }; injected = true
        // A separate player is audible at the mic but absent from the narrator's echo reference.
        stimulus.executableURL = URL(fileURLWithPath: "/usr/bin/afplay"); stimulus.arguments = [fixture]
        try! stimulus.run()
    }, finished: { done = true })
    let deadline = Date().addingTimeInterval(20)
    while !done && Date() < deadline { RunLoop.current.run(until: Date().addingTimeInterval(0.05)) }
    RunLoop.current.run(until: Date().addingTimeInterval(1))
    precondition(audio.readerVoice === voice)
    print("Physical playback voice: " + (voice == nil ? "macOS" : "shared local helper"))
    audio.stop()
    if stimulus.isRunning { stimulus.terminate() }
    precondition(done && (fixture == nil ? interruptions == 0 : paused && interruptions == 1), "Playback finished: \(done); detected interruptions: \(interruptions)")
    print(fixture == nil ? "PASS physical playback did not trigger the microphone detector" : "PASS separate speech through the physical microphone paused active narration")
}

#if canImport(FoundationModels)
import FoundationModels
@available(macOS 26, *)
@MainActor func auditPillEscape(_ root: String) async {
    let chat = VoiceConversation(cli: "/usr/bin/false", saveURL: URL(fileURLWithPath: root).appendingPathComponent("current.json"))
    func escapeAvailable() -> Bool {
        var probe: EventHotKeyRef?
        let status = RegisterEventHotKey(UInt32(kVK_Escape), 0, EventHotKeyID(signature: 0x54455354, id: 1), GetApplicationEventTarget(), UInt32(kEventHotKeyExclusive), &probe)
        if let probe { UnregisterEventHotKey(probe) }
        return status == noErr
    }
    precondition(escapeAvailable(), "Escape must be free before the pill test")
    let mic = ReviewAudio()
    chat.connect(mic); chat.receive(.began); chat.receive(.pcm(Data(count: 640)))
    precondition(chat.phase == .recording && !chat.window.isVisible && !chat.window.isKeyWindow)
    precondition(!escapeAvailable(), "The pill must capture Escape while recording")
    // Deliver the Carbon event registered by GlobalShortcut inside this process.
    // Registration above still proves Escape is reserved; no system-wide key injection is needed.
    var event: EventRef?
    precondition(CreateEvent(nil, OSType(kEventClassKeyboard), UInt32(kEventHotKeyPressed), GetCurrentEventTime(), 0, &event) == noErr)
    var identity = EventHotKeyID(signature: 0x48424345, id: 1)
    precondition(SetEventParameter(event!, EventParamName(kEventParamDirectObject), EventParamType(typeEventHotKeyID), MemoryLayout<EventHotKeyID>.size, &identity) == noErr)
    precondition(SendEventToEventTarget(event!, GetApplicationEventTarget()) == noErr)
    ReleaseEvent(event!)
    for _ in 0..<100 where chat.phase != .idle { try? await Task.sleep(for: .milliseconds(20)) }
    chat.receive(.ended)
    precondition(chat.phase == .idle && mic.stopped && chat.audio == nil && chat.recording == nil && chat.rows.isEmpty)
    precondition(!chat.window.isVisible && escapeAvailable(), "Stop must release Escape without opening the transcript")
    precondition(chat.selectDirectory(nil, capture: .init(source: "Test Editor", text: "Previous context")))
    chat.respond("Previous question")
    let handoff = chat.pauseSession()!
    precondition(escapeAvailable() && chat.resumeSession(handoff) && !escapeAvailable())
    let previous = ReviewAudio(); chat.connect(previous)
    chat.startFromPill()
    precondition(previous.stopped && chat.rows.isEmpty && chat.contextChip.isHidden && !chat.window.isVisible)
    precondition(chat.historyList.numberOfRows == 1)
    chat.stop("Voice off")
    print("PASS: Escape discarded the hidden recording; New Chat cleared context and kept history")
}

@available(macOS 26, *)
func auditEndedPhoneSession(_ path: String) throws {
    let root = URL(fileURLWithPath:path), saveURL = root.appendingPathComponent("current.json")
    let chat = VoiceConversation(cli:"/usr/bin/false", saveURL:saveURL)
    let sessions = VoiceConversation.Sessions(chat), ended = UUID(), missingChat = UUID()
    func request(_ action: String, _ session: UUID, chat: UUID? = nil) throws -> PhoneRequest {
        var fields = ["action":action, "session":session.uuidString]
        fields["chat"] = chat?.uuidString
        return try JSONDecoder().decode(PhoneRequest.self, from:JSONSerialization.data(withJSONObject:fields))
    }
    // A stop can beat its start, even before the requested chat reaches the Mac.
    _ = try sessions.phone(request("stop", ended, chat:missingChat))
    let rejected = try sessions.phone(request("start", ended, chat:missingChat))
    precondition(rejected["ended"] as? Bool == true && chat.audio == nil)
    _ = try sessions.phone(request("stop", ended))
    let stored = try JSONSerialization.jsonObject(with:Data(contentsOf:saveURL)) as! [String:Any]
    precondition((stored["endedPhoneSessions"] as? [String]) == [ended.uuidString])
    let restored = VoiceConversation(cli:chat.cli, saveURL:saveURL)
    let relaunched = VoiceConversation.Sessions(restored)
    let afterRestart = try relaunched.phone(request("start", ended, chat:missingChat))
    precondition(afterRestart["ended"] as? Bool == true && restored.audio == nil,
                 "A delayed Start must not resurrect an ended session after daemon restart")
    let direct = try restored.phone(request("start", ended))
    precondition(direct["ended"] as? Bool == true)

    let next = UUID(), audio = ReviewAudio()
    audio.phoneSession = next; restored.audio = audio
    restored.state(.listening,"Listening")
    let state = try restored.phone(JSONDecoder().decode(PhoneRequest.self, from:Data(#"{"action":"state"}"#.utf8)))
    let chatID = UUID(uuidString:state["chat"] as! String)!
    _ = try relaunched.phone(request("stop", ended))
    precondition(restored.audio === audio && !audio.stopped, "An old stop must leave a newer session alone")
    audio.phoneSession = nil
    _ = try relaunched.phone(request("stop", ended, chat:missingChat))
    precondition(restored.audio === audio && !audio.stopped && restored.phase == .listening,
                 "A stale stop must acknowledge while leaving replacement desktop voice alone")
    audio.phoneSession = next
    let accepted = try relaunched.phone(request("start", next, chat:chatID))
    precondition(accepted["inputAcknowledged"] as? Bool == true)
    _ = try relaunched.phone(request("stop", next, chat:chatID))
    precondition(audio.stopped && restored.audio == nil)
    let stoppedAgain = try relaunched.phone(request("start", next, chat:chatID))
    precondition(stoppedAgain["ended"] as? Bool == true)

    let failedURL = root.appending(path:"failed/current.json")
    let failed = VoiceConversation(cli:chat.cli, saveURL:failedURL), unsaved = UUID()
    try FileManager.default.createDirectory(at:failedURL, withIntermediateDirectories:true)
    do {
        _ = try failed.phone(request("stop", unsaved))
        preconditionFailure("Stop must not acknowledge a failed durable write")
    } catch { }
    let held = try failed.phone(request("start", unsaved))
    precondition(held["ended"] as? Bool == true)
    try FileManager.default.removeItem(at:failedURL)
    _ = try failed.phone(request("stop", unsaved))
    let recovered = VoiceConversation(cli:chat.cli, saveURL:failedURL)
    let retried = try recovered.phone(request("start", unsaved))
    precondition(retried["ended"] as? Bool == true)
    print("PASS stop-before-start survives restart, rejects late starts, isolates newer sessions, and retries failed durable writes")
}

@available(macOS 26, *)
func auditMutedInterruption(_ path: String) throws {
    let root = URL(fileURLWithPath: path)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    let detector = root.appendingPathComponent("detector")
    try Data("#!/bin/sh\nexec /bin/cat >/dev/null\n".utf8).write(to: detector)
    try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: detector.path)
    let chat = VoiceConversation(cli: detector.path, saveURL: root.appendingPathComponent("current.json"))
    let audio = ReviewAudio(), session = UUID()
    audio.phoneSession = session
    _ = try audio.listen(cli: detector.path)
    chat.audio = audio // Synthetic detector and PCM only; no microphone, speech model or agent.
    defer { chat.stop("Finished") }
    func exchange() throws -> [String: Any] {
        try audio.exchange(JSONDecoder().decode(PhoneRequest.self, from: Data("{\"action\":\"exchange\",\"session\":\"\(session)\"}".utf8)))
    }
    let format = AVAudioFormat(standardFormatWithSampleRate: 24000, channels: 1)!
    let pcm = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 1200)!
    pcm.frameLength = 1200
    pcm.floatChannelData![0].update(repeating: 0.25, count: 1200)
    audio.auditPhonePlayback(pcm)
    chat.state(.thinking, "Thinking…")
    chat.receive(.began)
    let opening = Data(repeating: 17, count: 640)
    chat.receive(.pcm(opening))
    precondition(chat.phase == .recording && chat.recording == opening)
    precondition(chat.voiceStatus["microphone"] as? Bool == true && chat.voiceStatus["processing"] as? Bool == true,
                 "Recording an interruption must preserve both Duet activity signals")
    chat.window.setContentSize(NSSize(width: 410, height: 600)); chat.window.orderFront(nil)
    for appearance in [NSAppearance.Name.aqua, .darkAqua] {
        chat.window.appearance = NSAppearance(named: appearance)
        chat.window.contentView!.layoutSubtreeIfNeeded()
        var captured = false
        Task { @MainActor in
            try! await Task.sleep(for: .milliseconds(250))
            precondition(chat.meter.bounds.width == 146, "Duet needs room for both activity indicators")
            let windows = try! await SCShareableContent.currentProcess.windows
            let filter = SCContentFilter(desktopIndependentWindow: windows.first { $0.windowID == UInt32(chat.window.windowNumber) }!)
            let config = SCStreamConfiguration(); config.showsCursor = false; config.ignoreShadowsSingleWindow = true
            config.width = Int(chat.window.frame.width); config.height = Int(chat.window.frame.height)
            let image = try! await SCScreenshotManager.captureImage(contentFilter: filter, configuration: config)
            try! NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:])!.write(to: root.appendingPathComponent("duet-\(appearance.rawValue).png"))
            captured = true
        }
        while !captured { RunLoop.main.run(until: Date().addingTimeInterval(0.02)) }
    }
    chat.window.orderOut(nil)
    let held = try exchange()
    precondition(held["paused"] as? Bool == true)
    chat.setListeningPaused(true)
    precondition(audio.inputMuted && chat.recording == nil && chat.phase == .thinking,
                 "Mute must leave the held reply free to continue without sending the interruption")
    precondition(chat.voiceStatus["microphone"] as? Bool == false && chat.voiceStatus["processing"] as? Bool == true,
                 "Muting the microphone must not hide thinking")
    let resumed = try exchange()
    precondition(resumed["paused"] as? Bool == false && (resumed["pcm"] as? String)?.isEmpty == false,
                 "Reply PCM must still reach the muted phone")
    chat.setListeningPaused(true)
    chat.receive(.pcm(opening)); chat.receive(.ended)
    precondition(audio.inputMuted && chat.recording == nil && chat.rows.isEmpty)
    chat.toggleMute()
    precondition(!audio.inputMuted)
    chat.receive(.began); chat.receive(.pcm(opening))
    precondition(chat.recording == opening, "Unmuting must allow a fresh interruption")
    chat.setListeningPaused(true)
    chat.state(.listening, "Listening"); chat.setListeningPaused(false)
    chat.receive(.began); chat.receive(.pcm(opening))
    chat.setListeningPaused(true)
    precondition(chat.phase == .recording && chat.recording == opening && audio.inputMuted,
                 "Ordinary unfinished dictation retains its existing pause behavior")
    chat.setListeningPaused(false); chat.receive(.pcm(opening))
    precondition(chat.recording == opening + opening)
    let state = try chat.phone(JSONDecoder().decode(PhoneRequest.self, from:Data(#"{"action":"state"}"#.utf8)))
    func mute(_ value: Bool?) throws {
        var fields: [String: Any] = ["action":"mute", "chat":state["chat"]!, "session":session.uuidString]
        fields["muted"] = value
        let response = try chat.phone(JSONDecoder().decode(PhoneRequest.self, from: JSONSerialization.data(withJSONObject: fields)))
        precondition(response["muted"] as? Bool == audio.inputMuted)
    }
    try mute(true); try mute(true)
    precondition(audio.inputMuted, "Retrying an explicit mute must never unmute capture")
    try mute(false); try mute(false)
    precondition(!audio.inputMuted, "Retrying an explicit unmute must keep capture enabled")
    try mute(nil)
    precondition(audio.inputMuted, "Existing clients retain the toggle protocol")

    try mute(false)
    chat.state(.thinking, "Thinking…")
    chat.event(["Approval":["id":"synthetic-approval", "payload":["params":["command":"synthetic audit"]]]])
    let approval = chat.approvalSheet
    precondition(approval != nil)
    audio.auditPhonePlayback(pcm)
    chat.receive(.began); chat.receive(.pcm(opening))
    precondition(chat.phase == .recording && chat.recording == opening && (try! exchange())["paused"] as? Bool == true)
    try mute(true); try mute(true)
    precondition(audio.inputMuted && chat.recording == nil && chat.phase == .thinking,
                 "An approval must not reject microphone mute or strand the interrupted reply")
    let approvedMute = try chat.phone(JSONDecoder().decode(PhoneRequest.self, from:Data(#"{"action":"state"}"#.utf8)))
    precondition(approvedMute["muted"] as? Bool == true && approvedMute["canPause"] as? Bool == false,
                 "Refreshing while approval blocks playback controls must retain microphone mute")
    precondition((approvedMute["approval"] as? [String:Any])?["id"] as? String == "synthetic-approval")
    let approvalReply = try exchange()
    precondition(approvalReply["paused"] as? Bool == false && (approvalReply["pcm"] as? String)?.isEmpty == false)
    chat.receive(.began); chat.receive(.pcm(opening)); chat.receive(.ended)
    precondition(chat.recording == nil && chat.approvalSheet === approval)
    chat.state(.listening, "Listening")
    try mute(false); try mute(false)
    chat.receive(.began); chat.receive(.pcm(opening))
    try mute(true)
    precondition(audio.inputMuted && chat.phase == .recording && chat.recording == opening && chat.voiceStatus["listeningPaused"] as? Bool == true,
                 "Approval-visible mute must preserve ordinary unfinished dictation")
    try mute(false); chat.receive(.pcm(opening))
    precondition(!audio.inputMuted && chat.recording == opening + opening && chat.approvalSheet === approval)
    print("PASS mute remains independent of approval, releases held reply PCM, survives refresh/replay, and preserves paused dictation")
}

@available(macOS 26, *)
func auditDictationHandoff(_ root: String) {
    let url = URL(fileURLWithPath: root).appendingPathComponent("current.json")
    try! FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
    try! Data(#"{"messages":[{"text":"Keep this message","speaker":"You"}]}"#.utf8).write(to: url)
    let chat = VoiceConversation(cli: "/usr/bin/false", saveURL: url)
    precondition(chat.meter.keyEquivalent.isEmpty, "The transcript must not intercept the dictation shortcut")
    let audio = ReviewAudio()
    audio.engine.attach(audio.player)
    audio.engine.connect(audio.player, to: audio.engine.mainMixerNode, format: nil)
    audio.engine.mainMixerNode.outputVolume = 0
    try! audio.engine.start() // Output only; never attach the live microphone.
    chat.connect(audio)
    precondition(chat.beginSession())
    precondition(chat.muteMic.accessibilityLabel() == "Pause listening")
    chat.muteMic.performClick(nil)
    chat.receive(.began); chat.receive(.pcm(Data(count: 640))); chat.receive(.ended)
    precondition(chat.recording == nil && chat.phase == .listening && chat.voiceStatus["listeningPaused"] as? Bool == true)
    precondition(chat.muteMic.accessibilityLabel() == "Resume listening")
    precondition([Int16(731)].withUnsafeBufferPointer { audio.microphoneFrame($0)[0] } == 0)
    chat.muteMic.performClick(nil)
    let opening = Data(repeating: 17, count: 640)
    chat.receive(.began); chat.receive(.pcm(opening))
    chat.setListeningPaused(true); chat.setListeningPaused(true)
    chat.receive(.pcm(Data(count: 640))); chat.receive(.ended)
    precondition(chat.recording == opening && chat.phase == .recording)
    chat.setListeningPaused(false); chat.setListeningPaused(false)
    chat.receive(.began); chat.receive(.pcm(opening))
    precondition(chat.recording == opening + opening && chat.voiceStatus["listeningPaused"] as? Bool == false)
    // In the cross-process test, Hey Talk drives these same transitions
    // through its request transport. Standalone runs exercise the core directly.
    let peer = ProcessInfo.processInfo.environment["HEY_BOSS_HANDOFF_PEER"] != nil
    func request(_ command: String) -> Request {
        let value = try! JSONDecoder().decode(Request.self, from: Data(readLine()!.utf8))
        precondition(value.command == command)
        return value
    }
    func send(_ value: [String: Any]) {
        var data = try! JSONSerialization.data(withJSONObject: value); data.append(10)
        FileHandle.standardOutput.write(data)
    }
    var before = -1
    func pause() -> UUID {
        let incoming = peer ? request("conversation_pause") : nil
        before = frame()
        if let incoming {
            let reply = chat.handleSessionRequest(incoming); send(reply)
            return UUID(uuidString: reply["pause_id"] as! String)!
        }
        return chat.pauseSession()!
    }
    func resume(_ id: UUID) -> Bool {
        if peer {
            let incoming = request("conversation_resume")
            precondition(incoming.pause_id == id)
            let reply = chat.handleSessionRequest(incoming); send(reply)
            return reply["status"] as? String == "ok"
        }
        return chat.resumeSession(id)
    }
    chat.receive(.began); chat.receive(.pcm(Data(count: 640)))
    let listen = pause()
    chat.receive(.ended); chat.receive(.began); chat.receive(.pcm(Data(count: 640)))
    precondition(chat.audio === audio && chat.recording == nil && !audio.engine.isRunning)
    precondition(!chat.resumeSession(UUID()) && chat.phase == .listening)
    precondition(resume(listen) && chat.phase == .listening && audio.engine.isRunning)
    precondition(chat.conversationHistory == [["role": "user", "content": "Keep this message"]])
    chat.state(.thinking, "Thinking")
    if !peer { chat.setPlaybackPaused(true) }
    chat.event(["Message": ["text": "Start reading this sentence. Continue with several more words so we can check the middle of the passage."]])
    func frame() -> Int { audio.playbackFrame }
    if !peer {
        RunLoop.main.run(until: Date().addingTimeInterval(0.35))
        precondition(chat.phase == .thinking && !audio.player.isPlaying && chat.voiceStatus["playbackPaused"] as? Bool == true)
        chat.setPlaybackPaused(false)
    }
    let deadline = Date().addingTimeInterval(20)
    while frame() < 5000 && Date() < deadline { RunLoop.main.run(until: Date().addingTimeInterval(0.01)) }
    precondition(frame() >= 5000 && chat.phase == .speaking)
    let history = chat.rows.map(\.stringValue)
    if !peer {
        precondition(chat.voiceStatus["playbackPaused"] as? Bool == false)
        chat.setPlaybackPaused(true); chat.setPlaybackPaused(true)
        let pausedFrame = frame()
        chat.receive(.began); chat.receive(.pcm(Data(count: 640))); chat.receive(.ended)
        RunLoop.main.run(until: Date().addingTimeInterval(0.35))
        precondition(frame() == pausedFrame && !audio.player.isPlaying && chat.phase == .speaking && chat.recording == nil, "Paused frame=\(pausedFrame), now=\(frame()), playing=\(audio.player.isPlaying), phase=\(chat.phase), recording=\(chat.recording != nil)")
        precondition(chat.voiceStatus["playbackPaused"] as? Bool == true && chat.voiceStatus["message"] as? String == "Paused")
        chat.setPlaybackPaused(false); chat.setPlaybackPaused(false)
        let resumed = Date().addingTimeInterval(0.08)
        while frame() <= pausedFrame && Date() < resumed { RunLoop.main.run(until: Date().addingTimeInterval(0.005)) }
        precondition(frame() > pausedFrame && frame() - pausedFrame < 4096, "Reply must resume at its paused playback cursor")
        precondition(chat.rows.map(\.stringValue) == history && chat.voiceStatus["playbackPaused"] as? Bool == false)
    }
    let speech = pause()
    precondition(!audio.engine.isRunning && !audio.player.isPlaying && speech != listen)
    let parked = frame()
    audio.engine.reset() // Dictation may change routes and invalidate the native player timeline.
    RunLoop.main.run(until: Date().addingTimeInterval(0.35))
    precondition(frame() == parked && !chat.resumeSession(listen) && resume(speech))
    let until = Date().addingTimeInterval(0.08)
    while frame() <= before && Date() < until { RunLoop.main.run(until: Date().addingTimeInterval(0.005)) }
    precondition(audio.player.isPlaying && chat.phase == .speaking && frame() > before && frame() - before < 4096, "Playback cursor before=\(before) after=\(frame())")
    precondition(chat.rows.map(\.stringValue) == history && !chat.resumeSession(speech))
    chat.stop("Done")
    print("PASS: same chat resumed listening and mid-passage playback at frame \(before); stale resumes and paused input ignored")
}

@available(macOS 26, *)
func auditChatSwitching(_ path: String) throws {
    let root = URL(fileURLWithPath: path), index = root.appendingPathComponent("current.json")
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    let ids = (0..<65).map { _ in UUID() }
    let chats: [[String: Any]] = ids.enumerated().map { i, id in
        ["id": id.uuidString, "title": "Conversation \(i)", "workspace": "GPT-6.2 Sol", "updated": 0]
    }
    try JSONSerialization.data(withJSONObject: ["selected": ids[0].uuidString, "chats": chats]).write(to: index)
    let messages = (0..<60).map { i in ["speaker": i % 2 == 0 ? "You" : "Hey Boss", "text": "Message \(i)\n\n" + String(repeating: "A paragraph of conversation history. ", count: 16)] }
    for id in ids {
        try JSONSerialization.data(withJSONObject: ["messages": messages]).write(to: root.appendingPathComponent(id.uuidString + ".json"))
    }
    let openStart = CFAbsoluteTimeGetCurrent()
    let first = VoiceConversation(cli: "/usr/bin/false", saveURL: index)
    let sessions = VoiceConversation.Sessions(first)
    first.window.makeKeyAndOrderFront(nil)
    first.window.setContentSize(NSSize(width: 960, height: 610))
    let split = first.window.contentViewController as! NSSplitViewController
    split.splitView.setPosition(280, ofDividerAt: 0)
    first.window.contentView?.layoutSubtreeIfNeeded()
    print("Initial open and layout: \((CFAbsoluteTimeGetCurrent() - openStart) * 1000) ms")
    func descendants(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap(descendants) }
    let next = descendants(split.view).compactMap { $0 as? NSButton }.first { $0.toolTip == "Older chats" }!
    next.performClick(nil)
    let sidebar = first.historyList.enclosingScrollView!
    sidebar.contentView.scroll(to: NSPoint(x: 0, y: 350))
    let position = sidebar.contentView.bounds.origin
    let width = split.splitViewItems[0].viewController.view.frame.width
    first.scroll.contentView.scroll(to: NSPoint(x: 0, y: 200))
    let transcriptPosition = first.scroll.contentView.bounds.origin
    first.input.stringValue = "Draft stays with the first chat"
    let row = first.rows.first!
    let window = first.window, history = first.historyList, toolbar = first.window.toolbar
    let frame = window.frame, windowNumber = window.windowNumber
    window.makeFirstResponder(history)
    let sidebarRow = history.view(atColumn: 0, row: 10, makeIfNecessary: true)
    func verifyWindow(_ chat: VoiceConversation, selectedRow: Int) {
        precondition(chat.window === window && chat.window.windowNumber == windowNumber && window.isVisible,
                     "Switching must keep the same visible window, including cold and evicted chats")
        precondition(window.frame == frame && window.toolbar === toolbar && window.contentViewController === split)
        precondition(chat.historyList === history && history.enclosingScrollView === sidebar,
                     "The sidebar must remain the same view, not a rebuilt copy with a restored offset")
        precondition(history.view(atColumn: 0, row: 10, makeIfNecessary: true) === sidebarRow)
        precondition(window.firstResponder === history, "Sidebar keyboard focus must survive switching")
        precondition(history.numberOfRows == 30 && history.selectedRow == selectedRow)
        precondition(abs(sidebar.contentView.bounds.minY - position.y) < 1)
        precondition(abs(split.splitViewItems[0].viewController.view.frame.width - width) < 1)
    }
    let coldStart = CFAbsoluteTimeGetCurrent()
    let second = try sessions.select(ids[34])
    print("Cold switch: \((CFAbsoluteTimeGetCurrent() - coldStart) * 1000) ms")
    verifyWindow(second, selectedRow: 4)
    RunLoop.main.run(until: Date().addingTimeInterval(0.1))
    let start = CFAbsoluteTimeGetCurrent()
    let returned = try sessions.select(ids[0])
    print("Return switch: \((CFAbsoluteTimeGetCurrent() - start) * 1000) ms")
    print("Reuse: \(returned === first), row: \(returned.rows.first === row), transcript: \(returned.scroll.contentView.bounds.origin) expected \(transcriptPosition)")
    precondition(returned === first && returned.rows.first === row, "Returning to a chat must reuse its rendered transcript")
    precondition(returned.input.stringValue == "Draft stays with the first chat")
    precondition(abs(returned.scroll.contentView.bounds.minY - transcriptPosition.y) < 1, "Transcript scroll must survive switching")
    verifyWindow(returned, selectedRow: -1)
    var times: [Double] = []
    for i in 0..<20 {
        let start = CFAbsoluteTimeGetCurrent()
        let chat = try sessions.select(ids[i % 2 == 0 ? 34 : 0])
        precondition(chat === (i % 2 == 0 ? second : first), "Idle chats must retain their rendered views")
        times.append((CFAbsoluteTimeGetCurrent() - start) * 1000)
        verifyWindow(chat, selectedRow: i % 2 == 0 ? 4 : -1)
    }
    print("PASS cached chat switching: max \(times.max()!) ms, mean \(times.reduce(0, +) / Double(times.count)) ms; transcript identity, drafts, sidebar page, width and scroll")
    precondition(times.max()! < 100, "Cached switching must finish within 100 ms")
    for i in 1...12 { _ = try sessions.select(ids[i]) }
    RunLoop.main.run(until: Date().addingTimeInterval(0.1))
    let reopened = try sessions.select(ids[34])
    precondition(reopened !== second, "Old idle views must be evicted from the bounded cache")
    verifyWindow(reopened, selectedRow: 4)
    history.selectRowIndexes(IndexSet(integer: 5), byExtendingSelection: false)
    let clicked = sessions.current
    precondition(clicked !== reopened && clicked.window.title == "Conversation 35")
    precondition(reopened.window.title == "Conversation 34", "Background sessions must keep their own titles")
    verifyWindow(clicked, selectedRow: 5)
    let longMessages = (0..<2000).map { i in ["speaker": i % 2 == 0 ? "You" : "Hey Boss", "text": "Message \(i)\n\n" + String(repeating: "A paragraph of conversation history. ", count: 16)] }
    try JSONSerialization.data(withJSONObject: ["messages": longMessages]).write(to: root.appendingPathComponent(ids[64].uuidString + ".json"))
    let longStart = CFAbsoluteTimeGetCurrent()
    let longChat = try sessions.select(ids[64])
    print("Cold switch, 2,000 messages: \((CFAbsoluteTimeGetCurrent() - longStart) * 1000) ms")
    precondition(longChat.rows.count == 8 && longChat.conversationHistory.count == 2000)
    let older = longChat.turns.arrangedSubviews.first as! NSButton
    let earlierStart = CFAbsoluteTimeGetCurrent()
    older.performClick(nil)
    print("Load 30 earlier messages: \((CFAbsoluteTimeGetCurrent() - earlierStart) * 1000) ms")
    precondition(longChat.rows.count == 38)
    let pageButton = descendants(longChat.window.contentView!).compactMap { $0 as? NSButton }.first { $0.toolTip == "Older chats" }!
    let pageStart = CFAbsoluteTimeGetCurrent()
    pageButton.performClick(nil)
    longChat.window.contentView?.layoutSubtreeIfNeeded()
    print("Sidebar page and layout: \((CFAbsoluteTimeGetCurrent() - pageStart) * 1000) ms")
    if let output = ProcessInfo.processInfo.environment["HEY_BOSS_AUDIT_SNAPSHOT_DIR"] {
        var captured = false
        Task { @MainActor in
            let windows = try! await SCShareableContent.currentProcess.windows
            let filter = SCContentFilter(desktopIndependentWindow: windows.first { $0.windowID == UInt32(longChat.window.windowNumber) }!)
            let config = SCStreamConfiguration(); config.showsCursor = false; config.ignoreShadowsSingleWindow = true
            config.width = Int(longChat.window.frame.width); config.height = Int(longChat.window.frame.height)
            let image = try! await SCScreenshotManager.captureImage(contentFilter: filter, configuration: config)
            try! NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: output + "/switching.png"))
            captured = true
        }
        while !captured { RunLoop.main.run(until: Date().addingTimeInterval(0.01)) }
    }
    precondition(sessions.prepareForRollout(), "Cached idle chats must not block upgrades")
    for window in NSApp.windows where window.isVisible { window.orderOut(nil) }
}

@available(macOS 26, *)
func auditConversationSessions(_ path: String) throws {
    let root = URL(fileURLWithPath: path)
    let first = VoiceConversation(cli: root.appendingPathComponent("missing-cli").path, saveURL: root.appendingPathComponent("current.json"))
    let sessions = VoiceConversation.Sessions(first)
    defer { for chat in sessions.active { chat.stop("Audit finished") } }
    func id(_ chat: VoiceConversation) throws -> UUID {
        let request = try JSONDecoder().decode(PhoneRequest.self, from: Data(#"{"action":"state"}"#.utf8))
        return UUID(uuidString: try chat.phone(request)["chat"] as! String)!
    }
    func call(_ command: String, _ id: UUID? = nil) throws -> [String: Any] {
        var body: [String: Any] = ["command":command, "sync":false]
        body["chat_id"] = id?.uuidString
        let request = try JSONDecoder().decode(Request.self, from: JSONSerialization.data(withJSONObject: body))
        var pair = [Int32](repeating: 0, count: 2)
        precondition(socketpair(AF_UNIX, SOCK_STREAM, 0, &pair) == 0)
        let client = FileHandle(fileDescriptor: pair[0], closeOnDealloc: true)
        sessions.current.handleChat(request, Reply(pair[1]))
        return try JSONSerialization.jsonObject(with: client.readToEnd()!) as! [String: Any]
    }
    func listed() throws -> Set<String> {
        Set((try call("chat_sessions")["sessions"] as! [[String: Any]]).map { $0["id"] as! String })
    }
    let firstID = try id(first)
    first.input.stringValue = "Keep this draft"
    precondition(first.beginSession()); first.state(.thinking, "Thinking…")
    let second = try sessions.select(nil), secondID = try id(second)
    precondition(second.beginSession()); second.state(.thinking, "Thinking…")
    let idle = try sessions.select(nil)
    precondition(idle.phase == .idle && sessions.active.count == 2)
    precondition(try! listed() == Set([firstID.uuidString, secondID.uuidString]), "Inspect all sessions even when the selected chat is idle")
    let upgrade = try FileHandle(forUpdating: root.appendingPathComponent("upgrade.lock"))
    defer { try? upgrade.close() }
    precondition(flock(upgrade.fileDescriptor, LOCK_EX | LOCK_NB) == -1)
    precondition(try! call("chat_stop", firstID)["status"] as? String == "ok")
    precondition(first.phase == .idle && second.phase == .thinking && first.input.stringValue == "Keep this draft")
    precondition(try! listed() == Set([secondID.uuidString]))
    precondition(flock(upgrade.fileDescriptor, LOCK_EX | LOCK_NB) == -1, "A different live session still protects its work")
    precondition(try! call("chat_stop", UUID())["status"] as? String == "error")
    precondition(try! call("chat_stop", secondID)["status"] as? String == "ok")
    precondition(try! listed().isEmpty)
    precondition(flock(upgrade.fileDescriptor, LOCK_EX | LOCK_NB) == 0)
    flock(upgrade.fileDescriptor, LOCK_UN)
    let source = try sessions.select(nil)
    precondition(source.beginSession()); source.connect(ReviewAudio())
    do { try sessions.select(firstID); preconditionFailure("Missing detector must reject the handoff") }
    catch { precondition(sessions.current === source) }
    precondition(try! listed().isEmpty, "Failed handoff must release both the ended session and the idle target's lock")
    precondition(flock(upgrade.fileDescriptor, LOCK_EX | LOCK_NB) == 0)
    print("PASS all-session inspection, targeted cleanup, draft preservation, independent upgrade locks and failed handoff cleanup")
}

func auditAttachmentReplySize() throws {
    let contents = Data(repeating: 255, count: 5 * 1024 * 1024)
    for streaming in [false, true] {
        var peers: [Int32] = [0, 0]
        precondition(socketpair(AF_UNIX, SOCK_STREAM, 0, &peers) == 0)
        let reader = FileHandle(fileDescriptor: peers[0], closeOnDealloc: true)
        defer { try? reader.close() }
        let reply = Reply(peers[1])
        let payload: [String: Any] = ["status": "ok", "data": contents.base64EncodedString()]
        if streaming { reply.event(payload, final: true) } else { reply.send(payload) }
        let bytes = reader.readDataToEndOfFile()
        precondition(bytes.count < 8 * 1024 * 1024, "A maximum-size attachment reply must fit the native tunnel limit.")
        let response = try JSONSerialization.jsonObject(with: bytes) as! [String: Any]
        precondition(Data(base64Encoded: response["data"] as! String) == contents)
    }
    print("PASS maximum attachment replies fit the tunnel limit without changing their contents")
}

@available(macOS 26, *)
func auditAttachments(_ path: String) throws {
    try auditAttachmentReplySize()
    let root = URL(fileURLWithPath:path), index = root.appendingPathComponent("current.json")
    var chat = VoiceConversation(cli:"/usr/bin/false",saveURL:index)
    func call(_ action:String, _ fields:[String:Any] = [:]) throws -> [String:Any] {
        try chat.phone(JSONDecoder().decode(PhoneRequest.self,from:JSONSerialization.data(withJSONObject:fields.merging(["action":action]) { _,n in n })))
    }
    let target = try call("state")["chat"] as! String, id = UUID().uuidString
    let bytes = Data("attachment contents".utf8)
    let file:[String:Any] = ["id":id,"name":"notes.txt","type":"text/plain","size":bytes.count]
    let upload:[String:Any] = ["chat":target,"file":file,"data":bytes.base64EncodedString()]
    _ = try call("upload",upload); _ = try call("upload",upload)
    var bad = upload; bad["data"] = Data(repeating:65,count:bytes.count).base64EncodedString()
    precondition((try? call("upload",bad)) == nil)
    for name in ["../escape", ".", "..", "bad\nname"] {
        var invalid = file; invalid["id"] = UUID().uuidString; invalid["name"] = name
        precondition((try? call("upload",["chat":target,"file":invalid,"data":bytes.base64EncodedString()])) == nil)
    }
    var oversized = file; oversized["size"] = 5 * 1024 * 1024 + 1
    precondition((try? call("upload",["chat":target,"file":oversized,"data":bytes.base64EncodedString()])) == nil)
    precondition((try? call("send",["chat":target,"text":"","files":[id,id]])) == nil)
    precondition((try? call("send",["chat":target,"text":"","files":[UUID().uuidString]])) == nil)
    let sessions = VoiceConversation.Sessions(chat)
    precondition(sessions.active.isEmpty, "Upload and failed validation must release idle locks")
    let other = try sessions.phone(JSONDecoder().decode(PhoneRequest.self,from:Data(#"{"action":"new"}"#.utf8)))["chat"] as! String
    precondition((try? call("send",["chat":other,"text":"","files":[id]])) == nil, "Files cannot cross conversations")
    let wire = Pipe(); chat.process = Process(); chat.writer = wire.fileHandleForWriting
    let message = UUID().uuidString, payload:[String:Any] = ["chat":target,"text":"","files":[id],"message":message]
    _ = try call("send",payload); _ = try call("send",payload)
    precondition(chat.conversationHistory.count == 1 && chat.conversationHistory[0]["content"]!.contains("notes.txt"))
    precondition((try? call("send",["chat":target,"text":"","files":[],"message":message])) == nil)
    let deadline = Date(timeIntervalSinceNow:2)
    var probe = pollfd(fd:wire.fileHandleForReading.fileDescriptor,events:Int16(POLLIN),revents:0)
    while poll(&probe,1,0) == 0 && Date() < deadline { RunLoop.main.run(until:Date(timeIntervalSinceNow:0.01)) }
    precondition(poll(&probe,1,0) > 0)
    let input = try JSONSerialization.jsonObject(with:wire.fileHandleForReading.availableData) as! [String:Any]
    let sent = (input["files"] as! [[String:Any]])[0]
    let url = URL(fileURLWithPath:sent["path"] as! String)
    precondition(try! Data(contentsOf:url) == bytes)
    precondition((try! FileManager.default.attributesOfItem(atPath:url.path)[.posixPermissions] as! NSNumber).intValue == 0o600)
    _ = try call("queue",["chat":target,"text":"Again","files":[id],"message":UUID().uuidString])
    precondition(((try! call("state")["queue"] as! [[String:Any]])[0]["files"] as! [[String:Any]]).count == 1)
    precondition(try! call("attachment",["chat":target,"media":id])["data"] as? String == bytes.base64EncodedString())
    chat.stop("Audit finished")
    chat = VoiceConversation(cli:"/usr/bin/false",saveURL:index,chat:UUID(uuidString:target))
    precondition(try! call("attachment",["chat":target,"media":id])["data"] as? String == bytes.base64EncodedString())
    precondition(((try! call("state")["queue"] as! [[String:Any]])[0]["files"] as! [[String:Any]]).count == 1)
    _ = try call("send",payload)
    chat.stop("Audit finished")
    chat.window.orderFront(nil); chat.window.contentView?.layoutSubtreeIfNeeded()
    var captured = false
    Task { @MainActor in
        try! await Task.sleep(for:.milliseconds(200))
        let windows = try! await SCShareableContent.currentProcess.windows
        let filter = SCContentFilter(desktopIndependentWindow:windows.first { $0.windowID == UInt32(chat.window.windowNumber) }!)
        let config = SCStreamConfiguration(); config.showsCursor = false; config.ignoreShadowsSingleWindow = true
        config.width = Int(chat.window.frame.width); config.height = Int(chat.window.frame.height)
        let image = try! await SCScreenshotManager.captureImage(contentFilter:filter,configuration:config)
        try! NSBitmapImageRep(cgImage:image).representation(using:.png,properties:[:])!.write(to:root.appendingPathComponent("attachments.png"))
        captured = true
    }
    while !captured { RunLoop.main.run(until:Date(timeIntervalSinceNow:0.02)) }
    chat.window.orderOut(nil)
    let restored = VoiceConversation.Sessions(chat)
    let request = try JSONDecoder().decode(Request.self,from:JSONSerialization.data(withJSONObject:["command":"chat_delete","chat_id":target,"sync":false]))
    var sockets = [Int32](repeating:0,count:2); precondition(socketpair(AF_UNIX,SOCK_STREAM,0,&sockets) == 0)
    let client = FileHandle(fileDescriptor:sockets[0],closeOnDealloc:true)
    chat.handleChat(request,Reply(sockets[1]))
    precondition(String(decoding:client.availableData,as:UTF8.self).contains("ok"))
    precondition(!FileManager.default.fileExists(atPath:url.path))
    let missing = try JSONDecoder().decode(PhoneRequest.self,from:JSONSerialization.data(withJSONObject:["action":"open","chat":target]))
    precondition((try? restored.phone(missing)) == nil, "Deleted controllers cannot be reopened")
    print("PASS attachments: upload retries, validation, chat isolation, file-only send, model input, receipts, persisted queue and deletion")
}

@available(macOS 26, *)
func auditParallelChats(_ path: String) throws {
    let desktop = VoiceConversation(cli:"/usr/bin/false",saveURL:URL(fileURLWithPath:path).appendingPathComponent("current.json"))
    let sessions = VoiceConversation.Sessions(desktop)
    defer { for chat in sessions.active { chat.stop("Audit finished") } }
    func request(_ action: String, _ fields:[String:Any] = [:]) throws -> PhoneRequest {
        try JSONDecoder().decode(PhoneRequest.self,from:JSONSerialization.data(withJSONObject:fields.merging(["action":action]) { _,n in n }))
    }
    func call(_ action:String, _ fields:[String:Any] = [:]) throws -> [String:Any] { try sessions.phone(request(action,fields)) }
    func active(_ id:String) throws -> VoiceConversation {
        try sessions.active.first { try $0.phone(request("state"))["chat"] as? String == id }!
    }
    desktop.input.stringValue = "Keep the Mac draft"
    precondition(desktop.beginSession()); desktop.state(.thinking,"Desktop reply")
    let requested = UUID().uuidString
    let a = try call("new", ["message":requested])["chat"] as! String, b = try call("new")["chat"] as! String
    precondition(a == requested && (try! call("new", ["message":requested])["chat"] as? String) == a)
    precondition(a != b && sessions.current === desktop && desktop.input.stringValue == "Keep the Mac draft")
    _ = try call("send",["chat":a,"message":UUID().uuidString,"text":"First phone conversation"])
    _ = try call("send",["chat":b,"message":UUID().uuidString,"text":"Second phone conversation"])
    let first = try active(a), second = try active(b)
    let wireA = Pipe(), wireB = Pipe()
    first.process = Process(); first.writer = wireA.fileHandleForWriting
    second.process = Process(); second.writer = wireB.fileHandleForWriting
    precondition(first.phase == .thinking && second.phase == .thinking && desktop.phase == .thinking)
    let page = try call("state",["chat":a])
    let known: [String:Any] = ["chat":a,"history":page["history"]!,"stableEnd":page["stableEnd"]!,"revision":page["revision"]!]
    precondition(try! call("state",known)["messages"] == nil)
    precondition(try! call("state",["chat":a,"controlsOnly":true])["messages"] == nil)
    first.event(["TextDelta":["text":"First version"]])
    let delta = try call("state",known)
    precondition(delta["messageStart"] as? Int == 1 && delta["stableEnd"] as? Int == 1)
    precondition((delta["messages"] as! [[String:Any]]).count == 1)
    first.event(["Message":["text":"Corrected version"]])
    let final = try call("state",known)
    precondition((final["messages"] as! [[String:Any]]).first?["text"] as? String == "Corrected version")
    precondition(final["stableEnd"] as? Int == 2)
    let reset = try call("state",known.merging(["history":UUID().uuidString]) { _,new in new })
    precondition(reset["messageStart"] == nil && (reset["messages"] as! [[String:Any]]).count == 2)
    precondition(try! call("state",["chat":a])["chat"] as? String == a)
    _ = try call("open",["chat":b])
    precondition(sessions.current === desktop && desktop.input.stringValue == "Keep the Mac draft")
    first.event(["Approval":["id":"phone-approval","payload":["params":["command":"pwd"]]]])
    precondition(try! call("state",["chat":a])["approval"] != nil && first.window.attachedSheet == nil)
    _ = try call("allow",["chat":a,"text":"phone-approval"])
    precondition(try! call("state",["chat":a])["approval"] == nil)
    let voiceA = ReviewAudio(), voiceB = ReviewAudio()
    voiceA.phoneSession = UUID(); voiceB.phoneSession = UUID()
    first.connect(voiceA); second.connect(voiceB)
    _ = try sessions.select(UUID(uuidString:a))
    _ = try sessions.select(nil)
    precondition(first.audio === voiceA && second.audio === voiceB, "Desktop navigation cannot move either phone's microphone")
    _ = try call("open",["chat":b,"session":voiceA.phoneSession!.uuidString])
    precondition(first.audio == nil && second.audio === voiceA && voiceB.stopped, "Opening a chat transfers voice without asking the user to end its other microphone")
    _ = try call("stop",["chat":b,"session":voiceB.phoneSession!.uuidString])
    precondition(second.audio === voiceA, "An old device cannot stop the replacement microphone")
    _ = try call("stop",["chat":b,"session":voiceA.phoneSession!.uuidString])
    precondition(first.audio == nil && second.audio == nil)
    precondition(try! call("state",["chat":a])["chat"] as? String == a)
    let original = try call("state", ["chat":a])["messages"] as! [[String:Any]]
    _ = try call("new", ["message":a])
    let retried = try call("state", ["chat":a])["messages"] as! [[String:Any]]
    precondition(NSArray(array:retried).isEqual(to:original), "Retrying new must keep the live conversation")
    let restored = VoiceConversation(cli:desktop.cli, saveURL:URL(fileURLWithPath:path).appendingPathComponent("current.json"))
    let reopened = VoiceConversation.Sessions(restored)
    _ = try reopened.phone(request("new", ["message":a]))
    let afterRestart = try reopened.phone(request("state", ["chat":a]))["messages"] as! [[String:Any]]
    precondition(NSArray(array:afterRestart).isEqual(to:original), "Retrying new after a daemon restart must preserve saved messages")

    let root = URL(fileURLWithPath:path), orphan = root.appendingPathComponent("orphan")
    try FileManager.default.createDirectory(at: orphan, withIntermediateDirectories: true)
    try FileManager.default.copyItem(at:root.appendingPathComponent(a + ".jsonl"), to:orphan.appendingPathComponent(a + ".jsonl"))
    let orphaned = VoiceConversation.Sessions(VoiceConversation(cli:desktop.cli, saveURL:orphan.appendingPathComponent("current.json")))
    _ = try orphaned.phone(request("new", ["message":a]))
    let recovered = try orphaned.phone(request("state", ["chat":a]))["messages"] as! [[String:Any]]
    precondition(NSArray(array:recovered).isEqual(to:original), "A transcript written before its index must survive creation retry")

    let failedIndex = root.appendingPathComponent("failed/current.json"), failedID = UUID().uuidString
    let retrying = VoiceConversation.Sessions(VoiceConversation(cli:desktop.cli, saveURL:failedIndex))
    try FileManager.default.createDirectory(at:failedIndex, withIntermediateDirectories:true)
    do { _ = try retrying.phone(request("new", ["message":failedID])); preconditionFailure("Creation acknowledged a failed index write") }
    catch {}
    let list = try JSONDecoder().decode(Request.self, from: Data(#"{"command":"chat_list","sync":false}"#.utf8))
    var pair = [Int32](repeating:0,count:2)
    precondition(socketpair(AF_UNIX, SOCK_STREAM, 0, &pair) == 0)
    let client = FileHandle(fileDescriptor:pair[0], closeOnDealloc:true)
    retrying.current.handleChat(list, Reply(pair[1]))
    let failedList = (try JSONSerialization.jsonObject(with:client.readToEnd()!) as! [String:Any])["chats"] as! [[String:Any]]
    precondition(!failedList.contains { $0["id"] as? String == failedID }, "Failed creation must roll back its in-memory index")
    let notebook = failedIndex.deletingLastPathComponent().appendingPathComponent(failedID + ".jsonl")
    let recorded = try Data(contentsOf:notebook)
    try FileManager.default.removeItem(at:failedIndex)
    _ = try retrying.phone(request("new", ["message":failedID]))
    let persisted = try JSONSerialization.jsonObject(with:Data(contentsOf:failedIndex)) as! [String:Any]
    precondition((persisted["chats"] as! [[String:Any]]).filter { $0["id"] as? String == failedID }.count == 1)
    precondition(try! Data(contentsOf:notebook).starts(with:recorded), "Retry must retain the notebook saved before the index failed")
    print("PASS independent phone chats, simultaneous replies/voice, isolated approvals and desktop selection")
}

@available(macOS 26, *)
func auditPhonePresentation(_ path: String) throws {
    let root = URL(fileURLWithPath: path)
    let desktop = VoiceConversation(cli: "/usr/bin/false", saveURL: root.appendingPathComponent("desktop/current.json"))
    let phoneURL = root.appendingPathComponent("phone/current.json")
    let phone = VoiceConversation(cli: "/usr/bin/false", saveURL: phoneURL)
    var chats = [desktop, phone]
    defer { for chat in chats { chat.stop("Audit finished"); chat.window.orderOut(nil) } }
    let svg = Data(#"<svg xmlns="http://www.w3.org/2000/svg" width="1200" height="500"><rect width="1200" height="500" fill="teal"/></svg>"#.utf8).base64EncodedString()
    let visual = ["data":svg, "kind":"Mermaid", "title":"Separate presentation"]
    func call(_ chat: VoiceConversation, _ action: String, _ fields: [String:Any] = [:]) throws -> [String:Any] {
        let data = try JSONSerialization.data(withJSONObject: fields.merging(["action":action]) { _,new in new })
        return try chat.phone(JSONDecoder().decode(PhoneRequest.self, from: data))
    }
    func phoneChart(_ chat: VoiceConversation) throws {
        let frame = chat.window.frame
        chat.event(["ConversationMedia":visual])
        precondition(chat.window.frame == frame && !chat.window.isVisible && !chat.caption.imagePanel.isVisible && !chat.caption.isVisible,
                     "Phone charts must not open or resize Mac windows")
        let state = try call(chat, "state"), images = state["visuals"] as! [[String:Any]]
        precondition(images.last?["kind"] as? String == "Mermaid", "Web presentation needs the native diagram sizing policy")
        let image = try call(chat, "image", ["chat":state["chat"]!, "media":images.last!["id"]!])
        precondition(image["svg"] as? String == svg && !(image["png"] as! String).isEmpty,
                     "Keep the full chart available to the phone")
        let vector = try call(chat, "image", ["chat":state["chat"]!, "media":images.last!["id"]!, "preferSVG":true])
        precondition(vector["svg"] as? String == svg && vector["png"] == nil)
        precondition(desktop.caption.imagePanel.isVisible && desktop.caption.isVisible,
                     "Phone activity must not dismiss another desktop conversation's panels")
    }
    desktop.event(["ConversationMedia":visual])
    desktop.caption.display("Desktop conversation", word: NSRange(location:0, length:7))
    let desktopFrame = desktop.window.frame
    phone.event(["ConversationMedia":visual])
    precondition(phone.caption.imagePanel.isVisible)
    let remote = ReviewAudio(); remote.phoneSession = UUID()
    phone.connect(remote)
    precondition(!phone.caption.imagePanel.isVisible, "Moving this conversation to the phone dismisses its old Mac panel")
    try phoneChart(phone)
    phone.event(["TextDelta":["text":"This spoken reply stays on the phone.\n\n"]])
    var generation = -1, received = 0, heard = false
    let deadline = Date().addingTimeInterval(30)
    while !heard && Date() < deadline {
        let packet = try call(phone, "exchange", ["session":remote.phoneSession!.uuidString,
            "generation":generation,"received":received,"played":received])
        generation = packet["generation"] as! Int
        if let pcm = packet["pcm"] as? String { received = (packet["offset"] as! Int) + Data(base64Encoded:pcm)!.count / 2 }
        RunLoop.main.run(until: Date().addingTimeInterval(0.06))
        precondition(!phone.caption.isVisible, "Phone word timings must not show captions on the Mac")
        heard = (try call(phone, "state")["spoken"] as? Int ?? 0) > 0
    }
    precondition(heard, "Exercise phone playback and its word highlight callback")
    let reading = try call(phone, "state"), passage = reading["passage"] as! String
    let word = reading["word"] as! [String:Int]
    precondition(!passage.isEmpty && word["length"]! > 0 && word["location"]! + word["length"]! == reading["spoken"] as! Int,
                 "Read-only web presentation must receive the exact current word without owning the microphone")
    precondition(word["location"]! + word["length"]! <= passage.utf16.count)
    phone.stop("Done")
    try phoneChart(phone) // A delayed result keeps its destination after the microphone detaches.
    let target = try call(phone, "state")["chat"] as! String
    let wire = Pipe(); phone.process = Process(); phone.writer = wire.fileHandleForWriting
    let first = UUID().uuidString
    _ = try call(phone, "send", ["chat":target,"message":first,"text":"Phone text"])
    try phoneChart(phone)
    _ = try call(phone, "queue", ["chat":target,"message":UUID().uuidString,"text":"Queued phone text"])
    _ = try call(phone, "cancel", ["chat":target,"message":first])
    phone.stop("Done")
    let restored = VoiceConversation(cli: "/usr/bin/false", saveURL: phoneURL)
    chats.append(restored)
    let restoredWire = Pipe(); restored.process = Process(); restored.writer = restoredWire.fileHandleForWriting
    _ = try call(restored, "resume_queue", ["chat":target])
    precondition(restored.conversationHistory.last?["content"] == "Queued phone text")
    try phoneChart(restored)
    restored.stop("Done")
    restored.input.stringValue = "Desktop text"; restored.sendTyped()
    restored.input.stringValue = "Queued desktop text"; restored.sendTyped()
    let active = try call(restored, "state")["turn"]!
    _ = try call(restored, "cancel", ["chat":target,"message":active])
    _ = try call(restored, "resume_queue", ["chat":target])
    precondition(restored.conversationHistory.last?["content"] == "Queued desktop text")
    restored.event(["ConversationMedia":visual])
    precondition(restored.caption.imagePanel.isVisible, "Desktop messages keep native chart presentation")
    precondition(desktop.window.frame == desktopFrame)
    print("PASS separate phone and desktop charts, delayed media, typed replies and restored queues")
}

// Run with HEY_BOSS_AUDIT_WATCHDOG=<fixture directory> and HEY_BOSS_CLI_PATH=<cli>.
// Requires installed Hey Talk, normal audit resources, and a disposable
// HEY_PRONOUNCE_TEST_HOME under the checkout. first.pcm is the synthetic
// 16 kHz mono s16le fruit question from tools/conversation_checks.sh.
// Agent output and playback acknowledgments are simulated; detection, ASR and TTS are real.
@available(macOS 26, *)
func auditWatchdogSpokenReply(_ path: String) throws {
    let environment = ProcessInfo.processInfo.environment
    guard let cli = environment["HEY_BOSS_CLI_PATH"], !cli.isEmpty,
          let home = environment["HEY_PRONOUNCE_TEST_HOME"], !home.isEmpty else {
        preconditionFailure("Set HEY_BOSS_CLI_PATH and a disposable HEY_PRONOUNCE_TEST_HOME")
    }
    let fixtures = URL(fileURLWithPath: path)
    let root = fixtures.appendingPathComponent(".watchdog-" + UUID().uuidString)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let fixture = try Data(contentsOf: fixtures.appendingPathComponent("first.pcm"))
    precondition(fixture.count >= 16000 && fixture.count % 2 == 0)
    var input = Data(count: 25600)
    input.append(fixture); input.append(Data(count: 128000))

    for boundary in ["control", "recording", "decoding"] {
        let chat = VoiceConversation(cli: cli, saveURL: root.appendingPathComponent(boundary + "/current.json"))
        let sessions = VoiceConversation.Sessions(chat)
        let session = UUID().uuidString
        var id = "", generation = -1, received = 0, played = 0, rate = 24000
        func call(_ action: String, _ fields: [String: Any] = [:]) throws -> [String: Any] {
            var request: [String: Any] = ["action": action, "session": session,
                "generation": generation, "received": received, "played": played,
                "playbackMilliseconds": 1500]
            if !id.isEmpty { request["chat"] = id }
            request.merge(fields) { _, new in new }
            return try sessions.phone(JSONDecoder().decode(PhoneRequest.self,
                from: JSONSerialization.data(withJSONObject: request)))
        }
        id = try call("state")["chat"] as! String
        let started = try call("start", ["duplex": true, "keepRecording": true])
        let audio = chat.audio!
        defer { audio.event = { _ in }; chat.stop("Audit finished") }
        precondition(started["duplex"] as? Bool == true && started["inputAcknowledged"] as? Bool == true)
        precondition(audio.phoneKeepRecording && audio.phoneSession?.uuidString == session,
            "Native startup must pass keepRecording through to the audio session")
        precondition(chat.phase == .listening && !audio.engine.isRunning && chat.backgroundEscape == nil)

        // Same deterministic agent boundary as auditPhone; recognition and synthesis remain real.
        let wire = Pipe()
        chat.process = Process(); chat.writer = wire.fileHandleForWriting
        var fired = false, nonSilent = false, speaking = false, highlighted = false
        let receive = audio.event
        audio.event = { event in
            receive(event)
            guard !fired, boundary != "control" else { return }
            let duringRecording = boundary == "recording" && chat.phase == .recording &&
                (chat.recording?.count ?? 0) >= 16000
            // receive(.ended) starts ASR; its onMain completion cannot run until
            // this callback returns, so the decoding boundary has no polling race.
            let duringDecoding = boundary == "decoding" && chat.phase == .decoding
            guard duringRecording || duringDecoding else { return }
            let phase = chat.phase, recording = chat.recording
            precondition(audio.auditPhoneActive)
            fired = true
            audio.auditPhoneAway(121)
            precondition(chat.audio === audio && !audio.stopped && !audio.suspended,
                "Watchdog detached the reply's audio session during " + boundary)
            precondition(chat.phase == phase && chat.recording == recording,
                "Watchdog changed an unfinished utterance during " + boundary)
            precondition(!audio.auditPhoneActive, "Offline session must release its sleep assertion")
        }

        var offset = 0, sequence = 1, answered = false, frames = 0, unheardExchanges = 0
        let deadline = Date().addingTimeInterval(90)
        while Date() < deadline {
            let end = min(input.count, offset + 2560)
            var fields: [String: Any] = [:]
            if end > offset {
                let packet = input.subdata(in: offset..<end).withUnsafeBytes { raw in
                    raw.bindMemory(to: Int16.self).flatMap { [$0, Int16(0)] }
                        .withUnsafeBytes { Data($0) }
                }
                fields = ["pcm": packet.base64EncodedString(), "input": sequence]
            }
            let reply = try call("exchange", fields)
            precondition(reply["ended"] as? Bool != true, "Voice session ended during " + boundary)
            if end > offset, reply["input"] as? Int == sequence { offset = end; sequence += 1 }
            if generation != reply["generation"] as! Int {
                generation = reply["generation"] as! Int; received = 0; played = 0
            }
            if let encoded = reply["pcm"] as? String {
                precondition(answered, "Unexpected audio before the fixed agent reply")
                precondition(reply["offset"] as? Int == received)
                let pcm = Data(base64Encoded: encoded)!
                precondition(pcm.count % 2 == 0)
                nonSilent = nonSilent || pcm.contains { $0 != 0 }
                frames += pcm.count / 2; received += pcm.count / 2
                rate = reply["rate"] as! Int
            }
            let spoken = try call("state")["spoken"] as? Int ?? 0
            highlighted = highlighted || spoken > 0
            if received > 0 && unheardExchanges < 3 {
                precondition(played == 0 && spoken == 0,
                    "Fetching reply PCM must not advance played-word progress")
                unheardExchanges += 1
            } else {
                played = min(received, played + rate * 80 / 1000)
            }
            if !answered, chat.phase == .thinking {
                precondition(boundary == "control" || fired, "Missed the requested watchdog boundary")
                let users = chat.conversationHistory.filter { $0["role"] == "user" }
                precondition(users.count == 1 && users[0]["content"]?.lowercased().contains("fruit") == true,
                    "ASR must deliver exactly one complete fixture question")
                chat.event(["InputAccepted": ["message": try call("state")["turn"] as! String]])
                chat.event(["TurnCompleted": ["status": "Completed", "output": "An apple."]])
                answered = true
            }
            speaking = speaking || chat.phase == .speaking
            if answered && nonSilent && speaking && highlighted && chat.phase == .listening { break }
            RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.08))
        }
        precondition(boundary == "control" || fired)
        precondition(answered && nonSilent && frames > 1600 && speaking && highlighted && unheardExchanges == 3,
            "Require non-silent reply PCM and played-word progress during " + boundary)
        precondition(chat.audio === audio && !audio.stopped && audio.auditPhoneActive && chat.phase == .listening,
            "The same voice session must finish narration and listen again during " + boundary)
        precondition(chat.conversationHistory.last?["content"] == "An apple.")
        print("PASS watchdog spoken reply: " + boundary)
    }
}

@available(macOS 26, *)
func auditPhone(_ path: String) throws {
    let root = URL(fileURLWithPath:path), session = UUID().uuidString
    let chat = VoiceConversation(cli:ProcessInfo.processInfo.environment["HEY_BOSS_CLI_PATH"]!, saveURL:root.appendingPathComponent("phone/current.json"))
    let sessions = VoiceConversation.Sessions(chat)
    var id = "", generation = -1, received = 0, played = 0
    func call(_ action: String, _ fields: [String:Any] = [:]) throws -> [String:Any] {
        var p: [String:Any] = ["action":action, "session":session, "generation":generation,"received":received,"played":played]
        if !id.isEmpty { p["chat"] = id }
        p.merge(fields) { _,n in n }
        return try sessions.phone(JSONDecoder().decode(PhoneRequest.self, from: JSONSerialization.data(withJSONObject:p)))
    }
    id = try call("state")["chat"] as! String
    let started = try call("start", ["duplex":true])
    precondition(started["duplex"] as? Bool == true)
    precondition(chat.phase == .listening && !chat.audio!.engine.isRunning)
    precondition(chat.backgroundEscape == nil, "Phone voice must leave the Mac's global Escape key alone")
    _ = try call("stop", ["session":UUID().uuidString]); precondition(chat.audio != nil)
    _ = try call("mute"); precondition(chat.audio!.inputMuted); _ = try call("mute")
    // Keep the agent side deterministic; the detector, Mac transcription and voice are real.
    let pipe = Pipe(); chat.process = Process(); chat.writer = pipe.fileHandleForWriting
    var bytes = Data(count: 25600); bytes.append(try Data(contentsOf:root.appendingPathComponent("first.pcm"))); bytes.append(Data(count:128000))
    var offset = 0, answered = false, heard = false, paused = false, reconnected = false, recordingReconnected = false
    var sawLiveWords = false
    let deadline = Date().addingTimeInterval(90)
    while Date() < deadline {
        let end = min(bytes.count, offset + 2560)
        let packet = bytes.subdata(in:offset..<end).withUnsafeBytes { raw in
            raw.bindMemory(to: Int16.self).flatMap { [$0, Int16(0)] }.withUnsafeBytes { Data($0) }
        }; offset = end
        let r = try call("exchange", ["pcm":packet.base64EncodedString()])
        if let preview = r["transcript"] as? String, chat.phase == .recording, !sawLiveWords {
            precondition(!preview.isEmpty && chat.conversationHistory.isEmpty)
            let state = try call("state")
            precondition(state["transcript"] == nil && (state["messages"] as? [[String:Any]])?.isEmpty == true)
            sawLiveWords = true
        }
        if generation != r["generation"] as! Int { generation = r["generation"] as! Int; received = 0; played = 0 }
        if let encoded = r["pcm"] as? String {
            precondition(r["offset"] as? Int == received)
            let data = Data(base64Encoded:encoded)!
            heard = heard || data.contains(where: { $0 != 0 }); received += data.count / 2
        }
        played = min(received, played+1600)
        if !recordingReconnected, chat.phase == .recording {
            let remote = chat.audio
            RunLoop.main.run(until:Date(timeIntervalSinceNow:6.2))
            precondition(chat.audio === remote && chat.phase == .recording, "Disconnect must retain unfinished speech")
            recordingReconnected = true
        }
        if !answered, chat.phase == .thinking {
            precondition(sawLiveWords && r["transcript"] == nil, "Live words must precede and clear on final transcription")
            precondition(chat.conversationHistory.last?["content"]?.lowercased().contains("fruit") == true)
            chat.event(["InputAccepted":["message":try call("state")["turn"] as! String]])
            chat.event(["TurnCompleted":["status":"Completed","output":"An apple."]]); answered = true
        }
        if heard, !paused, chat.phase == .speaking {
            _ = try call("pause"); let p = try call("exchange"); precondition(p["paused"] as? Bool == true && p["pcm"] == nil)
            let remote = chat.audio
            RunLoop.main.run(until:Date(timeIntervalSinceNow:6.2))
            precondition(chat.audio === remote && chat.phase == .speaking, "Disconnect must retain the speaking session")
            let offlinePause = try call("exchange")
            precondition(offlinePause["paused"] as? Bool == true && offlinePause["generation"] as? Int == generation, "Reconnect must preserve manual pause and passage")
            received = played // Safari discards scheduled but unheard frames on disconnect.
            _ = try call("pause"); paused = true
            let resumed = try call("exchange")
            precondition(resumed["generation"] as? Int == generation && resumed["offset"] as? Int == played, "Replay only unheard frames")
            received += Data(base64Encoded: resumed["pcm"] as! String)!.count / 2
            reconnected = true
        }
        if answered && heard && paused && chat.phase == .listening { break }
        RunLoop.main.run(until:Date(timeIntervalSinceNow:0.08))
    }
    precondition(answered && heard && paused && reconnected && recordingReconnected && chat.phase == .listening, "Phone turn failed: " + chat.status.stringValue)
    RunLoop.main.run(until:Date(timeIntervalSinceNow:6.2))
    precondition(chat.audio != nil && chat.phase == .listening, "An offline phone retains its conversation")
    _ = try call("exchange")
    let microphone = chat.audio, firstID = UUID(uuidString: id)!
    chat.receive(.began)
    chat.receive(.pcm(try Data(contentsOf: root.appendingPathComponent("first.pcm"))))
    precondition(chat.phase == .recording)
    id = try call("new")["chat"] as! String
    let next = sessions.active.first { $0 !== chat }!
    precondition(next.audio === microphone && chat.audio == nil && chat.phase == .decoding,
                 "Switch immediately while transcription continues in its original chat")
    id = try call("state")["chat"] as! String
    precondition(id != firstID.uuidString && next.conversationHistory.isEmpty)
    let switched = try call("exchange")
    precondition(switched["transcript"] == nil, "An old chat's words must not follow the microphone")
    let transcriptionDeadline = Date().addingTimeInterval(30)
    while chat.phase == .decoding && Date() < transcriptionDeadline { RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.05)) }
    precondition(chat.phase == .thinking && chat.conversationHistory.filter { $0["role"] == "user" }.count == 2,
                 "Speech recorded before switching must submit in the old thread")
    precondition(next.conversationHistory.isEmpty && next.audio === microphone)
    let oldState = try chat.phone(JSONDecoder().decode(PhoneRequest.self, from: Data(#"{"action":"state"}"#.utf8)))
    chat.event(["InputAccepted":["message":oldState["turn"] as! String]])
    chat.event(["TurnCompleted":["status":"Completed","output":"Still an apple."]])
    RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.2))
    _ = try call("open",["chat":firstID.uuidString])
    let restored = chat
    precondition(restored.audio === microphone && restored.conversationHistory.last?["content"] == "Still an apple.",
                 "Returning to the old chat must restore its background reply without reopening the mic")
    id = firstID.uuidString
    _ = try call("stop")
    precondition(restored.audio == nil && restored.phase == .idle)
    print("PASS phone PCM → detector → transcript → shared reply → acknowledged narration; pause, disconnect and background chat handoff with one microphone")
}

@available(macOS 26, *)
func auditChatManagement(_ path: String) {
    typealias Object = [String:Any]
    let root = URL(fileURLWithPath: path), index = root.appendingPathComponent("current.json")
    let ids = (0..<65).map { _ in UUID().uuidString }
    let chats: [Object] = ids.enumerated().map { ["id":$0.element,"title":"Chat \($0.offset)","workspace":"GPT-6.1 Sol","updated":0,"generatedTitle":true] }
    try! FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    func write(_ object: Any, _ name: String) {
        try! JSONSerialization.data(withJSONObject: object).write(to: root.appendingPathComponent(name))
    }
    write(["chats":chats,"selected":ids[0]], "current.json")
    write(["messages":(0..<75).map { ["speaker":"You","text":"Message \($0)"] }], ids[0]+".json")
    var chat = VoiceConversation(cli: "/usr/bin/false", saveURL: index)
    func request(_ command: String, _ fields: Object = [:]) -> [Object] {
        var body = fields; body["command"] = command; body["sync"] = true
        let req = try! JSONDecoder().decode(Request.self, from: JSONSerialization.data(withJSONObject: body))
        var pair = [Int32](repeating: 0, count: 2)
        precondition(socketpair(AF_UNIX, SOCK_STREAM, 0, &pair) == 0)
        let client = FileHandle(fileDescriptor: pair[0], closeOnDealloc: true)
        shutdown(pair[0], SHUT_WR)
        chat.handleChat(req, Reply(pair[1]))
        let deadline = Date().addingTimeInterval(120)
        var bytes = Data()
        while Date() < deadline {
            RunLoop.main.run(until: Date().addingTimeInterval(0.01))
            var descriptor = pollfd(fd: pair[0], events: Int16(POLLIN), revents: 0)
            guard poll(&descriptor, 1, 0) > 0 else { continue }
            let chunk = client.availableData
            if chunk.isEmpty { return bytes.split(separator: 10).map { try! JSONSerialization.jsonObject(with: $0) as! Object } }
            bytes.append(chunk)
        }
        fatalError("No terminal event: " + String(decoding: bytes, as: UTF8.self))
    }
    func edit(_ command: String, _ fields: Object) {
        let response = request(command, fields).first!
        precondition(response["status"] as? String == "ok", String(describing: response))
    }
    precondition(chat.historyList.numberOfRows == 30 && chat.rows.count == 8 && chat.rows.first?.stringValue == "Message 67")
    while let earlier = chat.turns.arrangedSubviews.first as? NSButton {
        earlier.performClick(nil)
    }
    precondition(chat.rows.map(\.stringValue) == (0..<75).map { "Message \($0)" } && chat.conversationHistory.count == 75)
    var found: [String] = [], cursor: String?
    repeat {
        let page = request("chat_list", cursor.map { ["chat_id":$0] } ?? [:]).first!
        let rows = page["chats"] as! [Object]; precondition(rows.count <= 30)
        found += rows.map { $0["id"] as! String }; cursor = page["next"] as? String
    } while cursor != nil
    precondition(found == ids)
    edit("chat_rename", ["chat_id":ids[0],"title":"New title"])
    edit("chat_archive", ["chat_id":ids[0]])
    chat = VoiceConversation(cli: "/usr/bin/false", saveURL: index)
    let archived = request("chat_list", ["archived":true]).first!["chats"] as! [Object]
    precondition(archived.count == 1 && archived[0]["title"] as? String == "New title" && chat.rows.isEmpty)
    let transcript = request("chat_read", ["chat_id":ids[0]]).first!["transcript"] as? String
    precondition(transcript == (0..<75).map { "You: Message \($0)" }.joined(separator: "\n\n") && chat.rows.isEmpty)
    edit("chat_restore", ["chat_id":ids[0]])
    for ext in ["agent.json", "agent.jsonl"] { write(["test":true], ids[0]+"."+ext) }
    for folder in ["Recordings", "Media"] { try! FileManager.default.createDirectory(at: root.appending(path: folder+"/"+ids[0]), withIntermediateDirectories:true) }
    edit("chat_delete", ["chat_id":ids[0]])
    for entry in [ids[0]+".json",ids[0]+".jsonl",ids[0]+".agent.json",ids[0]+".agent.jsonl","Recordings/"+ids[0],"Media/"+ids[0]] {
        precondition(!FileManager.default.fileExists(atPath: root.appending(path: entry).path))
    }
    precondition(request("chat_delete", ["chat_id":ids[0]]).first!["status"] as? String == "error")
    precondition(request("chat_read", ["chat_id":ids[0]]).first!["status"] as? String == "error")
    chat.input.stringValue = "Unsent draft"
    precondition(request("chat_exec", ["question":"Test"]).first!["type"] as? String == "turn.failed" && chat.input.stringValue == "Unsent draft")
    chat.input.stringValue = ""
    let fixture = URL(fileURLWithPath: #filePath).deletingLastPathComponent().appending(path: "tests/fixtures/conversation_resume.md")
    let questions = try! String(contentsOf: fixture, encoding: .utf8).components(separatedBy: "\n\n")
    let first = request("chat_exec", ["question":questions[0]])
    guard let id = first.first?["thread_id"] as? String, first.last?["type"] as? String == "turn.completed" else { fatalError("Sol turn failed: \(first.last ?? [:])") }
    let second = request("chat_exec", ["question":questions[1],"chat_id":id])
    precondition(second.last?["type"] as? String == "turn.completed" && chat.rows.last?.stringValue.localizedCaseInsensitiveContains("pineapple") == true, String(describing: second.last))
    print("PASS 65 chats, 75 messages, rename/archive/restore/delete, draft protection, live Sol exec and resume")
}

@available(macOS 26, *)
func auditChatPolish(_ root: String) {
    let saved = URL(fileURLWithPath: root).appendingPathComponent("current.json")
    try! FileManager.default.createDirectory(at: saved.deletingLastPathComponent(), withIntermediateDirectories: true)
    let chat = VoiceConversation(cli: ProcessInfo.processInfo.environment["HEY_BOSS_CLI_PATH"]!, saveURL: saved)
    func views(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap(views) }
    chat.append("Can we pin messages in Slack?", from: "You")
    chat.append("The Slack tool can read channels and threads.", from: "Hey Boss")
    precondition(!views(chat.turns).compactMap { $0 as? NSTextField }.contains { ["You", "Hey Boss"].contains($0.stringValue) })
    for phase: VoiceConversation.Phase in [.idle, .starting, .listening, .recording, .decoding, .thinking, .speaking] {
        chat.state(phase, "Test state")
        precondition(chat.voiceStatus["phase"] as? String == phase.rawValue)
        precondition(chat.voiceStatus["action"] as? String == chat.meter.accessibilityLabel())
        precondition(chat.meter.isEnabled == [.idle, .starting, .recording].contains(phase), "Only start, cancel startup, and finish recording belong on the meter")
    }
    chat.approvalSheet = NSAlert(); chat.state(.thinking, "Waiting for approval")
    precondition(chat.voiceStatus["message"] as? String == "Needs approval" && chat.meter.accessibilityLabel() == "Open chat")
    chat.approvalSheet = nil
    chat.state(.idle, "Ready")
    chat.generateTitle()
    let deadline = Date().addingTimeInterval(60)
    while chat.titleTask != nil && Date() < deadline { RunLoop.main.run(until: Date().addingTimeInterval(0.02)) }
    precondition(chat.titleTask == nil)
    if SystemLanguageModel.default.isAvailable {
        let index = try! JSONSerialization.jsonObject(with: Data(contentsOf: saved)) as! [String: Any]
        let item = (index["chats"] as! [[String: Any]]).first!
        let title = item["title"] as! String
        precondition(item["generatedTitle"] as? Bool == true && (1...3).contains(title.split(whereSeparator: \.isWhitespace).count), title)
        precondition(["slack", "pin", "message"].contains { title.lowercased().contains($0) }, "The title must describe the topic, not answer the question: \(title)")
        print("PASS Apple title: \(title)")
        let reopened = VoiceConversation(cli: chat.cli, saveURL: saved)
        let row = reopened.tableView(reopened.historyList, viewFor: nil, row: 0) as! NSTableCellView
        precondition(row.textField?.stringValue == title)
    }
    print("PASS chat states, cancellable transcription, and speaker label removal")
    if ProcessInfo.processInfo.environment["HEY_BOSS_CHAT_INSPECT"] == "1" {
        NSApp.setActivationPolicy(.regular); chat.show(); chat.state(.listening, "Listening")
        withExtendedLifetime(chat) { NSApp.run() }
    }
}

@available(macOS 26, *)
@MainActor func auditForegroundMic(_ root: String) async {
    guard AVCaptureDevice.authorizationStatus(for: .audio) == .authorized else {
        print("SKIP: foreground microphone test requires microphone access"); return
    }
    let path = URL(fileURLWithPath: root).appendingPathComponent(UUID().uuidString).appendingPathComponent("current.json")
    let chat = VoiceConversation(cli: ProcessInfo.processInfo.environment["HEY_BOSS_CLI_PATH"]!, saveURL: path)
    func wait(_ check: () -> Bool) async {
        let until = Date().addingTimeInterval(8)
        while !check() && Date() < until { try? await Task.sleep(for: .milliseconds(20)) }
        precondition(check(), "key=\(chat.window.isKeyWindow), active=\(NSApp.isActive), microphone permission=\(AVCaptureDevice.authorizationStatus(for: .audio).rawValue), standby=\(chat.standby != nil)")
    }
    let start = ProcessInfo.processInfo.systemUptime
    chat.startFromPill()
    precondition(!chat.window.isVisible && chat.contextChip.isHidden && chat.voiceStatus["active"] as? Bool == true)
    await wait { chat.phase == .listening || chat.phase == .recording }
    print("Cold conversation microphone: \(Int((ProcessInfo.processInfo.systemUptime - start) * 1000)) ms")
    let cold = chat.audio!
    precondition(cold.engine.inputNode.isVoiceProcessingEnabled != cold.headphoneOutput, "Only speaker playback needs echo cancellation")
    chat.window.close()
    chat.show()
    await wait { chat.window.isKeyWindow && chat.standby?.engine.isRunning == true }
    let first = chat.standby!
    precondition(chat.audio == nil && chat.phase == .idle && chat.rows.isEmpty && chat.voiceStatus["microphone"] as? Bool == false)
    precondition(!first.acceptsInput(at: mach_absolute_time()))
    let sessions = VoiceConversation.Sessions(chat), window = chat.window
    let request = try! JSONDecoder().decode(PhoneRequest.self, from: Data(#"{"action":"state"}"#.utf8))
    let originalID = UUID(uuidString: try! chat.phone(request)["chat"] as! String)!
    let other = try! sessions.select(nil)
    precondition(other.window === window && window.isKeyWindow && chat.standby == nil)
    precondition(other.standby === first && first.engine.isRunning && !first.stopped,
                 "Switching chats must reuse the foreground microphone without restarting it")
    let returned = try! sessions.select(originalID)
    precondition(returned === chat && chat.window === window && other.standby == nil)
    precondition(chat.standby === first && first.engine.isRunning && !first.acceptsInput(at: mach_absolute_time()))
    chat.window.orderOut(nil)
    await wait { chat.standby == nil && first.stopped }
    chat.show()
    await wait { chat.standby?.engine.isRunning == true }
    let prepared = chat.standby!, beforeStart = mach_absolute_time()
    chat.toggle()
    precondition(chat.audio === prepared && chat.phase == .listening && chat.standby == nil)
    precondition(!prepared.acceptsInput(at: beforeStart) && prepared.acceptsInput(at: mach_absolute_time()))
    chat.window.orderOut(nil)
    precondition(!prepared.stopped && chat.phase == .listening)
    chat.window.close()
    precondition(prepared.stopped)
    print("PASS: foreground warmed the microphone without listening; Start reused it and excluded earlier audio")
}

@available(macOS 26, *)
func auditHeadphoneInterrupt(_ root: String) {
    let dir = URL(fileURLWithPath: root), cli = ProcessInfo.processInfo.environment["HEY_BOSS_CLI_PATH"]!
    let folderURL = dir.appendingPathComponent(UUID().uuidString)
    let chat = VoiceConversation(cli: cli, saveURL: folderURL.appendingPathComponent("current.json"))
    precondition(chat.beginSession())
    let deployment = try! FileHandle(forUpdating: folderURL.appendingPathComponent("upgrade.lock"))
    precondition(flock(deployment.fileDescriptor, LOCK_EX | LOCK_NB) == -1 && errno == EWOULDBLOCK)
    let audio = ReviewAudio(); audio.conversation = true
    let writer = try! audio.listen(cli: cli, duplex: true)
    audio.engine.attach(audio.player); audio.engine.connect(audio.player, to: audio.engine.mainMixerNode, format: nil)
    audio.engine.mainMixerNode.outputVolume = 0; try! audio.engine.start()
    chat.connect(audio); chat.state(.thinking, "Thinking…")
    chat.event(["Message": ["text": "Here is more of the conversation. The next example needs a longer explanation."]])
    let deadline = Date().addingTimeInterval(12)
    while !audio.player.isPlaying && Date() < deadline { RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.01)) }
    precondition(audio.player.isPlaying)
    chat.muteMic.performClick(nil)
    chat.receive(.began); chat.receive(.pcm(Data(count: 640))); chat.receive(.ended)
    precondition(audio.player.isPlaying && chat.phase == .speaking && chat.recording == nil)
    precondition(chat.voiceStatus["microphone"] as? Bool == false)
    precondition([Int16(731)].withUnsafeBufferPointer { audio.microphoneFrame($0)[0] } == 0)
    chat.pauseReply.performClick(nil)
    precondition(!audio.player.isPlaying && chat.voiceStatus["message"] as? String == "Paused")
    chat.muteMic.performClick(nil)
    precondition(!audio.player.isPlaying && chat.voiceStatus["microphone"] as? Bool == true)
    chat.pauseReply.performClick(nil)
    precondition(audio.player.isPlaying)
    precondition([Int16(731)].withUnsafeBufferPointer { audio.microphoneFrame($0)[0] } == 731)
    let render = try! Data(contentsOf: dir.appendingPathComponent("reply.pcm")).withUnsafeBytes { Array($0.bindMemory(to: Int16.self)) }
    let user = try! Data(contentsOf: dir.appendingPathComponent("blue.pcm")).withUnsafeBytes { Array($0.bindMemory(to: Int16.self)) }
    audio.setHeadphoneOutput(true)
    for frame in 0..<160 {
        let mic: [Int16] = (0..<320).map { let i = (frame - 100) * 320 + $0; return user.indices.contains(i) ? user[i] / 20 : 0 }
        let playback = (0..<320).map { render[(frame * 320 + $0) % render.count] }
        playback.withUnsafeBufferPointer { audio.bufferPlayback($0) }
        let bytes = mic.withUnsafeBufferPointer { audio.microphoneFrame($0) }.withUnsafeBytes { Data($0) }
        try! writer.write(contentsOf: bytes)
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.005))
        if frame < 100 { precondition(chat.phase != .recording, "Headphone playback alone interrupted the chat") }
        if chat.phase == .recording { break }
    }
    let end = Date().addingTimeInterval(1)
    while chat.phase != .recording && Date() < end { RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.01)) }
    precondition(chat.phase == .recording && (audio.isDucked || !audio.player.isPlaying), "A quiet 'blue' must lower or stop headphone playback immediately")
    audio.setHeadphoneOutput(false)
    let ref: [Int16] = [10, 20], mic: [Int16] = [1, 2]
    ref.withUnsafeBufferPointer { audio.bufferPlayback($0) }
    precondition(mic.withUnsafeBufferPointer { audio.microphoneFrame($0) } == [1, 10, 2, 20], "Speaker echo reference must return on a route change")
    chat.stop("Done")
    precondition(flock(deployment.fileDescriptor, LOCK_EX | LOCK_NB) == 0)
    precondition(!chat.beginSession() && chat.phase == .idle)
    try! deployment.close()
    precondition(chat.beginSession())
    let fm = FileManager.default, root = dir.appendingPathComponent(UUID().uuidString)
    let active = UUID(), folder = root.appendingPathComponent(active.uuidString)
    for id in [active] + (0..<50).map({ _ in UUID() }) {
        try! fm.createDirectory(at: root.appendingPathComponent(id.uuidString), withIntermediateDirectories: true)
    }
    for i in 0..<12 { try! Data().write(to: folder.appendingPathComponent("\(i).wav")) }
    let archive = ConversationRecording(root: root, chat: active)
    archive.append([123, 321, -100, 200]); archive.finish()
    let until = Date().addingTimeInterval(3)
    var saved: AVAudioFile?
    while saved == nil && Date() < until {
        if let path = try? fm.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil).first(where: { $0.lastPathComponent.count > 10 }),
           let file = try? AVAudioFile(forReading: path, commonFormat: .pcmFormatInt16, interleaved: true), file.length == 2 { saved = file }
        else { RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.02)) }
    }
    let file = saved!, buffer = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: 2)!
    try! file.read(into: buffer)
    precondition(Array(UnsafeBufferPointer(start: buffer.int16ChannelData![0], count: 4)) == [123, 321, -100, 200])
    let chats = try! fm.contentsOfDirectory(atPath: root.path), clips = try! fm.contentsOfDirectory(atPath: folder.path)
    precondition(chats.count == 50 && clips.count == 12 && chats.contains(active.uuidString))
    print("PASS: mute and pause are independent; unmuted speech interrupts playback; upgrades wait for the session")
}

@available(macOS 26, *)
func auditTurnEnd(_ folder: URL) {
    let audio = ReviewAudio(); audio.conversation = true
    defer { audio.stop() }
    let writer = try! audio.listen(cli: ProcessInfo.processInfo.environment["HEY_BOSS_CLI_PATH"]!)
    var starts = 0, ends: [TimeInterval] = []
    audio.event = { e in
        switch e { case .began: starts += 1; case .ended: ends.append(ProcessInfo.processInfo.systemUptime); default: break }
    }
    let question = try! Data(contentsOf: folder.appendingPathComponent("question.pcm"))
    let opener = try! Data(contentsOf: folder.appendingPathComponent("so.pcm"))
    func feed(_ data: Data) {
        var input = data
        input.append(Data(count: (640 - input.count % 640) % 640))
        let start = ProcessInfo.processInfo.systemUptime
        for i in stride(from: 0, to: input.count, by: 640) {
            try! writer.write(contentsOf: input[i..<i+640])
            let next = start + Double(i + 640) / 32000
            RunLoop.main.run(until: Date(timeIntervalSinceNow: max(0, next - ProcessInfo.processInfo.systemUptime)))
        }
    }
    feed(Data(count: 16000)); feed(opener); feed(Data(count: 32000))
    precondition(starts == 1 && ends.isEmpty, "A short opener must keep the thinking pause")
    feed(question); let stop = ProcessInfo.processInfo.systemUptime
    feed(Data(count: 96000))
    precondition(starts == 1 && ends.count == 1 && ends[0] - stop < 2.35,
                 "A finished question must get a model-confirmed endpoint before the old silence timeout")
    print("PASS local Smart Turn: kept the thinking pause and ended the complete question early")
}

@available(macOS 26, *)
func auditDelegate(_ root: String) {
    let folder = URL(fileURLWithPath: root)
    let path = folder.appendingPathComponent("current.json")
    try! Data(#"{"messages":[{"speaker":"You","text":"Review both paths."}]}"#.utf8).write(to: path)
    let chat = VoiceConversation(cli: "/usr/bin/false", saveURL: path)
    let request = "Check delivery.\nInclude retries."
    let call: [String:Any] = ["description":"T3 · Check delivery.", "provider":"t3", "request":request, "link":"t3code://example"]
    for id in ["first", "second", "interrupted"] {
        chat.event(["ToolStarted":["id":id, "input":call]])
    }
    var answer = call; answer["aggregatedOutput"] = "First answer"
    chat.event(["ToolCompleted":["id":"first","output":answer,"failed":false]])
    let index = try! JSONSerialization.jsonObject(with: Data(contentsOf:path)) as! [String:Any]
    let notebook = folder.appendingPathComponent((index["selected"] as! String) + ".agent.jsonl")
    try! Data(#"{"role":"tool","name":"delegate","toolCallId":"second","content":"Recovered answer","failed":false}"#.appending("\n").utf8).write(to:notebook)
    let reopened = VoiceConversation(cli: "/usr/bin/false", saveURL: path)
    precondition(reopened.tools.count == 3)
    for (id, value) in [("first","First answer"), ("second","Recovered answer"), ("interrupted","Interrupted")] {
        let row = reopened.tools[id]!
        reopened.showTool(row)
        func fields(_ view: NSView) -> [NSTextField] {
            (view as? NSTextField).map { [$0] } ?? view.subviews.flatMap(fields)
        }
        let group = row.superview as! NSStackView
        let labels = fields(group.arrangedSubviews[1])
        precondition(labels.contains { $0.stringValue == request } && labels.contains { $0.stringValue.contains(value) })
        precondition(labels.contains { $0.attributedStringValue.length > 0 && $0.attributedStringValue.attribute(.link, at: 0, effectiveRange: nil) != nil })
        reopened.showTool(row); precondition(group.arrangedSubviews.count == 1)
    }
    print("PASS native subagent request, response, recovery and interrupted rows")
}

@available(macOS 26, *)
func auditInterruptedChat(_ root: String) {
    let dir = URL(fileURLWithPath: root)
    let path = dir.appendingPathComponent(UUID().uuidString).appendingPathComponent("current.json")
    let cli = ProcessInfo.processInfo.environment["HEY_BOSS_CLI_PATH"]!
    let chat = VoiceConversation(cli: cli, saveURL: path)
    func playback() -> ReviewAudio {
        let voice = ReviewAudio()
        voice.engine.attach(voice.player)
        voice.engine.connect(voice.player, to: voice.engine.mainMixerNode, format: nil)
        voice.engine.mainMixerNode.outputVolume = 0
        try! voice.engine.start()
        return voice
    }
    let voice = playback()
    func wait(_ label: String, _ done: () -> Bool) {
        let deadline = Date().addingTimeInterval(90)
        while !done(), Date() < deadline { RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.01)) }
        precondition(done(), "Timed out at " + label + ": " + chat.status.stringValue)
    }
    chat.connect(voice); chat.append("Read this.", from: "You"); chat.state(.thinking, "Thinking…")
    let answer = "First we check the device and operating system, then compare browser versions and network settings before trying the same action again. The secret unused tail is pineapple."
    chat.event(["TurnCompleted": ["status": "Completed", "output": answer]])
    wait("first word in playback") {
        let row = chat.rows.last!.attributedStringValue
        return row.length > 0 && row.attribute(.backgroundColor, at: 0, effectiveRange: nil) != nil
    }
    chat.receive(.candidate)
    precondition(voice.player.isPlaying && voice.player.volume < 0.5 && chat.recording == nil)
    RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.35))
    precondition(voice.player.volume == 1 && chat.phase == .speaking, "A false start must restore the same passage")
    chat.receive(.candidate); chat.receive(.began)
    precondition(voice.player.isPlaying && voice.player.volume < 0.3 && chat.phase == .recording,
                 "Speech onset should lower the explanation, not stop it")
    chat.receive(.pcm(Data(count: 32000)))
    precondition(voice.player.isPlaying, "Buffered preroll must not count as sustained live speech")
    RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.35))
    precondition(voice.player.volume < 0.3, "A confirmed interruption must supersede tentative volume restoration")
    chat.receive(.candidate)
    precondition(voice.player.isPlaying, "A short acknowledgment must not pause playback")
    chat.receive(.candidate)
    precondition(!voice.player.isPlaying, "Sustained speech must stop playback without waiting for transcription")
    chat.receive(.ended)
    wait("noise decoded") { chat.phase != .decoding }
    precondition(chat.phase == .speaking && voice.player.isPlaying && voice.player.volume == 1 && chat.conversationHistory.count == 2, "An empty interruption must resume the same reply at full volume")
    let ack = try! Data(contentsOf: dir.appendingPathComponent("ack.pcm"))
    chat.receive(.began)
    for offset in stride(from: 0, to: ack.count, by: 640) {
        chat.receive(.pcm(ack.subdata(in: offset..<min(ack.count, offset + 640))))
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.018))
    }
    precondition(chat.phase == .recording && chat.conversationHistory.count == 2, "Never act on a partial transcript")
    chat.receive(.ended)
    wait("spoken acknowledgment") { chat.phase != .decoding }
    precondition(chat.phase == .speaking && voice.player.isPlaying && chat.conversationHistory.count == 2,
                 "Yeah during an explanation must resume the same passage")
    precondition(!VoiceConversation.acknowledgment("Yeah", during: "Would you like me to continue?"))
    precondition(!VoiceConversation.acknowledgment("Okay", during: "Please confirm the deployment"))
    precondition(!VoiceConversation.acknowledgment("Yeah", during: "Which option should we use"))
    precondition(VoiceConversation.acknowledgment("Mm-hmm", during: answer))
    precondition(VoiceConversation.acknowledgment("Yeah, exactly", during: answer))
    precondition(VoiceConversation.acknowledgment("Exactly", during: answer))
    precondition(!VoiceConversation.acknowledgment("Okay, wait.", during: answer))
    precondition(VoiceConversation.acknowledgment("Okay", during: answer))
    precondition(!VoiceConversation.acknowledgment(["Only after switching accounts.", "Okay"].joined(separator: "\n"), during: answer),
                 "An acknowledgment tail after a substantive completed segment must keep the reply paused")
    chat.receive(.candidate)
    for name in ["first", "second"] {

        chat.receive(.began)
        precondition(chat.phase == .recording, "New speech must be accepted during transcription")
        chat.receive(.pcm(try! Data(contentsOf: dir.appendingPathComponent(name + ".pcm"))))
        chat.receive(.ended)
    }
    wait("both transcriptions") { chat.conversationHistory.filter { $0["role"] == "user" }.count == 2 }
    let correction = chat.rows.last!.stringValue.lowercased()
    guard let mobile = correction.range(of: "mobile"), let account = correction.range(of: "account"), mobile.lowerBound < account.lowerBound else {
        preconditionFailure("Expected both corrections in order, got: " + correction)
    }
    let sent = chat.conversationHistory.last!["content"]!
    precondition(sent.contains("First") && !sent.contains("pineapple"))
    let reopened = VoiceConversation(cli: cli, saveURL: path)
    precondition(reopened.conversationHistory.last?["content"] == sent)
    let folder = path.deletingLastPathComponent()
    wait("agent accepted the correction and playback cutoff") {
        guard let file = try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil).first(where: { $0.lastPathComponent.hasSuffix(".agent.jsonl") }),
              let data = try? Data(contentsOf: file) else { return false }
        let history = data.split(separator: 10).compactMap { try? JSONSerialization.jsonObject(with: Data($0)) as? [String: Any] }
        return history.contains { row in
            guard row["role"] as? String == "user", let content = row["content"] as? String,
                  content.hasPrefix("Observed pre-focus desktop context: "), let separator = content.range(of: "\n\n") else { return false }
            return content[separator.upperBound...] == sent
        }
    }
    chat.stop("Done")
    chat.connect(playback())
    chat.respond("First correction before acceptance."); chat.receive(.began)
    chat.receive(.pcm(try! Data(contentsOf: dir.appendingPathComponent("second.pcm")))); chat.receive(.ended)
    wait("new speech before previous turn was accepted") { chat.conversationHistory.last?["content"]?.contains("Previous user turn:") == true }
    precondition(chat.conversationHistory.last!["content"]!.contains("First correction before acceptance."))
    chat.stop("Done")
    print("PASS: both interruptions transcribed in order; playback cutoff survives reopening")
}

@available(macOS 26, *)
func auditContinuousRecording(_ root: String) {
    let limit = 32000 * 120
    var input = Data()
    let pattern = Data((0..<4096).map { (index: Int) -> UInt8 in UInt8((index * 37 + index / 251) % 256) })
    while input.count < 2 * limit + 32000 { input.append(pattern) }
    input = Data(input.prefix(2 * limit + 32000))
    for (name, count, finish) in [("tail", input.count, "ended"), ("exact", limit, "ended"), ("two-exact", 2 * limit, "ended"),
                                  ("manual", limit, "manual"), ("two-manual", 2 * limit, "manual"),
                                  ("disconnected", limit, "disconnected"), ("two-disconnected", 2 * limit, "disconnected")] {
        let chat = VoiceConversation(cli: "/usr/bin/false", saveURL: URL(fileURLWithPath: root).appendingPathComponent(name + "/current.json"))
        // No microphone or model warm-up is needed to exercise detector delivery.
        chat.audio = ReviewAudio(); chat.state(.listening, "Listening")
        chat.receive(.began)
        chat.receive(.pcm(Data(input.prefix(limit - 640))))
        let preview = chat.previewID
        chat.receive(.pcm(input.subdata(in: (limit - 640)..<count)))
        precondition(chat.phase == .recording && chat.rows.isEmpty, "A chunk boundary must not submit the utterance")
        precondition(chat.previewID != nil && chat.previewID != preview && chat.previewText.isEmpty && !chat.previewPending,
                     "A chunk boundary must invalidate the previous preview and its callback")
        precondition(chat.recording == Data(input.prefix(count).suffix(count % limit)), "Keep every byte beyond the chunk boundary")
        var expected = Data(input.prefix(count))
        if name == "tail" {
            let tail = Data([0x12, 0x34, 0x56, 0x78])
            chat.receive(.pcm(tail)); expected.append(tail)
            precondition(chat.recording == Data(expected.suffix(32004)), "Continue accepting PCM without another began event")
        }
        switch finish {
        case "manual": chat.toggle()
        case "disconnected": chat.voiceFailed("Fixture microphone disconnected")
        default: chat.receive(.ended)
        }
        precondition(chat.recording == nil && chat.phase == .decoding,
                     "\(name): an empty tail must finish the utterance while completed chunks transcribe")
        ConversationPronunciation.queue.sync {}
        let folder = ConversationPronunciation.folder(chat.selected)
        let metadata = try! FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)
            .filter { $0.pathExtension == "json" }
            .map { try! JSONSerialization.jsonObject(with: Data(contentsOf: $0)) as! [String:Any] }
            .sorted { ($0["recorded_at"] as! Double) < ($1["recorded_at"] as! Double) }
        let chunks = metadata.map { Data((try! Data(contentsOf: URL(fileURLWithPath: $0["path"] as! String))).dropFirst(44)) }
        precondition(chunks.count == (expected.count + limit - 1) / limit, "An exact endpoint must not retain an empty clip")
        precondition(chunks.allSatisfy { !$0.isEmpty && $0.count <= limit }, "Bound each recognition clip to two minutes")
        precondition(chunks.reduce(into: Data()) { $0.append($1) } == expected, "Segmentation dropped, repeated or reordered PCM")
        chat.stop("Done")
        try! ConversationPronunciation.remove(chat.selected)
    }
    for (name, count, succeeded) in [("zero-pcm", 0, false), ("completed", limit, true), ("two-completed", 2 * limit, true),
                                      ("failed", limit, false), ("two-failed", 2 * limit, false)] {
        let chat = VoiceConversation(cli: "/usr/bin/false", saveURL: URL(fileURLWithPath: root).appendingPathComponent(name + "/current.json"))
        let audio = ReviewAudio()
        chat.audio = audio; chat.state(.listening, "Listening")
        // Hold recognition while delivering PCM, then simulate chunks completing before disconnect.
        chat.transcriptionID = UUID()
        chat.receive(.began)
        if count > 0 { chat.receive(.pcm(Data(input.prefix(count)))) }
        precondition(chat.phase == .recording && chat.recording == Data() && chat.rows.isEmpty)
        precondition(chat.recordedClips.count == count / limit)
        for (index, clip) in chat.recordedClips.enumerated() {
            let text = "Completed chunk \(index + 1)."
            ConversationPronunciation.finish(clip.2, chat: chat.selected, transcript: succeeded ? text : nil, status: succeeded ? "complete" : "failed")
            if succeeded { chat.transcripts.append(text) }
            else { chat.append("Fixture transcription failed", from: "Conversation") }
        }
        chat.recordedClips.removeAll(); chat.transcriptionID = nil
        chat.voiceFailed("Fixture microphone disconnected")
        precondition(audio.stopped && chat.audio == nil && chat.recording == nil && chat.transcriptionID == nil)
        precondition(chat.phase == (succeeded ? .thinking : .idle), "\(name): disconnect must preserve synchronous finalization")
        precondition(chat.status.stringValue == (succeeded ? "Thinking…" : "Microphone off"), "\(name): disconnect must preserve the final status")
        let sent = chat.conversationHistory.filter { $0["role"] == "user" }
        precondition(sent.count == (succeeded ? 1 : 0), "\(name): only successful transcription should submit a turn")
        if succeeded {
            precondition(sent[0]["content"] == (1...(count / limit)).map { "Completed chunk \($0)." }.joined(separator: "\n"))
        } else {
            precondition(chat.rows.count == count / limit, "\(name): retain transcription failures without an empty user turn")
        }
        chat.voiceFailed("Repeated disconnect")
        precondition(chat.phase == (succeeded ? .thinking : .idle) && chat.conversationHistory.filter { $0["role"] == "user" }.count == sent.count)
        chat.stop("Done")
        try! ConversationPronunciation.remove(chat.selected)
    }
    print("PASS continuous recording: byte-exact chunks, live tail, exact endpoints and synchronous disconnect completion")
}

@available(macOS 26, *)
func auditConversation(_ root: String) {
    auditContinuousRecording(root)

    let cli = ProcessInfo.processInfo.environment["HEY_BOSS_CLI_PATH"]!
    let measured = "Use a ¼-inch bit and 5/16\" coils.", reading = ReaderVoice.spokenMeasurements(measured)
    precondition(reading.text == "Use a one quarter inch bit and 5 over 16 inch coils.")
    let shown = ReaderVoice.wordTimings(measured, [("use", 0), ("inch", 30), ("coils", 80)], frames: 90, fractions: reading.fractions)
    precondition(shown.map { (measured as NSString).substring(with: $0.1) } == ["Use", "a", "¼", "inch", "bit", "and", "5/16", "coils"])
    precondition(ReaderVoice.spokenMeasurements("Mix 1 1/2 tsp cumin into 1¼ cups.").text == "Mix 1 and a half teaspoons cumin into 1 and a quarter cups.")
    precondition(ReaderVoice.spokenMeasurements("White acrylic is 3 mm / 1⁄8\" thick.").text == "White acrylic is 3 mm / one eighth inch thick.")
    let literal = #"Meet on 1/4 in Madrid. Read "/etc/1/4-inch/file" and "scheduled on 1/4"."#
    precondition(ReaderVoice.spokenMeasurements(literal).text == literal)
    let line = "Cut the pocket. Use the saw."
    let times = ReaderVoice.wordTimings(line, [("cut", 5), ("pocket.", 30), ("use", 46), ("the", 66), ("saw.", 78)], frames: 90, fractions: [])
    precondition(times.map { (line as NSString).substring(with: $0.1) } == ["Cut", "the", "pocket", "Use", "the", "saw"])
    precondition(times[0].0 == 5 && (6..<30).contains(times[1].0) && times.dropFirst(2).map(\.0) == [30, 46, 66, 78],
                 "The omitted first article must not steal the timestamp of the second one")
    func pipeCount() -> Int {
        var files = [proc_fdinfo](repeating: proc_fdinfo(), count: Int(proc_pidinfo(getpid(), PROC_PIDLISTFDS, 0, nil, 0)) / MemoryLayout<proc_fdinfo>.stride)
        let bytes = files.withUnsafeMutableBytes { proc_pidinfo(getpid(), PROC_PIDLISTFDS, 0, $0.baseAddress, Int32($0.count)) }
        return files.prefix(Int(bytes) / MemoryLayout<proc_fdinfo>.stride).filter { $0.proc_fdtype == PROX_FDTYPE_PIPE }.count
    }
    let beforeVoice = pipeCount()
    let stoppedAudio = ReviewAudio()
    _ = try! stoppedAudio.listen(cli: cli); stoppedAudio.readerVoice = ReaderVoice(); stoppedAudio.stop()
    let releaseDeadline = Date().addingTimeInterval(5)
    while pipeCount() > beforeVoice && Date() < releaseDeadline { RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.02)) }
    precondition(pipeCount() <= beforeVoice, "Stopping voice must close the detector and speech pipes without waiting for a window event")
    let saved = URL(fileURLWithPath: root).appendingPathComponent("chat.json")
    let ui = VoiceConversation(cli: cli, saveURL: saved)
    ui.state(.thinking, "Thinking…")
    ui.event(["TextDelta": ["text": "A moat"]])
    precondition(ui.rows.last?.stringValue == "A moat", "Show typed replies before a paragraph or turn ends")
    ui.event(["TextDelta": ["text": " protects a castle."]])
    let flushDeadline = Date().addingTimeInterval(1)
    while ui.rows[0].stringValue != "A moat protects a castle." && Date() < flushDeadline {
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.02))
    }
    precondition(ui.rows[0].stringValue == "A moat protects a castle.", "A provider pause must not leave its latest words hidden")
    ui.event(["TurnCompleted": ["status": "Completed", "output": "A moat protects a castle."]])
    precondition(ui.rows.count == 1 && ui.rows[0].stringValue == "A moat protects a castle.")
    ui.clearTurns()
    ui.window.orderBack(nil)
    ui.append("[Read more](https://example.com)", from: "Hey Boss")
    ui.rows[0].selectText(nil)
    let selected = ui.rows[0].currentEditor() as! NSTextView
    precondition((selected.attributedString().attribute(.link, at: 0, effectiveRange: nil) as? URL)?.absoluteString == "https://example.com", "The field editor must preserve citation destinations")
    ui.window.makeFirstResponder(nil); ui.clearTurns()
    ui.append("1. Run the code:\n\n   ````text\n   if ready:\n       print(\"**ok**\")\n   ```\n   ````\nDone.", from: "Hey Boss")
    let code = ui.rows[0].attributedStringValue
    precondition(code.string == "1. Run the code:\n\nif ready:\n    print(\"**ok**\")\n```\nDone.")
    let word = (code.string as NSString).range(of: "print")
    precondition((code.attribute(.font, at: word.location, effectiveRange: nil) as? NSFont)?.fontDescriptor.symbolicTraits.contains(.monoSpace) == true)
    ui.clearTurns()
    for i in 1...24 { ui.append("Earlier message \(i)", from: "You") }
    ui.event(["TextDelta": ["text": "Reading position"]])
    precondition(ui.turns.bounds.maxY <= ui.scroll.documentVisibleRect.maxY + 2, "Follow incoming text while at the end")
    ui.scroll.contentView.scroll(to: .zero); ui.scroll.reflectScrolledClipView(ui.scroll.contentView)
    precondition(ui.turns.bounds.height > ui.scroll.documentVisibleRect.height * 2)
    ui.event(["Message": ["text": "Reading position stays here."]])
    precondition(ui.scroll.documentVisibleRect.minY < 2, "Streaming must not pull you away from an earlier message")
    ui.clearTurns()
    do {
        let ui = VoiceConversation(cli: cli, saveURL: saved.deletingLastPathComponent().appendingPathComponent("composer/current.json"))
        ui.window.orderBack(nil)
        ui.window.makeFirstResponder(ui.input)
        let composer = ui.input.currentEditor() as! NSTextView
        let lineHeight = ui.input.bounds.height
        let draft = String(repeating: "draft ", count: 36)
        composer.insertText(draft, replacementRange: NSRange(location: NSNotFound, length: 0))
        ui.window.setContentSize(NSSize(width: 410, height: 490))
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.1))
        let narrowHeight = ui.input.bounds.height
        ui.window.setContentSize(NSSize(width: 860, height: 610))
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.1))
        precondition(narrowHeight > ui.input.bounds.height && narrowHeight > lineHeight, "A draft must wrap to fit the composer and shrink again when widened")
        composer.selectAll(nil); composer.deleteBackward(nil)
        composer.insertText("First line", replacementRange: NSRange(location: NSNotFound, length: 0))
        func pressReturn(_ flags: NSEvent.ModifierFlags) {
            ui.window.sendEvent(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: flags, timestamp: 0, windowNumber: ui.window.windowNumber, context: nil, characters: "\r", charactersIgnoringModifiers: "\r", isARepeat: false, keyCode: 36)!)
        }
        pressReturn(.shift)
        composer.insertText("Second line", replacementRange: NSRange(location: NSNotFound, length: 0))
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.1))
        ui.window.contentView?.layoutSubtreeIfNeeded()
        precondition(ui.rows.isEmpty && composer.string == "First line\nSecond line" && ui.input.bounds.height >= lineHeight, "Shift-Return must insert a newline without sending")
        pressReturn(.shift)
        composer.insertText("Third line", replacementRange: NSRange(location: NSNotFound, length: 0))
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.1))
        precondition(ui.input.bounds.height > lineHeight, "A multiline draft must grow beyond the Notebook's minimum height")
        pressReturn([])
        precondition(ui.rows.first?.stringValue == "First line\nSecond line\nThird line")
        ui.window.close()
    }
    let captured = "## Grocery list\nThe fruit on this page is pineapple."
    ui.openWithContext(source: "Test Editor", text: captured)
    precondition(!ui.window.isVisible && ui.voiceStatus["active"] as? Bool == true && ui.contextChip.title == "Test Editor", "Hyper-M must attach context and start in the pill without opening the transcript")
    precondition(ui.phase == .starting)
    ui.toggle() // The fixture supplies the microphone below.
    let audio = ReviewAudio()
    audio.engine.attach(audio.player)
    audio.engine.connect(audio.player, to: audio.engine.mainMixerNode, format: nil)
    audio.engine.mainMixerNode.outputVolume = 0
    try! audio.engine.start()
    audio.conversation = true
    let writer = try! audio.listen(cli: cli)
    ui.connect(audio)
    let preRoll = Data(repeating: 1, count: 640 * 20)
    func wait(_ step: String, _ check: () -> Bool) {
        let deadline = Date().addingTimeInterval(70)
        while !check(), Date() < deadline { RunLoop.current.run(until: Date().addingTimeInterval(0.02)) }
        precondition(check(), "\(step): \(ui.status.stringValue)")
    }
    do {
        let chat = VoiceConversation(cli: cli, saveURL: saved.deletingLastPathComponent().appendingPathComponent("typed-while-recording/current.json"))
        let mic = ReviewAudio(); chat.connect(mic); chat.receive(.began); chat.receive(.pcm(preRoll))
        chat.input.stringValue = " "; chat.sendTyped()
        precondition(chat.phase == .recording && chat.recording == preRoll && chat.rows.isEmpty)
        chat.input.stringValue = "Guys, this is interstellar."
        chat.controlTextDidChange(Notification(name: NSControl.textDidChangeNotification, object: chat.input))
        chat.send.performClick(nil); chat.receive(.ended)
        precondition(chat.rows.first?.stringValue == "Guys, this is interstellar." && chat.phase == .thinking && chat.recording == nil, "Send the typed correction instead of the unfinished recording")
        precondition(chat.audio === mic && !mic.stopped && chat.input.stringValue.isEmpty)
        chat.window.close()
    }
    do {
        let chat = VoiceConversation(cli: cli, saveURL: saved.deletingLastPathComponent().appendingPathComponent("lost-mic/current.json"))
        let mic = ReviewAudio(), reason = "Speech detector disconnected."
        chat.connect(mic); chat.state(.thinking, "Thinking…")
        chat.event(["TextDelta": ["text": "A moat"]])
        chat.voiceFailed(reason)
        precondition(mic.stopped && chat.audio == nil && chat.phase == .thinking && chat.rows.last?.stringValue == "A moat", "Losing the microphone must leave the written reply running")
        chat.event(["TurnCompleted": ["status": "Completed", "output": "A moat protects a castle."]])
        precondition(chat.phase == .idle && chat.rows.map(\.stringValue) == ["A moat protects a castle."])
        let next = ReviewAudio(); chat.connect(next); chat.receive(.began)
        chat.receive(.pcm(try! Data(contentsOf: URL(fileURLWithPath: root).appendingPathComponent("second.pcm"))))
        chat.receive(.ended); chat.voiceFailed(reason)
        precondition(next.stopped && chat.phase == .decoding)
        wait("finish submitted dictation with the microphone off") { chat.phase == .idle }
        precondition(chat.audio == nil && chat.rows.count == 3 && chat.rows[1].stringValue.localizedCaseInsensitiveContains("fruit"))
        chat.window.close()
    }
    do {
        let preparing = VoiceConversation(cli: cli, saveURL: saved.deletingLastPathComponent().appendingPathComponent("preparing/current.json"))
        let voice = ReviewAudio(); preparing.connect(voice)
        preparing.state(.thinking, "Thinking…")
        preparing.event(["TurnCompleted": ["status": "Completed", "output": captured]])
        precondition(preparing.phase == .thinking && !preparing.listenNext.isHidden)
        preparing.listenNext.performClick(nil)
        precondition(preparing.phase == .listening && preparing.audio === voice && preparing.rows.last?.stringValue.contains("pineapple") == true)
        preparing.respond("Hello"); preparing.input.stringValue = "Follow-up draft"
        preparing.controlTextDidChange(Notification(name: NSControl.textDidChangeNotification, object: preparing.input))
        precondition(!preparing.listenNext.isHidden && preparing.listenNext.accessibilityLabel() == "Speak now" && preparing.send.isEnabled && preparing.send.toolTip == "Queue message")
        preparing.receive(.began); preparing.receive(.pcm(preRoll))
        precondition(preparing.phase == .recording && preparing.recording == preRoll && preparing.audio === voice && !voice.stopped && preparing.reply != nil,
                     "Keep the pending reply until the interruption is transcribed")
        precondition(preparing.input.stringValue == "Follow-up draft" && preparing.rows.last?.stringValue == "Hello")
        preparing.window.close()
    }
    do {
        let chat = VoiceConversation(cli: cli, saveURL: saved.deletingLastPathComponent().appendingPathComponent("accept/current.json"))
        chat.selectDirectory(saved.deletingLastPathComponent())
        let voice = ReviewAudio(); chat.connect(voice); chat.state(.thinking, "Thinking…")
        chat.event(["Session": ["id": "folder-fixture"]])
        precondition(chat.listenNext.isHidden, "A thread ID by itself can still refer to an empty conversation")
        chat.event(["Session": ["id": "folder-fixture", "accepted": true]])
        precondition(!chat.listenNext.isHidden && chat.listenNext.accessibilityLabel() == "Speak now")
        chat.listenNext.performClick(nil)
        precondition(chat.phase == .listening && chat.audio === voice)
        chat.window.close()
    }
    do {
        let url = saved.deletingLastPathComponent().appendingPathComponent("failed/current.json")
        let chat = VoiceConversation(cli: cli, saveURL: url), voice = ReviewAudio()
        let capture = VoiceConversation.Capture(source: "Test Editor", text: captured)
        chat.selectDirectory(nil, capture: capture); chat.connect(voice); chat.respond("Hello")
        chat.reply!.cancel()
        chat.generationFailed(StorageError(description: "Sol couldn’t finish this reply."))
        precondition(chat.rows.last!.stringValue.contains("couldn’t finish") && chat.audio === voice)
        chat.window.close()
        let reopened = VoiceConversation(cli: cli, saveURL: url)
        precondition(reopened.input.stringValue == "Hello" && !reopened.contextChip.isHidden)
        precondition(reopened.rows.map(\.stringValue) == chat.rows.map(\.stringValue))
        let history = reopened.conversationHistory
        precondition(history.count == 1 && history[0]["role"] == "user" && history[0]["content"]!.contains(captured.components(separatedBy: .newlines).last!))
    }
    // Hold back completion: a real Supertonic word must light up before
    // the second paragraph or the final Codex message has arrived.
    ui.event(["TextDelta": ["text": "Read [the guide. It"]])
    precondition(ui.rows.isEmpty, "Wait for an unfinished Markdown link")
    ui.event(["Message": ["text": ""]])
    let playbackStarted = audio.playbackStarted
    var playedPassages = 0
    audio.playbackStarted = { playedPassages += 1; playbackStarted() }
    ui.append("Read the reply", from: "You"); ui.state(.thinking, "Thinking…")
    let opening = "Meet Dr. Rose at noon."
    let first = opening + " The **early words** can play while the rest is still arriving."
    ui.event(["TextDelta": ["text": "Meet Dr. "]])
    ui.event(["TextDelta": ["text": "Rose at noon. "]])
    precondition(ui.rows.count == 1)
    ui.event(["TextDelta": ["text": "The "]])
    func highlighted() -> String? {
        let text = ui.rows.last!.attributedStringValue
        var result: String?
        text.enumerateAttribute(.backgroundColor, in: NSRange(location: 0, length: text.length)) { color, range, _ in
            if color != nil { result = (text.string as NSString).substring(with: range) }
        }
        return result
    }
    wait("first streamed word") { ui.phase == .speaking && highlighted() != nil }
    precondition(ui.caption.isVisible && !ui.caption.isKeyWindow && ui.caption.line.stringValue.contains(highlighted()!))
    precondition(!ui.listenNext.isHidden && ui.listenNext.accessibilityLabel() == "Speak now")
    precondition(ui.send.isEnabled && ui.send.toolTip == "Stop reply", "An empty draft offers Stop during playback")
    ui.input.stringValue = "Follow-up draft"
    ui.controlTextDidChange(Notification(name: NSControl.textDidChangeNotification, object: ui.input))
    precondition(ui.send.isEnabled && ui.send.toolTip == "Queue message", "Typed input queues during a reply")
    precondition(ui.meter.phase == .speaking && audio.readerVoice != nil && ui.rows.last!.stringValue == opening)
    ui.event(["TextDelta": ["text": "**early words** can play while the rest is still arriving.\n\nAnother paragraph"]])
    precondition(ui.rows.last!.stringValue.contains("The early words"))
    let repeatedList = String(repeating: "* Apples\n* Oranges\n", count: 12)
    let numbered = (1...21).map { "\($0). " + ["Pears", "Limes", "Plums"][($0-1)%3] }.joined(separator: "\n")
    let table = "\n| Part | Use |\n|---|---|\n| Servo | Gate |\n```markdown\n|---|---|\n```\n"
    let digits = String(repeating: "7", count: 513)
    let full = first + "\n\nAnother paragraph\n\n" + repeatedList + numbered + table + "Last line.\nID " + digits + "\nDone."
    ui.event(["TextDelta": ["text": "\n\n"]])
    wait("next paragraph while streaming") { ui.rows.last!.stringValue.hasSuffix("Another paragraph") }
    ui.event(["Message": ["text": full]])
    ui.event(["TurnCompleted": ["status": "Completed", "output": full]])
    precondition(ui.listenNext.accessibilityLabel() == "Speak now")
    precondition(ui.send.isEnabled && ui.send.toolTip == "Queue message", "A typed follow-up preserves remaining playback once the answer is complete")
    ui.input.stringValue = ""
    ui.controlTextDidChange(Notification(name: NSControl.textDidChangeNotification, object: ui.input))
    wait("second paragraph highlight") { highlighted() == "Another" }
    wait("table header") { highlighted() == "Part" }
    let atHeader = playedPassages
    wait("distinct text after repeated bullets") { highlighted() == "Last" }
    precondition(playedPassages - atHeader == 3, "Speak the table contents and literal code, not the table divider")
    let throughList = playedPassages
    wait("speak the repeat count and highlight its full numeric value") { highlighted() == digits }
    wait("keep the text following the long number") { highlighted() == "Done" }
    wait("all streamed speech drained") { ui.phase == .listening }
    precondition(!ui.caption.isVisible)
    precondition(highlighted() == nil && ui.rows.count == 2 && ui.rows.last!.stringValue.hasSuffix(digits + "\nDone."))
    let visible = ui.rows.last!.stringValue
    precondition(visible.components(separatedBy: "•  Apples").count == 13 && visible.contains("21. Plums") && throughList < 29, "Keep the full list visible without repeatedly speaking the same items")
    audio.playbackStarted = playbackStarted
    let microphone = DispatchQueue(label: "conversation-audit.microphone")
    func feed(_ name: String, finishManually: Bool = false) {
        let pcm = try! Data(contentsOf: URL(fileURLWithPath: root).appendingPathComponent(name + ".pcm"))
        microphone.async {
            var frames = Data(count: 12800); frames.append(pcm)
            if !finishManually { frames.append(Data(count: 112000)) }
            for index in stride(from: 0, to: frames.count, by: 640) {
                try! writer.write(contentsOf: frames[index..<min(index + 640, frames.count)])
                Thread.sleep(forTimeInterval: 0.019)
            }
            if finishManually { DispatchQueue.main.async {
                precondition(ui.phase == .recording && ui.meter.accessibilityLabel() == "Send voice message")
                ui.meter.performClick(nil)
                precondition(ui.phase == .decoding && ui.audio === audio)
                ui.receive(.ended)
            } }
        }
    }
    precondition(ui.phase == .listening && ui.audio === audio && !ui.contextChip.isHidden)
    feed("first")
    wait("first spoken reply") { ui.phase == .speaking && audio.player.isPlaying && !ui.listenNext.isHidden && ui.listenNext.accessibilityLabel() == "Speak now" }
    precondition(ui.rows[2].stringValue.lowercased().hasPrefix("so") && ui.rows[2].stringValue.localizedCaseInsensitiveContains("fruit"), "A thinking pause after So must not cut off the question")
    ui.listenNext.performClick(nil)
    precondition(ui.phase == .listening && ui.audio === audio && !audio.player.isPlaying)
    // Hold a streamed reply open long enough to speak over it.
    ui.input.stringValue = "Tell me more."; ui.sendTyped(); ui.reply?.cancel()
    let pending = try! ui.phone(JSONDecoder().decode(PhoneRequest.self, from: Data(#"{"action":"state"}"#.utf8)))
    ui.event(["InputAccepted": ["message": pending["turn"] as! String]])
    ui.event(["TextDelta": ["text": "Here is a longer sentence that should stop as soon as you speak over it. There is more to come."]])
    wait("playing the unfinished reply") { ui.phase == .speaking && audio.player.isPlaying }
    ui.receive(.candidate)
    precondition(audio.player.isPlaying && ui.recording == nil, "Tentative noise must leave playback alone")
    feed("second", finishManually: true)
    wait("speech interrupts playback") { ui.phase == .recording && !audio.player.isPlaying }
    precondition(!audio.player.isPlaying && ui.audio === audio, "Pause while the interruption is being verified")
    wait("remembered spoken reply") { ui.phase == .speaking && audio.player.isPlaying }
    precondition(ui.rows[ui.rows.count - 2].stringValue.localizedCaseInsensitiveContains("which fruit"), "Keep the opening words of an interruption")
    precondition(ui.rows.last!.stringValue.localizedCaseInsensitiveContains("pineapple"), ui.rows.map(\.stringValue).description)
    precondition(!ui.window.isVisible, "A spoken reply must keep the transcript hidden")
    ui.show(); ui.window.contentView?.layoutSubtreeIfNeeded()
    precondition(ui.meter.accessibilityLabel() == "Stop voice" && ui.turns.bounds.width > 320)
    precondition(ui.status.stringValue == "Speaking" && ui.meter.accessibilityValue() as? String == "Speaking")
    // Playback can begin before the fixture finishes writing its trailing silence.
    microphone.sync {}
    ui.window.close()
    precondition(!ui.rows.isEmpty && ui.meter.accessibilityLabel() == "Start voice")
    precondition(audio.stopped && ui.audio == nil && ui.reply == nil)
    let resumed = VoiceConversation(cli: cli, saveURL: saved)
    resumed.show()
    wait("reopened transcript") { resumed.window.isVisible }
    while let earlier = resumed.turns.arrangedSubviews.first as? NSButton { earlier.performClick(nil) }
    precondition(resumed.rows.count == ui.rows.count)
    let sentCard = resumed.rows[2].superview!
    let attachment = sentCard.subviews.compactMap { $0 as? NSButton }.first!
    precondition(attachment.title.contains("Test Editor") && attachment.bounds.width > 0)
    let preview = sentCard.subviews.compactMap { $0 as? NSTextField }.first { $0.stringValue == captured }!
    preview.scrollToVisible(preview.bounds)
    precondition(preview.visibleRect.height > 0)
    attachment.performClick(nil)
    let sheet = resumed.window.attachedSheet!
    func showsCapture(_ view: NSView) -> Bool {
        (view as? NSTextView)?.string == captured || view.subviews.contains(where: showsCapture)
    }
    precondition(showsCapture(sheet.contentView!), "Saved attachment must open with exact line breaks")
    resumed.window.endSheet(sheet)
    resumed.input.stringValue = "Which fruit did I mention earlier? Answer in one word."
    resumed.sendTyped()
    wait("voice to keyboard after reopening") { resumed.phase == .idle }
    precondition(resumed.rows.last!.stringValue.localizedCaseInsensitiveContains("pineapple"))
    let originalHistory = resumed.rows.map(\.stringValue)
    let oldAudio = ReviewAudio(); resumed.connect(oldAudio)
    resumed.openWithContext(source: "Another Window", text: "Different contents.")
    precondition(oldAudio.stopped && resumed.phase == .starting && resumed.contextChip.title == "Another Window")
    precondition(!resumed.window.isVisible && resumed.rows.isEmpty && resumed.historyList.numberOfRows == 1)
    resumed.show()
    wait("show before pressing Escape") { resumed.window.isVisible }
    let escape = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: resumed.window.windowNumber, context: nil, characters: "\u{1b}", charactersIgnoringModifiers: "\u{1b}", isARepeat: false, keyCode: 53)!
    resumed.window.sendEvent(escape)
    precondition(resumed.phase == .idle && resumed.audio == nil && resumed.window.isVisible)
    let cancelled = ReviewAudio(); resumed.connect(cancelled)
    resumed.receive(.began); resumed.receive(.pcm(Data(count: 32000 * 72)))
    precondition(resumed.phase == .recording, "A long spoken question must keep recording past the first minute")
    resumed.input.stringValue = "Typed draft"; resumed.window.makeFirstResponder(resumed.input)
    resumed.window.sendEvent(escape); resumed.receive(.ended)
    precondition(cancelled.stopped && resumed.recording == nil && resumed.phase == .idle && resumed.rows.isEmpty)
    precondition(resumed.window.isVisible && resumed.input.stringValue == "Typed draft" && resumed.contextChip.title == "Another Window")
    let transcribing = ReviewAudio(); resumed.connect(transcribing)
    resumed.receive(.began); resumed.receive(.pcm(Data(count: 640))); resumed.receive(.ended)
    precondition(resumed.phase == .decoding)
    resumed.window.sendEvent(escape)
    RunLoop.main.run(until: Date().addingTimeInterval(0.3))
    precondition(transcribing.stopped && resumed.reply == nil && resumed.phase == .idle && resumed.rows.isEmpty)
    resumed.input.stringValue = "Hello"; resumed.sendTyped(); wait("second chat") { resumed.phase == .idle }
    precondition(resumed.historyList.numberOfRows == 2)
    resumed.input.stringValue = "First line\nSecond line"
    resumed.window.close()
    let library = VoiceConversation(cli: cli, saveURL: saved); library.show()
    precondition(library.input.stringValue == "First line\nSecond line")
    library.historyList.selectRowIndexes(IndexSet(integer: 1), byExtendingSelection: false)
    while let earlier = library.turns.arrangedSubviews.first as? NSButton { earlier.performClick(nil) }
    precondition(library.rows.map(\.stringValue) == originalHistory && library.input.stringValue.isEmpty)
    library.input.stringValue = "Which fruit did I mention earlier? Answer in one word."
    library.sendTyped(); wait("recalled from sidebar") { library.phase == .idle }
    precondition(library.rows.last!.stringValue.localizedCaseInsensitiveContains("pineapple"))
    let prior = library.rows.map(\.stringValue), count = library.rows.count
    let question = "Can you tell me about Edge Compute?"
    library.input.stringValue = question; library.sendTyped()
    wait("partial answer to stop") { library.rows.count == count + 2 }
    precondition(library.phase == .thinking)
    let partial = library.rows.last!.stringValue
    library.window.sendEvent(escape)
    let stopped = VoiceConversation(cli: cli, saveURL: saved)
    while let earlier = stopped.turns.arrangedSubviews.first as? NSButton { earlier.performClick(nil) }
    precondition(stopped.rows.suffix(2).map(\.stringValue) == [partial, "Reply stopped before it finished."])
    precondition(stopped.rows.dropLast(3).map(\.stringValue) == prior)
    let history = stopped.conversationHistory
    precondition(history.suffix(2).map { $0["role"]! } == ["user", "assistant"])
    precondition(history[history.count - 2]["content"] == question && markdown(history.last!["content"]!, size: 15, color: .labelColor).string == partial)
    library.window.close()
    ui.newConversation()
    let fresh = ReviewAudio()
    ui.connect(fresh)
    ui.respond("Hello")
    precondition(ui.phase == .thinking)
    let interrupted = VoiceConversation(cli: cli, saveURL: saved)
    precondition(interrupted.rows.map(\.stringValue) == ["Hello"], "A submitted message must survive quitting before the model answers")
    ui.input.stringValue = "Follow-up draft"
    ui.window.sendEvent(escape)
    RunLoop.current.run(until: Date().addingTimeInterval(0.3))
    precondition(ui.phase == .idle && fresh.stopped && ui.rows.count == 1 && ui.input.stringValue == "Follow-up draft")
    let reopened = VoiceConversation(cli: cli, saveURL: saved)
    for chat in [interrupted, reopened] {
        let history = chat.conversationHistory
        precondition(history.last == ["role": "user", "content": "Hello"], "Keep an unanswered message available to Sol after relaunch")
    }
    precondition(reopened.input.stringValue == "Follow-up draft")
    print("PASS conversation: speech interrupted playback, the follow-up retained its opening words and context, and the microphone closed")
}
#endif
#if canImport(FoundationModels)
@available(macOS 26, *)
@MainActor func auditConversationCircuit(_ root: String) async {
    let folder = URL(fileURLWithPath: root)
    let source = try! String(contentsOfFile: "tests/fixtures/rc.falstad", encoding: .utf8)
    let bytes = Data(source.utf8), saved = folder.appendingPathComponent("current.json")
    try! Data(#"{"messages":[{"speaker":"You","text":"Circuit preview"}]}"#.utf8).write(to:saved)
    let ui = VoiceConversation(cli: ProcessInfo.processInfo.environment["HEY_BOSS_CLI_PATH"]!, saveURL: saved)
    ui.show(); ui.append("Show the RC filter", from: "You")
    let drawingStyle: [String:Any] = ["fontFamily":"Georgia", "ink":"#123456", "fill":"#abcdef", "paper":"#ffeedd", "strokeWidth":3, "roughness":1, "seed":42]
    ui.event(["ConversationMedia":["kind":"Falstad", "title":"RC filter", "data":bytes.base64EncodedString(), "drawingStyle":drawingStyle]])
    func web(_ card: ConversationMediaView) async -> WKWebView {
        let deadline = Date().addingTimeInterval(10)
        while Date() < deadline {
            if let view = card.subviews.compactMap({ $0 as? WKWebView }).first,
               (try? await view.evaluateJavaScript("!!document.querySelector('#circuit')?.shadowRoot?.querySelector('svg')")) as? Bool == true { return view }
            try! await Task.sleep(for: .milliseconds(30))
        }
        fatalError("Native circuit did not render: " + card.title.stringValue)
    }
    let view = await web(ui.media)
    func checkStyle(_ view: WKWebView) async {
        let forwarded = try! await view.evaluateJavaScript("window.circuitDrawingStyle") as? NSDictionary
        precondition(forwarded?.isEqual(to:drawingStyle) == true, "Native circuit forwards drawingStyle")
        let rendered = try! await view.evaluateJavaScript("document.querySelector('#circuit').shadowRoot.querySelector('svg').outerHTML") as! String
        precondition(rendered.contains("#123456") && rendered.contains("#ffeedd") && rendered.contains("Georgia"), "Native circuit mount applies drawingStyle: " + String(rendered.prefix(1600)))
    }
    await checkStyle(view)
    let deck = ConversationSlideView(frame:NSRect(x:0,y:0,width:960,height:540))
    _ = try! deck.load(JSONSerialization.data(withJSONObject:["markdown":"![Circuit](rc)", "assets":["rc":"data:application/x-falstad;base64," + bytes.base64EncodedString()], "drawingStyle":drawingStyle]))
    let embedded = deck.subviews.compactMap { $0 as? ConversationMediaView }.first!
    await checkStyle(await web(embedded))
    let svg = "document.querySelector('#circuit').shadowRoot.querySelector('svg').outerHTML"
    for _ in 0..<100 where !ui.window.occlusionState.contains(.visible) { try! await Task.sleep(for:.milliseconds(30)) }
    precondition(ui.window.occlusionState.contains(.visible), "Circuit audit window must be visible before checking animation")
    let first = try! await view.evaluateJavaScript(svg) as! String
    try! await Task.sleep(for: .milliseconds(250))
    let animated = try! await view.evaluateJavaScript(svg) as! String
    precondition(animated != first, "Circuit must animate in native WebKit")
    _ = try! await view.evaluateJavaScript("document.querySelector('#circuit').shadowRoot.querySelector('[data-play]').click()")
    let paused = try! await view.evaluateJavaScript(svg) as! String
    try! await Task.sleep(for: .milliseconds(150))
    let stopped = try! await view.evaluateJavaScript(svg) as! String
    precondition(stopped == paused, "Pause must stop native animation")
    let state = try! ui.phone(JSONDecoder().decode(PhoneRequest.self, from: Data(#"{"action":"state"}"#.utf8)))
    let visual = (state["visuals"] as! [[String:Any]]).last!
    let request = try! JSONDecoder().decode(PhoneRequest.self, from: JSONSerialization.data(withJSONObject:["action":"image","chat":state["chat"]!,"media":visual["id"]!,"preferSVG":true]))
    precondition(try! ui.phone(request)["falstad"] as? String == source, "Phone media keeps circuit source")
    precondition((visual["drawingStyle"] as? NSDictionary)?.isEqual(to:drawingStyle) == true)
    precondition((try! ui.phone(request)["drawingStyle"] as? NSDictionary)?.isEqual(to:drawingStyle) == true)
    await checkStyle(await web(ui.caption.media))
    let content = try! await SCShareableContent.currentProcess
    for (name,window) in [("native",ui.window as NSWindow),("caption",ui.caption.imagePanel as NSWindow)] {
        let filter = SCContentFilter(desktopIndependentWindow: content.windows.first { $0.windowID == UInt32(window.windowNumber) }!)
        let config = SCStreamConfiguration(); config.showsCursor = false; config.ignoreShadowsSingleWindow = true
        config.width = Int(window.frame.width); config.height = Int(window.frame.height)
        let image = try! await SCScreenshotManager.captureImage(contentFilter:filter,configuration:config)
        try! NSBitmapImageRep(cgImage:image).representation(using:.png,properties:[:])!.write(to:folder.appendingPathComponent(name+".png"))
    }
    ui.hideMedia();precondition(!ui.caption.imagePanel.isVisible)
    ui.window.orderOut(nil)
    let reopened = VoiceConversation(cli:ui.cli,saveURL:saved);reopened.show()
    let restored = await web(reopened.media)
    await checkStyle(restored)
    let restoredSource = try! await restored.evaluateJavaScript("document.querySelector('#circuit').shadowRoot.querySelector('pre').textContent") as? String
    precondition(restoredSource == source, "Reopened chat restores the original source")
    let sketch = ConversationMediaView(frame:NSRect(x:0,y:0,width:800,height:400))
    sketch.displayCircuit(bytes, title:"Gallery Ink", drawingStyle:DrawingStyle(["fontFamily":"Gallery Ink, Chalkboard SE, Bradley Hand, Segoe Print, Comic Sans MS, cursive"]))
    let sketchView = await web(sketch)
    let loadedFont = try! await sketchView.evaluateJavaScript("[...document.fonts].some(face=>face.family==='Gallery Ink' && face.status==='loaded')") as? Bool
    precondition(loadedFont == true, "Native circuit loads bundled Gallery Ink under its content security policy")
    let sketchSVG = try! await sketchView.evaluateJavaScript("document.querySelector('#circuit').shadowRoot.querySelector('svg').outerHTML") as! String
    precondition(sketchSVG.contains("Gallery Ink"), "Native circuit renders the sketch font")
    sketch.clear()
    reopened.window.close(); ui.window.close()
    print("Native circuit animation, pause, phone transport, persistence and rounded window screenshots passed")
}

@available(macOS 26, *)
@MainActor func auditConversationMedia(_ root: String) async {
    let folder = URL(fileURLWithPath: root)
    try! Data(#"{"messages":[{"text":"Read my diagram","speaker":"You"}]}"#.utf8).write(to: folder.appendingPathComponent("current.json"))
    let ui = VoiceConversation(cli: ProcessInfo.processInfo.environment["HEY_BOSS_CLI_PATH"]!, saveURL: folder.appendingPathComponent("current.json"))
    for window in [ui.window as NSWindow, ui.caption, ui.caption.imagePanel] {
        precondition(window.sharingType != .none, "Conversation windows must appear in screenshots")
    }
    let fixtures = try! JSONSerialization.jsonObject(with: Data(contentsOf: folder.appendingPathComponent("media.json"))) as! [[String: Any]]
    let original = ui.window.frame
    ui.append("Can you show me how it works?", from: "You")
    func snapshot(_ name: String) async {
        ui.window.displayIfNeeded()
        try! await Task.sleep(for: .milliseconds(500))
        let windows = try! await SCShareableContent.currentProcess.windows
        let filter = SCContentFilter(desktopIndependentWindow: windows.first { $0.windowID == UInt32(ui.window.windowNumber) }!)
        let config = SCStreamConfiguration(); config.showsCursor = false; config.ignoreShadowsSingleWindow = true
        config.width = Int(ui.window.frame.width); config.height = Int(ui.window.frame.height)
        let image = try! await SCScreenshotManager.captureImage(contentFilter: filter, configuration: config)
        // Check the canvas itself. An empty web surface still has a title and controls.
        let rect = ui.media.viewport.convert(ui.media.viewport.bounds.insetBy(dx: 12, dy: 12), to: nil)
        let crop = image.cropping(to: CGRect(x: rect.minX, y: ui.window.frame.height - rect.maxY, width: rect.width, height: rect.height))!
        let sample = CGContext(data: nil, width: 128, height: 96, bitsPerComponent: 8, bytesPerRow: 128, space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue)!
        sample.draw(crop, in: CGRect(x: 0, y: 0, width: 128, height: 96))
        let pixels = UnsafeBufferPointer(start: sample.data!.assumingMemoryBound(to: UInt8.self), count: 128 * 96)
        precondition(Int(pixels.max()!) - Int(pixels.min()!) > 40, name + " has a blank canvas")
        try! NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:])!.write(to: folder.appendingPathComponent(name + ".png"))
    }
    for (i, item) in fixtures.enumerated() {
        ui.window.appearance = NSAppearance(named: i.isMultiple(of: 2) ? .aqua : .darkAqua)
        if i == 0 { ui.window.orderOut(nil) }
        ui.event(["ConversationMedia": item])
        let phoneState = try! ui.phone(JSONDecoder().decode(PhoneRequest.self, from: Data(#"{"action":"state"}"#.utf8)))
        let visual = (phoneState["visuals"] as! [[String: Any]]).last!
        let request = try! JSONSerialization.data(withJSONObject: ["action":"image", "chat":phoneState["chat"]!, "media":visual["id"]!])
        let phoneImage = try! ui.phone(JSONDecoder().decode(PhoneRequest.self, from: request))
        precondition(!(phoneImage["png"] as! String).isEmpty)
        if item["kind"] as? String != "Image" { precondition(phoneImage["svg"] as? String == item["data"] as? String) }
        if i == 0 { precondition(!ui.window.isVisible, "Pill media must not open the transcript") }
        precondition(ui.caption.imagePanel.isVisible && !ui.caption.isVisible && !ui.caption.imagePanel.isKeyWindow)
        ui.window.orderFrontRegardless()
        precondition(ui.window.isVisible && !ui.media.isHidden && ui.media.title.stringValue == item["title"] as? String)
        precondition(ui.media.viewport.contentSize.height > 100 && ui.input.bounds.width > 150 && ui.scroll.bounds.height > 60)
        ui.state(.thinking, "Thinking…"); ui.state(.idle, "Voice off")
        precondition(!ui.media.isHidden)
        if ui.media.picture.frame.height > ui.media.viewport.contentSize.height {
            precondition(ui.media.viewport.documentVisibleRect.minY < 2, "Tall media opens at the top")
        }
        await snapshot("media-" + String(i + 1))
        let caption = ui.caption, panel = caption.imagePanel
        if item["kind"] as? String == "Mermaid" {
            for view in [ui.media, caption.media] {
                precondition(view.viewport.documentVisibleRect.contains(view.picture.frame), "Show the entire Mermaid diagram on first display")
            }
        }
        let text = ["Follow the request from your app to the API server.", "The agent shows the diagram before replying.", "This is the desktop app.", "Building takes the largest share of time.", "It starts with a seed.", "Each release moves through these stages."][i]
        let word = ["request", "diagram", "desktop", "largest", "seed", "stages"][i]
        caption.display(text, word: (text as NSString).range(of: word))
        precondition(caption.isVisible && !caption.isKeyWindow && caption.ignoresMouseEvents)
        precondition(caption.frame.width == panel.frame.width && caption.frame.minX == panel.frame.minX && panel.frame.minY == caption.frame.maxY + 8)
        precondition(caption.line.attributedStringValue.attribute(.backgroundColor, at: (caption.line.stringValue as NSString).range(of: word).location, effectiveRange: nil) != nil)
        try! await Task.sleep(for: .milliseconds(250))
        let content = try! await SCShareableContent.currentProcess
        let bounds = panel.frame.union(caption.frame).insetBy(dx: -12, dy: -12)
        let canvas = CGContext(data: nil, width: Int(bounds.width), height: Int(bounds.height), bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        for window in [caption as NSWindow, panel] {
            let filter = SCContentFilter(desktopIndependentWindow: content.windows.first { $0.windowID == UInt32(window.windowNumber) }!)
            let config = SCStreamConfiguration(); config.showsCursor = false; config.ignoreShadowsSingleWindow = true
            config.width = Int(window.frame.width); config.height = Int(window.frame.height)
            let shot = try! await SCScreenshotManager.captureImage(contentFilter: filter, configuration: config)
            let rect = window.frame.offsetBy(dx: -bounds.minX, dy: -bounds.minY)
            canvas.draw(shot, in: rect)
            let pixel = canvas.data!.assumingMemoryBound(to: UInt8.self) + (Int(bounds.height - rect.midY) * canvas.bytesPerRow + Int(rect.midX) * 4)
            precondition(pixel[3] > 128, "Empty caption or image capture")
        }
        let pairImage = canvas.makeImage()!
        try! NSBitmapImageRep(cgImage: pairImage).representation(using: .png, properties: [:])!.write(to: folder.appendingPathComponent("pair-" + String(i + 1) + ".png"))
        caption.orderOut(nil)
        precondition(panel.isVisible, "The image must stay between spoken passages")
    }
    let image = ui.media.picture.image!
    ui.event(["ConversationMedia": ["data": "YWJj"]])
    precondition(ui.media.picture.image === image)
    ui.window.setContentSize(.init(width: 450, height: 520))
    ui.window.contentView?.layoutSubtreeIfNeeded()
    ui.media.scrollToVisible(ui.media.bounds)
    ui.media.toggleFit(); await snapshot("media-compact-fit")
    precondition(ui.media.picture.frame.width <= ui.media.viewport.contentSize.width)
    ui.caption.display("Keep speaking.", word: NSRange(location: 0, length: 4))
    ui.caption.media.close.performClick(nil)
    precondition(!ui.caption.imagePanel.isVisible && ui.caption.isVisible)
    precondition(!ui.media.isHidden && ui.media.close.isHidden && ui.window.frame.size == original.size)
    let index = try! JSONSerialization.jsonObject(with: Data(contentsOf: folder.appendingPathComponent("current.json"))) as! [String: Any]
    let notebook = folder.appendingPathComponent((index["selected"] as! String) + ".jsonl")
    let before = try! Data(contentsOf: notebook)
    ui.event(["ConversationMedia": fixtures[0]])
    ui.stop("Ready")
    precondition(!ui.media.isHidden && !ui.caption.imagePanel.isVisible && !ui.caption.isVisible)
    let complete = try! Data(contentsOf: notebook)
    precondition(!before.isEmpty && complete.starts(with: before) && complete.count > before.count)
    precondition(!String(decoding: complete.dropFirst(before.count), as: UTF8.self).contains("Read my diagram"))
    let broken = Data("{unfinished".utf8)
    let handle = try! FileHandle(forWritingTo: notebook)
    _ = try! handle.seekToEnd(); try! handle.write(contentsOf: broken); try! handle.close()
    let reopened = VoiceConversation(cli: ui.cli, saveURL: folder.appendingPathComponent("current.json"))
    let cards = reopened.turns.arrangedSubviews.compactMap { $0 as? ConversationMediaView }
    precondition(cards.count == fixtures.count + 1 && cards.allSatisfy { $0.picture.image == nil && $0.close.isHidden })
    precondition(!reopened.caption.imagePanel.isVisible && reopened.rows.count == ui.rows.count)
    reopened.show()
    for card in cards.reversed() {
        card.scrollToVisible(card.bounds)
        let deadline = Date().addingTimeInterval(3)
        while card.picture.image == nil && Date() < deadline { try! await Task.sleep(for: .milliseconds(20)) }
        precondition(card.picture.image != nil, "Scrolling a saved image into view must load it")
    }
    reopened.input.stringValue = "Saved after recovery"
    reopened.window.close()
    let repaired = try! Data(contentsOf: notebook)
    precondition(repaired.starts(with: complete) && repaired.range(of: broken) == nil)
    precondition(VoiceConversation(cli: ui.cli, saveURL: folder.appendingPathComponent("current.json")).input.stringValue == "Saved after recovery")
    ui.window.close()
    if ProcessInfo.processInfo.environment["HEY_BOSS_AGENT_LIVE"] == "1" {
        let path = folder.appendingPathComponent("release.dot")
        try! "digraph { Draft -> Review -> Publish }".write(to: path, atomically: true, encoding: .utf8)
        ui.newLocal(); ui.show()
        ui.input.stringValue = "Show this diagram file with show_media: " + path.path
        ui.sendTyped()
        let deadline = Date().addingTimeInterval(90)
        while (ui.media.isHidden || ui.phase != .idle) && Date() < deadline { try! await Task.sleep(for: .milliseconds(50)) }
        precondition(!ui.media.isHidden && ui.phase == .idle && ui.rows.count >= 2, ui.status.stringValue)
        await snapshot("media-live")
        ui.window.close()
        print("PASS live Sol tool call rendered a local DOT file in the native conversation window")
    }
    print("PASS conversation media: show, replace, resize, fit, retain, failed replacement, hide and stop")
}

@available(macOS 26, *)
func auditWorkspaceChat(_ root: String) {
    let env = ProcessInfo.processInfo.environment
    let folder = URL(fileURLWithPath: root), saved = folder.appendingPathComponent("chat.json")
    var ui = VoiceConversation(cli: env["HEY_BOSS_CLI_PATH"]!, saveURL: saved)
    func snapshot(_ name: String) {
        ui.window.displayIfNeeded()
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.15))
        let view = ui.window.contentView!
        let bitmap = view.bitmapImageRepForCachingDisplay(in: view.bounds)!
        view.cacheDisplay(in: view.bounds, to: bitmap)
        try! bitmap.representation(using: .png, properties: [:])!.write(to: folder.appendingPathComponent(name + ".png"))
    }
    func wait() {
        let deadline = Date().addingTimeInterval(150)
        while ui.phase != .idle && Date() < deadline { RunLoop.current.run(until: Date().addingTimeInterval(0.03)) }
        precondition(ui.phase == .idle && ui.process != nil, ui.status.stringValue)
    }
    ui.show(); snapshot("welcome")
    precondition(ui.historyList.visibleRect.width >= 150 && !ui.historyList.isHiddenOrHasHiddenAncestor)
    ui.selectDirectory(folder)
    let value = UUID().uuidString
    try! value.write(to: folder.appendingPathComponent("example.txt"), atomically: true, encoding: .utf8)
    ui.openWithContext(source: "Test Editor", text: "Destination file: answer.txt")
    precondition(ui.phase == .starting && ui.contextChip.title == "Test Editor" && !ui.contextChip.isHidden && ui.rows.isEmpty)
    precondition(!ui.window.isVisible && ui.directory == folder)
    ui.show()
    ui.meter.performClick(nil) // Keyboard fallback retains the attachment if the microphone is stopped.
    ui.input.stringValue = "Copy example.txt to the destination file named in the captured context. Reply with its contents."
    ui.sendTyped(); wait()
    precondition(try! String(contentsOf: folder.appendingPathComponent("answer.txt"), encoding: .utf8) == value)
    precondition(ui.contextChip.isHidden && ui.rows.last!.stringValue.contains(value) && !ui.tools.isEmpty && ui.audio == nil, ui.rows.map(\.stringValue).description)
    let tool = ui.tools.values.first!
    ui.showTool(tool)
    precondition(ui.window.attachedSheet != nil && !(ui.details[tool] ?? "").isEmpty)
    ui.window.endSheet(ui.window.attachedSheet!)
    snapshot("workspace")
    let original = ui.process!, history = ui.rows.map(\.stringValue)
    ui.window.close(); ui = VoiceConversation(cli: env["HEY_BOSS_CLI_PATH"]!, saveURL: saved)
    ui.show(); precondition(ui.directory?.path == folder.path && ui.rows.map(\.stringValue) == history && ui.process == nil)
    ui.newLocal(); precondition(ui.rows.isEmpty && ui.directory == nil)
    ui.historyList.selectRowIndexes(IndexSet(integer: 0), byExtendingSelection: false)
    precondition(ui.directory?.path == folder.path && ui.rows.map(\.stringValue) == history)
    ui.input.stringValue = "Without reading a file, repeat the value from your last reply."
    ui.sendTyped(); wait(); precondition(ui.process !== original && ui.rows.count >= history.count + 2 && ui.rows.last!.stringValue.contains(value))
    ui.window.setContentSize(NSSize(width: 415, height: 435)); ui.window.appearance = NSAppearance(named: .darkAqua); snapshot("compact")
    precondition(ui.historyList.visibleRect.isEmpty && ui.input.bounds.width > 150)
    precondition(ui.rows.allSatisfy { $0.bounds.width > 0 && $0.alignmentRect(forFrame: $0.frame).width <= ui.scroll.bounds.width + 0.5 })
    let finishedHelper = ui.process!, recording = ReviewAudio()
    ui.connect(recording); ui.receive(.began)
    finishedHelper.terminate()
    let expiry = Date().addingTimeInterval(5)
    while ui.process === finishedHelper && Date() < expiry { RunLoop.current.run(until: Date().addingTimeInterval(0.01)) }
    precondition(ui.process == nil && ui.phase == .recording && ui.audio === recording, "An idle helper exiting must not discard the next recording")
    ui.stop("Ready")
    for kind in ["TextDelta", "Message"] {
        ui.input.stringValue = "Hello"; ui.sendTyped()
        ui.event([kind: ["text": "A partial reply"]])
        if kind == "Message" {
            let reopened = VoiceConversation(cli: env["HEY_BOSS_CLI_PATH"]!, saveURL: saved)
            precondition(ui.rows.last?.stringValue == "A partial reply" && reopened.process == nil)
            precondition(reopened.rows.suffix(2).map(\.stringValue) == ["A partial reply", "No final workspace reply was saved."], "Recover completed progress if the app exits during a workspace turn")
        }
        ui.toggle()
        precondition(ui.phase == .idle && ui.process == nil)
        let stopped = VoiceConversation(cli: env["HEY_BOSS_CLI_PATH"]!, saveURL: saved)
        precondition(stopped.rows.suffix(2).map(\.stringValue) == ["A partial reply", "Reply stopped before it finished."], "Keep the interruption after a progress message")
    }
    let activeMic = ReviewAudio(), lost = "Agent disconnected before reporting completion"
    ui.connect(activeMic); ui.input.stringValue = value; ui.sendTyped()
    ui.event(["Message": ["text": value]]); ui.input.stringValue = history[0]
    ui.event(["error": lost])
    precondition(ui.phase == .listening && ui.audio === activeMic && ui.process == nil, "A lost reply must not end the conversation")
    let failed = VoiceConversation(cli: env["HEY_BOSS_CLI_PATH"]!, saveURL: saved)
    precondition(failed.rows.suffix(2).map(\.stringValue) == [value, lost] && failed.input.stringValue == history[0])
    // A helper can still hold the thread briefly after its input closes.
    let retiring = Process(), pipe = Pipe()
    retiring.executableURL = URL(fileURLWithPath: "/bin/sh"); retiring.arguments = ["-c", "cat >/dev/null; sleep 0.4"]
    retiring.standardInput = pipe; try! retiring.run()
    ui.event(["Session": ["id": "retiring-first"]])
    ui.process = retiring; ui.writer = pipe.fileHandleForWriting; ui.stop("Ready")
    // A quick visit to another chat can leave two writers retiring at once.
    let other = Process(), otherPipe = Pipe()
    other.executableURL = URL(fileURLWithPath: "/bin/cat"); other.standardInput = otherPipe
    try! other.run(); ui.event(["Session": ["id": "retiring-second"]])
    ui.process = other; ui.writer = otherPipe.fileHandleForWriting; ui.stop("Ready")
    ui.event(["Session": ["id": "retiring-first"]])
    ui.sendTyped()
    precondition(retiring.isRunning && ui.phase == .thinking && ui.process == nil, "Wait for the previous writer before resuming this thread")
    let queued = ui.rows.map(\.stringValue)
    ui.stop("Ready"); retiring.waitUntilExit(); RunLoop.current.run(until: Date().addingTimeInterval(0.08))
    precondition(ui.process == nil && ui.rows.map(\.stringValue) == queued, "A cancelled message must not be sent after the old helper exits")
    ui.selectDirectory(nil)
    precondition(ui.rows.isEmpty && ui.process == nil && ui.directory == nil && ui.audio == nil)
    let end = Date().addingTimeInterval(6)
    while original.isRunning && Date() < end { RunLoop.current.run(until: Date().addingTimeInterval(0.03)) }
    precondition(!original.isRunning, "Switching folders must stop the previous Codex process.")
    let decisions = Pipe(); ui.writer = decisions.fileHandleForWriting
    func approvalButtons(_ view: NSView) -> [NSButton] {
        (view as? NSButton).map { [$0] } ?? view.subviews.flatMap { approvalButtons($0) }
    }
    func request(_ id: String) {
        ui.event(["Approval":["id":id,"payload":["params":["command":"pwd","reason":"Inspect the selected folder."]]]])
        precondition(ui.approvalSheet?.informativeText == "Inspect the selected folder.")
    }
    ui.event(["Approval":["id":"form","kind":"mcpServer/elicitation/request","payload":["params":["serverName":"fixture","message":"Allow access to the test page?","_meta":["private":"metadata"],"requestedSchema":["type":"object"]]]]])
    let form = ui.approvalSheet!
    precondition(form.informativeText == "Requested by fixture" && ui.window.attachedSheet == nil && approvalButtons(ui.turns).contains { $0.title == "Decline" })
    precondition(((form.accessoryView as? NSScrollView)?.documentView as? NSTextView)?.string == "Allow access to the test page?", "Show only the server and the actual tool question")
    ui.event(["RequestCancelled":["id":"form"]])
    request("expired"); ui.event(["RequestCancelled":["id":"expired"]])
    precondition(ui.approvalSheet == nil)
    request("finishing"); request("queued")
    ui.event(["TurnCompleted":["status":"Completed","output":"Done"]])
    precondition(ui.approvalSheet == nil && ui.approvals.isEmpty, "A finished turn must dismiss every outstanding decision")
    for (id, title) in [("declined", "Decline"), ("accepted", "Allow once")] {
        request(id); approvalButtons(ui.turns).first { $0.title == title }!.performClick(nil)
        let deadline = Date().addingTimeInterval(2)
        while ui.approvalSheet != nil && Date() < deadline { RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.02)) }
        precondition(ui.approvalSheet == nil)
    }
    try! ui.writer!.close(); ui.writer = nil
    let messages = String(decoding: decisions.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self).split(separator: "\n").map { try! JSONSerialization.jsonObject(with: Data($0.utf8)) as! [String:Any] }
    precondition(messages.count == 2 && messages[0]["decision"] as? String == "declined" && messages[0]["allow"] as? Bool == false && messages[1]["decision"] as? String == "accepted" && messages[1]["allow"] as? Bool == true)
    ui.window.close()
    let unavailable = folder.appendingPathComponent("missing-workspace")
    ui.selectDirectory(unavailable, capture: .init(source: "Test Editor", text: value))
    let mic = ReviewAudio(); ui.connect(mic)
    ui.input.stringValue = history[0]; ui.sendTyped()
    precondition(ui.phase == .listening && ui.audio === mic && ui.process == nil, "Failed launch must leave voice available")
    let failure = ui.rows.last!.stringValue
    precondition(failure.contains(unavailable.lastPathComponent) && ui.input.stringValue == history[0] && !ui.contextChip.isHidden)
    ui.window.close(); ui = VoiceConversation(cli: env["HEY_BOSS_CLI_PATH"]!, saveURL: saved)
    precondition(ui.rows.last?.stringValue == failure && ui.input.stringValue == history[0] && !ui.contextChip.isHidden)
    print("PASS native workspace chat: real Codex command and file write, tool row, two-turn recall, compact layout and workspace recovery")
}
#endif

func auditQuickIssueController() {
    let suite = "hey-boss-controller-" + UUID().uuidString
    let prefs = UserDefaults(suiteName: suite)!
    defer { prefs.removePersistentDomain(forName: suite) }
    prefs.set(["named:Beta": 4, "named:Gamma": 1], forKey: "quickIssueProjectUses")
    prefs.set("Gamma", forKey: "quickIssueProject")
    let ui = NativeQuickIssue(present: false, preferences: prefs)
    var requests: [[String]] = []
    var loaded: ((Result<Data, Error>) -> Void)?
    var saved: ((Result<Data, Error>) -> Void)?
    ui.runner = { args, reply in
        if args.first == "projects" { loaded = reply } else { requests.append(args); saved = reply }
    }
    var voice: [String] = []
    var voiceReply: ((Result<Data, Error>) -> Void)?
    ui.voiceRunner = { command, reply in voice.append(command); voiceReply = reply }
    let bootstrap = Data(#"{"projects":[{"id":"named:Alpha","name":"Alpha"},{"id":"named:Gamma","name":"Gamma"},{"id":"named:Beta","name":"Beta"}]}"#.utf8)
    ui.open(cli: nil, voice: true)
    precondition(voice.isEmpty, "Wait for projects before starting the microphone")
    loaded?(.success(bootstrap))
    precondition(ui.projects.map(\.name) == ["Beta", "Gamma", "Alpha"])
    precondition(ui.current?.name == "Gamma" && voice == ["start"])
    ui.input.string = "Preserve this draft"; ui.changed()
    func key(_ code: UInt16, _ flags: NSEvent.ModifierFlags, repeat held: Bool = false) {
        let event = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: flags, timestamp: 0, windowNumber: ui.window.windowNumber, context: nil, characters: "", charactersIgnoringModifiers: "", isARepeat: held, keyCode: code)!
        precondition(ui.window.performKeyEquivalent(with: event))
    }
    key(126, [.command, .option])
    precondition(ui.current?.name == "Beta" && ui.input.string == "Preserve this draft")
    key(126, [.command, .option]); precondition(ui.current?.name == "Alpha", "Project navigation wraps")
    key(125, [.command, .option]); precondition(ui.current?.name == "Beta")
    precondition(prefs.string(forKey: "quickIssueProject") == "named:Beta", "Remember selection before submitting")
    ui.toggleVoice(); precondition(voice.count == 1, "Do not overlap microphone requests")
    voiceReply?(.success(Data(#"{"ok":true}"#.utf8)))
    ui.toggleVoice(); precondition(voice == ["start", "toggle"])
    ui.bottom.state = .on
    let enter = CGEvent(keyboardEventSource: nil, virtualKey: 36, keyDown: true)!
    enter.flags = []; enter.setIntegerValueField(.eventSourceUserData, value: 0x48544C4B)
    precondition(ui.window.performKeyEquivalent(with: NSEvent(cgEvent: enter)!))
    precondition(requests.count == 1 && requests[0].contains("Beta") && requests[0].contains("--at-bottom"), "Dictation submits to the selected project and queue position")
    key(125, [.command, .option]); precondition(ui.current?.name == "Beta", "Saving locks the destination")
    saved?(.success(Data(#"{"issue":{"number":1}}"#.utf8)))
    precondition((prefs.dictionary(forKey: "quickIssueProjectUses")?["named:Beta"] as? Int) == 5)
    voiceReply?(.success(Data(#"{"ok":true}"#.utf8)))
    ui.dismiss(); ui.open(cli: nil); loaded?(.success(bootstrap))
    precondition(ui.current?.name == "Beta" && voice.count == 2, "Normal opening does not start dictation")
    ui.input.string = "Draft @Gamma"; ui.changed(); ui.cycleProject(1)
    precondition(ui.current?.name == "Alpha" && ui.input.string == "Draft @Alpha", "Controller changes the effective destination, including typed mentions")
    ui.toggleVoice(); voiceReply?(.failure(StorageError(description: "Microphone unavailable")))
    precondition(ui.error.stringValue == "Microphone unavailable" && ui.input.string == "Draft @Alpha")
    ui.dismiss(); ui.open(cli: nil, voice: true); ui.dismiss(); loaded?(.success(bootstrap))
    precondition(voice.count == 3, "Dismissed loading panels cannot start recording")
    print("Passed: controller project frequency, wraparound, remembered selection, voice start/stop, tagged submission, queue placement and errors")
}

#if canImport(FoundationModels)
@available(macOS 26, *)
func auditConversationAgent(_ root: String) {
    let files = FileManager.default, folder = URL(fileURLWithPath: root)
    try! files.createDirectory(at: folder, withIntermediateDirectories: true)
    let cli = ProcessInfo.processInfo.environment["HEY_BOSS_CLI_PATH"]!
    let saved = folder.appendingPathComponent("history/current.json")
    let chat = VoiceConversation(cli: cli, saveURL: saved)
    func wait(_ description: String, seconds: TimeInterval = 180, _ condition: () -> Bool) {
        let deadline = Date().addingTimeInterval(seconds)
        while !condition(), Date() < deadline { RunLoop.main.run(until: Date().addingTimeInterval(0.02)) }
        precondition(condition(), description + ": " + chat.status.stringValue)
    }
    func layout(_ ui: VoiceConversation) {
        ui.show(); ui.window.contentView!.layoutSubtreeIfNeeded()
        precondition(ui.tools.values.allSatisfy { $0.bounds.width > 0 && $0.bounds.width <= ui.scroll.bounds.width }, "Tool descriptions fit the conversation width")
    }
    // Tool activity stays visible and silent; only assistant prose enters the speech queue.
    let audio = ReviewAudio()
    audio.engine.attach(audio.player); audio.engine.connect(audio.player, to: audio.engine.mainMixerNode, format: nil)
    audio.engine.mainMixerNode.outputVolume = 0; try! audio.engine.start()
    chat.connect(audio)
    var spoken = 0
    let playback = audio.playbackStarted
    audio.playbackStarted = { spoken += 1; playback() }
    chat.respond("Create a note and check it."); chat.reply!.cancel(); chat.reply = nil
    let item = ["command": "printf hello > note.txt", "description": "Creating a note."]
    chat.event(["ToolStarted": ["id": "note", "input": item]])
    chat.event(["ToolStarted": ["id": "note", "input": item]])
    chat.event(["ToolCompleted": ["id": "note", "output": item.merging(["aggregatedOutput": "hello"]) { _, new in new }, "failed": false]])
    precondition(chat.tools.count == 1 && chat.tools["note"]!.title.contains("Creating a note."))
    let inspection = ["command": "screenshot: active", "description": "Looking at the current window."]
    chat.event(["ToolStarted": ["id": "window", "input": inspection]])
    chat.event(["ToolCompleted": ["id": "window", "output": inspection, "failed": false]])
    precondition(chat.tools["window"]!.title.contains("Looking at the current window."))
    chat.event(["ToolStarted": ["id": "check", "input": ["command":"pwd"]]])
    chat.event(["ToolCompleted": ["id": "check", "output": ["aggregatedOutput":"workspace"]]])
    precondition(chat.tools["check"]!.title.contains("Run command") && chat.details[chat.tools["check"]!]!.contains("workspace"))
    func phone(_ fields: [String:Any]) throws -> [String:Any] {
        try chat.phone(JSONDecoder().decode(PhoneRequest.self, from: JSONSerialization.data(withJSONObject: fields)))
    }
    let legacy = try! phone(["action":"state"])
    let compact = try! phone(["action":"state", "compactTools":true])
    let rows = compact["tools"] as! [[String:Any]]
    precondition(rows.count == 3 && rows.allSatisfy { $0["detail"] == nil })
    let id = compact["chat"] as! String
    let expanded = try! phone(["action":"tool_detail", "chat":id, "toolID":"note"])
    let previous = (legacy["tools"] as! [[String:Any]])[0]["detail"] as! String
    precondition(previous.contains("printf hello") && previous.contains("hello") && expanded["detail"] as? String == previous)
    precondition(expanded["toolID"] as? String == "note" && expanded["chat"] as? String == id)
    for invalid in [["toolID":"note"], ["chat":UUID().uuidString, "toolID":"note"], ["chat":id, "toolID":"missing"]] {
        let result = try? phone(invalid.merging(["action":"tool_detail"]) { _, value in value })
        precondition(result == nil)
    }
    precondition(spoken == 0, "Shell and hardcoded inspection descriptions must remain silent")
    chat.event(["Message": ["text": "This may take a minute."]])
    wait("Assistant heads-up is spoken") { spoken == 1 }
    chat.event(["TurnCompleted": ["status": "Completed", "output": ""]])
    wait("Narration completes") { chat.phase == .listening }
    precondition(spoken == 1, "Only the assistant heads-up is spoken")
    chat.respond("Wait for the slow operation."); chat.reply!.cancel(); chat.reply = nil
    let beganWaiting = ProcessInfo.processInfo.systemUptime
    wait("A silent long turn gets one heads-up", seconds: 25) { spoken == 2 }
    precondition(ProcessInfo.processInfo.systemUptime - beganWaiting >= 14.5)
    chat.event(["TurnCompleted": ["status": "Completed", "output": ""]])
    wait("Progress speech ends") { chat.phase == .listening }
    precondition(spoken == 2 && !(try! String(contentsOf: saved, encoding: .utf8)).contains("I’m still working on it."))
    layout(chat)
    chat.tools["note"]!.performClick(nil)
    layout(chat)
    chat.window.close()
    let reopened = VoiceConversation(cli: cli, saveURL: saved)
    precondition(reopened.tools.count == 3 && reopened.details[reopened.tools["note"]!]?.contains("hello") == true)
    precondition(spoken == 2, "Restoring tool history must not replay narration")
    reopened.window.close()
    print("PASS silent native tool activity, spoken assistant heads-up, disclosure and persisted activity")
    guard ProcessInfo.processInfo.environment["HEY_BOSS_AGENT_LIVE"] == "1" else { return }
    let home = files.homeDirectoryForCurrentUser
    let sandboxHome = folder.appendingPathComponent("home")
    try! files.createDirectory(at: sandboxHome.appendingPathComponent(".hey-boss/proxy"), withIntermediateDirectories: true)
    if let key = try? Data(contentsOf: home.appendingPathComponent(".hey-boss/proxy/config.access-keys.json")) {
        try! key.write(to: sandboxHome.appendingPathComponent(".hey-boss/proxy/config.access-keys.json"), options: .atomic)
        try! files.setAttributes([.posixPermissions: 0o600], ofItemAtPath: sandboxHome.appendingPathComponent(".hey-boss/proxy/config.access-keys.json").path)
    }
    defer { try? files.removeItem(at: sandboxHome.appendingPathComponent(".hey-boss/proxy/config.access-keys.json")) }
    let work = sandboxHome.appendingPathComponent("Workspace/root")
    try! Data("conversation:\n  root: ~/Workspace/root\n".utf8).write(to: sandboxHome.appendingPathComponent(".hey-boss/config.yaml"))
    try! files.createDirectory(at: work, withIntermediateDirectories: true)
    try! Data(contentsOf: home.appendingPathComponent("Workspace/root/AGENTS.md")).write(to: work.appendingPathComponent("AGENTS.md"))
    let prompts = try! String(contentsOf: URL(fileURLWithPath: ProcessInfo.processInfo.environment["HEY_BOSS_AGENT_PROMPTS"]!), encoding: .utf8).components(separatedBy: "\n---\n")
    let liveSave = folder.appendingPathComponent("live/current.json")
    func send(_ ui: VoiceConversation, _ prompt: String) {
        let previousHome = ProcessInfo.processInfo.environment["HOME"]
        setenv("HOME", sandboxHome.path, 1)
        ui.input.stringValue = prompt.trimmingCharacters(in: .whitespacesAndNewlines); ui.sendTyped()
        wait("Agent starts") { ui.process != nil || ui.phase == .idle }
        if let previousHome { setenv("HOME", previousHome, 1) } else { unsetenv("HOME") }
        wait("Complex live agent turn finishes", seconds: 240) { ui.phase == .idle }
        precondition(ui.rows.last?.stringValue.isEmpty == false && !ui.tools.isEmpty, ui.rows.last?.stringValue ?? "No reply")
        print("LIVE reply: " + ui.rows.last!.stringValue)
    }
    let live = VoiceConversation(cli: cli, saveURL: liveSave)
    live.show(); send(live, prompts[0]); layout(live)
    precondition(files.fileExists(atPath: work.appendingPathComponent("conversation-agent-check/report.json").path), "Agent created and verified the expense report")
    live.window.close()
    // Wait for the previous process to release its state before constructing a new window.
    RunLoop.main.run(until: Date().addingTimeInterval(1))
    let resumed = VoiceConversation(cli: cli, saveURL: liveSave)
    let oldTools = resumed.tools.count
    send(resumed, prompts[1])
    precondition(resumed.rows.last!.stringValue.localizedCaseInsensitiveContains("orchard"), "Resumed agent remembers information absent from files")
    precondition(resumed.tools.count > oldTools, "Second turn performs new work")
    layout(resumed)
    if let button = resumed.tools.values.first { button.performClick(nil) }
    resumed.window.appearance = NSAppearance(named: .darkAqua)
    layout(resumed)
    resumed.window.setContentSize(NSSize(width: 450, height: 610))
    layout(resumed)
    resumed.window.close()
    print("PASS complex live shell task, batch execution, file verification, restart and remembered context")
    if ProcessInfo.processInfo.environment["HEY_BOSS_AGENT_INSPECT"] == "1" {
        resumed.show(); withExtendedLifetime(resumed) { NSApp.run() }
    }
}

func auditSynthesisInterruption(_ path: String) throws {
    let files = FileManager.default, root = URL(fileURLWithPath:path)
    try files.createDirectory(at:root, withIntermediateDirectories:true)
    let executable = root.appendingPathComponent("speech-worker"), gate = root.appendingPathComponent("gate")
    let blocked = root.appendingPathComponent("blocked"), queued = root.appendingPathComponent("queued")
    precondition(mkfifo(gate.path, 0o600) == 0)
    let gateFD = open(gate.path, O_RDWR | O_NONBLOCK)
    precondition(gateFD >= 0)
    defer {
        ReaderVoice.auditExecutable = nil
        close(gateFD)
        try? files.removeItem(at:root)
    }
    let samples = [Float](repeating:0.25, count:2400)
    var pcm = Data("{\"rate\":24000,\"count\":2400}\n".utf8)
    samples.withUnsafeBytes { pcm.append(contentsOf:$0) }
    try pcm.write(to:root.appendingPathComponent("audio"))
    try Data("{\"tokens\":[\"replacement\",\"reply\"],\"timestamps\":[0,0.05]}\n".utf8)
        .write(to:root.appendingPathComponent("timing"))
    // A FIFO holds synthesis indefinitely: fast replacement cannot pass by waiting it out.
    try #"""
    #!/bin/sh
    cd "${0%/*}" || exit 1
    printf '%s\n' '{"ready":true,"engine":"audit","voice":"audit"}'
    while IFS= read -r request; do
        case "$request" in
            *Failure*) printf '%s\n' 'invalid'; exit 1 ;;
            *Queued*) : > queued ;;
            *Blocked*) printf '%s\n' "$$" > blocked; IFS= read -r release < gate ;;
            *Alignment*) cat audio; printf '%s\n' "$$" > blocked; IFS= read -r release < gate; cat timing; continue ;;
        esac
        cat audio timing
    done
    """#.write(to:executable, atomically:true, encoding:.utf8)
    try files.setAttributes([.posixPermissions:0o700], ofItemAtPath:executable.path)
    ReaderVoice.auditExecutable = executable
    func wait(_ message: String, _ ready: () -> Bool) {
        let end = ProcessInfo.processInfo.systemUptime + 2
        while !ready() && ProcessInfo.processInfo.systemUptime < end {
            RunLoop.main.run(until:Date().addingTimeInterval(0.005))
        }
        precondition(ready(), message)
    }
    func packet(_ audio: ReviewAudio, _ fields: [String:Any] = [:]) -> [String:Any] {
        var body = fields; body["action"] = "exchange"
        return try! audio.exchange(JSONDecoder().decode(PhoneRequest.self, from:JSONSerialization.data(withJSONObject:body)))
    }
    func received(_ audio: ReviewAudio) -> [String:Any] {
        var result: [String:Any] = [:]
        wait("Replacement speech waited behind cancelled synthesis") {
            result = packet(audio)
            return result["pcm"] != nil
        }
        let bytes = Data(base64Encoded:result["pcm"] as! String)!
        precondition(result["offset"] as? Int == 0 && result["rate"] as? Int == 24000 && bytes.count == 4800)
        precondition(bytes.withUnsafeBytes { $0.bindMemory(to:Int16.self).allSatisfy { $0 == 8191 } }, "Unexpected or stale PCM")
        return result
    }
    func finish(_ audio: ReviewAudio, _ result: [String:Any]) {
        _ = packet(audio, ["generation":result["generation"]!, "played":2400, "received":2400])
    }

    // Cancel a request already executing and another waiting on the same serial queue.
    let voice = ReaderVoice()!
    defer { voice.stop() }
    var callbacks = 0
    voice.generate("Blocked reply.", audio:{ _, _, _ in callbacks += 1 }, timing:{ _ in callbacks += 1 })
    wait("Synthetic worker never began synthesis") { files.fileExists(atPath:blocked.path) }
    voice.generate("Queued stale reply.", audio:{ _, _, _ in callbacks += 1 }, timing:{ _ in callbacks += 1 })
    precondition(voice.auditPending == 2)
    precondition(voice.cancel() && voice.auditStopped)
    wait("Cancellation did not terminate the worker and drain queued synthesis") { voice.auditPID == nil && voice.auditPending == 0 }
    precondition(callbacks == 0 && !files.fileExists(atPath:queued.path), "Cancelled work delivered callbacks or reached the worker")
    voice.generate("Queued after stop.", audio:{ _, _, _ in preconditionFailure("Stopped reader delivered audio") }, timing:{ _ in preconditionFailure("Stopped reader delivered timing") })
    precondition(voice.auditPending == 0)
    try files.removeItem(at:blocked)

    let broken = ReaderVoice()!
    defer { broken.stop() }
    var failures = 0
    for text in ["Failure reply.", "Queued after failure."] {
        broken.generate(text, audio:{ buffer, _, final in
            precondition(buffer == nil && final); failures += 1
        }, timing:{ _ in preconditionFailure("Broken worker returned timings") })
    }
    wait("A backend failure stranded queued synthesis without a fallback") { failures == 2 && broken.auditPending == 0 && broken.auditPID == nil }

    // Results can be queued on the main run loop after the helper becomes idle.
    let warm = ReaderVoice()!
    defer { warm.stop() }
    var delayed: [() -> Void] = []
    warm.auditDelivery = { delayed.append($0) }
    warm.generate("Old reply.", audio:{ _, _, _ in callbacks += 1 }, timing:{ _ in callbacks += 1 })
    wait("Did not capture both late PCM and alignment callbacks") { delayed.count == 2 && warm.auditPending == 0 }
    let warmPID = warm.auditPID
    precondition(!warm.cancel() && warm.auditPID == warmPID && !warm.auditStopped, "Cancelling idle speech must preserve the warm helper")
    warm.auditDelivery = nil
    delayed.forEach { $0() }; delayed.removeAll()
    precondition(callbacks == 0, "Late audio or word timings survived cancellation")
    warm.generate("Replacement reply.", audio:{ buffer, _, final in
        precondition(buffer?.frameLength == 2400 && final); callbacks += 1
    }, timing:{ _ in callbacks += 1 })
    wait("Warm helper could not synthesize after cancellation") { callbacks == 2 && warm.auditPending == 0 }
    precondition(warm.auditPID == warmPID)

    // Exercise the shared desktop/phone passage owner, including prefetch and alignment.
    for mode in ["stop", "replace", "prefetch", "alignment", "voice"] {
        let audio = ReviewAudio(); audio.phoneSession = UUID()
        defer { audio.stop() }
        audio.failed = { preconditionFailure($0) }
        var staleFinishes = 0, finishes = 0, highlights = 0
        let text = mode == "prefetch" ? "Opening reply." : mode == "alignment" ? "Alignment reply." : "Blocked reply."
        audio.speak(text, following:mode == "prefetch" ? [("Blocked prefetch.", false)] : [],
                    highlight:{ _ in preconditionFailure("Cancelled passage highlighted a word") }, finished:{ staleFinishes += 1 })
        wait("\(mode): worker did not reach the blocked synthesis/alignment") { files.fileExists(atPath:blocked.path) }
        let old = audio.readerVoice!
        precondition(old.auditPending > 0)
        let generation = packet(audio)["generation"] as! Int
        let started = ProcessInfo.processInfo.systemUptime
        if mode == "voice" { audio.prepareVoice("replacement-voice") }
        else if mode != "replace" { audio.stopPlayback() }
        audio.speak("Replacement reply.", voice:mode == "voice" ? "replacement-voice" : nil,
                    highlight:{ _ in highlights += 1 }, finished:{ finishes += 1 })
        let result = received(audio)
        precondition(ProcessInfo.processInfo.systemUptime - started < 2, "\(mode): replacement synthesis exceeded two seconds")
        wait("\(mode): obsolete helper remained alive") { old.auditPID == nil && old.auditPending == 0 }
        precondition(result["generation"] as? Int != generation)
        _ = packet(audio, ["generation":generation, "played":2400, "received":2400])
        precondition(finishes == 0 && highlights == 0, "An old playback acknowledgement advanced the new reply")
        finish(audio, result)
        precondition(staleFinishes == 0 && finishes == 1 && highlights > 0)
        finish(audio, result)
        precondition(finishes == 1, "Replacement completion was delivered twice")
        precondition(!audio.engine.isRunning && !audio.player.isPlaying)
        try files.removeItem(at:blocked)
        print("PASS synthesis interruption \(mode): replacement \(Int((ProcessInfo.processInfo.systemUptime - started) * 1000)) ms")
    }

    let audio = ReviewAudio(); audio.phoneSession = UUID()
    defer { audio.stop() }
    audio.failed = { preconditionFailure($0) }
    var finishes = 0
    audio.prepareVoice(nil)
    audio.readerVoice?.auditDelivery = { delayed.append($0) }
    audio.speak("Old reply.", highlight:{ _ in preconditionFailure("Late highlight") }, finished:{ preconditionFailure("Late completion") })
    wait("Old passage callbacks were not captured") { delayed.count == 2 && audio.readerVoice?.auditPending == 0 }
    audio.stopPlayback()
    audio.readerVoice?.auditDelivery = nil
    audio.speak("Replacement reply.", highlight:{ _ in }, finished:{ finishes += 1 })
    let replacement = received(audio)
    delayed.forEach { $0() }; delayed.removeAll()
    precondition(packet(audio)["pcm"] as? String == replacement["pcm"] as? String, "Late synthesis changed the replacement audio")
    finish(audio, replacement)
    precondition(finishes == 1)

    // Pausing is reversible and must leave the pending helper alive for resume.
    audio.speak("Blocked paused reply.", highlight:{ _ in }, finished:{ finishes += 1 })
    wait("Paused fixture did not start") { files.fileExists(atPath:blocked.path) }
    let paused = audio.readerVoice!, pid = paused.auditPID
    audio.pause()
    precondition(!paused.auditStopped && paused.auditPending == 1 && paused.auditPID == pid && packet(audio)["paused"] as? Bool == true)
    precondition(Darwin.write(gateFD, "\n", 1) == 1)
    wait("Paused synthesis could not finish") { paused.auditPending == 0 }
    precondition(finishes == 1 && paused.auditPID == pid)
    audio.resume()
    finish(audio, received(audio))
    precondition(finishes == 2 && !paused.auditStopped)
    print("PASS synthesis cancellation: queued work, late PCM/timing, warm reuse, stale acknowledgements, exactly-once completion and pause/resume")
}

@available(macOS 26, *)
func auditSpeak(_ root: String) throws {
    let saved = URL(fileURLWithPath: root).appendingPathComponent("current.json")
    try FileManager.default.createDirectory(at:saved.deletingLastPathComponent(), withIntermediateDirectories:true)
    try JSONSerialization.data(withJSONObject:["messages":[["speaker":"You", "text":"Check the result."]]]).write(to:saved)
    let chat = VoiceConversation(cli: "/usr/bin/false", saveURL: saved)
    let audio = ReviewAudio(); audio.phoneSession = UUID()
    chat.connect(audio); chat.state(.thinking, "Thinking…")
    func request(_ fields: [String:Any]) throws -> PhoneRequest {
        try JSONDecoder().decode(PhoneRequest.self, from: JSONSerialization.data(withJSONObject: fields))
    }
    func passage() -> String {
        try! chat.phone(request(["action":"state", "session":audio.phoneSession!.uuidString]))["passage"] as! String
    }
    func speak(_ text: String) { chat.event(["Speak":["text":text]]) }
    speak(" \n "); precondition(passage().isEmpty)
    chat.toggleMute(); speak("Muted progress."); chat.toggleMute()
    chat.setPlaybackPaused(true); speak("Paused progress."); chat.setPlaybackPaused(false)
    chat.approvalSheet = NSAlert(); speak("Approval progress."); chat.approvalSheet = nil
    chat.listenForNextTurn(); speak("Interrupted progress."); chat.togglePlayback()
    audio.auditPhoneAway(4); speak("Disconnected progress.")
    _ = try audio.exchange(request(["action":"exchange"]))
    precondition(passage().isEmpty, "Muted, paused, interrupted and disconnected progress must not queue")
    chat.event(["ToolStarted":["id":"work", "input":["command":"pwd"]]])
    speak("Checking the result.")
    precondition(passage() == "Checking the result.")
    speak("Finishing the check.")
    precondition(passage() == "Checking the result.", "Progress must queue behind existing speech")
    precondition(chat.rows.count == 1 && chat.conversationHistory.count == 1, "Progress must not add transcript messages")
    chat.event(["TextDelta":["text":"The check "]])
    chat.event(["ToolStarted":["id":"parallel", "input":["command":"true", "description":"Check"]]])
    chat.event(["ToolCompleted":["id":"parallel", "output":["command":"true", "description":"Check"]]])
    chat.event(["TextDelta":["text":"passed."]])
    chat.event(["Message":["text":"The check passed."]])
    chat.event(["TurnCompleted":["status":"Completed", "output":"The check passed."]])
    var heard: [String] = []
    var exchange: [String:Any] = ["action":"exchange"]
    let deadline = Date().addingTimeInterval(90)
    while Date() < deadline {
        let current = passage()
        if current.isEmpty { break }
        if heard.last != current { heard.append(current) }
        let packet = try audio.exchange(request(exchange))
        if let pcm = packet["pcm"] as? String, let bytes = Data(base64Encoded:pcm), !bytes.isEmpty {
            exchange = ["action":"exchange", "generation":packet["generation"]!,
                        "played":(packet["offset"] as! Int) + bytes.count / 2]
        }
        RunLoop.main.run(until: Date().addingTimeInterval(0.02))
    }
    precondition(passage().isEmpty, "Phone speech must finish through actual audio acknowledgments")
    precondition(heard == ["Checking the result.", "Finishing the check.", "The check passed."], "Progress and final speech must play once in order: \(heard)")
    precondition(!audio.engine.isRunning && !audio.player.isPlaying, "Phone progress must not play on the desktop")
    let transcript = ["Check the result.", "The check passed."]
    precondition(chat.rows.map(\.stringValue) == transcript)
    speak("Late progress."); precondition(passage().isEmpty)
    chat.stop("Done")
    let restored = VoiceConversation(cli:chat.cli, saveURL:saved)
    precondition(restored.rows.map(\.stringValue) == transcript, "Progress must not persist or duplicate the final response")
    restored.state(.thinking, "Thinking…"); restored.event(["Speak":["text":"Voice off progress."]])
    precondition(restored.rows.map(\.stringValue) == transcript)
    restored.stop("Done")
    print("PASS Speak: queued phone audio, mute, pause, interruption, disconnection, voice off, and one persisted final response")
}

@available(macOS 26, *)
func auditSolChat(_ root: String) {
    let saved = URL(fileURLWithPath: root).appendingPathComponent("stream/current.json")
    let chat = VoiceConversation(cli: ProcessInfo.processInfo.environment["HEY_BOSS_CLI_PATH"]!, saveURL: saved)
    precondition(chat.settings.menu.items.compactMap(\.submenu).flatMap(\.items).contains(where: { $0.representedObject as? String == "poe/Gemini-4-Neon" && $0.state == .on }), "Ordinary chats must default to Neon in the model picker")
    let audio = ReviewAudio()
    audio.engine.attach(audio.player); audio.engine.connect(audio.player, to: audio.engine.mainMixerNode, format: nil)
    audio.engine.mainMixerNode.outputVolume = 0; try! audio.engine.start()
    var played = 0
    chat.connect(audio); chat.state(.thinking, "Thinking…")
    let started = audio.playbackStarted
    audio.playbackStarted = { played += 1; started() }
    func wait(_ description: String, _ condition: () -> Bool) {
        let deadline = Date().addingTimeInterval(90)
        while !condition(), Date() < deadline { RunLoop.main.run(until: Date().addingTimeInterval(0.02)) }
        precondition(condition(), description)
    }
    chat.event(["TextDelta": ["text": "The first sentence. Another sentence"]])
    precondition(chat.rows.last?.stringValue == "The first sentence.", "Speak the opening sentence while the rest of the paragraph arrives")
    wait("Speak the opening sentence before the full response arrives") { played > 0 }
    chat.event(["TextDelta": ["text": ".\r\n"]])
    precondition(chat.rows.last?.stringValue == "The first sentence.", "Wait for the rest of the first paragraph")
    chat.event(["TextDelta": ["text": "\r\n"]])
    precondition(chat.rows.last?.stringValue == "The first sentence. Another sentence.", "Recognize a split CRLF paragraph boundary")
    chat.event(["TextDelta": ["text": "Last paragraph without a trailing newline."]])
    chat.event(["TurnCompleted": ["status": "Completed", "output": "The first sentence. Another sentence.\n\nLast paragraph without a trailing newline."]])
    precondition(chat.rows.last!.stringValue.contains("Last paragraph"))
    chat.window.close()
    precondition(chat.rows.last!.stringValue.contains("Last paragraph"), "Closing after a completed reply must not mark it interrupted")
    chat.input.stringValue = "Fixture"; chat.sendTyped()
    chat.event(["Message": ["text": "A partial reply"]])
    chat.stop("Reply stopped")
    let stopped = VoiceConversation(cli: chat.cli, saveURL: saved)
    precondition(stopped.rows.suffix(2).map(\.stringValue) == ["A partial reply", "Reply stopped before it finished."], "Keep an interruption between Message and TurnCompleted after reopening an ordinary chat")
    print("PASS streaming: opening sentence spoken, split newlines, final paragraph")
    for (index, opening) in ["Okay. ", "All right.\n\n", "**Okay.**\n\n"].enumerated() {
        let short = VoiceConversation(cli: chat.cli, saveURL: URL(fileURLWithPath: root).appendingPathComponent("short-\(index)/current.json"))
        let remote = ReviewAudio(); remote.phoneSession = UUID(); short.connect(remote)
        short.event(["TextDelta": ["text": opening + "Here is the explanation"]])
        precondition(short.rows.isEmpty, "A tiny opening must wait even across paragraphs")
        short.event(["TextDelta": ["text": opening.hasPrefix("**") ? ".\n\nMore" : ". More"]])
        precondition(short.rows.last!.stringValue.contains("Here is the explanation."))
        let request = try! JSONDecoder().decode(PhoneRequest.self, from: JSONSerialization.data(withJSONObject: ["action":"state", "session":remote.phoneSession!.uuidString]))
        precondition(((try! short.phone(request))["passage"] as? String)?.contains("Here is the explanation.") == true, "The short opener and next sentence must share the first speech passage")
        short.stop("Done")
    }
    let tiny = VoiceConversation(cli: chat.cli, saveURL: URL(fileURLWithPath: root).appendingPathComponent("tiny/current.json"))
    let remote = ReviewAudio(); remote.phoneSession = UUID(); tiny.connect(remote)
    tiny.event(["TextDelta": ["text": "Yes."]]); precondition(tiny.rows.isEmpty)
    tiny.event(["TurnCompleted": ["status":"Completed", "output":"Yes."]])
    precondition(tiny.rows.last?.stringValue == "Yes.", "A final short reply must not wait for another sentence")
    tiny.stop("Done")
    print("PASS streaming: one/two-word openings wait for the next sentence; final short replies flush")
    let legacy = URL(fileURLWithPath: root).appendingPathComponent("legacy.json")
    let fixture: [String: Any] = ["messages": [
        ["speaker": "You", "text": "Which fruit is on this page? Answer in one word.", "capture": ["source": "Test Editor", "text": "The fruit on this page is pineapple."]],
        ["speaker": "Hey Boss", "text": "Pineapple."],
        ["speaker": "Conversation", "text": "Reply stopped before it finished."]
    ], "transcript": ["type": "FoundationModels.Transcript", "version": 1]]
    try! JSONSerialization.data(withJSONObject: fixture).write(to: legacy)
    let restored = VoiceConversation(cli: ProcessInfo.processInfo.environment["HEY_BOSS_CLI_PATH"]!, saveURL: legacy)
    let history = restored.conversationHistory
    precondition(history.map { $0["role"]! } == ["user", "assistant"] && history[0]["content"]!.contains("> The fruit on this page is pineapple."), "Migrate saved chat history and captures without sending UI errors")
    restored.event(["TextDelta": ["text": "A partial reply"]])
    restored.generationFailed(StorageError(description: "Sol disconnected before finishing this reply."))
    restored.window.close()
    let recovered = VoiceConversation(cli: ProcessInfo.processInfo.environment["HEY_BOSS_CLI_PATH"]!, saveURL: legacy)
    precondition(recovered.rows.suffix(2).map(\.stringValue) == ["A partial reply", "Sol disconnected before finishing this reply."])
    recovered.window.close()
    print("PASS legacy history, captures and partial-reply recovery")
    if ProcessInfo.processInfo.environment["HEY_BOSS_SOL_LIVE"] == "1" {
        restored.input.stringValue = "Which fruit did I mention earlier? Answer in one word."
        restored.sendTyped()
        wait("Real Sol reply through the configured proxy") { restored.phase == .idle }
        precondition(restored.rows.last!.stringValue.localizedCaseInsensitiveContains("pineapple"), restored.rows.last!.stringValue)
        restored.show(); restored.window.displayIfNeeded()
        let view = restored.window.contentView!
        let bitmap = view.bitmapImageRepForCachingDisplay(in: view.bounds)!
        view.cacheDisplay(in: view.bounds, to: bitmap)
        try! bitmap.representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: root).appendingPathComponent("sol-chat.png"))
        restored.window.close()
        print("PASS live proxy conversation: remembered fruit from saved history")
    }
}
#endif

@available(macOS 26, *)
func auditMessageStates(_ path: String) throws {
    let root = URL(fileURLWithPath: path)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    var wires: [Pipe] = []
    func make(_ name: String) -> VoiceConversation {
        let chat = VoiceConversation(cli: "/usr/bin/false", saveURL: root.appendingPathComponent(name + "/current.json"))
        let wire = Pipe(); wires.append(wire); chat.process = Process(); chat.writer = wire.fileHandleForWriting
        return chat
    }
    func request(_ action: String, _ fields: [String:Any] = [:]) throws -> PhoneRequest {
        try JSONDecoder().decode(PhoneRequest.self, from: JSONSerialization.data(withJSONObject: fields.merging(["action":action]) { _, new in new }))
    }
    func state(_ chat: VoiceConversation) throws -> [String:Any] { try chat.phone(request("state")) }
    func waiting(_ chat: VoiceConversation) -> Bool { chat.turns.arrangedSubviews.contains { $0 is ConversationWaiting } }
    func draft(_ chat: VoiceConversation, _ text: String) {
        chat.input.stringValue = text
        chat.controlTextDidChange(Notification(name: NSControl.textDidChangeNotification, object: chat.input))
    }
    let chat = make("states")
    let target = try state(chat)["chat"] as! String, turn = UUID().uuidString
    _ = try chat.phone(request("send", ["chat":target, "message":turn, "text":"First question"]))
    precondition(waiting(chat) && chat.send.isEnabled && chat.send.toolTip == "Stop reply", "A saved send must immediately show pending feedback and Stop")
    chat.sendTyped()
    precondition(try! state(chat)["turn"] as? String == turn && chat.phase == .thinking, "Empty Return must not Stop")
    draft(chat, " \n")
    precondition(chat.send.isEnabled && chat.send.toolTip == "Stop reply")
    chat.sendTyped()
    precondition(try! state(chat)["turn"] as? String == turn && chat.phase == .thinking, "Whitespace Return must not Stop")
    draft(chat, "Follow up")
    precondition(chat.send.toolTip == "Queue message" && chat.responseStop.superview != nil)
    chat.sendTyped()
    precondition((try! state(chat)["queue"] as! [[String:Any]]).count == 1 && chat.input.stringValue.isEmpty)
    precondition(chat.responseStop.superview == nil && chat.send.toolTip == "Stop reply", "Exactly one Stop belongs to the current composer state")
    precondition(try! state(chat)["turn"] as? String == turn && chat.conversationHistory.count == 1)
    chat.event(["AgentAccepted":["message":turn]])
    chat.event(["TextDelta":["text":"Checking the details."]])
    precondition(!waiting(chat), "Streaming text replaces waiting feedback")
    chat.event(["Message":["text":"Checking the details."]])
    precondition(waiting(chat), "An intermediate message must not hide remaining work")
    chat.event(["ToolStarted":["id":"tool", "input":["command":"true"]]])
    precondition(waiting(chat))
    chat.event(["ToolCompleted":["id":"tool", "output":["aggregatedOutput":"Done"], "failed":false]])
    precondition(waiting(chat), "Tool completion is not turn completion")
    let pause = chat.pauseSession()!
    precondition(!waiting(chat)); precondition(chat.resumeSession(pause)); precondition(waiting(chat))
    chat.event(["Approval":["id":"permission", "payload":["params":["reason":"Test permission"]]]])
    precondition(!waiting(chat) && (try! state(chat)["approval"] as? [String:Any])?["id"] as? String == "permission")
    _ = try chat.phone(request("allow", ["chat":target, "text":"permission"]))
    precondition(waiting(chat) && chat.approvals.isEmpty)
    chat.event(["TextDelta":["text":"Final answer"]])
    precondition(!waiting(chat))
    chat.event(["TurnCompleted":["status":"Completed", "output":"Final answer"]])
    precondition(!waiting(chat))
    let deadline = Date().addingTimeInterval(2)
    while chat.conversationHistory.last?["content"] != "Follow up" && Date() < deadline { RunLoop.main.run(until: Date().addingTimeInterval(0.01)) }
    precondition(chat.conversationHistory.last?["content"] == "Follow up" && waiting(chat))
    chat.event(["TurnCompleted":["status":"Completed", "output":"Done"]])
    let suggestionTurn = try state(chat)["turn"] as! String
    chat.event(["Suggestion":["message":suggestionTurn, "text":"Suggested next message"]])
    draft(chat, " ")
    precondition(chat.input.placeholderString == nil && !chat.send.isEnabled)
    chat.sendTyped()
    precondition(chat.phase == .idle, "Whitespace must not submit a suggestion")
    draft(chat, "")
    precondition(chat.input.placeholderString == "Suggested next message" && chat.send.isEnabled)
    chat.state(.speaking, "Speaking") // Completed generation still has spoken output to finish.
    let speakingTurn = try state(chat)["turn"] as! String
    _ = try chat.phone(request("send", ["chat":target, "message":UUID().uuidString, "text":"After speech"]))
    precondition(chat.phase == .speaking && (try! state(chat)["queue"] as! [[String:Any]]).count == 1)
    precondition(try! state(chat)["turn"] as? String == speakingTurn, "Queue must preserve a completed reply still being spoken")
    chat.stop("Finished")
    print("PASS immediate pending, streaming/preamble/tools, pause/approval, queue order, raw draft suggestions, empty Return, and completed spoken reply")

    for failure in ["library", "journal"] {
        let failed = make(failure)
        let id = try state(failed)["chat"] as! String, message = UUID().uuidString
        let blocked = root.appendingPathComponent(failure + "/" + (failure == "library" ? "current.json" : id + ".jsonl"))
        try FileManager.default.createDirectory(at: blocked, withIntermediateDirectories: true)
        let send = try request("send", ["chat":id, "message":message, "text":"Retry the same message"])
        precondition((try? failed.phone(send)) == nil)
        precondition(failed.conversationHistory.isEmpty && failed.rows.isEmpty && !waiting(failed))
        try FileManager.default.removeItem(at: blocked)
        precondition(try! failed.phone(send)["accepted"] as? String == message)
        precondition(failed.phase == .thinking && waiting(failed), "Retry must start a reply, not merely acknowledge a stranded receipt")
        precondition(try! failed.phone(send)["accepted"] as? String == message)
        precondition(failed.conversationHistory.count == 1)
        let restored = VoiceConversation(cli: "/usr/bin/false", saveURL: root.appendingPathComponent(failure + "/current.json"))
        precondition(restored.conversationHistory.count == 1)
        failed.stop("Finished")
    }
    let typed = make("typed-save")
    precondition(typed.addSelection(chat:nil, time:0, source:"Selection", text:"Keep this context") == 1)
    let typedID = try state(typed)["chat"] as! String
    let blocked = root.appendingPathComponent("typed-save/" + typedID + ".jsonl")
    try FileManager.default.createDirectory(at: blocked, withIntermediateDirectories: true)
    draft(typed, "Keep this draft"); typed.sendTyped()
    precondition(typed.input.stringValue == "Keep this draft" && typed.conversationHistory.isEmpty)
    try FileManager.default.removeItem(at: blocked)
    typed.sendTyped()
    precondition(typed.conversationHistory.last?["content"]?.contains("Keep this context") == true)
    typed.stop("Finished")
    let context = make("context-only")
    precondition(context.addSelection(chat:nil, time:0, source:"Selection", text:"Selected context alone") == 1)
    draft(context, "")
    precondition(context.send.isEnabled && context.send.toolTip == "Send message")
    context.sendTyped()
    precondition(context.conversationHistory.last?["content"]?.contains("Selected context alone") == true)
    precondition(context.addSelection(chat:nil, time:1, source:"Selection", text:"Queued context alone") == 1)
    draft(context, "")
    precondition(context.send.isEnabled && context.send.toolTip == "Queue message")
    context.sendTyped()
    precondition((try! state(context)["queue"] as! [[String:Any]]).first?["text"] as? String == "[1]\n\n[1] Selection\nQueued context alone")
    context.stop("Finished")
    let capture = make("capture-only")
    precondition(capture.selectDirectory(nil, capture: .init(source:"Window", text:"Captured context alone")))
    let captureWire = Pipe(); wires.append(captureWire); capture.process = Process(); capture.writer = captureWire.fileHandleForWriting
    precondition(capture.send.isEnabled && capture.send.toolTip == "Send message")
    capture.sendTyped()
    precondition(capture.conversationHistory.last?["content"]?.contains("Captured context alone") == true)
    capture.stop("Finished")
    print("PASS failed library/journal writes restore drafts/context and retry one durable receipt with generation")

    for decoding in [false, true] {
        let held = make(decoding ? "held-decoding" : "held-recording")
        let id = try state(held)["chat"] as! String
        _ = try held.phone(request("send", ["chat":id, "message":UUID().uuidString, "text":"Keep answering"]))
        let audio = ReviewAudio(); audio.phoneSession = UUID(); held.audio = audio
        held.listenForNextTurn()
        precondition(held.phase == .listening && (try! state(held)["canCancel"] as? Bool) == true)
        held.receive(.began); held.receive(.pcm(Data(repeating: 0, count: 640)))
        precondition(held.phase == .recording && held.recording != nil)
        if decoding {
            held.receive(.ended)
            precondition(held.phase == .decoding && held.auditTranscribing)
        }
        let count = held.conversationHistory.count
        held.stopCurrentReply()
        precondition(held.phase == .listening && held.recording == nil && !held.auditTranscribing && held.timeout == nil)
        precondition((try! state(held)["canCancel"] as? Bool) == false)
        held.receive(.ended)
        RunLoop.main.run(until: Date().addingTimeInterval(0.15))
        precondition(held.conversationHistory.count == count && held.phase == .listening, "Late transcription must not restart a stopped reply")
        held.stop("Finished")
    }
    print("PASS Stop cancels held listening/recording/decoding and late transcription")

    let desktop = make("background-approval"), sessions = VoiceConversation.Sessions(desktop)
    let desktopID = UUID(uuidString: try state(desktop)["chat"] as! String)!
    let background = try sessions.select(nil)
    let wire = Pipe(); wires.append(wire); background.process = Process(); background.writer = wire.fileHandleForWriting
    background.input.stringValue = "Background task"; background.sendTyped()
    let backgroundID = try state(background)["chat"] as! String
    try sessions.select(desktopID)
    background.event(["Approval":["id":"background-permission", "payload":["params":["reason":"Background permission"]]]])
    let pending = try sessions.phone(request("state", ["chat":backgroundID]))
    precondition((pending["approval"] as? [String:Any])?["id"] as? String == "background-permission")
    precondition(pending["canCancel"] as? Bool == true && background.window.attachedSheet == nil)
    _ = try sessions.phone(request("decline", ["chat":backgroundID, "text":"background-permission"]))
    precondition(background.approvals.isEmpty && sessions.current === desktop)
    background.stop("Finished"); desktop.stop("Finished")
    print("PASS background approval publishes and resolves without switching or presenting a Mac sheet")

    let approval = make("inline-approval")
    draft(approval, "Needs permission"); approval.sendTyped()
    let approvalTurn = try state(approval)["turn"] as! String
    approval.event(["AgentAccepted":["message":approvalTurn]])
    func buttons(_ view: NSView) -> [NSButton] {
        (view as? NSButton).map { [$0] } ?? view.subviews.flatMap { buttons($0) }
    }
    approval.event(["Approval":["id":"first", "payload":["params":["reason":"Run the requested command", "command":"echo ready"]]]])
    precondition(approval.window.attachedSheet == nil && !waiting(approval))
    let allow = buttons(approval.turns).first { $0.title == "Allow once" }!
    draft(approval, "After permission")
    precondition(approval.send.isEnabled && approval.send.toolTip == "Queue message" && approval.responseStop.superview != nil)
    approval.window.orderFront(nil); approval.window.contentView?.layoutSubtreeIfNeeded()
    var captured = false
    Task { @MainActor in
        try! await Task.sleep(for: .milliseconds(250))
        let windows = try! await SCShareableContent.currentProcess.windows
        let filter = SCContentFilter(desktopIndependentWindow: windows.first { $0.windowID == UInt32(approval.window.windowNumber) }!)
        let config = SCStreamConfiguration(); config.showsCursor = false; config.ignoreShadowsSingleWindow = true
        config.width = Int(approval.window.frame.width); config.height = Int(approval.window.frame.height)
        let image = try! await SCScreenshotManager.captureImage(contentFilter: filter, configuration: config)
        try! NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:])!.write(to: root.appendingPathComponent("inline-approval.png"))
        captured = true
    }
    while !captured { RunLoop.main.run(until: Date().addingTimeInterval(0.02)) }
    approval.window.orderOut(nil)
    approval.send.performClick(nil)
    precondition((try! state(approval)["queue"] as! [[String:Any]]).count == 1 && approval.approvals.first?.0 == "first")
    allow.performClick(nil)
    precondition(approval.approvals.isEmpty && buttons(approval.turns).allSatisfy { $0.title != "Allow once" })
    approval.event(["Approval":["id":"second", "payload":["params":["reason":"Next permission"]]]])
    allow.performClick(nil)
    precondition(approval.approvals.first?.0 == "second", "A stale button must never approve another request")
    draft(approval, "Keep this unfinished draft")
    approval.responseStop.performClick(nil)
    precondition(approval.input.stringValue == "Keep this unfinished draft" && approval.approvals.isEmpty && approval.phase == .idle)
    precondition(approval.responseStop.superview == nil && buttons(approval.turns).allSatisfy { $0.title != "Allow once" })
    approval.stop("Finished")
    print("PASS inline approval keeps Queue/Stop usable, rejects stale decisions, and Stop preserves the draft")
    withExtendedLifetime(wires) {}
}

@available(macOS 26, *)
func auditPhoneTransitions(_ path: String) throws {
    let root = URL(fileURLWithPath:path), index = root.appendingPathComponent("current.json")
    let chat = VoiceConversation(cli:"/usr/bin/false", saveURL:index)
    defer { chat.stop("Audit finished") }
    func call(_ action: String, _ fields: [String:Any] = [:]) throws -> [String:Any] {
        try chat.phone(JSONDecoder().decode(PhoneRequest.self, from:JSONSerialization.data(withJSONObject:fields.merging(["action":action]) { _,new in new })))
    }
    let id = try call("state")["chat"] as! String
    let desktop = ReviewAudio()
    chat.connect(desktop)
    chat.input.stringValue = "Unfinished desktop draft"
    precondition(chat.addSelection(chat:nil,time:0,source:"Desktop",text:"Private draft reference") == 1)
    precondition(try! call("state")["canSend"] as? Bool == true)
    let pause = chat.pauseSession()!
    let session = UUID().uuidString
    let start: [String:Any] = ["chat":id,"session":session,"duplex":true]
    precondition(try! call("start",start)["pending"] as? Bool == true)
    let message = UUID().uuidString
    let send = ["chat":id,"text":"Phone message","message":message]
    precondition(try! call("send",send)["accepted"] as? String == message)
    precondition(try! call("send",send)["accepted"] as? String == message)
    precondition((try! call("state")["queue"] as! [[String:Any]]).count == 1)
    precondition(chat.conversationHistory.isEmpty, "Dictation must keep its context until it resumes")
    let queued = VoiceConversation(cli:chat.cli,saveURL:index)
    let queuedState = try queued.phone(JSONDecoder().decode(PhoneRequest.self,from:Data(#"{"action":"state"}"#.utf8)))
    precondition((queuedState["queue"] as! [[String:Any]]).count == 1, "The first message must survive a relaunch while waiting for dictation")
    let wire = Pipe(); chat.process = Process(); chat.writer = wire.fileHandleForWriting
    precondition(chat.resumeSession(pause))
    precondition(chat.conversationHistory.last?["content"] == "Phone message")
    precondition(chat.phase == .thinking && chat.audio === desktop)
    precondition(chat.input.stringValue == "Unfinished desktop draft")
    let notebook = try Data(contentsOf:root.appendingPathComponent(id + ".jsonl"))
    let page = try JSONSerialization.jsonObject(with:notebook.split(separator:10).last!) as! [String:Any]
    let checkpoint = page["added"] as! [String:Any]
    precondition((checkpoint["selections"] as? [[String:Any]])?.first?["text"] as? String == "Private draft reference")
    precondition(checkpoint["draftText"] as? String == "Unfinished desktop draft")
    let turn = try call("state")["turn"] as! String
    let ready = try call("start",start)
    precondition(ready["duplex"] as? Bool == true && desktop.stopped)
    let phone = chat.audio!
    precondition(chat.phase == .thinking && chat.process != nil, "Taking the microphone must preserve the reply")
    _ = try call("start",start)
    precondition(chat.audio === phone, "Retrying a lost start response must preserve the live audio session")
    for action in ["stop","mute","pause","interrupt","finish"] {
        _ = try call(action,["chat":id,"session":UUID().uuidString])
        precondition(chat.audio === phone)
    }
    precondition(try! call("exchange",["chat":id,"session":UUID().uuidString])["ended"] as? Bool == true)
    _ = try call("finish",start)
    _ = try call("allow",["chat":id,"text":"expired-approval"])
    _ = try call("decline",["chat":id,"text":"expired-approval"])
    precondition(try! call("model",["chat":id,"text":"gpt-6.2-sol"])["stale"] as? Bool == true)
    _ = try call("stop",start)
    precondition(chat.audio == nil && chat.phase == .thinking && chat.process != nil)
    precondition(try! call("state")["turn"] as? String == turn)
    _ = try call("stop",start)
    precondition(try! call("exchange",start)["ended"] as? Bool == true)
    precondition(try! call("send",send)["accepted"] as? String == message)
    precondition(chat.conversationHistory.count == 1)
    print("PASS phone handoff during reply, cancellable dictation wait, durable queue, preserved desktop draft, idempotent start/stop, stale controls and late approvals")
}

@available(macOS 26, *)
func auditPhoneQueue(_ path: String) throws {
    let root = URL(fileURLWithPath: path), index = root.appendingPathComponent("current.json")
    var chat = VoiceConversation(cli: "/usr/bin/false", saveURL: index)
    func call(_ action: String, _ fields: [String:Any] = [:]) throws -> [String:Any] {
        let data = try JSONSerialization.data(withJSONObject: fields.merging(["action":action]) { _,n in n })
        return try chat.phone(JSONDecoder().decode(PhoneRequest.self, from: data))
    }
    let target = try call("state")["chat"] as! String, message = UUID().uuidString
    let payload = ["chat":target, "text":"Queued message", "message":message]
    let wire = Pipe(); chat.process = Process(); chat.writer = wire.fileHandleForWriting
    precondition(try! call("state")["canSend"] as? Bool == true)
    let accepted = try call("send", payload)
    precondition(accepted["accepted"] as? String == message && chat.phase == .thinking)
    precondition((try! call("state")["messages"] as! [[String:Any]]).first?["phoneID"] as? String == message)
    precondition(try! call("state")["canSend"] as? Bool == true)
    for _ in 0..<5 { precondition(try! call("send", payload)["accepted"] as? String == message) }
    precondition(chat.conversationHistory.count == 1)
    var changed = payload; changed["text"] = "Different text"
    precondition((try? call("send", changed)) == nil)
    let second = UUID().uuidString, third = UUID().uuidString
    let next = ["chat":target, "text":"Second queued message", "message":second]
    for _ in 0..<3 { precondition(try! call("queue", next)["accepted"] as? String == second) }
    _ = try call("queue", ["chat":target, "text":"Third queued message", "message":third])
    precondition((try! call("state")["queue"] as! [[String:Any]]).count == 2)
    precondition(chat.conversationHistory.count == 1)
    chat.window.makeKeyAndOrderFront(nil); chat.window.contentView?.layoutSubtreeIfNeeded()
    var captured = false
    Task { @MainActor in
        try! await Task.sleep(for: .milliseconds(300))
        let windows = try! await SCShareableContent.currentProcess.windows
        let filter = SCContentFilter(desktopIndependentWindow: windows.first { $0.windowID == UInt32(chat.window.windowNumber) }!)
        let config = SCStreamConfiguration(); config.showsCursor = false; config.ignoreShadowsSingleWindow = true
        config.width = Int(chat.window.frame.width); config.height = Int(chat.window.frame.height)
        let image = try! await SCScreenshotManager.captureImage(contentFilter: filter, configuration: config)
        try! NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:])!.write(to: root.appendingPathComponent("queue.png"))
        captured = true
    }
    while !captured { RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.03)) }
    _ = try call("cancel_queued", ["chat":target, "message":third])
    precondition((try! call("state")["queue"] as! [[String:Any]]).count == 1)
    precondition(try! call("send", ["chat":target,"text":"Third queued message","message":third])["accepted"] as? String == third)
    precondition((try! call("state")["queue"] as! [[String:Any]]).count == 1)
    _ = try call("cancel", ["chat":target,"message":message])
    precondition(chat.phase == .idle && (try! call("state")["queuePaused"] as? Bool) == true)
    precondition((try! call("state")["queue"] as! [[String:Any]]).count == 1)
    // Read the checkpoint before stop() can flush any unsaved state.
    let checkpoint = VoiceConversation(cli: "/usr/bin/false", saveURL: index)
    precondition(checkpoint.conversationHistory.count >= 1 && checkpoint.historyList.numberOfRows == 1)
    // Restore the durable receipt with a new native window, then retry from another chat.
    chat.stop("Done")
    chat = VoiceConversation(cli: "/usr/bin/false", saveURL: index)
    precondition(try! call("send", payload)["accepted"] as? String == message)
    precondition((try! call("state")["queue"] as! [[String:Any]]).count == 1)
    precondition(try! call("send", next)["accepted"] as? String == second)
    precondition(try! call("send", ["chat":target,"text":"Third queued message","message":third])["accepted"] as? String == third)
    precondition((try! call("state")["queue"] as! [[String:Any]]).count == 1)
    let resumed = Pipe(); chat.process = Process(); chat.writer = resumed.fileHandleForWriting
    _ = try call("resume_queue", ["chat":target])
    precondition((try! call("state")["queue"] as! [[String:Any]]).isEmpty)
    precondition(chat.conversationHistory.last?["content"] == "Second queued message")
    precondition(try! call("cancel", ["chat":target,"message":message])["stale"] as? Bool == true)
    precondition(chat.phase == .thinking)
    _ = try call("queue", ["chat":target,"text":"After completion","message":UUID().uuidString])
    chat.event(["InputAccepted":["message":try call("state")["turn"] as! String]])
    chat.event(["TurnCompleted":["status":"Completed","output":"Finished"]])
    let deadline = Date(timeIntervalSinceNow: 2)
    while chat.conversationHistory.last?["content"] != "After completion", Date() < deadline { RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.01)) }
    precondition(chat.conversationHistory.last?["content"] == "After completion")
    precondition((try! call("state")["queue"] as! [[String:Any]]).isEmpty)
    let follow = UUID().uuidString, rapid = UUID().uuidString
    chat.event(["TextDelta":["text":"Partial answer before queuing"]])
    let active = try call("state")["turn"] as! String
    _ = try call("send", ["chat":target,"text":"Follow up after the reply","message":follow])
    _ = try call("send", ["chat":target,"text":"And keep this correction","message":rapid])
    for _ in 0..<3 { _ = try call("send", ["chat":target,"text":"Follow up after the reply","message":follow]) }
    precondition((try! call("state")["queue"] as! [[String:Any]]).count == 2)
    precondition(try! call("state")["turn"] as? String == active)
    precondition(chat.conversationHistory.contains { $0["content"] == "Partial answer before queuing" })
    chat.input.stringValue = "Desktop follow-up"; chat.sendTyped()
    precondition(chat.input.stringValue.isEmpty && (try! call("state")["queue"] as! [[String:Any]]).count == 3)
    for text in ["Follow up after the reply", "And keep this correction", "Desktop follow-up"] {
        chat.event(["TurnCompleted":["status":"Completed","output":"Finished reply"]])
        let deadline = Date(timeIntervalSinceNow: 2)
        while chat.conversationHistory.last?["content"] != text && Date() < deadline { RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.01)) }
        precondition(chat.conversationHistory.last?["content"] == text)
        precondition(chat.conversationHistory.filter { $0["content"] == text }.count == 1)
    }
    precondition((try! call("state")["queue"] as! [[String:Any]]).isEmpty)
    chat.event(["TurnCompleted":["status":"Completed","output":"Answer after queued turns"]])
    precondition(chat.conversationHistory.contains { $0["content"] == "Desktop follow-up" })
    precondition(chat.conversationHistory.last?["content"] == "Answer after queued turns")
    chat.stop("Done")
    _ = try call("new", ["chat":target])
    precondition(try! call("state")["chat"] as? String != target)
    precondition(try! call("send", payload)["accepted"] as? String == message)
    precondition(chat.conversationHistory.isEmpty)
    precondition(try! call("send", ["chat":target,"text":"Wrong chat","message":UUID().uuidString])["stale"] as? Bool == true)
    precondition(chat.conversationHistory.isEmpty)
    for source in ["native", "send", "queue"] {
        chat = VoiceConversation(cli: "/usr/bin/false", saveURL: root.appendingPathComponent("paused-" + source + "/current.json"))
        let wire = Pipe(); chat.process = Process(); chat.writer = wire.fileHandleForWriting
        let target = try call("state")["chat"] as! String, first = UUID().uuidString
        _ = try call("send", ["chat":target, "message":first, "text":"A"])
        _ = try call("send", ["chat":target, "message":UUID().uuidString, "text":"B"])
        _ = try call("cancel", ["chat":target, "message":first])
        if source == "native" { chat.input.stringValue = "C"; chat.sendTyped() }
        else { _ = try call(source, ["chat":target, "message":UUID().uuidString, "text":"C"]) }
        RunLoop.main.run(until: Date().addingTimeInterval(0.03))
        let paused = try call("state")
        precondition(paused["queuePaused"] as? Bool == true && chat.phase == .idle && chat.process == nil,
                     "Adding a message must not resume a stopped queue: " + source)
        precondition((paused["queue"] as! [[String:Any]]).map { $0["text"] as! String } == ["B", "C"])
        precondition(chat.conversationHistory.map { $0["content"]! } == ["A"])
        let resumedWire = Pipe(); chat.process = Process(); chat.writer = resumedWire.fileHandleForWriting
        _ = try call("resume_queue", ["chat":target])
        precondition(chat.conversationHistory.last?["content"] == "B")
        let turn = try call("state")["turn"] as! String
        chat.event(["AgentAccepted":["message":turn]])
        chat.event(["TurnCompleted":["status":"Completed", "output":"Reply to B"]])
        let deadline = Date().addingTimeInterval(2)
        while chat.conversationHistory.last?["content"] != "C" && Date() < deadline { RunLoop.main.run(until: Date().addingTimeInterval(0.01)) }
        precondition(chat.conversationHistory.filter { $0["role"] == "user" }.map { $0["content"]! } == ["A", "B", "C"])
        precondition((try! call("state")["queue"] as! [[String:Any]]).isEmpty)
        chat.stop("Finished")
    }
    print("PASS native and phone additions preserve Stop's queue pause until explicit Resume, then deliver B/C once in order")
    print("PASS default phone/desktop queues, ordered rapid sends, preserved partial replies, durable receipts, busy retries, relaunch, chat changes and mismatched IDs")
}


@available(macOS 26, *)
func auditAsyncDelegate(_ path: String) throws {
    let root = URL(fileURLWithPath: path)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    let chat = VoiceConversation(cli: "/usr/bin/false", saveURL: root.appendingPathComponent("current.json"))
    let wire = Pipe(); chat.process = Process(); chat.writer = wire.fileHandleForWriting
    chat.event(["TurnCompleted":["status":"Completed","output":"Handed off"]])
    let item: [String:Any] = ["id":"child", "provider":"poe", "request":"Child task", "description":"Check the change", "aggregatedOutput":"Child result", "failed":false]
    chat.event(["ToolStarted":["id":"child", "input":item]])
    precondition(chat.phase == .idle, "Child progress must not pretend the parent is running")
    chat.input.stringValue = "Keep this draft"
    chat.state(.decoding, "Transcribing…")
    chat.event(["DelegateReady":item])
    var probe = pollfd(fd: wire.fileHandleForReading.fileDescriptor, events: Int16(POLLIN), revents: 0)
    precondition(poll(&probe, 1, 0) == 0, "Completion must wait for pending speech")
    for phase in [VoiceConversation.Phase.thinking, .speaking] {
        chat.state(phase, "Reply in progress")
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.03))
        precondition(poll(&probe, 1, 0) == 0, "Completion must not interrupt a reply")
    }
    chat.state(.idle, "Voice off")
    let deadline = Date(timeIntervalSinceNow: 2)
    while poll(&probe, 1, 0) == 0, Date() < deadline { RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.01)) }
    precondition(poll(&probe, 1, 0) > 0, "Idle completion must be delivered")
    let delivered = try JSONSerialization.jsonObject(with: wire.fileHandleForReading.availableData) as! [String:Any]
    precondition(delivered["mode"] as? String == "queue")
    precondition((delivered["delegate_result"] as? [String:Any])?["id"] as? String == "child")
    chat.event(["ToolCompleted":["id":"child", "output":item, "failed":false]])
    chat.event(["InputAccepted":["text":delivered["turn"]!, "delegate_result":item]])
    precondition(chat.phase == .thinking && chat.input.stringValue == "Keep this draft")
    precondition(chat.conversationHistory.last?["role"] == "user" && chat.conversationHistory.last!["content"]!.contains("Child result"))
    let listening = VoiceConversation(cli: "/usr/bin/false", saveURL: root.appendingPathComponent("listening/current.json"))
    let quietWire = Pipe(); listening.process = Process(); listening.writer = quietWire.fileHandleForWriting
    listening.event(["InputAccepted":["text":"Earlier result", "delegate_result":["description":"Earlier result"]]])
    listening.audio = ReviewAudio()
    listening.listenForNextTurn()
    precondition(listening.process != nil && listening.phase == .listening, "Taking the floor must keep the agent running")
    var quietProbe = pollfd(fd: quietWire.fileHandleForReading.fileDescriptor, events: Int16(POLLIN), revents: 0)
    precondition(poll(&quietProbe, 1, 0) == 0, "Starting speech must not send a cancellation")
    precondition(listening.respond("Use design doc."))
    let submitDeadline = Date(timeIntervalSinceNow: 2)
    while poll(&quietProbe, 1, 0) == 0, Date() < submitDeadline { RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.01)) }
    precondition(poll(&quietProbe, 1, 0) > 0)
    let follow = try JSONSerialization.jsonObject(with: quietWire.fileHandleForReading.availableData) as! [String:Any]
    precondition(follow["mode"] as? String == "follow-up" && follow["turn"] as? String == "Use design doc.")
    listening.event(["AgentAccepted":["root":root.path]])
    listening.event(["Message":["text":"Stale reply"]])
    precondition(!listening.conversationHistory.contains { $0["content"] == "Stale reply" }, "An old acknowledgement must not release stale speech")
    listening.event(["InputAccepted":["text":"Use design doc.", "message":follow["message"]!]])
    listening.event(["Message":["text":"Design doc, carried over."]])
    precondition(listening.conversationHistory.last?["content"] == "Design doc, carried over.")
    listening.stop("Done")
    chat.window.makeKeyAndOrderFront(nil)
    var captured = false
    Task { @MainActor in
        try! await Task.sleep(for: .milliseconds(300))
        let windows = try! await SCShareableContent.currentProcess.windows
        let filter = SCContentFilter(desktopIndependentWindow: windows.first { $0.windowID == UInt32(chat.window.windowNumber) }!)
        let config = SCStreamConfiguration(); config.showsCursor = false; config.ignoreShadowsSingleWindow = true
        config.width = Int(chat.window.frame.width); config.height = Int(chat.window.frame.height)
        let image = try! await SCScreenshotManager.captureImage(contentFilter: filter, configuration: config)
        try! NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:])!.write(to: root.appendingPathComponent("delegate.png"))
        captured = true
    }
    while !captured { RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.03)) }
    chat.stop("Done"); chat.window.close()
    print("PASS async delegation: idle wake-up, speech boundary, result history and draft preservation")
}

@available(macOS 26, *)
func auditConversationModels(_ path: String) throws {
    let root = URL(fileURLWithPath:path), saved = root.appendingPathComponent("current.json")
    try FileManager.default.createDirectory(at:root,withIntermediateDirectories:true)
    func request(_ action:String, _ fields:[String:Any] = [:]) throws -> PhoneRequest {
        try JSONDecoder().decode(PhoneRequest.self,from:JSONSerialization.data(withJSONObject:fields.merging(["action":action]) { _,n in n }))
    }
    let chat = VoiceConversation(cli:"/usr/bin/false",saveURL:saved)
    let state = try chat.phone(request("state")), id = state["chat"] as! String
    precondition(state["model"] as? String == "poe/Gemini-4-Neon")
    precondition((state["models"] as! [[String:String]]).contains { $0["id"] == "gpt-6.2-sol" })
    _ = try chat.phone(request("model",["chat":id,"text":"gpt-6.2-sol"]))
    let restored = VoiceConversation(cli:chat.cli,saveURL:saved)
    precondition(try! restored.phone(request("state"))["model"] as? String == "gpt-6.2-sol", "An empty chat must retain its model after relaunch")
    let choices = restored.settings.menu.items.first { $0.submenu != nil }!.submenu!
    precondition(choices.items.first { $0.state == .on }?.representedObject as? String == "gpt-6.2-sol")
    precondition((try? restored.phone(request("model",["chat":id,"text":"invalid"]))) == nil)
    restored.state(.thinking,"Thinking…")
    precondition(choices.items.allSatisfy { !$0.isEnabled })
    precondition(try! restored.phone(request("model",["chat":id,"text":"poe/Gemini-4-Neon"]))["stale"] as? Bool == true)
    restored.state(.idle,"Ready")
    let wire = Pipe(); restored.writer = wire.fileHandleForWriting; restored.process = Process()
    restored.respond("Continue this chat.")
    var ready = pollfd(fd:wire.fileHandleForReading.fileDescriptor,events:Int16(POLLIN),revents:0)
    let deadline = Date().addingTimeInterval(3)
    while poll(&ready,1,0) == 0, Date() < deadline { RunLoop.main.run(until:Date().addingTimeInterval(0.02)) }
    precondition(ready.revents & Int16(POLLIN) != 0)
    let payload = try JSONSerialization.jsonObject(with:wire.fileHandleForReading.availableData) as! [String:Any]
    precondition(payload["model"] as? String == "gpt-6.2-sol")
    restored.process = nil; restored.writer = nil; restored.state(.idle,"Ready")
    let reopened = VoiceConversation(cli:chat.cli,saveURL:saved)
    precondition(reopened.conversationHistory.count == 1)
    reopened.window.makeKeyAndOrderFront(nil)
    var captured = false
    Task { @MainActor in
        try! await Task.sleep(for: .milliseconds(300))
        let windows = try! await SCShareableContent.currentProcess.windows
        let filter = SCContentFilter(desktopIndependentWindow: windows.first { $0.windowID == UInt32(reopened.window.windowNumber) }!)
        let config = SCStreamConfiguration(); config.showsCursor = false; config.ignoreShadowsSingleWindow = true
        config.width = Int(reopened.window.frame.width); config.height = Int(reopened.window.frame.height)
        let image = try! await SCScreenshotManager.captureImage(contentFilter:filter,configuration:config)
        try! NSBitmapImageRep(cgImage:image).representation(using:.png,properties:[:])!.write(to:root.appendingPathComponent("model.png"))
        captured = true
    }
    while !captured { RunLoop.main.run(until:Date().addingTimeInterval(0.03)) }
    reopened.window.orderOut(nil)
    let sessions = VoiceConversation.Sessions(reopened)
    let fresh = try sessions.select(nil)
    precondition(try! fresh.phone(request("state"))["model"] as? String == "poe/Gemini-4-Neon")
    let previous = try sessions.select(UUID(uuidString:id)!)
    precondition(try! previous.phone(request("state"))["model"] as? String == "gpt-6.2-sol")
    precondition(previous.conversationHistory.count == 1)
    let folder = try sessions.select(nil,folder:root)
    precondition((try! folder.phone(request("state"))["models"] as! [[String:String]]).isEmpty)
    precondition(try! folder.phone(request("model",["chat":try folder.phone(request("state"))["chat"]!,"text":"gpt-6.2-sol"]))["stale"] as? Bool == true)
    print("PASS model settings: default, saved empty chat, native menu, invalid/busy guards, inference payload, history, chat isolation and folder mode")
}

@available(macOS 26, *)
func auditNotebook(_ path: String) {
    let root = URL(fileURLWithPath: path)
    try! FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    let chat = VoiceConversation(cli: "/usr/bin/false", saveURL: root.appendingPathComponent("current.json"))
    let audio = ReviewAudio()
    precondition(audio.playbackFrame == 0, "Playback may be paused before the audio graph is attached")
    chat.connect(audio)
    chat.append("Let's revisit the proposal.", from: "You")
    chat.append("We can continue from the point where you interrupted.", from: "Hey Boss")
    func draft(_ text: String) {
        chat.input.stringValue = text
        chat.controlTextDidChange(Notification(name: NSControl.textDidChangeNotification, object: chat.input))
    }
    for phase: VoiceConversation.Phase in [.idle, .starting, .listening, .recording, .decoding, .thinking, .speaking] {
        chat.state(phase, phase.rawValue)
        draft(" \n "); precondition(chat.send.isEnabled == [.thinking, .speaking].contains(phase))
        draft("Follow up")
        precondition(chat.send.isEnabled == ![.starting, .decoding].contains(phase))
        precondition(!chat.endVoice.isHidden, "Every voice phase needs an explicit end control")
    }
    draft("Keep this draft")
    chat.state(.speaking, "Speaking")
    chat.togglePlayback()
    precondition(chat.voiceStatus["playbackPaused"] as? Bool == true && chat.pauseReply.accessibilityLabel() == "Resume reply")
    precondition(chat.listenNext.title.isEmpty && chat.listenNext.image != nil && chat.listenNext.imagePosition == .imageOnly, "Speak now must never draw a text label")
    chat.toggleMute()
    chat.listenForNextTurn()
    precondition(chat.phase == .listening && !audio.inputMuted && chat.pauseReply.accessibilityLabel() == "Resume reply")
    let messages = chat.rows.map(\.stringValue)
    chat.togglePlayback()
    precondition(!chat.pauseReply.isHidden && chat.pauseReply.accessibilityLabel() == "Pause reply")
    precondition(chat.audio === audio && !audio.stopped && chat.rows.map(\.stringValue) == messages && chat.input.stringValue == "Keep this draft")
    chat.listenForNextTurn(); chat.receive(.began)
    precondition(chat.phase == .recording && chat.pauseReply.isHidden && chat.meter.isEnabled)
    chat.toggleMute(); chat.state(.listening, "Listening")
    precondition(audio.inputMuted && chat.muteMic.accessibilityLabel() == "Resume listening")
    chat.toggleMute()
    chat.window.orderFront(nil)
    func capture(_ name: String) {
        chat.window.contentView!.layoutSubtreeIfNeeded()
        let buttons = [chat.meter, chat.muteMic, chat.pauseReply, chat.listenNext, chat.endVoice, chat.send]
        let visible = buttons.filter { !$0.isHidden }
        let bounds = visible.map { $0.convert($0.bounds, to: chat.window.contentView) }
        for (index, rect) in bounds.enumerated() {
            precondition(chat.window.contentView!.bounds.contains(rect), "Clipped control: \(name)")
            for other in bounds.dropFirst(index + 1) { precondition(!rect.intersects(other), "Overlapping controls: \(name)") }
        }
        var done = false
        Task { @MainActor in
            try! await Task.sleep(for: .milliseconds(250))
            let windows = try! await SCShareableContent.currentProcess.windows
            let filter = SCContentFilter(desktopIndependentWindow: windows.first { $0.windowID == UInt32(chat.window.windowNumber) }!)
            let config = SCStreamConfiguration(); config.showsCursor = false; config.ignoreShadowsSingleWindow = true
            config.width = Int(chat.window.frame.width); config.height = Int(chat.window.frame.height)
            let image = try! await SCScreenshotManager.captureImage(contentFilter: filter, configuration: config)
            try! NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:])!.write(to: root.appendingPathComponent(name + ".png"))
            done = true
        }
        while !done { RunLoop.main.run(until: Date().addingTimeInterval(0.02)) }
    }
    for appearance in [NSAppearance.Name.aqua, .darkAqua] {
        chat.window.appearance = NSAppearance(named: appearance)
        for width in [640, 410] {
            chat.window.setContentSize(NSSize(width: width, height: 600))
            for phase: VoiceConversation.Phase in [.idle, .starting, .listening, .recording, .decoding, .thinking, .speaking] {
                chat.state(phase, phase == .idle ? "A connection error. Try again." : phase.rawValue)
                draft(phase == .recording ? "First line\nA longer follow-up question\nThird line" : "")
                capture("\(appearance.rawValue)-\(width)-\(phase.rawValue)")
            }
            chat.togglePlayback(); capture("\(appearance.rawValue)-\(width)-paused")
            chat.listenForNextTurn(); capture("\(appearance.rawValue)-\(width)-held")
            chat.togglePlayback(); chat.toggleMute(); capture("\(appearance.rawValue)-\(width)-muted")
            chat.toggleMute()
        }
    }
    chat.stop("Ready"); chat.window.orderOut(nil)
    print("PASS Notebook: empty/typed drafts, all phases, explicit end, pause/speak/resume, retained draft and transcript, mute, narrow/wide layouts and light/dark screenshots")
}
@available(macOS 26, *)
func auditSpeechConfiguration(_ path: String) throws {
    let root = URL(fileURLWithPath: path), index = root.appendingPathComponent("current.json")
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    let cli = root.appendingPathComponent("hey-boss")
    try FileManager.default.linkItem(at: URL(fileURLWithPath: ProcessInfo.processInfo.environment["HEY_BOSS_CLI_PATH"]!), to: cli)
    try Data(root.path.utf8).write(to: root.appendingPathComponent("hey-boss.state"))
    let first = UUID(), secondID = UUID()
    let chats: [[String:Any]] = [first, secondID].map { ["id":$0.uuidString,"title":"Speech test","workspace":"Sol","updated":0,"generatedTitle":true] }
    try JSONSerialization.data(withJSONObject: ["selected":first.uuidString,"chats":chats,"speechRate":0.7,"speechRates":[first.uuidString:0.5]]).write(to: index)
    for id in [first, secondID] {
        try Data(#"{"messages":[{"speaker":"You","text":"Hello"}]}"#.utf8).write(to: root.appendingPathComponent(id.uuidString + ".json"))
    }
    var chat = VoiceConversation(cli: cli.path, saveURL: index)
    var sessions = VoiceConversation.Sessions(chat)
    let listener = socket(AF_UNIX, SOCK_STREAM, 0)
    defer { close(listener) }
    var address = sockaddr_un()
    address.sun_family = sa_family_t(AF_UNIX)
    let socketPath = root.appendingPathComponent("daemon.sock").path
    precondition(socketPath.utf8.count < MemoryLayout.size(ofValue: address.sun_path))
    withUnsafeMutableBytes(of: &address.sun_path) { bytes in
        socketPath.utf8CString.withUnsafeBytes { bytes.copyMemory(from: $0) }
    }
    precondition(withUnsafePointer(to: &address) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(listener, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) } } == 0)
    precondition(listen(listener, 8) == 0)
    _ = fcntl(listener, F_SETFL, O_NONBLOCK)
    func run(_ args: [String], inherited: UUID? = nil, success: Bool = true) throws -> [String:Any] {
        let child = Process(), stdout = Pipe(), stderr = Pipe()
        child.executableURL = cli; child.arguments = ["chat", "speech"] + args + ["--json"]
        var env = ProcessInfo.processInfo.environment
        env["HEY_BOSS_CHAT_ID"] = inherited?.uuidString; child.environment = env
        child.standardOutput = stdout; child.standardError = stderr
        try child.run()
        let deadline = Date().addingTimeInterval(15)
        while child.isRunning && Date() < deadline {
            let client = accept(listener, nil, nil)
            if client >= 0 {
                let request = try JSONDecoder().decode(Request.self, from: readRequest(client))
                sessions.current.handleChat(request, Reply(client))
            }
            RunLoop.main.run(until: Date().addingTimeInterval(0.005))
        }
        if child.isRunning { child.terminate(); preconditionFailure("Speech CLI timed out") }
        let errors = String(decoding: stderr.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        precondition((child.terminationStatus == 0) == success, errors)
        let data = stdout.fileHandleForReading.readDataToEndOfFile()
        return success ? try JSONSerialization.jsonObject(with: data) as! [String:Any] : [:]
    }
    let model = try ReaderVoice.configuration()
    let alternate = root.appendingPathComponent("alternate.safetensors")
    try FileManager.default.copyItem(at: model.directory.appendingPathComponent(model.voice + ".safetensors"), to: alternate)
    func voice(_ args: [String], _ expected: String, inherited: UUID? = nil, source: String? = nil) throws {
        let result = try run(args, inherited: inherited)
        precondition(result["voice"] as? String == expected, String(describing: result))
        precondition(result["model"] as? String == model.name)
        precondition(result["rate"] == nil && result["default_rate"] == nil)
        precondition((result["voices"] as! [String]).contains(model.voice))
        if let source { precondition(result["source"] as? String == source) }
    }
    try voice([], model.voice, source: "global")
    try voice(["--voice", model.voice], model.voice, inherited: first, source: "thread")
    let second = try sessions.select(secondID)
    try voice(["--global", "--voice", alternate.path], alternate.path, inherited: first)
    try voice([], alternate.path, source: "global")
    try voice([], model.voice, inherited: first, source: "thread")
    precondition(chat.effectiveSpeechVoice(first) == model.voice && second.effectiveSpeechVoice(secondID) == alternate.path)
    try voice(["--thread", secondID.uuidString, "--voice", model.voice], model.voice, inherited: first)
    precondition(sessions.close())
    chat = VoiceConversation(cli: cli.path, saveURL: index)
    sessions = VoiceConversation.Sessions(chat)
    try voice([], model.voice)
    try voice([], model.voice, inherited: first)
    try voice(["--reset"], alternate.path, source: "global")
    try voice(["--global", "--reset"], model.voice)
    try voice([], model.voice)
    let persisted = try JSONSerialization.jsonObject(with: Data(contentsOf: index)) as! [String:Any]
    precondition(persisted["speechRate"] == nil && persisted["speechRates"] == nil)
    let before = try Data(contentsOf: index)
    for args in [["--thread", UUID().uuidString, "--voice", model.voice], ["--voice", "missing"], ["--voice", "../model"],
                 ["--voice", root.appendingPathComponent("missing.safetensors").path], ["--rate", "1"], ["--slower"], ["--faster"]] {
        _ = try run(args, success: false)
    }
    let after = try Data(contentsOf: index)
    precondition(after == before)
    let invalid = try JSONDecoder().decode(Request.self, from: JSONSerialization.data(withJSONObject: ["command":"chat_speech","sync":false,"speech":["voice":model.voice,"reset":true]]))
    do { _ = try chat.configureSpeech(invalid); preconditionFailure("Accepted conflicting speech settings") } catch {}
    // A failed save must leave the effective setting unchanged.
    try FileManager.default.removeItem(at: index)
    try FileManager.default.createDirectory(at: index, withIntermediateDirectories: false)
    _ = try run(["--voice", alternate.path], success: false)
    precondition(chat.effectiveSpeechVoice(secondID) == nil)
    try FileManager.default.removeItem(at: index)
    precondition(sessions.close())

    // Exercise the real synthesizer and replace prefetched speech when the voice changes.
    let audio = ReviewAudio()
    audio.phoneSession = UUID()
    defer { audio.stop() }
    func speak(_ voice: String) throws {
        var finished = false, generation = 0, frames = 0
        audio.failed = { preconditionFailure($0) }
        let phrase = "This speech comes directly from the synthesizer."
        audio.speak(phrase, voice: voice, following: [(phrase, false)], highlight: { _ in }, finished: { finished = true })
        let deadline = Date().addingTimeInterval(30)
        while !finished && Date() < deadline {
            RunLoop.main.run(until: Date().addingTimeInterval(0.01))
            let body: [String:Any] = ["action":"exchange","generation":generation,"played":frames,"received":frames]
            let request = try JSONDecoder().decode(PhoneRequest.self, from: JSONSerialization.data(withJSONObject: body))
            let response = try audio.exchange(request)
            generation = response["generation"] as! Int
            if let pcm = response["pcm"] as? String {
                precondition(response["offset"] as? Int == frames)
                precondition(response["rate"] as? Int == 24000)
                frames += Data(base64Encoded: pcm)!.count / 2
            }
        }
        precondition(finished && frames > 0, "Speech did not reach the phone")
        precondition(audio.readerVoice?.auditVoice == voice, "The synthesizer did not use the configured voice")
    }
    try voice(["--voice", model.voice], model.voice)
    try speak(chat.effectiveSpeechVoice(secondID)!)
    try voice(["--voice", alternate.path], alternate.path)
    try speak(chat.effectiveSpeechVoice(secondID)!)
    // A broken explicitly selected voice must report failure, not use a different voice.
    try Data().write(to: alternate)
    audio.prepareVoice(model.voice)
    var failure = false
    audio.failed = { _ in failure = true }
    audio.speak("This must fail.", voice: alternate.path, highlight: { _ in }, finished: { preconditionFailure("Broken voice was silently replaced") })
    let deadline = Date().addingTimeInterval(30)
    while !failure && Date() < deadline { RunLoop.main.run(until: Date().addingTimeInterval(0.01)) }
    precondition(failure)
    print("speech: native voice selection, CLI scopes, restart, validation, legacy speed removal, save rollback, prefetch replacement and real phone synthesis passed")
}

func auditSlideCueParsing() {
    let source = #"<slide index="2"/>**Emoji 😀** then <highlight target="s2-e3"/>highlight <point target="s2-e3"/>point.<clear/>"#
    var cues: [(offset: Int, value: [String:Any])] = []
    let rendered = conversationMarkdown(source, size:15, color:.labelColor) { cues.append(($0, $1)) }
    precondition(rendered.string == "Emoji 😀 then highlight point.")
    precondition(cues.map(\.offset) == [0, 14, 24, 30], "Cue offsets follow rendered UTF-16, including Markdown and emoji")
    precondition(cues[0].value["index"] as? Int == 2 && cues[1].value["highlight"] as? String == "s2-e3" && cues[2].value["point"] as? String == "s2-e3" && cues[3].value["clear"] as? Bool == true)
    precondition(slideTranscript(source) == "**Emoji 😀** then highlight point.", "Phone transcript preserves Markdown")
    for literal in [#"`<slide index="2"/>`"#, "```xml\n<clear/>\n```", #"\<point target="s2-e3"/>"#, "<!-- <clear/> -->"] {
        precondition(slideTranscript(literal) == literal, "Literal tag changed: " + literal)
        var fired = false
        _ = conversationMarkdown(literal,size:15,color:.labelColor) { _, _ in fired = true }
        precondition(!fired, "Literal cue executed: " + literal)
    }
    for invalid in [#"<slide index="0"/>"#, #"<slide index="-2"/>"#, #"<slide index="99999999999999999999999999999"/>"#, #"<highlight target=""/>"#, #"<point target="s2-e3" extra="x"/>"#] {
        precondition(slideCue(invalid) == nil)
        precondition(slideTranscript(invalid) == invalid)
    }
    for tag in [#"<slide index="2"/>"#, #"<highlight target="s2-e3"/>"#, #"<point target="s2-e3"/>"#, "<clear/>"] {
        for end in tag.indices.dropFirst() {
            let partial = "Spoken text " + tag[..<end]
            precondition(slideTranscript(partial) == "Spoken text ", "Partial cue leaked: " + partial)
            precondition(conversationMarkdown(partial,size:15,color:.labelColor).string == "Spoken text ")
        }
    }
    print("PASS narration cue parser: all cues, Markdown offsets, emoji, literal code, invalid and split tags")
}

@available(macOS 26, *)
func auditSlideNarration(_ path: String) throws {
    auditSlideCueParsing()
    let root = URL(fileURLWithPath:path)
    let chat = VoiceConversation(cli:"/usr/bin/false", saveURL:root.appendingPathComponent("current.json"))
    defer { chat.stop("Audit finished") }
    func state() throws -> [String:Any] {
        try chat.phone(JSONDecoder().decode(PhoneRequest.self, from:Data(#"{"action":"state"}"#.utf8)))
    }
    func presentation() throws -> [String:Any] { try state()["slideState"] as! [String:Any] }
    let bundle = try JSONSerialization.data(withJSONObject:["markdown":"# First\n\nHello\n\n---\n\n# Second\n\nWorld"])
    chat.event(["ConversationMedia":["id":"deck","kind":"Slides","title":"Narration audit","data":bundle.base64EncodedString()]])
    precondition(try! presentation()["index"] as? Int == 1)
    chat.event(["TextDelta":["text":#"<slide index="2"/>Silent <highlight target="s2-e2"/>text"#]])
    precondition(chat.rows.last?.stringValue == "Silent text")
    precondition(try! presentation()["index"] as? Int == 2)
    precondition(try! presentation()["highlight"] as? String == "s2-e2")
    precondition(chat.slideContext.contains("[s2-e2] World") && !chat.slideContext.contains("Hello"))
    precondition(chat.slideContext.contains("highlight: s2-e2"))
    let serial = try presentation()["serial"] as! Int
    chat.event(["Message":["text":#"<slide index="2"/>Silent <highlight target="s2-e2"/>text"#]])
    precondition(try! presentation()["serial"] as? Int == serial, "Final snapshot must not replay cues")
    chat.event(["Message":["text":#"<point target="s1-e99"/>"#]])
    precondition(chat.slideContext.contains("Available: s1-e1, s1-e2"))
    precondition(try! presentation()["index"] as? Int == 2)
    chat.event(["Message":["text":"<clear/>"]])
    precondition(try! presentation()["highlight"] == nil, "Cue-only silent replies apply")
    chat.event(["Message":["text":#"<slide index="1"/>"#]])
    let remote = ReviewAudio(); remote.phoneSession = UUID(); chat.connect(remote)
    chat.state(.thinking,"Thinking…")
    chat.event(["TextDelta":["text":#"<slide index="2"/>The first sentence. Another sentence"#]])
    precondition(chat.rows.last?.stringValue == "The first sentence.", "Leading cue must not block opening sentence streaming")
    precondition(try! presentation()["index"] as? Int == 1, "Phone cue waits for acknowledged audio")
    chat.event(["TurnCompleted":["status":"Completed","output":#"<slide index="2"/>The first sentence. <highlight target="s2-e2"/>Another sentence.<clear/>"#]])
    var generation = -1, received = 0, heard = false
    let deadline = Date().addingTimeInterval(45)
    while !heard && Date() < deadline {
        let request = try JSONDecoder().decode(PhoneRequest.self, from:JSONSerialization.data(withJSONObject:["action":"exchange","generation":generation,"received":received,"played":received]))
        let packet = try remote.exchange(request)
        if packet["generation"] as? Int != generation { generation = packet["generation"] as! Int; received = 0 }
        if let pcm = packet["pcm"] as? String { received = (packet["offset"] as! Int) + Data(base64Encoded:pcm)!.count / 2 }
        RunLoop.main.run(until:Date().addingTimeInterval(0.02))
        heard = try presentation()["index"] as? Int == 2
    }
    precondition(heard,"Phone playback did not apply leading cue")
    precondition(try! presentation()["highlight"] == nil,"Future passage cue must wait")
    chat.stopCurrentReply()
    let stopped = try presentation()["serial"] as! Int
    RunLoop.main.run(until:Date().addingTimeInterval(0.15))
    precondition(try! presentation()["serial"] as? Int == stopped,"Interrupted cues must stay cancelled")
    print("PASS narration: silent and cue-only replies, deduplicated final snapshots, opening stream, phone playback timing and interruption")
}

@MainActor func auditSlideReadability() async throws {
    let deck = ConversationSlideView(frame: NSRect(x: 0, y: 0, width: 960, height: 584))
    let dark = ["ink":"#edf2ff", "paper":"#101828", "fill":"#1e293b"]
    for source in ["Stop writes", "> Roll back now", "```\nrollback\n```"] {
        _ = try deck.load(JSONSerialization.data(withJSONObject: ["markdown":source, "drawingStyle":dark] as [String:Any]))
        let before = NSBitmapImageRep(data: try await deck.png())!
        deck.cue(["highlight":"s1-e1"])
        let marked = NSBitmapImageRep(data: try await deck.png())!
        let x = marked.pixelsWide / 2, y = marked.pixelsHigh / 2
        precondition(before.colorAt(x:x,y:y) == marked.colorAt(x:x,y:y), "Cue changed the dark surface")
        precondition(before.colorAt(x:112,y:y) != marked.colorAt(x:112,y:y), "Missing outline")
    }
    let svg = #"<svg xmlns="http://www.w3.org/2000/svg" width="3000" height="200"><text y="40">Wide</text></svg>"#
    let assets = ["wide.svg":"data:image/svg+xml;base64," + Data(svg.utf8).base64EncodedString()]
    _ = try deck.load(JSONSerialization.data(withJSONObject:["markdown":"![Wide](wide.svg)\n\n---\n\nNext", "assets":assets] as [String:Any]))
    _ = try await deck.png()
    let zoom = deck.subviews.compactMap { $0 as? NSButton }.first { $0.toolTip == "Zoom diagram" }!
    zoom.performClick(nil)
    let detail = deck.subviews.compactMap { $0 as? ConversationMediaView }.first!
    precondition(detail.picture.frame.width > deck.bounds.width && detail.viewport.hasHorizontalScroller)
    precondition(detail.viewport.allowsMagnification)
    detail.viewport.magnification = 2
    detail.zoom.performClick(nil)
    precondition(detail.viewport.magnification == 1 && detail.picture.frame.width <= detail.viewport.contentSize.width)
    detail.zoom.performClick(nil)
    precondition(detail.picture.frame.width > deck.bounds.width)
    detail.close.performClick(nil)
    precondition(detail.superview == nil)
    zoom.performClick(nil)
    deck.cue(["index":2])
    precondition(!deck.subviews.contains { $0 is ConversationMediaView } && zoom.superview == nil)
}

@available(macOS 26, *)
@MainActor func auditPresentation(_ path: String) async throws {
    try await auditSlideReadability()
    let root = URL(fileURLWithPath:path)
    try FileManager.default.createDirectory(at:root, withIntermediateDirectories:true)
    let library = root.appendingPathComponent("current.json")
    try Data(#"{"messages":[{"text":"Present this","speaker":"You"}]}"#.utf8).write(to:library)
    let ui = VoiceConversation(cli:"/usr/bin/false", saveURL:library)
    let replies = root.appendingPathComponent("replies")
    FileManager.default.createFile(atPath:replies.path, contents:nil)
    ui.writer = try FileHandle(forWritingTo:replies)
    func phone(_ chat: VoiceConversation, _ request: [String:Any] = ["action":"state"]) throws -> [String:Any] {
        try chat.phone(JSONDecoder().decode(PhoneRequest.self, from:JSONSerialization.data(withJSONObject:request)))
    }
    let drawingStyle: [String:Any] = ["fontFamily":"Georgia", "ink":"#123456", "fill":"#abcdef", "paper":"#ffeedd", "strokeWidth":3, "roughness":1, "seed":42]
    let styled = ConversationSlideView(frame:NSRect(x:0,y:0,width:960,height:540))
    func slidePNG(_ style: Any?) async throws -> Data {
        var payload: [String:Any] = ["markdown":"# Styled title\n\nText with **bold** and `code`.\n\n> A quote", "assets":[:]]
        payload["drawingStyle"] = style
        _ = try styled.load(JSONSerialization.data(withJSONObject:payload))
        return try await styled.png()
    }
    let unsafe: [String:Any] = ["fontFamily":"Georgia; color:red", "ink":"#fff", "paper":"</script>", "fill":"url(x)", "strokeWidth":true, "roughness":-1, "seed":Double.infinity]
    precondition(DrawingStyle(unsafe)?.payload.isEmpty == true)
    let decoded = try JSONDecoder().decode(DrawingStyle.self, from:Data(#"{"fontFamily":"</script>","paper":"red","strokeWidth":false}"#.utf8))
    precondition(decoded.payload.isEmpty, "Persisted styles are validated again")
    let classicPNG = try await slidePNG(nil)
    let styledPNG = try await slidePNG(drawingStyle)
    let paper = NSBitmapImageRep(data:styledPNG)!.colorAt(x:10,y:10)!.usingColorSpace(.sRGB)!
    // The existing device-RGB PNG export converts through the display profile.
    precondition(abs(paper.redComponent - 1) < 0.04 && abs(paper.greenComponent - 238.0/255) < 0.04 && abs(paper.blueComponent - 221.0/255) < 0.04, "Slide PNG uses drawingStyle paper")
    let inkPNG = try await slidePNG(["ink":"#ff0000"])
    let fillPNG = try await slidePNG(["fill":"#00ff00"])
    precondition(inkPNG != classicPNG && fillPNG != classicPNG, "Slide ink and fill affect native rendering")
    let fontPNG = try await slidePNG(["fontFamily":"Georgia"])
    precondition(fontPNG != classicPNG, "Slide font override reaches native text rendering")
    precondition(NSFont(name:"Gallery Ink", size:26) == nil, "Classic and custom slides do not register Gallery Ink")
    let fallbackPNG = try await slidePNG(["fontFamily":"Chalkboard SE, Bradley Hand, Segoe Print, Comic Sans MS, cursive"])
    let galleryPNG = try await slidePNG(["fontFamily":"Gallery Ink, Chalkboard SE, Bradley Hand, Segoe Print, Comic Sans MS, cursive"])
    precondition(NSFont(name:"Gallery Ink", size:26)?.familyName == "Gallery Ink", "Sketch slides register bundled Gallery Ink")
    precondition(galleryPNG != fallbackPNG && galleryPNG != classicPNG, "Sketch slides render Gallery Ink instead of a system fallback")
    try galleryPNG.write(to:root.appendingPathComponent("gallery-ink.png"))
    let galleryFont = try Data(contentsOf:URL(fileURLWithPath:"assets/fonts/GalleryInk-Regular.woff2")).base64EncodedString()
    func svgFontPNG(_ embedded: Bool) async throws -> Data {
        let font = embedded ? "@font-face{font-family:GalleryAudit;src:url(data:font/woff2;base64,\(galleryFont)) format('woff2')}" : ""
        let svg = "<svg xmlns=\"http://www.w3.org/2000/svg\" width=\"800\" height=\"200\"><style>\(font)</style><rect width=\"800\" height=\"200\" fill=\"white\"/><text x=\"20\" y=\"120\" font-size=\"80\" font-family=\"GalleryAudit, serif\">Gallery Ink 123</text></svg>"
        _ = try styled.load(JSONSerialization.data(withJSONObject:["markdown":"![Font](font.svg)", "assets":["font.svg":"data:image/svg+xml;base64," + Data(svg.utf8).base64EncodedString()]]))
        return try await styled.png()
    }
    let fallbackSVG = try await svgFontPNG(false)
    let gallerySVG = try await svgFontPNG(true)
    precondition(gallerySVG != fallbackSVG, "Native SVG rasterization loads embedded Gallery Ink")
    try gallerySVG.write(to:root.appendingPathComponent("gallery-ink-svg.png"))
    let invalidPNG = try await slidePNG(["fontFamily":"</script><script>alert(1)</script>", "ink":"url(https://bad.test)", "fill":12, "paper":"red; color: blue", "strokeWidth":-1])
    precondition(invalidPNG == classicPNG, "Untrusted styles must retain classic appearance")
    let resetPNG = try await slidePNG(nil)
    precondition(resetPNG == classicPNG, "Loading a default deck clears prior style")
    let markdown = "# Introduction\n\n---\n\n# Timing\n\n- Playback\n- Pausing\n\nNotes: Private note."
    let bundle = try JSONSerialization.data(withJSONObject:["markdown":markdown,"assets":[:],"drawingStyle":drawingStyle] as [String:Any])
    var media: [String:Any] = ["kind":"Slides","title":"deck.md","data":bundle.base64EncodedString(),"id":"preview","action":"render","slide":2,"drawingStyle":drawingStyle]
    ui.event(["ConversationMedia":media])
    for _ in 0..<100 {
        if try !Data(contentsOf:replies).isEmpty { break }
        try await Task.sleep(for:.milliseconds(20))
    }
    let response = try JSONSerialization.jsonObject(with:Data(contentsOf:replies)) as! [String:Any]
    let preview = response["mediaResult"] as! [String:Any]
    let pngs = preview["images"] as! [String]
    precondition(pngs.count == 1 && NSImage(data:Data(base64Encoded:pngs[0])!) != nil)
    let output = preview["output"] as! String
    precondition(output.contains("Private note") && output.contains("[s2-e2] Playback"))
    precondition(output.contains(#"<point target="s2-e2"/>"#))
    let portrait = ConversationSlideView(frame:NSRect(x:0,y:0,width:1080,height:608))
    let svg = #"<svg xmlns="http://www.w3.org/2000/svg" width="320" height="600"><rect width="320" height="600" fill="indigo"/></svg>"#
    let images = ["portrait.svg":"data:image/svg+xml;base64," + Data(svg.utf8).base64EncodedString()]
    _ = try portrait.load(JSONSerialization.data(withJSONObject:["markdown":"![Tall diagram](portrait.svg)","assets":images] as [String:Any]))
    let tall = try await portrait.png()
    let bitmap = NSBitmapImageRep(data:tall)!
    precondition(bitmap.pixelsHigh > bitmap.pixelsWide, "Tall graphics should get portrait previews even on wide screens")
    _ = try portrait.load(JSONSerialization.data(withJSONObject:["markdown":"![Tall diagram](portrait.svg)","assets":images,"drawingStyle":drawingStyle] as [String:Any]))
    let styledTall = NSBitmapImageRep(data:try await portrait.png())!
    precondition(styledTall.pixelsWide == bitmap.pixelsWide && styledTall.pixelsHigh == bitmap.pixelsHigh)
    precondition(styledTall.colorAt(x:styledTall.pixelsWide/2,y:styledTall.pixelsHigh/2) == bitmap.colorAt(x:bitmap.pixelsWide/2,y:bitmap.pixelsHigh/2), "Authored SVG pixels remain unchanged")
    let before = try phone(ui)
    precondition(before["slideState"] == nil && (before["visuals"] as! [Any]).isEmpty)
    media["action"] = "show"; media["id"] = "live"; media["slide"] = 1
    ui.event(["ConversationMedia":media])
    let live = try phone(ui), chat = live["chat"] as! String
    let id = (live["slideState"] as! [String:Any])["id"] as! String
    _ = try phone(ui, ["action":"slide","chat":chat,"media":id,"slide":2])
    ui.event(["ChatFiles":["files":[["path":"deck.md","data":Data(markdown.utf8).base64EncodedString()]]]])
    ui.event(["Message":["text":#"<highlight target="s2-e2"/>Watch this."#]])
    let state = try phone(ui), message = (state["messages"] as! [[String:Any]]).last!
    precondition(message["text"] as? String == "Watch this." && ui.rows.last?.superview?.isHidden == false)
    let file = (message["files"] as! [[String:Any]])[0]
    let download = try phone(ui, ["action":"attachment","chat":chat,"media":file["id"]!])
    precondition(download["data"] as? String == Data(markdown.utf8).base64EncodedString())
    let restored = VoiceConversation(cli:ui.cli, saveURL:library)
    let restoredVisual = (try phone(restored)["visuals"] as! [[String:Any]]).last!
    precondition((restoredVisual["drawingStyle"] as? NSDictionary)?.isEqual(to:drawingStyle) == true, "Phone metadata preserves drawingStyle after reload")
    let restoredMedia = try phone(restored, ["action":"image","chat":chat,"media":id])
    precondition((restoredMedia["drawingStyle"] as? NSDictionary)?.isEqual(to:drawingStyle) == true, "Phone media includes drawingStyle")
    let position = try phone(restored)["slideState"] as! [String:Any]
    precondition(position["index"] as? Int == 2 && position["highlight"] as? String == "s2-e2")
    restored.event(["ConversationMedia":["action":"hide","id":"hide"]])
    let hidden = try phone(restored)
    precondition(hidden["slideState"] == nil && hidden["mediaHidden"] as? Bool == true)
    // A cue can address an object inside an embed without selecting the entire slide block.
    let drawing = #"<svg xmlns="http://www.w3.org/2000/svg" width="200" height="100" viewBox="0 0 200 100"><rect aria-label="Buffer" x="40" y="20" width="60" height="30"/></svg>"#
    let embedded = try JSONSerialization.data(withJSONObject:[
        "markdown":"# Buffering\n\n![Queue](queue.svg)",
        "assets":["queue.svg":"data:image/svg+xml;base64," + Data(drawing.utf8).base64EncodedString()]
    ] as [String:Any])
    var diagram: [String:Any] = ["kind":"Slides","id":"embedded","title":"queue.md","data":embedded.base64EncodedString()]
    diagram["targets"] = ConversationSlideView.targets(diagram)
    restored.event(["ConversationMedia":diagram])
    precondition(restored.slideContext.contains("[s1-e2-t1] Buffer"))
    restored.event(["Message":["text":#"<highlight target="s1-e2-t1"/>Queue."#]])
    let marked = try phone(restored)["slideState"] as! [String:Any]
    let box = marked["highlightBox"] as! [String:Any]
    precondition(box["ref"] as? String == "s1-e2" && box["x"] as? Double == 0.2)
    let again = VoiceConversation(cli:restored.cli, saveURL:library)
    let recovered = try phone(again)["slideState"] as! [String:Any]
    precondition((recovered["highlightBox"] as? [String:Any])?["ref"] as? String == "s1-e2")
    diagram = ["kind":"SVG","id":"standalone","title":"queue.svg","data":Data(drawing.utf8).base64EncodedString()]
    again.event(["ConversationMedia":diagram])
    precondition(again.slideContext.contains("[s1-e1-t1] Buffer"))
    again.event(["Message":["text":#"<point target="s1-e1-t1"/>Here."#]])
    let pointed = try phone(again)["slideState"] as! [String:Any]
    precondition((pointed["pointBox"] as? [String:Any])?["ref"] as? String == "s1-e1")
    again.event(["Message":["text":"<clear/>"]])
    precondition((try! phone(again)["slideState"] as! [String:Any])["pointBox"] == nil)
    // Safe Bash mmdc groups are targets; primitives, canvas and label pills are not extra targets.
    func svgSelection(_ body: String) -> [[String: Any]] {
        svgTargets(Data((#"<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 600 300">"# + body + "</svg>").utf8))
    }
    let flowTargets = svgSelection(#"""
    <rect width="600" height="300" fill="white"/>
    <g class="mmdc-group" data-id="cluster"><rect x="15" y="15" width="570" height="200" fill="gray"/><text x="25" y="32">Cluster</text></g>
    <g class="mmdc-edge" data-id="edge_1"><path d="M 76 80 L 76 114 Q 76 124 86 124 L 483 124 Q 493 124 493 114 L 493 86.8" fill="none" stroke="gray"/><g transform="translate(493,80) rotate(-90)"><path d="M 0 0 L 9 3.5 L 0 7 L 2.2 3.5 Z" transform="translate(-9,-3.5)"/></g></g>
    <g class="mmdc-edge" data-id="edge_2"><path d="M 120 56 L 234.2 56" fill="none" stroke="gray"/><g transform="translate(241,56)"><path d="M 0 0 L 9 3.5 L 0 7 L 2.2 3.5 Z" transform="translate(-9,-3.5)"/></g></g>
    <g class="mmdc-edge" data-id="edge_3"><path d="M 329 56 L 442.2 56" fill="none" stroke="gray"/><g transform="translate(449,56)"><path d="M 0 0 L 9 3.5 L 0 7 L 2.2 3.5 Z" transform="translate(-9,-3.5)"/></g></g>
    <g class="mmdc-node" data-id="A"><rect x="32" y="32" width="88" height="48"/><text x="76" y="60" text-anchor="middle">Same</text></g>
    <g class="mmdc-node" data-id="B"><rect x="449" y="32" width="88" height="48"/><text x="493" y="60" text-anchor="middle">Same</text></g>
    <g class="mmdc-node" data-id="C"><rect x="241" y="32" width="88" height="48"/><text x="285" y="60" text-anchor="middle">Other</text></g>
    <g class="mmdc-label-pill"><rect x="474" y="91" width="39" height="23"/><text x="494" y="106" text-anchor="middle">yes</text></g>
    <g class="mmdc-label-pill"><rect x="160" y="42" width="40" height="23"/><text x="180" y="57" text-anchor="middle">next</text></g>
    """#)
    precondition(Set(flowTargets.compactMap { $0["label"] as? String }) == ["Cluster", "Same (A)", "Same (B)", "Other", "Same (A) → Same (B): yes", "Same (A) → Other: next", "Other → Same (B)"])
    precondition(flowTargets.count == 7)
    let arrow = flowTargets.first { $0["label"] as? String == "Same (A) → Other: next" }!
    precondition((arrow["x"] as! Double) + (arrow["w"] as! Double) >= 241.0/600, "Include the transformed arrowhead")
    let same = flowTargets.first { $0["label"] as? String == "Same (B)" }!
    precondition(same["x"] as! Double == 449.0/600 && same["w"] as! Double == 88.0/600)
    let routedTargets = svgSelection(#"""
    <g class="mmdc-edge" data-id="right"><path d="M 100 80 L 300 80 L 300 250" fill="none" stroke="gray"/></g>
    <g class="mmdc-edge" data-id="left"><path d="M 100 80 L 100 250 L 300 250" fill="none" stroke="gray"/></g>
    <g class="mmdc-node" data-id="A"><rect x="80" y="40" width="40" height="40"/><text x="100" y="65">A</text></g>
    <g class="mmdc-node" data-id="B"><rect x="280" y="250" width="40" height="40"/><text x="300" y="275">B</text></g>
    <g class="mmdc-label-pill"><rect x="80" y="170" width="40" height="24"/><text x="100" y="187">left</text></g>
    <g class="mmdc-label-pill"><rect x="280" y="140" width="40" height="24"/><text x="300" y="157">right</text></g>
    """#)
    precondition(routedTargets.count == 4 && routedTargets[0]["label"] as? String == "A → B: right" && routedTargets[1]["label"] as? String == "A → B: left", "Match the actual path, even when edge bounding boxes coincide")
    let pieTargets = svgSelection(#"""
    <path class="mmdc-pie-slice" d="M 100 100 L 150 150 Z" fill="blue"/>
    <path class="mmdc-pie-slice" d="M 100 100 L 100 20 A 80 80 0 0 1 180 100 Z" fill="blue"/>
    <path class="mmdc-pie-slice" d="M 100 100 L 180 100 A 80 80 0 1 1 100 20 Z" fill="blue"/>
    <g class="mmdc-node" data-id="legend_2"><rect x="220" y="80" width="140" height="24"/><text x="225" y="98">Cats (60.0%)</text></g>
    <g class="mmdc-node" data-id="legend_1"><rect x="220" y="40" width="140" height="24"/><text x="225" y="58">Dogs (40.0%)</text></g>
    <g class="mmdc-node" data-id="legend_0"><text x="225" y="138">Zero (0.0%)</text></g>
    """#)
    precondition(pieTargets.count == 5 && pieTargets[0]["label"] as? String == "Slice: Dogs (40.0%)" && pieTargets[1]["label"] as? String == "Slice: Cats (60.0%)")
    let ganttTargets = svgSelection(#"""
    <g class="mmdc-node" data-id="label_a1"><rect x="32" y="128" width="120" height="24" fill="transparent" stroke="transparent"/><text x="32" y="145" textLength="41.32">Design</text></g>
    <g class="mmdc-node" data-id="a1"><rect x="184" y="128" width="257" height="24" fill="blue"/></g>
    <g class="mmdc-node" data-id="schedule_a1"><rect x="184" y="176" width="400" height="24" fill="transparent" stroke="transparent"/><text x="184" y="193" textLength="169.25">2026-01-01 → 2026-01-04</text></g>
    """#)
    precondition(ganttTargets.count == 1 && ganttTargets[0]["label"] as? String == "Design: 2026-01-01 → 2026-01-04")
    precondition(ganttTargets[0]["w"] as! Double == 409.0/600, "Transparent layout rectangles must not enlarge the task")
    let sequenceTargets = svgSelection(#"""
    <g class="mmdc-note" data-id="note_1"><rect x="360" y="90" width="150" height="40"/><text x="380" y="115">Remember</text></g>
    <g class="mmdc-edge" data-id="seq_msg_1"><path d="M 86 138 L 243.2 138" fill="none" stroke="gray"/></g>
    <g class="mmdc-edge" data-id="seq_msg_2"><path d="M 250 190 L 92.8 190" fill="none" stroke="gray"/></g>
    <g class="mmdc-node" data-id="Alice"><rect x="32" y="32" width="108" height="44"/><text x="86" y="56" text-anchor="middle">Same</text></g>
    <g class="mmdc-node" data-id="Alice__footer"><rect x="32" y="224" width="108" height="44"/><text x="86" y="248" text-anchor="middle">Same</text></g>
    <g class="mmdc-node" data-id="Bob"><rect x="196" y="32" width="108" height="44"/><text x="250" y="56" text-anchor="middle">Same</text></g>
    <g class="mmdc-node" data-id="Bob__footer"><rect x="196" y="224" width="108" height="44"/><text x="250" y="248" text-anchor="middle">Same</text></g>
    <g class="mmdc-label-pill"><rect x="144" y="108" width="48" height="24"/><text x="168" y="124" text-anchor="middle">Hello</text></g>
    <g class="mmdc-label-pill"><rect x="144" y="160" width="48" height="24"/><text x="168" y="176" text-anchor="middle">Reply</text></g>
    """#)
    precondition(sequenceTargets.count == 7 && sequenceTargets[0]["label"] as? String == "Remember" && sequenceTargets[1]["label"] as? String == "Same (Alice) → Same (Bob): Hello" && sequenceTargets[2]["label"] as? String == "Same (Bob) → Same (Alice): Reply")
    let graphvizTargets = svgSelection(#"""
    <g class="graph" transform="translate(10,100)"><title>G</title><polygon fill="white" points="-4,4 -4,-94 204,-94 204,4"/>
    <g class="node"><title>a</title><ellipse cx="30" cy="-60" rx="25" ry="15"/><text x="30" y="-56" text-anchor="middle">Start</text></g>
    <g class="edge"><title>a-&gt;b</title><path d="M 55 -60 L 140 -60" stroke="black" fill="none"/><polygon points="140,-64 150,-60 140,-56"/></g></g>
    """#)
    precondition(graphvizTargets.count == 2 && graphvizTargets[0]["label"] as? String == "Start" && graphvizTargets[1]["label"] as? String == "a->b")
    let staleMetadata = try JSONSerialization.data(withJSONObject:[["x":0,"y":0,"w":1,"h":1,"label":"Obsolete"]]).base64EncodedString()
    let legacyTargets = svgSelection("<metadata id=\"hey-targets\">\(staleMetadata)</metadata>" + #"<g transform="translate(40,20)"><rect aria-label="Actual shape" width="60" height="30"/></g>"#)
    precondition(legacyTargets.count == 1 && legacyTargets[0]["label"] as? String == "Actual shape" && legacyTargets[0]["x"] as! Double == 40.0/600)
    print("PASS mmdc grouped nodes, arrows, duplicate labels, pie legends, Gantt tasks, sequence messages and generic SVG/Graphviz")
    let circuit = circuitTargets("$ 1 5e-6 10 50 5 50\nr 64 64 160 64 0 1000\nc 160 64 160 128 0 1e-6 0")
    precondition(circuit.count == 2 && circuit[0]["component"] as? Int == 0)
    precondition(circuit[1]["label"] as? String == "Capacitor 1 (1e-6 F)")
    print("PASS visual selectors, embedded highlights, restore, standalone points, clear and circuit IDs")
    print("PASS private slide preview, manual navigation, generated attachments, reload and hide")
}

func auditPhoneContinuity() {
    let executable = ReaderVoice.auditExecutable
    ReaderVoice.auditExecutable = URL(fileURLWithPath: "/usr/bin/false")
    defer { ReaderVoice.auditExecutable = executable }
    func pcm(_ frames: Int = 16000, rate: Double = 16000, value: Int16) -> AVAudioPCMBuffer {
        let format = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: rate, channels: 1, interleaved: false)!
        let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(max(1, frames)))!
        buffer.frameLength = AVAudioFrameCount(frames)
        buffer.int16ChannelData![0].initialize(repeating: value, count: frames)
        return buffer
    }
    func fetch(_ audio: ReviewAudio, _ generation: Int, _ received: Int, _ played: Int, window: Int? = 3000) -> [String: Any] {
        var fields: [String: Any] = ["action":"exchange", "generation":generation, "received":received, "played":played]
        fields["playbackMilliseconds"] = window
        let request = try! JSONDecoder().decode(PhoneRequest.self, from: JSONSerialization.data(withJSONObject: fields))
        return try! audio.exchange(request, capture: false)
    }
    func samples(_ reply: [String: Any]) -> [Int16] {
        guard let encoded = reply["pcm"] as? String else { return [] }
        return Data(base64Encoded: encoded)!.withUnsafeBytes { Array($0.bindMemory(to: Int16.self)) }
    }
    let first = pcm(value: 11), second = pcm(value: 22)
    let audio = ReviewAudio(); audio.phoneSession = UUID()
    audio.auditPhonePassages([("AA", first, true), ("BB", second, true)])
    var finished: [String] = [], highlights: [String] = [], started = 0
    audio.playbackStarted = { started += 1 }
    audio.speak("AA", following: [("BB", false)], highlight: { highlights.append("A\($0.location)") }, finished: {
        finished.append("A")
        audio.speak("BB", highlight: { highlights.append("B\($0.location)") }, finished: { finished.append("B") })
    })
    let staleCallbacks = audio.auditPhoneCallbacks
    let initial = fetch(audio, -1, 0, 0), generation = initial["generation"] as! Int
    let initialPCM = samples(initial)
    precondition(initial["offset"] as? Int == 0 && initialPCM == Array(repeating: 11, count: 16000) + Array(repeating: 22, count: 8000), "The first cellular packet must already contain adjacent-passage PCM")
    precondition(initial["moreAudio"] as? Bool == true, "Adjacent PCM remaining in the reserve must trigger another exchange")
    precondition(finished.isEmpty && highlights.isEmpty && started == 0, "Supplying audio must not advance heard state")
    precondition(samples(fetch(audio, generation, 24000, 0)) == Array(repeating: 22, count: 8000))
    precondition(samples(fetch(audio, generation, 0, 0)) == initialPCM, "Lost responses must retransmit the same ordered PCM across the boundary")
    _ = fetch(audio, generation, 32000, 15999)
    precondition(finished.isEmpty && highlights == ["A0", "A1"] && started == 1)
    audio.pause()
    precondition(fetch(audio, generation, 15999, 15999)["pcm"] == nil)
    audio.resume()
    let replay = fetch(audio, generation, 15999, 15999)
    precondition(replay["offset"] as? Int == 15999 && samples(replay) == [11] + Array(repeating: 22, count: 16000), "Pause and resumption must preserve unheard frames from both passages")
    let boundary = fetch(audio, generation, 32000, 16000)
    precondition(boundary["generation"] as? Int == generation && finished == ["A"] && highlights == ["A0", "A1"])
    precondition(fetch(audio, generation - 1, 32000, 32000)["pcm"] == nil && finished == ["A"], "A retired generation cannot acknowledge or mislabel the remaining stream")
    staleCallbacks.0(); staleCallbacks.1()
    precondition(finished == ["A"] && highlights == ["A0", "A1"], "Retired passage callbacks must not touch its successor")
    _ = fetch(audio, generation, 32000, 20000)
    precondition(highlights == ["A0", "A1", "B0"] && started == 2, "Following-passage highlights use its relative heard cursor")
    _ = fetch(audio, generation, 32000, 31999)
    precondition(finished == ["A"])
    _ = fetch(audio, generation, 32000, 32000)
    precondition(finished == ["A", "B"] && highlights == ["A0", "A1", "B0", "B1"])
    audio.stop()

    // Metadata arriving during playback must retain the current callbacks and
    // any following PCM that has already reached the phone.
    let refreshed = ReviewAudio(); refreshed.phoneSession = UUID()
    refreshed.auditPhonePassages([("AA", first, true)])
    var refreshFinished = 0, refreshWords = 0, refreshStarted = 0, refreshRendered: [String] = []
    refreshed.playbackStarted = { refreshStarted += 1 }
    refreshed.auditPhoneSynthesis = { text in refreshRendered.append(text); return second }
    refreshed.speak("AA", highlight: { _ in refreshWords += 1 }, finished: { refreshFinished += 1 })
    let refreshOpening = fetch(refreshed, -1, 0, 0), refreshGeneration = refreshOpening["generation"] as! Int
    _ = fetch(refreshed, refreshGeneration, 16000, 1)
    let refreshCallbacks = refreshed.auditPhoneCallbacks
    refreshed.refreshPhoneFollowing([("BB", false)])
    precondition(refreshRendered == ["BB"] && refreshFinished == 0)
    refreshCallbacks.0(); refreshCallbacks.1()
    let refreshPacket = fetch(refreshed, refreshGeneration, 16000, 1)
    precondition(refreshPacket["generation"] as? Int == refreshGeneration && refreshPacket["offset"] as? Int == 16000 && samples(refreshPacket) == Array(repeating: 22, count: 16000))
    refreshed.refreshPhoneFollowing([])
    let refreshReplay = fetch(refreshed, refreshGeneration, 16000, 1)
    precondition(samples(refreshReplay) == samples(refreshPacket), "Refreshing metadata cannot delete sent but unheard PCM")
    _ = fetch(refreshed, refreshGeneration, 32000, 15999)
    precondition(refreshWords == 2 && refreshStarted == 1 && refreshFinished == 0, "Metadata refresh must preserve word progress and heard-only completion")
    _ = fetch(refreshed, refreshGeneration, 32000, 16000)
    precondition(refreshFinished == 1)
    refreshed.stop()

    if #available(macOS 26, *) {
        let root = URL(fileURLWithPath: FileManager.default.currentDirectoryPath).appendingPathComponent(".phone-lookahead-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let chat = VoiceConversation(cli: "/usr/bin/false", saveURL: root.appendingPathComponent("current.json"))
        let published = ReviewAudio(); published.phoneSession = UUID(); chat.audio = published
        let openingText = "The opening sentence is ready.", followingText = "The following sentence arrives later."
        var publishedTexts: [String] = []
        published.auditPhoneSynthesis = { text in publishedTexts.append(text); return text == openingText ? first : second }
        func currentPassage() -> String {
            let request = try! JSONDecoder().decode(PhoneRequest.self, from: JSONSerialization.data(withJSONObject: ["action":"state", "session":published.phoneSession!.uuidString]))
            return try! chat.phone(request)["passage"] as! String
        }
        chat.state(.thinking, "Thinking…")
        chat.event(["TextDelta":["text":openingText + " More"]])
        precondition(publishedTexts == [openingText] && currentPassage() == openingText)
        let openingPacket = fetch(published, -1, 0, 0), publishedGeneration = openingPacket["generation"] as! Int
        chat.event(["Message":["text":openingText + "\n\n" + followingText]])
        precondition(publishedTexts == [openingText, followingText] && currentPassage() == openingText, "Publishing B while A plays must synthesize B before A is heard")
        let followingPacket = fetch(published, publishedGeneration, 16000, 0)
        precondition(followingPacket["generation"] as? Int == publishedGeneration && followingPacket["offset"] as? Int == 16000 && samples(followingPacket) == Array(repeating: 22, count: 16000))
        precondition(currentPassage() == openingText, "Prefetching B must not finish A")
        _ = fetch(published, publishedGeneration, 32000, 16000)
        precondition(currentPassage() == followingText)
        _ = fetch(published, publishedGeneration, 32000, 31999)
        precondition(currentPassage() == followingText)
        _ = fetch(published, publishedGeneration, 32000, 32000)
        precondition(currentPassage().isEmpty && publishedTexts == [openingText, followingText], "Each passage must finish only when heard, without repeated synthesis")
        chat.stop("Done")
    }

    // A single delayed acknowledgement can cover more than one passage, but
    // pause/suspension still withhold completion until playback resumes.
    for suspended in [false, true] {
        let batched = ReviewAudio(); batched.phoneSession = UUID()
        batched.auditPhonePassages([("AA", first, true), ("BB", second, true)])
        var completed = 0
        batched.speak("AA", following: [("BB", false)], highlight: { _ in }, finished: {
            completed += 1
            batched.speak("BB", highlight: { _ in }, finished: { completed += 1 })
        })
        let batchGeneration = fetch(batched, -1, 0, 0)["generation"] as! Int
        _ = fetch(batched, batchGeneration, 24000, 0)
        if suspended { batched.suspend() } else { batched.pause() }
        let held = fetch(batched, batchGeneration, 32000, 32000)
        precondition(completed == 0 && held["paused"] as? Bool == true && held["pcm"] == nil)
        if suspended { batched.stop(); continue }
        batched.resume()
        _ = fetch(batched, batchGeneration, 32000, 32000)
        precondition(completed == 2)
        batched.stop()
    }

    let streaming = ReviewAudio(); streaming.phoneSession = UUID()
    streaming.auditPhonePassages([("AA", first, false)])
    var streamFinished = false
    streaming.speak("AA", highlight: { _ in }, finished: { streamFinished = true })
    let streamGeneration = fetch(streaming, -1, 0, 0)["generation"] as! Int
    _ = fetch(streaming, streamGeneration, 16000, 16000)
    precondition(!streamFinished, "Hearing currently rendered PCM cannot finish incomplete synthesis")
    streaming.auditPhoneCompletePassage(0)
    _ = fetch(streaming, streamGeneration, 16000, 16000)
    precondition(streamFinished)
    streaming.stop()

    for rate in [16000.0, 24000.0] {
        let waiting = ReviewAudio(); waiting.phoneSession = UUID()
        waiting.auditPhonePassages([("AA", first, true), ("BB", pcm(Int(rate), rate: rate, value: 22), false)])
        var ends = 0
        waiting.speak("AA", following: [("BB", false)], highlight: { _ in }, finished: {
            ends += 1
            waiting.speak("BB", highlight: { _ in }, finished: { ends += 1 })
        })
        let opening = fetch(waiting, -1, 0, 0), oldGeneration = opening["generation"] as! Int
        precondition(samples(opening) == Array(repeating: 11, count: 16000))
        precondition(samples(fetch(waiting, oldGeneration, 16000, 8000)).isEmpty && ends == 0, "Pending next synthesis must not be skipped")
        waiting.auditPhoneCompletePassage(1)
        let prefetched = fetch(waiting, oldGeneration, 16000, 8000)
        precondition(samples(prefetched).count == (rate == 16000 ? 16000 : 0), "Incompatible sample clocks must wait for the heard boundary")
        let transition = fetch(waiting, oldGeneration, 16000, 16000)
        let nextGeneration = transition["generation"] as! Int
        precondition(ends == 1 && transition["rate"] as? Int == Int(rate))
        precondition(nextGeneration == oldGeneration + (rate == 16000 ? 0 : 1))
        precondition(transition["offset"] as? Int == (rate == 16000 ? 16000 : 0))
        precondition(samples(transition) == Array(repeating: 22, count: Int(rate)))
        if rate != 16000 {
            _ = fetch(waiting, oldGeneration, 48000, 48000)
            precondition(ends == 1, "Old-clock acknowledgements cannot finish the new clock")
        }
        _ = fetch(waiting, nextGeneration, rate == 16000 ? 32000 : Int(rate), rate == 16000 ? 32000 : Int(rate))
        precondition(ends == 2)
        waiting.stop()
    }

    // The next passage can remain unavailable even after the current one is heard.
    for rate in [16000.0, 24000.0] {
        let late = ReviewAudio(); late.phoneSession = UUID()
        late.auditPhonePassages([("AA", first, true), ("BB", pcm(0, rate: rate, value: 22), false)])
        var lateEnds = 0
        late.speak("AA", following: [("BB", false)], highlight: { _ in }, finished: {
            lateEnds += 1
            late.speak("BB", highlight: { _ in }, finished: { lateEnds += 1 })
        })
        let lateGeneration = fetch(late, -1, 0, 0)["generation"] as! Int
        let lateReply = fetch(late, lateGeneration, 16000, 16000)
        precondition(lateEnds == 1 && lateReply["generation"] as? Int == lateGeneration && lateReply["pcm"] == nil)
        late.auditPhoneCompletePassage(0, buffer: pcm(Int(rate), rate: rate, value: 22))
        let ready = fetch(late, lateGeneration, 16000, 16000)
        let nextGeneration = ready["generation"] as! Int
        precondition(nextGeneration == lateGeneration + (rate == 16000 ? 0 : 1))
        precondition(ready["offset"] as? Int == (rate == 16000 ? 16000 : 0) && samples(ready).count == Int(rate))
        let end = rate == 16000 ? 32000 : Int(rate)
        _ = fetch(late, nextGeneration, end, end)
        precondition(lateEnds == 2)
        late.stop()
    }

    // Shrinking the preview window may retire unsent synthesis, but not audio
    // already supplied to the phone. Both cases retain the same ordered clock.
    for supplied in [false, true] {
        let changing = ReviewAudio(); changing.phoneSession = UUID()
        changing.auditPhonePassages([("AA", first, true), ("BB", second, true), ("CC", pcm(value: 33), true)])
        var changesFinished = 0
        changing.speak("AA", following: [("BB", false), ("CC", false)], highlight: { _ in }, finished: {
            changesFinished += 1
            changing.speak("BB", highlight: { _ in }, finished: { changesFinished += 1 })
        })
        let changingGeneration = fetch(changing, -1, 0, 0)["generation"] as! Int
        if supplied { _ = fetch(changing, changingGeneration, 24000, 0) }
        let remaining = fetch(changing, changingGeneration, 24000, 16000)
        precondition(changesFinished == 1 && remaining["generation"] as? Int == changingGeneration)
        precondition(samples(remaining) == Array(repeating: 22, count: 8000) + (supplied ? Array(repeating: 33, count: 16000) : []))
        precondition(changing.pronunciationVoices.count == (supplied ? 2 : 1))
        changing.stop()
    }

    for legacy in [true, false] {
        let cancelled = ReviewAudio(); cancelled.phoneSession = UUID()
        cancelled.auditPhonePassages([("AA", first, true), ("BB", second, true)])
        var cancellationsFinished = 0
        cancelled.speak("AA", following: [("BB", false)], highlight: { _ in }, finished: { cancellationsFinished += 1 })
        let callbacks = cancelled.auditPhoneCallbacks
        let packet = fetch(cancelled, -1, 0, 0, window: legacy ? nil : 3000)
        let oldGeneration = packet["generation"] as! Int
        precondition(samples(packet).count == (legacy ? 8000 : 24000), "Legacy startup stays at 500 ms; cellular startup stays at 1500 ms")
        if legacy { cancelled.stopPlayback() }
        cancelled.auditPhonePassages([("CC", pcm(value: 33), true)])
        cancelled.speak("CC", highlight: { _ in }, finished: { cancellationsFinished += 1 })
        callbacks.0(); callbacks.1()
        let replacement = fetch(cancelled, oldGeneration, 32000, 32000, window: legacy ? nil : 3000)
        precondition(cancellationsFinished == 0 && replacement["generation"] as? Int != oldGeneration && replacement["offset"] as? Int == 0)
        precondition(samples(replacement).allSatisfy { $0 == 33 } && samples(replacement).count == (legacy ? 8000 : 16000))
        cancelled.stop()
    }
    for interruptAtStart in [false, true] {
        let interrupted = ReviewAudio(); interrupted.phoneSession = UUID()
        interrupted.auditPhonePassages([("AA", first, true)])
        var words = 0, completions = 0
        if interruptAtStart { interrupted.playbackStarted = { interrupted.stopPlayback() } }
        interrupted.speak("AA", highlight: { _ in words += 1; interrupted.stopPlayback() }, finished: { completions += 1 })
        let opening = fetch(interrupted, -1, 0, 0)
        _ = fetch(interrupted, opening["generation"] as! Int, 16000, 16000)
        precondition(words == (interruptAtStart ? 0 : 1) && completions == 0, "Callbacks that stop playback must prevent remaining highlights and completion")
        interrupted.stop()
    }

    // Half-second sentences must maintain the reserve across 1.25-second
    // exchanges without eagerly synthesizing the entire metadata preview.
    let short = ReviewAudio(); short.phoneSession = UUID()
    let texts = (1...65).map { String($0) }
    var rendered: [String] = [], shortFinished = 0
    short.auditPhoneSynthesis = { text in
        rendered.append(text)
        return pcm(8000, value: Int16(text)!)
    }
    func nextShort() {
        guard shortFinished < texts.count else { return }
        short.speak(texts[shortFinished], following: texts.dropFirst(shortFinished + 1).prefix(64).map { ($0, false) }, highlight: { _ in }, finished: {
            shortFinished += 1; nextShort()
        })
    }
    nextShort()
    precondition(rendered == Array(texts.prefix(6)), "Synthesis must stop at three seconds of ready PCM")
    let shortOpening = fetch(short, -1, 0, 0), shortGeneration = shortOpening["generation"] as! Int
    var received = samples(shortOpening).count, played = 0
    received += samples(fetch(short, shortGeneration, received, 0)).count
    precondition(received == 48000 && shortFinished == 0 && rendered.count == 6)
    for _ in 0..<12 {
        precondition(received - played >= 20000, "Short passages starved between 1.25-second exchanges")
        played += 20000
        let reply = fetch(short, shortGeneration, received, played), frames = samples(reply)
        precondition(reply["generation"] as? Int == shortGeneration && reply["offset"] as? Int == received)
        precondition(frames == (received..<played + 48000).map { Int16($0 / 8000 + 1) }, "Short-passage refill lost or reordered PCM")
        received += frames.count
        precondition(received - played == 48000 && shortFinished == played / 8000)
        let reserve = rendered.count * 8000 - played
        precondition(reserve >= 48000 && reserve < 56000 && rendered.count < texts.count, "Lookahead must stay within one passage of three seconds")
    }
    short.stop()
    print("PASS phone continuity: adjacent PCM, late published lookahead, heard completion/highlights, replay, pause/suspension, sample clocks, stale callbacks, legacy startup and bounded short-passage synthesis")
}
