import SwiftUI
import MorphCore

/// ⌘P: finds a file of the open project and opens it in a tab of the right panel, as Codex's Search files does. The
/// project's recently opened file tabs show while the query is empty.
struct MorphCodeFileSearchSheet: View {
    @Bindable var state: MorphAppState
    @Environment(\.dismiss) private var dismiss
    @State private var query = ""
    @State private var highlighted = 0
    @State private var scrollPosition = ScrollPosition(idType: String.self)
    @State private var searchRows: [Row] = []
    @State private var recentRows: [Row] = []
    @FocusState private var searchFocused: Bool

    private struct Row: Identifiable, Equatable {
        let path: String
        let name: String
        let folder: String
        var id: String { path }

        init(path: String) {
            self.path = path
            let ns = path as NSString
            self.name = ns.lastPathComponent
            self.folder = ns.deletingLastPathComponent
        }
    }

    private struct SearchTaskKey: Equatable {
        let projectId: String?
        let threadId: String?
        let path: String
    }

    private struct FileSearchRowView: View, Equatable {
        let row: Row
        let line: Int?
        let isHighlighted: Bool

        nonisolated static func == (lhs: Self, rhs: Self) -> Bool {
            lhs.row == rhs.row
                && lhs.line == rhs.line
                && lhs.isHighlighted == rhs.isHighlighted
        }

        var body: some View {
            HStack(spacing: 10) {
                Image(systemName: "doc")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(AnymorphColor.fgSecondary)
                    .frame(width: 24, height: 24)
                VStack(alignment: .leading, spacing: 1) {
                    Text(line.map { "\(row.name):\($0)" } ?? row.name)
                        .anymorphText(.callout, weight: .emphasis, color: AnymorphColor.fgPrimary)
                        .lineLimit(1)
                    if !row.folder.isEmpty {
                        Text(row.folder)
                            .anymorphText(.footnote, weight: .base, color: AnymorphColor.fgTertiary)
                            .lineLimit(1)
                            .truncationMode(.head)
                    }
                }
                Spacer(minLength: 8)
                if isHighlighted {
                    Image(systemName: "return")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(AnymorphColor.fgQuaternary)
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 7)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
                RoundedRectangle(cornerRadius: AnymorphRadius.md, style: .continuous)
                    .fill(isHighlighted ? AnymorphColor.bgSurface : .clear)
            )
            .contentShape(RoundedRectangle(cornerRadius: AnymorphRadius.md, style: .continuous))
        }
    }

    private var projectId: String? { state.codeInspectorContext.projectId }
    private var threadId: String? { state.codeInspectorContext.threadId }

    private var trimmedQuery: String {
        query.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// `path:line` jumps to the line, as Codex's search does.
    private var parsedQuery: (path: String, line: Int?) {
        let trimmed = trimmedQuery
        if let colon = trimmed.lastIndex(of: ":"), let line = Int(trimmed[trimmed.index(after: colon)...]), line > 0 {
            return (String(trimmed[..<colon]), line)
        }
        return (trimmed, nil)
    }

    private var searchTaskKey: SearchTaskKey {
        SearchTaskKey(projectId: projectId, threadId: threadId, path: parsedQuery.path)
    }

    private var recentFilePaths: [String] {
        state.codeInspectorTabs.tabs(of: .file)
            .compactMap { $0.file?.path }
            .reversed()
    }

    private func rebuildRecentRows() {
        recentRows = recentFilePaths.map(Row.init(path:))
    }

    var body: some View {
        let parsed = parsedQuery
        let currentRows = trimmedQuery.isEmpty ? recentRows : searchRows
        let activeLine: Int? = trimmedQuery.isEmpty ? nil : parsed.line
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                Image(systemName: "doc.text.magnifyingglass")
                    .font(.system(size: 14, weight: .medium))
                    .foregroundStyle(AnymorphColor.fgTertiary)
                TextField(L("Find a file…"), text: $query)
                    .textFieldStyle(.plain)
                    .font(AnymorphFonts.font(.subhead, weight: .base))
                    .foregroundStyle(AnymorphColor.fgPrimary)
                    .focused($searchFocused)
                    .onSubmit {
                        open(currentRows.indices.contains(highlighted) ? currentRows[highlighted] : nil, line: activeLine)
                    }
                Text("esc")
                    .anymorphText(.caption, weight: .emphasis, color: AnymorphColor.fgQuaternary, monospaced: true)
            }
            .padding(.horizontal, 18)
            .frame(height: 54)

            if !currentRows.isEmpty {
                AnymorphDivider()
                ScrollView {
                    LazyVStack(spacing: 2) {
                        ForEach(Array(currentRows.enumerated()), id: \.element.id) { index, row in
                            Button {
                                open(row, line: activeLine)
                            } label: {
                                FileSearchRowView(row: row, line: activeLine, isHighlighted: index == highlighted)
                                    .equatable()
                            }
                            .buttonStyle(.morphPlain)
                            .id(row.id)
                            .onHover { inside in
                                if inside && highlighted != index { highlighted = index }
                            }
                        }
                    }
                    .scrollTargetLayout()
                    .padding(8)
                }
                .scrollPosition($scrollPosition)
                .frame(maxHeight: 380)
            } else if !trimmedQuery.isEmpty {
                AnymorphDivider()
                Text(L("No matching files."))
                    .anymorphText(.footnote, weight: .base, color: AnymorphColor.fgTertiary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 18)
                    .padding(.vertical, 14)
            }
        }
        .frame(width: 560)
        .fixedSize(horizontal: false, vertical: true)
        .focusEffectDisabled()
        .background(AnymorphColor.bgBase)
        .onAppear {
            searchFocused = true
            rebuildRecentRows()
        }
        .onChange(of: recentFilePaths) { _, _ in
            rebuildRecentRows()
        }
        .onChange(of: query) { _, newValue in
            let sanitized = ComposerTextMetrics.sanitizedSingleLineQuery(newValue, maxLength: 300)
            if sanitized != newValue {
                query = sanitized
                return
            }
            highlighted = 0
            scrollPosition.scrollTo(edge: .top)
        }
        .task(id: searchTaskKey) {
            let path = searchTaskKey.path
            guard let projectId = searchTaskKey.projectId, !path.isEmpty else {
                if !searchRows.isEmpty {
                    searchRows = []
                }
                return
            }
            try? await Task.sleep(for: .milliseconds(150))
            guard !Task.isCancelled else { return }
            let isLocal = state.isLocalCodeProject(projectId)
            do {
                let results = try await state.codeTransport(local: isLocal)
                    .searchCodeFiles(projectId: projectId, threadId: searchTaskKey.threadId, query: path)
                guard !Task.isCancelled else { return }
                let rows = results.prefix(50).map(Row.init(path:))
                searchRows = rows
                if highlighted >= rows.count {
                    highlighted = max(0, rows.count - 1)
                }
            } catch {
                guard !Task.isCancelled else { return }
                searchRows = []
            }
        }
        .onKeyPress(.downArrow) {
            highlighted = min(highlighted + 1, max(0, currentRows.count - 1))
            if currentRows.indices.contains(highlighted) {
                scrollPosition.scrollTo(id: currentRows[highlighted].id)
            }
            return .handled
        }
        .onKeyPress(.upArrow) {
            highlighted = max(highlighted - 1, 0)
            if currentRows.indices.contains(highlighted) {
                scrollPosition.scrollTo(id: currentRows[highlighted].id)
            }
            return .handled
        }
        .onKeyPress(.escape) {
            dismiss()
            return .handled
        }
    }

    private func open(_ row: Row?, line: Int?) {
        guard let row, let projectId else { return }
        dismiss()
        state.openCodeFileInReader(projectId: projectId, threadId: threadId, path: row.path, line: line)
    }
}
