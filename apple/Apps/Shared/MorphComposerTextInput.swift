#if os(macOS)
import SwiftUI
import AppKit
import UniformTypeIdentifiers
import MorphCore

// MARK: - Composer text input on the Mac
//
// The composer's field is an NSTextView rather than a SwiftUI TextField, because a text field keeps pastes and drops
// to itself: ⌘V reaches the Edit menu's Paste before any SwiftUI key handler, and a file dropped on the field turns
// into its path. The text view takes an image from either, as Codex's composer does, and leaves text to the usual
// paste. It also owns Return (send), ⇧Return and ⌥Return (new line), ↑ ↓ and Tab for the open popover, ↑ on the
// first line and ↓ on the last for sent-request history, ⇧Tab and Esc.

/// Reads images from a pasteboard the way `CodeImagePasteDecision` rules.
enum MorphPasteboardImages {
    /// Image data types in the order they are read: lossless first, TIFF (what the Mac clipboard often holds) last.
    static let imageTypes: [NSPasteboard.PasteboardType] = [
        .png,
        NSPasteboard.PasteboardType(UTType.jpeg.identifier),
        NSPasteboard.PasteboardType(UTType.heic.identifier),
        NSPasteboard.PasteboardType(UTType.gif.identifier),
        NSPasteboard.PasteboardType(UTType.webP.identifier),
        .tiff,
    ]

    static func decision(_ pasteboard: NSPasteboard) -> CodeImagePasteDecision {
        let hasFileURL = pasteboard.availableType(from: [.fileURL]) != nil
        let urls: [URL] = hasFileURL
            ? (pasteboard.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL] ?? [])
            : []
        let hasImageData = pasteboard.availableType(from: imageTypes) != nil
        // Only pull clipboard plain text over Pasteboard IPC when image data is actually present and could contend with text.
        let plainText: String? = hasImageData ? pasteboard.string(forType: .string) : nil
        return CodeImagePasteDecision.decide(
            fileURLs: urls,
            hasImageData: hasImageData,
            plainText: plainText
        )
    }

    /// Cheap check for menu validation and drag-enter that never reads multi-MB image bytes over Pasteboard IPC.
    static func hasAttachableImages(_ pasteboard: NSPasteboard) -> Bool {
        switch decision(pasteboard) {
        case .text:
            return false
        case .imageFiles, .imageData:
            return true
        }
    }

    /// The images a paste or drop should attach, or nil when it should insert text.
    static func images(_ pasteboard: NSPasteboard) -> [MorphPickedImage]? {
        switch decision(pasteboard) {
        case .text:
            return nil
        case .imageFiles(let urls):
            return urls.map { .file($0) }
        case .imageData:
            guard let type = pasteboard.availableType(from: imageTypes), let data = pasteboard.data(forType: type) else {
                return nil
            }
            return [.data(data, name: nil)]
        }
    }

    /// Every image the pasteboard holds, text or not: what the + menu's paste attaches.
    static func anyImages(_ pasteboard: NSPasteboard) -> [MorphPickedImage]? {
        if case .imageFiles(let urls) = decision(pasteboard) {
            return urls.map { .file($0) }
        }
        guard let type = pasteboard.availableType(from: imageTypes), let data = pasteboard.data(forType: type) else {
            return nil
        }
        return [.data(data, name: nil)]
    }

    /// Files a drag promises to write (Photos, a browser's image, the screenshot thumbnail) that are images.
    static func imagePromises(_ pasteboard: NSPasteboard) -> [NSFilePromiseReceiver] {
        let receivers = pasteboard.readObjects(forClasses: [NSFilePromiseReceiver.self], options: nil) as? [NSFilePromiseReceiver] ?? []
        return receivers.filter { receiver in
            receiver.fileTypes.contains { UTType($0)?.conforms(to: .image) ?? false }
        }
    }

    static func hasImages(_ pasteboard: NSPasteboard) -> Bool {
        hasAttachableImages(pasteboard) || !imagePromises(pasteboard).isEmpty
    }

    /// Writes the promised images into a fresh temporary folder and hands their URLs over on the main thread.
    static func receive(_ promises: [NSFilePromiseReceiver], then attach: @escaping @MainActor ([MorphPickedImage]) -> Void) {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("morph-drop-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let queue = OperationQueue()
        let group = DispatchGroup()
        let received = ReceivedFiles()
        for promise in promises {
            group.enter()
            promise.receivePromisedFiles(atDestination: folder, options: [:], operationQueue: queue) { url, error in
                if error == nil {
                    received.append(url)
                }
                group.leave()
            }
        }
        group.notify(queue: .main) {
            let picked = received.urls.sorted { $0.lastPathComponent < $1.lastPathComponent }.map { MorphPickedImage.file($0) }
            MainActor.assumeIsolated {
                attach(picked)
            }
        }
    }

    /// The files a drop's promises wrote, collected from the queue they arrive on.
    private final class ReceivedFiles: @unchecked Sendable {
        private let lock = NSLock()
        private var stored: [URL] = []

        var urls: [URL] {
            lock.withLock { stored }
        }

        func append(_ url: URL) {
            lock.withLock { stored.append(url) }
        }
    }
}

/// The composer's text field on the Mac: an NSTextView in a scroll view that grows up to `maxLines`.
/// Uses `MorphFastTextBinding` so SwiftUI's `AttributeGraph` never diffs a 200KB `String` via `_stringCompareSlow`.
struct MorphComposerTextInput: View {
    private let textBinding: MorphFastTextBinding
    let placeholder: String
    /// A key drawn as a keycap after the placeholder, such as Tab when the placeholder is a suggestion Tab fills in.
    var placeholderKey: String?
    @Binding var isFocused: Bool
    var maxLines: Int
    /// Reserve both lines before typing: a trailing newline and the first Korean glyph can have different heights.
    private static let twoLineHeight = ceil(NSLayoutManager().defaultLineHeight(for: font) * 2)
    var minHeight: CGFloat
    var keys: MorphComposerKeyHandlers
    var images: MorphComposerImageIntake?
    var textBridge: MorphComposerTextBridge?
    var allowsConversationEdgeScrollWhenEmpty: Bool
    var externalSyncRevision: Int?

    init(
        text: Binding<String>,
        placeholder: String,
        placeholderKey: String? = nil,
        isFocused: Binding<Bool>,
        maxLines: Int = 8,
        minHeight: CGFloat = Self.twoLineHeight,
        keys: MorphComposerKeyHandlers,
        images: MorphComposerImageIntake? = nil,
        textBridge: MorphComposerTextBridge? = nil,
        allowsConversationEdgeScrollWhenEmpty: Bool = false,
        externalSyncRevision: Int? = nil
    ) {
        self.init(
            textBinding: MorphFastTextBinding(text),
            placeholder: placeholder,
            placeholderKey: placeholderKey,
            isFocused: isFocused,
            maxLines: maxLines,
            minHeight: minHeight,
            keys: keys,
            images: images,
            textBridge: textBridge,
            allowsConversationEdgeScrollWhenEmpty: allowsConversationEdgeScrollWhenEmpty,
            externalSyncRevision: externalSyncRevision
        )
    }

    init(
        textBinding: MorphFastTextBinding,
        placeholder: String,
        placeholderKey: String? = nil,
        isFocused: Binding<Bool>,
        maxLines: Int = 8,
        minHeight: CGFloat = Self.twoLineHeight,
        keys: MorphComposerKeyHandlers,
        images: MorphComposerImageIntake? = nil,
        textBridge: MorphComposerTextBridge? = nil,
        allowsConversationEdgeScrollWhenEmpty: Bool = false,
        externalSyncRevision: Int? = nil
    ) {
        self.textBinding = textBinding
        self.placeholder = placeholder
        self.placeholderKey = placeholderKey
        self._isFocused = isFocused
        self.maxLines = maxLines
        self.minHeight = minHeight
        self.keys = keys
        self.images = images
        self.textBridge = textBridge
        self.allowsConversationEdgeScrollWhenEmpty = allowsConversationEdgeScrollWhenEmpty
        self.externalSyncRevision = externalSyncRevision
    }

    var body: some View {
        // When an external sync revision is available (either passed explicitly or via `MorphFastTextBinding`),
        // observe ONLY that revision so normal user typing never triggers `updateNSView`.
        // Fall back to touching `.isEmpty` (O(1)) only for legacy callers without an external sync revision.
        let resolvedSyncRevision = externalSyncRevision ?? textBinding.externalSyncRevision?()
        let _: Bool = resolvedSyncRevision == nil ? textBinding.get().isEmpty : false
        return MorphComposerNSViewRepresentable(
            textBinding: textBinding,
            placeholder: placeholder,
            placeholderKey: placeholderKey,
            isFocused: $isFocused,
            maxLines: maxLines,
            minHeight: minHeight,
            keys: keys,
            images: images,
            textBridge: textBridge,
            allowsConversationEdgeScrollWhenEmpty: allowsConversationEdgeScrollWhenEmpty,
            externalSyncRevision: resolvedSyncRevision
        )
    }

    static var font: NSFont {
        .systemFont(ofSize: AnymorphTypeScale.reading.size)
    }

    /// `foreground.primary` for AppKit: #161616 on light, #FAFAFA on dark.
    static let textColor = NSColor(name: nil) { appearance in
        appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
            ? NSColor(srgbRed: 0.98, green: 0.98, blue: 0.98, alpha: 1)
            : NSColor(srgbRed: 0.086, green: 0.086, blue: 0.086, alpha: 1)
    }
}

struct MorphComposerNSViewRepresentable: NSViewRepresentable {
    let textBinding: MorphFastTextBinding
    let placeholder: String
    var placeholderKey: String? = nil
    @Binding var isFocused: Bool
    var maxLines: Int = 8
    var minHeight: CGFloat
    var keys: MorphComposerKeyHandlers
    var images: MorphComposerImageIntake?
    var textBridge: MorphComposerTextBridge? = nil
    var allowsConversationEdgeScrollWhenEmpty: Bool = false
    var externalSyncRevision: Int? = nil

    func makeCoordinator() -> Coordinator {
        Coordinator(self)
    }

    func makeNSView(context: Context) -> NSScrollView {
        let storage = NSTextStorage()
        let layout = MorphComposerLayoutManager()
        // Allow non-contiguous viewport layout so pasting 100KB–200KB does not force contiguous layout from glyph 0.
        layout.allowsNonContiguousLayout = true
        storage.addLayoutManager(layout)
        let container = NSTextContainer(size: NSSize(width: 0, height: CGFloat.greatestFiniteMagnitude))
        container.widthTracksTextView = true
        container.lineFragmentPadding = 0
        layout.addTextContainer(container)

        let textView = MorphComposerNSTextView(frame: .zero, textContainer: container)
        textView.configure(font: MorphComposerTextInput.font, color: MorphComposerTextInput.textColor)
        // Lists draw as lists: bullets as circles, medium numbers, hanging indents.
        storage.delegate = textView.listStyler
        textView.delegate = context.coordinator
        textView.coordinator = context.coordinator
        textView.placeholder = placeholder
        textView.placeholderKey = placeholderKey
        textView.allowsConversationEdgeScrollWhenEmpty = allowsConversationEdgeScrollWhenEmpty
        let initialText = textBinding.get()
        textView.string = initialText
        textView.syncEmptyTracking()
        context.coordinator.lastSyncedText = initialText
        context.coordinator.attach(textView: textView)

        let scroll = MorphComposerScrollView()
        scroll.drawsBackground = false
        scroll.contentView.drawsBackground = false
        scroll.borderType = .noBorder
        scroll.hasVerticalScroller = true
        scroll.hasHorizontalScroller = false
        scroll.autohidesScrollers = true
        scroll.scrollerStyle = .overlay
        scroll.horizontalScrollElasticity = .none
        scroll.verticalScrollElasticity = .none
        scroll.documentView = textView
        textView.autoresizingMask = [.width]
        return scroll
    }

    func updateNSView(_ scroll: NSScrollView, context: Context) {
        context.coordinator.parent = self
        guard let textView = scroll.documentView as? MorphComposerNSTextView else { return }
        context.coordinator.attach(textView: textView)
        textView.allowsConversationEdgeScrollWhenEmpty = allowsConversationEdgeScrollWhenEmpty
        let isEnabled = context.environment.isEnabled
        if scroll.isHidden == isEnabled {
            scroll.isHidden = !isEnabled
        }
        if textView.isEditable != isEnabled {
            textView.isEditable = isEnabled
        }
        if textView.isSelectable != isEnabled {
            textView.isSelectable = isEnabled
        }
        let currentText = textBinding.get()
        if !currentText.isByteEqual(to: context.coordinator.lastSyncedText), !textView.hasMarkedText() {
            // A send, a mention or an edit put new text in the field: the caret goes to its end, and the field's
            // undo history, which refers to the text it replaced, starts over.
            context.coordinator.undo.removeAllActions()
            context.coordinator.lastSyncedText = currentText
            context.coordinator.recalledText = nil
            textView.string = currentText
            textView.syncEmptyTracking()
            textView.invalidateFittingHeightCache()
            textView.setSelectedRange(NSRange(location: textView.textStorage?.length ?? 0, length: 0))
            textView.scrollRangeToVisible(textView.selectedRange())
            scroll.invalidateIntrinsicContentSize()
        }
        if textView.placeholder != placeholder {
            textView.placeholder = placeholder
        }
        if textView.placeholderKey != placeholderKey {
            textView.placeholderKey = placeholderKey
        }
        context.coordinator.syncFocus(for: textView, isEnabled: isEnabled)
    }

    func sizeThatFits(_ proposal: ProposedViewSize, nsView scroll: NSScrollView, context: Context) -> CGSize? {
        guard let textView = scroll.documentView as? MorphComposerNSTextView else { return nil }
        let width = proposal.width ?? scroll.bounds.width
        guard width.isFinite, width > 0 else { return nil }
        let height = textView.fittingHeight(width: width, maxLines: maxLines, minHeight: minHeight)
        context.coordinator.lastReportedFittingHeight = height
        return CGSize(width: width, height: height)
    }

    @MainActor
    final class Coordinator: NSObject, NSTextViewDelegate {
        var parent: MorphComposerNSViewRepresentable
        /// The field's own undo history, apart from the window's.
        let undo = UndoManager()
        var lastReportedFittingHeight: CGFloat = 0
        var lastSyncedText: String = ""
        /// The sent request ↑ or ↓ last brought back, until the member edits it or other text replaces it.
        var recalledText: String?
        private var cachedCanPasteChangeCount: Int = -1
        private var cachedCanPasteResult: Bool = false
        weak var attachedTextView: MorphComposerNSTextView?
        private weak var attachedBridge: MorphComposerTextBridge?
        private var isApplyingDictationPatch = false
        private var hasDeferredDictationPatch = false
        var hasPendingMarkedTextCommit = false
        var focusSync = MacComposerFocusSync()

        init(_ parent: MorphComposerNSViewRepresentable) {
            self.parent = parent
        }

        func attach(textView: MorphComposerNSTextView) {
            if attachedTextView === textView && attachedBridge === parent.textBridge {
                return
            }
            attachedTextView = textView
            attachedBridge = parent.textBridge
            guard let bridge = parent.textBridge else { return }
            bridge.currentSelection = { [weak textView] in
                guard let textView else { return nil }
                let range = textView.selectedRange()
                guard range.location != NSNotFound else { return nil }
                return VoiceTextRange(location: range.location, length: range.length)
            }
            bridge.selectionWindow = { [weak textView] maxBefore, maxAfter in
                guard let textView, let storage = textView.textStorage else { return nil }
                let range = textView.selectedRange()
                guard range.location != NSNotFound else { return nil }
                let total = storage.length
                let caret = min(max(0, range.location), total)
                let ns = storage.string as NSString
                var start = max(0, caret - maxBefore)
                if start > 0 && start < total {
                    start = ns.rangeOfComposedCharacterSequence(at: start).location
                }
                var end = min(total, caret + maxAfter)
                if end > start && end < total {
                    let composed = ns.rangeOfComposedCharacterSequence(at: end - 1)
                    end = min(total, composed.location + composed.length)
                }
                let slice = ns.substring(with: NSRange(location: start, length: max(0, end - start)))
                return MorphComposerTextBridge.SelectionWindow(
                    windowText: slice,
                    windowStartUTF16: start,
                    caretOffsetInWindowUTF16: caret - start
                )
            }
            bridge.isComposingMarkedText = { [weak textView] in
                textView?.hasMarkedText() ?? false
            }
            bridge.commitMarkedText = { [weak textView] in
                if textView?.hasMarkedText() == true { textView?.unmarkText() }
            }
            bridge.applyDictationPatch = { [weak self] patch in
                self?.applySurgicalDictationPatch(patch) ?? false
            }
        }

        /// Replaces only the dictated UTF-16 range in the live `NSTextStorage` while preserving the member's
        /// undo stack, caret position (when editing elsewhere), and active Korean/CJK IME marked text.
        private func applySurgicalDictationPatch(_ patch: VoiceDictationTextPatch) -> Bool {
            guard let textView = attachedTextView, let storage = textView.textStorage else { return false }
            if textView.hasMarkedText() {
                hasDeferredDictationPatch = true
                return true
            }
            hasDeferredDictationPatch = false

            let currentLen = storage.length
            let oldSel = textView.selectedRange()
            let replaced = patch.replacedRange.clamped(utf16Length: currentLen)
            let nsReplaced = NSRange(location: replaced.location, length: replaced.length)
            let replacementUTF16 = (patch.replacementText as NSString).length
            let delta = replacementUTF16 - replaced.length

            let caretFollowedDictation = oldSel.length == 0
                && oldSel.location >= replaced.location
                && oldSel.location <= replaced.end

            isApplyingDictationPatch = true
            defer { isApplyingDictationPatch = false }

            storage.beginEditing()
            storage.replaceCharacters(in: nsReplaced, with: patch.replacementText)
            let updatedLen = storage.length
            if updatedLen > 0 {
                let insertedRange = NSRange(
                    location: min(replaced.location, updatedLen),
                    length: min(replacementUTF16, max(0, updatedLen - replaced.location))
                )
                if insertedRange.length > 0 {
                    storage.setAttributes([
                        .font: MorphComposerTextInput.font,
                        .foregroundColor: MorphComposerTextInput.textColor,
                    ], range: insertedRange)
                }
            }
            storage.endEditing()

            // Guard against any drift if external edits raced with the patch.
            if textView.string != patch.fullText {
                textView.string = patch.fullText
            }
            textView.syncEmptyTracking()
            textView.invalidateFittingHeightCache()

            let finalLen = storage.length
            let nextSelection: NSRange
            if caretFollowedDictation {
                nextSelection = NSRange(location: min(patch.dictationEndUTF16, finalLen), length: 0)
            } else if oldSel.location > replaced.end {
                let shiftedLoc = min(max(0, oldSel.location + delta), finalLen)
                let clampedLen = min(oldSel.length, max(0, finalLen - shiftedLoc))
                nextSelection = NSRange(location: shiftedLoc, length: clampedLen)
            } else {
                let clampedLoc = min(max(0, oldSel.location), finalLen)
                let clampedLen = min(oldSel.length, max(0, finalLen - clampedLoc))
                nextSelection = NSRange(location: clampedLoc, length: clampedLen)
            }
            textView.setSelectedRange(nextSelection)
            if caretFollowedDictation {
                textView.scrollRangeToVisible(nextSelection)
            }
            lastSyncedText = patch.fullText
            if !parent.textBinding.get().isByteEqual(to: patch.fullText) {
                parent.textBinding.set(patch.fullText)
            }
            updateFittingHeight(for: textView)
            return true
        }

        private func updateFittingHeight(for textView: NSTextView) {
            guard let scroll = textView.enclosingScrollView else { return }
            if let field = textView as? MorphComposerNSTextView {
                let width = scroll.contentSize.width > 0 ? scroll.contentSize.width : scroll.bounds.width
                if width > 0 {
                    let nextHeight = field.fittingHeight(
                        width: width,
                        maxLines: parent.maxLines,
                        minHeight: parent.minHeight
                    )
                    if abs(nextHeight - lastReportedFittingHeight) > 0.5 {
                        lastReportedFittingHeight = nextHeight
                        scroll.invalidateIntrinsicContentSize()
                    }
                    return
                }
            }
            scroll.invalidateIntrinsicContentSize()
        }

        func undoManager(for view: NSTextView) -> UndoManager? {
            undo
        }

        func textDidChange(_ notification: Notification) {
            guard let textView = notification.object as? NSTextView else { return }
            guard !isApplyingDictationPatch else { return }
            let current = textView.string
            lastSyncedText = current
            recalledText = nil
            parent.textBinding.set(current)
            updateFittingHeight(for: textView)
            let isComposing = textView.hasMarkedText()
            parent.textBridge?.onLiveUserEdit?(current, isComposing)
            if isComposing {
                hasPendingMarkedTextCommit = true
            } else {
                hasDeferredDictationPatch = false
                hasPendingMarkedTextCommit = false
                parent.textBridge?.onUserTextChange?(current)
                parent.textBridge?.onMarkedTextSafeChange?(current)
                parent.textBridge?.onMarkedTextCommitted?(current)
            }
        }

        func flushPendingMarkedTextCommitIfNeeded(for textView: NSTextView) {
            guard hasPendingMarkedTextCommit, !isApplyingDictationPatch, !textView.hasMarkedText() else { return }
            hasPendingMarkedTextCommit = false
            hasDeferredDictationPatch = false
            let current = textView.string
            if !current.isByteEqual(to: lastSyncedText) {
                lastSyncedText = current
                parent.textBinding.set(current)
            }
            parent.textBridge?.onUserTextChange?(current)
            parent.textBridge?.onMarkedTextSafeChange?(current)
            parent.textBridge?.onMarkedTextCommitted?(current)
        }

        func textViewDidChangeSelection(_ notification: Notification) {
            guard !isApplyingDictationPatch,
                  let textView = notification.object as? NSTextView,
                  !textView.hasMarkedText() else { return }
            flushPendingMarkedTextCommitIfNeeded(for: textView)
            // Typing next to a list marker must not pick up its weight, indent or circle; the list styler styles
            // what is typed.
            if let field = textView as? MorphComposerNSTextView {
                field.resetTypingAttributes()
            }
            let range = textView.selectedRange()
            guard range.location != NSNotFound else { return }
            parent.textBridge?.onSelectionChange?(VoiceTextRange(location: range.location, length: range.length))
        }

        func syncFocus(for textView: MorphComposerNSTextView, isEnabled: Bool) {
            let isAttached = textView.window != nil
            let isFirstResponder = textView.window?.firstResponder === textView
            let action = focusSync.reconcile(
                bindingIsFocused: parent.isFocused,
                isEnabled: isEnabled,
                isAttachedToWindow: isAttached,
                isFirstResponder: isFirstResponder
            )
            switch action {
            case .none:
                break
            case .becomeFirstResponder:
                // Focus moves after SwiftUI's update, since changing the responder during one updates SwiftUI again.
                DispatchQueue.main.async { [weak self, weak textView] in
                    guard let self, let textView,
                          self.focusSync.desiredFocus,
                          textView.isEditable,
                          let window = textView.window,
                          window.firstResponder !== textView else { return }
                    if !window.makeFirstResponder(textView) {
                        self.focusSync.didFailBecomeFirstResponder()
                    }
                }
            case .resignFirstResponder:
                DispatchQueue.main.async { [weak self, weak textView] in
                    guard let self, let textView,
                          !self.focusSync.desiredFocus,
                          let window = textView.window,
                          window.firstResponder === textView else { return }
                    window.makeFirstResponder(nil)
                }
            }
        }

        func focusChanged(_ focused: Bool, deferBindingWrite: Bool = false) {
            if focused {
                focusSync.didBecomeFirstResponder()
            } else {
                focusSync.didResignFirstResponder()
            }
            guard parent.isFocused != focused else { return }
            if deferBindingWrite {
                DispatchQueue.main.async { [weak self] in
                    guard let self, self.focusSync.desiredFocus == focused, self.parent.isFocused != focused else { return }
                    self.parent.isFocused = focused
                }
            } else {
                parent.isFocused = focused
            }
        }

        func textView(_ textView: NSTextView, doCommandBy selector: Selector) -> Bool {
            let keys = parent.keys
            switch selector {
            case #selector(NSResponder.insertNewline(_:)):
                let flags = NSApp.currentEvent?.modifierFlags.intersection(.deviceIndependentFlagsMask) ?? []
                if keys.returnInsertsNewline || flags.contains(.shift) || flags.contains(.option) {
                    // In a list, the new line starts the next item, as in Codex.
                    if applyListEdit(MorphComposerListEditing.newline(in:selection:), in: textView) { return true }
                    textView.insertNewlineIgnoringFieldEditor(nil)
                    return true
                }
                if keys.acceptSelection?() == true {
                    return true
                }
                keys.submit()
                // Clear AppKit's `setHiddenUntilMouseMoves(true)` from `NSTextView.keyDown` on the next tick
                // so SwiftUI `.onHover` across the window works immediately after pressing Return to send.
                DispatchQueue.main.async {
                    NotificationCenter.default.post(name: .morphCursorRevealAfterSubmit, object: nil)
                }
                return true
            case #selector(NSResponder.moveUp(_:)):
                if keys.moveSelection?(-1) == true { return true }
                // ↑ moves through a multi-line request as usual. As in Codex, ↑ on its first line first takes the
                // caret to the start of the field, and only ↑ from there brings back the request sent before.
                guard let history = keys.history,
                      let field = textView as? MorphComposerNSTextView,
                      field.caretIsOnFirstLine else { return false }
                if field.selectedRange().location > 0 {
                    field.placeCaret(at: 0)
                    return true
                }
                guard let step = history(-1) else { return false }
                showHistoryStep(step, in: field)
                return true
            case #selector(NSResponder.moveDown(_:)):
                if keys.moveSelection?(1) == true { return true }
                guard let history = keys.history,
                      let field = textView as? MorphComposerNSTextView else { return false }
                // A request just brought back and still untouched, with the caret where ↑ left it: ↓ goes on to the
                // newer one, as ↑ went to the older one.
                if isShowingRecalledRequest(in: field) {
                    guard let step = history(1) else { return false }
                    showHistoryStep(step, in: field)
                    return true
                }
                // Otherwise ↓ on the last line first takes the caret to the end of the field.
                guard field.caretIsOnLastLine else { return false }
                let end = field.textStorage?.length ?? 0
                if field.selectedRange().location < end {
                    field.placeCaret(at: end)
                    return true
                }
                guard let step = history(1) else { return false }
                showHistoryStep(step, in: field)
                return true
            case #selector(NSResponder.insertNewlineIgnoringFieldEditor(_:)):
                return applyListEdit(MorphComposerListEditing.newline(in:selection:), in: textView)
            case #selector(NSResponder.cancelOperation(_:)):
                _ = keys.escape?()
                return true
            case #selector(NSResponder.insertTab(_:)):
                // An open popover takes Tab first; on a list item Tab nests it, before the composer's own Tab.
                if keys.acceptSelection?() == true { return true }
                if applyListEdit(MorphComposerListEditing.indent(in:selection:), in: textView) { return true }
                if keys.tab?() == true { return true }
                textView.window?.selectNextKeyView(nil)
                return true
            case #selector(NSResponder.insertBacktab(_:)):
                if applyListEdit(MorphComposerListEditing.outdent(in:selection:), in: textView) { return true }
                if keys.backtab?() == true { return true }
                textView.window?.selectPreviousKeyView(nil)
                return true
            default:
                return false
            }
        }

        // MARK: Lists

        /// Applies a list edit (the next item, a nested or lifted item) as one undoable change. False when the caret
        /// is not on a list item or a Korean syllable is still being composed, so the key does what it did.
        private func applyListEdit(
            _ makeEdit: (String, NSRange) -> MorphComposerListEditing.Edit?,
            in textView: NSTextView
        ) -> Bool {
            guard !textView.hasMarkedText(),
                  let edit = makeEdit(textView.string, textView.selectedRange()) else { return false }
            if edit.changesText {
                // Each list edit undoes on its own rather than with the typing around it.
                textView.breakUndoCoalescing()
                textView.insertText(edit.replacement, replacementRange: edit.range)
                textView.breakUndoCoalescing()
            }
            textView.setSelectedRange(edit.selection)
            textView.scrollRangeToVisible(edit.selection)
            return true
        }

        // MARK: Prompt history

        /// Puts the text a history step chose in the field at once, without waiting for SwiftUI's next update, which
        /// would put the caret at the end. A recalled request gets the caret at its start, so ↑ and ↓ keep stepping;
        /// the draft gets it at its end, so typing goes on where it stopped.
        private func showHistoryStep(_ step: MorphComposerHistoryStep, in field: MorphComposerNSTextView) {
            let text = parent.textBinding.get()
            if !text.isByteEqual(to: field.string) {
                undo.removeAllActions()
                field.string = text
                field.syncEmptyTracking()
                field.invalidateFittingHeightCache()
                updateFittingHeight(for: field)
            }
            lastSyncedText = text
            recalledText = step == .recalled ? text : nil
            field.placeCaret(at: step == .recalled ? 0 : (field.textStorage?.length ?? 0))
        }

        /// Whether the field shows, unedited, the request ↑ or ↓ last brought back, with the caret at its start.
        private func isShowingRecalledRequest(in field: MorphComposerNSTextView) -> Bool {
            guard let recalledText, field.selectedRange() == NSRange(location: 0, length: 0),
                  !field.hasMarkedText() else { return false }
            return recalledText.isByteEqual(to: field.string)
        }

        // MARK: Images

        /// A paste with images attaches them; anything else pastes as text.
        func paste(from pasteboard: NSPasteboard) -> Bool {
            guard let intake = parent.images, let picked = MorphPasteboardImages.images(pasteboard) else { return false }
            intake.attach(picked)
            return true
        }

        func canPaste(from pasteboard: NSPasteboard) -> Bool {
            guard parent.images != nil else { return false }
            let count = pasteboard.changeCount
            if count == cachedCanPasteChangeCount {
                return cachedCanPasteResult
            }
            let result = MorphPasteboardImages.hasAttachableImages(pasteboard)
            cachedCanPasteChangeCount = count
            cachedCanPasteResult = result
            return result
        }

        func canDrop(_ pasteboard: NSPasteboard) -> Bool {
            parent.images != nil && MorphPasteboardImages.hasImages(pasteboard)
        }

        func drop(_ pasteboard: NSPasteboard) -> Bool {
            guard let intake = parent.images else { return false }
            intake.onDropTargetChange(false)
            if let picked = MorphPasteboardImages.images(pasteboard) {
                intake.attach(picked)
                return true
            }
            let promises = MorphPasteboardImages.imagePromises(pasteboard)
            guard !promises.isEmpty else { return false }
            MorphPasteboardImages.receive(promises) { picked in
                intake.attach(picked)
            }
            return true
        }

        func dropTargetChanged(_ targeted: Bool) {
            parent.images?.onDropTargetChange(targeted)
        }
    }
}

/// The field's scroll view. The text view fills at least its visible height, so a click anywhere in the field
/// puts the caret in the text.
final class MorphComposerScrollView: NSScrollView {
    override func layout() {
        super.layout()
        guard let textView = documentView as? NSTextView else { return }
        let height = contentSize.height
        if abs(textView.minSize.height - height) > 0.5 {
            textView.minSize = NSSize(width: 0, height: height)
            if textView.frame.size.height < height {
                textView.frame.size.height = height
            }
        }
    }
}

/// The text view behind `MorphComposerTextInput`: plain text, a drawn placeholder, and images taken from pastes and drops.
final class MorphComposerNSTextView: NSTextView {
    weak var coordinator: MorphComposerNSViewRepresentable.Coordinator?
    var allowsConversationEdgeScrollWhenEmpty = false
    /// Styles Markdown lists as lists; the text storage holds it weakly.
    let listStyler = MorphComposerListStyler(font: MorphComposerTextInput.font, color: MorphComposerTextInput.textColor)
    var placeholder = "" {
        didSet {
            guard oldValue != placeholder else { return }
            needsDisplay = true
            setAccessibilityPlaceholderValue(placeholder)
        }
    }
    var placeholderKey: String? {
        didSet {
            guard oldValue != placeholderKey else { return }
            needsDisplay = true
        }
    }
    private var isDropTargeted = false
    private let cursorGuard = MorphMacTextViewCursorGuard()

    private var textVersion: UInt64 = 0
    private var wasEmpty: Bool = true
    private var cachedHeightVersion: UInt64 = 0
    private var cachedMaxLines: Int = 0
    private var cachedMinHeight: CGFloat = 0
    private var heightByQuantizedWidth: [CGFloat: CGFloat] = [:]
    private var lastMeasuredWidth: CGFloat = 0
    private var lastMeasuredMaxLines: Int = 0
    private var lastMeasuredMinHeight: CGFloat = 0
    private var lastMeasuredHeight: CGFloat = 0
    private var lastMeasuredPrefixEndUTF16: Int = 0
    private var minEditedLocationSinceMeasure: Int = Int.max
    private var sawShouldChangeTextSinceLastDidChange: Bool = false

    /// Detached offscreen layout scratchpad used to measure bounded prefixes up to `maxLines` without mutating
    /// the live `NSTextContainer` or forcing full-document layout on 200KB+ pastes.
    @MainActor
    private final class OffscreenMeasurer {
        static let shared = OffscreenMeasurer()
        let storage = NSTextStorage()
        let layout = NSLayoutManager()
        let container = NSTextContainer(size: NSSize(width: 0, height: CGFloat.greatestFiniteMagnitude))
        /// Lays lists out as the field draws them, so their hanging indents wrap the same way.
        let listStyler = MorphComposerListStyler(font: MorphComposerTextInput.font, color: MorphComposerTextInput.textColor)

        private init() {
            storage.addLayoutManager(layout)
            container.widthTracksTextView = false
            container.lineFragmentPadding = 0
            layout.addTextContainer(container)
        }

        func measureHeight(
            prefix: String,
            font: NSFont,
            width: CGFloat,
            maxLines: Int,
            lineHeight: CGFloat,
            lineFragmentPadding: CGFloat
        ) -> CGFloat {
            container.lineFragmentPadding = lineFragmentPadding
            container.maximumNumberOfLines = maxLines + 1
            container.size = NSSize(width: width, height: ceil(lineHeight * CGFloat(maxLines + 2)))
            storage.beginEditing()
            storage.replaceCharacters(in: NSRange(location: 0, length: storage.length), with: prefix)
            storage.setAttributes([.font: font], range: NSRange(location: 0, length: storage.length))
            listStyler.font = font
            listStyler.restyle(storage, range: NSRange(location: 0, length: storage.length))
            storage.endEditing()
            layout.ensureLayout(for: container)
            var used = layout.usedRect(for: container).height
            if !layout.extraLineFragmentRect.isEmpty {
                used = max(used, layout.extraLineFragmentRect.maxY)
            }
            return used
        }
    }

    func syncEmptyTracking() {
        wasEmpty = (textStorage?.length ?? 0) == 0
    }

    func invalidateFittingHeightCache(resetClampedTracking: Bool = true) {
        textVersion &+= 1
        heightByQuantizedWidth.removeAll(keepingCapacity: true)
        if resetClampedTracking {
            lastMeasuredHeight = 0
            lastMeasuredPrefixEndUTF16 = 0
            minEditedLocationSinceMeasure = 0
        }
    }

    private func storeCachedHeight(_ height: CGFloat, for quantizedWidth: CGFloat) {
        if heightByQuantizedWidth.count >= 8 {
            heightByQuantizedWidth.removeAll(keepingCapacity: true)
        }
        heightByQuantizedWidth[quantizedWidth] = height
    }

    private static func isPlainSingleLineFast(_ ns: NSString, length: Int, availableWidth: CGFloat) -> Bool {
        guard length > 0 else { return true }
        let first = ns.character(at: 0)
        // Leading spaces/tabs or list-marker characters may receive hanging/first-line indents from `listStyler`.
        if first == 0x20 || first == 0x09 || first == 0x2D || first == 0x2A || first == 0x2B || (0x30...0x39).contains(first) {
            if CGFloat(length) * 18.0 + 110.0 >= availableWidth {
                return false
            }
        }
        for i in 0..<length {
            let ch = ns.character(at: i)
            if ch == 0x0A || ch == 0x0D || ch == 0x09 || ch == 0x2028 || ch == 0x2029 {
                return false
            }
        }
        return true
    }

    private static func nthNewlineEndUTF16(_ ns: NSString, maxLines: Int) -> Int? {
        guard maxLines > 0 else { return nil }
        let total = ns.length
        guard total > 0 else { return nil }
        var newlines = 0
        var searchLocation = 0
        while searchLocation < total {
            let found = ns.range(
                of: "\n",
                options: [],
                range: NSRange(location: searchLocation, length: total - searchLocation)
            )
            if found.location == NSNotFound {
                return nil
            }
            newlines += 1
            if newlines >= maxLines {
                return found.location + 1
            }
            searchLocation = found.location + 1
        }
        return nil
    }

    private func measureLiveLayoutHeight(
        layout: NSLayoutManager,
        storageLength: Int,
        quantizedWidth: CGFloat,
        maxLines: Int,
        lineHeight: CGFloat,
        minHeight: CGFloat,
        maxHeight: CGFloat
    ) -> (height: CGFloat, prefixEndUTF16: Int) {
        let boundedUTF16 = ComposerTextMetrics.boundedMeasurementUTF16Length(
            totalUTF16Length: storageLength,
            availableWidth: Double(quantizedWidth),
            maxLines: maxLines
        )
        let charRange = NSRange(location: 0, length: boundedUTF16)
        layout.ensureLayout(forCharacterRange: charRange)
        let glyphRange = layout.glyphRange(forCharacterRange: charRange, actualCharacterRange: nil)

        var lineCount = 0
        var maxUsedY: CGFloat = 0
        var clampedPrefixEndUTF16 = boundedUTF16
        if glyphRange.length > 0 {
            layout.enumerateLineFragments(forGlyphRange: glyphRange) { rect, usedRect, _, lineGlyphRange, stop in
                lineCount += 1
                if lineCount <= maxLines {
                    maxUsedY = max(maxUsedY, max(rect.maxY, usedRect.maxY))
                }
                if lineCount > maxLines {
                    let cRange = layout.characterRange(forGlyphRange: lineGlyphRange, actualGlyphRange: nil)
                    clampedPrefixEndUTF16 = NSMaxRange(cRange)
                    stop.pointee = true
                } else if lineCount == maxLines {
                    let cRange = layout.characterRange(forGlyphRange: lineGlyphRange, actualGlyphRange: nil)
                    clampedPrefixEndUTF16 = NSMaxRange(cRange)
                }
            }
        }
        if lineCount > maxLines {
            return (maxHeight, clampedPrefixEndUTF16)
        }
        if boundedUTF16 == storageLength, !layout.extraLineFragmentRect.isEmpty {
            maxUsedY = max(maxUsedY, layout.extraLineFragmentRect.maxY)
            lineCount += 1
            if lineCount > maxLines {
                return (maxHeight, storageLength)
            }
        }
        let resolvedUsed = max(maxUsedY, CGFloat(max(1, lineCount)) * lineHeight)
        let clamped = min(max(ceil(resolvedUsed), minHeight), maxHeight)
        return (clamped, clampedPrefixEndUTF16)
    }

    func configure(font: NSFont, color: NSColor) {
        isRichText = false
        importsGraphics = false
        allowsImageEditing = false
        usesFontPanel = false
        allowsUndo = true
        drawsBackground = false
        self.font = font
        textColor = color
        insertionPointColor = color
        selectedTextAttributes = [.backgroundColor: AnymorphColor.nsTextSelectionBackground]
        typingAttributes = [.font: font, .foregroundColor: color]
        listStyler.font = font
        listStyler.color = color
        textContainerInset = .zero
        isVerticallyResizable = true
        isHorizontallyResizable = false
        minSize = .zero
        maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        // A request often holds code: no curly quotes, dashes, replacements or corrections.
        isAutomaticQuoteSubstitutionEnabled = false
        isAutomaticDashSubstitutionEnabled = false
        isAutomaticTextReplacementEnabled = false
        isAutomaticSpellingCorrectionEnabled = false
        isAutomaticTextCompletionEnabled = false
        isContinuousSpellCheckingEnabled = false
        isGrammarCheckingEnabled = false
        isAutomaticLinkDetectionEnabled = false
        isAutomaticDataDetectionEnabled = false
        smartInsertDeleteEnabled = false
        updateDragTypeRegistration()
    }

    /// The height the field takes at `width`: its lines, at least `minHeight`, at most `maxLines` lines.
    /// Never mutates the live `textContainer.size`: probing a hypothetical width (e.g. `NSHostingView.minSize()`)
    /// uses a detached offscreen layout manager so AppKit never re-dirties constraints, layout or display.
    func fittingHeight(width: CGFloat, maxLines: Int, minHeight: CGFloat) -> CGFloat {
        // NSTextView.font can be the first glyph's fallback (e.g. Korean), which is shorter
        // than the system font used for subsequent lines and blank paragraphs.
        let activeFont = MorphComposerTextInput.font
        let lineHeight = layoutManager?.defaultLineHeight(for: activeFont) ?? ceil(activeFont.ascender - activeFont.descender + activeFont.leading)
        let maxHeight = ceil(lineHeight * CGFloat(maxLines))
        let singleLineHeight = min(max(ceil(lineHeight), minHeight), maxHeight)
        guard let storage = textStorage, storage.length > 0 else {
            lastMeasuredWidth = 0
            lastMeasuredHeight = singleLineHeight
            lastMeasuredPrefixEndUTF16 = 0
            minEditedLocationSinceMeasure = Int.max
            return singleLineHeight
        }
        let quantizedWidth = (width * 2).rounded() / 2
        if cachedHeightVersion != textVersion
            || cachedMaxLines != maxLines
            || abs(cachedMinHeight - minHeight) > 0.25 {
            cachedHeightVersion = textVersion
            cachedMaxLines = maxLines
            cachedMinHeight = minHeight
            heightByQuantizedWidth.removeAll(keepingCapacity: true)
        }
        if let hit = heightByQuantizedWidth[quantizedWidth] {
            return hit
        }

        let liveContainerWidth = textContainer?.containerSize.width ?? 0
        let matchesLiveWidth = liveContainerWidth > 0 && abs(quantizedWidth - liveContainerWidth) <= 0.5

        // Already-clamped fast path: if height was already at `maxHeight` and every edit since that measurement
        // occurred at or after `lastMeasuredPrefixEndUTF16`, the field stays clamped without CoreText work.
        if lastMeasuredHeight >= maxHeight - 0.5,
           abs(lastMeasuredWidth - quantizedWidth) <= 0.25,
           lastMeasuredMaxLines == maxLines,
           abs(lastMeasuredMinHeight - minHeight) <= 0.25,
           lastMeasuredPrefixEndUTF16 > 0,
           storage.length >= lastMeasuredPrefixEndUTF16,
           minEditedLocationSinceMeasure >= lastMeasuredPrefixEndUTF16 {
            minEditedLocationSinceMeasure = Int.max
            storeCachedHeight(maxHeight, for: quantizedWidth)
            return maxHeight
        }

        let ns = storage.string as NSString
        let totalLen = ns.length

        // O(1) short single-line fast path: conservative wide-CJK bound (18pt per UTF-16 code unit) with no newlines.
        let shortLineCap = max(1, Int(floor(quantizedWidth / 18.0)))
        if totalLen < shortLineCap && Self.isPlainSingleLineFast(ns, length: totalLen, availableWidth: quantizedWidth) {
            if matchesLiveWidth || lastMeasuredWidth == 0 {
                lastMeasuredWidth = quantizedWidth
                lastMeasuredMaxLines = maxLines
                lastMeasuredMinHeight = minHeight
                lastMeasuredHeight = singleLineHeight
                lastMeasuredPrefixEndUTF16 = totalLen
                minEditedLocationSinceMeasure = Int.max
            }
            storeCachedHeight(singleLineHeight, for: quantizedWidth)
            return singleLineHeight
        }

        let result: CGFloat
        let measuredPrefixEndUTF16: Int
        if let nthNewlineEnd = Self.nthNewlineEndUTF16(ns, maxLines: maxLines) {
            result = maxHeight
            measuredPrefixEndUTF16 = nthNewlineEnd
        } else if matchesLiveWidth, let layout = layoutManager {
            let live = measureLiveLayoutHeight(
                layout: layout,
                storageLength: totalLen,
                quantizedWidth: quantizedWidth,
                maxLines: maxLines,
                lineHeight: lineHeight,
                minHeight: minHeight,
                maxHeight: maxHeight
            )
            result = live.height
            measuredPrefixEndUTF16 = live.prefixEndUTF16
        } else {
            let prefix = ComposerTextMetrics.boundedMeasurementPrefix(
                nsString: ns,
                availableWidth: Double(quantizedWidth),
                maxLines: maxLines
            )
            let used = OffscreenMeasurer.shared.measureHeight(
                prefix: prefix,
                font: activeFont,
                width: quantizedWidth,
                maxLines: maxLines,
                lineHeight: lineHeight,
                lineFragmentPadding: textContainer?.lineFragmentPadding ?? 0
            )
            result = min(max(ceil(used), minHeight), maxHeight)
            measuredPrefixEndUTF16 = (prefix as NSString).length
        }

        if matchesLiveWidth || lastMeasuredWidth == 0 {
            lastMeasuredWidth = quantizedWidth
            lastMeasuredMaxLines = maxLines
            lastMeasuredMinHeight = minHeight
            lastMeasuredHeight = result
            lastMeasuredPrefixEndUTF16 = measuredPrefixEndUTF16
            minEditedLocationSinceMeasure = Int.max
        }
        storeCachedHeight(result, for: quantizedWidth)
        return result
    }

    // MARK: Lists

    /// Typing attributes back to plain text, when the caret took a list marker's or a list line's.
    func resetTypingAttributes() {
        let attributes = typingAttributes
        guard attributes[.paragraphStyle] != nil
            || attributes[.kern] != nil
            || attributes[.morphComposerListMarker] != nil
            || attributes[.morphComposerBullet] != nil else { return }
        typingAttributes = [.font: listStyler.font, .foregroundColor: listStyler.color]
    }

    /// An edit that adds or removes a code fence line changes how every line below reads.
    override func shouldChangeText(in affectedCharRange: NSRange, replacementString: String?) -> Bool {
        guard super.shouldChangeText(in: affectedCharRange, replacementString: replacementString) else { return false }
        sawShouldChangeTextSinceLastDidChange = true
        minEditedLocationSinceMeasure = min(minEditedLocationSinceMeasure, affectedCharRange.location)
        if !listStyler.fenceMayHaveChanged, let replacementString {
            var replacementMayAffectFence = false
            for byte in replacementString.utf8 {
                if byte == 0x60 || byte == 0x7E || byte == 0x0A || byte == 0x0D {
                    replacementMayAffectFence = true
                    break
                }
            }
            let ns = (textStorage?.string ?? string) as NSString
            let length = ns.length
            let clampedLoc = min(max(0, affectedCharRange.location), length)
            var lineStart = 0
            var lineEnd = 0
            ns.getLineStart(&lineStart, end: &lineEnd, contentsEnd: nil, for: NSRange(location: clampedLoc, length: 0))
            let overlapsFencePrefix = (clampedLoc - lineStart) < 6
            let spansMultipleLines = affectedCharRange.length > 0 && NSMaxRange(affectedCharRange) > lineEnd
            if replacementMayAffectFence || overlapsFencePrefix || spansMultipleLines {
                // The lines the edit touches, before and after it: a fence line on either side flips the code state of
                // every line below.
                let lines = ns.lineRange(for: affectedCharRange)
                let before = ns.substring(with: lines)
                let after = (before as NSString).replacingCharacters(
                    in: NSRange(location: affectedCharRange.location - lines.location, length: affectedCharRange.length),
                    with: replacementString
                )
                listStyler.fenceMayHaveChanged = MorphComposerListLayout.containsFenceLine(before)
                    || MorphComposerListLayout.containsFenceLine(after)
            }
        }
        return true
    }

    // MARK: Caret line

    /// Moves the caret to `location` with nothing selected and scrolls it into view.
    func placeCaret(at location: Int) {
        let range = NSRange(location: min(max(location, 0), textStorage?.length ?? 0), length: 0)
        setSelectedRange(range)
        scrollRangeToVisible(range)
    }

    /// Whether the caret, with nothing selected, sits on the field's first visual line, wrapped lines included.
    var caretIsOnFirstLine: Bool {
        let selection = selectedRange()
        guard selection.length == 0, !hasMarkedText(), let storage = textStorage else { return false }
        let length = storage.length
        guard length > 0 else { return true }
        let ns = storage.string as NSString
        // Fast O(prefix) exit: any newline before the caret guarantees it is not on the first line.
        if ComposerTextMetrics.utf16RangeContainsNewline(ns, location: 0, length: min(selection.location, length)) {
            return false
        }
        guard let caret = caretLineRect(), let layout = layoutManager, layout.numberOfGlyphs > 0 else { return true }
        layout.ensureLayout(forCharacterRange: NSRange(location: 0, length: 1))
        let first = layout.lineFragmentRect(forGlyphAt: 0, effectiveRange: nil)
        return caret.minY <= first.minY + 0.5
    }

    /// Whether the caret, with nothing selected, sits on the field's last visual line, wrapped lines included.
    var caretIsOnLastLine: Bool {
        let selection = selectedRange()
        guard selection.length == 0, !hasMarkedText(), let storage = textStorage else { return false }
        let length = storage.length
        guard length > 0 else { return true }
        let ns = storage.string as NSString
        if selection.location < length,
           ComposerTextMetrics.utf16RangeContainsNewline(ns, location: selection.location, length: length - selection.location) {
            return false
        }
        guard let caret = caretLineRect(), let layout = layoutManager, layout.numberOfGlyphs > 0 else { return true }
        layout.ensureLayout(forCharacterRange: NSRange(location: length - 1, length: 1))
        let last = layout.extraLineFragmentRect.isEmpty
            ? layout.lineFragmentRect(forGlyphAt: layout.glyphIndexForCharacter(at: length - 1), effectiveRange: nil)
            : layout.extraLineFragmentRect
        return caret.maxY >= last.maxY - 0.5
    }

    /// The line fragment holding the caret, or nil while text is selected or marked.
    private func caretLineRect() -> NSRect? {
        let selection = selectedRange()
        guard selection.length == 0, !hasMarkedText(), let layout = layoutManager, let storage = textStorage else {
            return nil
        }
        let length = storage.length
        guard length > 0 else { return .zero }
        let charLoc = min(selection.location, length - 1)
        layout.ensureLayout(forCharacterRange: NSRange(location: charLoc, length: 1))
        guard layout.numberOfGlyphs > 0 else { return .zero }
        if selection.location >= length {
            if !layout.extraLineFragmentRect.isEmpty {
                return layout.extraLineFragmentRect
            }
            return layout.lineFragmentRect(forGlyphAt: layout.glyphIndexForCharacter(at: length - 1), effectiveRange: nil)
        }
        return layout.lineFragmentRect(forGlyphAt: layout.glyphIndexForCharacter(at: selection.location), effectiveRange: nil)
    }

    // MARK: Keys

    /// ⌘Return has no text command for `doCommandBy` to see, so the field takes it here.
    override func keyDown(with event: NSEvent) {
        let flags = event.modifierFlags.intersection([.shift, .control, .option, .command])
        let isReturn = event.keyCode == 36 || event.keyCode == 76
        if isReturn, flags == .command, !hasMarkedText(), let alternateSubmit = coordinator?.parent.keys.alternateSubmit {
            alternateSubmit()
            DispatchQueue.main.async {
                NotificationCenter.default.post(name: .morphCursorRevealAfterSubmit, object: nil)
            }
            return
        }
        super.keyDown(with: event)
    }

    // MARK: Focus

    private var isDetachingFromWindow = false

    override func becomeFirstResponder() -> Bool {
        let became = super.becomeFirstResponder()
        if became { coordinator?.focusChanged(true) }
        return became
    }

    override func resignFirstResponder() -> Bool {
        let resigned = super.resignFirstResponder()
        if resigned {
            coordinator?.flushPendingMarkedTextCommitIfNeeded(for: self)
            coordinator?.focusChanged(false, deferBindingWrite: isDetachingFromWindow)
        }
        return resigned
    }

    override func unmarkText() {
        let hadMarked = hasMarkedText()
        super.unmarkText()
        if hadMarked && !hasMarkedText() {
            coordinator?.flushPendingMarkedTextCommitIfNeeded(for: self)
        }
    }

    // MARK: Cursor Occlusion

    override func viewWillMove(toWindow newWindow: NSWindow?) {
        let detaching = newWindow == nil
        if detaching {
            cursorGuard.reset()
            isDetachingFromWindow = true
        }
        super.viewWillMove(toWindow: newWindow)
        if detaching {
            isDetachingFromWindow = false
        }
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window != nil, isEditable, coordinator?.focusSync.pendingFocusOnAttach == true {
            coordinator?.syncFocus(for: self, isEnabled: isEditable)
        }
    }

    override func addCursorRect(_ rect: NSRect, cursor object: NSCursor) {
        // Legacy cursor rects ignore same-window SwiftUI overlays; cursorUpdate + mouseMoved enforce hit-testing.
    }

    override func cursorUpdate(with event: NSEvent) {
        cursorGuard.handleCursorUpdate(in: self, event: event) { super.cursorUpdate(with: $0) }
    }

    override func mouseMoved(with event: NSEvent) {
        cursorGuard.handleMouseMoved(
            in: self,
            event: event,
            callSuperCursorUpdate: { super.cursorUpdate(with: $0) },
            callSuperMouseMoved: { super.mouseMoved(with: $0) }
        )
    }

    override func mouseExited(with event: NSEvent) {
        cursorGuard.handleMouseExited(in: self, event: event) { super.mouseExited(with: $0) }
    }

    // MARK: Placeholder

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        // Check `textStorage?.length` in O(1) instead of `string.isEmpty` (which copies the entire NSMutableString buffer).
        guard (textStorage?.length ?? 0) == 0, !hasMarkedText(), !placeholder.isEmpty else { return }
        let attributes: [NSAttributedString.Key: Any] = [
            .font: font ?? MorphComposerTextInput.font,
            .foregroundColor: NSColor.placeholderTextColor,
        ]
        let origin = NSPoint(x: textContainerOrigin.x + (textContainer?.lineFragmentPadding ?? 0), y: textContainerOrigin.y)
        let text = NSAttributedString(string: placeholder, attributes: attributes)
        guard let key = placeholderKey, !key.isEmpty else {
            text.draw(at: origin)
            return
        }
        drawHint(text, at: origin, key: key)
    }

    private func drawHint(_ text: NSAttributedString, at origin: NSPoint, key: String) {
        // A suggestion runs on one line, cut short before the keycap that says which key fills it in.
        let keyFont = NSFont.systemFont(ofSize: max(10, (font?.pointSize ?? 14) - 3), weight: .medium)
        let keyText = NSAttributedString(string: key, attributes: [.font: keyFont, .foregroundColor: NSColor.tertiaryLabelColor])
        let keySize = keyText.size()
        let capSize = NSSize(width: ceil(keySize.width) + 10, height: ceil(keySize.height) + 2)
        let lineHeight = text.size().height
        let available = bounds.width - origin.x - textContainerInset.width - capSize.width - 8
        let textWidth = min(ceil(text.size().width), max(0, available))
        text.draw(with: NSRect(x: origin.x, y: origin.y, width: textWidth, height: lineHeight),
                  options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine])
        let cap = NSRect(x: origin.x + textWidth + 8, y: origin.y + (lineHeight - capSize.height) / 2,
                         width: capSize.width, height: capSize.height)
        let path = NSBezierPath(roundedRect: cap, xRadius: 4, yRadius: 4)
        NSColor.tertiaryLabelColor.setStroke()
        path.lineWidth = 1
        path.stroke()
        keyText.draw(at: NSPoint(x: cap.midX - keySize.width / 2, y: cap.midY - keySize.height / 2))
    }

    override func didChangeText() {
        // super notifies the delegate synchronously, which measures the new text.
        let sawShouldChange = sawShouldChangeTextSinceLastDidChange
        sawShouldChangeTextSinceLastDidChange = false
        invalidateFittingHeightCache(resetClampedTracking: !sawShouldChange)
        super.didChangeText()
        let isEmptyNow = (textStorage?.length ?? 0) == 0
        if isEmptyNow != wasEmpty {
            wasEmpty = isEmptyNow
            // The placeholder comes and goes only on empty <-> non-empty transitions.
            needsDisplay = true
        }
    }

    // MARK: Paste

    /// Paste stays on for a clipboard that holds only an image, such as a screenshot, which a plain-text view
    /// would grey out.
    override func validateUserInterfaceItem(_ item: NSValidatedUserInterfaceItem) -> Bool {
        if item.action == #selector(paste(_:)), coordinator?.canPaste(from: .general) == true {
            return true
        }
        return super.validateUserInterfaceItem(item)
    }

    override func paste(_ sender: Any?) {
        if coordinator?.paste(from: .general) == true { return }
        pasteAsPlainText(sender)
    }

    override func pasteAsRichText(_ sender: Any?) {
        paste(sender)
    }

    // MARK: Drop

    override var acceptableDragTypes: [NSPasteboard.PasteboardType] {
        var types = super.acceptableDragTypes
        let promised = NSFilePromiseReceiver.readableDraggedTypes.map { NSPasteboard.PasteboardType($0) }
        for type in MorphPasteboardImages.imageTypes + [.fileURL] + promised where !types.contains(type) {
            types.append(type)
        }
        return types
    }

    override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation {
        if coordinator?.canDrop(sender.draggingPasteboard) == true {
            setDropTargeted(true)
            return .copy
        }
        return super.draggingEntered(sender)
    }

    override func draggingUpdated(_ sender: NSDraggingInfo) -> NSDragOperation {
        if isDropTargeted {
            return .copy
        }
        return super.draggingUpdated(sender)
    }

    override func draggingExited(_ sender: NSDraggingInfo?) {
        setDropTargeted(false)
        super.draggingExited(sender)
    }

    override func prepareForDragOperation(_ sender: NSDraggingInfo) -> Bool {
        isDropTargeted ? true : super.prepareForDragOperation(sender)
    }

    override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        guard isDropTargeted else { return super.performDragOperation(sender) }
        isDropTargeted = false
        return coordinator?.drop(sender.draggingPasteboard) ?? false
    }

    override func concludeDragOperation(_ sender: NSDraggingInfo?) {
        setDropTargeted(false)
        super.concludeDragOperation(sender)
    }

    override func draggingEnded(_ sender: NSDraggingInfo) {
        setDropTargeted(false)
        super.draggingEnded(sender)
    }

    private func setDropTargeted(_ targeted: Bool) {
        guard isDropTargeted != targeted else { return }
        isDropTargeted = targeted
        coordinator?.dropTargetChanged(targeted)
    }
}
#endif
