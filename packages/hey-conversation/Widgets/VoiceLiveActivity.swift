import ActivityKit
import SwiftUI
import WidgetKit

struct VoiceLiveActivity: Widget {
    private let openURL = URL(string: "heyconversation://voice")!

    var body: some WidgetConfiguration {
        ActivityConfiguration(for: VoiceActivityAttributes.self) { context in
            VStack(spacing: 14) {
                HStack(spacing: 12) {
                    Image(systemName: context.isStale ? "waveform.slash" : context.state.phase.symbol)
                        .font(.title2).foregroundStyle(.teal)
                        .frame(width: 36)
                    VStack(alignment: .leading, spacing: 3) {
                        Text("Hey Boss").font(.headline)
                        Text(context.isStale ? "Open to check voice" : context.state.phase.title)
                            .font(.subheadline).foregroundStyle(.secondary)
                    }
                    Spacer(minLength: 0)
                    if !context.isStale {
                        Text(context.attributes.startedAt, style: .timer)
                            .font(.subheadline.monospacedDigit()).multilineTextAlignment(.trailing)
                    }
                }
                actions(context)
            }
            .padding(16)
            .activityBackgroundTint(Color(uiColor: .secondarySystemBackground))
            .activitySystemActionForegroundColor(.primary)
            .widgetURL(openURL)
        } dynamicIsland: { context in
            DynamicIsland {
                DynamicIslandExpandedRegion(.leading) {
                    Label("Hey Boss", systemImage: "waveform").font(.headline).foregroundStyle(.teal)
                }
                DynamicIslandExpandedRegion(.trailing) {
                    if !context.isStale {
                        Text(context.attributes.startedAt, style: .timer)
                            .font(.subheadline.monospacedDigit()).multilineTextAlignment(.trailing)
                    }
                }
                DynamicIslandExpandedRegion(.bottom) {
                    VStack(alignment: .leading, spacing: 12) {
                        Text(context.isStale ? "Open to check voice" : context.state.phase.title)
                            .font(.subheadline).foregroundStyle(.secondary)
                        actions(context)
                    }.padding(.top, 4)
                }
            } compactLeading: {
                Image(systemName: context.isStale ? "waveform.slash" : context.state.phase.symbol)
                    .foregroundStyle(.teal)
                    .accessibilityLabel(context.isStale ? "Check voice" : context.state.phase.title)
            } compactTrailing: {
                if context.isStale {
                    Image(systemName: "exclamationmark.circle").accessibilityLabel("Open to check voice")
                } else {
                    Text(context.attributes.startedAt, style: .timer)
                        .monospacedDigit().frame(width: 44).multilineTextAlignment(.trailing)
                }
            } minimal: {
                Image(systemName: context.isStale ? "waveform.slash" : "waveform")
                    .foregroundStyle(.teal)
                    .accessibilityLabel(context.isStale ? "Open to check voice" : "Hey Boss voice")
            }
            .widgetURL(openURL)
            .keylineTint(.teal)
        }
    }

    private func actions(_ context: ActivityViewContext<VoiceActivityAttributes>) -> some View {
        HStack(spacing: 10) {
            Link(destination: openURL) {
                Label("Open", systemImage: "arrow.up.forward").frame(maxWidth: .infinity)
            }.tint(.teal)
            Button(intent: EndVoiceActivityIntent(activityID: context.activityID)) {
                Label("End", systemImage: "phone.down.fill").frame(maxWidth: .infinity)
            }.tint(.red)
        }
        .font(.subheadline.weight(.semibold))
        .buttonStyle(.bordered)
        .buttonBorderShape(.capsule)
    }
}
