import UIKit

struct ConversationAnnouncements {
    private var pending: String?

    mutating func update(_ message: String? = nil, speaking: Bool) -> NSAttributedString? {
        if let message, !message.isEmpty { pending = message }
        guard !speaking, let pending else { return nil }
        self.pending = nil
        // Queue behind VoiceOver's current utterance as well as app reply audio.
        return NSAttributedString(string: pending, attributes: [.accessibilitySpeechQueueAnnouncement: true])
    }

    mutating func reset() { pending = nil }
}
