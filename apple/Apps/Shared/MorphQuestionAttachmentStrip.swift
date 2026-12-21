import MorphCore
import SwiftUI
import UniformTypeIdentifiers
#if os(macOS)
import AppKit
#elseif os(iOS)
import UIKit
#endif

/// Compact attach / paste / drop row for a pending agent question. Files and images become
/// `CodeQuestionAttachment`s validated by `CodeQuestionAttachment.make`; every failure surfaces inline.
struct MorphQuestionAttachmentStrip: View {
    @Binding var attachments: [CodeQuestionAttachment]
    @Binding var errorMessage: String?

    @State private var isImporterPresented = false
    @State private var isDropTargeted = false

    /// Read guard so a huge drop never loads fully into memory before validation.
    nonisolated private static let maxReadBytes: Int = CodeQuestionAttachmentLimits.maxBytesPerFile

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Button {
                    isImporterPresented = true
                } label: {
                    Label(L("Attach"), systemImage: "paperclip")
                }
                .morphPill(.plain)
                .help(L("Attach files or images"))

                Button {
                    pasteFromClipboard()
                } label: {
                    Label(L("Paste"), systemImage: "doc.on.clipboard")
                }
                .morphPill(.plain)
                .help(L("Paste an image or file from the clipboard"))

                if attachments.isEmpty {
                    Text(L("Drop files or images here"))
                        .anymorphText(.caption, weight: .base, color: AnymorphColor.fgQuaternary)
                        .lineLimit(1)
                }
                Spacer(minLength: 0)
            }

            if !attachments.isEmpty {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 6) {
                        ForEach(attachments, id: \.id) { attachment in
                            MorphQuestionAttachmentChip(attachment: attachment) {
                                attachments.removeAll { $0.id == attachment.id }
                                errorMessage = nil
                            }
                        }
                    }
                }
            }

            if let errorMessage, !errorMessage.isEmpty {
                HStack(alignment: .firstTextBaseline, spacing: 4) {
                    Image(systemName: "exclamationmark.circle")
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(AnymorphColor.fgSecondary)
                    Text(errorMessage)
                        .anymorphText(.caption, weight: .base, color: AnymorphColor.fgSecondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
        .padding(4)
        .overlay(
            RoundedRectangle(cornerRadius: AnymorphRadius.lg, style: .continuous)
                .strokeBorder(
                    isDropTargeted ? AnymorphColor.strokeStrong : Color.clear,
                    style: StrokeStyle(lineWidth: 1, dash: [4, 3])
                )
        )
        .padding(-4)
        .contentShape(Rectangle())
        .fileImporter(
            isPresented: $isImporterPresented,
            allowedContentTypes: [.item],
            allowsMultipleSelection: true
        ) { result in
            switch result {
            case .success(let urls):
                guard !urls.isEmpty else { return }
                errorMessage = nil
                for url in urls {
                    importFile(at: url)
                }
            case .failure(let error):
                errorMessage = error.localizedDescription
            }
        }
        .onDrop(of: [.fileURL, .image], isTargeted: $isDropTargeted) { providers in
            handleDrop(providers)
        }
    }

    // MARK: - Import helpers

    private func recordError(_ message: String) {
        if errorMessage == nil {
            errorMessage = message
        }
    }

    private func add(fileName: String, mimeType: String, data: Data) {
        do {
            let attachment = try CodeQuestionAttachment.make(
                fileName: fileName,
                mimeType: mimeType,
                data: data,
                existing: attachments
            )
            attachments.append(attachment)
        } catch {
            recordError(error.localizedDescription)
        }
    }

    nonisolated private static func mimeType(for url: URL) -> String {
        UTType(filenameExtension: url.pathExtension)?.preferredMIMEType ?? "application/octet-stream"
    }

    /// Reads a file URL (security-scoped when needed). Returns `nil` data with an error message on failure.
    nonisolated private static func readFile(at url: URL) -> (data: Data?, error: String?) {
        let scoped = url.startAccessingSecurityScopedResource()
        defer {
            if scoped { url.stopAccessingSecurityScopedResource() }
        }
        if let size = try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize, size > maxReadBytes {
            return (nil, L("“%@” is larger than 5 MB.", url.lastPathComponent))
        }
        do {
            return (try Data(contentsOf: url), nil)
        } catch {
            return (nil, error.localizedDescription)
        }
    }

    private func importFile(at url: URL) {
        let fileName = url.lastPathComponent
        let mime = Self.mimeType(for: url)
        Task {
            let result = await Task.detached(priority: .userInitiated) {
                Self.readFile(at: url)
            }.value
            if let data = result.data {
                add(fileName: fileName, mimeType: mime, data: data)
            } else {
                recordError(result.error ?? L("Could not read “%@”.", fileName))
            }
        }
    }

    private func pasteFromClipboard() {
        errorMessage = nil
        #if os(macOS)
        let pasteboard = NSPasteboard.general
        if let urls = pasteboard.readObjects(
            forClasses: [NSURL.self],
            options: [.urlReadingFileURLsOnly: true]
        ) as? [URL], !urls.isEmpty {
            for url in urls { importFile(at: url) }
            return
        }
        if let png = pasteboard.data(forType: .png) {
            add(fileName: "pasted-image.png", mimeType: "image/png", data: png)
            return
        }
        if let tiff = pasteboard.data(forType: .tiff) {
            Task {
                let png = await Task.detached(priority: .userInitiated) {
                    NSBitmapImageRep(data: tiff)?.representation(using: .png, properties: [:])
                }.value
                if let png {
                    add(fileName: "pasted-image.png", mimeType: "image/png", data: png)
                } else {
                    errorMessage = L("No image or file on clipboard")
                }
            }
            return
        }
        #elseif os(iOS)
        let pasteboard = UIPasteboard.general
        if pasteboard.hasURLs, let urls = pasteboard.urls?.filter(\.isFileURL), !urls.isEmpty {
            for url in urls { importFile(at: url) }
            return
        }
        if pasteboard.hasImages, let image = pasteboard.image {
            Task {
                let png = await Task.detached(priority: .userInitiated) {
                    image.pngData()
                }.value
                if let png {
                    add(fileName: "pasted-image.png", mimeType: "image/png", data: png)
                } else {
                    errorMessage = L("No image or file on clipboard")
                }
            }
            return
        }
        #endif
        errorMessage = L("No image or file on clipboard")
    }

    private func handleDrop(_ providers: [NSItemProvider]) -> Bool {
        guard !providers.isEmpty else { return false }
        errorMessage = nil
        Task { @MainActor in
            for provider in providers {
                if provider.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier) {
                    let loaded: (name: String, mime: String, data: Data?, error: String?) = await withCheckedContinuation { continuation in
                        _ = provider.loadObject(ofClass: URL.self) { url, error in
                            guard let url, url.isFileURL else {
                                continuation.resume(returning: ("", "", nil, error?.localizedDescription))
                                return
                            }
                            let read = Self.readFile(at: url)
                            continuation.resume(returning: (url.lastPathComponent, Self.mimeType(for: url), read.data, read.error))
                        }
                    }
                    if let data = loaded.data {
                        add(fileName: loaded.name, mimeType: loaded.mime, data: data)
                    } else {
                        recordError(loaded.error ?? L("Could not read the dropped item."))
                    }
                } else if let imageType = provider.registeredTypeIdentifiers
                    .compactMap({ UTType($0) })
                    .first(where: { $0.conforms(to: .image) }) {
                    let ext = imageType.preferredFilenameExtension ?? "png"
                    let mime = imageType.preferredMIMEType ?? "image/png"
                    let baseName = provider.suggestedName.flatMap { $0.isEmpty ? nil : $0 } ?? "dropped-image"
                    let fileName = baseName.hasSuffix(".\(ext)") ? baseName : "\(baseName).\(ext)"
                    let loaded: (data: Data?, error: String?) = await withCheckedContinuation { continuation in
                        _ = provider.loadDataRepresentation(forTypeIdentifier: imageType.identifier) { data, error in
                            continuation.resume(returning: (data, error?.localizedDescription))
                        }
                    }
                    if let data = loaded.data {
                        add(fileName: fileName, mimeType: mime, data: data)
                    } else {
                        recordError(loaded.error ?? L("Could not read the dropped item."))
                    }
                } else {
                    recordError(L("Could not read the dropped item."))
                }
            }
        }
        return true
    }
}

/// One attached item: thumbnail or file glyph, truncated name, size, remove button.
private struct MorphQuestionAttachmentChip: View {
    let attachment: CodeQuestionAttachment
    let onRemove: () -> Void

    @State private var thumbnail: Image?

    var body: some View {
        HStack(spacing: 6) {
            if let thumbnail {
                thumbnail
                    .resizable()
                    .scaledToFill()
                    .frame(width: 22, height: 22)
                    .clipShape(RoundedRectangle(cornerRadius: AnymorphRadius.sm, style: .continuous))
            } else {
                Image(systemName: attachment.isImage ? "photo" : "doc")
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(AnymorphColor.fgSecondary)
                    .frame(width: 22, height: 22)
            }

            Text(attachment.name)
                .anymorphText(.caption, weight: .emphasis, color: AnymorphColor.fgPrimary)
                .lineLimit(1)
                .truncationMode(.middle)
                .frame(maxWidth: 140, alignment: .leading)

            Text(attachment.formattedSize)
                .anymorphText(.caption, weight: .base, color: AnymorphColor.fgTertiary, tabular: true)
                .lineLimit(1)

            Button(action: onRemove) {
                Image(systemName: "xmark")
                    .font(.system(size: 9, weight: .semibold))
                    .foregroundStyle(AnymorphColor.fgTertiary)
                    .frame(width: 16, height: 16)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.morphPlain)
            .help(L("Remove attachment"))
            .accessibilityLabel(L("Remove attachment"))
        }
        .padding(.leading, 4)
        .padding(.trailing, 4)
        .padding(.vertical, 3)
        .background(
            RoundedRectangle(cornerRadius: AnymorphRadius.md, style: .continuous)
                .fill(AnymorphColor.bgSubtle)
        )
        .task(id: attachment.id) {
            thumbnail = Self.decodeThumbnail(attachment)
        }
    }

    private static func decodeThumbnail(_ attachment: CodeQuestionAttachment) -> Image? {
        guard attachment.isImage,
              let base64 = attachment.dataBase64,
              let data = Data(base64Encoded: base64, options: .ignoreUnknownCharacters) else { return nil }
        #if os(macOS)
        guard let image = NSImage(data: data) else { return nil }
        return Image(nsImage: image)
        #elseif os(iOS)
        guard let image = UIImage(data: data) else { return nil }
        return Image(uiImage: image)
        #else
        return nil
        #endif
    }
}
