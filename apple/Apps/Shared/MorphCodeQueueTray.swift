import MorphCore
import SwiftUI

/// What a queue row asks the workspace to do with its request.
struct MorphCodeQueueActions {
    var move: (_ itemId: String, _ by: Int) -> Void
    var beginEdit: (CodeQueuedPrompt) -> Void
    var saveEdit: (CodeQueuedPrompt) -> Void
    var cancelEdit: () -> Void
    var sendNow: (CodeQueuedPrompt) -> Void
    var delete: (CodeQueuedPrompt) -> Void
}

/// Requests waiting for the running turn, in the order they will run. The composer draws it on the shelf plate
/// tucked behind its card, one line per request, as Codex does.
struct MorphCodeQueueTray: View {
    let queue: [CodeQueuedPrompt]
    let editingItemId: String?
    @Binding var editingText: String
    /// A phone's narrow composer, where moving a request lives in the row's long-press menu.
    let compact: Bool
    let actions: MorphCodeQueueActions

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            ForEach(Array(queue.enumerated()), id: \.element.id) { index, item in
                if editingItemId == item.id {
                    MorphCodeQueueEditRow(text: $editingText, onSave: { actions.saveEdit(item) }, onCancel: actions.cancelEdit)
                } else {
                    MorphCodeQueueRow(
                        item: item,
                        canMoveUp: index > 0,
                        canMoveDown: index < queue.count - 1,
                        compact: compact,
                        actions: actions
                    )
                }
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel(L("Queued requests: %@", queue.count))
    }
}

/// One waiting request: a clock, the request on one line, its image count and the controls.
private struct MorphCodeQueueRow: View {
    let item: CodeQueuedPrompt
    let canMoveUp: Bool
    let canMoveDown: Bool
    let compact: Bool
    let actions: MorphCodeQueueActions
    @State private var hovered = false

    private var showsReorder: Bool {
        (canMoveUp || canMoveDown) && !compact
    }

    /// The Mac shows the controls on hover only; touch has no hover, so they always show there.
    private var showsControls: Bool {
        #if os(macOS)
        hovered
        #else
        true
        #endif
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
    @Binding var text: String
    let onSave: () -> Void
    let onCancel: () -> Void
    @FocusState private var focused: Bool

    private var canSave: Bool {
        !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    var body: some View {
        HStack(alignment: .bottom, spacing: 8) {
            Image(systemName: "clock")
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(AnymorphColor.fgTertiary)
                .frame(width: 14, height: 24)
            TextField(L("Request"), text: $text, axis: .vertical)
                .textFieldStyle(.plain)
                .font(AnymorphFonts.font(.callout, weight: .base))
                .foregroundStyle(AnymorphColor.fgPrimary)
                .lineLimit(1...6)
                .focused($focused)
                .onSubmit { if canSave { onSave() } }
                #if os(macOS)
                .onExitCommand(perform: onCancel)
                #endif
                .padding(.vertical, 4)
                .frame(maxWidth: .infinity, alignment: .leading)
            Button(L("Cancel"), action: onCancel)
                .anymorphButton(size: .inline, appearance: .ghost)
            Button(L("Save"), action: onSave)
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
