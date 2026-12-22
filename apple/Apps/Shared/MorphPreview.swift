import SwiftUI
import UniformTypeIdentifiers
import ImageIO
import PDFKit
import QuickLook
#if os(macOS)
import AppKit
import QuickLookUI
#else
import UIKit
#endif
import MorphCore

// MARK: - Opening images and files
//
// An image or a file the member opens from a conversation, a Space document, the files tree, or the composer.
// MorphFileReader renders PDFs (PDFKit), images, HTML/SVG (sandboxed WKWebView), Markdown, syntax-highlighted code,
// and Quick Look documents (Office, iWork, media) natively inside the sheet, with Finder / Open in External App on
// macOS and Share on iOS.

/// A file the work produced, as the conversation or the files pane knows it.
struct MorphFileItem: Identifiable, Equatable {
    let id: String
    let name: String
    let path: String?
    let mimeType: String?
    /// Text already in hand: the conversation block's content or the files pane's preview.
    let text: String?
    /// Where the whole file loads from; nil when `text` or `data` is already the whole file.
    let source: String?
    /// Bytes already in hand (for example, an attachment queued in the composer before send).
    let data: Data?
    /// Local filesystem URL when this Mac already has the file on disk (for Finder, Open, and zero-copy Quick Look).
    let localURL: URL?

    init(
        id: String,
        name: String,
        path: String?,
        mimeType: String?,
        text: String?,
        source: String?,
        data: Data? = nil,
        localURL: URL? = nil
    ) {
        self.id = id
        self.name = name
        self.path = path
        self.mimeType = mimeType
        self.text = text
        self.source = source
        self.data = data
        self.localURL = localURL
    }

    var contentType: UTType? {
        if let mimeType, let type = UTType(mimeType: mimeType) {
            return type
        }
        let ext = ((path ?? name) as NSString).pathExtension
        return ext.isEmpty ? nil : UTType(filenameExtension: ext)
    }

    var initialKind: MorphFileViewerKind {
        MorphFileViewerSupport.classify(
            name: name,
            path: path,
            mimeType: mimeType,
            hasInlineText: text != nil
        )
    }

    var isMarkdown: Bool { initialKind == .markdown }
    var isHTML: Bool { initialKind == .html }
    var isSVG: Bool { initialKind == .svg }

    /// Artifacts that render directly in a sandboxed WKWebView by default (`.html`, `.htm`, `.svg`).
    var isWebRenderable: Bool { isHTML || isSVG }

    /// Text the reader draws. A file of unknown type counts as text when its text is already here.
    var isText: Bool {
        switch initialKind {
        case .markdown, .html, .svg, .codeOrText:
            return true
        case .pdf, .image, .quickLook, .binary:
            return false
        }
    }
}

/// Temporary file copies for Quick Look, external app launch, and iOS ShareLink.
enum MorphPreviewFile {
    private static var rootFolder: URL {
        FileManager.default.temporaryDirectory.appendingPathComponent("MorphPreview", isDirectory: true)
    }

    static func write(_ data: Data, name: String, type: UTType?) -> URL? {
        let folder = rootFolder
        try? FileManager.default.removeItem(at: folder)
        do {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            let url = folder.appendingPathComponent(fileName(name, type: type))
            try data.write(to: url)
            return url
        } catch {
            return nil
        }
    }

    /// Writes a per-preview temporary file into `MorphPreview/<id>/` so concurrent previews do not overwrite each other.
    static func writeTemporary(_ data: Data, id: String, name: String, type: UTType?) -> URL? {
        let safeId = id.unicodeScalars.map { CharacterSet.alphanumerics.contains($0) ? Character($0) : "-" }
        let token = String(safeId.prefix(48))
        let folder = rootFolder.appendingPathComponent(token.isEmpty ? UUID().uuidString : token, isDirectory: true)
        do {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            let url = folder.appendingPathComponent(fileName(name, type: type))
            try data.write(to: url, options: .atomic)
            return url
        } catch {
            return nil
        }
    }

    static func cleanupTemporary(_ url: URL?) {
        guard let url else { return }
        let rootPath = rootFolder.standardizedFileURL.path
        let parent = url.deletingLastPathComponent().standardizedFileURL
        guard parent.path.hasPrefix(rootPath + "/") else { return }
        try? FileManager.default.removeItem(at: parent)
    }

    /// "주간 AI 언급률" as PNG → "주간 AI 언급률.png". A name whose extension already fits the type keeps it.
    static func fileName(_ name: String, type: UTType?) -> String {
        var base = name
            .replacingOccurrences(of: "/", with: "-")
            .replacingOccurrences(of: ":", with: "-")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if base.isEmpty {
            base = "Morph"
        }
        base = String(base.prefix(80))
        guard let type, let preferred = type.preferredFilenameExtension else {
            return base
        }
        let current = (base as NSString).pathExtension
        if !current.isEmpty, let currentType = UTType(filenameExtension: current), currentType.conforms(to: type) {
            return base
        }
        return base + "." + preferred
    }

    /// The image's format from its bytes: PNG, JPEG, HEIC, GIF or WebP.
    static func imageType(_ data: Data) -> UTType? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              let identifier = CGImageSourceGetType(source) else { return nil }
        return UTType(identifier as String)
    }

    /// Reads image pixel dimensions without decoding the full bitmap when possible.
    static func imagePixelSize(_ data: Data) -> (width: Int, height: Int)? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let w = props[kCGImagePropertyPixelWidth] as? Int,
              let h = props[kCGImagePropertyPixelHeight] as? Int,
              w > 0, h > 0 else {
            return nil
        }
        return (w, h)
    }
}

extension View {
    /// Opens a tapped image: Quick Look on iPhone and iPad, the full-window viewer of the nearest dialog host on a Mac.
    func morphImagePreview(_ item: Binding<MorphLightboxImageItem?>) -> some View {
        #if os(macOS)
        modifier(MorphImagePreviewRequest(item: item))
        #else
        modifier(MorphImagePreview(item: item))
        #endif
    }

    /// Opens any file in Morph's unified viewer sheet (PDF, image, Quick Look documents, Markdown, HTML/SVG, and code).
    /// With `openInPanel`, the file goes to the Code inspector instead of opening a separate sheet.
    func morphFilePreview(
        _ item: Binding<MorphFileItem?>,
        load: @escaping (String) async -> Data?,
        openInPanel: ((MorphFileItem, @escaping (String) async -> Data?) -> Void)? = nil,
        onError: @escaping (String) -> Void
    ) -> some View {
        modifier(MorphFilePreview(item: item, load: load, openInPanel: openInPanel, onError: onError))
    }
}

#if os(iOS)
private struct MorphImagePreview: ViewModifier {
    @Binding var item: MorphLightboxImageItem?
    @State private var presentedItem: MorphLightboxImageItem?

    func body(content: Content) -> some View {
        content
            .onChange(of: item) { _, opened in
                guard let opened else { return }
                // The full-screen cover owns the preview from here; the next tap is a new item.
                item = nil
                presentedItem = opened
            }
            .fullScreenCover(item: $presentedItem) { opened in
                MorphIOSImageLightboxScreen(item: opened) {
                    presentedItem = nil
                }
            }
    }
}

private struct MorphIOSImageLightboxScreen: View {
    private static let maxCachedSlides = 12

    let item: MorphLightboxImageItem
    let close: () -> Void

    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    @State private var currentIndex: Int
    @State private var cachedDataById: [String: Data]
    @State private var originalLoadedIds: Set<String> = []
    @State private var failedIds: Set<String> = []
    @State private var quickLookURL: URL?
    @State private var copied = false
    @State private var copyFeedbackTask: Task<Void, Never>?
    @State private var prefetchTask: Task<Void, Never>?
    @FocusState private var keyboardFocused: Bool

    init(item: MorphLightboxImageItem, close: @escaping () -> Void) {
        self.item = item
        self.close = close
        let initial = MorphLightboxGalleryState(count: item.slides.count, currentIndex: item.initialIndex)
        _currentIndex = State(initialValue: initial.currentIndex)
        var initialCache: [String: Data] = [:]
        for slide in item.slides {
            if let data = slide.data, !data.isEmpty {
                initialCache[slide.id] = data
            }
        }
        _cachedDataById = State(initialValue: initialCache)
    }

    private var galleryState: MorphLightboxGalleryState {
        MorphLightboxGalleryState(count: item.slides.count, currentIndex: currentIndex)
    }

    private var currentSlide: MorphLightboxImageSlide {
        item.slides[galleryState.currentIndex]
    }

    private var activeData: Data? {
        cachedDataById[currentSlide.id] ?? currentSlide.data
    }

    private var usesSideNavButtons: Bool {
        horizontalSizeClass == .regular
    }

    var body: some View {
        let nav = galleryState
        let slide = currentSlide
        ZStack {
            AnymorphColor.mediaBackdrop
                .ignoresSafeArea()
                .contentShape(Rectangle())
                .onTapGesture { close() }

            if nav.hasMultiple {
                TabView(selection: $currentIndex) {
                    ForEach(Array(item.slides.enumerated()), id: \.element.id) { index, pageSlide in
                        slideBody(pageSlide)
                            .padding(.horizontal, usesSideNavButtons ? 76 : 16)
                            .padding(.top, 64)
                            .padding(.bottom, usesSideNavButtons ? 40 : 80)
                            .tag(index)
                    }
                }
                .tabViewStyle(.page(indexDisplayMode: .never))
            } else {
                slideBody(slide)
                    .padding(.horizontal, 16)
                    .padding(.top, 64)
                    .padding(.bottom, 40)
            }

            if nav.hasMultiple && usesSideNavButtons {
                HStack {
                    navButton("chevron.left", label: L("Previous Image"), enabled: nav.canGoPrevious) {
                        step(by: -1)
                    }
                    Spacer(minLength: 0)
                    navButton("chevron.right", label: L("Next Image"), enabled: nav.canGoNext) {
                        step(by: 1)
                    }
                }
                .padding(.horizontal, 20)
            }

            VStack {
                HStack(spacing: 8) {
                    Text(slide.title)
                        .anymorphText(.callout, weight: .emphasis, color: AnymorphColor.mediaInkSecondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                    Spacer(minLength: 12)
                    if usesSideNavButtons, let counter = nav.counterText {
                        Text(counter)
                            .anymorphText(.footnote, weight: .emphasis, color: AnymorphColor.mediaInkSecondary, tabular: true)
                            .padding(.horizontal, 10)
                            .frame(height: 36)
                            .morphFloatingGlass(.mediaControl, in: Capsule(), interactive: false)
                    }
                    lightboxButton(
                        copied ? "checkmark" : "square.on.square",
                        label: copied ? L("Copied") : L("Copy Image"),
                        enabled: activeData != nil
                    ) {
                        copy()
                    }
                    lightboxButton("square.and.arrow.up", label: L("Share"), enabled: activeData != nil) {
                        openQuickLook()
                    }
                    lightboxButton("xmark", label: L("Close")) {
                        close()
                    }
                }
                .padding(.horizontal, 16)
                .padding(.top, 12)

                Spacer()

                if nav.hasMultiple && !usesSideNavButtons, let counter = nav.counterText {
                    HStack(spacing: 12) {
                        navButton("chevron.left", label: L("Previous Image"), enabled: nav.canGoPrevious) {
                            step(by: -1)
                        }
                        Text(counter)
                            .anymorphText(.footnote, weight: .emphasis, color: AnymorphColor.mediaInkSecondary, tabular: true)
                            .padding(.horizontal, 12)
                            .frame(height: 36)
                            .morphFloatingGlass(.mediaControl, in: Capsule(), interactive: false)
                        navButton("chevron.right", label: L("Next Image"), enabled: nav.canGoNext) {
                            step(by: 1)
                        }
                    }
                    .padding(.bottom, 16)
                }
            }
        }
        .quickLookPreview($quickLookURL)
        .focusable()
        .focused($keyboardFocused)
        .focusEffectDisabled()
        .onKeyPress(.leftArrow) {
            guard galleryState.hasMultiple else { return .ignored }
            step(by: -1)
            return .handled
        }
        .onKeyPress(.rightArrow) {
            guard galleryState.hasMultiple else { return .ignored }
            step(by: 1)
            return .handled
        }
        .onKeyPress(.escape) {
            close()
            return .handled
        }
        .onAppear {
            keyboardFocused = true
        }
        .task(id: "\(item.id.uuidString):\(slide.id)") {
            await loadCurrentSlide(slide)
        }
        .onDisappear {
            copyFeedbackTask?.cancel()
            prefetchTask?.cancel()
        }
    }

    @ViewBuilder
    private func slideBody(_ slide: MorphLightboxImageSlide) -> some View {
        let data = cachedDataById[slide.id] ?? slide.data
        Group {
            if let data, let uiImage = UIImage(data: data) {
                Image(uiImage: uiImage)
                    .resizable()
                    .scaledToFit()
                    .clipShape(RoundedRectangle(cornerRadius: AnymorphRadius.md, style: .continuous))
                    .shadow(color: AnymorphColor.mediaShadow, radius: 24, x: 0, y: 8)
                    .onTapGesture {}
                    .accessibilityLabel(slide.title)
            } else if failedIds.contains(slide.id) {
                VStack(spacing: 8) {
                    Image(systemName: "photo.badge.exclamationmark")
                        .font(.system(size: 24, weight: .medium))
                        .foregroundStyle(AnymorphColor.mediaInkSecondary)
                    Text(L("Couldn't load image."))
                        .anymorphText(.callout, weight: .base, color: AnymorphColor.mediaInkSecondary)
                }
                .padding(.horizontal, 20)
                .padding(.vertical, 16)
                .morphFloatingGlass(.mediaControl, in: RoundedRectangle(cornerRadius: AnymorphRadius.xl, style: .continuous), interactive: false)
                .onTapGesture {}
            } else {
                ProgressView()
                    .controlSize(.regular)
                    .tint(AnymorphColor.mediaInk)
                    .onTapGesture {}
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func step(by delta: Int) {
        let next = galleryState.stepped(by: delta)
        guard next.currentIndex != currentIndex else { return }
        withAnimation(AnymorphMotion.fast) {
            currentIndex = next.currentIndex
        }
    }

    private func loadCurrentSlide(_ slide: MorphLightboxImageSlide) async {
        copyFeedbackTask?.cancel()
        copied = false

        var resolvedData = cachedDataById[slide.id] ?? slide.data
        if resolvedData == nil || resolvedData?.isEmpty == true {
            failedIds.remove(slide.id)
            var fetched: Data?
            if let loadData = slide.loadData {
                fetched = await loadData()
            }
            if fetched == nil, let loadOriginal = slide.loadOriginal {
                fetched = await loadOriginal()
                if fetched != nil {
                    originalLoadedIds.insert(slide.id)
                }
            }
            guard !Task.isCancelled else { return }
            if let fetched, !fetched.isEmpty, UIImage(data: fetched) != nil {
                resolvedData = fetched
                cachedDataById[slide.id] = fetched
                trimCacheIfNeeded(keeping: slide.id)
            } else {
                failedIds.insert(slide.id)
            }
        }

        scheduleAdjacentPrefetch()

        if !originalLoadedIds.contains(slide.id),
           let loadOriginal = slide.loadOriginal,
           let fullData = await loadOriginal(),
           !Task.isCancelled {
            originalLoadedIds.insert(slide.id)
            if !fullData.isEmpty, fullData != resolvedData, UIImage(data: fullData) != nil {
                cachedDataById[slide.id] = fullData
                trimCacheIfNeeded(keeping: slide.id)
            }
        }
    }

    private func scheduleAdjacentPrefetch() {
        prefetchTask?.cancel()
        let neighbors = galleryState.prefetchIndices(radius: 1).map { item.slides[$0] }
        let pending = neighbors.filter { cachedDataById[$0.id] == nil && $0.data == nil && !failedIds.contains($0.id) }
        guard !pending.isEmpty else { return }
        prefetchTask = Task {
            for slide in pending {
                guard !Task.isCancelled else { return }
                var fetched: Data?
                if let loadData = slide.loadData {
                    fetched = await loadData()
                }
                if fetched == nil, let loadOriginal = slide.loadOriginal {
                    fetched = await loadOriginal()
                }
                guard !Task.isCancelled else { return }
                if let fetched, !fetched.isEmpty {
                    cachedDataById[slide.id] = fetched
                    trimCacheIfNeeded(keeping: currentSlide.id)
                }
            }
        }
    }

    private func trimCacheIfNeeded(keeping currentId: String) {
        guard cachedDataById.count > Self.maxCachedSlides else { return }
        let idxById = Dictionary(uniqueKeysWithValues: item.slides.enumerated().map { ($0.element.id, $0.offset) })
        let center = galleryState.currentIndex
        let sorted = cachedDataById.keys.sorted { lhs, rhs in
            let dl = abs((idxById[lhs] ?? center) - center)
            let dr = abs((idxById[rhs] ?? center) - center)
            return dl > dr
        }
        for key in sorted where cachedDataById.count > Self.maxCachedSlides {
            if key == currentId { continue }
            cachedDataById.removeValue(forKey: key)
        }
    }

    private func navButton(_ symbol: String, label: String, enabled: Bool, action: @escaping () -> Void) -> some View {
        Button {
            guard enabled else { return }
            action()
        } label: {
            Image(systemName: symbol)
                .font(.system(size: 15, weight: .semibold))
                .foregroundStyle(AnymorphColor.mediaInk.opacity(enabled ? 1 : 0.32))
                .frame(width: 40, height: 40)
                .morphFloatingGlass(.mediaControl, in: Circle(), interactive: enabled)
                .contentShape(Circle())
        }
        .buttonStyle(.morphPlain)
        .opacity(enabled ? 1 : 0.55)
        .accessibilityLabel(label)
    }

    private func lightboxButton(_ symbol: String, label: String, enabled: Bool = true, action: @escaping () -> Void) -> some View {
        Button {
            guard enabled else { return }
            action()
        } label: {
            Image(systemName: symbol)
                .font(.system(size: 14, weight: .semibold))
                .foregroundStyle(AnymorphColor.mediaInk.opacity(enabled ? 1 : 0.4))
                .frame(width: 36, height: 36)
                .morphFloatingGlass(.mediaControl, in: Circle(), interactive: enabled)
                .contentShape(Circle())
        }
        .buttonStyle(.morphPlain)
        .accessibilityLabel(label)
    }

    private func copy() {
        guard let data = activeData, let uiImage = UIImage(data: data) else { return }
        UIPasteboard.general.image = uiImage
        copied = true
        copyFeedbackTask?.cancel()
        copyFeedbackTask = Task {
            try? await Task.sleep(for: .seconds(1.5))
            guard !Task.isCancelled else { return }
            copied = false
        }
    }

    private func openQuickLook() {
        guard let data = activeData else { return }
        let slide = currentSlide
        quickLookURL = MorphPreviewFile.write(data, name: slide.title, type: MorphPreviewFile.imageType(data))
    }
}
#endif

private struct MorphFilePreview: ViewModifier {
    @Binding var item: MorphFileItem?
    let load: (String) async -> Data?
    let openInPanel: ((MorphFileItem, @escaping (String) async -> Data?) -> Void)?
    let onError: (String) -> Void
    @State private var reading: MorphFileItem?

    func body(content: Content) -> some View {
        content
            .sheet(item: $reading) { file in
                MorphFileReader(file: file, load: load)
            }
            .onChange(of: item) { _, opened in
                guard let opened else { return }
                item = nil
                if let openInPanel {
                    openInPanel(opened, load)
                } else {
                    reading = opened
                }
            }
    }
}

// MARK: - Native PDF & Quick Look Views

private struct MorphPDFPageInfo: Equatable {
    let current: Int
    let total: Int
}

private struct MorphPDFZoomCommand: Equatable {
    enum Action: Equatable {
        case zoomIn
        case zoomOut
        case fit
        case previousPage
        case nextPage
        /// Selects and scrolls to the next match after the current selection, wrapping to the start.
        case find(String)
    }
    let id = UUID()
    let action: Action
}

#if os(macOS)
private final class MorphOcclusionAwarePDFView: PDFView {
    override func addCursorRect(_ rect: NSRect, cursor object: NSCursor) {
        // Legacy cursor rects ignore same-window SwiftUI overlays; cursorUpdate + mouseMoved enforce hit-testing.
    }

    override func cursorUpdate(with event: NSEvent) {
        guard morphIsTopmostHitTarget(atWindowPoint: event.locationInWindow) else { return }
        super.cursorUpdate(with: event)
    }

    override func mouseMoved(with event: NSEvent) {
        guard morphIsTopmostHitTarget(atWindowPoint: event.locationInWindow) else { return }
        super.mouseMoved(with: event)
    }
}

private struct MorphPDFRepresentableView: NSViewRepresentable {
    let data: Data
    let zoomCommand: MorphPDFZoomCommand?
    @Binding var pageInfo: MorphPDFPageInfo?

    @MainActor
    final class Coordinator: NSObject {
        var loadedData: Data?
        var lastZoomId: UUID?
        nonisolated(unsafe) var observer: NSObjectProtocol?
        weak var pdfView: PDFView?
        var onPageChange: ((MorphPDFPageInfo?) -> Void)?

        func attachObserver(to view: PDFView) {
            if let observer {
                NotificationCenter.default.removeObserver(observer)
            }
            pdfView = view
            observer = NotificationCenter.default.addObserver(
                forName: .PDFViewPageChanged,
                object: view,
                queue: .main
            ) { [weak self] _ in
                Task { @MainActor [weak self] in
                    self?.publishPageInfo()
                }
            }
        }

        func publishPageInfo() {
            guard let view = pdfView, let doc = view.document, doc.pageCount > 0 else {
                onPageChange?(nil)
                return
            }
            let current: Int
            if let page = view.currentPage {
                current = doc.index(for: page) + 1
            } else {
                current = 1
            }
            onPageChange?(MorphPDFPageInfo(current: current, total: doc.pageCount))
        }

        deinit {
            if let observer {
                NotificationCenter.default.removeObserver(observer)
            }
        }
    }

    func makeCoordinator() -> Coordinator {
        Coordinator()
    }

    func makeNSView(context: Context) -> PDFView {
        let view = MorphOcclusionAwarePDFView()
        view.autoScales = true
        view.displayMode = .singlePageContinuous
        view.displaysPageBreaks = true
        view.displaysAsBook = false
        view.backgroundColor = .clear
        // Room around each page, so a page reads as a sheet on the canvas the way Preview and T3 Code show it.
        view.pageBreakMargins = NSEdgeInsets(top: 10, left: 14, bottom: 10, right: 14)
        context.coordinator.onPageChange = { info in
            if pageInfo != info {
                pageInfo = info
            }
        }
        context.coordinator.attachObserver(to: view)
        return view
    }

    func updateNSView(_ nsView: PDFView, context: Context) {
        context.coordinator.onPageChange = { info in
            if pageInfo != info {
                pageInfo = info
            }
        }
        if context.coordinator.loadedData != data {
            context.coordinator.loadedData = data
            nsView.document = PDFDocument(data: data)
            nsView.autoScales = true
            Task { @MainActor in
                context.coordinator.publishPageInfo()
            }
        }
        if let cmd = zoomCommand, cmd.id != context.coordinator.lastZoomId {
            context.coordinator.lastZoomId = cmd.id
            switch cmd.action {
            case .zoomIn:
                nsView.autoScales = false
                nsView.zoomIn(nil)
            case .zoomOut:
                nsView.autoScales = false
                nsView.zoomOut(nil)
            case .fit:
                nsView.autoScales = true
            case .previousPage:
                nsView.goToPreviousPage(nil)
            case .nextPage:
                nsView.goToNextPage(nil)
            case .find(let query):
                Self.find(query, in: nsView)
            }
        }
    }

    private static func find(_ query: String, in view: PDFView) {
        let query = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let document = view.document, !query.isEmpty else { return }
        let match = document.findString(query, fromSelection: view.currentSelection, withOptions: [.caseInsensitive])
            ?? document.findString(query, fromSelection: nil, withOptions: [.caseInsensitive])
        guard let match else {
            NSSound.beep()
            return
        }
        view.setCurrentSelection(match, animate: true)
        view.go(to: match)
    }
}

private struct MorphQuickLookRepresentableView: NSViewRepresentable {
    let url: URL

    final class Coordinator {
        var currentURL: URL?
    }

    func makeCoordinator() -> Coordinator {
        Coordinator()
    }

    func makeNSView(context: Context) -> QLPreviewView {
        let view = QLPreviewView(frame: .zero, style: .normal) ?? QLPreviewView()
        view.autostarts = true
        view.shouldCloseWithWindow = false
        context.coordinator.currentURL = url
        view.previewItem = url as NSURL
        return view
    }

    func updateNSView(_ nsView: QLPreviewView, context: Context) {
        guard context.coordinator.currentURL != url else { return }
        context.coordinator.currentURL = url
        nsView.previewItem = url as NSURL
    }

    static func dismantleNSView(_ nsView: QLPreviewView, coordinator: Coordinator) {
        nsView.previewItem = nil
        coordinator.currentURL = nil
    }
}
#else
private struct MorphPDFRepresentableView: UIViewRepresentable {
    let data: Data
    @Binding var pageInfo: MorphPDFPageInfo?

    @MainActor
    final class Coordinator: NSObject {
        var loadedData: Data?
        nonisolated(unsafe) var observer: NSObjectProtocol?
        weak var pdfView: PDFView?
        var onPageChange: ((MorphPDFPageInfo?) -> Void)?

        func attachObserver(to view: PDFView) {
            if let observer {
                NotificationCenter.default.removeObserver(observer)
            }
            pdfView = view
            observer = NotificationCenter.default.addObserver(
                forName: .PDFViewPageChanged,
                object: view,
                queue: .main
            ) { [weak self] _ in
                Task { @MainActor [weak self] in
                    self?.publishPageInfo()
                }
            }
        }

        func publishPageInfo() {
            guard let view = pdfView, let doc = view.document, doc.pageCount > 0 else {
                onPageChange?(nil)
                return
            }
            let current: Int
            if let page = view.currentPage {
                current = doc.index(for: page) + 1
            } else {
                current = 1
            }
            onPageChange?(MorphPDFPageInfo(current: current, total: doc.pageCount))
        }

        deinit {
            if let observer {
                NotificationCenter.default.removeObserver(observer)
            }
        }
    }

    func makeCoordinator() -> Coordinator {
        Coordinator()
    }

    func makeUIView(context: Context) -> PDFView {
        let view = PDFView()
        view.autoScales = true
        view.displayMode = .singlePageContinuous
        view.displaysPageBreaks = true
        view.backgroundColor = .clear
        context.coordinator.onPageChange = { info in
            if pageInfo != info {
                pageInfo = info
            }
        }
        context.coordinator.attachObserver(to: view)
        return view
    }

    func updateUIView(_ uiView: PDFView, context: Context) {
        context.coordinator.onPageChange = { info in
            if pageInfo != info {
                pageInfo = info
            }
        }
        if context.coordinator.loadedData != data {
            context.coordinator.loadedData = data
            uiView.document = PDFDocument(data: data)
            uiView.autoScales = true
            Task { @MainActor in
                context.coordinator.publishPageInfo()
            }
        }
    }
}

private struct MorphQuickLookRepresentableView: UIViewControllerRepresentable {
    let url: URL

    final class Coordinator: NSObject, QLPreviewControllerDataSource {
        var url: URL

        init(url: URL) {
            self.url = url
        }

        func numberOfPreviewItems(in controller: QLPreviewController) -> Int {
            1
        }

        func previewController(_ controller: QLPreviewController, previewItemAt index: Int) -> any QLPreviewItem {
            url as NSURL
        }
    }

    func makeCoordinator() -> Coordinator {
        Coordinator(url: url)
    }

    func makeUIViewController(context: Context) -> QLPreviewController {
        let controller = QLPreviewController()
        controller.dataSource = context.coordinator
        return controller
    }

    func updateUIViewController(_ uiViewController: QLPreviewController, context: Context) {
        if context.coordinator.url != url {
            context.coordinator.url = url
            uiViewController.reloadData()
        }
    }
}
#endif

// MARK: - Universal Reader

/// Where the reader shows: its own sheet, or the Mac inspector's File section beside the thread.
enum MorphFileReaderPresentation {
    case sheet
    case panel
}

/// The canvas a reader's content sits on: a framed card in the sheet, edge to edge in the side panel so the panel
/// does not draw a box inside a box.
private struct MorphReaderCanvas: ViewModifier {
    enum Style {
        case framed
        case rounded
        case flush
    }

    let style: Style
    let fill: Color

    func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: AnymorphRadius.lg, style: .continuous)
        switch style {
        case .framed:
            content
                .background(fill)
                .clipShape(shape)
                .overlay(shape.strokeBorder(AnymorphColor.strokeBase, lineWidth: 1))
        case .rounded:
            content
                .background(shape.fill(fill))
                .clipShape(shape)
        case .flush:
            content
                .background(fill)
                .clipped()
        }
    }
}

/// Universal viewer for files opened from conversations, agent steps, artifacts, the files tree, or the composer.
/// Renders PDFs, images, Quick Look documents, HTML/SVG, Markdown, and syntax-highlighted code, with graceful
/// metadata fallback and Finder / external-app / Share actions for any binary format.
struct MorphFileReader: View {
    private enum WebViewMode: String, CaseIterable, Identifiable, Hashable {
        case preview
        case source

        var id: String { rawValue }
        var title: String {
            switch self {
            case .preview: return L("Preview")
            case .source: return L("Source")
            }
        }
    }

    /// Precomputed code lines built off `@MainActor` (syntax-highlighted `[AttributedString]` up to 3,000 lines,
    /// plain `[String]` above the cap) so scrolling never tokenizes or builds `AttributedString`s per row.
    private enum PreparedCodeLines: Sendable {
        case pending
        case attributed([AttributedString])
        case plain([String])

        var count: Int {
            switch self {
            case .pending: return 0
            case .attributed(let lines): return lines.count
            case .plain(let lines): return lines.count
            }
        }

        var isReady: Bool {
            switch self {
            case .pending: return false
            case .attributed, .plain: return true
            }
        }
    }

    private struct DecodedImageTransfer: @unchecked Sendable {
        #if os(macOS)
        let image: NSImage?
        #else
        let image: UIImage?
        #endif
        let pixelSize: (width: Int, height: Int)?
    }

    private static let maxSyntaxHighlightLineCount = 3_000
    private static let codeFontSize: CGFloat = 12

    let file: MorphFileItem
    let load: (String) async -> Data?
    /// The 1-based line to open at, as a `path:line` link names it.
    let initialLine: Int?
    let lineRevision: Int
    let presentation: MorphFileReaderPresentation
    @Environment(\.dismiss) private var dismiss
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.openURL) private var openURL

    @State private var resolvedKind: MorphFileViewerKind
    @State private var loadedFileId: String?
    @State private var loadedData: Data?
    @State private var text: String?
    @State private var tempFileURL: URL?
    @State private var isLoading = false
    @State private var loadFailed = false
    @State private var retryCount = 0
    @State private var previewImage: MorphLightboxImageItem?
    @State private var preparedCodeLines: PreparedCodeLines = .pending
    @State private var wraps = false
    @State private var copied = false
    @State private var webViewMode: WebViewMode = .preview
    @State private var pdfPageInfo: MorphPDFPageInfo?
    @State private var pdfZoomCommand: MorphPDFZoomCommand?
    @State private var pdfFindQuery = ""
    @State private var imageScale: CGFloat = 1.0
    @State private var imagePixelSize: (width: Int, height: Int)?
    #if os(macOS)
    @State private var decodedImage: NSImage?
    #else
    @State private var decodedImage: UIImage?
    #endif
    @State private var didAttemptImageDecode = false
    @State private var textRevision = 0

    init(
        file: MorphFileItem,
        load: @escaping (String) async -> Data?,
        initialLine: Int? = nil,
        lineRevision: Int = 0,
        presentation: MorphFileReaderPresentation = .sheet
    ) {
        self.file = file
        self.load = load
        self.initialLine = initialLine
        self.lineRevision = lineRevision
        self.presentation = presentation
        _resolvedKind = State(initialValue: file.initialKind)
        _loadedData = State(initialValue: file.data)
        _text = State(initialValue: file.text)
        _webViewMode = State(initialValue: initialLine != nil ? .source : .preview)
    }

    private var isPanel: Bool { presentation == .panel }

    var body: some View {
        hostedChrome
            .background(AnymorphColor.bgBase)
            .task(id: "\(file.id)#\(retryCount)") {
                await loadFile()
            }
            .onChange(of: lineRevision) { _, _ in
                if initialLine != nil && webViewMode != .source {
                    webViewMode = .source
                }
            }
            .task(id: "\(textRevision)|\(webViewMode.rawValue)|\(resolvedKind.rawValue)|\(colorScheme == .dark)|\(Int(Self.codeFontSize * 10))") {
                guard let text, showsCode else {
                    if resolvedKind == .markdown { preparedCodeLines = .pending }
                    return
                }
                let language = MorphSyntaxHighlighter.detectLanguage(hint: nil, filePath: file.path ?? file.name)
                let fontSize = Self.codeFontSize
                let maxLines = Self.maxSyntaxHighlightLineCount
                let prepared = await Task.detached(priority: .userInitiated) { () -> PreparedCodeLines in
                    let rawLines = text.split(separator: "\n", omittingEmptySubsequences: false)
                    if rawLines.count > maxLines {
                        return .plain(rawLines.map(String.init))
                    }
                    let tokenized = MorphSyntaxHighlighter.tokenize(text, language: language)
                    var attributed: [AttributedString] = []
                    attributed.reserveCapacity(tokenized.count)
                    for tokens in tokenized {
                        if tokens.isEmpty {
                            attributed.append(AttributedString(" "))
                        } else {
                            attributed.append(MorphSyntaxPalette.attributedLine(tokens, fontSize: fontSize))
                        }
                    }
                    return .attributed(attributed)
                }.value
                guard !Task.isCancelled else { return }
                preparedCodeLines = prepared
            }
            .onDisappear {
                MorphPreviewFile.cleanupTemporary(tempFileURL)
                tempFileURL = nil
            }
    }

    /// The sheet is its own window on a Mac, so its images open over it; in the side panel they open over the window.
    @ViewBuilder
    private var hostedChrome: some View {
        if isPanel {
            chrome
                .morphImagePreview($previewImage)
        } else {
            chrome
                .morphImagePreview($previewImage)
                .morphDialogHost()
        }
    }

    @MainActor
    private func loadFile() async {
        if loadedFileId != file.id {
            MorphPreviewFile.cleanupTemporary(tempFileURL)
            tempFileURL = nil
            loadedFileId = file.id
            resolvedKind = file.initialKind
            loadedData = file.data
            text = file.text
            textRevision &+= 1
            preparedCodeLines = .pending
            pdfPageInfo = nil
            imagePixelSize = nil
            decodedImage = nil
            didAttemptImageDecode = false
            loadFailed = false
        }
        // A folder is a place to open in Finder, not bytes to load as a file.
        if localDirectoryURL != nil {
            isLoading = false
            loadFailed = false
            return
        }
        isLoading = true
        loadFailed = false
        defer { isLoading = false }

        let data: Data?
        if let existing = file.data {
            data = existing
        } else if let source = file.source {
            data = await load(source)
        } else {
            data = nil
        }
        guard !Task.isCancelled else { return }

        guard let data else {
            // If a local file exists on disk for Quick Look even when load returned nil, we can still show it.
            if existingLocalURL != nil, resolvedKind == .quickLook {
                loadFailed = false
            } else {
                loadFailed = (text == nil)
            }
            return
        }

        loadedData = data
        let refined = MorphFileViewerSupport.refineKind(file.initialKind, data: data)
        resolvedKind = refined

        switch refined {
        case .pdf:
            #if os(iOS)
            prepareTempFileIfNeeded(data: data, kind: refined)
            #endif
        case .image:
            let decoded = await Task.detached(priority: .userInitiated) { () -> DecodedImageTransfer in
                let pixelSize = MorphPreviewFile.imagePixelSize(data)
                #if os(macOS)
                let img: NSImage?
                if let source = CGImageSourceCreateWithData(data as CFData, nil),
                   CGImageSourceGetCount(source) == 1,
                   let cgImage = CGImageSourceCreateImageAtIndex(
                       source,
                       0,
                       [kCGImageSourceShouldCacheImmediately: true] as CFDictionary
                   ) {
                    img = NSImage(cgImage: cgImage, size: NSSize(width: cgImage.width, height: cgImage.height))
                } else {
                    img = NSImage(data: data)
                }
                return DecodedImageTransfer(image: img, pixelSize: pixelSize)
                #else
                let base = UIImage(data: data)
                let prepared = base?.preparingForDisplay() ?? base
                return DecodedImageTransfer(image: prepared, pixelSize: pixelSize)
                #endif
            }.value
            guard !Task.isCancelled else { return }
            imagePixelSize = decoded.pixelSize
            decodedImage = decoded.image
            didAttemptImageDecode = true
            #if os(iOS)
            prepareTempFileIfNeeded(data: data, kind: refined)
            #endif
        case .quickLook:
            if existingLocalURL == nil {
                prepareTempFileIfNeeded(data: data, kind: refined)
            }
        case .markdown, .html, .svg, .codeOrText:
            if let decoded = String(data: data, encoding: .utf8) {
                if text != decoded {
                    preparedCodeLines = .pending
                }
                text = decoded
                textRevision &+= 1
            } else {
                resolvedKind = .binary
                #if os(iOS)
                prepareTempFileIfNeeded(data: data, kind: .binary)
                #endif
            }
        case .binary:
            #if os(iOS)
            prepareTempFileIfNeeded(data: data, kind: refined)
            #endif
        }
    }

    private var existingLocalURL: URL? {
        #if os(macOS)
        guard let url = file.localURL else { return nil }
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory), !isDirectory.boolValue else {
            return nil
        }
        return url
        #else
        return nil
        #endif
    }

    /// The local folder this reader points at, when the link named a folder rather than a file.
    private var localDirectoryURL: URL? {
        #if os(macOS)
        guard let url = file.localURL else { return nil }
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory), isDirectory.boolValue else {
            return nil
        }
        return url
        #else
        return nil
        #endif
    }

    @discardableResult
    @MainActor
    private func prepareTempFileIfNeeded(data: Data, kind: MorphFileViewerKind) -> URL? {
        if let tempFileURL, FileManager.default.fileExists(atPath: tempFileURL.path) {
            return tempFileURL
        }
        let type: UTType?
        switch kind {
        case .pdf:
            type = .pdf
        case .image:
            type = MorphPreviewFile.imageType(data) ?? file.contentType
        default:
            type = file.contentType
        }
        let url = MorphPreviewFile.writeTemporary(data, id: file.id, name: file.name, type: type)
        tempFileURL = url
        return url
    }

    /// URL available for Quick Look, external app launch, or iOS ShareLink.
    private var previewableFileURL: URL? {
        existingLocalURL ?? tempFileURL
    }

    private var isWebRenderable: Bool {
        resolvedKind == .html || resolvedKind == .svg
    }

    private var showsWebPreview: Bool {
        text != nil && isWebRenderable && webViewMode == .preview
    }

    private var showsCode: Bool {
        text != nil && (resolvedKind == .codeOrText || (isWebRenderable && webViewMode == .source))
    }

    private var showsPDF: Bool {
        resolvedKind == .pdf && loadedData != nil
    }

    private var showsImage: Bool {
        resolvedKind == .image && loadedData != nil
    }

    private var showsQuickLook: Bool {
        resolvedKind == .quickLook && previewableFileURL != nil
    }

    private var showsBinaryFallback: Bool {
        resolvedKind == .binary && (loadedData != nil || existingLocalURL != nil)
    }

    private var usesExpandedCanvasSize: Bool {
        switch resolvedKind {
        case .pdf, .image, .quickLook, .html, .svg:
            return true
        case .markdown, .codeOrText, .binary:
            return false
        }
    }

    private var metadataLabel: String? {
        var parts: [String] = []
        if let pdfPageInfo, resolvedKind == .pdf {
            parts.append(L("Page %1$@ of %2$@", pdfPageInfo.current, pdfPageInfo.total))
        }
        if let dims = imagePixelSize, resolvedKind == .image {
            parts.append("\(dims.width) × \(dims.height)")
        }
        if let data = loadedData {
            parts.append(ByteCountFormatter.string(fromByteCount: Int64(data.count), countStyle: .file))
        }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }

    private var webPreviewArea: some View {
        MorphRenderedHTMLWebView(
            html: text ?? "",
            isDark: colorScheme == .dark,
            isSVG: resolvedKind == .svg,
            scrollEnabled: true,
            onExternalLink: { url in
                openURL(url)
            }
        )
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .modifier(MorphReaderCanvas(style: isPanel ? .flush : .framed, fill: AnymorphColor.bgBase))
    }

    @ViewBuilder
    private var pdfArea: some View {
        if let data = loadedData {
            #if os(macOS)
            MorphPDFRepresentableView(data: data, zoomCommand: pdfZoomCommand, pageInfo: $pdfPageInfo)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .modifier(MorphReaderCanvas(style: isPanel ? .flush : .framed, fill: AnymorphColor.bgSubtle))
            #else
            MorphPDFRepresentableView(data: data, pageInfo: $pdfPageInfo)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(AnymorphColor.bgSubtle)
            #endif
        }
    }

    @ViewBuilder
    private var imageArea: some View {
        if loadedData != nil {
            #if os(macOS)
            if let nsImage = decodedImage {
                GeometryReader { proxy in
                    ScrollView([.horizontal, .vertical]) {
                        let baseWidth = max(120, proxy.size.width - 32)
                        let baseHeight = max(120, proxy.size.height - 32)
                        Image(nsImage: nsImage)
                            .resizable()
                            .aspectRatio(contentMode: .fit)
                            .frame(
                                width: imageScale == 1.0 ? nil : min(nsImage.size.width * imageScale, 6000),
                                height: imageScale == 1.0 ? nil : min(nsImage.size.height * imageScale, 6000)
                            )
                            .frame(
                                maxWidth: imageScale == 1.0 ? baseWidth : nil,
                                maxHeight: imageScale == 1.0 ? baseHeight : nil
                            )
                            .padding(16)
                            .frame(minWidth: proxy.size.width, minHeight: proxy.size.height)
                    }
                }
                .modifier(MorphReaderCanvas(style: isPanel ? .flush : .framed, fill: AnymorphColor.bgSubtle))
            } else if !didAttemptImageDecode {
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text(L("Loading…"))
                        .anymorphText(.footnote, weight: .base, color: AnymorphColor.fgTertiary)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .modifier(MorphReaderCanvas(style: isPanel ? .flush : .framed, fill: AnymorphColor.bgSubtle))
            } else {
                binaryFallbackArea
            }
            #else
            if let uiImage = decodedImage {
                GeometryReader { proxy in
                    ScrollView([.horizontal, .vertical]) {
                        Image(uiImage: uiImage)
                            .resizable()
                            .aspectRatio(contentMode: .fit)
                            .scaleEffect(imageScale)
                            .frame(maxWidth: max(120, proxy.size.width - 24), maxHeight: max(120, proxy.size.height - 24))
                            .padding(12)
                            .frame(minWidth: proxy.size.width, minHeight: proxy.size.height)
                            .onTapGesture(count: 2) {
                                withAnimation(AnymorphMotion.fast) {
                                    imageScale = imageScale > 1.05 ? 1.0 : 2.0
                                }
                            }
                    }
                }
                .background(AnymorphColor.bgSubtle)
            } else if !didAttemptImageDecode {
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text(L("Loading…"))
                        .anymorphText(.footnote, weight: .base, color: AnymorphColor.fgTertiary)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(AnymorphColor.bgSubtle)
            } else {
                binaryFallbackArea
            }
            #endif
        }
    }

    @ViewBuilder
    private var quickLookArea: some View {
        if let url = previewableFileURL {
            #if os(macOS)
            MorphQuickLookRepresentableView(url: url)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .modifier(MorphReaderCanvas(style: isPanel ? .flush : .framed, fill: AnymorphColor.bgSubtle))
            #else
            MorphQuickLookRepresentableView(url: url)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            #endif
        }
    }

    private var binaryFallbackArea: some View {
        VStack(spacing: 14) {
            Spacer()
            MorphTileIcon("doc", size: 42)
            VStack(spacing: 4) {
                Text(file.name)
                    .anymorphText(.subhead, weight: .strong, color: AnymorphColor.fgPrimary)
                    .multilineTextAlignment(.center)
                if let detail = metadataLabel ?? file.contentType?.localizedDescription {
                    Text(detail)
                        .anymorphText(.footnote, weight: .base, color: AnymorphColor.fgTertiary)
                }
                Text(L("In-app preview is not supported for this file format."))
                    .anymorphText(.footnote, weight: .base, color: AnymorphColor.fgSecondary)
                    .padding(.top, 4)
            }
            #if os(macOS)
            HStack(spacing: 8) {
                Button(L("Open in External App")) {
                    openInExternalApp()
                }
                .anymorphButton(size: .md, appearance: .solid)
                if existingLocalURL != nil {
                    Button(L("Reveal in Finder")) {
                        revealInFinder()
                    }
                    .anymorphButton(size: .md, appearance: .secondary)
                }
            }
            .padding(.top, 4)
            #else
            if let shareURL = previewableFileURL {
                ShareLink(item: shareURL) {
                    Label(L("Open With · Share"), systemImage: "square.and.arrow.up")
                }
                .anymorphButton(size: .md, appearance: .solid)
                .padding(.top, 4)
            }
            #endif
            Spacer()
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .padding(24)
        .modifier(MorphReaderCanvas(style: isPanel ? .flush : .rounded, fill: AnymorphColor.bgSubtle))
    }

    /// A folder opened from a link: a place to hand over to Finder instead of an empty file preview.
    @ViewBuilder
    private func folderArea(_ url: URL) -> some View {
        #if os(macOS)
        VStack(spacing: 14) {
            Spacer()
            MorphTileIcon("folder", size: 42)
            VStack(spacing: 4) {
                Text(file.name)
                    .anymorphText(.subhead, weight: .strong, color: AnymorphColor.fgPrimary)
                    .multilineTextAlignment(.center)
                if let path = file.path, path != file.name {
                    Text(path)
                        .anymorphText(.footnote, weight: .base, color: AnymorphColor.fgTertiary)
                        .multilineTextAlignment(.center)
                }
                Text(L("This is a folder. Open it in Finder to see its files."))
                    .anymorphText(.footnote, weight: .base, color: AnymorphColor.fgSecondary)
                    .multilineTextAlignment(.center)
                    .padding(.top, 4)
            }
            Button(L("Open in Finder")) {
                NSWorkspace.shared.open(url)
            }
            .anymorphButton(size: .md, appearance: .solid)
            .padding(.top, 4)
            Spacer()
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .padding(24)
        .modifier(MorphReaderCanvas(style: isPanel ? .flush : .rounded, fill: AnymorphColor.bgSubtle))
        #else
        EmptyView()
        #endif
    }

    #if os(macOS)
    private func openInExternalApp() {
        if let localURL = existingLocalURL {
            NSWorkspace.shared.open(localURL)
            return
        }
        let payload = loadedData ?? text.flatMap { $0.data(using: .utf8) }
        guard let payload, let url = prepareTempFileIfNeeded(data: payload, kind: resolvedKind) else {
            return
        }
        NSWorkspace.shared.open(url)
    }

    private func revealInFinder() {
        guard let localURL = existingLocalURL else { return }
        NSWorkspace.shared.activateFileViewerSelecting([localURL])
    }

    private var canOpenExternally: Bool {
        existingLocalURL != nil || loadedData != nil || text != nil
    }

    @ViewBuilder
    private var chrome: some View {
        if isPanel {
            panelChrome
        } else {
            sheetChrome
        }
    }

    /// The side panel's header, laid out the way T3 Code and Codex show a file beside the thread: the path as a
    /// breadcrumb with the file's own actions, then a toolbar for what this kind of file needs (pages, zoom, find for
    /// a PDF; wrap and copy for code). The tab strip above already names the file.
    private var panelChrome: some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                panelBreadcrumb
                    .frame(maxWidth: .infinity, alignment: .leading)
                panelFileActions
            }
            .padding(.leading, 14)
            .padding(.trailing, 10)
            .frame(height: 34)
            HStack(spacing: 8) {
                if let status = panelStatus {
                    Text(status)
                        .anymorphText(.caption, weight: .base, color: AnymorphColor.fgSecondary, tabular: true)
                        .lineLimit(1)
                        .layoutPriority(1)
                }
                Spacer(minLength: 4)
                panelToolbar
            }
            .padding(.leading, 14)
            .padding(.trailing, 10)
            .frame(height: 32)
            AnymorphDivider()
            contentArea
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    /// The path's folders, then the file name in full weight. Leading folders drop away when the panel is narrow.
    private var panelBreadcrumb: some View {
        let components = (file.path ?? file.name)
            .split(separator: "/", omittingEmptySubsequences: true)
            .map(String.init)
        let segments = components.isEmpty ? [file.name] : components
        return ViewThatFits(in: .horizontal) {
            ForEach(Array(stride(from: min(segments.count, 5), through: 1, by: -1)), id: \.self) { count in
                breadcrumbRow(Array(segments.suffix(count)), elided: count < segments.count)
            }
        }
        .help(file.path ?? file.name)
    }

    private func breadcrumbRow(_ segments: [String], elided: Bool) -> some View {
        HStack(spacing: 5) {
            if elided {
                Text("…")
                    .anymorphText(.caption, weight: .base, color: AnymorphColor.fgTertiary)
                breadcrumbChevron
            }
            ForEach(Array(segments.enumerated()), id: \.offset) { index, segment in
                let isLast = index == segments.count - 1
                if isLast {
                    Text(initialLine.map { "\(segment):\($0)" } ?? segment)
                        .anymorphText(.caption, weight: .emphasis, color: AnymorphColor.fgPrimary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                } else {
                    Text(segment)
                        .anymorphText(.caption, weight: .base, color: AnymorphColor.fgTertiary)
                        .lineLimit(1)
                        .fixedSize()
                    breadcrumbChevron
                }
            }
        }
    }

    private var breadcrumbChevron: some View {
        Image(systemName: "chevron.right")
            .font(.system(size: 8, weight: .semibold))
            .foregroundStyle(AnymorphColor.fgTertiary)
    }

    private var panelFileActions: some View {
        HStack(spacing: 0) {
            if let directoryURL = localDirectoryURL {
                Button {
                    NSWorkspace.shared.open(directoryURL)
                } label: {
                    Image(systemName: "folder")
                }
                .anymorphButton(size: .inline, appearance: .ghost, iconOnly: true)
                .help(L("Open in Finder"))
                .accessibilityLabel(L("Open in Finder"))
            } else if existingLocalURL != nil {
                Button {
                    revealInFinder()
                } label: {
                    Image(systemName: "folder")
                }
                .anymorphButton(size: .inline, appearance: .ghost, iconOnly: true)
                .help(L("Reveal in Finder__v2"))
                .accessibilityLabel(L("Reveal in Finder__v2"))
            }
            if canOpenExternally {
                Button {
                    openInExternalApp()
                } label: {
                    Image(systemName: "arrow.up.forward.square")
                }
                .anymorphButton(size: .inline, appearance: .ghost, iconOnly: true)
                .help(L("Open in Default App"))
                .accessibilityLabel(L("Open in Default App"))
            }
        }
        .fixedSize()
    }

    /// Where the reader is in the file: the page for a PDF, the pixel size for an image, otherwise the file size.
    private var panelStatus: String? {
        if localDirectoryURL != nil { return L("Folder") }
        if resolvedKind == .pdf, let pdfPageInfo {
            return L("%1$@ / %2$@ pages", pdfPageInfo.current, pdfPageInfo.total)
        }
        var parts: [String] = []
        if let dims = imagePixelSize, resolvedKind == .image {
            parts.append("\(dims.width) × \(dims.height)")
        }
        if let data = loadedData {
            parts.append(ByteCountFormatter.string(fromByteCount: Int64(data.count), countStyle: .file))
        }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }

    @ViewBuilder
    private var panelToolbar: some View {
        if showsPDF {
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 6) {
                    pdfPageControls
                    pdfPanelZoomControls
                    pdfFindField
                }
                HStack(spacing: 6) {
                    pdfPageControls
                    pdfPanelZoomControls
                }
                pdfPanelZoomControls
            }
        } else if showsImage {
            imageZoomControls
                .controlSize(.small)
        } else {
            HStack(spacing: 2) {
                if isWebRenderable && text != nil {
                    AnymorphSegmentControl(
                        items: WebViewMode.allCases,
                        selection: $webViewMode,
                        label: { $0.title }
                    )
                    .fixedSize()
                }
                if showsCode {
                    wrapButton
                        .anymorphButton(size: .inline, appearance: .ghost, iconOnly: true)
                }
                if text != nil {
                    copyButton
                        .anymorphButton(size: .inline, appearance: .ghost, iconOnly: true)
                }
            }
            .fixedSize()
        }
    }

    private var pdfPageControls: some View {
        HStack(spacing: 0) {
            Button {
                pdfZoomCommand = MorphPDFZoomCommand(action: .previousPage)
            } label: {
                Image(systemName: "chevron.up")
            }
            .anymorphButton(size: .inline, appearance: .ghost, iconOnly: true)
            .disabled((pdfPageInfo?.current ?? 1) <= 1)
            .help(L("Previous Page"))
            .accessibilityLabel(L("Previous Page"))
            Button {
                pdfZoomCommand = MorphPDFZoomCommand(action: .nextPage)
            } label: {
                Image(systemName: "chevron.down")
            }
            .anymorphButton(size: .inline, appearance: .ghost, iconOnly: true)
            .disabled(pdfPageInfo.map { $0.current >= $0.total } ?? true)
            .help(L("Next Page"))
            .accessibilityLabel(L("Next Page"))
        }
        .fixedSize()
    }

    private var pdfPanelZoomControls: some View {
        HStack(spacing: 0) {
            Button {
                pdfZoomCommand = MorphPDFZoomCommand(action: .zoomOut)
            } label: {
                Image(systemName: "minus")
            }
            .anymorphButton(size: .inline, appearance: .ghost, iconOnly: true)
            .help(L("Zoom Out"))
            .accessibilityLabel(L("Zoom Out"))
            Button(L("Fit Width")) {
                pdfZoomCommand = MorphPDFZoomCommand(action: .fit)
            }
            .anymorphButton(size: .inline, appearance: .ghost)
            .help(L("Fit to Window"))
            Button {
                pdfZoomCommand = MorphPDFZoomCommand(action: .zoomIn)
            } label: {
                Image(systemName: "plus")
            }
            .anymorphButton(size: .inline, appearance: .ghost, iconOnly: true)
            .help(L("Zoom In"))
            .accessibilityLabel(L("Zoom In"))
        }
        .fixedSize()
    }

    private var pdfFindField: some View {
        HStack(spacing: 5) {
            Image(systemName: "magnifyingglass")
                .font(.system(size: 10, weight: .medium))
                .foregroundStyle(AnymorphColor.fgTertiary)
            TextField(L("Find in PDF"), text: $pdfFindQuery)
                .textFieldStyle(.plain)
                .anymorphText(.caption, weight: .base, color: AnymorphColor.fgPrimary)
                .onSubmit {
                    pdfZoomCommand = MorphPDFZoomCommand(action: .find(pdfFindQuery))
                }
        }
        .padding(.horizontal, 8)
        .frame(width: 150, height: 24)
        .background(
            RoundedRectangle(cornerRadius: AnymorphRadius.sm, style: .continuous)
                .fill(AnymorphColor.bgSubtle)
        )
        .overlay(
            RoundedRectangle(cornerRadius: AnymorphRadius.sm, style: .continuous)
                .strokeBorder(AnymorphColor.strokeBase, lineWidth: 1)
        )
    }

    private var sheetChrome: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 10) {
                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 8) {
                        Text(file.name)
                            .anymorphText(.subhead, weight: .strong, color: AnymorphColor.fgPrimary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                        if let meta = metadataLabel {
                            Text(meta)
                                .anymorphText(.caption, weight: .base, color: AnymorphColor.fgTertiary, tabular: true)
                                .lineLimit(1)
                        }
                    }
                    if let path = file.path {
                        Text(initialLine.map { "\(path):\($0)" } ?? path)
                            .anymorphText(.caption, weight: .base, color: AnymorphColor.fgTertiary, monospaced: true)
                            .lineLimit(1)
                            .truncationMode(.middle)
                    }
                }
                Spacer(minLength: 8)
                if showsPDF {
                    pdfZoomControls
                } else if showsImage {
                    imageZoomControls
                }
                if isWebRenderable && text != nil {
                    AnymorphSegmentControl(
                        items: WebViewMode.allCases,
                        selection: $webViewMode,
                        label: { $0.title }
                    )
                    .fixedSize()
                }
                if showsCode {
                    wrapButton
                        .anymorphButton(size: .md, appearance: .ghost)
                }
                if text != nil {
                    copyButton
                        .anymorphButton(size: .md, appearance: .ghost)
                }
                if existingLocalURL != nil {
                    Button {
                        revealInFinder()
                    } label: {
                        Label("Finder", systemImage: "folder")
                            .labelStyle(.titleAndIcon)
                    }
                    .anymorphButton(size: .md, appearance: .ghost)
                    .help(L("Reveal in Finder__v2"))
                }
                if canOpenExternally {
                    Button {
                        openInExternalApp()
                    } label: {
                        Label(L("Open__v3"), systemImage: "arrow.up.forward.square")
                            .labelStyle(.titleAndIcon)
                    }
                    .anymorphButton(size: .md, appearance: .ghost)
                    .help(L("Open in Default App"))
                }
                Button(L("Close")) { dismiss() }
                    .anymorphButton(size: .md, appearance: .secondary)
            }
            AnymorphDivider()
            contentArea
        }
        .padding(20)
        .frame(
            minWidth: usesExpandedCanvasSize ? 760 : 640,
            idealWidth: usesExpandedCanvasSize ? 940 : 780,
            minHeight: usesExpandedCanvasSize ? 580 : 480,
            idealHeight: usesExpandedCanvasSize ? 760 : 620
        )
    }

    private var pdfZoomControls: some View {
        HStack(spacing: 2) {
            Button {
                pdfZoomCommand = MorphPDFZoomCommand(action: .zoomOut)
            } label: {
                Image(systemName: "minus.magnifyingglass")
            }
            .anymorphButton(size: .md, appearance: .ghost, iconOnly: true)
            .help(L("Zoom Out"))

            Button(L("Fit")) {
                pdfZoomCommand = MorphPDFZoomCommand(action: .fit)
            }
            .anymorphButton(size: .md, appearance: .ghost)
            .help(L("Fit to Window"))

            Button {
                pdfZoomCommand = MorphPDFZoomCommand(action: .zoomIn)
            } label: {
                Image(systemName: "plus.magnifyingglass")
            }
            .anymorphButton(size: .md, appearance: .ghost, iconOnly: true)
            .help(L("Zoom In"))
        }
    }

    private var imageZoomControls: some View {
        HStack(spacing: 2) {
            Button {
                withAnimation(AnymorphMotion.fast) {
                    imageScale = max(0.25, imageScale / 1.25)
                }
            } label: {
                Image(systemName: "minus.magnifyingglass")
            }
            .anymorphButton(size: .md, appearance: .ghost, iconOnly: true)
            .help(L("Zoom Out"))

            Button(L("Fit")) {
                withAnimation(AnymorphMotion.fast) {
                    imageScale = 1.0
                }
            }
            .anymorphButton(size: .md, appearance: .ghost)
            .help(L("Fit to Window"))

            Button {
                withAnimation(AnymorphMotion.fast) {
                    imageScale = min(4.0, imageScale * 1.25)
                }
            } label: {
                Image(systemName: "plus.magnifyingglass")
            }
            .anymorphButton(size: .md, appearance: .ghost, iconOnly: true)
            .help(L("Zoom In"))
        }
    }
    #else
    private var chrome: some View {
        NavigationStack {
            VStack(spacing: 0) {
                if isWebRenderable && text != nil {
                    HStack {
                        AnymorphSegmentControl(
                            items: WebViewMode.allCases,
                            selection: $webViewMode,
                            label: { $0.title }
                        )
                        .fixedSize()
                        Spacer(minLength: 0)
                    }
                    .padding(.horizontal, 18)
                    .padding(.vertical, 8)
                    AnymorphDivider()
                } else if let meta = metadataLabel, showsPDF || showsImage {
                    HStack(spacing: 8) {
                        pathLabel
                        Spacer(minLength: 4)
                        Text(meta)
                            .anymorphText(.caption, weight: .base, color: AnymorphColor.fgTertiary, tabular: true)
                            .lineLimit(1)
                    }
                    .padding(.horizontal, 18)
                    .padding(.vertical, 6)
                    AnymorphDivider()
                }
                contentArea
            }
            .navigationTitle(file.name)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                if let shareURL = previewableFileURL {
                    ToolbarItem(placement: .topBarLeading) {
                        ShareLink(item: shareURL, subject: Text(file.name)) {
                            Image(systemName: "square.and.arrow.up")
                        }
                        .accessibilityLabel(L("Share"))
                    }
                } else if let text {
                    ToolbarItem(placement: .topBarLeading) {
                        ShareLink(item: text, subject: Text(file.name)) {
                            Image(systemName: "square.and.arrow.up")
                        }
                        .accessibilityLabel(L("Share"))
                    }
                }
                if showsCode {
                    ToolbarItemGroup(placement: .bottomBar) {
                        wrapButton
                        Spacer()
                        copyButton
                    }
                }
                if !isPanel {
                    ToolbarItem(placement: .topBarTrailing) {
                        Button(L("Done")) { dismiss() }
                            .font(AnymorphFonts.font(.body, weight: .emphasis))
                    }
                }
            }
        }
        .tint(AnymorphColor.fgPrimary)
        .presentationDragIndicator(.visible)
    }

    @ViewBuilder
    private var pathLabel: some View {
        if let path = file.path, path != file.name {
            Text(initialLine.map { "\(path):\($0)" } ?? path)
                .anymorphText(.caption, weight: .base, color: AnymorphColor.fgTertiary, monospaced: true)
                .lineLimit(1)
                .truncationMode(.middle)
        }
    }
    #endif

    @ViewBuilder
    private var contentArea: some View {
        if let directoryURL = localDirectoryURL {
            folderArea(directoryURL)
        } else if showsPDF {
            pdfArea
        } else if showsImage {
            imageArea
        } else if showsQuickLook {
            quickLookArea
        } else if showsBinaryFallback {
            binaryFallbackArea
        } else if showsWebPreview {
            #if os(macOS)
            webPreviewArea
            #else
            webPreviewArea.padding(12)
            #endif
        } else if showsCode {
            #if os(macOS)
            codeReader
            #else
            VStack(alignment: .leading, spacing: 8) {
                pathLabel
                    .padding(.horizontal, 18)
                    .padding(.top, 8)
                codeReader
            }
            #endif
        } else {
            #if os(macOS)
            ScrollView {
                reading
                    .padding(isPanel ? 16 : 0)
            }
            #else
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    pathLabel
                    reading
                }
                .frame(maxWidth: 840, alignment: .leading)
                .padding(.horizontal, 18)
                .padding(.top, 12)
                .padding(.bottom, 28)
                .frame(maxWidth: .infinity)
            }
            #endif
        }
    }

    private var wrapButton: some View {
        Button {
            wraps.toggle()
        } label: {
            if isPanel {
                Image(systemName: "text.word.spacing")
                    .foregroundStyle(wraps ? AnymorphColor.fgPrimary : AnymorphColor.fgTertiary)
            } else {
                Label(L("Wrap"), systemImage: "text.word.spacing")
                    .labelStyle(.titleAndIcon)
                    .foregroundStyle(wraps ? AnymorphColor.fgPrimary : AnymorphColor.fgTertiary)
            }
        }
        .accessibilityLabel(L("Wrap"))
        .accessibilityAddTraits(wraps ? .isSelected : [])
        .help(wraps ? L("Disable Line Wrap") : L("Wrap Long Lines"))
    }

    private var copyButton: some View {
        Button {
            guard let text else { return }
            MorphClipboard.copy(text)
            copied = true
            Task {
                try? await Task.sleep(for: .seconds(1.4))
                copied = false
            }
        } label: {
            if isPanel {
                Image(systemName: copied ? "checkmark" : "doc.on.doc")
            } else {
                Label(copied ? L("Copied") : L("Copy"), systemImage: copied ? "checkmark" : "doc.on.doc")
                    .labelStyle(.titleAndIcon)
            }
        }
        .accessibilityLabel(copied ? L("Copied") : L("Copy"))
        .help(L("Copy File Contents"))
    }

    /// Numbered, pre-highlighted lines that scroll to `initialLine` once background preparation completes.
    private var codeReader: some View {
        let prepared = preparedCodeLines
        let lineCount = prepared.count
        return GeometryReader { geometry in
            if !prepared.isReady {
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text(L("Loading…"))
                        .anymorphText(.footnote, weight: .base, color: AnymorphColor.fgTertiary)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .modifier(MorphReaderCanvas(style: isPanel ? .flush : .rounded, fill: AnymorphColor.bgSubtle))
            } else {
                ScrollViewReader { proxy in
                    ScrollView(wraps ? .vertical : [.vertical, .horizontal]) {
                        VStack(alignment: .leading, spacing: 10) {
                            MorphPrecomputedCodeLines(
                                prepared: prepared,
                                wraps: wraps,
                                highlightedLine: initialLine,
                                minRowWidth: wraps ? nil : geometry.size.width,
                                fontSize: Self.codeFontSize
                            )
                            if loadFailed {
                                Text(L("Showing preview only. Failed to load the full file."))
                                    .anymorphText(.footnote, weight: .base, color: AnymorphColor.fgTertiary)
                                    .padding(.horizontal, 12)
                            }
                        }
                        .padding(.vertical, 8)
                        .frame(maxWidth: wraps ? .infinity : nil, alignment: .leading)
                        .textSelection(.enabled)
                    }
                    .modifier(MorphReaderCanvas(style: isPanel ? .flush : .rounded, fill: AnymorphColor.bgSubtle))
                    .task(id: ScrollTarget(line: initialLine, revision: lineRevision, lineCount: lineCount, colored: prepared.isReady)) {
                        guard let initialLine, initialLine <= lineCount else { return }
                        // Rows lay out on the next pass; scroll once they exist.
                        try? await Task.sleep(for: .milliseconds(60))
                        withAnimation(AnymorphMotion.base) {
                            proxy.scrollTo(initialLine, anchor: .center)
                        }
                    }
                }
            }
        }
    }

    private struct MorphPrecomputedCodeLines: View {
        let prepared: PreparedCodeLines
        let wraps: Bool
        let highlightedLine: Int?
        let minRowWidth: CGFloat?
        let fontSize: CGFloat

        private var gutterWidth: CGFloat {
            CGFloat(String(max(1, prepared.count)).count) * fontSize * 0.62 + 2
        }

        var body: some View {
            LazyVStack(alignment: .leading, spacing: 0) {
                switch prepared {
                case .pending:
                    EmptyView()
                case .attributed(let lines):
                    ForEach(lines.indices, id: \.self) { index in
                        let lineNumber = index + 1
                        row(lineNumber: lineNumber) {
                            Text(lines[index])
                                .fixedSize(horizontal: !wraps, vertical: true)
                                .frame(maxWidth: wraps ? .infinity : nil, alignment: .leading)
                        }
                    }
                case .plain(let lines):
                    ForEach(lines.indices, id: \.self) { index in
                        let lineNumber = index + 1
                        let lineText = lines[index]
                        row(lineNumber: lineNumber) {
                            Text(lineText.isEmpty ? " " : lineText)
                                .font(.system(size: fontSize, design: .monospaced))
                                .foregroundStyle(AnymorphColor.fgPrimary)
                                .fixedSize(horizontal: !wraps, vertical: true)
                                .frame(maxWidth: wraps ? .infinity : nil, alignment: .leading)
                        }
                    }
                }
            }
        }

        private func row<Content: View>(lineNumber: Int, @ViewBuilder content: () -> Content) -> some View {
            HStack(alignment: .firstTextBaseline, spacing: 12) {
                Text(String(lineNumber))
                    .font(.system(size: fontSize - 1, design: .monospaced))
                    .foregroundStyle(AnymorphColor.fgQuaternary)
                    .frame(width: gutterWidth, alignment: .trailing)
                    .accessibilityHidden(true)
                content()
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 1)
            .frame(minWidth: minRowWidth, alignment: .leading)
            .background {
                if lineNumber == highlightedLine {
                    AnymorphColor.bgSelected
                        .overlay(alignment: .leading) {
                            Rectangle().fill(AnymorphColor.fgTertiary).frame(width: 2)
                        }
                }
            }
            .id(lineNumber)
        }
    }

    /// What the reader scrolls again for: the target line, jump revision, and the file arriving or getting its colors.
    private struct ScrollTarget: Equatable {
        let line: Int?
        let revision: Int
        let lineCount: Int
        let colored: Bool
    }

    @ViewBuilder
    private var reading: some View {
        VStack(alignment: .leading, spacing: 12) {
            if let text {
                MorphMarkdownText(
                    text,
                    scale: .reading,
                    imageLoader: load,
                    onTapImage: { title, data in
                        previewImage = MorphLightboxImageItem(title: title, data: data)
                    },
                    selectableText: true
                )
                .equatable()
                .frame(maxWidth: .infinity, alignment: .leading)
                if loadFailed {
                    Text(L("Showing preview only. Failed to load the full file."))
                        .anymorphText(.footnote, weight: .base, color: AnymorphColor.fgTertiary)
                }
            } else if loadFailed {
                VStack(alignment: .leading, spacing: 10) {
                    Text(L("Failed to load file."))
                        .anymorphText(.callout, weight: .base, color: AnymorphColor.fgTertiary)
                    HStack(spacing: 8) {
                        Button(L("Retry")) {
                            retryCount += 1
                        }
                        .morphPill(.secondary, height: 28)
                        #if os(macOS)
                        if existingLocalURL != nil {
                            Button(L("Reveal in Finder__v2")) {
                                revealInFinder()
                            }
                            .morphPill(.secondary, height: 28)
                        }
                        #endif
                    }
                }
            } else if isLoading || file.source != nil {
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text(L("Loading…"))
                        .anymorphText(.footnote, weight: .base, color: AnymorphColor.fgTertiary)
                }
            }
        }
    }
}
