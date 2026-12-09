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
        let urls = pasteboard.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL] ?? []
        return CodeImagePasteDecision.decide(
            fileURLs: urls,
            hasImageData: pasteboard.availableType(from: imageTypes) != nil,
            plainText: pasteboard.string(forType: .string)
        )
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
        images(pasteboard) != nil || !imagePromises(pasteboard).isEmpty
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

/// The composer's text field on the Mac: an NSTextView in a scroll view that grows from one line to `maxLines`.
struct MorphComposerTextInput: NSViewRepresentable {
    @Binding var text: String
    let placeholder: String
    @Binding var isFocused: Bool
    var maxLines: Int = 8
    /// The field's height with one line, so a short request keeps the card's resting height.
    var minHeight: CGFloat = 26
    var keys: MorphComposerKeyHandlers
    var images: MorphComposerImageIntake?

    func makeCoordinator() -> Coordinator {
        Coordinator(self)
    }

    func makeNSView(context: Context) -> NSScrollView {
        let storage = NSTextStorage()
        let layout = NSLayoutManager()
        storage.addLayoutManager(layout)
        let container = NSTextContainer(size: NSSize(width: 0, height: CGFloat.greatestFiniteMagnitude))
        container.widthTracksTextView = true
        container.lineFragmentPadding = 0
        layout.addTextContainer(container)

        let textView = MorphComposerNSTextView(frame: .zero, textContainer: container)
        textView.configure(font: Self.font, color: Self.textColor)
        textView.delegate = context.coordinator
        textView.coordinator = context.coordinator
        textView.placeholder = placeholder
        textView.string = text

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
        if textView.string != text, !textView.hasMarkedText() {
            // A send, a mention or an edit put new text in the field: the caret goes to its end, and the field's
            // undo history, which refers to the text it replaced, starts over.
            context.coordinator.undo.removeAllActions()
            textView.string = text
            textView.invalidateFittingHeightCache()
            textView.setSelectedRange(NSRange(location: (text as NSString).length, length: 0))
            textView.scrollRangeToVisible(textView.selectedRange())
            scroll.invalidateIntrinsicContentSize()
        }
        if textView.placeholder != placeholder {
            textView.placeholder = placeholder
        }
        if !isEnabled {
            if let window = textView.window, window.firstResponder === textView {
                DispatchQueue.main.async { [weak textView] in
                    guard let textView, let window = textView.window, window.firstResponder === textView else { return }
                    window.makeFirstResponder(nil)
                }
            }
        } else if isFocused, let window = textView.window, window.firstResponder !== textView {
            // Focus moves after SwiftUI's update, since changing the responder during one updates SwiftUI again.
            DispatchQueue.main.async { [weak textView] in
                guard let textView, textView.isEditable, let window = textView.window, window.firstResponder !== textView else { return }
                window.makeFirstResponder(textView)
            }
        }
    }

    func sizeThatFits(_ proposal: ProposedViewSize, nsView scroll: NSScrollView, context: Context) -> CGSize? {
        guard let textView = scroll.documentView as? MorphComposerNSTextView else { return nil }
        let width = proposal.width ?? scroll.bounds.width
        guard width.isFinite, width > 0 else { return nil }
        let height = textView.fittingHeight(width: width, maxLines: maxLines, minHeight: minHeight)
        context.coordinator.lastReportedFittingHeight = height
        return CGSize(width: width, height: height)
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

    @MainActor
    final class Coordinator: NSObject, NSTextViewDelegate {
        var parent: MorphComposerTextInput
        /// The field's own undo history, apart from the window's.
        let undo = UndoManager()
        var lastReportedFittingHeight: CGFloat = 0

        init(_ parent: MorphComposerTextInput) {
            self.parent = parent
        }

        func undoManager(for view: NSTextView) -> UndoManager? {
            undo
        }

        func textDidChange(_ notification: Notification) {
            guard let textView = notification.object as? NSTextView else { return }
            if parent.text != textView.string {
                parent.text = textView.string
            }
            guard let scroll = textView.enclosingScrollView else { return }
            if let field = textView as? MorphComposerNSTextView {
                let width = scroll.bounds.width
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

        func focusChanged(_ focused: Bool) {
            if parent.isFocused != focused {
                parent.isFocused = focused
            }
        }

        func textView(_ textView: NSTextView, doCommandBy selector: Selector) -> Bool {
            let keys = parent.keys
            switch selector {
            case #selector(NSResponder.insertNewline(_:)):
                let flags = NSApp.currentEvent?.modifierFlags.intersection(.deviceIndependentFlagsMask) ?? []
                if flags.contains(.shift) || flags.contains(.option) {
                    textView.insertNewlineIgnoringFieldEditor(nil)
                    return true
                }
                if keys.acceptSelection?() == true {
                    return true
                }
                keys.submit()
                return true
            case #selector(NSResponder.moveUp(_:)):
                if keys.moveSelection?(-1) == true { return true }
                // History only from the first line, so ↑ still moves through a multi-line request.
                guard let history = keys.history,
                      let field = textView as? MorphComposerNSTextView,
                      field.caretIsOnFirstLine else { return false }
                return history(-1)
            case #selector(NSResponder.moveDown(_:)):
                if keys.moveSelection?(1) == true { return true }
                guard let history = keys.history,
                      let field = textView as? MorphComposerNSTextView,
                      field.caretIsOnLastLine else { return false }
                return history(1)
            case #selector(NSResponder.cancelOperation(_:)):
                // NSTextView answers Esc with its word-completion list; the composer has none.
                _ = keys.escape?()
                return true
            case #selector(NSResponder.insertTab(_:)):
                if keys.tab?() == true { return true }
                textView.window?.selectNextKeyView(nil)
                return true
            case #selector(NSResponder.insertBacktab(_:)):
                if keys.backtab?() == true { return true }
                textView.window?.selectPreviousKeyView(nil)
                return true
            default:
                return false
            }
        }

        // MARK: Images

        /// A paste with images attaches them; anything else pastes as text.
        func paste(from pasteboard: NSPasteboard) -> Bool {
            guard let intake = parent.images, let picked = MorphPasteboardImages.images(pasteboard) else { return false }
            intake.attach(picked)
            return true
        }

        func canPaste(from pasteboard: NSPasteboard) -> Bool {
            parent.images != nil && MorphPasteboardImages.images(pasteboard) != nil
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
            textView.sizeToFit()
        }
    }
}

/// The text view behind `MorphComposerTextInput`: plain text, a drawn placeholder, and images taken from pastes and drops.
final class MorphComposerNSTextView: NSTextView {
    weak var coordinator: MorphComposerTextInput.Coordinator?
    var placeholder = "" {
        didSet {
            guard oldValue != placeholder else { return }
            needsDisplay = true
            setAccessibilityPlaceholderValue(placeholder)
        }
    }
    private var isDropTargeted = false

    private struct FittingHeightCache {
        var text: String
        var width: CGFloat
        var maxLines: Int
        var minHeight: CGFloat
        var fontName: String
        var fontSize: CGFloat
        var height: CGFloat
    }
    private var fittingCache: FittingHeightCache?

    /// Detached offscreen layout scratchpad used when SwiftUI/AppKit probes `sizeThatFits` at a hypothetical width
    /// (such as `NSHostingView.updateConstraints` -> `minSize()`). Never attached to a view or window, so probing
    /// never mutates the live `NSTextContainer` or invalidates layout/display in an infinite DisplayLink cycle.
    @MainActor
    private final class OffscreenMeasurer {
        static let shared = OffscreenMeasurer()
        let storage = NSTextStorage()
        let layout = NSLayoutManager()
        let container = NSTextContainer(size: NSSize(width: 0, height: CGFloat.greatestFiniteMagnitude))

        private init() {
            storage.addLayoutManager(layout)
            container.widthTracksTextView = false
            container.lineFragmentPadding = 0
            layout.addTextContainer(container)
        }

        func measureHeight(text: String, font: NSFont, width: CGFloat, lineFragmentPadding: CGFloat) -> CGFloat {
            container.lineFragmentPadding = lineFragmentPadding
            container.size = NSSize(width: width, height: CGFloat.greatestFiniteMagnitude)
            storage.beginEditing()
            storage.replaceCharacters(in: NSRange(location: 0, length: storage.length), with: text)
            storage.setAttributes([.font: font], range: NSRange(location: 0, length: storage.length))
            storage.endEditing()
            layout.ensureLayout(for: container)
            return layout.usedRect(for: container).height
        }
    }

    func invalidateFittingHeightCache() {
        fittingCache = nil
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
        typingAttributes = [.font: font, .foregroundColor: color]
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
        let activeFont = font ?? MorphComposerTextInput.font
        let lineHeight = layoutManager?.defaultLineHeight(for: activeFont) ?? ceil(activeFont.ascender - activeFont.descender + activeFont.leading)
        let maxHeight = ceil(lineHeight * CGFloat(maxLines))
        if string.isEmpty {
            return min(max(ceil(lineHeight), minHeight), maxHeight)
        }
        let quantizedWidth = (width * 2).rounded() / 2
        if let cache = fittingCache,
           cache.maxLines == maxLines,
           abs(cache.width - quantizedWidth) < 0.25,
           abs(cache.minHeight - minHeight) < 0.25,
           cache.fontSize == activeFont.pointSize,
           cache.fontName == activeFont.fontName,
           cache.text == string {
            return cache.height
        }
        let used: CGFloat
        if let container = textContainer, let layout = layoutManager, abs(container.size.width - width) <= 0.5 {
            layout.ensureLayout(for: container)
            used = layout.usedRect(for: container).height
        } else {
            used = OffscreenMeasurer.shared.measureHeight(
                text: string,
                font: activeFont,
                width: width,
                lineFragmentPadding: textContainer?.lineFragmentPadding ?? 0
            )
        }
        let result = min(max(ceil(used), minHeight), maxHeight)
        fittingCache = FittingHeightCache(
            text: string,
            width: quantizedWidth,
            maxLines: maxLines,
            minHeight: minHeight,
            fontName: activeFont.fontName,
            fontSize: activeFont.pointSize,
            height: result
        )
        return result
    }

    // MARK: Caret line

    /// Whether the caret, with nothing selected, sits on the field's first visual line, wrapped lines included.
    var caretIsOnFirstLine: Bool {
        guard let caret = caretLineRect() else { return false }
        guard !string.isEmpty, let layout = layoutManager, layout.numberOfGlyphs > 0 else { return true }
        let first = layout.lineFragmentRect(forGlyphAt: 0, effectiveRange: nil)
        return caret.minY <= first.minY + 0.5
    }

    /// Whether the caret, with nothing selected, sits on the field's last visual line, wrapped lines included.
    var caretIsOnLastLine: Bool {
        guard let caret = caretLineRect() else { return false }
        guard !string.isEmpty, let layout = layoutManager, layout.numberOfGlyphs > 0 else { return true }
        let last = layout.extraLineFragmentRect.isEmpty
            ? layout.lineFragmentRect(forGlyphAt: layout.numberOfGlyphs - 1, effectiveRange: nil)
            : layout.extraLineFragmentRect
        return caret.maxY >= last.maxY - 0.5
    }

    /// The line fragment holding the caret, or nil while text is selected or marked.
    private func caretLineRect() -> NSRect? {
        let selection = selectedRange()
        guard selection.length == 0, !hasMarkedText(), let layout = layoutManager, let container = textContainer else {
            return nil
        }
        layout.ensureLayout(for: container)
        let length = (string as NSString).length
        guard length > 0, layout.numberOfGlyphs > 0 else { return .zero }
        if selection.location >= length {
            // After a trailing newline the caret is on the empty line below the text.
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
            return
        }
        super.keyDown(with: event)
    }

    // MARK: Focus

    override func becomeFirstResponder() -> Bool {
        let became = super.becomeFirstResponder()
        if became { coordinator?.focusChanged(true) }
        return became
    }

    override func resignFirstResponder() -> Bool {
        let resigned = super.resignFirstResponder()
        if resigned { coordinator?.focusChanged(false) }
        return resigned
    }

    // MARK: Placeholder

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        guard string.isEmpty, !hasMarkedText(), !placeholder.isEmpty else { return }
        let attributes: [NSAttributedString.Key: Any] = [
            .font: font ?? MorphComposerTextInput.font,
            .foregroundColor: NSColor.placeholderTextColor,
        ]
        let origin = NSPoint(x: textContainerOrigin.x + (textContainer?.lineFragmentPadding ?? 0), y: textContainerOrigin.y)
        NSAttributedString(string: placeholder, attributes: attributes).draw(at: origin)
    }

    override func didChangeText() {
        super.didChangeText()
        invalidateFittingHeightCache()
        // The placeholder comes and goes with the first character.
        needsDisplay = true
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
