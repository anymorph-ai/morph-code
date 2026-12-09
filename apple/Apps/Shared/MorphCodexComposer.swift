import SwiftUI
import MorphCore
#if os(macOS)
import AppKit
#else
import UIKit
#endif

/// Puts text on the system clipboard on either platform.
enum MorphClipboard {
    static func copy(_ text: String) {
        #if os(macOS)
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
        #else
        UIPasteboard.general.string = text
        #endif
    }
}

// MARK: - Codex-style composer shared by Morph Assistant and Morph Code
//
// A recessed context shelf tucked behind the top edge of a rounded card. The card holds the attached images, the
// text field and one borderless action bar: + and the mode on the left, model controls and the round send button on
// the right. Controls carry no pill backgrounds; a soft plate appears only on hover.
// When the controls are wider than the composer, as on a phone, the shelf and the action bar scroll sideways
// instead of widening the screen, and the send button stays in place.
// A caller can leave the shelf out, as Morph Code does once a conversation has started.
// On a Mac the field is `MorphComposerTextInput`, which takes images from a paste or a drop; on iPhone and iPad it is
// a SwiftUI text field.

/// One quick prompt shown as a single quiet line above the composer in an empty conversation.
public struct MorphComposerSuggestion {
    public let systemImage: String
    public let text: String
    public let action: () -> Void

    public init(systemImage: String = "sparkle", text: String, action: @escaping () -> Void) {
        self.systemImage = systemImage
        self.text = text
        self.action = action
    }
}

/// A second way to send what the composer holds, such as queueing a request instead of adding it to the running
/// turn: the Tab key, or the send button's menu.
public struct MorphComposerAlternateSend {
    public let title: String
    public let action: () -> Void

    public init(title: String, action: @escaping () -> Void) {
        self.title = title
        self.action = action
    }
}

/// Live voice dictation state passed to `MorphCodexComposer` for the Codex-style recording bar.
public struct MorphComposerDictation {
    public enum Phase: Equatable, Sendable {
        case idle
        case connecting
        case recording
        case finalizing
    }

    public let phase: Phase
    public let audioLevels: [Double]
    public let elapsedSeconds: Int
    public let onStart: () -> Void
    public let onConfirm: () -> Void
    public let onCancel: () -> Void

    public var isActive: Bool { phase != .idle }

    public init(
        phase: Phase,
        audioLevels: [Double] = [],
        elapsedSeconds: Int = 0,
        onStart: @escaping () -> Void,
        onConfirm: @escaping () -> Void,
        onCancel: @escaping () -> Void
    ) {
        self.phase = phase
        self.audioLevels = audioLevels
        self.elapsedSeconds = elapsedSeconds
        self.onStart = onStart
        self.onConfirm = onConfirm
        self.onCancel = onCancel
    }
}

public struct MorphCodexComposer<Shelf: View, Leading: View, Trailing: View>: View {
    public let placeholder: String
    @Binding public var text: String
    public let isBusy: Bool
    public let hasAttachments: Bool
    /// Holds the send button back, as while attached images are still being read.
    private let isSendBlocked: Bool
    /// Whether the field has the keyboard. Setting it to true puts the caret in the field.
    @Binding private var isFocused: Bool
    public let onSubmit: () -> Void
    private let suggestion: MorphComposerSuggestion?
    /// Whether a request can be sent while busy, into the running work.
    private let sendsWhileBusy: Bool
    /// Stops the running work: the send button while the composer is empty, and Esc.
    private let onStop: (() -> Void)?
    private let alternateSend: MorphComposerAlternateSend?
    /// Cycles access/plan mode on Shift+Tab.
    private let onCycleMode: (() -> Void)?
    /// Moves highlighted popover item up (-1) or down (+1). Return true if consumed.
    private let onMoveSelection: ((Int) -> Bool)?
    /// Accepts the currently highlighted popover item on Return/Tab. Return true if consumed.
    private let onAcceptSelection: (() -> Bool)?
    /// Closes an open popover on Escape before stopping a running turn. Return true if consumed.
    private let onDismissPopover: (() -> Bool)?
    /// The images waiting to go with the request, drawn inside the card above the text.
    private let attachmentTray: AnyView?
    /// Takes images pasted or dropped on the field. Without it a paste or drop inserts text only.
    private let imageIntake: MorphComposerImageIntake?
    /// A drag carrying images is over the composer or the conversation it belongs to.
    private let isDropTargeted: Bool
    /// What the veil over the card says during that drag.
    private let dropLabel: String
    /// Whether the shelf shows above the card.
    private let showsShelf: Bool
    /// Requests waiting for the running work, drawn on the shelf plate in place of the shelf.
    private let queueTray: AnyView?
    /// Steps through sent requests: ↑ (-1) for an older one, ↓ (+1) back toward the draft. The field calls it only
    /// with the caret on its first line (↑) or last line (↓). Return true if consumed.
    private let onHistory: ((Int) -> Bool)?
    /// Live voice dictation controls. Without it the composer shows no mic button.
    private let dictation: MorphComposerDictation?
    private let shelf: Shelf
    private let leading: Leading
    private let trailing: Trailing

    static var cardRadius: CGFloat { 20 }
    static var shelfRadius: CGFloat { 14 }
    /// How far the card covers the shelf's bottom edge.
    static var shelfTuck: CGFloat { 14 }

    init(
        placeholder: String,
        text: Binding<String>,
        isBusy: Bool,
        hasAttachments: Bool = false,
        isSendBlocked: Bool = false,
        focused: Binding<Bool>,
        suggestion: MorphComposerSuggestion? = nil,
        sendsWhileBusy: Bool = false,
        onStop: (() -> Void)? = nil,
        alternateSend: MorphComposerAlternateSend? = nil,
        onCycleMode: (() -> Void)? = nil,
        onMoveSelection: ((Int) -> Bool)? = nil,
        onAcceptSelection: (() -> Bool)? = nil,
        onDismissPopover: (() -> Bool)? = nil,
        attachmentTray: AnyView? = nil,
        imageIntake: MorphComposerImageIntake? = nil,
        isDropTargeted: Bool = false,
        dropLabel: String = L("Drop images to attach"),
        showsShelf: Bool = true,
        queueTray: AnyView? = nil,
        onHistory: ((Int) -> Bool)? = nil,
        dictation: MorphComposerDictation? = nil,
        onSubmit: @escaping () -> Void,
        @ViewBuilder shelf: () -> Shelf,
        @ViewBuilder leading: () -> Leading,
        @ViewBuilder trailing: () -> Trailing
    ) {
        self.placeholder = placeholder
        self._text = text
        self.isBusy = isBusy
        self.hasAttachments = hasAttachments
        self.isSendBlocked = isSendBlocked
        self._isFocused = focused
        self.suggestion = suggestion
        self.sendsWhileBusy = sendsWhileBusy
        self.onStop = onStop
        self.alternateSend = alternateSend
        self.onCycleMode = onCycleMode
        self.onMoveSelection = onMoveSelection
        self.onAcceptSelection = onAcceptSelection
        self.onDismissPopover = onDismissPopover
        self.attachmentTray = attachmentTray
        self.imageIntake = imageIntake
        self.isDropTargeted = isDropTargeted
        self.dropLabel = dropLabel
        self.showsShelf = showsShelf
        self.queueTray = queueTray
        self.onHistory = onHistory
        self.dictation = dictation
        self.onSubmit = onSubmit
        self.shelf = shelf()
        self.leading = leading()
        self.trailing = trailing()
    }

    private var isDictating: Bool {
        dictation?.isActive == true
    }

    private var activePlaceholder: String {
        switch dictation?.phase {
        case .connecting: return L("Connecting to voice dictation...")
        case .recording: return L("Listening...")
        case .finalizing: return L("Finalizing transcript...")
        case .idle, nil: return placeholder
        }
    }

    private var hasContent: Bool {
        !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || hasAttachments
    }

    private var canSend: Bool {
        (sendsWhileBusy || !isBusy) && hasContent && !isSendBlocked
    }

    /// While busy with nothing to send, the send button stops the work, as in Codex.
    private var showsStop: Bool {
        isBusy && onStop != nil && !hasContent
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            if let suggestion {
                suggestionRow(suggestion)
                    .transition(.opacity.combined(with: .move(edge: .bottom)))
            }
            VStack(spacing: 0) {
                if let queueTray {
                    shelfPlate {
                        queueTray
                            .padding(.horizontal, 4)
                            .padding(.top, 4)
                    }
                    .transition(.opacity.combined(with: .move(edge: .bottom)))
                } else if showsShelf {
                    shelfRow
                        .transition(.opacity.combined(with: .move(edge: .bottom)))
                }
                card
                    .padding(.top, hasShelfPlate ? -Self.shelfTuck : 0)
            }
        }
        .animation(AnymorphMotion.submit, value: showsShelf)
        .animation(AnymorphMotion.submit, value: queueTray == nil)
        .animation(AnymorphMotion.submit, value: suggestion != nil)
    }

    // MARK: Suggestion

    private func suggestionRow(_ suggestion: MorphComposerSuggestion) -> some View {
        Button(action: suggestion.action) {
            HStack(spacing: 7) {
                Image(systemName: suggestion.systemImage)
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(AnymorphColor.fgTertiary)
                Text(suggestion.text)
                    .anymorphText(.callout, weight: .base, color: AnymorphColor.fgSecondary)
                    .lineLimit(1)
            }
            .padding(.horizontal, 8)
            .frame(height: 28)
            .modifier(MorphComposerHoverPlate(cornerRadius: AnymorphRadius.md))
        }
        .buttonStyle(.morphPlain)
        .padding(.leading, 12)
        .accessibilityHint(L("Fills the input field"))
    }

    // MARK: Shelf

    private var hasShelfPlate: Bool {
        queueTray != nil || showsShelf
    }

    private var shelfRow: some View {
        shelfPlate {
            MorphComposerControlRow(spacing: 4) {
                shelf
            }
            .frame(height: 30)
            .padding(.horizontal, 8)
            .padding(.top, 4)
        }
    }

    /// The plate tucked behind the card's top edge, narrower than the card. It holds the shelf or the queue.
    private func shelfPlate<Content: View>(@ViewBuilder _ content: () -> Content) -> some View {
        let shape = UnevenRoundedRectangle(
            topLeadingRadius: Self.shelfRadius,
            bottomLeadingRadius: 0,
            bottomTrailingRadius: 0,
            topTrailingRadius: Self.shelfRadius,
            style: .continuous
        )
        return content()
            .padding(.bottom, Self.shelfTuck + 2)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(shape.fill(AnymorphColor.composerShelf))
            .overlay(shape.strokeBorder(AnymorphColor.strokeLight, lineWidth: 1))
            .padding(.horizontal, 14)
    }

    // MARK: Card

    private var card: some View {
        let shape = RoundedRectangle(cornerRadius: Self.cardRadius, style: .continuous)
        return VStack(alignment: .leading, spacing: 0) {
            if let attachmentTray {
                attachmentTray
                    .padding(.horizontal, 12)
                    .padding(.top, 12)
                    .transition(.opacity.combined(with: .move(edge: .top)))
            }

            field
                .frame(minHeight: 26, alignment: .topLeading)
                .padding(.horizontal, 16)
                .padding(.top, attachmentTray == nil ? 14 : 10)
                .padding(.bottom, 10)

            if let dictation, dictation.isActive {
                MorphDictationControlBar(dictation: dictation)
                    .frame(height: 30)
                    .padding(.horizontal, 10)
                    .padding(.bottom, 10)
                    .transition(.opacity)
            } else {
                HStack(spacing: 0) {
                    MorphComposerControlRow(spacing: 1) {
                        leading
                        Spacer(minLength: 2)
                        trailing
                    }
                    .frame(height: 30)
                    if dictation != nil {
                        dictationButton
                            .padding(.leading, 10)
                    }
                    sendButton
                        .padding(.leading, dictation == nil ? 10 : 4)
                }
                .padding(.horizontal, 8)
                .padding(.bottom, 10)
                .transition(.opacity)
            }
        }
        .background(shape.fill(AnymorphColor.composerCard))
        .overlay(shape.strokeBorder((isFocused || isDictating) ? AnymorphColor.strokeStrongHairline : AnymorphColor.strokeBase, lineWidth: 1))
        .overlay {
            if isDropTargeted {
                MorphComposerDropOverlay(cornerRadius: Self.cardRadius, label: dropLabel)
                    .transition(.opacity)
            }
        }
        .shadow(color: AnymorphColor.composerShadow, radius: 14, x: 0, y: 4)
        .animation(AnymorphMotion.fast, value: isFocused)
        .animation(AnymorphMotion.fast, value: isDictating)
        .animation(AnymorphMotion.fast, value: isDropTargeted)
        .animation(AnymorphMotion.base, value: attachmentTray == nil)
    }

    /// The keys the field hands to the composer: Return sends (or finishes live dictation), and the popover, mode and stop keys.
    private var keyHandlers: MorphComposerKeyHandlers {
        MorphComposerKeyHandlers(
            submit: {
                if let dictation, dictation.isActive {
                    dictation.onConfirm()
                    return
                }
                if canSend { onSubmit() }
            },
            alternateSubmit: {
                guard canSend else { return }
                if isBusy, let alternateSend {
                    alternateSend.action()
                } else {
                    onSubmit()
                }
            },
            moveSelection: onMoveSelection,
            acceptSelection: onAcceptSelection,
            escape: {
                if let dictation, dictation.isActive {
                    dictation.onCancel()
                    return true
                }
                if onDismissPopover?() == true { return true }
                guard isBusy, let onStop else { return false }
                onStop()
                return true
            },
            tab: {
                if onAcceptSelection?() == true { return true }
                guard isBusy, canSend, let alternateSend else { return false }
                alternateSend.action()
                return true
            },
            backtab: {
                guard let onCycleMode else { return false }
                onCycleMode()
                return true
            },
            history: onHistory
        )
    }

    /// The mic beside the send button: a quiet monochrome glyph at rest.
    private var dictationButton: some View {
        Button {
            dictation?.onStart()
        } label: {
            Image(systemName: "mic")
                .font(.system(size: 15, weight: .regular))
                .foregroundStyle(AnymorphColor.fgSecondary)
                .frame(width: 28, height: 28)
                .modifier(MorphComposerHoverPlate(cornerRadius: AnymorphRadius.xxl))
        }
        .buttonStyle(.morphPlain)
        .accessibilityLabel(L("Voice Input"))
        .help(L("Live Voice Input"))
    }

    #if os(macOS)
    private var field: some View {
        MorphComposerTextInput(
            text: $text,
            placeholder: activePlaceholder,
            isFocused: $isFocused,
            keys: keyHandlers,
            images: imageIntake
        )
    }
    #else
    private var field: some View {
        MorphComposerPhoneField(
            placeholder: activePlaceholder,
            text: $text,
            isFocused: $isFocused,
            keys: keyHandlers,
            images: imageIntake
        )
    }
    #endif

    @ViewBuilder
    private var sendButton: some View {
        if isBusy, let onStop {
            HStack(spacing: 6) {
                if hasContent {
                    submitArrowButton
                }
                Button(action: onStop) {
                    RoundedRectangle(cornerRadius: AnymorphRadius.xxs, style: .continuous)
                        .fill(AnymorphColor.fgInverse)
                        .frame(width: 10, height: 10)
                        .frame(width: 30, height: 30)
                        .background(Circle().fill(AnymorphColor.bgInverse))
                        .contentShape(Circle())
                }
                .buttonStyle(MorphComposerPrimaryCircleButtonStyle())
                .accessibilityLabel(L("Stop"))
                .help(L("Stop · Esc"))
            }
        } else {
            submitArrowButton
        }
    }

    private var submitArrowButton: some View {
        Button(action: onSubmit) {
            Image(systemName: "arrow.up")
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(canSend ? AnymorphColor.fgInverse : AnymorphColor.fgQuaternary)
                .frame(width: 30, height: 30)
                .background(Circle().fill(canSend ? AnymorphColor.bgInverse : AnymorphColor.bgDisabled))
                .contentShape(Circle())
        }
        .buttonStyle(MorphComposerPrimaryCircleButtonStyle())
        .disabled(!canSend)
        .accessibilityLabel(L("Send"))
        .help(sendHelp)
        .contextMenu {
            if isBusy, canSend, let alternateSend {
                Button(alternateSend.title, action: alternateSend.action)
            }
        }
        .animation(AnymorphMotion.fast, value: canSend)
    }

    /// While busy, the send button's tooltip names the other way to send, which ⌘Return and Tab pick.
    private var sendHelp: String {
        guard isBusy, let alternateSend else { return L("Send") }
        return L("Send · ⌘↩ %@", alternateSend.title)
    }
}

// MARK: - Composer field keys

/// What the composer does with the keys a text field would handle by itself. A handler returns true if it used the key.
struct MorphComposerKeyHandlers {
    /// Return without a modifier.
    var submit: () -> Void
    /// ⌘Return: while a turn runs, sends the other way than Return (the queue when Return steers).
    var alternateSubmit: (() -> Void)? = nil
    /// ↑ (-1) and ↓ (+1) while a popover is open.
    var moveSelection: ((Int) -> Bool)?
    /// Return or Tab on the popover's highlighted row.
    var acceptSelection: (() -> Bool)?
    /// Esc.
    var escape: (() -> Bool)?
    /// Tab.
    var tab: (() -> Bool)?
    /// ⇧Tab.
    var backtab: (() -> Bool)?
    /// ↑ (-1) with the caret on the first line and ↓ (+1) with it on the last, while no popover takes the arrows:
    /// steps through the requests sent before.
    var history: ((Int) -> Bool)? = nil
}

/// How much a composer control shows. A control row tries its controls at each density in turn and keeps the first at
/// which they all fit, so a model name or a mode never runs off a narrow composer.
enum MorphComposerDensity: Comparable {
    /// Glyph, title, detail and chevron.
    case full
    /// Short forms: an effort's short name, a branch without its label.
    case short
    /// Short forms, and the controls whose state an icon shows show only the icon.
    case symbols
    /// No details, and a title gives way before the row overflows.
    case minimal
}

extension EnvironmentValues {
    @Entry var morphComposerDensity: MorphComposerDensity = .full
}

/// Composer controls in one row, at the first `MorphComposerDensity` at which they all fit.
private struct MorphComposerControlRow<Content: View>: View {
    let spacing: CGFloat
    let content: Content

    init(spacing: CGFloat, @ViewBuilder content: () -> Content) {
        self.spacing = spacing
        self.content = content()
    }

    var body: some View {
        // The row takes the width its container gives it, and `ViewThatFits` sees only that width. Containers size
        // the composer at other widths first, and `ViewThatFits` builds the candidates it measures again for each one,
        // many times a second while an answer streams above. An overlay is laid out at its base view's final size.
        Color.clear
            .overlay(alignment: .leading) {
                ViewThatFits(in: .horizontal) {
                    row(.full)
                    row(.short)
                    row(.symbols)
                    row(.minimal)
                }
            }
    }

    private func row(_ density: MorphComposerDensity) -> some View {
        HStack(spacing: spacing) {
            content
        }
        .environment(\.morphComposerDensity, density)
    }
}

/// Codex-style monochrome recording bar anchored to the composer foot while realtime dictation runs.
/// Keeps the text field live above so transcribed words stream directly into view while the bottom bar shows
/// status/elapsed time, a scrolling live waveform, and clean cancel (×) / confirm (✓) circle actions.
private struct MorphDictationControlBar: View {
    let dictation: MorphComposerDictation

    var body: some View {
        HStack(spacing: 10) {
            statusCluster
                .fixedSize()

            MorphDictationWaveform(
                levels: dictation.audioLevels,
                isRecording: dictation.phase == .recording
            )
            .frame(maxWidth: .infinity)
            .frame(height: 22)

            HStack(spacing: 6) {
                Button(action: dictation.onCancel) {
                    Image(systemName: "xmark")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(AnymorphColor.fgSecondary)
                        .frame(width: 30, height: 30)
                        .background(Circle().fill(AnymorphColor.bgSelected))
                        .contentShape(Circle())
                }
                .buttonStyle(MorphComposerPrimaryCircleButtonStyle())
                .accessibilityLabel(L("Cancel Dictation"))
                .help(L("Cancel · Esc"))

                Button(action: dictation.onConfirm) {
                    Group {
                        if dictation.phase == .finalizing {
                            MorphRunningDots(dotSize: 2.0, spacing: 1.8, color: AnymorphColor.fgInverse)
                        } else {
                            Image(systemName: "checkmark")
                                .font(.system(size: 12, weight: .semibold))
                                .foregroundStyle(AnymorphColor.fgInverse)
                        }
                    }
                    .frame(width: 30, height: 30)
                    .background(Circle().fill(AnymorphColor.bgInverse))
                    .contentShape(Circle())
                }
                .buttonStyle(MorphComposerPrimaryCircleButtonStyle())
                .disabled(dictation.phase == .connecting)
                .opacity(dictation.phase == .connecting ? 0.45 : 1.0)
                .accessibilityLabel(L("Finish Dictation"))
                .help(dictation.phase == .finalizing ? L("Finalizing transcript") : L("Done · Return"))
            }
        }
    }

    @ViewBuilder
    private var statusCluster: some View {
        switch dictation.phase {
        case .recording:
            HStack(spacing: 6) {
                MorphDictationLiveDot()
                Text(formattedElapsed(dictation.elapsedSeconds))
                    .font(AnymorphFonts.font(.footnote, weight: .emphasis))
                    .monospacedDigit()
                    .foregroundStyle(AnymorphColor.fgSecondary)
                    .frame(minWidth: 32, alignment: .leading)
            }
            .padding(.leading, 4)
        case .connecting:
            HStack(spacing: 6) {
                MorphRunningDots(dotSize: 2.0, spacing: 1.8)
                Text(L("Connecting"))
                    .anymorphText(.footnote, weight: .emphasis, color: AnymorphColor.fgTertiary)
            }
            .padding(.leading, 4)
        case .finalizing:
            HStack(spacing: 6) {
                MorphRunningDots(dotSize: 2.0, spacing: 1.8)
                Text(L("Finalizing"))
                    .anymorphText(.footnote, weight: .emphasis, color: AnymorphColor.fgTertiary)
            }
            .padding(.leading, 4)
        case .idle:
            EmptyView()
        }
    }

    private func formattedElapsed(_ totalSeconds: Int) -> String {
        let clamped = max(0, totalSeconds)
        let minutes = clamped / 60
        let seconds = clamped % 60
        return String(format: "%d:%02d", minutes, seconds)
    }
}

/// Quiet monochrome breathing dot signaling an open microphone. Holds still under Reduce Motion.
private struct MorphDictationLiveDot: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var dimmed = false

    var body: some View {
        Circle()
            .fill(AnymorphColor.fgPrimary)
            .frame(width: 6, height: 6)
            .opacity(reduceMotion ? 0.9 : (dimmed ? 0.3 : 0.95))
            .onAppear {
                guard !reduceMotion else { return }
                withAnimation(.easeInOut(duration: 0.85).repeatForever(autoreverses: true)) {
                    dimmed = true
                }
            }
            .accessibilityHidden(true)
    }
}

/// Scrolling Codex-style monochrome vertical bar waveform driven by live microphone RMS samples.
private struct MorphDictationWaveform: View {
    let levels: [Double]
    let isRecording: Bool

    var body: some View {
        Canvas { context, size in
            guard size.width > 8, size.height > 4 else { return }
            let barWidth: CGFloat = 2
            let gap: CGFloat = 3
            let step = barWidth + gap
            let count = max(4, Int((size.width + gap) / step))
            let totalWidth = CGFloat(count) * step - gap
            let startX = (size.width - totalWidth) / 2
            let centerY = size.height / 2
            let minBarHeight: CGFloat = 2.5
            let maxBarHeight = max(minBarHeight, size.height - 2)

            for i in 0..<count {
                // Right-align the latest microphone samples so sound enters from the right and glides left.
                let sampleIndex = levels.count - count + i
                let rawLevel: Double = (isRecording && sampleIndex >= 0 && sampleIndex < levels.count)
                    ? levels[sampleIndex]
                    : 0
                let clamped = min(1.0, max(0.0, rawLevel))
                let shaped = pow(clamped, 0.85)
                let height = minBarHeight + CGFloat(shaped) * (maxBarHeight - minBarHeight)
                let x = startX + CGFloat(i) * step
                let rect = CGRect(x: x, y: centerY - height / 2, width: barWidth, height: height)
                let path = Path(roundedRect: rect, cornerRadius: barWidth / 2)

                let color: Color = shaped > 0.04
                    ? AnymorphColor.fgPrimary.opacity(0.38 + 0.56 * shaped)
                    : AnymorphColor.fgQuaternary.opacity(0.75)
                context.fill(path, with: .color(color))
            }
        }
        .mask {
            LinearGradient(
                stops: [
                    .init(color: .clear, location: 0.0),
                    .init(color: .black, location: 0.06),
                    .init(color: .black, location: 0.94),
                    .init(color: .clear, location: 1.0),
                ],
                startPoint: .leading,
                endPoint: .trailing
            )
        }
        .accessibilityHidden(true)
    }
}

#if os(iOS)
/// The composer's field on iPhone and iPad: a lightweight `UITextView` wrapper that disables smart dashes/quotes
/// (so `--flag` never corrupts to `—flag`), supports pasting images from `UIPasteboard`, and grows cleanly up to 8 lines.
struct MorphComposerPhoneField: View {
    let placeholder: String
    @Binding var text: String
    @Binding var isFocused: Bool
    let keys: MorphComposerKeyHandlers
    var images: MorphComposerImageIntake? = nil

    var body: some View {
        ZStack(alignment: .topLeading) {
            if text.isEmpty {
                Text(placeholder)
                    .font(AnymorphFonts.font(.reading, weight: .base))
                    .foregroundStyle(AnymorphColor.fgQuaternary)
                    .padding(.top, 2)
                    .allowsHitTesting(false)
            }
            MorphComposerUITextView(
                text: $text,
                isFocused: $isFocused,
                keys: keys,
                images: images
            )
        }
    }
}

private struct MorphComposerUITextView: UIViewRepresentable {
    @Binding var text: String
    @Binding var isFocused: Bool
    let keys: MorphComposerKeyHandlers
    let images: MorphComposerImageIntake?

    /// One line, and the eight lines the field grows to before it scrolls.
    private static let minHeight: CGFloat = 24
    private static let maxHeight: CGFloat = 176

    func makeCoordinator() -> Coordinator {
        Coordinator(self)
    }

    func makeUIView(context: Context) -> ComposerInputTextView {
        let tv = ComposerInputTextView()
        tv.backgroundColor = .clear
        tv.isScrollEnabled = false
        tv.textContainerInset = UIEdgeInsets(top: 2, left: 0, bottom: 2, right: 0)
        tv.textContainer.lineFragmentPadding = 0
        tv.font = .systemFont(ofSize: 16, weight: .regular)
        tv.textColor = UIColor(AnymorphColor.fgPrimary)
        tv.tintColor = UIColor(AnymorphColor.fgPrimary)
        tv.smartDashesType = .no
        tv.smartQuotesType = .no
        tv.autocorrectionType = .no
        tv.autocapitalizationType = .none
        tv.spellCheckingType = .no
        tv.returnKeyType = .default
        tv.delegate = context.coordinator
        tv.keys = keys
        tv.onPasteImages = { picked in
            images?.attach(picked)
        }
        tv.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        tv.text = text
        return tv
    }

    func updateUIView(_ uiView: ComposerInputTextView, context: Context) {
        context.coordinator.parent = self
        uiView.keys = keys
        uiView.onPasteImages = { picked in
            images?.attach(picked)
        }
        if uiView.text != text {
            uiView.text = text
        }
        // The field took or gave up the keyboard itself and `isFocused` has yet to read it. An update in between
        // still carries the old value, and acting on it would take back a keyboard the member just put away.
        if context.coordinator.focusOnItsWay == isFocused {
            context.coordinator.focusOnItsWay = nil
        }
        guard context.coordinator.focusOnItsWay == nil else { return }
        if isFocused && !uiView.isFirstResponder {
            DispatchQueue.main.async {
                uiView.becomeFirstResponder()
            }
        } else if !isFocused && uiView.isFirstResponder {
            DispatchQueue.main.async {
                uiView.resignFirstResponder()
            }
        }
    }

    /// Sizes the field to its text within the layout pass that draws the text. Measuring afterwards and resizing on
    /// the next turn of the run loop showed every new line for a frame inside the old height, lower than where it
    /// settles.
    func sizeThatFits(_ proposal: ProposedViewSize, uiView: ComposerInputTextView, context: Context) -> CGSize? {
        let width = proposal.width ?? uiView.bounds.width
        guard width > 0 else { return nil }
        let fitting = uiView.sizeThatFits(CGSize(width: width, height: .greatestFiniteMagnitude)).height
        let scrolls = fitting > Self.maxHeight
        if uiView.isScrollEnabled != scrolls {
            uiView.isScrollEnabled = scrolls
        }
        return CGSize(width: width, height: min(Self.maxHeight, max(Self.minHeight, ceil(fitting))))
    }

    final class Coordinator: NSObject, UITextViewDelegate {
        var parent: MorphComposerUITextView
        /// What the field told `isFocused` when it took or gave up the keyboard itself, until an update reads it.
        var focusOnItsWay: Bool?

        init(_ parent: MorphComposerUITextView) {
            self.parent = parent
        }

        func textViewDidChange(_ textView: UITextView) {
            parent.text = textView.text ?? ""
        }

        func textViewDidBeginEditing(_ textView: UITextView) {
            if !parent.isFocused {
                focusOnItsWay = true
                DispatchQueue.main.async { self.parent.isFocused = true }
            }
        }

        func textViewDidEndEditing(_ textView: UITextView) {
            if parent.isFocused {
                focusOnItsWay = false
                DispatchQueue.main.async { self.parent.isFocused = false }
            }
        }
    }
}

private final class ComposerInputTextView: UITextView {
    var keys: MorphComposerKeyHandlers?
    var onPasteImages: (([MorphPickedImage]) -> Void)?

    override func pressesBegan(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
        if markedTextRange == nil, let keys, let key = presses.first?.key {
            let modifiers = key.modifierFlags.intersection([.shift, .control, .alternate, .command])
            switch key.keyCode {
            case .keyboardReturnOrEnter, .keypadEnter:
                if modifiers.isEmpty {
                    if keys.acceptSelection?() == true { return }
                    keys.submit()
                    return
                }
                if modifiers == .command, let alternateSubmit = keys.alternateSubmit {
                    alternateSubmit()
                    return
                }
            case .keyboardTab:
                if modifiers == .shift {
                    if keys.backtab?() == true { return }
                } else if modifiers.isEmpty {
                    if keys.acceptSelection?() == true { return }
                    if keys.tab?() == true { return }
                }
            case .keyboardEscape:
                if modifiers.isEmpty, keys.escape?() == true {
                    return
                }
            case .keyboardUpArrow:
                if modifiers.isEmpty {
                    if keys.moveSelection?(-1) == true { return }
                    if isCaretOnFirstLine, keys.history?(-1) == true { return }
                }
            case .keyboardDownArrow:
                if modifiers.isEmpty {
                    if keys.moveSelection?(1) == true { return }
                    if isCaretOnLastLine, keys.history?(1) == true { return }
                }
            default:
                break
            }
        }
        super.pressesBegan(presses, with: event)
    }

    private var isCaretOnFirstLine: Bool {
        let loc = selectedRange.location
        guard loc != NSNotFound else { return true }
        let ns = (text ?? "") as NSString
        let prefix = ns.substring(to: min(loc, ns.length))
        return !prefix.contains("\n")
    }

    private var isCaretOnLastLine: Bool {
        let end = selectedRange.location + selectedRange.length
        guard selectedRange.location != NSNotFound else { return true }
        let ns = (text ?? "") as NSString
        guard end < ns.length else { return true }
        let suffix = ns.substring(from: end)
        return !suffix.contains("\n")
    }

    override func canPerformAction(_ action: Selector, withSender sender: Any?) -> Bool {
        if action == #selector(UIResponderStandardEditActions.paste(_:)),
           let images = UIPasteboard.general.images, !images.isEmpty {
            return true
        }
        return super.canPerformAction(action, withSender: sender)
    }

    override func paste(_ sender: Any?) {
        if let images = UIPasteboard.general.images, !images.isEmpty, let onPasteImages {
            let picked = images.compactMap { $0.pngData() }.map { MorphPickedImage.data($0, name: nil) }
            if !picked.isEmpty {
                onPasteImages(picked)
                return
            }
        }
        super.paste(sender)
    }
}
#endif

// MARK: - Borderless composer controls

/// A soft plate behind a borderless composer control, shown on hover and while the control's dropdown is open.
struct MorphComposerHoverPlate: ViewModifier {
    var cornerRadius: CGFloat = 8
    @State private var hovered = false
    @Environment(\.morphDropdownIsOpen) private var isOpen

    func body(content: Content) -> some View {
        content
            .background(
                RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                    .fill(hovered || isOpen ? AnymorphColor.bgHover : Color.clear)
            )
            .contentShape(RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
            .onHover { hovered = $0 }
            .animation(AnymorphMotion.fast, value: hovered)
            .animation(AnymorphMotion.fast, value: isOpen)
    }
}

/// Tactile hover/press and pointer-cursor styling for the composer's round Send and Stop buttons.
private struct MorphComposerPrimaryCircleButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        CircleAction(configuration: configuration)
    }

    private struct CircleAction: View {
        let configuration: Configuration
        @State private var hovered = false
        @Environment(\.isEnabled) private var isEnabled

        var body: some View {
            configuration.label
                .opacity(isEnabled ? (configuration.isPressed ? 0.82 : (hovered ? 0.9 : 1.0)) : 1.0)
                .scaleEffect(isEnabled && configuration.isPressed ? 0.94 : 1.0)
                .animation(AnymorphMotion.instant, value: configuration.isPressed)
                .animation(AnymorphMotion.fast, value: hovered)
                .onHover { hovered = $0 }
                .morphPointerCursor()
        }
    }
}

/// The icon in front of a composer control: a brand logo or an SF Symbol.
enum MorphComposerGlyph {
    case symbol(String)
    case brand(MorphBrand)
    case none
}

/// Label of a borderless composer or shelf control: glyph, title, optional quieter detail and a small chevron. In a
/// crowded row it takes its short forms: `shortTitle` and `shortDetail` from `.short`, no detail at `.minimal`, and
/// `collapsedSymbol` alone once the row is as crowded as `collapsesAt`.
struct MorphComposerControlLabel: View {
    let glyph: MorphComposerGlyph
    let title: String
    var detail: String? = nil
    var shortTitle: String? = nil
    var shortDetail: String? = nil
    var collapsedSymbol: String? = nil
    var collapsesAt: MorphComposerDensity = .symbols
    var tint: Color = AnymorphColor.fgSecondary
    var titleWeight: AnymorphFontWeight = .emphasis
    var scale: AnymorphTypeScale = .footnote
    var monospaced: Bool = false
    var showsChevron: Bool = true
    @Environment(\.morphComposerDensity) private var density

    var body: some View {
        HStack(spacing: 4) {
            if let collapsedSymbol, density >= collapsesAt {
                Image(systemName: collapsedSymbol)
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(tint)
            } else {
                switch glyph {
                case .symbol(let name):
                    Image(systemName: name)
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(tint)
                case .brand(let brand):
                    MorphBrandMark(brand, size: 12, color: tint)
                case .none:
                    EmptyView()
                }
                Text(density == .full ? title : (shortTitle ?? title))
                    .anymorphText(scale, weight: titleWeight, color: tint, monospaced: monospaced)
                    .lineLimit(1)
                if let shownDetail, !shownDetail.isEmpty {
                    Text(shownDetail)
                        .anymorphText(scale, weight: .base, color: AnymorphColor.fgTertiary)
                        .lineLimit(1)
                }
            }
            if showsChevron {
                Image(systemName: "chevron.down")
                    .font(.system(size: 7, weight: .bold))
                    .foregroundStyle(AnymorphColor.fgQuaternary)
            }
        }
        .padding(.horizontal, 7)
        .frame(height: 28)
        // At the minimal density the title may truncate rather than push the row past its edge.
        .fixedSize(horizontal: density != .minimal, vertical: true)
        .modifier(MorphComposerHoverPlate())
    }

    private var shownDetail: String? {
        switch density {
        case .full: detail
        case .short, .symbols: shortDetail ?? detail
        case .minimal: nil
        }
    }
}

/// The borderless + at the start of the action bar.
struct MorphComposerPlusLabel: View {
    var body: some View {
        Image(systemName: "plus")
            .font(.system(size: 14, weight: .regular))
            .foregroundStyle(AnymorphColor.fgSecondary)
            .frame(width: 28, height: 28)
            .modifier(MorphComposerHoverPlate(cornerRadius: AnymorphRadius.xxl))
    }
}

/// A thin dot between shelf items.
struct MorphShelfSeparator: View {
    var body: some View {
        Circle()
            .fill(AnymorphColor.fgDisabled)
            .frame(width: 3, height: 3)
            .padding(.horizontal, 2)
    }
}

// MARK: - Access mode tint

extension CodeAccessMode {
    /// Default stays muted ink; Full access reads in warm amber as Codex marks it; Plan in a quiet indigo.
    var composerTint: Color {
        switch self {
        case .defaultPermissions: return AnymorphColor.fgTertiary
        case .fullAccess: return AnymorphColor.accessFull
        case .plan: return AnymorphColor.accessPlan
        }
    }

    /// The mode ⇧⇥ moves to: Default permissions, Full access and Plan in turn.
    var next: CodeAccessMode {
        let all = Self.allCases
        let index = all.firstIndex(of: self) ?? all.startIndex
        return all[(index + 1) % all.count]
    }
}

extension CodeExecutionTarget {
    /// Short label for the composer shelf and the header: the real shared server, not a hardware SKU.
    var shelfLabel: String {
        switch self {
        case .cloud: return L("Cloud")
        case .local: return L("Local Mac")
        }
    }
}

#if os(iOS)
/// Where the phone composer rests at the bottom of a conversation, in Morph Code, the assistant and Morph Chat.
enum MorphComposerDock {
    /// The composer's bottom edge sits this far above the screen's bottom while the keyboard is down,
    /// reaching into the home indicator's strip rather than stacking a margin on top of it.
    static let restingGap: CGFloat = 22
    /// An unfolded iPhone Duo rests the composer lower, right on top of the home indicator, which an iPhone draws
    /// 8 to 13 pt above the screen's bottom edge.
    static let duoRestingGap: CGFloat = 12
    /// The gap above the keyboard, or above the screen edge on a device without a home indicator.
    static let keyboardGap: CGFloat = 8

    /// - Parameter restingGap: How far above the screen's bottom edge the composer rests, `morphComposerRestingGap`.
    static func bottomPadding(focused: Bool, safeArea: CGFloat, restingGap: CGFloat) -> CGFloat {
        guard !focused, safeArea > 0 else { return keyboardGap }
        return restingGap - safeArea
    }
}

extension EnvironmentValues {
    /// How far above the screen's bottom edge the composer rests while the keyboard is down: `restingGap`, or
    /// `duoRestingGap` on an unfolded iPhone Duo.
    @Entry var morphComposerRestingGap: CGFloat = MorphComposerDock.restingGap
}
#endif
