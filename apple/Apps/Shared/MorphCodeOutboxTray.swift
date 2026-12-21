import MorphCore
import SwiftUI

/// Sends waiting in the persistent offline outbox for one thread, drawn on the composer's shelf plate next to the
/// queue tray: a header with the count, then one line per send with its status and controls (ENG-7628).
struct MorphCodeOutboxTray: View {
    let items: [CodePendingOutboxItem]
    let onRetry: (CodePendingOutboxItem) -> Void
    let onDiscard: (CodePendingOutboxItem) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 6) {
                Image(systemName: "icloud.slash")
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(AnymorphColor.fgTertiary)
                    .frame(width: 14)
                Text(L("Offline queue"))
                    .anymorphText(.caption, weight: .emphasis, color: AnymorphColor.fgTertiary)
                Text("\(items.count)")
                    .anymorphText(.caption, weight: .base, color: AnymorphColor.fgTertiary)
                    .monospacedDigit()
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 8)
            .frame(minHeight: 24)
            ForEach(items) { item in
                MorphCodeOutboxRow(item: item, onRetry: { onRetry(item) }, onDiscard: { onDiscard(item) })
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel(L("Offline queue: %@", items.count))
    }
}

/// One unsent request: its status, the request on one line, attachment counts, the last error and controls.
private struct MorphCodeOutboxRow: View {
    let item: CodePendingOutboxItem
    let onRetry: () -> Void
    let onDiscard: () -> Void
    @State private var hovered = false

    private var statusLabel: String {
        switch item.status {
        case .queued: return L("Queued offline")
        case .sending: return L("Sending…")
        case .failed: return L("Failed")
        }
    }

    private var statusSymbol: String {
        switch item.status {
        case .queued: return "clock"
        case .sending: return "arrow.up.circle"
        case .failed: return "exclamationmark.circle"
        }
    }

    private var previewLine: String {
        let prompt = item.prompt
        var idx = prompt.startIndex
        var scanned = 0
        // Skip leading blank lines and spaces without splitting the entire prompt.
        while idx < prompt.endIndex && scanned < 200 {
            let ch = prompt[idx]
            if !ch.isWhitespace && !ch.isNewline {
                break
            }
            idx = prompt.index(after: idx)
            scanned += 1
        }
        guard idx < prompt.endIndex else {
            return String(prompt.prefix(200)).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        let lineStart = idx
        var lineChars = 0
        while idx < prompt.endIndex && lineChars < 200 {
            if prompt[idx].isNewline {
                break
            }
            idx = prompt.index(after: idx)
            lineChars += 1
        }
        return prompt[lineStart..<idx].trimmingCharacters(in: .whitespaces)
    }

    private var attachmentSummary: String? {
        var parts: [String] = []
        if !item.images.isEmpty { parts.append(L("Images (%@)", item.images.count)) }
        if !item.references.isEmpty { parts.append(L("References (%@)", item.references.count)) }
        if !item.quotes.isEmpty { parts.append(L("Quotes (%@)", item.quotes.count)) }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack(spacing: 8) {
                Image(systemName: statusSymbol)
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(AnymorphColor.fgTertiary)
                    .frame(width: 14)
                Text(previewLine)
                    .anymorphText(.callout, weight: .base, color: AnymorphColor.fgSecondary)
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .frame(maxWidth: .infinity, alignment: .leading)
                if let attachmentSummary {
                    Text(attachmentSummary)
                        .anymorphText(.caption, weight: .base, color: AnymorphColor.fgTertiary)
                        .monospacedDigit()
                        .lineLimit(1)
                        .fixedSize()
                }
                Text(statusLabel)
                    .anymorphText(.caption, weight: .emphasis, color: AnymorphColor.fgTertiary)
                    .lineLimit(1)
                    .fixedSize()
                controls
            }
            if item.status == .failed, let lastError = item.lastError, !lastError.isEmpty {
                Text(lastError)
                    .anymorphText(.caption, weight: .base, color: AnymorphColor.fgTertiary)
                    .lineLimit(2)
                    .padding(.leading, 22)
            }
        }
        .padding(.leading, 8)
        .padding(.trailing, 2)
        .padding(.vertical, 2)
        .frame(minHeight: 30)
        .background(
            RoundedRectangle(cornerRadius: AnymorphRadius.md, style: .continuous)
                .fill(hovered ? AnymorphColor.bgHover : Color.clear)
        )
        .contentShape(RoundedRectangle(cornerRadius: AnymorphRadius.md, style: .continuous))
        #if os(macOS)
        .onHover { hovered = $0 }
        #endif
        .animation(AnymorphMotion.fast, value: hovered)
        .accessibilityElement(children: .combine)
        .accessibilityLabel("\(statusLabel): \(previewLine)")
        .accessibilityAction(named: L("Retry")) {
            guard item.status != .sending else { return }
            onRetry()
        }
        .accessibilityAction(named: L("Discard")) {
            guard item.status != .sending else { return }
            onDiscard()
        }
    }

    private var controls: some View {
        HStack(spacing: 0) {
            Button(action: onRetry) {
                Image(systemName: "arrow.clockwise")
                    .font(.system(size: 12, weight: .medium))
            }
            .anymorphButton(size: .inline, appearance: .ghost, iconOnly: true)
            .disabled(item.status == .sending)
            .help(L("Retry"))
            .accessibilityLabel(L("Retry"))
            Button(action: onDiscard) {
                MorphLucideIcon(.x, size: 13)
            }
            .anymorphButton(size: .inline, appearance: .ghost, iconOnly: true)
            .disabled(item.status == .sending)
            .help(L("Discard"))
            .accessibilityLabel(L("Discard"))
        }
    }
}
