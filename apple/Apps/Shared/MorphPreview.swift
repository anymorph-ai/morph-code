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
    func morphFilePreview(
        _ item: Binding<MorphFileItem?>,
        load: @escaping (String) async -> Data?,
        onError: @escaping (String) -> Void
    ) -> some View {
        modifier(MorphFilePreview(item: item, load: load, onError: onError))
    }
}

#if os(iOS)
private struct MorphImagePreview: ViewModifier {
    @Binding var item: MorphLightboxImageItem?
    @State private var fileURL: URL?

    func body(content: Content) -> some View {
        content
            .quickLookPreview($fileURL)
            .onChange(of: item) { _, opened in
                guard let opened else { return }
                // Quick Look owns the preview from here; the next tap is a new item.
                item = nil
                fileURL = MorphPreviewFile.write(opened.data, name: opened.title, type: MorphPreviewFile.imageType(opened.data))
            }
    }
}
#endif

private struct MorphFilePreview: ViewModifier {
    @Binding var item: MorphFileItem?
    let load: (String) async -> Data?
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
                reading = opened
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
    }
    let id = UUID()
    let action: Action
}

#if os(macOS)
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
        let view = PDFView()
        view.autoScales = true
        view.displayMode = .singlePageContinuous
        view.displaysPageBreaks = true
        view.displaysAsBook = false
        view.backgroundColor = .clear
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
            }
        }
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

    let file: MorphFileItem
    let load: (String) async -> Data?
    /// The 1-based line to open at, as a `path:line` link names it.
    let initialLine: Int?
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
    /// The text's lines, colored off the main thread once the text is here.
    @State private var highlightedLines: [[SyntaxToken]]?
    @State private var wraps = false
    @State private var copied = false
    @State private var webViewMode: WebViewMode = .preview
    @State private var pdfPageInfo: MorphPDFPageInfo?
    @State private var pdfZoomCommand: MorphPDFZoomCommand?
    @State private var imageScale: CGFloat = 1.0
    @State private var imagePixelSize: (width: Int, height: Int)?

    init(file: MorphFileItem, load: @escaping (String) async -> Data?, initialLine: Int? = nil) {
        self.file = file
        self.load = load
        self.initialLine = initialLine
        _resolvedKind = State(initialValue: file.initialKind)
        _loadedData = State(initialValue: file.data)
        _text = State(initialValue: file.text)
        _webViewMode = State(initialValue: initialLine != nil ? .source : .preview)
    }

    var body: some View {
        chrome
            .background(AnymorphColor.bgBase)
            .morphImagePreview($previewImage)
            // The reader is a sheet on its own window on a Mac: its images open over the sheet.
            .morphDialogHost()
            .task(id: "\(file.id)#\(retryCount)") {
                await loadFile()
            }
            .task(id: "\(text?.hashValue ?? 0)|\(webViewMode.rawValue)|\(resolvedKind.rawValue)") {
                guard let text, showsCode else {
                    if resolvedKind == .markdown { highlightedLines = nil }
                    return
                }
                let language = MorphSyntaxHighlighter.detectLanguage(hint: nil, filePath: file.path ?? file.name)
                highlightedLines = await Task.detached(priority: .userInitiated) {
                    MorphSyntaxHighlighter.tokenize(text, language: language)
                }.value
            }
            .onDisappear {
                MorphPreviewFile.cleanupTemporary(tempFileURL)
                tempFileURL = nil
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
            highlightedLines = nil
            pdfPageInfo = nil
            imagePixelSize = nil
            loadFailed = false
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
            imagePixelSize = MorphPreviewFile.imagePixelSize(data)
            #if os(iOS)
            prepareTempFileIfNeeded(data: data, kind: refined)
            #endif
        case .quickLook:
            if existingLocalURL == nil {
                prepareTempFileIfNeeded(data: data, kind: refined)
            }
        case .markdown, .html, .svg, .codeOrText:
            if let decoded = String(data: data, encoding: .utf8) {
                text = decoded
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
        guard let url = file.localURL, FileManager.default.fileExists(atPath: url.path) else {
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

    /// Code and plain text: the colored lines, or the plain lines until the colors are ready.
    private var codeLines: [[SyntaxToken]] {
        if let highlightedLines {
            return highlightedLines
        }
        return (text ?? "").components(separatedBy: "\n").map { [SyntaxToken(text: $0, kind: .plain)] }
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
        .background(AnymorphColor.bgBase)
        .clipShape(RoundedRectangle(cornerRadius: AnymorphRadius.lg, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: AnymorphRadius.lg, style: .continuous)
                .strokeBorder(AnymorphColor.strokeBase, lineWidth: 1)
        )
    }

    @ViewBuilder
    private var pdfArea: some View {
        if let data = loadedData {
            #if os(macOS)
            MorphPDFRepresentableView(data: data, zoomCommand: pdfZoomCommand, pageInfo: $pdfPageInfo)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(AnymorphColor.bgSubtle)
                .clipShape(RoundedRectangle(cornerRadius: AnymorphRadius.lg, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: AnymorphRadius.lg, style: .continuous)
                        .strokeBorder(AnymorphColor.strokeBase, lineWidth: 1)
                )
            #else
            MorphPDFRepresentableView(data: data, pageInfo: $pdfPageInfo)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(AnymorphColor.bgSubtle)
            #endif
        }
    }

    @ViewBuilder
    private var imageArea: some View {
        if let data = loadedData {
            #if os(macOS)
            if let nsImage = NSImage(data: data) {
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
                .background(
                    RoundedRectangle(cornerRadius: AnymorphRadius.lg, style: .continuous)
                        .fill(AnymorphColor.bgSubtle)
                )
                .clipShape(RoundedRectangle(cornerRadius: AnymorphRadius.lg, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: AnymorphRadius.lg, style: .continuous)
                        .strokeBorder(AnymorphColor.strokeBase, lineWidth: 1)
                )
            } else {
                binaryFallbackArea
            }
            #else
            if let uiImage = UIImage(data: data) {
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
                .background(AnymorphColor.bgSubtle)
                .clipShape(RoundedRectangle(cornerRadius: AnymorphRadius.lg, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: AnymorphRadius.lg, style: .continuous)
                        .strokeBorder(AnymorphColor.strokeBase, lineWidth: 1)
                )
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
        .background(
            RoundedRectangle(cornerRadius: AnymorphRadius.lg, style: .continuous)
                .fill(AnymorphColor.bgSubtle)
        )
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

    private var chrome: some View {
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
                ToolbarItem(placement: .topBarTrailing) {
                    Button(L("Done")) { dismiss() }
                        .font(AnymorphFonts.font(.body, weight: .emphasis))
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
        if showsPDF {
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
            Label(L("Wrap"), systemImage: "text.word.spacing")
                .labelStyle(.titleAndIcon)
                .foregroundStyle(wraps ? AnymorphColor.fgPrimary : AnymorphColor.fgTertiary)
        }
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
            Label(copied ? L("Copied") : L("Copy"), systemImage: copied ? "checkmark" : "doc.on.doc")
                .labelStyle(.titleAndIcon)
        }
        .help(L("Copy File Contents"))
    }

    /// Numbered, colored lines that scroll to `initialLine` once the whole file is in.
    private var codeReader: some View {
        let lines = codeLines
        return GeometryReader { geometry in
            ScrollViewReader { proxy in
                ScrollView(wraps ? .vertical : [.vertical, .horizontal]) {
                    VStack(alignment: .leading, spacing: 10) {
                        MorphCodeLines(
                            lines: lines,
                            showsLineNumbers: true,
                            wraps: wraps,
                            highlightedLine: initialLine,
                            lazy: true,
                            minRowWidth: wraps ? nil : geometry.size.width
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
                .background(
                    RoundedRectangle(cornerRadius: AnymorphRadius.lg, style: .continuous)
                        .fill(AnymorphColor.bgSubtle)
                )
                .clipShape(RoundedRectangle(cornerRadius: AnymorphRadius.lg, style: .continuous))
                .task(id: ScrollTarget(line: initialLine, lineCount: lines.count, colored: highlightedLines != nil)) {
                    guard let initialLine, initialLine <= lines.count else { return }
                    // Rows lay out on the next pass; scroll once they exist.
                    try? await Task.sleep(for: .milliseconds(60))
                    withAnimation(AnymorphMotion.base) {
                        proxy.scrollTo(initialLine, anchor: .center)
                    }
                }
            }
        }
    }

    /// What the reader scrolls again for: the target line, and the file arriving or getting its colors.
    private struct ScrollTarget: Equatable {
        let line: Int?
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
                    }
                )
                .frame(maxWidth: .infinity, alignment: .leading)
                if loadFailed {
                    Text(L("Showing preview only. Failed to load the full file."))
                        .anymorphText(.footnote, weight: .base, color: AnymorphColor.fgTertiary)
                }
            } else if loadFailed {
                VStack(alignment: .leading, spacing: 10) {
                    Text(L("Failed to load file."))
                        .anymorphText(.callout, weight: .base, color: AnymorphColor.fgTertiary)
                    Button(L("Retry")) {
                        retryCount += 1
                    }
                    .morphPill(.secondary, height: 28)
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
