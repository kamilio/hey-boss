import AppKit
import SwiftUI

let passkeySurface = Color(nsColor: NSColor(name: nil) { appearance in
    appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        ? NSColor(red: 0.10, green: 0.11, blue: 0.14, alpha: 1)
        : NSColor(red: 0.96, green: 0.97, blue: 0.98, alpha: 1)
})

let passkeyAccent = Color(nsColor: NSColor(name: nil) { appearance in
    appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        ? NSColor(red: 0.66, green: 0.69, blue: 1, alpha: 1)
        : NSColor(red: 0.28, green: 0.34, blue: 0.70, alpha: 1)
})

struct PasskeyMark: View {
    var body: some View {
        Image(systemName: "key.horizontal.fill")
            .font(.system(size: 22, weight: .medium)).foregroundStyle(.white)
            .frame(width: 48, height: 48)
            .background(LinearGradient(colors: [Color(red: 0.39, green: 0.45, blue: 0.82), Color(red: 0.27, green: 0.32, blue: 0.65)], startPoint: .topLeading, endPoint: .bottomTrailing), in: RoundedRectangle(cornerRadius: 14))
            .overlay(RoundedRectangle(cornerRadius: 14).strokeBorder(.white.opacity(0.18)))
            .accessibilityHidden(true)
    }
}

struct PasskeyAccountLabel: View {
    let site: String
    let username: String
    var body: some View {
        HStack(spacing: 13) {
            Text(String(site.prefix(1)).uppercased()).font(.system(size: 18, weight: .semibold, design: .rounded))
                .foregroundStyle(passkeyAccent).frame(width: 42, height: 42)
                .background(passkeyAccent.opacity(0.09), in: RoundedRectangle(cornerRadius: 11))
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 4) {
                Text(site).font(.system(size: 14, weight: .semibold)).foregroundStyle(.primary).lineLimit(1).truncationMode(.middle)
                Text(username).font(.system(size: 12)).foregroundStyle(.secondary).lineLimit(2).truncationMode(.middle)
            }
            Spacer(minLength: 0)
        }
    }
}

struct PasskeyButtonStyle: ButtonStyle {
    var primary = false
    @Environment(\.isEnabled) private var enabled
    func makeBody(configuration: Configuration) -> some View {
        configuration.label.font(.system(size: 13, weight: .semibold))
            .padding(.horizontal, 16).frame(height: 36)
            .foregroundStyle(primary ? Color.white : Color.primary)
            .background(primary ? Color(red: 0.28, green: 0.34, blue: 0.70) : Color.primary.opacity(0.06), in: RoundedRectangle(cornerRadius: 9))
            .overlay(RoundedRectangle(cornerRadius: 9).strokeBorder(primary ? .white.opacity(0.12) : .primary.opacity(0.06)))
            .opacity(!enabled ? 0.45 : configuration.isPressed ? 0.75 : 1)
            .contentShape(RoundedRectangle(cornerRadius: 9))
    }
}

struct PasskeyError: View {
    let message: String
    var body: some View {
        Label(message, systemImage: "exclamationmark.circle.fill")
            .font(.system(size: 12)).foregroundStyle(.red)
            .padding(12).frame(maxWidth: .infinity, alignment: .leading)
            .background(.red.opacity(0.06), in: RoundedRectangle(cornerRadius: 10))
            .accessibilityLabel("Error: " + message)
    }
}
