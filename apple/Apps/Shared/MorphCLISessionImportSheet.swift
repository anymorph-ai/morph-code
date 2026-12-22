import SwiftUI
import MorphCore

/// 로컬 CLI 세션 가져오기: the Claude Code and Codex sessions on this Mac, newest first, to bring one into Morph Code as
/// a thread with its conversation. Opened from the Morph Code sidebar, ⌘⇧I and ⌘K. Filters by CLI, and searches the
/// session title, project and folder.
struct MorphCLISessionImportSheet: View {
    @Bindable var state: MorphAppState
    @Environment(\.dismiss) private var dismiss
    @State private var provider: CLISessionProviderFilter = .all
    @State private var query = ""
    /// The session being imported, so its button waits and the others stay put.
    @State private var importingSessionId: String?

    private var sessions: [CodeCLISessionSummary] {
        let needle = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return state.codeCLISessions.filter { session in
            let matchesProvider = provider == .all || session.provider.lowercased() == provider.rawValue
            let matchesQuery = needle.isEmpty
                || session.title.lowercased().contains(needle)
                || session.projectName.lowercased().contains(needle)
                || session.cwd.lowercased().contains(needle)
            return matchesProvider && matchesQuery
        }
    }

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                VStack(alignment: .leading, spacing: 10) {
                    AnymorphSegmentControl(
                        items: CLISessionProviderFilter.allCases,
                        selection: $provider,
                        label: { $0.label }
                    )
                    .fixedSize()
                    AnymorphTextField(
                        L("Search by session title, project, or folder"),
                        text: $query,
                        leadingSystemImage: "magnifyingglass",
                        appearance: .filled
                    )
                }
                .padding(.horizontal, 16)
                .padding(.top, 8)
                .padding(.bottom, 12)

                AnymorphDivider()

                content
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            .background(AnymorphColor.bgBase)
            .navigationTitle(L("Import local CLI session"))
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(L("Close")) { dismiss() }
                        .font(AnymorphFonts.font(.body, weight: .emphasis))
                }
                ToolbarItem(placement: .primaryAction) {
                    Button {
                        Task { await state.refreshCodeCLISessions(provider: provider.rawValue) }
                    } label: {
                        Image(systemName: "arrow.clockwise")
                    }
                    .disabled(state.isLoadingCodeCLISessions)
                    .help(L("Reload"))
                    .accessibilityLabel(L("Reload"))
                }
            }
        }
        .tint(AnymorphColor.fgPrimary)
        #if os(macOS)
        .frame(minWidth: 520, idealWidth: 600, minHeight: 520, idealHeight: 620)
        #else
        .presentationDetents([.medium, .large])
        .presentationDragIndicator(.visible)
        #endif
        .task(id: provider) {
            await state.refreshCodeCLISessions(provider: provider.rawValue)
        }
    }

    @ViewBuilder
    private var content: some View {
        let list = sessions
        if state.isLoadingCodeCLISessions && state.codeCLISessions.isEmpty {
            VStack(spacing: 10) {
                ProgressView()
                    .controlSize(.small)
                Text(L("Searching for CLI sessions on this Mac"))
                    .anymorphText(.footnote, weight: .base, color: AnymorphColor.fgTertiary)
            }
        } else if list.isEmpty {
            VStack(spacing: 8) {
                MorphTileIcon("terminal", size: 40)
                Text(state.codeCLISessions.isEmpty ? L("No CLI sessions found") : L("No matching sessions"))
                    .anymorphText(.callout, weight: .emphasis, color: AnymorphColor.fgSecondary)
                Text(state.codeCLISessions.isEmpty
                    ? L("Claude Code and Codex sessions on this Mac will appear here.")
                    : L("Try a different search query or CLI filter."))
                    .anymorphText(.footnote, weight: .base, color: AnymorphColor.fgTertiary)
                    .multilineTextAlignment(.center)
            }
            .padding(24)
        } else {
            List {
                ForEach(list) { session in
                    row(session)
                        .listRowInsets(EdgeInsets(top: 0, leading: 0, bottom: 0, trailing: 0))
                        .listRowSeparator(.hidden)
                        .listRowBackground(Color.clear)
                }
            }
            .listStyle(.plain)
            .scrollContentBackground(.hidden)
            .environment(\.defaultMinListRowHeight, 0)
        }
    }

    private func row(_ session: CodeCLISessionSummary) -> some View {
        let kind = CLISessionProviderFilter(provider: session.provider)
        let isImporting = importingSessionId == session.id
        return HStack(alignment: .center, spacing: 12) {
            if let brand = kind?.brand {
                MorphServiceIcon(brand: brand)
            } else {
                MorphServiceIcon("terminal")
            }

            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    Text(session.title.isEmpty ? L("Untitled Session") : session.title)
                        .anymorphText(.callout, weight: .emphasis, color: AnymorphColor.fgPrimary)
                        .lineLimit(1)
                    AnymorphBadge(kind?.label ?? session.provider)
                }
                Text(session.projectName.isEmpty ? session.cwd : "\(session.projectName) · \(session.cwd)")
                    .anymorphText(.footnote, weight: .base, color: AnymorphColor.fgTertiary)
                    .lineLimit(1)
                    .truncationMode(.head)
                Text(L("%1$@ messages · %2$@", session.messageCount, MorphPalette.listTimeLabel(session.updatedAt)))
                    .anymorphText(.caption, weight: .base, color: AnymorphColor.fgQuaternary, tabular: true)
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            Button(isImporting ? L("Importing…") : L("Import")) {
                importingSessionId = session.id
                Task {
                    await state.importCodeCLISession(session)
                    importingSessionId = nil
                }
            }
            .morphPill(.secondary)
            .disabled(importingSessionId != nil)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
        .contentShape(Rectangle())
    }
}

/// The CLIs the import sheet lists, and the provider value the bridge filters by.
private enum CLISessionProviderFilter: String, CaseIterable, Identifiable, Hashable {
    case all
    case claude
    case codex

    var id: String { rawValue }

    init?(provider: String) {
        switch provider.lowercased() {
        case "claude": self = .claude
        case "codex": self = .codex
        default: return nil
        }
    }

    var label: String {
        switch self {
        case .all: return L("All")
        case .claude: return "Claude Code"
        case .codex: return "Codex"
        }
    }

    var brand: MorphBrand? {
        switch self {
        case .all: return nil
        case .claude: return .claude
        case .codex: return .openai
        }
    }
}
