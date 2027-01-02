import SwiftUI
import WidgetKit

@main
struct HeyConversationWidgets: WidgetBundle {
    var body: some Widget {
        OpenConversationWidget()
        CallHeyBossWidget()
        OpenConversationControl()
        CallHeyBossControl()
        VoiceLiveActivity()
    }
}

private struct ConversationEntry: TimelineEntry {
    let date: Date
}

private struct ConversationProvider: TimelineProvider {
    func placeholder(in context: Context) -> ConversationEntry { ConversationEntry(date: .now) }
    func getSnapshot(in context: Context, completion: @escaping (ConversationEntry) -> Void) {
        completion(ConversationEntry(date: .now))
    }
    func getTimeline(in context: Context, completion: @escaping (Timeline<ConversationEntry>) -> Void) {
        completion(Timeline(entries: [ConversationEntry(date: .now)], policy: .never))
    }
}

private struct ConversationWidgetView: View {
    let destination: ConversationDestination
    @Environment(\.widgetFamily) private var family
    private var title: String { destination == .call ? "Call Hey Boss" : "Open Chat" }
    private var symbol: String { destination == .call ? "waveform" : "bubble.left.and.bubble.right" }

    var body: some View {
        Button(intent: ConversationControlIntent(target: destination)) {
            switch family {
            case .accessoryCircular:
                Image(systemName: symbol)
                    .font(.title2)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .background { AccessoryWidgetBackground() }
            case .accessoryRectangular:
                HStack(spacing: 8) {
                    Image(systemName: symbol).font(.title2)
                    VStack(alignment: .leading) {
                        Text(title).font(.headline)
                        Text("Hey Conversation").font(.caption)
                    }
                }.frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
            default:
                VStack(alignment: .leading, spacing: 8) {
                    Image(systemName: symbol)
                        .font(.system(size: 28, weight: .medium))
                        .foregroundStyle(.tint)
                        .widgetAccentable()
                    Spacer(minLength: 4)
                    Text(title).font(.headline)
                    Text("Hey Conversation").font(.caption).foregroundStyle(.secondary)
                }.frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
            }
        }
        .buttonStyle(.plain)
        .accessibilityLabel(title)
        .tint(Color(red: 0.38, green: 0.44, blue: 0.82))
        .containerBackground(.fill.tertiary, for: .widget)
        .widgetURL(URL(string: destination == .call ? "heyconversation://call" : "heyconversation://open"))
    }
}

struct OpenConversationWidget: Widget {
    var body: some WidgetConfiguration {
        StaticConfiguration(kind: "OpenConversationWidget", provider: ConversationProvider()) { _ in
            ConversationWidgetView(destination: .chat)
        }
        .configurationDisplayName("Open Chat")
        .description("Open Hey Conversation.")
        .supportedFamilies([.systemSmall, .accessoryCircular, .accessoryRectangular])
    }
}

struct CallHeyBossWidget: Widget {
    var body: some WidgetConfiguration {
        StaticConfiguration(kind: "CallHeyBossWidget", provider: ConversationProvider()) { _ in
            ConversationWidgetView(destination: .call)
        }
        .configurationDisplayName("Call Hey Boss")
        .description("Unlock and start a voice conversation with Hey Boss.")
        .supportedFamilies([.systemSmall, .accessoryCircular, .accessoryRectangular])
    }
}

struct OpenConversationControl: ControlWidget {
    var body: some ControlWidgetConfiguration {
        StaticControlConfiguration(kind: "OpenConversationControl") {
            ControlWidgetButton(action: ConversationControlIntent(target: .chat)) {
                Label("Open Chat", systemImage: "bubble.left.and.bubble.right")
            }
        }
        .displayName("Open Chat")
        .description("Open Hey Conversation.")
    }
}

struct CallHeyBossControl: ControlWidget {
    var body: some ControlWidgetConfiguration {
        StaticControlConfiguration(kind: "CallHeyBossControl") {
            ControlWidgetButton(action: ConversationControlIntent(target: .call)) {
                Label("Call Hey Boss", systemImage: "waveform")
            }
        }
        .displayName("Call Hey Boss")
        .description("Unlock and start a voice conversation with Hey Boss.")
    }
}
