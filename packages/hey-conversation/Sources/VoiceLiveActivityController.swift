import ActivityKit
import Foundation

@MainActor final class VoiceLiveActivityController {
    static let shared = VoiceLiveActivityController()

    private var activity: Activity<VoiceActivityAttributes>?
    private var desired: VoiceActivityAttributes.ContentState?
    private var generation = 0
    private var activityGeneration = 0
    private var dismissed = false
    private var revision = 0
    private var worker: Task<Void, Never>?
    private var heartbeat: Task<Void, Never>?
    private var orphans = Activity<VoiceActivityAttributes>.activities

    func bind(endVoice: @escaping () async -> Void) {
        VoiceActivityActions.end = { [weak self] id in
            guard let self, self.activity?.id == id, self.desired != nil,
                  self.activityGeneration == self.generation else { return }
            self.update(active: false, phase: "idle", muted: false, paused: false)
            await endVoice()
        }
        synchronize()
    }

    func update(active: Bool, phase: String, muted: Bool, paused: Bool) {
        let state = active ? VoiceActivityAttributes.ContentState(phase: phase, muted: muted, paused: paused) : nil
        guard state != desired else { return }
        if active, desired == nil { generation += 1; dismissed = false }
        desired = state
        revision += 1
        if active, heartbeat == nil {
            heartbeat = Task { [weak self] in
                while !Task.isCancelled {
                    do { try await Task.sleep(for: .seconds(15)) } catch { return }
                    guard let self else { return }
                    self.revision += 1
                    self.synchronize()
                }
            }
        } else if !active {
            heartbeat?.cancel(); heartbeat = nil
        }
        synchronize()
    }

    private func synchronize() {
        guard worker == nil else { return }
        worker = Task {
            // A new app process has no surviving microphone session.
            let stale = orphans
            orphans.removeAll()
            for activity in stale { await activity.end(nil, dismissalPolicy: .immediate) }
            var applied = -1
            while applied != revision {
                applied = revision
                if let activity, activityGeneration != generation {
                    self.activity = nil
                    await activity.end(nil, dismissalPolicy: .immediate)
                    applied = -1
                    continue
                }
                guard let desired else {
                    if let activity {
                        self.activity = nil
                        await activity.end(nil, dismissalPolicy: .immediate)
                    }
                    continue
                }
                if let activity, activity.activityState == .ended || activity.activityState == .dismissed {
                    self.activity = nil
                    dismissed = true
                }
                // If the app dies, the system switches the UI to its stale state.
                let content = ActivityContent(state: desired, staleDate: Date().addingTimeInterval(45))
                if let activity {
                    await activity.update(content)
                } else if !dismissed, ActivityAuthorizationInfo().areActivitiesEnabled {
                    activity = try? Activity.request(
                        attributes: VoiceActivityAttributes(startedAt: Date()), content: content, pushType: nil
                    )
                    activityGeneration = generation
                }
            }
            worker = nil
        }
    }
}
