import SwiftUI

struct ConversationAttachment: Codable, Identifiable, Equatable {
    let id: String
    let name: String
    let type: String
    let size: Int
}

struct ConversationAttachmentLabel: View {
    let file: ConversationAttachment
    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: file.type.hasPrefix("image/") ? "photo" : "doc")
                .foregroundStyle(ConversationColors.accent).accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 3) {
                Text(file.name).lineLimit(2).multilineTextAlignment(.leading)
                Text(ByteCountFormatter.string(fromByteCount: Int64(file.size), countStyle: .file))
                    .font(.footnote).foregroundStyle(ConversationColors.muted)
            }
        }.frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
    }
}

func conversationAttachmentFilename(_ name: String) -> String {
    let excluded = CharacterSet.controlCharacters.union(CharacterSet(charactersIn: "/\\:"))
    let filename = String(String.UnicodeScalarView((name as NSString).lastPathComponent.unicodeScalars.filter { !excluded.contains($0) }))
        .trimmingCharacters(in: .whitespacesAndNewlines)
    return filename.isEmpty || filename == "." || filename == ".." ? "Attachment" : filename
}

@MainActor
func conversationAttachmentPreview(_ file: ConversationAttachment, chat: String, store: ConversationStore) async throws -> URL {
    guard let transport = store.transport, store.saved.chat == chat else { throw CancellationError() }
    // These bounds match the existing daemon attachment upload contract.
    guard UUID(uuidString: chat) != nil, UUID(uuidString: file.id) != nil,
          file.size > 0, file.size <= 5 * 1024 * 1024, !file.name.isEmpty, file.name.utf8.count <= 255 else {
        throw ConversationError("This attachment could not be opened.")
    }
    let response = try await transport.api(["action": "attachment", "chat": chat, "media": file.id])
    try Task.checkCancellation()
    guard store.transport === transport, store.saved.chat == chat else { throw CancellationError() }
    guard let metadata = response["file"] as? [String: Any], let encoded = response["data"] as? String,
          encoded.utf8.count <= 7 * 1024 * 1024,
          let received = try? JSONDecoder().decode(ConversationAttachment.self, from: JSONSerialization.data(withJSONObject: metadata)),
          received == file, let data = Data(base64Encoded: encoded), data.count == file.size else {
        throw ConversationError("The attachment reply was incomplete. Try again.")
    }
    let filename = conversationAttachmentFilename(file.name)
    let url = try await Task.detached(priority: .userInitiated) {
        let directory = URL.cachesDirectory.appendingPathComponent("AttachmentPreviews", isDirectory: true)
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700, .protectionKey: FileProtectionType.completeUntilFirstUserAuthentication])
            let url = directory.appendingPathComponent(filename)
            try data.write(to: url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
            return url
        } catch { try? FileManager.default.removeItem(at: directory); throw error }
    }.value
    do {
        try Task.checkCancellation()
        guard store.transport === transport, store.saved.chat == chat else { throw CancellationError() }
        return url
    } catch {
        try? FileManager.default.removeItem(at: url.deletingLastPathComponent())
        throw error
    }
}
