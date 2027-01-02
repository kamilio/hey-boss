import MediaPlayer

@MainActor
final class SpokenReplyNowPlaying {
    enum Command: Sendable { case play, pause, togglePause, stop }

    private let center = MPRemoteCommandCenter.shared()
    private var targets: [(MPRemoteCommand, Any)] = []
    private var generation = 0
    private var paused = false
    private var canPause = false
    private var togglePause: (() -> Void)?
    private var stop: (() -> Void)?

    // The caller supplies only spoken-reply controls, never model cancellation.
    func update(active: Bool, paused: Bool, canPause: Bool,
                togglePause: @escaping () -> Void, stop: @escaping () -> Void) {
        guard active else { end(); return }
        let changed = targets.isEmpty || self.paused != paused || self.canPause != canPause
        self.paused = paused; self.canPause = canPause
        self.togglePause = togglePause; self.stop = stop
        if targets.isEmpty {
            add(center.playCommand, .play)
            add(center.pauseCommand, .pause)
            add(center.togglePlayPauseCommand, .togglePause)
            add(center.stopCommand, .stop)
            center.nextTrackCommand.isEnabled = false
            center.previousTrackCommand.isEnabled = false
            center.skipForwardCommand.isEnabled = false
            center.skipBackwardCommand.isEnabled = false
            center.seekForwardCommand.isEnabled = false
            center.seekBackwardCommand.isEnabled = false
            center.changePlaybackPositionCommand.isEnabled = false
        }
        if changed { publish() }
    }

    private func add(_ remote: MPRemoteCommand, _ command: Command) {
        let generation = generation
        let target = remote.addTarget { @Sendable [weak self] _ in
            Task { @MainActor in
                guard let self, self.generation == generation else { return }
                _ = self.handle(command)
            }
            return .success
        }
        targets.append((remote, target))
    }

    @discardableResult
    func handle(_ command: Command) -> MPRemoteCommandHandlerStatus {
        guard let stop else { return .noActionableNowPlayingItem }
        if command == .stop {
            end()
            stop()
            return .success
        }
        guard canPause, let togglePause else { return .commandFailed }
        if command == .play && !paused || command == .pause && paused { return .success }
        paused.toggle()
        publish()
        togglePause()
        return .success
    }

    private func publish() {
        center.playCommand.isEnabled = canPause && paused
        center.pauseCommand.isEnabled = canPause && !paused
        center.togglePlayPauseCommand.isEnabled = canPause
        center.stopCommand.isEnabled = true
        // No transcript, chat title, model, identifier, or artwork leaves the app.
        MPNowPlayingInfoCenter.default().nowPlayingInfo = [
            MPMediaItemPropertyTitle: "Spoken reply",
            MPMediaItemPropertyArtist: "Hey Boss",
            MPNowPlayingInfoPropertyMediaType: MPNowPlayingInfoMediaType.audio.rawValue,
            MPNowPlayingInfoPropertyPlaybackRate: paused ? 0.0 : 1.0,
            MPNowPlayingInfoPropertyIsLiveStream: true,
            MPNowPlayingInfoPropertyExcludeFromSuggestions: true,
        ]
    }

    func end() {
        guard !targets.isEmpty else { return }
        generation += 1
        for (command, target) in targets {
            command.removeTarget(target)
            command.isEnabled = false
        }
        targets.removeAll()
        togglePause = nil; stop = nil
        MPNowPlayingInfoCenter.default().nowPlayingInfo = nil
    }
}
