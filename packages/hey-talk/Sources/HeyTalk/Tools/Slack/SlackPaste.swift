import AppKit

enum SlackPaste {
    static func quotedInput(in app: NSRunningApplication) -> FocusedInput? {
        guard app.bundleIdentifier == "com.tinyspeck.slackmacgap",
              let input = FocusedInput.read(app: app, forAuto: false),
              (SpeechAX.value(input.element, "AXDOMClassList") as? [String])?.contains("ql-editor") == true else { return nil }
        var ancestor = SpeechAX.element(input.element, "AXParent")
        for _ in 0..<8 {
            guard let node = ancestor else { return nil }
            if SpeechAX.string(node, "AXDescription") == "composer" {
                // Search only this input's controls, never another composer or message history.
                var pending = [node]
                for _ in 0..<128 {
                    guard let control = pending.popLast() else { return nil }
                    if SpeechAX.string(control, "AXDescription") == "Blockquote" {
                        return (SpeechAX.value(control, "AXValue") as? NSNumber)?.boolValue == true ? input : nil
                    }
                    if SpeechAX.string(control, "AXRole") != "AXTextArea" {
                        pending += (SpeechAX.value(control, "AXChildren") as? [AXUIElement] ?? []).reversed()
                    }
                }
                return nil
            }
            ancestor = SpeechAX.element(node, "AXParent")
        }
        return nil
    }

    static func quoted(_ text: String) -> String {
        // Slack's Markdown paste replaces the destination's block formatting.
        // Include the quote in the source so its conversion preserves it.
        text.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n")
            .components(separatedBy: "\n").map { "> " + $0 }.joined(separator: "\n")
    }
}
