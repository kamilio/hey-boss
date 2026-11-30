import AppKit

// T3's controls and provider marks, bundled as native vector images.
enum CodeIcon {
    static let resources = Bundle.main.url(forResource: "hey-code_HeyCode", withExtension: "bundle").flatMap(Bundle.init(url:)) ?? .module
    static let search = load("search")
    static let close = load("x")
    static let folder = load("folder")
    static let newThread = load("square-pen")
    static let conversation = load("message-square")
    static let check = load("check")
    static let branch = load("git-branch")
    static let send = load("arrow-up")
    static let steer = load("corner-up-right")
    static let queue = load("list-plus")
    static let refresh = load("rotate-cw")
    static let more = load("ellipsis")
    static let goal = load("target")
    static let working = load("circle-dashed")
    static let waiting = load("circle-dot-dashed")
    static let failed = load("circle-alert")
    static let openAI = load("openai")
    static let claude = load("claude")
    private static func load(_ name: String) -> NSImage {
        let image = NSImage(contentsOf: resources.url(forResource: name, withExtension: "pdf")!)!
        image.size = NSSize(width: 24, height: 24)
        image.isTemplate = true
        return image
    }
}
