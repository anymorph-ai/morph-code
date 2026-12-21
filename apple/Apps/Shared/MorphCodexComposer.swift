import SwiftUI
import MorphCore
import AppKit

/// Puts text on the system clipboard.
enum MorphClipboard {
    static func copy(_ text: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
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

/// Live bridge to the underlying macOS `NSTextView` / iOS `UITextView` so voice dictation can read the caret,
/// apply surgical UTF-16 patches without clobbering manual edits or undo history, and follow caret moves.
@MainActor
public final class MorphComposerTextBridge {
    public struct SelectionWindow: Sendable, Equatable {
        public let windowText: String
        public let windowStartUTF16: Int
        public let caretOffsetInWindowUTF16: Int

        public init(windowText: String, windowStartUTF16: Int, caretOffsetInWindowUTF16: Int) {
            self.windowText = windowText
            self.windowStartUTF16 = windowStartUTF16
            self.caretOffsetInWindowUTF16 = caretOffsetInWindowUTF16
        }
    }

    public var currentSelection: (() -> VoiceTextRange?)?
    /// Returns a small UTF-16 slice around the live caret directly from `NSTextStorage` in O(1),
    /// avoiding full-document UTF-16 scans on 200KB+ drafts during keystroke mention/link checks.
    public var selectionWindow: ((_ maxBefore: Int, _ maxAfter: Int) -> SelectionWindow?)?
    public var isComposingMarkedText: (() -> Bool)?
    public var commitMarkedText: (() -> Void)?
    public var applyDictationPatch: ((VoiceDictationTextPatch) -> Bool)?
    /// Fired synchronously on every committed user text edit (skipping mid-composition IME jamo) so the
    /// dictation editor reconciles edits before any WebSocket delta can race ahead of SwiftUI's render pass.
    public var onUserTextChange: ((String) -> Void)?
    /// Fired only when no IME marked text is active (deferred until composition commits) for heavier side effects
    /// like link lifting or full-draft parsing without disrupting Korean/CJK composition.
    public var onMarkedTextSafeChange: ((String) -> Void)?
    /// Fired synchronously on every user edit with whether IME marked text is currently composing.
    public var onLiveUserEdit: ((_ text: String, _ isComposing: Bool) -> Void)?
    public var onSelectionChange: ((VoiceTextRange) -> Void)?
    /// Fired once a Korean/CJK IME marked-text composition commits so deferred dictation events can replay cleanly.
    public var onMarkedTextCommitted: ((String) -> Void)?

    public init() {}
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
    public let isSendingAfterFinalize: Bool
    public let isSilentWarning: Bool
    /// Whether the direct-send button (`↑` / Return) should be active during dictation.
    public let canSend: Bool
    public let onStart: () -> Void
    /// Stops the microphone while keeping transcribed text in the composer for further typing or editing.
    public let onStopKeepingText: () -> Void
    /// Finalizes any trailing speech and immediately submits the message.
    public let onSend: () -> Void
    /// Alternate submit while dictating (e.g. `⌘Return` for queue vs steer).
    public let onAlternateSend: (() -> Void)?
    public let onCancel: () -> Void

    public var isActive: Bool { phase != .idle }

    public init(
        phase: Phase,
        audioLevels: [Double] = [],
        elapsedSeconds: Int = 0,
        isSendingAfterFinalize: Bool = false,
        isSilentWarning: Bool = false,
        canSend: Bool = true,
        onStart: @escaping () -> Void,
        onStopKeepingText: @escaping () -> Void,
        onSend: @escaping () -> Void,
        onAlternateSend: (() -> Void)? = nil,
        onCancel: @escaping () -> Void
    ) {
        self.phase = phase
        self.audioLevels = audioLevels
        self.elapsedSeconds = elapsedSeconds
        self.isSendingAfterFinalize = isSendingAfterFinalize
        self.isSilentWarning = isSilentWarning
        self.canSend = canSend
        self.onStart = onStart
        self.onStopKeepingText = onStopKeepingText
        self.onSend = onSend
        self.onAlternateSend = onAlternateSend
        self.onCancel = onCancel
    }
}

/// Reference-type closure-backed text binding used inside composer views instead of `SwiftUI.Binding<String>`.
///
/// Why a `final class` instead of `SwiftUI.Binding<String>` or a closure-holding `struct`:
/// 1. `SwiftUI.Binding<String>` embeds `_value: String` and runs Unicode NFD/NFC `_stringCompareSlow` inside its setter.
/// 2. `AttributeGraph`'s `AG::LayoutDescriptor::compare_heap_objects` reflects into closure capture boxes of value-type
///    structs; if a `Binding<String>` is captured, SwiftUI compares 200KB Korean strings 4× per keystroke (~75 ms!).
/// 3. A `final class` is compared by 8-byte pointer identity only, and passing `get`/`set` closures directly on
///    `@Observable` state avoids constructing `Binding<String>` altogether.
@MainActor
public final class MorphFastTextBinding {
    public let get: () -> String
    public let set: (String) -> Void
    /// Optional coarse `@Observable` revision bumped ONLY on programmatic/external text changes (clear, send, quote,
    /// thread switch, history recall), never on live user typing. When provided, native text inputs observe only this
    /// revision instead of reading `get().isEmpty` on every keystroke.
    public let externalSyncRevision: (() -> Int)?
    /// Optional coarse `@Observable` empty-state reader (toggles only on empty <-> non-empty transitions).
    public let isEmptyReader: (() -> Bool)?
    /// Optional coarse `@Observable` non-whitespace reader (toggles only on whitespace/content boundary transitions).
    public let hasNonWhitespaceReader: (() -> Bool)?

    public init(_ binding: Binding<String>) {
        self.get = { binding.wrappedValue }
        self.set = { binding.wrappedValue = $0 }
        self.externalSyncRevision = nil
        self.isEmptyReader = nil
        self.hasNonWhitespaceReader = nil
    }

    public init(
        get: @escaping () -> String,
        set: @escaping (String) -> Void,
        externalSyncRevision: (() -> Int)? = nil,
        isEmpty: (() -> Bool)? = nil,
        hasNonWhitespace: (() -> Bool)? = nil
    ) {
        self.get = get
        self.set = set
        self.externalSyncRevision = externalSyncRevision
        self.isEmptyReader = isEmpty
        self.hasNonWhitespaceReader = hasNonWhitespace
    }

    public var wrappedValue: String {
        get { get() }
        set { set(newValue) }
    }

    public var currentIsEmpty: Bool {
        isEmptyReader?() ?? get().isEmpty
    }

    public var currentHasNonWhitespace: Bool {
        hasNonWhitespaceReader?() ?? get().hasNonWhitespaceContent
    }
}

public struct MorphCodexComposer<Shelf: View, Leading: View, Trailing: View>: View {
    public let placeholder: String
    private let textBinding: MorphFastTextBinding
    public var text: String {
        get { textBinding.get() }
        nonmutating set { textBinding.set(newValue) }
    }
    public let isBusy: Bool
    public let hasAttachments: Bool
    /// A selected command chip that can be sent with its default instructions and no body text.
    public let hasCommand: Bool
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
    /// Handles Return when the composer has nothing to send (for example approving a pending tool request).
    private let onEmptyReturn: (() -> Bool)?
    /// Handles Escape before stopping a running turn (for example declining a pending tool request).
    private let onEscapeBeforeStop: (() -> Bool)?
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
    /// once the caret has reached the start of its first line (↑) or the end of its last line (↓). Nil if unused.
    private let onHistory: ((Int) -> MorphComposerHistoryStep?)?
    /// Live voice dictation controls. Without it the composer shows no mic button.
    private let dictation: MorphComposerDictation?
    /// Live text-view bridge for cursor-aware, non-clobbering dictation updates.
    private let textBridge: MorphComposerTextBridge?
    /// The request the member is likely to send next. The empty composer shows it greyed out, and Tab fills it in.
    private let nextPrompt: String?
    /// Picks a stopped or failed turn back up. While set, the empty idle composer shows Resume in place of Send, and
    /// Return on the empty field resumes.
    private let onResume: (() -> Void)?
    /// Optional programmatic sync revision observed by the native text view instead of reading text on every keystroke.
    private let externalSyncRevision: Int?
    /// Optional coarse empty-state override for isolated placeholder/next-prompt rendering.
    private let isEmptyOverride: Bool?
    /// Optional coarse non-whitespace content override for isolated send-button & dictation-send rendering.
    private let hasContentOverride: Bool?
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
        hasCommand: Bool = false,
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
        onEmptyReturn: (() -> Bool)? = nil,
        onEscapeBeforeStop: (() -> Bool)? = nil,
        attachmentTray: AnyView? = nil,
        imageIntake: MorphComposerImageIntake? = nil,
        isDropTargeted: Bool = false,
        dropLabel: String = L("Drop images to attach"),
        showsShelf: Bool = true,
        queueTray: AnyView? = nil,
        onHistory: ((Int) -> MorphComposerHistoryStep?)? = nil,
        dictation: MorphComposerDictation? = nil,
        textBridge: MorphComposerTextBridge? = nil,
        nextPrompt: String? = nil,
        onResume: (() -> Void)? = nil,
        externalSyncRevision: Int? = nil,
        isEmptyOverride: Bool? = nil,
        hasContentOverride: Bool? = nil,
        onSubmit: @escaping () -> Void,
        @ViewBuilder shelf: () -> Shelf,
        @ViewBuilder leading: () -> Leading,
        @ViewBuilder trailing: () -> Trailing
    ) {
        self.init(
            placeholder: placeholder,
            textBinding: MorphFastTextBinding(text),
            isBusy: isBusy,
            hasAttachments: hasAttachments,
            hasCommand: hasCommand,
            isSendBlocked: isSendBlocked,
            focused: focused,
            suggestion: suggestion,
            sendsWhileBusy: sendsWhileBusy,
            onStop: onStop,
            alternateSend: alternateSend,
            onCycleMode: onCycleMode,
            onMoveSelection: onMoveSelection,
            onAcceptSelection: onAcceptSelection,
            onDismissPopover: onDismissPopover,
            onEmptyReturn: onEmptyReturn,
            onEscapeBeforeStop: onEscapeBeforeStop,
            attachmentTray: attachmentTray,
            imageIntake: imageIntake,
            isDropTargeted: isDropTargeted,
            dropLabel: dropLabel,
            showsShelf: showsShelf,
            queueTray: queueTray,
            onHistory: onHistory,
            dictation: dictation,
            textBridge: textBridge,
            nextPrompt: nextPrompt,
            onResume: onResume,
            externalSyncRevision: externalSyncRevision,
            isEmptyOverride: isEmptyOverride,
            hasContentOverride: hasContentOverride,
            onSubmit: onSubmit,
            shelf: shelf,
            leading: leading,
            trailing: trailing
        )
    }

    init(
        placeholder: String,
        textBinding: MorphFastTextBinding,
        isBusy: Bool,
        hasAttachments: Bool = false,
        hasCommand: Bool = false,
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
        onEmptyReturn: (() -> Bool)? = nil,
        onEscapeBeforeStop: (() -> Bool)? = nil,
        attachmentTray: AnyView? = nil,
        imageIntake: MorphComposerImageIntake? = nil,
        isDropTargeted: Bool = false,
        dropLabel: String = L("Drop images to attach"),
        showsShelf: Bool = true,
        queueTray: AnyView? = nil,
        onHistory: ((Int) -> MorphComposerHistoryStep?)? = nil,
        dictation: MorphComposerDictation? = nil,
        textBridge: MorphComposerTextBridge? = nil,
        nextPrompt: String? = nil,
        onResume: (() -> Void)? = nil,
        externalSyncRevision: Int? = nil,
        isEmptyOverride: Bool? = nil,
        hasContentOverride: Bool? = nil,
        onSubmit: @escaping () -> Void,
        @ViewBuilder shelf: () -> Shelf,
        @ViewBuilder leading: () -> Leading,
        @ViewBuilder trailing: () -> Trailing
    ) {
        self.placeholder = placeholder
        self.textBinding = textBinding
        self.isBusy = isBusy
        self.hasAttachments = hasAttachments
        self.hasCommand = hasCommand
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
        self.onEmptyReturn = onEmptyReturn
        self.onEscapeBeforeStop = onEscapeBeforeStop
        self.attachmentTray = attachmentTray
        self.imageIntake = imageIntake
        self.isDropTargeted = isDropTargeted
        self.dropLabel = dropLabel
        self.showsShelf = showsShelf
        self.queueTray = queueTray
        self.onHistory = onHistory
        self.dictation = dictation
        self.textBridge = textBridge
        self.nextPrompt = nextPrompt
        self.onResume = onResume
        self.externalSyncRevision = externalSyncRevision
        self.isEmptyOverride = isEmptyOverride
        self.hasContentOverride = hasContentOverride
        self.onSubmit = onSubmit
        self.shelf = shelf()
        self.leading = leading()
        self.trailing = trailing()
    }

    private var isDictating: Bool {
        dictation?.isActive == true
    }

    /// The suggested next request while it shows in place of the placeholder.
    /// Short-circuits before reading `text` when `nextPrompt` is absent or hidden so key handlers stay fast.
    private var shownNextPrompt: String? {
        guard !isBusy, !isDictating, !hasAttachments,
              let trimmed = nextPrompt?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else {
            return nil
        }
        return CodeNextPrompt.shown(trimmed, composerText: text, hasAttachments: hasAttachments, isBusy: isBusy, isDictating: isDictating)
    }

    /// Puts the shown suggestion in the field, with the caret at its end, ready to send or edit.
    private func acceptNextPrompt() -> Bool {
        guard let prompt = shownNextPrompt else { return false }
        text = prompt
        return true
    }

    private var hasContent: Bool {
        if hasAttachments || hasCommand { return true }
        if let hasContentOverride { return hasContentOverride }
        return textBinding.currentHasNonWhitespace
    }

    private var canSend: Bool {
        (sendsWhileBusy || !isBusy) && hasContent && !isSendBlocked
    }

    /// With nothing to send after a stopped or failed turn, the send button resumes it.
    private var showsResume: Bool {
        onResume != nil && !isBusy && !hasContent && !isDictating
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
            .morphSurfaceBackground(in: shape, overlapsContent: true)
            .overlay(shape.strokeBorder(AnymorphColor.strokeLight, lineWidth: 1))
            .padding(.horizontal, 14)
    }

    // MARK: Card

    private var card: some View {
        let shape = RoundedRectangle(cornerRadius: Self.cardRadius, style: .continuous)
        let barHorizontalPadding = CGFloat(MorphChromeStyle.light.composer.actionBarHorizontalPadding)
        return VStack(alignment: .leading, spacing: 0) {
            if let attachmentTray {
                attachmentTray
                    .padding(.horizontal, 12)
                    .padding(.top, 12)
                    .transition(.opacity.combined(with: .move(edge: .top)))
            }

            MorphComposerFieldSlot(
                placeholder: placeholder,
                nextPrompt: nextPrompt,
                textBinding: textBinding,
                isFocused: $isFocused,
                isBusy: isBusy,
                hasAttachments: hasAttachments,
                dictationPhase: dictation?.phase,
                isSendingAfterFinalize: dictation?.isSendingAfterFinalize ?? false,
                keys: keyHandlers,
                images: imageIntake,
                textBridge: textBridge,
                externalSyncRevision: externalSyncRevision,
                isEmptyOverride: isEmptyOverride,
                hasContentOverride: hasContentOverride
            )
                .frame(minHeight: 26, alignment: .topLeading)
                .padding(.horizontal, 16)
                .padding(.top, attachmentTray == nil ? 14 : 10)
                .padding(.bottom, 10)

            if let dictation, dictation.isActive {
                MorphComposerDictationBarSlot(
                    dictation: dictation,
                    textBinding: textBinding,
                    isBusy: isBusy,
                    sendsWhileBusy: sendsWhileBusy,
                    isSendBlocked: isSendBlocked,
                    hasAttachments: hasAttachments,
                    hasCommand: hasCommand,
                    hasContentOverride: hasContentOverride
                )
                    .frame(height: 30)
                    .padding(.horizontal, barHorizontalPadding)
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
                    MorphComposerSendButtonSlot(
                        textBinding: textBinding,
                        isBusy: isBusy,
                        sendsWhileBusy: sendsWhileBusy,
                        hasAttachments: hasAttachments,
                        hasCommand: hasCommand,
                        isSendBlocked: isSendBlocked,
                        isDictating: isDictating,
                        onStop: onStop,
                        onResume: onResume,
                        alternateSend: alternateSend,
                        hasContentOverride: hasContentOverride,
                        onSubmit: onSubmit
                    )
                        .padding(.leading, dictation == nil ? 10 : 4)
                }
                .padding(.horizontal, barHorizontalPadding)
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
        .morphMacFocusPreserveRegion()
        .animation(AnymorphMotion.fast, value: isFocused)
        .animation(AnymorphMotion.fast, value: isDictating)
        .animation(AnymorphMotion.fast, value: isDropTargeted)
        .animation(AnymorphMotion.base, value: attachmentTray == nil)
    }

    private var canSendDirectlyWhileDictating: Bool {
        guard let dictation, dictation.isActive else { return false }
        let busyOK = sendsWhileBusy || !isBusy
        return busyOK && !isSendBlocked && (hasContent || dictation.canSend)
    }

    /// The keys the field hands to the composer: Return sends (including straight out of live dictation), and the popover, mode and stop keys.
    private var keyHandlers: MorphComposerKeyHandlers {
        MorphComposerKeyHandlers(
            submit: {
                if let dictation, dictation.isActive {
                    if canSendDirectlyWhileDictating {
                        dictation.onSend()
                    } else {
                        dictation.onStopKeepingText()
                    }
                    return
                }
                if canSend {
                    onSubmit()
                } else if onEmptyReturn?() != true, showsResume, let onResume {
                    onResume()
                }
            },
            alternateSubmit: {
                if let dictation, dictation.isActive {
                    guard canSendDirectlyWhileDictating else { return }
                    if let alt = dictation.onAlternateSend {
                        alt()
                    } else {
                        dictation.onSend()
                    }
                    return
                }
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
                if onEscapeBeforeStop?() == true { return true }
                guard isBusy, let onStop else { return false }
                onStop()
                return true
            },
            tab: {
                if onAcceptSelection?() == true { return true }
                if acceptNextPrompt() { return true }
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

    /// The mic beside the send button: a quiet monochrome glyph at rest, brightening on hover.
    private var dictationButton: some View {
        Button {
            dictation?.onStart()
        } label: {
            MorphComposerMicLabel()
        }
        .buttonStyle(.morphPlain)
        .accessibilityLabel(L("Voice Input"))
        .help(L("Live Voice Input"))
    }
}

/// Isolated text-input + placeholder/next-prompt container so text-driven placeholder updates never invalidate
/// `MorphCodexComposer.body` or `MorphComposerControlRow`'s 4× `ViewThatFits` menus during live typing.
private struct MorphComposerFieldSlot: View {
    let placeholder: String
    let nextPrompt: String?
    let textBinding: MorphFastTextBinding
    @Binding var isFocused: Bool
    let isBusy: Bool
    let hasAttachments: Bool
    let dictationPhase: MorphComposerDictation.Phase?
    let isSendingAfterFinalize: Bool
    let keys: MorphComposerKeyHandlers
    let images: MorphComposerImageIntake?
    let textBridge: MorphComposerTextBridge?
    let externalSyncRevision: Int?
    let isEmptyOverride: Bool?
    let hasContentOverride: Bool?

    private var isDictating: Bool {
        dictationPhase != nil && dictationPhase != .idle
    }

    private var resolvedNextPrompt: String? {
        guard !isBusy, !isDictating, !hasAttachments,
              let trimmed = nextPrompt?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else {
            return nil
        }
        let hasText: Bool
        if let hasContentOverride {
            hasText = hasContentOverride
        } else if let isEmptyOverride {
            hasText = !isEmptyOverride
        } else {
            hasText = textBinding.currentHasNonWhitespace
        }
        return hasText ? nil : trimmed
    }

    private func resolvedPlaceholder(nextPrompt: String?) -> String {
        switch dictationPhase {
        case .connecting: return L("Connecting to voice dictation...")
        case .recording: return L("Listening · you can edit while speaking")
        case .finalizing:
            return isSendingAfterFinalize
                ? L("Sending after finalizing…")
                : L("Finalizing transcript...")
        case .idle, nil: return nextPrompt ?? placeholder
        }
    }

    var body: some View {
        let shownNext = resolvedNextPrompt
        let activePlaceholder = resolvedPlaceholder(nextPrompt: shownNext)
        MorphComposerTextInput(
            textBinding: textBinding,
            placeholder: activePlaceholder,
            placeholderKey: shownNext == nil ? nil : "Tab",
            isFocused: $isFocused,
            keys: keys,
            images: images,
            textBridge: textBridge,
            allowsConversationEdgeScrollWhenEmpty: true,
            externalSyncRevision: externalSyncRevision
        )
    }
}

/// Isolated send / stop / resume button container so empty <-> non-empty text readiness transitions only re-evaluate
/// this 30×30 button instead of `MorphCodexComposer.body` and its 4× `ViewThatFits` control row.
private struct MorphComposerSendButtonSlot: View {
    let textBinding: MorphFastTextBinding
    let isBusy: Bool
    let sendsWhileBusy: Bool
    let hasAttachments: Bool
    let hasCommand: Bool
    let isSendBlocked: Bool
    let isDictating: Bool
    let onStop: (() -> Void)?
    let onResume: (() -> Void)?
    let alternateSend: MorphComposerAlternateSend?
    let hasContentOverride: Bool?
    let onSubmit: () -> Void

    private var contentReady: Bool {
        if hasAttachments || hasCommand { return true }
        if let hasContentOverride { return hasContentOverride }
        return textBinding.currentHasNonWhitespace
    }

    private var sendHelp: String {
        guard isBusy, let alternateSend else { return L("Send") }
        return L("Send · ⌘↩ %@", alternateSend.title)
    }

    var body: some View {
        let ready = contentReady
        let sendReady = (sendsWhileBusy || !isBusy) && ready && !isSendBlocked
        if isBusy, let onStop {
            HStack(spacing: 6) {
                if ready {
                    submitArrowButton(canSend: sendReady)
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
        } else if onResume != nil && !isBusy && !ready && !isDictating, let onResume {
            resumeButton(onResume)
        } else {
            submitArrowButton(canSend: sendReady)
        }
    }

    private func resumeButton(_ action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: "play.fill")
                .font(.system(size: 12, weight: .semibold))
                .offset(x: 1)
                .foregroundStyle(AnymorphColor.fgInverse)
                .frame(width: 30, height: 30)
                .background(Circle().fill(AnymorphColor.bgInverse))
                .contentShape(Circle())
        }
        .buttonStyle(MorphComposerPrimaryCircleButtonStyle())
        .accessibilityLabel(L("Resume Turn"))
        .help(L("Resume Turn · sends continue · ↩"))
        .transition(.opacity)
    }

    private func submitArrowButton(canSend: Bool) -> some View {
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
                    .keyboardShortcut(.return, modifiers: .command)
            }
        }
        .animation(AnymorphMotion.fast, value: canSend)
    }
}

/// Isolated dictation bar wrapper so checking draft readiness during live dictation never observes text in the outer card.
private struct MorphComposerDictationBarSlot: View {
    let dictation: MorphComposerDictation
    let textBinding: MorphFastTextBinding
    let isBusy: Bool
    let sendsWhileBusy: Bool
    let isSendBlocked: Bool
    let hasAttachments: Bool
    let hasCommand: Bool
    let hasContentOverride: Bool?

    private var canSendDirectly: Bool {
        guard dictation.isActive else { return false }
        let busyOK = sendsWhileBusy || !isBusy
        guard busyOK && !isSendBlocked else { return false }
        if dictation.canSend || hasAttachments || hasCommand { return true }
        if let hasContentOverride { return hasContentOverride }
        return textBinding.currentHasNonWhitespace
    }

    var body: some View {
        MorphDictationControlBar(
            dictation: dictation,
            canSendDirectly: canSendDirectly
        )
    }
}

// MARK: - Composer field keys

/// What the composer does with the keys a text field would handle by itself. A handler returns true if it used the key.
struct MorphComposerKeyHandlers {
    /// Return without a modifier.
    var submit: () -> Void
    var returnInsertsNewline = false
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
    /// ↑ (-1) and ↓ (+1), while no popover takes the arrows: steps through the requests sent before. As in Codex, ↑
    /// on the first line first takes the caret to the start of the field and asks only from there; ↓ on the last line
    /// first takes it to the end.
    var history: ((Int) -> MorphComposerHistoryStep?)? = nil
}

/// Where a step through the prompt history left the composer.
enum MorphComposerHistoryStep: Equatable {
    /// A request sent before is in the field.
    case recalled
    /// Back at the unsent draft.
    case draft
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
/// Keeps the text field live and editable above while the bottom bar shows status/elapsed time, a scrolling live
/// waveform, and clean cancel (`×`), stop-mic-keep-text (`mic.slash`), and direct send (`↑`) circle actions.
private struct MorphDictationControlBar: View {
    let dictation: MorphComposerDictation
    let canSendDirectly: Bool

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
                        .background(Circle().fill(AnymorphColor.bgSurface))
                        .contentShape(Circle())
                }
                .buttonStyle(MorphComposerPrimaryCircleButtonStyle())
                .accessibilityLabel(L("Cancel Dictation"))
                .help(L("Cancel · Esc"))

                Button(action: dictation.onStopKeepingText) {
                    Group {
                        if dictation.phase == .finalizing && !dictation.isSendingAfterFinalize {
                            MorphAntigravityDots(dotSize: 2.0, spacing: 1.8, color: AnymorphColor.fgSecondary)
                        } else {
                            Image(systemName: "mic.slash")
                                .font(.system(size: 12, weight: .medium))
                                .foregroundStyle(AnymorphColor.fgSecondary)
                        }
                    }
                    .frame(width: 30, height: 30)
                    .background(Circle().fill(AnymorphColor.bgSurface))
                    .contentShape(Circle())
                }
                .buttonStyle(MorphComposerPrimaryCircleButtonStyle())
                .disabled(dictation.phase == .connecting)
                .opacity(dictation.phase == .connecting ? 0.45 : 1.0)
                .accessibilityLabel(L("Stop Mic and Keep Text"))
                .help(dictation.phase == .finalizing && !dictation.isSendingAfterFinalize ? L("Finalizing transcript") : L("Stop mic · ⌘⇧D"))

                Button(action: dictation.onSend) {
                    Group {
                        if dictation.phase == .finalizing && dictation.isSendingAfterFinalize {
                            MorphAntigravityDots(dotSize: 2.0, spacing: 1.8, color: AnymorphColor.fgInverse)
                        } else {
                            Image(systemName: "arrow.up")
                                .font(.system(size: 13, weight: .semibold))
                                .foregroundStyle(canSendDirectly ? AnymorphColor.fgInverse : AnymorphColor.fgQuaternary)
                        }
                    }
                    .frame(width: 30, height: 30)
                    .background(Circle().fill(canSendDirectly ? AnymorphColor.bgInverse : AnymorphColor.bgDisabled))
                    .contentShape(Circle())
                }
                .buttonStyle(MorphComposerPrimaryCircleButtonStyle())
                .disabled(!canSendDirectly)
                .accessibilityLabel(L("Send"))
                .help(dictation.isSendingAfterFinalize ? L("Sending after finalizing…") : L("Send · Return"))
                .animation(AnymorphMotion.fast, value: canSendDirectly)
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
                if dictation.isSilentWarning {
                    Text(L("No mic input"))
                        .anymorphText(.caption, weight: .emphasis, color: AnymorphColor.fgTertiary)
                        .lineLimit(1)
                }
            }
            .padding(.leading, 4)
        case .connecting:
            HStack(spacing: 6) {
                MorphAntigravityDots(dotSize: 2.0, spacing: 1.8)
                Text(L("Connecting"))
                    .anymorphText(.footnote, weight: .emphasis, color: AnymorphColor.fgTertiary)
            }
            .padding(.leading, 4)
        case .finalizing:
            HStack(spacing: 6) {
                MorphAntigravityDots(dotSize: 2.0, spacing: 1.8)
                Text(dictation.isSendingAfterFinalize ? L("Sending") : L("Finalizing"))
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

/// Quiet monochrome breathing dot signaling an open microphone. Holds still under Reduce Motion or when hidden.
private struct MorphDictationLiveDot: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.morphWindowVisibility) private var windowVisibility
    @Environment(\.morphTabPaneVisibility) private var tabPaneVisibility
    @Environment(\.morphMacCodeMediaVisibility) private var codeMediaVisibility
    @State private var dimmed = false

    var body: some View {
        let shouldAnimate = MorphAnimationRenderPolicy.shouldAnimate(
            reduceMotion: reduceMotion,
            isAppBackground: scenePhase == .background,
            isWindowVisible: windowVisibility?.isVisible ?? true,
            isPaneVisible: tabPaneVisibility?.isVisible ?? true,
            isMediaVisible: codeMediaVisibility?.isVisible ?? true
        )
        Circle()
            .fill(AnymorphColor.fgPrimary)
            .frame(width: 6, height: 6)
            .opacity(shouldAnimate ? (dimmed ? 0.3 : 0.95) : 0.9)
            .animation(
                shouldAnimate ? .easeInOut(duration: 0.85).repeatForever(autoreverses: true) : nil,
                value: dimmed
            )
            .onChange(of: shouldAnimate, initial: true) { _, active in
                dimmed = active
            }
            .onDisappear {
                dimmed = false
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

// MARK: - Borderless composer controls

/// A soft plate behind a borderless composer control, shown on hover and while the control's dropdown is open.
struct MorphComposerHoverPlate: ViewModifier {
    var cornerRadius: CGFloat = 8
    var hoverFill: Color = AnymorphColor.bgSurface
    @State private var hovered = false
    @Environment(\.morphDropdownIsOpen) private var isOpen

    func body(content: Content) -> some View {
        content
            .background(
                RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                    .fill(hovered || isOpen ? hoverFill : Color.clear)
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
    var hoverTint: Color? = nil
    var titleWeight: AnymorphFontWeight = .emphasis
    var scale: AnymorphTypeScale = .footnote
    var monospaced: Bool = false
    var showsChevron: Bool = true
    @State private var hovered = false
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.morphComposerDensity) private var density
    @Environment(\.morphDropdownIsOpen) private var isOpen

    var body: some View {
        let isHighlighted = hovered || isOpen
        let activeTint = isHighlighted ? (hoverTint ?? tint) : tint
        let brandOpacity = MorphChromeStyle.resolved(isDark: colorScheme == .dark).composer.brandGlyphOpacity
        HStack(spacing: 4) {
            if let collapsedSymbol, density >= collapsesAt {
                Image(systemName: collapsedSymbol)
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(activeTint)
            } else {
                switch glyph {
                case .symbol(let name):
                    Image(systemName: name)
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(activeTint)
                case .brand(let brand):
                    MorphBrandMark(brand, size: 12, color: activeTint.opacity(brandOpacity))
                case .none:
                    EmptyView()
                }
                Text(density == .full ? title : (shortTitle ?? title))
                    .anymorphText(scale, weight: titleWeight, color: activeTint, monospaced: monospaced)
                    .lineLimit(1)
                if let shownDetail, !shownDetail.isEmpty {
                    Text(shownDetail)
                        .anymorphText(scale, weight: .base, color: AnymorphColor.fgTertiary)
                        .lineLimit(1)
                }
            }
            if showsChevron {
                Image(systemName: "chevron.down")
                    .font(.system(size: 8, weight: .semibold))
                    .foregroundStyle(AnymorphColor.fgQuaternary)
            }
        }
        .padding(.horizontal, 7)
        .frame(height: 28)
        // At the minimal density the title may truncate rather than push the row past its edge.
        .fixedSize(horizontal: density != .minimal, vertical: true)
        .background(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(isHighlighted ? AnymorphColor.bgSurface : Color.clear)
        )
        .contentShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
        .onHover { hovered = $0 }
        .animation(AnymorphMotion.fast, value: hovered)
        .animation(AnymorphMotion.fast, value: isOpen)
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
    @State private var hovered = false
    @Environment(\.morphDropdownIsOpen) private var isOpen

    var body: some View {
        let isHighlighted = hovered || isOpen
        Image(systemName: "plus")
            .font(.system(size: 14, weight: .regular))
            .foregroundStyle(isHighlighted ? AnymorphColor.fgPrimary : AnymorphColor.fgSecondary)
            .frame(width: 28, height: 28)
            .background(
                RoundedRectangle(cornerRadius: AnymorphRadius.xxl, style: .continuous)
                    .fill(isHighlighted ? AnymorphColor.bgSurface : Color.clear)
            )
            .contentShape(RoundedRectangle(cornerRadius: AnymorphRadius.xxl, style: .continuous))
            .onHover { hovered = $0 }
            .animation(AnymorphMotion.fast, value: hovered)
            .animation(AnymorphMotion.fast, value: isOpen)
    }
}

/// The borderless mic glyph beside Send: quiet secondary ink at rest, primary ink on hover.
private struct MorphComposerMicLabel: View {
    @State private var hovered = false

    var body: some View {
        Image(systemName: "mic")
            .font(.system(size: 15, weight: .regular))
            .foregroundStyle(hovered ? AnymorphColor.fgPrimary : AnymorphColor.fgSecondary)
            .frame(width: 28, height: 28)
            .background(
                RoundedRectangle(cornerRadius: AnymorphRadius.xxl, style: .continuous)
                    .fill(hovered ? AnymorphColor.bgSurface : Color.clear)
            )
            .contentShape(RoundedRectangle(cornerRadius: AnymorphRadius.xxl, style: .continuous))
            .onHover { hovered = $0 }
            .animation(AnymorphMotion.fast, value: hovered)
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

    /// The mode ⇧⇥ moves to: Full access, Default permissions and Plan in turn, in menu order.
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
