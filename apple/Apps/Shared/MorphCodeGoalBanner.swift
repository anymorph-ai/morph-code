import MorphCore
import SwiftUI

/// Goal actions the banner forwards to `MorphAppState`.
struct MorphCodeGoalActions {
    var pause: () -> Void
    var resume: () -> Void
    var complete: () -> Void
    var save: (_ text: String, _ criteria: [String]?) -> Void
    var clear: () -> Void
}

/// The thread's persistent `/goal`, drawn as one flat strip above the composer (ENG-7625).
struct MorphCodeGoalBanner: View {
    let goal: CodeThreadGoal
    let actions: MorphCodeGoalActions

    @State private var isEditing = false

    private var statusLabel: String {
        switch goal.status {
        case .active: return L("Goal")
        case .paused: return L("Paused")
        case .completed: return L("Completed")
        }
    }

    private var criteriaCount: Int { goal.criteria?.count ?? 0 }

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: goal.status == .completed ? "checkmark.circle" : "target")
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(AnymorphColor.fgSecondary)
            Text(statusLabel)
                .anymorphText(.caption, weight: .emphasis, color: AnymorphColor.fgSecondary)
            if goal.iteration > 0 {
                Text("#\(goal.iteration)")
                    .anymorphText(.caption, color: AnymorphColor.fgTertiary, tabular: true)
            }
            Text(goal.text)
                .anymorphText(.footnote, color: goal.status == .active ? AnymorphColor.fgPrimary : AnymorphColor.fgTertiary)
                .lineLimit(1)
                .truncationMode(.tail)
                .frame(maxWidth: .infinity, alignment: .leading)
                .help(goal.text)
            if criteriaCount > 0 {
                AnymorphBadge(String(format: L("%d criteria"), criteriaCount))
            }
            controls
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 4)
        .overlay(alignment: .bottom) {
            Rectangle().fill(AnymorphColor.strokeLight).frame(height: 1)
        }
        .sheet(isPresented: $isEditing) {
            MorphCodeGoalEditor(goal: goal) { text, criteria in
                actions.save(text, criteria)
            }
        }
    }

    @ViewBuilder
    private var controls: some View {
        HStack(spacing: 2) {
            if goal.status == .active {
                iconButton("pause", label: L("Pause goal"), action: actions.pause)
            } else {
                iconButton("play", label: L("Resume goal"), action: actions.resume)
            }
            if goal.status != .completed {
                iconButton("checkmark", label: L("Mark goal done"), action: actions.complete)
            }
            iconButton("pencil", label: L("Edit goal")) { isEditing = true }
            iconButton("xmark", label: L("Clear goal"), action: actions.clear)
        }
    }

    private func iconButton(_ systemImage: String, label: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: systemImage)
                .font(.system(size: 11, weight: .medium))
        }
        .buttonStyle(AnymorphButtonStyle(size: .inline, appearance: .ghost, iconOnly: true))
        .help(label)
        .accessibilityLabel(label)
    }
}

/// Lightweight sheet editing the goal text and its newline-separated criteria.
private struct MorphCodeGoalEditor: View {
    let goal: CodeThreadGoal
    let onSave: (String, [String]?) -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var text: String
    @State private var criteria: String

    init(goal: CodeThreadGoal, onSave: @escaping (String, [String]?) -> Void) {
        self.goal = goal
        self.onSave = onSave
        _text = State(initialValue: goal.text)
        _criteria = State(initialValue: (goal.criteria ?? []).joined(separator: "\n"))
    }

    @State private var goalFocused = false

    var body: some View {
        let canSave = text.hasNonWhitespaceContent
        VStack(alignment: .leading, spacing: 12) {
            Text(L("Edit goal"))
                .anymorphText(.subhead, weight: .strong)
            Text(L("Goal"))
                .anymorphText(.caption, weight: .emphasis, color: AnymorphColor.fgSecondary)
            #if os(macOS)
            MorphComposerTextInput(
                text: $text,
                placeholder: L("What should this thread achieve?"),
                isFocused: $goalFocused,
                maxLines: 5,
                minHeight: 40,
                keys: MorphComposerKeyHandlers(
                    submit: {
                        guard canSave else { return }
                        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
                        let lines = criteria
                            .split(whereSeparator: \.isNewline)
                            .map { $0.trimmingCharacters(in: .whitespaces) }
                            .filter { !$0.isEmpty }
                        onSave(trimmed, lines)
                        dismiss()
                    }
                ),
                images: nil
            )
            .padding(8)
            .background(AnymorphColor.bgSubtle, in: RoundedRectangle(cornerRadius: 8))
            #else
            MorphComposerPhoneField(
                placeholder: L("What should this thread achieve?"),
                text: $text,
                isFocused: $goalFocused,
                minHeight: 44,
                maxHeight: 120,
                maxLines: 5
            )
            .padding(8)
            .background(AnymorphColor.bgSubtle, in: RoundedRectangle(cornerRadius: 8))
            #endif
            Text(L("Success criteria (one per line)"))
                .anymorphText(.caption, weight: .emphasis, color: AnymorphColor.fgSecondary)
            TextEditor(text: $criteria)
                .anymorphText(.footnote)
                .scrollContentBackground(.hidden)
                .frame(minHeight: 90)
                .padding(6)
                .background(AnymorphColor.bgSubtle, in: RoundedRectangle(cornerRadius: 8))
            HStack {
                Spacer()
                Button(L("Cancel")) { dismiss() }
                    .buttonStyle(AnymorphButtonStyle(size: .md, appearance: .light))
                    .keyboardShortcut(.cancelAction)
                Button(L("Save")) {
                    let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
                    let lines = criteria
                        .split(whereSeparator: \.isNewline)
                        .map { $0.trimmingCharacters(in: .whitespaces) }
                        .filter { !$0.isEmpty }
                    onSave(trimmed, lines)
                    dismiss()
                }
                .buttonStyle(AnymorphButtonStyle(size: .md, appearance: .solid))
                .keyboardShortcut(.defaultAction)
                .disabled(!canSave)
            }
        }
        .padding(20)
        #if os(macOS)
        .frame(width: 440)
        #endif
        .background(AnymorphColor.bgBase)
    }
}
