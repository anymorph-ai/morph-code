import SwiftUI
import MorphCore
#if os(macOS)
import AppKit
#endif

// MARK: - Dialogs
//
// On a Mac, Morph asks and confirms inside its own window, as Codex does: a compact card over the dimmed window with
// a title, one quiet line, an optional text field, and 취소 beside the action at the bottom right. Return takes the
// action, and Esc or a click outside cancels. An action that waits for its server (a rename) keeps the card open with
// a spinner on its button, and with the error under the field when the server refuses. The system's alert panel,
// with the app icon and stacked buttons, no longer appears.
//
// A view asks with `.morphDialog(item:)`; the nearest `.morphDialogHost()` above it draws the card over its whole
// area: the window's root, or a sheet's content for a dialog asked from inside the sheet. iPhone and iPad keep the
// system alert, which is how those platforms ask.

/// What a dialog shows and does.
struct MorphDialogContent {
    let title: String
    var message: String?
    var field: Field?
    let confirmTitle: String
    var cancelTitle = L("Cancel")
    /// Deletes or discards something. The Mac card keeps one ink button, as Morph has no red; iPhone marks it red.
    var isDestructive = false
    /// Waits for `perform` with a spinner and stays open when it throws. Otherwise the dialog closes at once and the
    /// action reports its own errors.
    var waitsForCompletion = false
    /// What a refused action says under the field on a Mac, before the error itself.
    var failureMessage = L("Failed to save.")
    /// Runs the action with the field's text, or an empty string without a field.
    let perform: (String) async throws -> Void
    /// Reports a refused action where the dialog cannot show it: iPhone and iPad close their alert first.
    var reportFailure: ((Error) -> Void)?

    struct Field {
        var text: String
        var placeholder: String
        var accessibilityLabel: String
    }
}

extension View {
    /// Shows a dialog while `item` is set, built from it, and clears `item` when the dialog closes.
    func morphDialog<Item>(item: Binding<Item?>, content: @escaping (Item) -> MorphDialogContent) -> some View {
        modifier(MorphDialogRequest(item: item, makeContent: content))
    }

    /// Draws the dialogs asked for inside this view over its whole area.
    func morphDialogHost() -> some View {
        modifier(MorphDialogHostModifier())
    }
}

#if os(macOS)

// MARK: Mac

/// What a host shows over its view, if anything, and who asked for it: a dialog, or an image opened full size.
@MainActor
@Observable
final class MorphDialogPresenter {
    enum Kind {
        case dialog(MorphDialogContent)
        case image(MorphLightboxImageItem)
    }

    struct Presented: Identifiable {
        let id = UUID()
        let kind: Kind
        let onClose: () -> Void
    }

    private(set) var presented: Presented? {
        didSet {
            #if DEBUG
            Self.qaShowing += (presented != nil ? 1 : 0) - (oldValue != nil ? 1 : 0)
            #endif
        }
    }

    #if DEBUG
    /// QA only: how many hosts show a dialog or an image right now.
    static var qaShowing = 0
    #endif

    func present(_ kind: Kind, onClose: @escaping () -> Void = {}) -> UUID {
        presented?.onClose()
        let next = Presented(kind: kind, onClose: onClose)
        presented = next
        return next.id
    }

    /// Closes what shows with this id, if it still shows.
    func close(_ id: UUID) {
        guard let presented, presented.id == id else { return }
        self.presented = nil
        presented.onClose()
    }
}

private struct MorphDialogRequest<Item>: ViewModifier {
    @Binding var item: Item?
    let makeContent: (Item) -> MorphDialogContent
    @Environment(MorphDialogPresenter.self) private var presenter: MorphDialogPresenter?
    @State private var shownId: UUID?

    func body(content: Content) -> some View {
        content
            .onChange(of: item != nil, initial: true) { _, isSet in
                if isSet, let item {
                    assert(presenter != nil, "morphDialog needs a morphDialogHost above it")
                    shownId = presenter?.present(.dialog(makeContent(item))) {
                        shownId = nil
                        self.item = nil
                    }
                } else if !isSet, let shownId {
                    presenter?.close(shownId)
                }
            }
    }
}

private struct MorphDialogHostModifier: ViewModifier {
    @State private var presenter = MorphDialogPresenter()

    func body(content: Content) -> some View {
        content
            .environment(presenter)
            .overlay {
                if let presented = presenter.presented {
                    Group {
                        switch presented.kind {
                        case .dialog(let dialog):
                            MorphDialogScreen(content: dialog) {
                                presenter.close(presented.id)
                            }
                        case .image(let image):
                            MorphImageLightboxScreen(item: image) {
                                presenter.close(presented.id)
                            }
                        }
                    }
                    .id(presented.id)
                    .transition(.opacity)
                }
            }
            .animation(AnymorphMotion.base, value: presenter.presented?.id)
    }
}

/// The keys of a dialog or an opened image, taken before any view sees them: Esc closes it, Return takes a field-less
/// dialog's action, and other typing goes to the dialog's field or nowhere, never to the composer behind. Shortcuts
/// with ⌘ go on as usual. Return in a field is left to the field, so a Korean syllable still being composed is
/// committed before the action reads the text. The view that had the keyboard gets it back after.
private struct MorphOverlayKeys: ViewModifier {
    let onEscape: () -> Void
    /// Return; nil leaves Return to the dialog's field.
    let onReturn: (() -> Void)?
    /// Typing goes on to a field in the dialog.
    let passesTyping: Bool
    @State private var monitor: Any?
    @State private var previousResponder: NSResponder?

    func body(content: Content) -> some View {
        content
            .onAppear {
                let window = NSApp.keyWindow
                previousResponder = window?.firstResponder
                if !passesTyping {
                    window?.makeFirstResponder(nil)
                }
                monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
                    if event.modifierFlags.intersection(.deviceIndependentFlagsMask).contains(.command) {
                        return event
                    }
                    switch event.keyCode {
                    case 53:
                        onEscape()
                        return nil
                    case 36, 76:
                        guard let onReturn else { return event }
                        onReturn()
                        return nil
                    default:
                        return passesTyping ? event : nil
                    }
                }
            }
            .onDisappear {
                if let monitor {
                    NSEvent.removeMonitor(monitor)
                }
                monitor = nil
                if let view = previousResponder as? NSView, let window = view.window {
                    window.makeFirstResponder(view)
                }
            }
    }
}

/// The dimmed window and the dialog card on it.
private struct MorphDialogScreen: View {
    let content: MorphDialogContent
    let close: () -> Void

    @State private var text: String
    @State private var isWorking = false
    @State private var failure: String?
    @State private var appeared = false
    @FocusState private var fieldFocused: Bool

    init(content: MorphDialogContent, close: @escaping () -> Void) {
        self.content = content
        self.close = close
        _text = State(initialValue: content.field?.text ?? "")
    }

    private var canConfirm: Bool {
        guard !isWorking else { return false }
        guard content.field != nil else { return true }
        return !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    var body: some View {
        ZStack {
            AnymorphColor.scrim
                .ignoresSafeArea()
                .contentShape(Rectangle())
                .onTapGesture { cancel() }
            card
                .scaleEffect(appeared ? 1 : 0.97)
                .opacity(appeared ? 1 : 0)
        }
        .modifier(MorphOverlayKeys(
            onEscape: { cancel() },
            onReturn: content.field == nil ? { confirm() } : nil,
            passesTyping: content.field != nil
        ))
        .onAppear {
            if content.field != nil {
                Task { @MainActor in
                    fieldFocused = true
                    // The name is selected, as Codex and Finder do, so typing replaces it.
                    try? await Task.sleep(for: .milliseconds(30))
                    NSApp.sendAction(#selector(NSText.selectAll(_:)), to: nil, from: nil)
                }
            }
            withAnimation(AnymorphMotion.base) { appeared = true }
        }
    }

    private var card: some View {
        let shape = RoundedRectangle(cornerRadius: AnymorphRadius.xxxl, style: .continuous)
        return VStack(alignment: .leading, spacing: 0) {
            Text(content.title)
                .anymorphText(.subhead, weight: .strong, color: AnymorphColor.fgPrimary)
                .fixedSize(horizontal: false, vertical: true)
            if let message = content.message {
                Text(message)
                    .anymorphText(.callout, weight: .base, color: AnymorphColor.fgTertiary)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.top, 4)
            }
            if let field = content.field {
                MorphDialogTextField(placeholder: field.placeholder, text: $text, focused: $fieldFocused) {
                    confirm()
                }
                .accessibilityLabel(field.accessibilityLabel)
                .disabled(isWorking)
                .padding(.top, 16)
            }
            if let failure {
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Image(systemName: "exclamationmark.circle")
                        .font(.system(size: 11, weight: .medium))
                    Text(failure)
                        .anymorphText(.footnote, weight: .base, color: AnymorphColor.fgSecondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .foregroundStyle(AnymorphColor.fgSecondary)
                .padding(.top, 8)
                .transition(.opacity)
                .accessibilityAddTraits(.isStaticText)
            }
            HStack(spacing: 8) {
                Spacer(minLength: 0)
                Button(content.cancelTitle) { cancel() }
                    .anymorphButton(size: .md, appearance: .light)
                    .disabled(isWorking)
                Button {
                    confirm()
                } label: {
                    ZStack {
                        Text(content.confirmTitle).opacity(isWorking ? 0 : 1)
                        if isWorking {
                            ProgressView()
                                .controlSize(.small)
                                .tint(AnymorphColor.fgInverse)
                        }
                    }
                }
                .anymorphButton(size: .md, appearance: .solid)
                .disabled(!canConfirm)
            }
            .padding(.top, 20)
        }
        .padding(20)
        .frame(width: 400, alignment: .leading)
        .background(shape.fill(AnymorphColor.menuSurface))
        .overlay(shape.strokeBorder(AnymorphColor.menuStroke, lineWidth: 1))
        .shadow(color: Color.black.opacity(0.16), radius: 32, x: 0, y: 14)
        .animation(AnymorphMotion.fast, value: failure)
        .accessibilityElement(children: .contain)
        .accessibilityAddTraits(.isModal)
        .accessibilityLabel(content.title)
    }

    private func cancel() {
        guard !isWorking else { return }
        close()
    }

    private func confirm() {
        guard canConfirm else { return }
        let value = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard content.waitsForCompletion else {
            close()
            Task { try? await content.perform(value) }
            return
        }
        isWorking = true
        failure = nil
        Task {
            do {
                try await content.perform(value)
                isWorking = false
                close()
            } catch {
                isWorking = false
                failure = "\(content.failureMessage) \(error.localizedDescription)"
                fieldFocused = true
            }
        }
    }
}

/// An image opened full size over the dimmed window, as Codex opens one: the picture fitted to the window, its name
/// at the top left, copy and close at the top right. Esc, the close button or a click beside the picture closes it.
private struct MorphImageLightboxScreen: View {
    let item: MorphLightboxImageItem
    let close: () -> Void
    @State private var image: Image?
    @State private var copied = false
    @State private var appeared = false

    var body: some View {
        ZStack {
            AnymorphColor.mediaBackdrop
                .ignoresSafeArea()
                .contentShape(Rectangle())
                .onTapGesture { close() }
            if let image {
                image
                    .resizable()
                    .scaledToFit()
                    .clipShape(RoundedRectangle(cornerRadius: AnymorphRadius.md, style: .continuous))
                    .shadow(color: AnymorphColor.mediaShadow, radius: 24, x: 0, y: 8)
                    .padding(.horizontal, 64)
                    .padding(.top, 64)
                    .padding(.bottom, 40)
                    .scaleEffect(appeared ? 1 : 0.97)
                    .onTapGesture {}
                    .accessibilityLabel(item.title)
            }
            VStack {
                HStack(spacing: 8) {
                    Text(item.title)
                        .anymorphText(.callout, weight: .emphasis, color: AnymorphColor.mediaInkSecondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                    Spacer(minLength: 16)
                    lightboxButton(copied ? "checkmark" : "square.on.square", label: copied ? L("Copied") : L("Copy Image")) {
                        copy()
                    }
                    lightboxButton("xmark", label: L("Close")) {
                        close()
                    }
                }
                .padding(.horizontal, 20)
                .padding(.top, 16)
                Spacer()
            }
        }
        .modifier(MorphOverlayKeys(onEscape: close, onReturn: nil, passesTyping: false))
        .task(id: item.id) {
            if let ns = NSImage(data: item.data) {
                image = Image(nsImage: ns)
            }
            withAnimation(AnymorphMotion.base) { appeared = true }
        }
    }

    private func lightboxButton(_ symbol: String, label: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(AnymorphColor.mediaInk)
                .frame(width: 32, height: 32)
                .background(Circle().fill(AnymorphColor.mediaButtonFill))
                .contentShape(Circle())
        }
        .buttonStyle(.morphPlain)
        .help(label)
        .accessibilityLabel(label)
    }

    private func copy() {
        guard let ns = NSImage(data: item.data) else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.writeObjects([ns])
        copied = true
        Task {
            try? await Task.sleep(for: .seconds(1.5))
            copied = false
        }
    }
}

/// The dialog's single-line field: the outlined input of the design system at the dialog's 36pt height.
private struct MorphDialogTextField: View {
    let placeholder: String
    @Binding var text: String
    var focused: FocusState<Bool>.Binding
    let onSubmit: () -> Void

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: AnymorphRadius.md, style: .continuous)
        TextField(placeholder, text: $text)
            .textFieldStyle(.plain)
            .font(AnymorphFonts.font(.body, weight: .base))
            .foregroundStyle(AnymorphColor.fgPrimary)
            .focused(focused)
            .onSubmit(onSubmit)
            .padding(.horizontal, 12)
            .frame(height: 36)
            .background(shape.fill(AnymorphColor.bgBase))
            .overlay(shape.strokeBorder(focused.wrappedValue ? AnymorphColor.strokeStrong : AnymorphColor.strokeBase, lineWidth: 1))
            .animation(AnymorphMotion.fast, value: focused.wrappedValue)
    }
}

#if DEBUG
/// QA only: an image the screenshot scenario opens, which the workspace shows as a tile's click does.
@MainActor
@Observable
final class MorphQAImageRequest {
    static let shared = MorphQAImageRequest()
    var item: MorphLightboxImageItem?
}
#endif

/// Opens an image over the nearest host on a Mac, the way `morphImagePreview` asks for it.
struct MorphImagePreviewRequest: ViewModifier {
    @Binding var item: MorphLightboxImageItem?
    @Environment(MorphDialogPresenter.self) private var presenter: MorphDialogPresenter?

    func body(content: Content) -> some View {
        content
            .onChange(of: item) { _, opened in
                guard let opened else { return }
                // The overlay owns the image from here; the next click is a new item.
                item = nil
                assert(presenter != nil, "morphImagePreview needs a morphDialogHost above it")
                _ = presenter?.present(.image(opened))
            }
    }
}

#else

// MARK: iPhone and iPad

private struct MorphDialogRequest<Item>: ViewModifier {
    @Binding var item: Item?
    let makeContent: (Item) -> MorphDialogContent
    @State private var text = ""

    func body(content: Content) -> some View {
        let dialog = item.map(makeContent)
        content
            .alert(
                dialog?.title ?? "",
                isPresented: Binding(get: { item != nil }, set: { if !$0 { item = nil } }),
                presenting: dialog
            ) { dialog in
                if let field = dialog.field {
                    TextField(field.placeholder, text: $text)
                        .accessibilityLabel(field.accessibilityLabel)
                }
                Button(dialog.cancelTitle, role: .cancel) {}
                Button(dialog.confirmTitle, role: dialog.isDestructive ? .destructive : nil) {
                    let value = text.trimmingCharacters(in: .whitespacesAndNewlines)
                    Task {
                        do {
                            try await dialog.perform(value)
                        } catch {
                            dialog.reportFailure?(error)
                        }
                    }
                }
                .disabled(dialog.field != nil && text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            } message: { dialog in
                if let message = dialog.message {
                    Text(message)
                }
            }
            .onChange(of: item != nil) { _, isSet in
                if isSet, let field = dialog?.field {
                    text = field.text
                }
            }
    }
}

private struct MorphDialogHostModifier: ViewModifier {
    func body(content: Content) -> some View {
        content
    }
}

#endif
