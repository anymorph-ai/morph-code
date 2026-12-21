import SwiftUI
import MorphCore
#if os(macOS)
import AppKit
import UniformTypeIdentifiers
#else
import UIKit
#endif

// MARK: - Links
//
// Codex-style link handling in a conversation: a web address offers Open in Morph (the browser panel), Open in
// External Browser and Copy Link, from a link card or the right-click menu.

/// Opens a web address in Morph's own browser panel. Equatable by `identity` so a pane that rebuilds the closure
/// for the same target does not invalidate every Markdown view in it.
public struct MorphOpenLinkInMorphAction: Sendable, Equatable {
    public let identity: String
    public let handler: @MainActor @Sendable (URL) -> Void

    public init(identity: String, _ handler: @escaping @MainActor @Sendable (URL) -> Void) {
        self.identity = identity
        self.handler = handler
    }

    public static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.identity == rhs.identity
    }

    @MainActor
    public func callAsFunction(_ url: URL) {
        handler(url)
    }
}

extension EnvironmentValues {
    /// Set by a conversation that has a browser panel; without it links open only in the external browser.
    @Entry public var morphOpenLinkInMorph: MorphOpenLinkInMorphAction? = nil
}

enum MorphLinkOpener {
    /// Opens the address in the member's default browser, outside any SwiftUI `openURL` override.
    @MainActor
    static func openExternally(_ url: URL) {
        #if os(macOS)
        NSWorkspace.shared.open(url)
        #else
        UIApplication.shared.open(url)
        #endif
    }

    /// The name of the app the address opens in outside Morph, such as Google Chrome, when the Mac knows it.
    @MainActor
    static func externalBrowserName(for url: URL) -> String? {
        #if os(macOS)
        guard let app = NSWorkspace.shared.urlForApplication(toOpen: url) else { return nil }
        let name = FileManager.default.displayName(atPath: app.path)
        let trimmed = name.hasSuffix(".app") ? String(name.dropLast(4)) : name
        return trimmed.isEmpty ? nil : trimmed
        #else
        return nil
        #endif
    }

    /// Open in External Browser, or Open in Google Chrome when the default browser is known, as Codex names it.
    @MainActor
    static func externalBrowserTitle(for url: URL) -> String {
        externalBrowserName(for: url).map { L("Open in %@", $0) } ?? L("Open in External Browser")
    }
}

/// The right-click items for a web address.
struct MorphLinkMenuItems: View {
    let url: URL
    @Environment(\.morphOpenLinkInMorph) private var openInMorph

    var body: some View {
        if let openInMorph {
            Button {
                openInMorph(url)
            } label: {
                Label(L("Open in Morph"), systemImage: "sidebar.right")
            }
        }
        Button {
            MorphLinkOpener.openExternally(url)
        } label: {
            Label(MorphLinkOpener.externalBrowserTitle(for: url), systemImage: "arrow.up.right.square")
        }
        Divider()
        Button {
            MorphClipboard.copy(url.absoluteString)
        } label: {
            Label(L("Copy Link"), systemImage: "link")
        }
    }
}

/// A fenced code block that holds only one web address, drawn the way Codex draws a link it hands over: a rounded card
/// with a globe tile, the site and the address, and an Open button whose menu picks Morph, the external browser or
/// Copy Link. The whole card opens the link, and while the pointer is on it the second line says where.
struct MorphMarkdownLinkCard: View {
    let url: URL
    @Environment(\.morphOpenLinkInMorph) private var openInMorph
    @State private var hovered = false
    @State private var openHovered = false
    @State private var menuHovered = false
    /// Where a click goes, read when the pointer arrives so the default browser's name stays current.
    @State private var destination = ""

    /// Codex's resource cards stop at this width.
    static let maxWidth: CGFloat = 536

    private var shape: RoundedRectangle {
        RoundedRectangle(cornerRadius: AnymorphRadius.xxxl, style: .continuous)
    }

    var body: some View {
        HStack(spacing: 12) {
            Button(action: openPrimary) {
                HStack(spacing: 14) {
                    Image(systemName: "globe")
                        .font(.system(size: 17, weight: .regular))
                        .foregroundStyle(AnymorphColor.fgSecondary)
                        .frame(width: 40, height: 40)
                        .background(
                            RoundedRectangle(cornerRadius: AnymorphRadius.md, style: .continuous)
                                .fill(AnymorphColor.bgGrouped)
                        )
                    VStack(alignment: .leading, spacing: 2) {
                        Text(MorphLinkDetection.displayTitle(url))
                            .anymorphText(.callout, weight: .emphasis, color: AnymorphColor.fgPrimary)
                            .lineLimit(1)
                        Text(hovered && !destination.isEmpty ? destination : MorphLinkDetection.displaySubtitle(url))
                            .anymorphText(.footnote, weight: .base, color: AnymorphColor.fgTertiary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                    }
                    Spacer(minLength: 0)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.morphPlain)
            .morphPointerCursor()
            .help(url.absoluteString)
            .accessibilityLabel(url.absoluteString)
            .accessibilityHint(openInMorph != nil ? L("Open in Morph") : L("Open in External Browser"))

            openControl
        }
        .padding(.leading, 14)
        .padding(.trailing, 16)
        .padding(.vertical, 14)
        .frame(maxWidth: Self.maxWidth, alignment: .leading)
        .background {
            ZStack {
                shape.fill(AnymorphColor.bgCard)
                if hovered {
                    shape.fill(AnymorphColor.bgSubtle)
                }
            }
        }
        .overlay(shape.strokeBorder(AnymorphColor.strokeLight, lineWidth: 1))
        .contentShape(shape)
        .onHover { inside in
            if inside {
                destination = primaryTitle
            }
            hovered = inside
        }
        .animation(AnymorphMotion.fast, value: hovered)
        .contextMenu {
            MorphLinkMenuItems(url: url)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    /// Codex's split Open button: Open goes where a click on the card goes, the chevron lists every place.
    private var openControl: some View {
        HStack(spacing: 0) {
            Button(action: openPrimary) {
                Text(L("Open__v3"))
                    .anymorphText(.footnote, weight: .emphasis, color: AnymorphColor.fgPrimary)
                    .padding(.leading, 12)
                    .padding(.trailing, 9)
                    .frame(height: 28)
                    .background(segmentFill(openHovered))
                    .contentShape(Rectangle())
            }
            .buttonStyle(.morphPlain)
            .onHover { openHovered = $0 }
            .help(destination.isEmpty ? L("Open__v3") : destination)

            Rectangle()
                .fill(AnymorphColor.strokeBase)
                .frame(width: 1, height: 14)

            MorphDropdown(placement: .belowTrailing, width: 248) {
                if let openInMorph {
                    MorphMenuItem(L("Open in Morph"), icon: .symbol("sidebar.right")) {
                        openInMorph(url)
                    }
                }
                MorphMenuItem(MorphLinkOpener.externalBrowserTitle(for: url), icon: .symbol("arrow.up.right.square")) {
                    MorphLinkOpener.openExternally(url)
                }
                MorphMenuDivider()
                MorphMenuItem(L("Copy Link"), icon: .symbol("link")) {
                    MorphClipboard.copy(url.absoluteString)
                }
            } label: {
                Image(systemName: "chevron.down")
                    .font(.system(size: 9, weight: .semibold))
                    .foregroundStyle(AnymorphColor.fgSecondary)
                    .frame(width: 26, height: 28)
                    .background(segmentFill(menuHovered))
                    .contentShape(Rectangle())
            }
            .onHover { menuHovered = $0 }
            .help(L("Choose Where to Open"))
            .accessibilityLabel(L("Choose Where to Open"))
        }
        .background(Capsule().fill(AnymorphColor.bgSurface))
        .clipShape(Capsule())
        .fixedSize()
    }

    private func segmentFill(_ hovered: Bool) -> Color {
        hovered ? AnymorphColor.bgSurface : .clear
    }

    /// Where a click goes: Morph's browser panel when the conversation has one, the external browser otherwise. It
    /// asks the Mac for the default browser, so it is read on hover rather than on every redraw.
    private var primaryTitle: String {
        openInMorph != nil ? L("Open in Morph") : MorphLinkOpener.externalBrowserTitle(for: url)
    }

    private func openPrimary() {
        if let openInMorph {
            openInMorph(url)
        } else {
            MorphLinkOpener.openExternally(url)
        }
    }
}

// MARK: - Images

enum MorphImageActions {
    /// Puts the picture on the clipboard as an image, so it pastes into other apps.
    @MainActor
    static func copy(_ data: Data) {
        #if os(macOS)
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        if let image = NSImage(data: data) {
            pasteboard.writeObjects([image])
        } else if let type = contentType(of: data) {
            pasteboard.setData(data, forType: NSPasteboard.PasteboardType(type.identifier))
        } else {
            NSSound.beep()
        }
        #else
        if let image = UIImage(data: data) {
            UIPasteboard.general.image = image
        }
        #endif
    }

    /// The address a picture came from when it has one worth copying: a web address or a file path, not inline data.
    static func copyableSource(_ source: String) -> String? {
        let trimmed = source.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !trimmed.hasPrefix("data:") else { return nil }
        return trimmed
    }

    /// The web address a picture came from, if any.
    static func webURL(_ source: String) -> URL? {
        guard let url = URL(string: source.trimmingCharacters(in: .whitespacesAndNewlines)),
              MorphLinkDetection.isWebURL(url) else { return nil }
        return url
    }

    /// The local file a picture came from, when it exists on this device.
    static func localFileURL(_ source: String) -> URL? {
        let trimmed = source.trimmingCharacters(in: .whitespacesAndNewlines)
        let url: URL?
        if trimmed.hasPrefix("file://") {
            url = URL(string: trimmed)
        } else if trimmed.hasPrefix("/") {
            url = URL(fileURLWithPath: trimmed)
        } else {
            url = nil
        }
        guard let url, FileManager.default.fileExists(atPath: url.path) else { return nil }
        return url
    }

    #if os(macOS)
    /// Asks where to save the picture and writes it there.
    @MainActor
    static func save(_ data: Data, suggestedName: String) {
        let panel = NSSavePanel()
        panel.canCreateDirectories = true
        panel.nameFieldStringValue = fileName(suggestedName, data: data)
        panel.begin { response in
            guard response == .OK, let url = panel.url else { return }
            do {
                try data.write(to: url, options: .atomic)
            } catch {
                let alert = NSAlert()
                alert.messageText = L("Couldn't save image. %@", error.localizedDescription)
                alert.alertStyle = .warning
                alert.runModal()
            }
        }
    }

    @MainActor
    static func revealInFinder(_ url: URL) {
        NSWorkspace.shared.activateFileViewerSelecting([url])
    }

    /// The name with an extension that matches the picture's bytes when it lacks one.
    private static func fileName(_ name: String, data: Data) -> String {
        let base = name.isEmpty ? "image" : name
        guard (base as NSString).pathExtension.isEmpty,
              let ext = contentType(of: data)?.preferredFilenameExtension else { return base }
        return base + "." + ext
    }

    private static func contentType(of data: Data) -> UTType? {
        let bytes = [UInt8](data.prefix(12))
        if bytes.starts(with: [0x89, 0x50, 0x4E, 0x47]) { return .png }
        if bytes.starts(with: [0xFF, 0xD8, 0xFF]) { return .jpeg }
        if bytes.starts(with: [0x47, 0x49, 0x46]) { return .gif }
        if bytes.count >= 12, bytes[0...3] == [0x52, 0x49, 0x46, 0x46], bytes[8...11] == [0x57, 0x45, 0x42, 0x50] {
            return .webP
        }
        if String(decoding: data.prefix(512), as: UTF8.self).lowercased().contains("<svg") { return .svg }
        return nil
    }
    #endif
}

/// The right-click items for a picture in a conversation or the composer.
struct MorphImageMenuItems: View {
    let source: String
    let data: Data
    let name: String
    var onOpen: (() -> Void)? = nil

    var body: some View {
        if let onOpen {
            Button {
                onOpen()
            } label: {
                Label(L("Open Preview"), systemImage: "eye")
            }
            Divider()
        }
        Button {
            MorphImageActions.copy(data)
        } label: {
            Label(L("Copy Image"), systemImage: "doc.on.doc")
        }
        #if os(macOS)
        Button {
            MorphImageActions.save(data, suggestedName: name)
        } label: {
            Label(L("Save Image…"), systemImage: "square.and.arrow.down")
        }
        #endif
        if let address = MorphImageActions.copyableSource(source) {
            Button {
                MorphClipboard.copy(address)
            } label: {
                Label(L("Copy Image Address"), systemImage: "link")
            }
        }
        if let web = MorphImageActions.webURL(source) {
            Divider()
            Button {
                MorphLinkOpener.openExternally(web)
            } label: {
                Label(L("Open in External Browser"), systemImage: "arrow.up.right.square")
            }
        }
        #if os(macOS)
        if let file = MorphImageActions.localFileURL(source) {
            Divider()
            Button {
                MorphImageActions.revealInFinder(file)
            } label: {
                Label(L("Reveal in Finder"), systemImage: "folder")
            }
        }
        #endif
    }
}
