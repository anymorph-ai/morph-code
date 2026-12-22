import SwiftUI
import MorphCore

// MARK: - Quoting part of an answer
//
// The member selects part of an answer or a note on the way to it and quotes it, from the Quote button beside the
// selection, the context menu or Cmd+L. The passage waits in the composer as a numbered chip and goes with the next
// request as a quote of its own: the daemon puts the passages in front of the request it hands the agent, and the
// member's message keeps their own words with the quotes as cards above them. A card scrolls back to where its
// passage came from. A daemon that predates quotes gets them written into the request as Markdown block quotes.

/// Quotes a passage into the composer of the window that shows it.
public struct MorphQuoteSelectionAction: Sendable, Equatable {
    public let identity: String
    public let handler: @MainActor @Sendable (CodeQuote) -> Void

    public init(identity: String, _ handler: @escaping @MainActor @Sendable (CodeQuote) -> Void) {
        self.identity = identity
        self.handler = handler
    }

    public static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.identity == rhs.identity
    }

    @MainActor
    public func callAsFunction(_ quote: CodeQuote) {
        handler(quote)
    }
}

/// Where the text below came from, so a passage quoted from it can lead back there.
public struct MorphQuoteSource: Sendable, Equatable {
    public var messageId: String?
    public var kind: String
    public var blockId: String?

    public init(messageId: String?, kind: String, blockId: String? = nil) {
        self.messageId = messageId
        self.kind = kind
        self.blockId = blockId
    }
}

extension EnvironmentValues {
    /// Set by a conversation for the selectable text in it; text without it offers no Quote.
    @Entry public var morphQuoteSelection: MorphQuoteSelectionAction? = nil
    @Entry public var morphQuoteSource: MorphQuoteSource? = nil
    /// Set by a conversation that can ask about its selected text in a side chat; without it there is no
    /// Ask in Side Chat.
    @Entry public var morphAskInSideChat: MorphAskInSideChatAction? = nil
}

/// Asks about a passage in the thread's side chat: opens the Side Chat panel with the passage quoted in its
/// composer. Equatable by `identity`, the thread, like `MorphQuoteSelectionAction`.
public struct MorphAskInSideChatAction: Sendable, Equatable {
    public let identity: String
    public let handler: @MainActor @Sendable (CodeQuote) -> Void

    public init(identity: String, _ handler: @escaping @MainActor @Sendable (CodeQuote) -> Void) {
        self.identity = identity
        self.handler = handler
    }

    public static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.identity == rhs.identity
    }

    @MainActor
    public func callAsFunction(_ quote: CodeQuote) {
        handler(quote)
    }
}

/// Asks a conversation to scroll back to the exact passage (or message) a quote came from.
struct MorphCodeQuoteJumpRequest: Equatable {
    let threadId: String
    let messageId: String
    let quote: CodeQuote
    let location: CodeQuoteLocation?
    let seq: Int
}

// MARK: - App state

extension MorphAppState {
    /// The request sent with quotes and nothing typed.
    static func codeRequestPrompt(_ typed: String, quotes: [CodeQuote]) -> String {
        if !typed.isEmpty { return typed }
        return quotes.isEmpty ? L("Please analyze the attached image.") : L("Explain the quoted passages.")
    }

    /// Adds a passage to the main window's composer and puts the caret there. The same passage twice stays one chip.
    public func addCodeComposerQuote(_ quote: CodeQuote) {
        let text = CodeQuote.normalized(quote.text)
        guard !text.isEmpty else { return }
        if !codeComposerQuotes.contains(where: { $0.text == text }) {
            guard codeComposerQuotes.count < CodeQuote.maxCount else {
                showInfo(L("A request quotes up to %@ passages.", CodeQuote.maxCount))
                return
            }
            var kept = quote
            kept.text = text
            codeComposerQuotes.append(kept)
            saveCurrentCodeDraft()
        }
        codeComposerFocusRequest &+= 1
    }

    public func removeCodeComposerQuote(id: String) {
        guard codeComposerQuotes.contains(where: { $0.id == id }) else { return }
        codeComposerQuotes.removeAll { $0.id == id }
        saveCurrentCodeDraft()
    }

    /// Whether the daemon a request goes to takes quotes as their own field, asked of that daemon as the request
    /// leaves rather than read from what the app last heard: an app update restarts this Mac's bridge with a newer
    /// one, and a workspace read from disk or before then would send the quotes as text to a daemon that takes them.
    /// This Mac's bridge answers `/health`; a Mac through the relay, which does not carry `/health`, and the cloud
    /// answer with their workspace state, asked again only when what the app holds does not already say yes.
    func codeDaemonTakesQuotes(isLocal: Bool, transport: MorphTransport) async -> Bool {
        if let health = try? await transport.fetchCodeDaemonHealth() {
            assignIfChanged(\.localBridgeHealth, health)
            return health.capabilities?.contains("quotes") == true
        }
        if localCodeState?.takesQuotes == true { return true }
        guard let fresh = try? await transport.fetchCodeState() else { return false }
        return fresh.takesQuotes
    }

    /// Whether the daemon a request goes to takes `inputSource` (e.g. `"voice"`) natively and attaches the
    /// ASR-interpretation note server-side without putting it into the stored user message bubble.
    func codeDaemonTakesVoiceInput(isLocal: Bool, transport: MorphTransport) async -> Bool {
        if let health = try? await transport.fetchCodeDaemonHealth() {
            assignIfChanged(\.localBridgeHealth, health)
            return health.capabilities?.contains(VoiceInputHint.daemonCapability) == true
        }
        if localCodeState?.takesVoiceInput == true { return true }
        guard let fresh = try? await transport.fetchCodeState() else { return false }
        return fresh.takesVoiceInput
    }

    /// A request with its quotes and optional voice input source formatted for the receiving daemon.
    func codePreparedRequest(
        prompt: String,
        quotes: [CodeQuote],
        inputSource: VoiceInputSource?,
        isLocal: Bool,
        transport: MorphTransport
    ) async -> (prompt: String, quotes: [CodeQuote]?, inputSource: VoiceInputSource?) {
        let quoted = await codeQuotedRequest(prompt: prompt, quotes: quotes, isLocal: isLocal, transport: transport)
        guard inputSource == .voice else {
            return (quoted.prompt, quoted.quotes, nil)
        }
        if await codeDaemonTakesVoiceInput(isLocal: isLocal, transport: transport) {
            return (quoted.prompt, quoted.quotes, .voice)
        }
        return (VoiceInputHint.inlined(into: quoted.prompt), quoted.quotes, nil)
    }

    /// A request and its quotes as the daemon it goes to takes them: as their own field, or written into the
    /// request for a daemon that would drop the field without a word.
    func codeQuotedRequest(
        prompt: String,
        quotes: [CodeQuote],
        isLocal: Bool,
        transport: MorphTransport
    ) async -> (prompt: String, quotes: [CodeQuote]?) {
        let kept = CodeQuote.sanitized(quotes)
        guard !kept.isEmpty else { return (prompt, nil) }
        if await codeDaemonTakesQuotes(isLocal: isLocal, transport: transport) {
            return (prompt, kept)
        }
        return (CodeQuote.inlined(kept, into: prompt), nil)
    }

    /// Scrolls the thread (or its parent thread when clicking a quote card inside a Side Chat) back to the exact
    /// passage a quote came from and selects/highlights it.
    func jumpToQuotedCodeMessage(threadId: String, quote: CodeQuote) {
        guard let messageId = quote.sourceMessageId else { return }
        let parentId = codeThreads.first(where: { $0.id == threadId })?.parentThreadId
        let hasInCurrent = codeMessagesByThread[threadId]?.contains(where: { $0.id == messageId }) == true
        let hasInParent = parentId.map { pid in
            codeMessagesByThread[pid]?.contains(where: { $0.id == messageId }) == true
        } ?? false
        guard let targetThreadId = CodeSideChatQuotePolicy.resolveJumpThreadId(
            currentThreadId: threadId,
            parentThreadId: parentId,
            hasMessageInCurrent: hasInCurrent,
            hasMessageInParent: hasInParent
        ) else {
            showInfo(L("The quoted message is no longer in this thread."))
            return
        }
        let targetMessage = codeMessagesByThread[targetThreadId]?.first(where: { $0.id == messageId })
        let location = targetMessage.flatMap { CodeQuoteLocator.locate(quote: quote, in: $0) }
        codeQuoteJumpSeq &+= 1
        codeQuoteJumpTriggeredAt = Date()
        codeQuoteJumpRequest = MorphCodeQuoteJumpRequest(
            threadId: targetThreadId,
            messageId: messageId,
            quote: quote,
            location: location,
            seq: codeQuoteJumpSeq
        )
    }

    /// Clears the active quote-jump highlight (used on iOS when the member taps elsewhere in the conversation).
    func clearCodeQuoteJumpHighlight() {
        guard codeQuoteJumpRequest != nil else { return }
        codeQuoteJumpRequest = nil
    }
}

// MARK: - Composer chips

/// The passages waiting in the composer, numbered as the agent reads them. A click shows a passage whole.
struct MorphComposerQuoteTray: View {
    let quotes: [CodeQuote]
    let onRemove: (CodeQuote) -> Void

    var body: some View {
        MorphFlowLayout(spacing: 6, lineSpacing: 6) {
            ForEach(Array(quotes.enumerated()), id: \.element.id) { index, quote in
                MorphComposerQuoteChip(number: index + 1, quote: quote) {
                    onRemove(quote)
                }
                .transition(.scale(scale: 0.9).combined(with: .opacity))
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .animation(AnymorphMotion.base, value: quotes.map(\.id))
    }
}

private struct MorphComposerQuoteChip: View {
    let number: Int
    let quote: CodeQuote
    let onRemove: () -> Void
    @Environment(\.morphOpenFileLocation) private var openFileLocation
    @State private var hovered = false
    @State private var showsWhole = false

    private var shape: RoundedRectangle {
        RoundedRectangle(cornerRadius: AnymorphRadius.lg, style: .continuous)
    }

    private var popoverOpenURL: OpenURLAction {
        let openFile = openFileLocation
        return OpenURLAction { url in
            MainActor.assumeIsolated {
                switch MorphFileLink.resolveLink(url, canOpenSpace: false, canOpenFile: openFile != nil) {
                case .space:
                    return .discarded
                case .file(let path, let line):
                    showsWhole = false
                    openFile?(path: path, line: line)
                    return .handled
                case .discard:
                    return .discarded
                case .system:
                    showsWhole = false
                    return .systemAction
                }
            }
        }
    }

    var body: some View {
        HStack(spacing: 6) {
            Button {
                showsWhole.toggle()
            } label: {
                HStack(spacing: 6) {
                    Text("\(number)")
                        .anymorphText(.caption, weight: .emphasis, color: AnymorphColor.fgSecondary, tabular: true)
                        .frame(minWidth: 16, minHeight: 16)
                        .background(Circle().fill(AnymorphColor.bgGrouped))
                    Text(quote.preview())
                        .anymorphText(.footnote, weight: .base, color: AnymorphColor.fgPrimary)
                        .lineLimit(1)
                        .truncationMode(.tail)
                        // As wide as the passage up to 240 points, so a short one keeps a short chip.
                        .frame(maxWidth: 240, alignment: .leading)
                        .fixedSize(horizontal: true, vertical: false)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.morphPlain)
            .popover(isPresented: $showsWhole, arrowEdge: .top) {
                ScrollView {
                    Text(quote.displayAttributedText(linkFiles: openFileLocation != nil))
                        .anymorphText(.footnote, weight: .base, color: AnymorphColor.fgPrimary)
                        .tint(AnymorphColor.fgLink)
                        .textSelection(.enabled)
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(12)
                }
                .frame(width: 360)
                .frame(maxHeight: 280)
                .environment(\.openURL, popoverOpenURL)
            }
            Button(action: onRemove) {
                Image(systemName: "xmark")
                    .font(.system(size: 8, weight: .semibold))
                    .foregroundStyle(AnymorphColor.fgTertiary)
                    .frame(width: 16, height: 16)
                    .background(Circle().fill(hovered ? AnymorphColor.bgHover : Color.clear))
                    .contentShape(Circle().inset(by: -3))
            }
            .buttonStyle(.morphPlain)
            .help(L("Remove__v2"))
            .accessibilityLabel(L("Remove quote %@", number))
        }
        .padding(.leading, 6)
        .padding(.trailing, 5)
        .frame(height: 28)
        .background(shape.fill(hovered ? AnymorphColor.bgHover : AnymorphColor.bgSubtle))
        .overlay(shape.strokeBorder(hovered ? AnymorphColor.strokeStrongHairline : AnymorphColor.strokeBase, lineWidth: 1))
        .onHover { hovered = $0 }
        .animation(AnymorphMotion.fast, value: hovered)
        .accessibilityElement(children: .contain)
        .accessibilityLabel(L("Quote %1$@: %2$@", number, quote.preview(limit: 120)))
    }
}

// MARK: - Sent quotes

/// The passages a sent request quoted, above its bubble. A card whose passage came from a message in this thread
/// scrolls back to it.
struct MorphSentQuoteCards: View {
    let quotes: [CodeQuote]
    var alignment: HorizontalAlignment = .trailing
    var onOpenSource: ((CodeQuote) -> Void)?

    var body: some View {
        VStack(alignment: alignment, spacing: 6) {
            ForEach(Array(quotes.enumerated()), id: \.element.id) { index, quote in
                MorphSentQuoteCard(
                    number: quotes.count > 1 ? index + 1 : nil,
                    quote: quote,
                    onOpenSource: quote.sourceMessageId != nil ? onOpenSource.map { open in { open(quote) } } : nil
                )
            }
        }
    }
}

private struct MorphSentQuoteCard: View {
    let number: Int?
    let quote: CodeQuote
    let onOpenSource: (() -> Void)?
    @Environment(\.morphOpenFileLocation) private var openFileLocation
    @State private var hovered = false

    var body: some View {
        let card = HStack(alignment: .top, spacing: 8) {
            Rectangle()
                .fill(hovered && onOpenSource != nil ? AnymorphColor.strokeStrong : AnymorphColor.strokeBase)
                .frame(width: 2)
            if let number {
                Text("\(number)")
                    .anymorphText(.caption, weight: .emphasis, color: AnymorphColor.fgTertiary, tabular: true)
            }
            Text(quote.displayAttributedText(linkFiles: openFileLocation != nil))
                .anymorphText(.footnote, weight: .base, color: AnymorphColor.fgSecondary)
                .tint(AnymorphColor.fgLink)
                .lineLimit(3)
                .truncationMode(.tail)
                .multilineTextAlignment(.leading)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .fixedSize(horizontal: false, vertical: true)
        .padding(.vertical, 2)
        .frame(maxWidth: 460, alignment: .leading)
        .contentShape(Rectangle())

        Group {
            if let onOpenSource {
                card
                    .morphPointerCursor()
                    .help(L("Show where this was quoted from"))
                    .onHover { hovered = $0 }
                    .onTapGesture(perform: onOpenSource)
                    .accessibilityElement(children: .combine)
                    .accessibilityAddTraits(.isButton)
                    .accessibilityAction(.default, onOpenSource)
            } else {
                card
                    .accessibilityElement(children: .combine)
            }
        }
        .modifier(MorphFileAwareOpenURLModifier(openFileLocation: openFileLocation))
        .animation(AnymorphMotion.fast, value: hovered)
        .accessibilityLabel(L("Quoted: %@", quote.preview(limit: 160)))
    }
}
