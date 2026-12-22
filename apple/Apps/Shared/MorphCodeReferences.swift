import SwiftUI
import MorphCore

// MARK: - Referencing threads, pull requests, projects and models
//
// The member mentions a thread, project or model with `@` or a pull request with `#` in the composer. The pick waits
// above the composer as a chip and goes with the next request as a reference of its own: the daemon checks threads
// and projects are the member's, reads their details back from its store and puts a short `[Referenced context]`
// block in front of the request it hands the agent. The member's message keeps the references as chips; a thread
// chip opens that thread and a pull request chip opens its page. A daemon that predates references gets the same
// block written into the request.
//
// A thread link pasted into the composer (`morph://code/thread/<id>`, from Copy Thread Link) becomes the same
// `@thread` chip (`CodeThreadLink.lifting`), and the agent reads the thread with the daemon's `read_thread` tool.

// MARK: - App state

extension MorphAppState {
    /// Adds a reference to the main window's composer and puts the caret there. The same kind and id twice stays one
    /// chip; an unknown kind or a reference without an id is dropped.
    public func addCodeComposerReference(_ ref: CodeContextReference) {
        guard let clean = CodeContextReference.sanitized([ref]).first else { return }
        if !codeComposerReferences.contains(where: { $0.key == clean.key }) {
            guard codeComposerReferences.count < CodeContextReference.maxCount else {
                showInfo(L("A request references up to %@ items.", CodeContextReference.maxCount))
                return
            }
            codeComposerReferences.append(clean)
            saveCurrentCodeDraft()
        }
        codeComposerFocusRequest &+= 1
    }

    public func removeCodeComposerReference(id: String, kind: String) {
        let matches: (CodeContextReference) -> Bool = { $0.id == id && $0.kind == kind }
        guard codeComposerReferences.contains(where: matches) else { return }
        codeComposerReferences.removeAll(where: matches)
        saveCurrentCodeDraft()
    }

    public func clearCodeComposerReferences() {
        guard !codeComposerReferences.isEmpty else { return }
        codeComposerReferences = []
    }

    /// Loads the project's pull requests for the `#PR` picker, the thread's own first. Routes through the
    /// debounced, cancellable search path so rapid typing after `#` cancels superseded daemon/`gh` requests.
    public func refreshCodeGitPRs(projectId: String, query: String? = nil, threadId: String? = nil) async {
        await refreshCodeGitPRsDebounced(projectId: projectId, query: query, threadId: threadId)
    }

    /// Whether the daemon a request goes to takes references as their own field, asked of that daemon as the request
    /// leaves, as `codeDaemonTakesQuotes` does.
    func codeDaemonTakesReferences(isLocal: Bool, transport: MorphTransport) async -> Bool {
        if let health = try? await transport.fetchCodeDaemonHealth() {
            assignIfChanged(\.localBridgeHealth, health)
            return health.takesReferences
        }
        if localCodeState?.takesReferences == true { return true }
        guard let fresh = try? await transport.fetchCodeState() else { return false }
        return fresh.takesReferences
    }

    /// A request and its references as the daemon it goes to takes them: as their own field, or written into the
    /// request as a `[Referenced context]` block for a daemon that would drop the field without a word.
    func codeReferencedRequest(
        prompt: String,
        references: [CodeContextReference],
        isLocal: Bool,
        transport: MorphTransport
    ) async -> (prompt: String, references: [CodeContextReference]?) {
        let kept = CodeContextReference.sanitized(references)
        guard !kept.isEmpty else { return (prompt, nil) }
        if await codeDaemonTakesReferences(isLocal: isLocal, transport: transport) {
            return (prompt, kept)
        }
        return (CodeContextReference.inlined(kept, into: prompt), nil)
    }
}

// MARK: - Composer chips

/// The references waiting in the composer, in one scrolling row. A click on a chip opens what it points at when
/// `onOpen` is set.
struct CodeReferenceShelf: View {
    let references: [CodeContextReference]
    let onRemove: (CodeContextReference) -> Void
    var onOpen: ((CodeContextReference) -> Void)? = nil

    var body: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 6) {
                ForEach(references, id: \.key) { ref in
                    CodeReferenceShelfChip(
                        reference: ref,
                        onOpen: onOpen.map { open in { open(ref) } },
                        onRemove: { onRemove(ref) }
                    )
                    .transition(.scale(scale: 0.9).combined(with: .opacity))
                }
            }
            .padding(.vertical, 1)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .animation(AnymorphMotion.base, value: references.map(\.key))
    }
}

private struct CodeReferenceShelfChip: View {
    let reference: CodeContextReference
    let onOpen: (() -> Void)?
    let onRemove: () -> Void
    @State private var hovered = false

    var body: some View {
        HStack(spacing: 4) {
            Button {
                onOpen?()
            } label: {
                CodeReferenceChipLabel(reference: reference)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.morphPlain)
            .disabled(onOpen == nil)
            .help(reference.chipLabel)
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
            .accessibilityLabel(L("Remove %@__v2", reference.chipLabel))
        }
        .padding(.leading, 8)
        .padding(.trailing, 4)
        .frame(height: 26)
        .background(Capsule().fill(hovered ? AnymorphColor.bgHover : AnymorphColor.bgSubtle))
        .overlay(Capsule().strokeBorder(AnymorphColor.strokeLight, lineWidth: 1))
        .onHover { hovered = $0 }
        .animation(AnymorphMotion.fast, value: hovered)
        .accessibilityElement(children: .contain)
    }
}

/// The symbol and name a reference chip shows, monochrome.
private struct CodeReferenceChipLabel: View {
    let reference: CodeContextReference

    var body: some View {
        HStack(spacing: 5) {
            Image(systemName: reference.systemImage)
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(AnymorphColor.fgSecondary)
            Text(reference.chipLabel)
                .anymorphText(.footnote, weight: .base, color: AnymorphColor.fgPrimary)
                .lineLimit(1)
                .truncationMode(.tail)
                // As wide as the name up to 220 points, so a short one keeps a short chip.
                .frame(maxWidth: 220, alignment: .leading)
                .fixedSize(horizontal: true, vertical: false)
        }
    }
}

// MARK: - Sent references

/// The references a sent request carried, beside its bubble. A thread chip opens that thread and a pull request chip
/// opens its page, both through `onSelect`; project and model chips only name what was referenced.
struct CodeMessageReferencesStrip: View {
    let references: [CodeContextReference]
    let onSelect: (CodeContextReference) -> Void
    var alignment: HorizontalAlignment = .trailing

    var body: some View {
        MorphFlowLayout(spacing: 6, lineSpacing: 6, alignment: alignment) {
            ForEach(references, id: \.key) { ref in
                CodeMessageReferenceChip(reference: ref, onSelect: Self.opens(ref) ? { onSelect(ref) } : nil)
            }
        }
    }

    /// Whether a chip leads somewhere: a thread, or a pull request with an http(s) page.
    static func opens(_ ref: CodeContextReference) -> Bool {
        switch ref.kindValue {
        case .thread: return true
        case .pr:
            guard let link = ref.url,
                  let scheme = URL(string: link)?.scheme?.lowercased() else { return false }
            return scheme == "http" || scheme == "https"
        case .project, .model, nil: return false
        }
    }
}

private struct CodeMessageReferenceChip: View {
    let reference: CodeContextReference
    let onSelect: (() -> Void)?
    @State private var hovered = false

    var body: some View {
        Button {
            onSelect?()
        } label: {
            CodeReferenceChipLabel(reference: reference)
                .padding(.horizontal, 8)
                .frame(height: 24)
                .background(Capsule().fill(hovered && onSelect != nil ? AnymorphColor.bgHover : AnymorphColor.bgSubtle))
                .overlay(Capsule().strokeBorder(AnymorphColor.strokeLight, lineWidth: 1))
                .contentShape(Capsule())
        }
        .buttonStyle(.morphPlain)
        .disabled(onSelect == nil)
        .onHover { hovered = $0 }
        .animation(AnymorphMotion.fast, value: hovered)
        .help(reference.chipLabel)
        .accessibilityLabel(reference.chipLabel)
    }
}
