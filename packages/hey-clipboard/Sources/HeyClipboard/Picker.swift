import AppKit
import SwiftUI

final class PickerPanel: NSPanel, NSWindowDelegate {
    private let model: ClipboardApp
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { true }
    init(model: ClipboardApp) {
        self.model = model
        super.init(contentRect: NSRect(x: 0, y: 0, width: 480, height: 300), styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        title = "Hey Clipboard"
        isOpaque = false; backgroundColor = .clear; hasShadow = true
        level = .normal; isReleasedWhenClosed = false; delegate = self
        collectionBehavior = [.moveToActiveSpace, .fullScreenAuxiliary]
        let host = NSHostingView(rootView: PickerView(model: model).clipShape(RoundedRectangle(cornerRadius: 24)))
        host.sizingOptions = []; host.wantsLayer = true; host.layer?.backgroundColor = NSColor.clear.cgColor
        // Clip the entire backing surface, not only the glass decoration. Otherwise
        // the hosting view leaves square corners underneath the rounded material.
        let surface = NSView(frame: NSRect(origin: .zero, size: frame.size))
        surface.wantsLayer = true
        surface.layer?.cornerRadius = 24
        surface.layer?.masksToBounds = true
        let material: NSView
        if #available(macOS 26, *) {
            let glass = NSGlassEffectView(); glass.style = .regular; glass.cornerRadius = 24
            glass.contentView = host; material = glass
        } else {
            let glass = NSVisualEffectView(); glass.material = .popover; glass.blendingMode = .behindWindow; glass.state = .active
            glass.wantsLayer = true; glass.layer?.cornerRadius = 24; glass.layer?.masksToBounds = true
            host.frame = glass.bounds; host.autoresizingMask = [.width, .height]; glass.addSubview(host); material = glass
        }
        material.frame = surface.bounds
        material.autoresizingMask = [.width, .height]
        surface.addSubview(material)
        contentView = surface
    }
    func centerOnMouseScreen() {
        let screen = NSScreen.screens.first { $0.frame.contains(NSEvent.mouseLocation) } ?? NSScreen.main
        guard let frame = screen?.visibleFrame else { return }
        setFrameOrigin(NSPoint(x: frame.midX - self.frame.width / 2, y: frame.midY - self.frame.height / 2 + 45))
    }
    func windowDidResignKey(_ notification: Notification) { model.cycling = false }
    override func sendEvent(_ event: NSEvent) {
        if event.type == .flagsChanged { model.flagsChanged(event.modifierFlags) }
        if event.type == .keyDown {
            // Navigation, confirmation, and cancellation also work while the
            // shortcut's Command and Shift modifiers remain held.
            switch event.keyCode {
            case 9 where model.cycling: model.move(1); return
            case 53: model.dismiss(); return
            case 125: model.move(1); return
            case 126: model.move(-1); return
            case 36, 76: model.pasteSelection(); return
            default: break
            }
            let modifiers = event.modifierFlags.intersection([.command, .control, .option, .shift])
            if modifiers == .command, event.keyCode == 51 { model.deleteSelection(); return }
        }
        super.sendEvent(event)
    }
}

private struct PickerView: View {
    @ObservedObject var model: ClipboardApp

    var body: some View {
        if model.browsing { HistoryView(model: model, history: model.history) }
        else { QuickPickerView(model: model, history: model.history) }
    }
}

private struct QuickPickerView: View {
    @ObservedObject var model: ClipboardApp
    @ObservedObject var history: History

    var body: some View {
        let selectedID = model.selection?.id
        VStack(spacing: 0) {
            if history.clips.isEmpty {
                VStack(spacing: 12) {
                    Image(systemName: "clipboard").font(.system(size: 26, weight: .light)).foregroundStyle(.teal)
                    Text("Copy something to get started").font(.system(size: 13)).foregroundStyle(.secondary)
                }.frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollViewReader { proxy in
                    ScrollView {
                        LazyVStack(spacing: 6) {
                            ForEach(history.clips) { clip in
                                let selected = selectedID == clip.id
                                Group {
                                    if selected {
                                        VStack(alignment: .leading, spacing: 12) {
                                            HStack(spacing: 6) {
                                                Text(clip.app).lineLimit(1).truncationMode(.tail)
                                                Text("·")
                                                Text(clip.copiedAt, style: .relative).lineLimit(1)
                                                Spacer(minLength: 8)
                                                Image(systemName: "return").foregroundStyle(.teal)
                                            }.font(.system(size: 11, weight: .medium)).foregroundStyle(.secondary)
                                            if let image = history.thumbnail(clip) {
                                                Image(nsImage: image).resizable().scaledToFit()
                                                    .frame(maxWidth: .infinity).frame(height: 130)
                                                    .clipShape(RoundedRectangle(cornerRadius: 8))
                                            } else {
                                                Text(clip.preview).font(.system(size: 18, weight: .medium))
                                                    .lineSpacing(3).lineLimit(5).truncationMode(.tail)
                                                    .fixedSize(horizontal: false, vertical: true)
                                                    .frame(maxWidth: .infinity, alignment: .leading)
                                            }
                                        }.padding(16)
                                    } else {
                                        HStack(spacing: 10) {
                                            if let image = history.thumbnail(clip) {
                                                Image(nsImage: image).resizable().scaledToFit().frame(width: 24, height: 24)
                                                    .clipShape(RoundedRectangle(cornerRadius: 4))
                                            }
                                            Text(clip.preview).font(.system(size: 11))
                                                .lineLimit(1).truncationMode(.tail)
                                                .frame(maxWidth: .infinity, alignment: .leading)
                                            Text(clip.app).font(.system(size: 10))
                                                .lineLimit(1).truncationMode(.tail).frame(width: 72, alignment: .trailing)
                                        }.foregroundStyle(.secondary)
                                            .padding(.horizontal, 14)
                                            // Text, images, and long app names occupy the same collapsed row.
                                            .frame(height: 32).clipped()
                                    }
                                }
                                    .background {
                                        if selected {
                                            if #available(macOS 26, *) {
                                                RoundedRectangle(cornerRadius: 16).fill(.clear)
                                                    .glassEffect(.regular.tint(.teal.opacity(0.07)), in: .rect(cornerRadius: 16))
                                            } else {
                                                RoundedRectangle(cornerRadius: 16).fill(.teal.opacity(0.12))
                                            }
                                        }
                                    }
                                    .overlay(alignment: .leading) {
                                        if selected { Capsule().fill(.teal).frame(width: 3, height: 32) }
                                    }
                                    .contentShape(RoundedRectangle(cornerRadius: 16))
                                    .onTapGesture(count: 2) { model.selected = clip.id; model.pasteSelection() }
                                    .onTapGesture { model.selected = clip.id }
                                    .id(clip.id)
                            }
                        }.padding(12)
                    }
                    .scrollIndicators(.never)
                    .onChange(of: model.selected) { _, id in if let id { proxy.scrollTo(id, anchor: .center) } }
                }
            }
            if let warning = model.message {
                Text(warning).font(.system(size: 11)).foregroundStyle(.secondary).padding(.horizontal, 18).padding(.bottom, 8)
            }
            HStack {
                Text("\((history.clips.firstIndex { $0.id == selectedID }).map { $0 + 1 } ?? 0)")
                    .fontWeight(.medium).foregroundStyle(.primary)
                Text("/ \(history.clips.count)")
                Spacer()
                Text("↑ ↓").tracking(3).padding(.trailing, 10)
                Label("Paste", systemImage: "return")
            }.font(.system(size: 11)).foregroundStyle(.secondary)
                .padding(.horizontal, 24).padding(.top, 5).padding(.bottom, 16)
        }
    }
}

private struct HistoryView: View {
    @ObservedObject var model: ClipboardApp
    @ObservedObject var history: History
    @FocusState private var searchFocused: Bool

    var body: some View {
        let selection = model.selection
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                HStack(spacing: 9) {
                    Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                    TextField("Search clipboard history", text: $model.query)
                        .textFieldStyle(.plain).focused($searchFocused).accessibilityLabel("Search clipboard history")
                    if !model.query.isEmpty {
                        Button { model.query = "" } label: { Image(systemName: "xmark.circle.fill").foregroundStyle(.secondary) }
                            .buttonStyle(.plain).accessibilityLabel("Clear search")
                    }
                }.padding(12).background(.primary.opacity(0.045), in: RoundedRectangle(cornerRadius: 12))
                Button { model.pinsOnly.toggle() } label: {
                    Image(systemName: model.pinsOnly ? "pin.fill" : "pin").foregroundStyle(model.pinsOnly ? Color.teal : .secondary)
                        .frame(width: 38, height: 38)
                }.buttonStyle(.plain).background(.primary.opacity(0.045), in: RoundedRectangle(cornerRadius: 12))
                    .help("Show pinned entries").accessibilityLabel("Show pinned entries")
                Button { model.togglePause() } label: {
                    Image(systemName: model.paused ? "play.fill" : "pause.fill")
                }.buttonStyle(.plain).foregroundStyle(.secondary)
                    .accessibilityLabel(model.paused ? "Resume capture" : "Pause capture")
                Button { model.dismiss() } label: { Image(systemName: "xmark") }
                    .buttonStyle(.plain).foregroundStyle(.secondary).padding(.leading, 8).accessibilityLabel("Close")
            }.padding(.horizontal, 24).padding(.top, 20).padding(.bottom, 12)
            if let warning = history.warning ?? model.message {
                Text(warning).font(.system(size: 12)).foregroundStyle(.secondary).padding(.horizontal, 24).padding(.bottom, 8)
            }
            if model.visible.isEmpty {
                VStack(spacing: 12) {
                    Image(systemName: model.query.isEmpty ? "clipboard" : "magnifyingglass").font(.system(size: 32, weight: .light)).foregroundStyle(.teal)
                    Text(model.query.isEmpty ? "Copy something to get started" : "No matching clips").font(.system(size: 16, weight: .medium))
                    Text(model.query.isEmpty ? "Your last 40 clips stay on this Mac. Pin the ones you want to keep." : "Try a word from the text or the app you copied it from.")
                        .font(.system(size: 12)).foregroundStyle(.secondary).multilineTextAlignment(.center).frame(maxWidth: 330)
                }.frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollViewReader { proxy in
                    ScrollView {
                        LazyVStack(spacing: 3) {
                            ForEach(model.visible) { clip in
                                HStack(alignment: .top, spacing: 12) {
                                    if let image = history.thumbnail(clip) {
                                        Image(nsImage: image).resizable().scaledToFit().frame(width: 54, height: 42)
                                            .clipShape(RoundedRectangle(cornerRadius: 6))
                                    } else {
                                        Image(systemName: clip.pinned ? "pin.fill" : "doc.on.clipboard")
                                            .font(.system(size: 13)).foregroundStyle(.teal).frame(width: 20).padding(.top, 3)
                                    }
                                    VStack(alignment: .leading, spacing: 6) {
                                        Text(clip.preview).font(.system(size: 13)).lineLimit(2).frame(maxWidth: .infinity, alignment: .leading)
                                        HStack(spacing: 6) {
                                            Text(clip.app)
                                            Text("·")
                                            Text(clip.copiedAt, style: .relative)
                                        }.font(.system(size: 10)).foregroundStyle(.secondary)
                                    }
                                    if selection?.id == clip.id {
                                        Image(systemName: "return").font(.system(size: 12)).foregroundStyle(.teal).padding(.top, 3)
                                    }
                                }
                                .padding(13).frame(maxWidth: .infinity, alignment: .leading)
                                .background(.teal.opacity(selection?.id == clip.id ? 0.13 : 0), in: RoundedRectangle(cornerRadius: 13))
                                .contentShape(Rectangle())
                                .onTapGesture(count: 2) { model.selected = clip.id; model.pasteSelection() }
                                .onTapGesture { model.selected = clip.id }
                                .contextMenu {
                                    Button("Copy") { model.selected = clip.id; model.copySelection() }
                                    Button(clip.pinned ? "Unpin" : "Pin") { history.pin(clip.id, !clip.pinned) }
                                    Divider()
                                    Button("Delete", role: .destructive) { history.delete(clip.id) }
                                }
                                .id(clip.id)
                            }
                        }.padding(.horizontal, 14).padding(.vertical, 2)
                    }
                    .onChange(of: model.selected) { _, id in if let id { proxy.scrollTo(id) } }
                }
                Divider().padding(.horizontal, 24).padding(.top, 8)
                if let clip = selection {
                    ScrollView {
                        if let image = history.thumbnail(clip) {
                            Image(nsImage: image).resizable().scaledToFit().frame(maxWidth: .infinity, maxHeight: 100).padding(5)
                        } else {
                            Text(clip.text).font(.system(size: 12)).textSelection(.enabled)
                                .frame(maxWidth: .infinity, alignment: .leading).padding(.horizontal, 24).padding(.vertical, 12)
                        }
                    }.frame(height: 110)
                }
            }
            Divider().padding(.horizontal, 24)
            HStack(spacing: 12) {
                Label(model.cycling ? "Release ⌘⇧ to paste" : model.paused ? "Capture paused" : "On this Mac", systemImage: model.cycling ? "return" : model.paused ? "pause.circle" : "lock.shield")
                    .foregroundStyle(.secondary)
                Spacer()
                if let clip = selection {
                    Button { history.pin(clip.id, !clip.pinned) } label: { Image(systemName: clip.pinned ? "pin.slash" : "pin") }
                        .buttonStyle(.plain).help(clip.pinned ? "Unpin" : "Pin").accessibilityLabel(clip.pinned ? "Unpin" : "Pin")
                    Button("Copy") { model.copySelection() }.buttonStyle(.plain)
                    Button { model.pasteSelection() } label: { Label("Paste", systemImage: "return").padding(.horizontal, 9).padding(.vertical, 6) }
                        .buttonStyle(.plain).foregroundStyle(.teal).background(.teal.opacity(0.12), in: Capsule())
                }
            }.font(.system(size: 11, weight: .medium)).padding(.horizontal, 24).padding(.vertical, 14)
        }
        .onAppear { searchFocused = true }
        .onReceive(model.$browsing) { if $0 { searchFocused = true } }
        .onChange(of: model.query) { _, _ in model.selected = model.visible.first?.id }
        .onChange(of: model.pinsOnly) { _, _ in model.selected = model.visible.first?.id }
    }
}
