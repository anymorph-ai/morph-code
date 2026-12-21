import SwiftUI
import UniformTypeIdentifiers
import MorphCore
import AppKit

// MARK: - Composer attachments
//
// Images wait inside the composer card above the text, as Codex shows them: square tiles with rounded corners and
// a hairline, the image filling the tile, a remove button in the corner, and a click that opens the image. Tiles
// still being read show as quiet placeholders. A drag carrying images over the conversation or the composer lays a
// veil over the card that says where they go.

/// An image picked, pasted or dropped, before it is read and normalized.
enum MorphPickedImage: Sendable {
    case file(URL)
    case data(Data, name: String?)
}

/// Where the composer sends the images a member pastes or drops on its field, and how it marks a drop on the way.
struct MorphComposerImageIntake {
    /// Takes the images; the field keeps nothing of them.
    var attach: ([MorphPickedImage]) -> Void
    /// A drag with images is over the field (true) or has left or landed (false).
    var onDropTargetChange: (Bool) -> Void
}

/// The attachments waiting in the composer card, in the order they were added, then the images still being read.
/// Images show as tiles, other files as chips with their kind, name and size.
struct MorphComposerAttachmentTray: View {
    let attachments: [CodeImageAttachment]
    let processingCount: Int
    let onOpen: (CodeImageAttachment) -> Void
    let onRemove: (CodeImageAttachment) -> Void

    static let tileSize: CGFloat = 76

    var body: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                ForEach(attachments) { attachment in
                    Group {
                        if attachment.isImage {
                            MorphComposerImageTile(attachment: attachment, size: Self.tileSize) {
                                onOpen(attachment)
                            } onRemove: {
                                onRemove(attachment)
                            }
                        } else {
                            MorphComposerFileChip(attachment: attachment) {
                                onOpen(attachment)
                            } onRemove: {
                                onRemove(attachment)
                            }
                        }
                    }
                    .transition(.scale(scale: 0.85).combined(with: .opacity))
                }
                ForEach(0..<processingCount, id: \.self) { _ in
                    MorphComposerImagePlaceholder(size: Self.tileSize)
                        .transition(.opacity)
                }
            }
        }
        .scrollClipDisabled()
        .animation(AnymorphMotion.base, value: attachments.map(\.id))
        .animation(AnymorphMotion.base, value: processingCount)
    }
}

/// One image in the tray.
private struct MorphComposerImageTile: View {
    let attachment: CodeImageAttachment
    let size: CGFloat
    let onOpen: () -> Void
    let onRemove: () -> Void
    @State private var thumbnail: Image?
    @State private var hovered = false

    private var shape: RoundedRectangle {
        RoundedRectangle(cornerRadius: AnymorphRadius.xl, style: .continuous)
    }

    var body: some View {
        Button(action: onOpen) {
            ZStack {
                shape.fill(AnymorphColor.bgGrouped)
                if let thumbnail {
                    thumbnail
                        .resizable()
                        .scaledToFill()
                        .frame(width: size, height: size)
                        .clipped()
                        .transition(.opacity)
                }
                shape.fill(hovered ? AnymorphColor.mediaTileHover : Color.clear)
            }
            .frame(width: size, height: size)
            .clipShape(shape)
            .overlay(shape.strokeBorder(hovered ? AnymorphColor.strokeStrongHairline : AnymorphColor.strokeBase, lineWidth: 1))
            .contentShape(shape)
        }
        .buttonStyle(.morphPlain)
        .overlay(alignment: .topTrailing) {
            removeButton
        }
        .onHover { hovered = $0 }
        .animation(AnymorphMotion.fast, value: hovered)
        .contextMenu {
            Button(action: onOpen) {
                Label(L("Open Preview"), systemImage: "eye")
            }
            Button {
                let target = attachment
                Task { @MainActor in
                    if let data = await MorphAttachmentDataLoader.loadData(for: target) {
                        MorphImageActions.copy(data)
                    }
                }
            } label: {
                Label(L("Copy Image"), systemImage: "doc.on.doc")
            }
            Divider()
            Button(role: .destructive, action: onRemove) {
                Label(L("Remove__v2"), systemImage: "xmark")
            }
        }
        .help(attachment.name)
        .accessibilityLabel(L("Attached image %@", attachment.name))
        .accessibilityHint(L("Opens full-size preview"))
        .accessibilityAction(named: L("Remove__v2"), onRemove)
        .task(id: attachment.id) {
            thumbnail = await MorphAttachmentThumbnails.thumbnail(for: attachment, pointSize: size)
        }
    }

    private var removeButton: some View {
        Button(action: onRemove) {
            Image(systemName: "xmark")
                .font(.system(size: 9, weight: .semibold))
                .foregroundStyle(AnymorphColor.mediaInk)
                .frame(width: 18, height: 18)
                .background(Circle().fill(hovered ? AnymorphColor.mediaChipFillHover : AnymorphColor.mediaChipFill))
                .overlay(Circle().strokeBorder(AnymorphColor.mediaChipStroke, lineWidth: 0.5))
                .contentShape(Circle().inset(by: -4))
        }
        .buttonStyle(.morphPlain)
        .padding(5)
        .help(L("Remove__v2"))
        .accessibilityLabel(L("Remove %@__v2", attachment.name))
    }
}

/// A file other than an image in the tray: its kind's symbol, its name and size, and a remove button.
private struct MorphComposerFileChip: View {
    let attachment: CodeImageAttachment
    let onOpen: () -> Void
    let onRemove: () -> Void
    @State private var hovered = false

    private var shape: RoundedRectangle {
        RoundedRectangle(cornerRadius: AnymorphRadius.xl, style: .continuous)
    }

    var body: some View {
        HStack(spacing: 8) {
            Button(action: onOpen) {
                HStack(spacing: 8) {
                    Image(systemName: MorphAttachmentKind.symbol(for: attachment))
                        .font(.system(size: 13, weight: .regular))
                        .foregroundStyle(AnymorphColor.fgSecondary)
                        .frame(width: 28, height: 28)
                    VStack(alignment: .leading, spacing: 1) {
                        Text(attachment.name)
                            .anymorphText(.footnote, weight: .emphasis, color: AnymorphColor.fgPrimary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                        Text(MorphAttachmentKind.detail(for: attachment))
                            .anymorphText(.caption, weight: .base, color: AnymorphColor.fgTertiary, tabular: true)
                            .lineLimit(1)
                    }
                    .frame(maxWidth: 160, alignment: .leading)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.morphPlain)
            Button(action: onRemove) {
                Image(systemName: "xmark")
                    .font(.system(size: 9, weight: .semibold))
                    .foregroundStyle(AnymorphColor.fgTertiary)
                    .frame(width: 20, height: 20)
                    .background(Circle().fill(hovered ? AnymorphColor.bgHover : Color.clear))
                    .contentShape(Circle())
            }
            .buttonStyle(.morphPlain)
            .help(L("Remove__v2"))
            .accessibilityLabel(L("Remove %@__v2", attachment.name))
        }
        .padding(.leading, 8)
        .padding(.trailing, 6)
        .frame(height: 46)
        .background(shape.fill(hovered ? AnymorphColor.bgHover : AnymorphColor.bgSubtle))
        .overlay(shape.strokeBorder(hovered ? AnymorphColor.strokeStrongHairline : AnymorphColor.strokeBase, lineWidth: 1))
        .onHover { hovered = $0 }
        .animation(AnymorphMotion.fast, value: hovered)
        .help(attachment.path ?? attachment.name)
        .accessibilityElement(children: .contain)
        .accessibilityLabel(L("Attached file %@", attachment.name))
    }
}

/// Loads raw attachment bytes (base64 or local file) off the main actor.
enum MorphAttachmentDataLoader {
    static func loadData(for attachment: CodeImageAttachment) async -> Data? {
        let base64 = attachment.dataBase64
        let path = attachment.path
        return await Task.detached(priority: .userInitiated) {
            if let base64, let data = Data(base64Encoded: base64) {
                return data
            }
            if let path {
                return try? Data(contentsOf: URL(fileURLWithPath: path))
            }
            return nil
        }.value
    }
}

/// How the tray names a file other than an image: a symbol for its kind and "PDF · 1.2 MB".
@MainActor
enum MorphAttachmentKind {
    private static let spreadsheetExtensions: Set<String> = ["csv", "tsv", "xls", "xlsx", "numbers"]
    private static let archiveExtensions: Set<String> = ["zip", "tar", "gz", "tgz", "bz2", "xz", "7z", "rar"]
    private static let textExtensions: Set<String> = ["md", "markdown", "txt", "log", "rtf"]
    private static let codeExtensions: Set<String> = [
        "json", "yaml", "yml", "toml", "xml", "swift", "go", "ts", "tsx", "js", "jsx", "py", "rs", "sh", "sql",
        "java", "kt", "c", "h", "cpp", "rb", "css", "html",
    ]
    private static let byteFormatter: ByteCountFormatter = {
        let formatter = ByteCountFormatter()
        formatter.countStyle = .file
        return formatter
    }()
    private static var formattedSizeCache: [Int64: String] = [:]

    private static func fileExtension(_ attachment: CodeImageAttachment) -> String {
        (attachment.name as NSString).pathExtension.lowercased()
    }

    static func symbol(for attachment: CodeImageAttachment) -> String {
        let ext = fileExtension(attachment)
        let mime = attachment.mimeType.lowercased()
        if ext == "pdf" || mime == "application/pdf" {
            return "doc.richtext"
        }
        if spreadsheetExtensions.contains(ext) {
            return "tablecells"
        }
        if archiveExtensions.contains(ext) || mime.contains("zip") {
            return "archivebox"
        }
        if textExtensions.contains(ext) {
            return "doc.text"
        }
        if codeExtensions.contains(ext) || mime == "application/json" {
            return "curlybraces"
        }
        return "doc"
    }

    static func formattedByteCount(_ size: Int64) -> String {
        if let cached = formattedSizeCache[size] {
            return cached
        }
        let formatted = byteFormatter.string(fromByteCount: size)
        if formattedSizeCache.count >= 256 {
            formattedSizeCache.removeAll(keepingCapacity: true)
        }
        formattedSizeCache[size] = formatted
        return formatted
    }

    static func detail(for attachment: CodeImageAttachment) -> String {
        let ext = fileExtension(attachment)
        let kind = ext.isEmpty ? L("Files") : ext.uppercased()
        guard let size = attachment.sizeBytes else { return kind }
        return "\(kind) · \(formattedByteCount(size))"
    }
}

/// A tile for an image still being read or resized.
private struct MorphComposerImagePlaceholder: View {
    let size: CGFloat

    var body: some View {
        RoundedRectangle(cornerRadius: AnymorphRadius.xl, style: .continuous)
            .fill(AnymorphColor.bgGrouped)
            .overlay(RoundedRectangle(cornerRadius: AnymorphRadius.xl, style: .continuous).strokeBorder(AnymorphColor.strokeLight, lineWidth: 1))
            .overlay { ProgressView().controlSize(.small) }
            .frame(width: size, height: size)
            .accessibilityLabel(L("Loading image"))
    }
}

/// Small pictures of composer attachments, made off the main thread once per attachment.
@MainActor
enum MorphAttachmentThumbnails {
    private static let maxEntries = 64
    private static var cache: [String: Image] = [:]
    private static var lruOrder: [String] = []
    private static var inFlight: [String: Task<Image?, Never>] = [:]

    static func thumbnail(for attachment: CodeImageAttachment, pointSize: CGFloat) async -> Image? {
        let id = attachment.id
        if let cached = cache[id] {
            touchLRU(id)
            return cached
        }
        if let existingTask = inFlight[id] {
            return await existingTask.value
        }
        guard let base64 = attachment.dataBase64 else { return nil }
        // Three pixels a point covers every display at the tile's size.
        let pixels = Int(pointSize * 3)
        let task = Task<Image?, Never> {
            let cgImage = await Task.detached(priority: .userInitiated) { () -> CGImage? in
                guard let data = Data(base64Encoded: base64) else { return nil }
                return CodeImageNormalizer.thumbnail(data, maxPixelSize: pixels)
            }.value
            inFlight.removeValue(forKey: id)
            guard let cgImage else { return nil }
            let image = Image(decorative: cgImage, scale: 1)
            store(image, for: id)
            return image
        }
        inFlight[id] = task
        return await task.value
    }

    private static func touchLRU(_ id: String) {
        if let index = lruOrder.firstIndex(of: id) {
            if index != lruOrder.count - 1 {
                lruOrder.remove(at: index)
                lruOrder.append(id)
            }
        } else {
            lruOrder.append(id)
        }
    }

    private static func store(_ image: Image, for id: String) {
        cache[id] = image
        touchLRU(id)
        while cache.count > maxEntries, !lruOrder.isEmpty {
            let oldest = lruOrder.removeFirst()
            cache.removeValue(forKey: oldest)
        }
    }
}

/// The veil over the composer card while a drag carrying images or files is over the conversation or the composer.
struct MorphComposerDropOverlay: View {
    let cornerRadius: CGFloat
    var label = L("Drop images to attach")

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
        shape
            .fill(AnymorphColor.composerCard.opacity(0.94))
            .overlay(shape.strokeBorder(AnymorphColor.strokeStrong, lineWidth: 1.5))
            .overlay {
                HStack(spacing: 7) {
                    Image(systemName: "photo.badge.plus")
                        .font(.system(size: 13, weight: .medium))
                    Text(label)
                        .anymorphText(.callout, weight: .emphasis, color: AnymorphColor.fgPrimary)
                }
                .foregroundStyle(AnymorphColor.fgPrimary)
                .padding(.horizontal, 14)
                .frame(height: 32)
                .morphFloatingGlass(.capsule, in: Capsule())
            }
            .allowsHitTesting(false)
            .accessibilityHidden(true)
    }
}

/// Takes images and files dropped anywhere on the Morph Code workspace outside the composer's field, which takes its
/// own. A file comes as `.file`, whether or not it is an image; the receiver sorts them.
struct MorphImageDropDelegate: DropDelegate {
    @Binding var isTargeted: Bool
    let attach: ([MorphPickedImage]) -> Void

    static let acceptedTypes: [UTType] = [.fileURL, .image]

    /// Image data or any file.
    func validateDrop(info: DropInfo) -> Bool {
        info.hasItemsConforming(to: Self.acceptedTypes)
    }

    func dropEntered(info: DropInfo) {
        isTargeted = validateDrop(info: info)
    }

    func dropUpdated(info: DropInfo) -> DropProposal? {
        isTargeted ? DropProposal(operation: .copy) : nil
    }

    func dropExited(info: DropInfo) {
        isTargeted = false
    }

    func performDrop(info: DropInfo) -> Bool {
        isTargeted = false
        let providers = info.itemProviders(for: Self.acceptedTypes)
        guard !providers.isEmpty else { return false }
        Task { @MainActor in
            var picked: [MorphPickedImage] = []
            for provider in providers {
                if let image = await Self.load(provider) {
                    picked.append(image)
                }
            }
            if !picked.isEmpty {
                attach(picked)
            }
        }
        return true
    }

    /// A dropped file as is, else the image the provider writes out.
    private static func load(_ provider: NSItemProvider) async -> MorphPickedImage? {
        if provider.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier),
           let url = await loadFileURL(provider) {
            return .file(url)
        }
        guard let type = provider.registeredTypeIdentifiers.compactMap(UTType.init).first(where: { $0.conforms(to: .image) }) else {
            return nil
        }
        let name = provider.suggestedName
        return await withCheckedContinuation { continuation in
            _ = provider.loadDataRepresentation(forTypeIdentifier: type.identifier) { data, _ in
                continuation.resume(returning: data.map { .data($0, name: name) })
            }
        }
    }

    private static func loadFileURL(_ provider: NSItemProvider) async -> URL? {
        await withCheckedContinuation { continuation in
            _ = provider.loadObject(ofClass: URL.self) { url, _ in
                continuation.resume(returning: url?.isFileURL == true ? url : nil)
            }
        }
    }
}
