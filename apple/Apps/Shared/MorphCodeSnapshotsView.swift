import SwiftUI
import MorphCore
#if os(macOS)
import AppKit
#else
import UIKit
#endif

/// Named workspace snapshots of the active thread (ENG-7638): save, compare, restore with an automatic backup, delete.
struct MorphCodeSnapshotsView: View {
    @Bindable var state: MorphAppState
    let threadId: String

    @State private var isExpanded = false
    @State private var isSaving = false
    @State private var draftTitle = ""
    @State private var draftNote = ""
    @State private var busy = false
    @State private var diffSnapshot: CodeWorkspaceSnapshot?
    @State private var restoreTarget: CodeWorkspaceSnapshot?
    @State private var deleteTarget: CodeWorkspaceSnapshot?

    private var snapshots: [CodeWorkspaceSnapshot] { state.codeSnapshotsByThread[threadId] ?? [] }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            header
            if isExpanded {
                if isSaving { saveStrip }
                if snapshots.isEmpty {
                    Text(L("No snapshots yet."))
                        .anymorphText(.footnote, color: AnymorphColor.fgTertiary)
                } else {
                    ForEach(snapshots) { row($0) }
                }
            }
        }
        .task(id: threadId) { await state.refreshCodeWorkspaceSnapshots(threadId: threadId) }
        .sheet(item: $diffSnapshot) { snapshot in
            MorphCodeSnapshotDiffSheet(state: state, threadId: threadId, snapshot: snapshot)
        }
        .confirmationDialog(
            L("Restore snapshot?"),
            isPresented: Binding(get: { restoreTarget != nil }, set: { if !$0 { restoreTarget = nil } }),
            titleVisibility: .visible,
            presenting: restoreTarget
        ) { snapshot in
            Button(L("Restore")) {
                Task {
                    busy = true
                    await state.restoreCodeWorkspaceSnapshot(threadId: threadId, snapshotId: snapshot.id)
                    busy = false
                }
            }
            Button(L("Cancel"), role: .cancel) {}
        } message: { snapshot in
            Text(L("Workspace files will be replaced with \"%@\". An automatic backup snapshot of the current files is saved first.", snapshot.title))
        }
        .confirmationDialog(
            L("Delete snapshot?"),
            isPresented: Binding(get: { deleteTarget != nil }, set: { if !$0 { deleteTarget = nil } }),
            titleVisibility: .visible,
            presenting: deleteTarget
        ) { snapshot in
            Button(L("Delete"), role: .destructive) {
                Task { await state.deleteCodeWorkspaceSnapshot(threadId: threadId, snapshotId: snapshot.id) }
            }
            Button(L("Cancel"), role: .cancel) {}
        } message: { _ in
            Text(L("Only the saved snapshot is removed. Workspace files stay as they are."))
        }
    }

    private var header: some View {
        HStack(spacing: 6) {
            Button {
                isExpanded.toggle()
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: isExpanded ? "chevron.down" : "chevron.right")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(AnymorphColor.fgTertiary)
                    Text(L("Snapshots"))
                        .anymorphText(.footnote, weight: .emphasis)
                    if !snapshots.isEmpty { AnymorphBadge("\(snapshots.count)") }
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            Spacer()
            Button {
                isSaving.toggle()
                if isSaving { isExpanded = true }
            } label: {
                Image(systemName: isSaving ? "xmark" : "plus")
            }
            .buttonStyle(AnymorphButtonStyle(size: .inline, appearance: .ghost, iconOnly: true))
            .help(L("Save snapshot"))
        }
    }

    private var saveStrip: some View {
        VStack(alignment: .leading, spacing: 6) {
            TextField(L("Snapshot title"), text: $draftTitle)
                .textFieldStyle(.roundedBorder)
                .anymorphText(.footnote)
            TextField(L("Note (optional)"), text: $draftNote)
                .textFieldStyle(.roundedBorder)
                .anymorphText(.footnote)
            HStack(spacing: 6) {
                Spacer()
                Button(L("Cancel")) { resetDraft() }
                    .buttonStyle(AnymorphButtonStyle(size: .inline, appearance: .ghost))
                Button(L("Save")) {
                    Task {
                        busy = true
                        if await state.createCodeWorkspaceSnapshot(threadId: threadId, title: draftTitle, note: draftNote) {
                            resetDraft()
                        }
                        busy = false
                    }
                }
                .buttonStyle(AnymorphButtonStyle(size: .inline, appearance: .solid))
                .disabled(busy || !draftTitle.hasNonWhitespaceContent)
            }
        }
    }

    private func row(_ snapshot: CodeWorkspaceSnapshot) -> some View {
        HStack(alignment: .top, spacing: 6) {
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(snapshot.title.isEmpty ? L("Untitled snapshot") : snapshot.title)
                        .anymorphText(.footnote, weight: .emphasis)
                        .lineLimit(1)
                    if snapshot.autoBeforeRestore { AnymorphBadge(L("Auto-backup")) }
                }
                Text(caption(snapshot))
                    .anymorphText(.caption, color: AnymorphColor.fgTertiary, tabular: true)
                    .lineLimit(1)
                if let note = snapshot.note, !note.isEmpty {
                    Text(note)
                        .anymorphText(.caption, color: AnymorphColor.fgSecondary)
                        .lineLimit(2)
                }
            }
            Spacer(minLength: 4)
            iconButton("doc.text.magnifyingglass", help: L("Compare with workspace")) { diffSnapshot = snapshot }
            iconButton("arrow.uturn.backward", help: L("Restore")) { restoreTarget = snapshot }
            iconButton("trash", help: L("Delete")) { deleteTarget = snapshot }
        }
        .padding(.vertical, 4)
    }

    private func iconButton(_ symbol: String, help: String, action: @escaping () -> Void) -> some View {
        Button(action: action) { Image(systemName: symbol) }
            .buttonStyle(AnymorphButtonStyle(size: .inline, appearance: .ghost, iconOnly: true))
            .disabled(busy)
            .help(help)
    }

    private func caption(_ s: CodeWorkspaceSnapshot) -> String {
        var parts: [String] = []
        if let branch = s.branch, !branch.isEmpty { parts.append(branch) }
        parts.append(L("%@ files", s.fileCount))
        if s.insertions > 0 || s.deletions > 0 { parts.append("+\(s.insertions) -\(s.deletions)") }
        parts.append(Self.timestamp(s.createdAt))
        return parts.joined(separator: " · ")
    }

    private func resetDraft() {
        draftTitle = ""
        draftNote = ""
        isSaving = false
    }

    static func timestamp(_ iso: String) -> String {
        guard let date = MorphPalette.parseDate(iso) else { return iso }
        return date.formatted(date: .abbreviated, time: .shortened)
    }
}

/// The snapshot (old side) compared with the live workspace (new side), with a copyable unified patch.
private struct MorphCodeSnapshotDiffSheet: View {
    @Bindable var state: MorphAppState
    let threadId: String
    let snapshot: CodeWorkspaceSnapshot

    @Environment(\.dismiss) private var dismiss
    @State private var diff: CodeWorkspaceSnapshotDiff?
    @State private var patchLines: [String] = []
    @State private var loading = true

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 8) {
                Text(snapshot.title).anymorphText(.callout, weight: .strong).lineLimit(1)
                if let diff { AnymorphBadge("+\(diff.insertions) -\(diff.deletions)") }
                Spacer()
                Button(L("Copy patch")) { copy(diff?.patch ?? "") }
                    .buttonStyle(AnymorphButtonStyle(size: .inline, appearance: .light))
                    .disabled(diff?.patch.isEmpty ?? true)
                Button(L("Done")) { dismiss() }
                    .buttonStyle(AnymorphButtonStyle(size: .inline, appearance: .solid))
            }
            if loading {
                MorphAntigravityDots(dotSize: 2.2, spacing: 2.0)
            } else if let diff {
                if diff.files.isEmpty {
                    Text(L("The workspace matches this snapshot."))
                        .anymorphText(.footnote, color: AnymorphColor.fgTertiary)
                } else {
                    Text(L("Changed files")).anymorphText(.caption, weight: .emphasis, color: AnymorphColor.fgSecondary)
                    ForEach(diff.files) { file in
                        HStack(spacing: 6) {
                            Text(file.status).anymorphText(.caption, color: AnymorphColor.fgTertiary, monospaced: true)
                            Text(file.path).anymorphText(.caption, monospaced: true).lineLimit(1).truncationMode(.middle)
                            Spacer()
                            Text("+\(file.additions) -\(file.deletions)")
                                .anymorphText(.caption, color: AnymorphColor.fgTertiary, tabular: true)
                        }
                    }
                }
                if diff.truncated {
                    Text(L("The patch is too large and was cut off."))
                        .anymorphText(.caption, color: AnymorphColor.fgTertiary)
                }
                ScrollView([.vertical, .horizontal]) {
                    LazyVStack(alignment: .leading, spacing: 1) {
                        ForEach(Array(patchLines.enumerated()), id: \.offset) { _, line in
                            Text(line.isEmpty ? " " : line)
                                .anymorphText(.caption, color: AnymorphColor.fgReading, monospaced: true)
                                .frame(maxWidth: .infinity, alignment: .leading)
                        }
                    }
                    .textSelection(.enabled)
                    .padding(10)
                }
                .background(AnymorphColor.bgSubtle, in: RoundedRectangle(cornerRadius: 8))
            }
        }
        .padding(16)
        #if os(macOS)
        .frame(minWidth: 520, minHeight: 420)
        #endif
        .background(AnymorphColor.bgBase)
        .task {
            let loaded = await state.loadCodeWorkspaceSnapshotDiff(threadId: threadId, snapshotId: snapshot.id)
            guard !Task.isCancelled else { return }
            if let patch = loaded?.patch, !patch.isEmpty {
                patchLines = await Task.detached(priority: .userInitiated) {
                    patch.split(separator: "\n", omittingEmptySubsequences: false)
                        .prefix(4_000)
                        .map(String.init)
                }.value
            } else {
                patchLines = []
            }
            diff = loaded
            loading = false
        }
    }

    private func copy(_ text: String) {
        #if os(macOS)
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
        #else
        UIPasteboard.general.string = text
        #endif
        state.showInfo(L("Patch copied."))
    }
}
