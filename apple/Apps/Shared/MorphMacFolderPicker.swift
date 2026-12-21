import SwiftUI
import MorphCore

/// Picks a folder on a remote Mac for a Local Mac project from an iPhone, iPad, or another Mac, browsing from the
/// Mac's home folder one level at a time. Git repositories are marked.
struct MorphMacFolderPicker: View {
    let state: MorphAppState
    let onPick: (String) -> Void
    let onCancel: () -> Void

    @State private var currentPath: String?
    @State private var listing: MacFolderListing?
    @State private var isLoading = false
    @State private var failure: String?
    @State private var query = ""
    @State private var loadNonce = 0

    private var canGoUp: Bool {
        guard let parent = listing?.parent else { return false }
        return !parent.isEmpty
    }

    private var headerTitle: String {
        guard let listing else { return state.localDeviceDisplayName }
        if listing.parent.isEmpty || listing.path == listing.home {
            return state.localDeviceDisplayName
        }
        return URL(fileURLWithPath: listing.path).lastPathComponent
    }

    private var breadcrumbs: [FolderCrumb] {
        guard let listing else { return [] }
        let home = listing.home.hasSuffix("/") && listing.home.count > 1
            ? String(listing.home.dropLast())
            : listing.home
        var crumbs = [FolderCrumb(name: "~", path: home)]
        guard listing.path != home else { return crumbs }
        let prefix = home == "/" ? "/" : home + "/"
        if listing.path.hasPrefix(prefix) {
            let relative = String(listing.path.dropFirst(prefix.count))
            var running = home
            for part in relative.split(separator: "/") {
                let segment = String(part)
                running = running == "/" ? "/\(segment)" : "\(running)/\(segment)"
                crumbs.append(FolderCrumb(name: segment, path: running))
            }
        } else {
            crumbs.append(FolderCrumb(name: URL(fileURLWithPath: listing.path).lastPathComponent, path: listing.path))
        }
        return crumbs
    }

    private var filteredFolders: [MacFolder] {
        let folders = listing?.folders ?? []
        let needle = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !needle.isEmpty else { return folders }
        return folders.filter { $0.name.lowercased().contains(needle) }
    }

    private var footerPath: String {
        listing?.path ?? currentPath ?? ""
    }

    var body: some View {
        VStack(spacing: 0) {
            header
            AnymorphDivider()
            content
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            AnymorphDivider()
            footer
        }
        .background(AnymorphColor.bgBase)
        #if os(macOS)
        .frame(minWidth: 460, idealWidth: 480, minHeight: 500, idealHeight: 560)
        #else
        .presentationDetents([.large])
        .presentationDragIndicator(.visible)
        #endif
        .task(id: LoadKey(path: currentPath, nonce: loadNonce)) {
            await load(path: currentPath)
        }
    }

    // MARK: - Header

    private var header: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                if canGoUp {
                    Button {
                        if let parent = listing?.parent, !parent.isEmpty {
                            navigate(to: parent)
                        }
                    } label: {
                        Image(systemName: "chevron.left")
                            .font(.system(size: 13, weight: .medium))
                    }
                    .morphRound(diameter: 28, .plain)
                    .help(L("Parent Folder"))
                    .accessibilityLabel(L("Parent Folder"))
                } else {
                    Image(systemName: "laptopcomputer")
                        .font(.system(size: 14, weight: .regular))
                        .foregroundStyle(AnymorphColor.fgSecondary)
                        .frame(width: 24, height: 24)
                }

                Text(headerTitle)
                    .anymorphText(.subhead, weight: .strong, color: AnymorphColor.fgPrimary)
                    .lineLimit(1)
                    .truncationMode(.middle)

                Spacer(minLength: 8)

                Button {
                    loadNonce &+= 1
                } label: {
                    Image(systemName: "arrow.clockwise")
                        .font(.system(size: 12, weight: .medium))
                }
                .morphRound(diameter: 28, .plain)
                .disabled(isLoading)
                .help(L("Reload"))
                .accessibilityLabel(L("Reload"))

                Button(action: onCancel) {
                    Image(systemName: "xmark")
                        .font(.system(size: 12, weight: .medium))
                }
                .morphRound(diameter: 28, .plain)
                .help(L("Close"))
                .accessibilityLabel(L("Close"))
            }

            if !breadcrumbs.isEmpty {
                breadcrumbBar
            }

            AnymorphTextField(
                L("Search Folders"),
                text: $query,
                leadingSystemImage: "magnifyingglass",
                appearance: .filled
            )
        }
        .padding(.horizontal, 16)
        .padding(.top, 14)
        .padding(.bottom, 12)
    }

    private var breadcrumbBar: some View {
        ScrollViewReader { proxy in
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 2) {
                    ForEach(Array(breadcrumbs.enumerated()), id: \.element.path) { index, crumb in
                        let isLast = index == breadcrumbs.count - 1
                        if index > 0 {
                            Image(systemName: "chevron.right")
                                .font(.system(size: 9, weight: .medium))
                                .foregroundStyle(AnymorphColor.fgQuaternary)
                                .padding(.horizontal, 2)
                        }
                        BreadcrumbChip(name: crumb.name, isCurrent: isLast) {
                            if !isLast {
                                navigate(to: crumb.path)
                            }
                        }
                        .id(crumb.path)
                    }
                }
            }
            .onChange(of: listing?.path) { _, newPath in
                if let newPath {
                    proxy.scrollTo(newPath, anchor: .trailing)
                }
            }
        }
    }

    // MARK: - Content

    @ViewBuilder
    private var content: some View {
        if let failure {
            VStack(spacing: 10) {
                MorphTileIcon("exclamationmark.triangle", size: 36)
                Text(failure)
                    .anymorphText(.footnote, weight: .base, color: AnymorphColor.fgSecondary)
                    .multilineTextAlignment(.center)
                Button(L("Retry")) {
                    loadNonce &+= 1
                }
                .anymorphButton(size: .md, appearance: .light)
            }
            .padding(24)
        } else if listing == nil {
            VStack(spacing: 10) {
                ProgressView()
                    .controlSize(.small)
                Text(L("Loading folders"))
                    .anymorphText(.footnote, weight: .base, color: AnymorphColor.fgTertiary)
            }
        } else if filteredFolders.isEmpty {
            VStack(spacing: 8) {
                MorphTileIcon(query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "folder" : "magnifyingglass", size: 36)
                Text(query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? L("No folders inside") : L("No matching folders"))
                    .anymorphText(.callout, weight: .emphasis, color: AnymorphColor.fgSecondary)
            }
            .padding(24)
        } else {
            ScrollView {
                LazyVStack(spacing: 2) {
                    ForEach(filteredFolders) { folder in
                        FolderRow(folder: folder) {
                            navigate(to: folder.path)
                        }
                    }
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 8)
            }
            .opacity(isLoading ? 0.55 : 1)
            .animation(AnymorphMotion.fast, value: isLoading)
        }
    }

    // MARK: - Footer

    private var footer: some View {
        HStack(spacing: 10) {
            Text(footerPath)
                .anymorphText(.caption, weight: .base, color: AnymorphColor.fgTertiary, monospaced: true)
                .lineLimit(1)
                .truncationMode(.middle)
                .frame(maxWidth: .infinity, alignment: .leading)

            Button(L("Cancel"), action: onCancel)
                .morphPill(.plain)
                .keyboardShortcut(.cancelAction)

            Button(L("Select This Folder")) {
                if let listing {
                    onPick(listing.path)
                }
            }
            .morphPill(.primary)
            .disabled(listing == nil || isLoading)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
    }

    // MARK: - Navigation & Loading

    private func navigate(to path: String) {
        query = ""
        currentPath = path
    }

    private func load(path: String?) async {
        isLoading = true
        failure = nil
        do {
            let result = try await state.listMacFolders(path: path)
            guard !Task.isCancelled else { return }
            listing = result
            isLoading = false
        } catch {
            guard !Task.isCancelled else { return }
            failure = error.localizedDescription
            isLoading = false
        }
    }
}

private struct LoadKey: Equatable {
    let path: String?
    let nonce: Int
}

private struct FolderCrumb {
    let name: String
    let path: String
}

private struct BreadcrumbChip: View {
    let name: String
    let isCurrent: Bool
    let action: () -> Void
    @State private var hovered = false

    var body: some View {
        Button(action: action) {
            Text(name)
                .anymorphText(
                    .caption,
                    weight: isCurrent ? .emphasis : .base,
                    color: isCurrent || hovered ? AnymorphColor.fgPrimary : AnymorphColor.fgTertiary,
                    monospaced: name == "~"
                )
                .lineLimit(1)
                .padding(.horizontal, 6)
                .padding(.vertical, 3)
                .background(
                    RoundedRectangle(cornerRadius: AnymorphRadius.sm, style: .continuous)
                        .fill(!isCurrent && hovered ? AnymorphColor.bgHover : .clear)
                )
        }
        .buttonStyle(.plain)
        .disabled(isCurrent)
        .onHover { hovered = $0 }
        .animation(AnymorphMotion.fast, value: hovered)
        .morphPointerCursor()
    }
}

private struct FolderRow: View {
    let folder: MacFolder
    let action: () -> Void
    @State private var hovered = false

    #if os(macOS)
    private let rowHeight: CGFloat = 36
    #else
    private let rowHeight: CGFloat = 44
    #endif

    var body: some View {
        Button(action: action) {
            HStack(spacing: 10) {
                Image(systemName: "folder")
                    .font(.system(size: 14, weight: .regular))
                    .foregroundStyle(AnymorphColor.fgSecondary)
                    .frame(width: 20)
                Text(folder.name)
                    .anymorphText(.callout, weight: .emphasis, color: AnymorphColor.fgPrimary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                Spacer(minLength: 6)
                if folder.isGitRepo {
                    AnymorphBadge("Git")
                }
                Image(systemName: "chevron.right")
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(AnymorphColor.fgQuaternary)
            }
            .padding(.horizontal, 10)
            .frame(height: rowHeight)
            .background(
                RoundedRectangle(cornerRadius: AnymorphRadius.md, style: .continuous)
                    .fill(hovered ? AnymorphColor.bgHover : .clear)
            )
            .contentShape(RoundedRectangle(cornerRadius: AnymorphRadius.md, style: .continuous))
        }
        .buttonStyle(.plain)
        .onHover { hovered = $0 }
        .animation(AnymorphMotion.fast, value: hovered)
        .morphPointerCursor()
    }
}
