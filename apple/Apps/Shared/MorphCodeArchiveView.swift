import SwiftUI
import MorphCore

/// Unified archive and snoozed drawer opened from the profile menu (`설정` → `보관함`) or `⌘K`.
/// Lists archived threads (including legacy settled threads) latest-first, plus a `나중에 보기` section whenever
/// snoozed threads exist, with search, 1-click restore, and delete.
struct MorphCodeArchiveView: View {
    @Bindable var state: MorphAppState
    /// Opens a thread once the archive has closed.
    var onOpenThread: (CodeThread) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var query = ""
    @State private var threadPendingDelete: CodeThread?

    private var trimmedQuery: String {
        query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }

    private func projectName(for thread: CodeThread) -> String? {
        state.codeProjects.first { $0.id == thread.projectId }?.name
    }

    private func matchesQuery(_ thread: CodeThread) -> Bool {
        guard !trimmedQuery.isEmpty else { return true }
        let proj = projectName(for: thread)?.lowercased() ?? ""
        return thread.title.lowercased().contains(trimmedQuery)
            || proj.contains(trimmedQuery)
            || (thread.branch?.lowercased().contains(trimmedQuery) ?? false)
    }

    var body: some View {
        let _ = state.snoozeClockTick
        NavigationStack {
            VStack(spacing: 0) {
                if !state.archivedCodeThreads.isEmpty || !state.snoozedCodeThreads.isEmpty {
                    AnymorphTextField("보관함 검색", text: $query, leadingSystemImage: "magnifyingglass", appearance: .filled)
                        .padding(.horizontal, 12)
                        .padding(.top, 8)
                        .padding(.bottom, 6)
                }
                content
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            .background(AnymorphColor.bgBase)
            .navigationTitle("보관함")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("완료") { dismiss() }
                        .font(AnymorphFonts.font(.body, weight: .emphasis))
                }
            }
        }
        .tint(AnymorphColor.fgPrimary)
        #if os(macOS)
        .frame(minWidth: 460, minHeight: 500)
        #else
        .presentationDetents([.medium, .large])
        .presentationDragIndicator(.visible)
        #endif
        .morphDialog(item: $threadPendingDelete) { thread in
            MorphDialogContent.deleteCodeThread(thread, state: state)
        }
        // The archive is a sheet on its own window: its dialog shows over the sheet.
        .morphDialogHost()
    }

    @ViewBuilder
    private var content: some View {
        let archived = state.archivedCodeThreads.filter(matchesQuery)
        let snoozed = state.snoozedCodeThreads.filter(matchesQuery)
        let hasAny = !state.archivedCodeThreads.isEmpty || !state.snoozedCodeThreads.isEmpty
        if !hasAny {
            VStack(spacing: 8) {
                MorphTileIcon("archivebox", size: 40)
                Text("보관한 스레드가 없습니다")
                    .anymorphText(.callout, weight: .emphasis, color: AnymorphColor.fgSecondary)
                Text("스레드를 보관하면 여기에서 다시 찾거나 목록으로 되돌릴 수 있습니다.")
                    .anymorphText(.footnote, weight: .base, color: AnymorphColor.fgTertiary)
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, 24)
            }
        } else if archived.isEmpty && snoozed.isEmpty {
            VStack(spacing: 8) {
                MorphTileIcon("magnifyingglass", size: 36)
                Text("일치하는 스레드가 없습니다")
                    .anymorphText(.callout, weight: .emphasis, color: AnymorphColor.fgSecondary)
            }
        } else {
            List {
                if !snoozed.isEmpty {
                    sectionHeader("나중에 보기", count: snoozed.count)
                    ForEach(snoozed) { thread in
                        snoozedRow(thread)
                    }
                }
                if !archived.isEmpty {
                    if !snoozed.isEmpty {
                        sectionHeader("보관됨", count: archived.count)
                    }
                    ForEach(archived) { thread in
                        archivedRow(thread)
                    }
                }
            }
            .listStyle(.plain)
            .scrollContentBackground(.hidden)
            .environment(\.defaultMinListRowHeight, 0)
            .animation(AnymorphMotion.base, value: archived.map(\.id) + snoozed.map(\.id))
        }
    }

    private func sectionHeader(_ title: String, count: Int) -> some View {
        HStack(spacing: 6) {
            Text(title)
                .anymorphText(.caption, weight: .emphasis, color: AnymorphColor.fgTertiary)
            Text("\(count)")
                .anymorphText(.caption, weight: .base, color: AnymorphColor.fgQuaternary, tabular: true)
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 12)
        .padding(.top, 8)
        .padding(.bottom, 2)
        .listRowInsets(EdgeInsets(top: 0, leading: 0, bottom: 0, trailing: 0))
        .listRowSeparator(.hidden)
        .listRowBackground(Color.clear)
    }

    private func archivedRow(_ thread: CodeThread) -> some View {
        let target = state.codeTarget(of: thread)
        let project = projectName(for: thread)
        return MorphSidebarRow(
            thread.title,
            subtitle: [project, state.codeTargetLabel(target)].compactMap { $0 }.joined(separator: " · "),
            meta: MorphPalette.listTimeLabel(thread.archiveTimestamp ?? thread.updatedAt),
            action: { onOpenThread(thread) },
            leading: {
                Image(systemName: target.systemImage)
                    .symbolRenderingMode(.monochrome)
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(AnymorphColor.fgSecondary)
                    .frame(width: 18)
            },
            trailing: {
                #if os(macOS)
                Button {
                    restore(thread)
                } label: {
                    Image(systemName: "tray.and.arrow.up")
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(AnymorphColor.fgTertiary)
                        .frame(width: 24, height: 24)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.morphPlain)
                .help("목록으로 되돌리기")
                .accessibilityLabel("목록으로 되돌리기")
                #endif
            }
        )
        .listRowInsets(EdgeInsets(top: 1, leading: 8, bottom: 1, trailing: 8))
        .listRowSeparator(.hidden)
        .listRowBackground(Color.clear)
        .swipeActions(edge: .trailing, allowsFullSwipe: true) {
            Button {
                restore(thread)
            } label: {
                Label("되돌리기", systemImage: "tray.and.arrow.up")
            }
            .tint(AnymorphColor.swipePrimary)
            Button {
                threadPendingDelete = thread
            } label: {
                Label("삭제", systemImage: "trash")
            }
            .tint(AnymorphColor.swipeSecondary)
        }
        .contextMenu {
            Button {
                restore(thread)
            } label: {
                Label("목록으로 되돌리기", systemImage: "tray.and.arrow.up")
            }
            Divider()
            Button(role: .destructive) {
                threadPendingDelete = thread
            } label: {
                Label("삭제", systemImage: "trash")
            }
        }
    }

    private func snoozedRow(_ thread: CodeThread) -> some View {
        let project = projectName(for: thread)
        let untilLabel = thread.snoozedUntil.map { MorphPalette.listTimeLabel($0) }
        return MorphSidebarRow(
            thread.title,
            subtitle: [project, untilLabel.map { "\($0)까지 보류" } ?? "나중에 보기"].compactMap { $0 }.joined(separator: " · "),
            action: { onOpenThread(thread) },
            leading: {
                Image(systemName: "moon.zzz")
                    .symbolRenderingMode(.monochrome)
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(AnymorphColor.fgSecondary)
                    .frame(width: 18)
            },
            trailing: {
                Button("보류 해제") {
                    unsnooze(thread)
                }
                .morphPill(.secondary)
            }
        )
        .listRowInsets(EdgeInsets(top: 1, leading: 8, bottom: 1, trailing: 8))
        .listRowSeparator(.hidden)
        .listRowBackground(Color.clear)
        .swipeActions(edge: .trailing, allowsFullSwipe: true) {
            Button {
                unsnooze(thread)
            } label: {
                Label("보류 해제", systemImage: "sun.max")
            }
            .tint(AnymorphColor.swipePrimary)
            Button {
                archiveFromSnooze(thread)
            } label: {
                Label("보관", systemImage: "archivebox")
            }
            .tint(AnymorphColor.swipeSecondary)
        }
        .contextMenu {
            Button {
                unsnooze(thread)
            } label: {
                Label("보류 해제", systemImage: "sun.max")
            }
            Button {
                archiveFromSnooze(thread)
            } label: {
                Label("보관", systemImage: "archivebox")
            }
            Divider()
            Button(role: .destructive) {
                threadPendingDelete = thread
            } label: {
                Label("삭제", systemImage: "trash")
            }
        }
    }

    private func restore(_ thread: CodeThread) {
        Task { await state.archiveCodeThread(id: thread.id, archived: false) }
    }

    private func unsnooze(_ thread: CodeThread) {
        Task { await state.snoozeCodeThread(id: thread.id, until: nil) }
    }

    private func archiveFromSnooze(_ thread: CodeThread) {
        Task { await state.archiveCodeThread(id: thread.id, archived: true) }
    }
}
