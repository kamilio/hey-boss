import AppKit
import AVKit
import CameraCore
import SwiftUI

/// An independent, muted preview. It never touches CameraEngine or its output.
final class LoopPlayer: NSObject, NSWindowDelegate {
    private var window: NSWindow?
    private var host: NSHostingView<LoopPlayerContent>?
    let player = AVQueuePlayer()
    private(set) var looper: AVPlayerLooper?

    func show(_ url: URL) {
        player.pause(); looper?.disableLooping(); player.removeAllItems()
        player.isMuted = true
        looper = AVPlayerLooper(player: player, templateItem: AVPlayerItem(url: url))
        let content = LoopPlayerContent(url: url, player: player)
        if let host { host.rootView = content }
        else {
            let panel = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 820, height: 560),
                styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView], backing: .buffered, defer: false)
            panel.titlebarAppearsTransparent = true; panel.titleVisibility = .hidden; panel.titlebarSeparatorStyle = .none
            panel.isOpaque = false; panel.backgroundColor = .clear; panel.isReleasedWhenClosed = false
            panel.minSize = NSSize(width: 480, height: 360); panel.delegate = self
            let view = NSHostingView(rootView: content); view.sizingOptions = []
            view.wantsLayer = true; view.layer?.backgroundColor = NSColor.clear.cgColor
            let glass = NSGlassEffectView(); glass.style = .regular; glass.cornerRadius = 20; glass.contentView = view
            panel.contentView = glass; panel.center(); window = panel; host = view
        }
        window?.title = "Loop preview — \(url.deletingPathExtension().lastPathComponent)"
        if window?.isMiniaturized == true { window?.deminiaturize(nil) }
        window?.makeKeyAndOrderFront(nil); NSApp.activate()
        player.play()
    }
    func windowWillClose(_ notification: Notification) {
        player.pause(); looper?.disableLooping(); looper = nil; player.removeAllItems()
    }
}

private struct LoopPlayerContent: View {
    let url: URL
    let player: AVQueuePlayer
    @State private var loopified = false
    @State private var scrubbing = false
    @State private var position = 0.0
    @State private var resumeAfterScrubbing = false
    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text(url.deletingPathExtension().lastPathComponent).font(.headline).lineLimit(1)
                Spacer()
                if loopified { Label("Loopified", systemImage: "checkmark.circle.fill").font(.caption).foregroundStyle(CameraDesign.accent) }
            }
            NativeLoopVideo(player: player)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            TimelineView(.periodic(from: .now, by: 0.2)) { _ in
                let duration = player.currentItem?.duration.seconds ?? 0
                let end = duration.isFinite && duration > 0 ? duration : 1
                let time = player.currentTime().seconds
                let current = time.isFinite ? max(0, time) : 0
                HStack(spacing: 12) {
                    Button {
                        if player.rate == 0 { player.play() } else { player.pause() }
                    } label: { Image(systemName: player.rate == 0 ? "play.fill" : "pause.fill").frame(width: 18) }
                        .buttonStyle(.glass).keyboardShortcut(.space, modifiers: [])
                        .help(player.rate == 0 ? "Play" : "Pause")
                        .accessibilityLabel(player.rate == 0 ? "Play preview" : "Pause preview")
                    Slider(value: Binding(get: {
                        min(end, max(0, scrubbing ? position : current))
                    }, set: { position = $0 }), in: 0...end, onEditingChanged: { editing in
                        if editing {
                            position = current
                            resumeAfterScrubbing = player.rate != 0; player.pause(); scrubbing = true
                        } else {
                            player.seek(to: CMTime(seconds: position, preferredTimescale: 600), toleranceBefore: .zero, toleranceAfter: .zero)
                            scrubbing = false
                            if resumeAfterScrubbing { player.play() }
                        }
                    }).accessibilityLabel("Preview position")
                    Text("\(Int(scrubbing ? position : current)) / \(Int(end))s")
                        .font(.caption.monospacedDigit()).foregroundStyle(.secondary).frame(width: 76, alignment: .trailing)
                }
            }
            Label("Loops automatically · Preview only", systemImage: "repeat")
                .font(.callout).foregroundStyle(.secondary)
        }.padding(20).tint(CameraDesign.accent)
            .task(id: url) {
                scrubbing = false; position = 0; loopified = false
                loopified = (try? await LoopifiedVideo.contains(AVURLAsset(url: url))) ?? false
            }
    }
}

private struct NativeLoopVideo: NSViewRepresentable {
    let player: AVQueuePlayer
    func makeNSView(context: Context) -> AVPlayerView {
        let view = AVPlayerView(); view.controlsStyle = .none
        view.wantsLayer = true; view.layer?.cornerRadius = 12; view.layer?.masksToBounds = true
        view.videoGravity = .resizeAspect; view.player = player; return view
    }
    func updateNSView(_ view: AVPlayerView, context: Context) { view.player = player }
}
