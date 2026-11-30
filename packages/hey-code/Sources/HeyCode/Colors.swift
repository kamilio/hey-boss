import AppKit

enum CodeColor {
    static let success = NSColor(name: nil) { appearance in
        appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
            ? NSColor(srgbRed: 0, green: 212/255, blue: 146/255, alpha: 1)
            : NSColor(srgbRed: 0, green: 122/255, blue: 85/255, alpha: 1)
    }
    static let working = NSColor(name: nil) { appearance in
        appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
            ? NSColor(srgbRed: 81/255, green: 162/255, blue: 1, alpha: 1)
            : NSColor(srgbRed: 20/255, green: 71/255, blue: 230/255, alpha: 1)
    }
    static let failed = NSColor(name: nil) { appearance in
        appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
            ? NSColor(srgbRed: 1, green: 100/255, blue: 103/255, alpha: 1)
            : NSColor(srgbRed: 193/255, green: 0, blue: 7/255, alpha: 1)
    }
    static let commandSelection = NSColor(name: nil) { appearance in
        appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
            ? NSColor(srgbRed: 1, green: 1, blue: 1, alpha: 0.04)
            : NSColor(srgbRed: 244/255, green: 244/255, blue: 245/255, alpha: 1)
    }
    static let popover = NSColor(name: nil) { appearance in
        let value: CGFloat = appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua ? 17/255 : 1
        return NSColor(srgbRed: value, green: value, blue: value, alpha: 1)
    }
    // T3's muted/40 pane composited over the popup, without a live blur layer.
    static let modelPicker = NSColor(name: nil) { appearance in
        let value: CGFloat = appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua ? 20/255 : 253/255
        return NSColor(srgbRed: value, green: value, blue: value, alpha: 1)
    }
    static let pickerBorder = NSColor(name: nil) { appearance in
        appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
            ? NSColor(white: 1, alpha: 0.056)
            : NSColor(srgbRed: 228/255, green: 228/255, blue: 231/255, alpha: 0.7)
    }
    static let pickerFocusRing = NSColor(name: nil) { appearance in
        appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
            ? NSColor(srgbRed: 52/255, green: 107/255, blue: 241/255, alpha: 1)
            : NSColor(srgbRed: 27/255, green: 78/255, blue: 216/255, alpha: 1)
    }
    static let sidebar = NSColor(name: nil) { appearance in
        let value: CGFloat = appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua ? 0 : 250/255
        return NSColor(srgbRed: value, green: value, blue: value, alpha: 1)
    }
    static let sidebarText = NSColor(name: nil) { appearance in
        appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
            ? NSColor(srgbRed: 241/255, green: 243/255, blue: 247/255, alpha: 1)
            : NSColor(srgbRed: 24/255, green: 24/255, blue: 27/255, alpha: 1)
    }
    static let sidebarSecondaryText = NSColor(name: nil) { appearance in
        appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
            ? NSColor(srgbRed: 143/255, green: 143/255, blue: 143/255, alpha: 1)
            : NSColor(srgbRed: 113/255, green: 113/255, blue: 123/255, alpha: 1)
    }
    static let mutedText = NSColor(name: nil) { appearance in
        appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
            ? NSColor(srgbRed: 163/255, green: 163/255, blue: 163/255, alpha: 1)
            : NSColor(srgbRed: 113/255, green: 113/255, blue: 123/255, alpha: 1)
    }
    // T3 mixes the sidebar's muted foreground at 85% with its background.
    static let sidebarIcon = NSColor(name: nil) { appearance in
        appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
            ? NSColor(srgbRed: 138.55/255, green: 138.55/255, blue: 138.55/255, alpha: 1)
            : NSColor(srgbRed: 133.55/255, green: 133.55/255, blue: 142.05/255, alpha: 1)
    }
    static let destructive = NSColor(name: nil) { appearance in
        appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
            ? NSColor(srgbRed: 251/255, green: 65/255, blue: 74/255, alpha: 1)
            : NSColor(srgbRed: 251/255, green: 44/255, blue: 54/255, alpha: 1)
    }
    static let sidebarHover = NSColor(name: nil) { appearance in
        appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
            ? NSColor(srgbRed: 241/255, green: 243/255, blue: 247/255, alpha: 0.08)
            : NSColor(srgbRed: 252/255, green: 252/255, blue: 252/255, alpha: 1)
    }
    static let sidebarControlHover = NSColor(name: nil) { appearance in
        appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
            ? NSColor(srgbRed: 25/255, green: 26/255, blue: 29/255, alpha: 1)
            : NSColor(srgbRed: 244/255, green: 244/255, blue: 245/255, alpha: 1)
    }
    static let sidebarSelection = NSColor(name: nil) { appearance in
        appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
            ? NSColor(srgbRed: 241/255, green: 243/255, blue: 247/255, alpha: 0.11)
            : NSColor(srgbRed: 1, green: 1, blue: 1, alpha: 1)
    }
    static let sidebarSelectionBorder = NSColor(name: nil) { appearance in
        appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
            ? .clear
            : NSColor(srgbRed: 228/255, green: 228/255, blue: 231/255, alpha: 0.7)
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
    static let composerCode = NSColor(name: nil) { appearance in
        appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
            ? NSColor(white: 1, alpha: 0.0352)
            : NSColor(srgbRed: 250/255, green: 250/255, blue: 250/255, alpha: 1)
    }
    static let composerCodeBorder = NSColor(name: nil) { appearance in
        appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
            ? .clear
            : NSColor(srgbRed: 228/255, green: 228/255, blue: 231/255, alpha: 0.7)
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
