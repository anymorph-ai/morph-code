import MorphCore
import SwiftUI

/// What a queue row asks the workspace to do with its request.
struct MorphCodeQueueActions {
    var move: (_ itemId: String, _ by: Int) -> Void
    var beginEdit: (CodeQueuedPrompt) -> Void
    var saveEdit: (CodeQueuedPrompt, String) -> Void
    var cancelEdit: () -> Void
    var sendNow: (CodeQueuedPrompt) -> Void
    var delete: (CodeQueuedPrompt) -> Void
}

/// Requests waiting for the running turn, in the order they will run. The composer draws it on the shelf plate
/// tucked behind its card, one line per request, as Codex does.
struct MorphCodeQueueTray: View {
    let queue: [CodeQueuedPrompt]
    let editingItemId: String?
    /// A phone's narrow composer, where moving a request lives in the row's long-press menu.
    let compact: Bool
    var runningModel: String? = nil
    var modelOptions: [CodeModelOption] = []
    let actions: MorphCodeQueueActions

    private func resolvedTargetModelLabel(for item: CodeQueuedPrompt, normalizedRunning: String?) -> String? {
        guard let queuedModel = item.model?.trimmingCharacters(in: .whitespacesAndNewlines),
              !queuedModel.isEmpty else {
            return nil
        }
        if let normalizedRunning,
           CodeModelMenu.isSameModel(normalizedRunning, queuedModel) {
            return nil
        }
        return CodeModelMenu.name(of: queuedModel, in: modelOptions)
    }

    var body: some View {
        let normalizedRunning: String? = {
            guard let trimmed = runningModel?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !trimmed.isEmpty else { return nil }
            return trimmed
        }()
        VStack(alignment: .leading, spacing: 0) {
            ForEach(Array(queue.enumerated()), id: \.element.id) { index, item in
                if editingItemId == item.id {
                    MorphCodeQueueEditRow(
                        initialText: item.prompt,
                        onSave: { updated in actions.saveEdit(item, updated) },
                        onCancel: actions.cancelEdit
                    )
                } else {
                    MorphCodeQueueRow(
                        item: item,
                        canMoveUp: index > 0,
                        canMoveDown: index < queue.count - 1,
                        compact: compact,
                        targetModelLabel: resolvedTargetModelLabel(for: item, normalizedRunning: normalizedRunning),
                        actions: actions
                    )
                }
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel(L("Queued requests: %@", queue.count))
    }
}

/// One waiting request: a clock, the request on one line, its quote and image counts and the controls.
private struct MorphCodeQueueRow: View {
    let item: CodeQueuedPrompt
    let canMoveUp: Bool
    let canMoveDown: Bool
    let compact: Bool
    let targetModelLabel: String?
    let actions: MorphCodeQueueActions
    @State private var hovered = false

    private var showsReorder: Bool {
        (canMoveUp || canMoveDown) && !compact
    }

    /// Shows the controls on hover only.
    private var showsControls: Bool {
        hovered
    }

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: "clock")
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(AnymorphColor.fgTertiary)
                .frame(width: 14)
            Text(item.previewLine)
                .anymorphText(.callout, weight: .base, color: AnymorphColor.fgSecondary)
                .lineLimit(1)
                .truncationMode(.tail)
                .frame(maxWidth: .infinity, alignment: .leading)
            if let modelLabel = targetModelLabel {
                Text("→ \(modelLabel)")
                    .anymorphText(.caption, weight: .emphasis, color: AnymorphColor.fgTertiary)
                    .lineLimit(1)
                    .fixedSize()
            }
            if let quotes = item.quotes, !quotes.isEmpty {
                Text(L("Quotes (%@)", quotes.count))
                    .anymorphText(.caption, weight: .base, color: AnymorphColor.fgTertiary)
                    .monospacedDigit()
                    .fixedSize()
            }
            if let images = item.images, !images.isEmpty {
                Text(L("Images (%@)", images.count))
                    .anymorphText(.caption, weight: .base, color: AnymorphColor.fgTertiary)
                    .monospacedDigit()
                    .fixedSize()
            }
            if showsControls {
                controls
                    .transition(.opacity)
            }
        }
        .padding(.leading, 8)
        .padding(.trailing, 2)
        .frame(minHeight: 30)
        .background(
            RoundedRectangle(cornerRadius: AnymorphRadius.md, style: .continuous)
                .fill(hovered ? AnymorphColor.bgHover : Color.clear)
        )
        .contentShape(RoundedRectangle(cornerRadius: AnymorphRadius.md, style: .continuous))
        .onHover { hovered = $0 }
        .animation(AnymorphMotion.fast, value: hovered)
        .contextMenu { menu }
        .accessibilityElement(children: .combine)
        .accessibilityLabel(L("Queued: %@", item.previewLine))
        .accessibilityAction(named: L("Send Now")) { actions.sendNow(item) }
        .accessibilityAction(named: L("Edit__v2")) { actions.beginEdit(item) }
        .accessibilityAction(named: L("Remove")) { actions.delete(item) }
    }

    private var controls: some View {
        HStack(spacing: 0) {
            if showsReorder {
                iconButton(.arrowUp, label: L("Move Up"), disabled: !canMoveUp) { actions.move(item.id, -1) }
                iconButton(.arrowDown, label: L("Move Down"), disabled: !canMoveDown) { actions.move(item.id, 1) }
            }
            iconButton(.pencil, label: L("Edit__v2")) { actions.beginEdit(item) }
            iconButton(.cornerDownRight, label: L("Send Now")) { actions.sendNow(item) }
            iconButton(.x, label: L("Remove")) { actions.delete(item) }
        }
    }

    @ViewBuilder
    private var menu: some View {
        Button(L("Send Now")) { actions.sendNow(item) }
        Button(L("Edit__v2")) { actions.beginEdit(item) }
        if canMoveUp {
            Button(L("Move Up")) { actions.move(item.id, -1) }
        }
        if canMoveDown {
            Button(L("Move Down")) { actions.move(item.id, 1) }
        }
        Divider()
        Button(L("Remove")) { actions.delete(item) }
    }

    private func iconButton(_ kind: MorphLucideKind, label: String, disabled: Bool = false, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            MorphLucideIcon(kind, size: 13)
        }
        .anymorphButton(size: .inline, appearance: .ghost, iconOnly: true)
        .disabled(disabled)
        .help(label)
        .accessibilityLabel(label)
    }
}

/// A waiting request open for editing, in place of its row. Return saves, Esc cancels.
private struct MorphCodeQueueEditRow: View {
    let onSave: (String) -> Void
    let onCancel: () -> Void
    @State private var text: String
    @State private var focused = false

    init(initialText: String, onSave: @escaping (String) -> Void, onCancel: @escaping () -> Void) {
        self.onSave = onSave
        self.onCancel = onCancel
        _text = State(initialValue: initialText)
    }

    private func submitSave() {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        onSave(trimmed)
    }

    var body: some View {
        let canSave = text.hasNonWhitespaceContent
        HStack(alignment: .bottom, spacing: 8) {
            Image(systemName: "clock")
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(AnymorphColor.fgTertiary)
                .frame(width: 14, height: 24)
            MorphComposerTextInput(
                text: $text,
                placeholder: L("Request"),
                isFocused: $focused,
                maxLines: 6,
                minHeight: 20,
                keys: MorphComposerKeyHandlers(
                    submit: { if canSave { submitSave() } },
                    escape: { onCancel(); return true }
                )
            )
            .padding(.vertical, 3)
            .frame(maxWidth: .infinity, alignment: .leading)
            Button(L("Cancel"), action: onCancel)
                .anymorphButton(size: .inline, appearance: .ghost)
            Button(L("Save"), action: submitSave)
                .anymorphButton(size: .inline, appearance: .solid)
                .disabled(!canSave)
        }
        .padding(.leading, 8)
        .padding(.trailing, 3)
        .padding(.vertical, 3)
        .background(
            RoundedRectangle(cornerRadius: AnymorphRadius.md, style: .continuous)
                .fill(AnymorphColor.composerCard)
                .overlay(
                    RoundedRectangle(cornerRadius: AnymorphRadius.md, style: .continuous)
                        .strokeBorder(AnymorphColor.strokeBase, lineWidth: 1)
                )
        )
        .onAppear { focused = true }
    }
}
