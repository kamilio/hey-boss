import AppKit

enum CodeColor {
    static let popover = NSColor(name: nil) { appearance in
        let value: CGFloat = appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua ? 17/255 : 1
        return NSColor(srgbRed: value, green: value, blue: value, alpha: 1)
    }
    static let sidebar = NSColor(name: nil) { appearance in
        let value: CGFloat = appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua ? 0 : 250/255
        return NSColor(srgbRed: value, green: value, blue: value, alpha: 1)
    }
    static let canvas = NSColor(name: nil) { appearance in
        let value: CGFloat = appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua ? 0 : 252/255
        return NSColor(srgbRed: value, green: value, blue: value, alpha: 1)
    }
    // T3's 80% glass surface composited over its canvas, without a live blur layer.
    static let composer = NSColor(name: nil) { appearance in
        let value: CGFloat = appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua ? 14/255 : 254/255
        return NSColor(srgbRed: value, green: value, blue: value, alpha: 1)
    }
    static let text = NSColor(name: nil) { appearance in
        appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
            ? NSColor(srgbRed: 245/255, green: 245/255, blue: 245/255, alpha: 1)
            : NSColor(srgbRed: 24/255, green: 24/255, blue: 27/255, alpha: 1)
    }
    static let message = NSColor(name: nil) { appearance in
        appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
            ? NSColor(srgbRed: 30/255, green: 30/255, blue: 30/255, alpha: 1)
            : NSColor(srgbRed: 235/255, green: 235/255, blue: 237/255, alpha: 1)
    }
}
