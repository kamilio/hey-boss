import SwiftUI
import PhotosUI
import UniformTypeIdentifiers
import CoreTransferable

func conversationImportData(_ url: URL) throws -> Data {
    var url = url
    url.removeAllCachedResourceValues()
    let access = url.startAccessingSecurityScopedResource()
    defer { if access { url.stopAccessingSecurityScopedResource() } }
    let values = try url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey])
    guard values.isRegularFile == true, let size = values.fileSize, size > 0, size <= 5 * 1024 * 1024 else {
        throw ConversationError("Choose a file between 1 byte and 5 MB.")
    }
    let handle = try FileHandle(forReadingFrom: url)
    defer { try? handle.close() }
    let data = try handle.read(upToCount: 5 * 1024 * 1024 + 1) ?? Data()
    guard !data.isEmpty, data.count <= 5 * 1024 * 1024 else {
        throw ConversationError("Choose a file between 1 byte and 5 MB.")
    }
    return data
}

private struct ImportedConversationPhoto: Transferable {
    let data: Data
    let name: String
    let type: String
    static var transferRepresentation: some TransferRepresentation {
        FileRepresentation(importedContentType: .image) { received in
            let data = try conversationImportData(received.file)
            let type = UTType(filenameExtension: received.file.pathExtension)?.preferredMIMEType ?? "application/octet-stream"
            return ImportedConversationPhoto(data: data, name: received.file.lastPathComponent, type: type)
        }
    }
}

func conversationPendingAttachmentURL(_ file: ConversationAttachment, chat: String) throws -> URL {
    guard let chatID = UUID(uuidString: chat), let fileID = UUID(uuidString: file.id) else {
        throw ConversationError("This attachment has an invalid conversation or file ID.")
    }
    return URL.documentsDirectory.appendingPathComponent("PendingAttachments", isDirectory: true)
        .appendingPathComponent(chatID.uuidString, isDirectory: true).appendingPathComponent(fileID.uuidString)
}

extension ConversationStore {
    var draftAttachments: [ConversationAttachment] { saved.draftFiles?[saved.chat ?? ""] ?? [] }

    func importAttachment(_ data: Data, name: String, type: String, chat: String, origin: String) async throws {
        guard saved.origin == origin else { throw CancellationError() }
        guard (saved.draftFiles?[chat]?.count ?? 0) < 5 else { throw ConversationError("Attach up to five files per message.") }
        let name = conversationAttachmentFilename(name)
        guard !data.isEmpty, data.count <= 5 * 1024 * 1024 else { throw ConversationError("Choose a file between 1 byte and 5 MB.") }
        guard name.utf8.count <= 255 else { throw ConversationError("Choose a file with a shorter name.") }
        let validType = type.count <= 127 && type.range(of: #"^[A-Za-z0-9.+-]+/[A-Za-z0-9.+-]+$"#, options: .regularExpression) != nil
        let file = ConversationAttachment(id: UUID().uuidString, name: name,
            type: validType ? type : "application/octet-stream", size: data.count)
        let url = try conversationPendingAttachmentURL(file, chat: chat)
        do {
            try await Task.detached(priority: .userInitiated) {
                try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true,
                    attributes: [.posixPermissions: 0o700, .protectionKey: FileProtectionType.completeUntilFirstUserAuthentication])
                try data.write(to: url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
            }.value
            try Task.checkCancellation()
            guard saved.origin == origin else { throw CancellationError() }
            guard (saved.draftFiles?[chat]?.count ?? 0) < 5 else { throw ConversationError("Attach up to five files per message.") }
            var next = saved
            if next.draftFiles == nil { next.draftFiles = [:] }
            next.draftFiles?[chat, default: []].append(file)
            try save(next); saved = next; notice = ""
        } catch { try? FileManager.default.removeItem(at: url); throw error }
    }

    func removeDraftAttachment(_ file: ConversationAttachment, chat: String) {
        var next = saved
        next.draftFiles?[chat]?.removeAll { $0.id == file.id }
        do { try save(next); saved = next; notice = ""; pruneAttachmentFiles() }
        catch { notice = "Could not save this change on your iPhone. The attachment has been kept." }
    }

    func uploadAttachments(_ item: OutboxMessage, transport: Transport) async throws {
        for file in item.files ?? [] {
            try Task.checkCancellation()
            guard self.transport === transport else { throw CancellationError() }
            let url = try conversationPendingAttachmentURL(file, chat: item.chat)
            let data = try await Task.detached(priority: .userInitiated) { try conversationImportData(url) }.value
            try Task.checkCancellation()
            guard self.transport === transport else { throw CancellationError() }
            guard data.count == file.size else { throw ConversationError("The saved attachment is incomplete. Remove this message and attach the file again.") }
            let metadata: [String: Any] = ["id": file.id, "name": file.name, "type": file.type, "size": file.size]
            let response = try await transport.api(["action": "upload", "chat": item.chat, "file": metadata, "data": data.base64EncodedString()])
            try Task.checkCancellation()
            guard self.transport === transport else { throw CancellationError() }
            guard let received = response["file"] as? [String: Any],
                  let confirmed = try? JSONDecoder().decode(ConversationAttachment.self, from: JSONSerialization.data(withJSONObject: received)),
                  confirmed == file else { throw ConversationError("Your Mac has not confirmed this attachment yet.", retryable: true) }
        }
    }

    func pruneAttachmentFiles() {
        // A failed metadata write must never delete bytes still referenced on disk.
        guard !importingAttachments,
              let persisted = try? JSONDecoder().decode(SavedConversation.self, from: Data(contentsOf: SavedConversation.url)) else { return }
        var keep = Set<String>()
        for value in [saved, persisted] {
            for (chat, files) in value.draftFiles ?? [:] {
                for file in files { if let url = try? conversationPendingAttachmentURL(file, chat: chat) { keep.insert(url.path) } }
            }
            for item in value.outbox {
                for file in item.files ?? [] { if let url = try? conversationPendingAttachmentURL(file, chat: item.chat) { keep.insert(url.path) } }
            }
        }
        let root = URL.documentsDirectory.appendingPathComponent("PendingAttachments", isDirectory: true)
        for directory in (try? FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)) ?? [] {
            guard UUID(uuidString: directory.lastPathComponent) != nil else { continue }
            for file in (try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)) ?? [] where !keep.contains(file.path) {
                try? FileManager.default.removeItem(at: file)
            }
            if (try? FileManager.default.contentsOfDirectory(atPath: directory.path).isEmpty) == true { try? FileManager.default.removeItem(at: directory) }
        }
    }
}

struct ConversationAttachmentPicker: View {
    var store: ConversationStore
    @State private var showPhotos = false
    @State private var showFiles = false
    @State private var photos = [PhotosPickerItem]()
    @State private var chat = ""
    @State private var origin = ""

    var body: some View {
        Menu {
            Button("Photos", systemImage: "photo") { captureChat(); showPhotos = true }
            Button("Choose files", systemImage: "folder") { captureChat(); showFiles = true }
        } label: {
            Image(systemName: store.importingAttachments ? "ellipsis" : "paperclip").font(.system(size: 20)).frame(width: 44, height: 44)
        }.accessibilityLabel(store.importingAttachments ? "Importing attachments" : "Attach files")
            .accessibilityIdentifier("attachFiles")
            .disabled(store.saved.chat == nil || store.importingAttachments || store.draftAttachments.count >= 5)
            .photosPicker(isPresented: $showPhotos, selection: $photos, maxSelectionCount: max(1, 5 - store.draftAttachments.count), matching: .images, preferredItemEncoding: .current)
            .onChange(of: photos) { _, selected in
                guard !selected.isEmpty else { return }
                let target = chat, account = origin
                store.importingAttachments = true
                Task {
                    defer { photos = []; store.importingAttachments = false; store.pruneAttachmentFiles() }
                    do {
                        for photo in selected {
                            guard let file = try await photo.loadTransferable(type: ImportedConversationPhoto.self) else {
                                throw ConversationError("This photo could not be imported. Try choosing it from Files.")
                            }
                            try await store.importAttachment(file.data, name: file.name, type: file.type, chat: target, origin: account)
                        }
                    } catch is CancellationError { }
                    catch { store.notice = store.friendly(error) }
                }
            }
            .fileImporter(isPresented: $showFiles, allowedContentTypes: [.item], allowsMultipleSelection: true) { result in
                let target = chat, account = origin
                store.importingAttachments = true
                Task {
                    defer { store.importingAttachments = false; store.pruneAttachmentFiles() }
                    do {
                        let urls = try result.get()
                        guard urls.count + (store.saved.draftFiles?[target]?.count ?? 0) <= 5 else { throw ConversationError("Attach up to five files per message.") }
                        for url in urls {
                            let data = try await Task.detached(priority: .userInitiated) { try conversationImportData(url) }.value
                            let type = UTType(filenameExtension: url.pathExtension)?.preferredMIMEType ?? "application/octet-stream"
                            try await store.importAttachment(data, name: url.lastPathComponent, type: type, chat: target, origin: account)
                        }
                    } catch is CancellationError { }
                    catch { store.notice = store.friendly(error) }
                }
            }
    }

    private func captureChat() { chat = store.saved.chat ?? ""; origin = store.saved.origin }
}

struct ConversationDraftAttachments: View {
    var store: ConversationStore
    var body: some View {
        if let chat = store.saved.chat, !store.draftAttachments.isEmpty {
            ScrollView(.horizontal) {
                HStack(spacing: 8) {
                    ForEach(store.draftAttachments) { file in
                        HStack(spacing: 4) {
                            Image(systemName: file.type.hasPrefix("image/") ? "photo" : "doc").accessibilityHidden(true)
                            Text(file.name).font(.footnote).lineLimit(1).frame(maxWidth: 160)
                            Button { store.removeDraftAttachment(file, chat: chat) } label: {
                                Image(systemName: "xmark").frame(width: 44, height: 44)
                            }.accessibilityLabel("Remove attachment: " + file.name).disabled(store.importingAttachments)
                        }.padding(.leading, 10).background(ConversationColors.accentSoft, in: RoundedRectangle(cornerRadius: 9))
                    }
                }
            }.scrollIndicators(.hidden).accessibilityIdentifier("draftAttachments")
        }
    }
}

struct SharedConversationAttachment: Transferable {
    let file: ConversationAttachment
    let chat: String
    let store: ConversationStore
    static var transferRepresentation: some TransferRepresentation {
        FileRepresentation(exportedContentType: .data) { item in
            let preview = try await conversationAttachmentPreview(item.file, chat: item.chat, store: item.store)
            defer { try? FileManager.default.removeItem(at: preview.deletingLastPathComponent()) }
            // Keep a stable cached copy while the system share sheet owns the transfer.
            let directory = URL.cachesDirectory.appendingPathComponent("AttachmentShares", isDirectory: true)
                .appendingPathComponent(item.chat, isDirectory: true).appendingPathComponent(item.file.id, isDirectory: true)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700, .protectionKey: FileProtectionType.completeUntilFirstUserAuthentication])
            let url = directory.appendingPathComponent(conversationAttachmentFilename(item.file.name))
            try Data(contentsOf: preview).write(to: url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
            return SentTransferredFile(url)
        }
    }
}
