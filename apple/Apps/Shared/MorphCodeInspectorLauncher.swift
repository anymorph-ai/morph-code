import SwiftUI
import MorphCore

// MARK: - New Tab launcher
//
// What the right panel shows before any tab is open or when the member clicks + beside existing tabs, the way
// Codex's empty New tab and Antigravity's New Tab page do: a panel never opens a tab on its own. The member picks one
// here: Changes, Files, a terminal, a page or a side chat, with Codex's keys, then finding a file or reopening the tab
// closed last, and below them the thread's artifacts as suggestions. Opening one turns the New Tab into that tab;
// ⌘W or × closes it (and the panel when it was the last tab).

struct MorphCodeInspectorLauncher: View {
    @Bindable var state: MorphAppState
    let project: CodeProject?
    let thread: CodeThread?
    let onOpenArtifact: (CodeArtifact) -> Void

    private struct Action: Identifiable {
        let id: String
        let title: String
        let icon: String
        let shortcut: String?
        let isEnabled: Bool
        let perform: () -> Void
    }

    static let suggestionLimit = 6

    private var primaryActions: [Action] {
        let hasProject = project != nil
        return CodeInspectorTabKind.launcherKinds.compactMap { kind in
            switch kind {
            case .changes:
                return Action(id: "changes", title: L("Changes__v2"), icon: kind.systemImage, shortcut: "⌃⇧G", isEnabled: hasProject) {
                    state.openNewCodeInspectorTab(.changes)
                }
            case .files:
                return Action(id: "files", title: L("Files"), icon: kind.systemImage, shortcut: "⇧⌘E", isEnabled: hasProject) {
                    state.openNewCodeInspectorTab(.files)
                }
            case .terminal:
                return Action(id: "terminal", title: L("Terminal"), icon: kind.systemImage, shortcut: "⌃`", isEnabled: hasProject) {
                    state.openNewCodeInspectorTab(.terminal)
                }
            case .browser:
                return Action(id: "browser", title: L("Browser"), icon: kind.systemImage, shortcut: "⌘T", isEnabled: hasProject) {
                    state.openCodeBrowserTab(newTab: true)
                }
            case .sideChat:
                #if os(macOS)
                return Action(
                    id: "sideChat",
                    title: L("Side Chat"),
                    icon: kind.systemImage,
                    shortcut: "⌥⌘S",
                    isEnabled: thread.map { !$0.isSideChat } ?? false
                ) {
                    state.openNewCodeInspectorTab(.sideChat)
                }
                #else
                return nil
                #endif
            case .file, .subagent, .launcher:
                return nil
            }
        }
    }

    private var secondaryActions: [Action] {
        let hasProject = project != nil
        var rows: [Action] = []
        #if os(macOS)
        rows.append(Action(id: "search", title: L("Search Files…"), icon: "magnifyingglass", shortcut: "⌘P", isEnabled: hasProject) {
            state.presentCodeFileSearch()
        })
        #endif
        if state.canReopenClosedCodeInspectorTab {
            rows.append(Action(id: "reopen", title: L("Reopen Closed Tab"), icon: "arrow.uturn.backward", shortcut: "⇧⌘T", isEnabled: true) {
                state.reopenClosedCodeInspectorTab()
            })
        }
        return rows
    }

    /// The thread's artifacts, newest first, as Codex suggests a chat's generated files on its New tab.
    private var suggestions: [CodeArtifact] {
        guard let project else { return [] }
        let artifacts = state.codeArtifacts.filter { art in
            art.projectId == project.id && (thread == nil || art.threadId == thread?.id)
        }
        return Array(artifacts.sorted { $0.createdAt > $1.createdAt }.prefix(Self.suggestionLimit))
    }

    var body: some View {
        let primary = primaryActions
        let secondary = secondaryActions
        let suggested = suggestions
        GeometryReader { proxy in
            ScrollView {
                VStack(spacing: 0) {
                    Spacer(minLength: 20)
                    VStack(alignment: .leading, spacing: 2) {
                        if project == nil {
                            Text(L("Select a project to open tabs."))
                                .anymorphText(.footnote, weight: .base, color: AnymorphColor.fgTertiary)
                                .padding(.horizontal, 10)
                                .padding(.bottom, 8)
                        }
                        ForEach(primary) { action in
                            MorphCodeLauncherRow(
                                title: action.title,
                                icon: action.icon,
                                trailing: action.shortcut,
                                isEnabled: action.isEnabled,
                                perform: action.perform
                            )
                            .accessibilityIdentifier("code-inspector-launcher-\(action.id)")
                        }

                        if !secondary.isEmpty {
                            Rectangle()
                                .fill(AnymorphColor.strokeLight)
                                .frame(height: 1)
                                .padding(.horizontal, 10)
                                .padding(.vertical, 8)
                            ForEach(secondary) { action in
                                MorphCodeLauncherRow(
                                    title: action.title,
                                    icon: action.icon,
                                    trailing: action.shortcut,
                                    isEnabled: action.isEnabled,
                                    perform: action.perform
                                )
                                .accessibilityIdentifier("code-inspector-launcher-\(action.id)")
                            }
                        }

                        if !suggested.isEmpty {
                            Text(L("Suggested"))
                                .anymorphText(.caption, weight: .emphasis, color: AnymorphColor.fgTertiary)
                                .padding(.horizontal, 10)
                                .padding(.top, 20)
                                .padding(.bottom, 4)
                            ForEach(suggested) { art in
                                MorphCodeLauncherRow(
                                    title: art.name,
                                    icon: Self.icon(for: art),
                                    trailing: nil,
                                    isEnabled: true
                                ) {
                                    onOpenArtifact(art)
                                }
                                .help(art.filePath.isEmpty ? art.name : art.filePath)
                            }
                        }
                    }
                    .frame(maxWidth: 320, alignment: .leading)
                    .padding(.horizontal, 20)
                    .frame(maxWidth: .infinity, alignment: .center)
                    Spacer(minLength: 24)
                    Spacer(minLength: 0)
                }
                .frame(minHeight: proxy.size.height)
            }
            .scrollIndicators(.never)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(AnymorphColor.bgBase)
        .accessibilityElement(children: .contain)
        .accessibilityLabel(L("New Tab"))
    }

    private static func icon(for art: CodeArtifact) -> String {
        let mime = art.mimeType.lowercased()
        if mime.hasPrefix("image/") { return "photo" }
        if mime == "application/pdf" { return "doc.richtext" }
        if mime.contains("markdown") || art.name.lowercased().hasSuffix(".md") { return "text.alignleft" }
        if mime.hasPrefix("text/") || mime.contains("json") { return "chevron.left.forwardslash.chevron.right" }
        return "doc"
    }
}

/// One row of the launcher: an icon, a title and the key that opens it, a full-width hover highlight.
private struct MorphCodeLauncherRow: View {
    let title: String
    let icon: String
    let trailing: String?
    let isEnabled: Bool
    let perform: () -> Void
    @State private var hovered = false

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: AnymorphRadius.md, style: .continuous)
        let iconColor: Color = !isEnabled
            ? AnymorphColor.fgQuaternary
            : (hovered ? AnymorphColor.fgPrimary : AnymorphColor.fgTertiary)
        let shortcutColor: Color = !isEnabled
            ? AnymorphColor.fgQuaternary
            : (hovered ? AnymorphColor.fgSecondary : AnymorphColor.fgTertiary)
        Button(action: perform) {
            HStack(spacing: 10) {
                Image(systemName: icon)
                    .font(.system(size: 13, weight: .regular))
                    .foregroundStyle(iconColor)
                    .frame(width: 18, height: 18)
                Text(title)
                    .anymorphText(.callout, weight: .base, color: isEnabled ? AnymorphColor.fgPrimary : AnymorphColor.fgQuaternary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                Spacer(minLength: 12)
                if let trailing {
                    Text(trailing)
                        .anymorphText(.caption, weight: .base, color: shortcutColor, monospaced: true)
                }
            }
            .padding(.horizontal, 10)
            .frame(height: 34)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(shape.fill(hovered && isEnabled ? AnymorphColor.bgHover : Color.clear))
            .contentShape(shape)
            .animation(AnymorphMotion.fast, value: hovered)
        }
        .buttonStyle(.morphPlain)
        .disabled(!isEnabled)
        .onHover { hovered = $0 }
        .accessibilityLabel(title)
        .accessibilityHint(trailing ?? "")
    }
}
