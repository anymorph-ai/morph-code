import MorphCore
import SwiftUI
import WebKit
#if os(macOS)
import AppKit
#else
import UIKit
#endif

// MARK: - Inline Block LaTeX Math Renderer

/// Asynchronously loads the vendored `katex@0.19.1` JS + font-inlined CSS (MIT license) off `@MainActor`
/// and caches reusable `WKUserScript`s once per process.
enum MorphMathSupport {
    private struct LoadedSources: Sendable {
        let scriptSource: String
        let cssInjectionScriptSource: String
    }

    @MainActor private static var cachedScripts: [WKUserScript]?
    @MainActor private static var missingResource = false
    @MainActor private static var inFlightLoad: Task<[WKUserScript]?, Never>?

    @MainActor
    static var cachedUserScripts: [WKUserScript]? {
        cachedScripts
    }

    @MainActor
    static var isResourceMissing: Bool {
        missingResource
    }

    private nonisolated static func readBundledSources() -> LoadedSources? {
        guard let jsURL = Bundle.main.url(forResource: "katex.min", withExtension: "js"),
              let cssURL = Bundle.main.url(forResource: "katex.min", withExtension: "css"),
              let scriptSource = try? String(contentsOf: jsURL, encoding: .utf8),
              let cssSource = try? String(contentsOf: cssURL, encoding: .utf8) else {
            return nil
        }
        let encodedCSS = MorphMarkdownLayout.encodeJavaScriptStringLiteralArray(cssSource)
        return LoadedSources(
            scriptSource: scriptSource,
            cssInjectionScriptSource: "window.__morphKatexCSS = \(encodedCSS)[0];"
        )
    }

    @MainActor
    static func loadUserScripts() async -> [WKUserScript]? {
        if let cachedScripts {
            return cachedScripts
        }
        if missingResource {
            return nil
        }
        if let inFlightLoad {
            return await inFlightLoad.value
        }
        let task = Task<[WKUserScript]?, Never> {
            let sources = await Task.detached(priority: .userInitiated) {
                Self.readBundledSources()
            }.value
            guard let sources else {
                missingResource = true
                inFlightLoad = nil
                return nil
            }
            let katexScript = WKUserScript(
                source: sources.scriptSource,
                injectionTime: .atDocumentStart,
                forMainFrameOnly: true
            )
            let cssScript = WKUserScript(
                source: sources.cssInjectionScriptSource,
                injectionTime: .atDocumentStart,
                forMainFrameOnly: true
            )
            let scripts = [katexScript, cssScript]
            cachedScripts = scripts
            inFlightLoad = nil
            return scripts
        }
        inFlightLoad = task
        return await task.value
    }

    static func buildDocument(source: String, isDark: Bool, fontSize: Double) -> String {
        MorphMathDocument.build(source: source, isDark: isDark, fontSize: fontSize)
    }
}

// MARK: - Shared Pre-Warmed Offscreen KaTeX Snapshot Renderer

@MainActor
final class MorphMathSnapshotRenderer: NSObject, WKNavigationDelegate {
    #if os(macOS)
    typealias PlatformImage = NSImage
    #else
    typealias PlatformImage = UIImage
    #endif

    final class SnapshotEntry: NSObject, @unchecked Sendable {
        let source: String
        let image: PlatformImage?
        let height: CGFloat
        let overflowX: Bool
        let error: String?
        let renderedWidth: CGFloat
        let widthBucket: Int
        let isDark: Bool
        let fontSizeTenths: Int
        let scaleTenths: Int

        init(
            source: String,
            image: PlatformImage?,
            height: CGFloat,
            overflowX: Bool,
            error: String?,
            renderedWidth: CGFloat,
            widthBucket: Int,
            isDark: Bool,
            fontSizeTenths: Int,
            scaleTenths: Int
        ) {
            self.source = source
            self.image = image
            self.height = height
            self.overflowX = overflowX
            self.error = error
            self.renderedWidth = renderedWidth
            self.widthBucket = widthBucket
            self.isDark = isDark
            self.fontSizeTenths = fontSizeTenths
            self.scaleTenths = scaleTenths
        }

        func matches(
            source: String,
            widthBucket: Int,
            isDark: Bool,
            fontSizeTenths: Int,
            scaleTenths: Int
        ) -> Bool {
            self.widthBucket == widthBucket
                && self.isDark == isDark
                && self.fontSizeTenths == fontSizeTenths
                && self.scaleTenths == scaleTenths
                && self.source.isByteEqual(to: source)
        }
    }

    private struct RenderJob {
        let cacheKey: String
        let source: String
        let widthBucket: Int
        let isDark: Bool
        let fontSize: Double
        let fontSizeTenths: Int
        let displayScale: CGFloat
        let scaleTenths: Int
    }

    static let shared = MorphMathSnapshotRenderer()

    private let cache: NSCache<NSString, SnapshotEntry> = {
        let c = NSCache<NSString, SnapshotEntry>()
        c.countLimit = 192
        c.totalCostLimit = 32 * 1024 * 1024
        return c
    }()

    private var webView: WKWebView?
    private var isShellReady = false
    private var shellLoadContinuations: [CheckedContinuation<Bool, Never>] = []
    private var pendingJobs: [RenderJob] = []
    private var inFlightContinuations: [String: [CheckedContinuation<SnapshotEntry?, Never>]] = [:]
    private var isProcessingQueue = false
    private var needsExplicitPixelWidth = false

    private static let minHeight: CGFloat = 44
    private static let maxHeight: CGFloat = 600

    static func widthBucket(for width: CGFloat) -> Int {
        guard width.isFinite, width > 0 else { return 704 }
        return max(220, min(1400, Int((width / 16).rounded()) * 16))
    }

    static func fontSizeTenths(for fontSize: Double) -> Int {
        Int((fontSize * 10).rounded())
    }

    static func scaleTenths(for displayScale: CGFloat) -> Int {
        Int((max(1, displayScale) * 10).rounded())
    }

    private static func cacheKeyString(
        sourceKey: ByteExactKey,
        widthBucket: Int,
        isDark: Bool,
        fontSizeTenths: Int,
        scaleTenths: Int
    ) -> String {
        "\(sourceKey.utf8Hash):\(sourceKey.utf8Count):\(widthBucket):\(isDark ? 1 : 0):\(fontSizeTenths):\(scaleTenths)"
    }

    func cachedSnapshot(
        source: String,
        width: CGFloat,
        isDark: Bool,
        fontSize: Double,
        displayScale: CGFloat
    ) -> SnapshotEntry? {
        let bucket = Self.widthBucket(for: width)
        let fsTenths = Self.fontSizeTenths(for: fontSize)
        let sTenths = Self.scaleTenths(for: displayScale)
        let key = Self.cacheKeyString(
            sourceKey: ByteExactKey(source),
            widthBucket: bucket,
            isDark: isDark,
            fontSizeTenths: fsTenths,
            scaleTenths: sTenths
        ) as NSString
        guard let hit = cache.object(forKey: key),
              hit.matches(source: source, widthBucket: bucket, isDark: isDark, fontSizeTenths: fsTenths, scaleTenths: sTenths) else {
            return nil
        }
        return hit
    }

    func trimCache(aggressive: Bool) {
        if aggressive {
            cache.removeAllObjects()
            if !isProcessingQueue && inFlightContinuations.isEmpty {
                tearDownWebView()
            }
        }
    }

    func render(
        source: String,
        width: CGFloat,
        isDark: Bool,
        fontSize: Double,
        displayScale: CGFloat
    ) async -> SnapshotEntry? {
        if let hit = cachedSnapshot(
            source: source,
            width: width,
            isDark: isDark,
            fontSize: fontSize,
            displayScale: displayScale
        ) {
            return hit
        }
        let bucket = Self.widthBucket(for: width)
        let fsTenths = Self.fontSizeTenths(for: fontSize)
        let sTenths = Self.scaleTenths(for: displayScale)
        let key = Self.cacheKeyString(
            sourceKey: ByteExactKey(source),
            widthBucket: bucket,
            isDark: isDark,
            fontSizeTenths: fsTenths,
            scaleTenths: sTenths
        )

        return await withCheckedContinuation { continuation in
            if inFlightContinuations[key] != nil {
                inFlightContinuations[key]?.append(continuation)
                return
            }
            inFlightContinuations[key] = [continuation]
            pendingJobs.append(RenderJob(
                cacheKey: key,
                source: source,
                widthBucket: bucket,
                isDark: isDark,
                fontSize: fontSize,
                fontSizeTenths: fsTenths,
                displayScale: max(1, displayScale),
                scaleTenths: sTenths
            ))
            if !isProcessingQueue {
                isProcessingQueue = true
                Task { @MainActor [weak self] in
                    await self?.processQueue()
                }
            }
        }
    }

    private func processQueue() async {
        while !pendingJobs.isEmpty {
            let job = pendingJobs.removeFirst()
            let result = await executeJob(job)
            let waiters = inFlightContinuations.removeValue(forKey: job.cacheKey) ?? []
            for waiter in waiters {
                waiter.resume(returning: result)
            }
        }
        isProcessingQueue = false
    }

    private func ensureShellReady() async -> WKWebView? {
        if let webView, isShellReady {
            return webView
        }
        guard let scripts = await MorphMathSupport.loadUserScripts() else {
            return nil
        }
        if webView == nil {
            let controller = WKUserContentController()
            for script in scripts {
                controller.addUserScript(script)
            }
            let config = WKWebViewConfiguration()
            config.websiteDataStore = .nonPersistent()
            config.userContentController = controller
            let wv = WKWebView(frame: CGRect(x: 0, y: 0, width: 704, height: 120), configuration: config)
            wv.navigationDelegate = self
            #if os(macOS)
            wv.setValue(false, forKey: "drawsBackground")
            #else
            wv.isOpaque = false
            wv.backgroundColor = .clear
            wv.scrollView.backgroundColor = .clear
            wv.scrollView.isScrollEnabled = false
            #endif
            self.webView = wv
            self.isShellReady = false
            wv.loadHTMLString(Self.shellHTML, baseURL: nil)
        }

        if isShellReady {
            return webView
        }

        let loaded = await withCheckedContinuation { continuation in
            shellLoadContinuations.append(continuation)
        }
        return loaded ? webView : nil
    }

    private func tearDownWebView() {
        webView?.navigationDelegate = nil
        webView = nil
        isShellReady = false
        let waiters = shellLoadContinuations
        shellLoadContinuations.removeAll()
        for waiter in waiters {
            waiter.resume(returning: false)
        }
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        guard webView === self.webView else { return }
        isShellReady = true
        let waiters = shellLoadContinuations
        shellLoadContinuations.removeAll()
        for waiter in waiters {
            waiter.resume(returning: true)
        }
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: any Error) {
        guard webView === self.webView else { return }
        tearDownWebView()
    }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: any Error) {
        guard webView === self.webView else { return }
        tearDownWebView()
    }

    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        guard webView === self.webView else { return }
        tearDownWebView()
    }

    private func executeJob(_ job: RenderJob) async -> SnapshotEntry? {
        guard let wv = await ensureShellReady() else {
            return nil
        }

        let renderWidth = CGFloat(job.widthBucket)
        let clampedFontSize = job.fontSize.isFinite ? min(24.0, max(11.0, job.fontSize)) : 14.0
        if abs(wv.frame.width - renderWidth) > 0.5 || wv.frame.height < 200 {
            wv.frame = CGRect(x: 0, y: 0, width: renderWidth, height: Self.maxHeight)
            #if os(macOS)
            wv.layoutSubtreeIfNeeded()
            #else
            wv.layoutIfNeeded()
            #endif
        }

        let rawResult: Any?
        do {
            rawResult = try await wv.callAsyncJavaScript(
                "return await window.__morphRenderMathSnapshot(src, dark, fs);",
                arguments: [
                    "src": job.source,
                    "dark": job.isDark,
                    "fs": clampedFontSize,
                ],
                in: nil,
                contentWorld: .page
            )
        } catch {
            return nil
        }

        guard let dict = rawResult as? [String: Any],
              let status = dict["status"] as? String else {
            return nil
        }

        if status == "error" {
            let trimmed = (dict["message"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            let entry = SnapshotEntry(
                source: job.source,
                image: nil,
                height: 56,
                overflowX: false,
                error: trimmed.isEmpty ? L("Math formula failed to render") : trimmed,
                renderedWidth: renderWidth,
                widthBucket: job.widthBucket,
                isDark: job.isDark,
                fontSizeTenths: job.fontSizeTenths,
                scaleTenths: job.scaleTenths
            )
            cache.setObject(entry, forKey: job.cacheKey as NSString, cost: 256)
            return entry
        }

        guard status == "ok" else { return nil }
        let rawHeight = (dict["height"] as? NSNumber)?.doubleValue ?? 56
        let clampedHeight = min(Self.maxHeight, max(Self.minHeight, CGFloat(ceil(rawHeight))))
        let overflowX = (dict["overflowX"] as? Bool)
            ?? ((dict["overflowX"] as? NSNumber)?.boolValue ?? false)

        if overflowX {
            let entry = SnapshotEntry(
                source: job.source,
                image: nil,
                height: clampedHeight,
                overflowX: true,
                error: nil,
                renderedWidth: renderWidth,
                widthBucket: job.widthBucket,
                isDark: job.isDark,
                fontSizeTenths: job.fontSizeTenths,
                scaleTenths: job.scaleTenths
            )
            cache.setObject(entry, forKey: job.cacheKey as NSString, cost: 256)
            return entry
        }

        if abs(wv.frame.height - clampedHeight) > 0.5 || abs(wv.frame.width - renderWidth) > 0.5 {
            wv.frame = CGRect(x: 0, y: 0, width: renderWidth, height: clampedHeight)
            #if os(macOS)
            wv.layoutSubtreeIfNeeded()
            #else
            wv.layoutIfNeeded()
            #endif
        }

        guard let captured = await captureSnapshot(
            webView: wv,
            width: renderWidth,
            height: clampedHeight,
            displayScale: job.displayScale
        ) else {
            return nil
        }

        let entry = SnapshotEntry(
            source: job.source,
            image: captured.image,
            height: clampedHeight,
            overflowX: false,
            error: nil,
            renderedWidth: renderWidth,
            widthBucket: job.widthBucket,
            isDark: job.isDark,
            fontSizeTenths: job.fontSizeTenths,
            scaleTenths: job.scaleTenths
        )
        cache.setObject(entry, forKey: job.cacheKey as NSString, cost: max(1, captured.byteCost))
        return entry
    }

    private func captureSnapshot(
        webView: WKWebView,
        width: CGFloat,
        height: CGFloat,
        displayScale: CGFloat
    ) async -> (image: PlatformImage, byteCost: Int)? {
        func request(snapshotWidth: CGFloat) async -> PlatformImage? {
            let cfg = WKSnapshotConfiguration()
            cfg.rect = CGRect(x: 0, y: 0, width: width, height: height)
            cfg.afterScreenUpdates = true
            cfg.snapshotWidth = NSNumber(value: Double(snapshotWidth))
            return try? await webView.takeSnapshot(configuration: cfg)
        }

        #if os(macOS)
        let targetWidth = needsExplicitPixelWidth ? width * displayScale : width
        guard var image = await request(snapshotWidth: targetWidth),
              var cg = image.cgImage(forProposedRect: nil, context: nil, hints: nil),
              cg.width > 0, cg.height > 0 else {
            return nil
        }
        if !needsExplicitPixelWidth, displayScale > 1.05, CGFloat(cg.width) < width * displayScale * 0.85 {
            needsExplicitPixelWidth = true
            if let hiRes = await request(snapshotWidth: width * displayScale),
               let hiCG = hiRes.cgImage(forProposedRect: nil, context: nil, hints: nil),
               hiCG.width > 0, hiCG.height > 0 {
                image = hiRes
                cg = hiCG
            }
        }
        let normalized = NSImage(cgImage: cg, size: NSSize(width: width, height: height))
        return (normalized, cg.bytesPerRow * cg.height)
        #else
        guard let image = await request(snapshotWidth: width),
              let cg = image.cgImage,
              cg.width > 0, cg.height > 0 else {
            return nil
        }
        let scale = max(1, CGFloat(cg.width) / max(1, width))
        let normalized = UIImage(cgImage: cg, scale: scale, orientation: .up)
        return (normalized, cg.bytesPerRow * cg.height)
        #endif
    }

    private static let shellHTML = """
    <!doctype html>
    <html data-theme="light">
    <head>
    <meta charset="utf-8">
    <meta name="viewport" content="width=device-width, initial-scale=1.0">
    <meta http-equiv="Content-Security-Policy" content="default-src 'none'; script-src 'unsafe-inline'; style-src 'unsafe-inline'; img-src data:; font-src data:;">
    <style>
    html, body {
      margin: 0;
      padding: 0;
      background: transparent;
      color: #161616;
      font-size: 14px;
      font-family: -apple-system, BlinkMacSystemFont, 'Apple SD Gothic Neo', sans-serif;
      -webkit-font-smoothing: antialiased;
      overflow: hidden;
    }
    #stage {
      box-sizing: border-box;
      width: 100%;
      padding: 14px 16px;
      overflow-x: auto;
      overflow-y: hidden;
      display: flex;
      align-items: center;
    }
    #math {
      margin: 0 auto;
      flex: 0 0 auto;
    }
    .katex-display {
      margin: 0 !important;
    }
    .katex-display > .katex {
      text-align: center;
      white-space: nowrap;
    }
    .katex .hangul_fallback,
    .katex .cjk_fallback {
      font-family: -apple-system, BlinkMacSystemFont, 'Apple SD Gothic Neo', sans-serif;
      font-size: 0.90em;
    }
    .katex .text {
      font-family: KaTeX_Main, -apple-system, BlinkMacSystemFont, 'Apple SD Gothic Neo', serif;
    }
    </style>
    </head>
    <body>
    <div id="stage"><div id="math"></div></div>
    <script>
    (function () {
      var stage = document.getElementById('stage');
      var container = document.getElementById('math');

      function injectStylesheet() {
        if (document.getElementById('morph-katex-css')) { return; }
        if (typeof window.__morphKatexCSS !== 'string' || !window.__morphKatexCSS.length) { return; }
        var style = document.createElement('style');
        style.id = 'morph-katex-css';
        style.textContent = window.__morphKatexCSS;
        document.head.appendChild(style);
      }

      window.__morphRenderMathSnapshot = async function (source, isDark, fontSize) {
        injectStylesheet();
        if (!window.katex || typeof window.katex.render !== 'function') {
          return { status: 'error', message: 'KaTeX runtime failed to initialize.' };
        }
        document.documentElement.setAttribute('data-theme', isDark ? 'dark' : 'light');
        document.body.style.color = isDark ? '#FAFAFA' : '#161616';
        document.body.style.fontSize = Number(fontSize).toFixed(2) + 'px';
        container.innerHTML = '';
        try {
          window.katex.render(source, container, {
            displayMode: true,
            throwOnError: true,
            strict: 'ignore',
            trust: false,
            output: 'htmlAndMathml'
          });
          if (document.fonts && document.fonts.ready) {
            await document.fonts.ready;
          }
          var rect = stage.getBoundingClientRect();
          var h = Math.ceil(Math.max(rect.height, stage.scrollHeight));
          var overflowX = stage.scrollWidth > stage.clientWidth + 1;
          return { status: 'ok', height: h, overflowX: overflowX };
        } catch (err) {
          container.innerHTML = '';
          var msg = (err && err.message) ? err.message : String(err || 'Math rendering failed.');
          return { status: 'error', message: msg.trim() };
        }
      };
    })();
    </script>
    </body>
    </html>
    """
}

/// Renders a Markdown block LaTeX equation (`$$...$$`, `\[...\]`, or fenced `math`/`katex`) offline via KaTeX,
/// keeping a lightweight monochrome container with hover/context actions for copying or toggling raw LaTeX source.
struct MorphInlineMathBlockView: View, Equatable {
    let source: String
    var scale: AnymorphTypeScale = .reading
    var isClosed: Bool = true
    var cacheHighlight: Bool = true

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.displayScale) private var displayScale
    @State private var containerWidth: CGFloat = {
        #if os(macOS)
        return 704
        #else
        return 360
        #endif
    }()
    @State private var rawHeight: CGFloat = 56
    @State private var hasHorizontalOverflow = false
    @State private var isLoading = true
    @State private var renderError: String?
    @State private var showSource = false
    @State private var copied = false
    @State private var snapshotEntry: MorphMathSnapshotRenderer.SnapshotEntry?
    @State private var fallbackToLiveWebView = false
    @State private var loadedUserScripts: [WKUserScript]?
    @State private var resourceMissing = false
    #if os(macOS)
    @State private var isHovered = false
    #endif

    private static let minHeight: CGFloat = 44
    private static let maxHeight: CGFloat = 600

    nonisolated static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.source.isByteEqual(to: rhs.source)
            && lhs.scale == rhs.scale
            && lhs.isClosed == rhs.isClosed
            && lhs.cacheHighlight == rhs.cacheHighlight
    }

    private var isDark: Bool { colorScheme == .dark }
    private var mathFontSize: Double { Double(max(12.5, scale.size * 0.96)) }
    private var widthBucket: Int { MorphMathSnapshotRenderer.widthBucket(for: containerWidth) }
    private var fontSizeTenths: Int { MorphMathSnapshotRenderer.fontSizeTenths(for: mathFontSize) }
    private var scaleTenths: Int { MorphMathSnapshotRenderer.scaleTenths(for: displayScale) }

    private struct RenderTaskID: Equatable {
        let sourceKey: ByteExactKey
        let widthBucket: Int
        let isDark: Bool
        let fontSizeTenths: Int
        let scaleTenths: Int
        let isClosed: Bool
        let showSource: Bool
        let fallbackToLiveWebView: Bool
    }

    private var renderTaskID: RenderTaskID {
        RenderTaskID(
            sourceKey: ByteExactKey(source),
            widthBucket: widthBucket,
            isDark: isDark,
            fontSizeTenths: fontSizeTenths,
            scaleTenths: scaleTenths,
            isClosed: isClosed,
            showSource: showSource,
            fallbackToLiveWebView: fallbackToLiveWebView
        )
    }

    private func resolvedSnapshot() -> MorphMathSnapshotRenderer.SnapshotEntry? {
        if let snapshotEntry,
           snapshotEntry.matches(
            source: source,
            widthBucket: widthBucket,
            isDark: isDark,
            fontSizeTenths: fontSizeTenths,
            scaleTenths: scaleTenths
           ) {
            return snapshotEntry
        }
        return MorphMathSnapshotRenderer.shared.cachedSnapshot(
            source: source,
            width: containerWidth,
            isDark: isDark,
            fontSize: mathFontSize,
            displayScale: displayScale
        )
    }

    private func effectiveError(snapshot: MorphMathSnapshotRenderer.SnapshotEntry?) -> String? {
        if resourceMissing || MorphMathSupport.isResourceMissing {
            return L("Math renderer resource is missing from the app bundle.")
        }
        return renderError ?? snapshot?.error
    }

    var body: some View {
        let snapshot = isClosed ? resolvedSnapshot() : nil
        let error = effectiveError(snapshot: snapshot)
        let activeHeight = min(Self.maxHeight, max(Self.minHeight, snapshot?.height ?? rawHeight))
        let needsLiveWebView = fallbackToLiveWebView || (snapshot?.overflowX == true)
        let userScripts = loadedUserScripts ?? MorphMathSupport.cachedUserScripts

        Group {
            if !isClosed {
                streamingPlaceholderView
            } else if let error {
                errorFallbackView(error: error)
            } else if showSource {
                sourceView
            } else if !needsLiveWebView, let snapshot, let image = snapshot.image {
                snapshotFormulaView(image: image, height: activeHeight)
            } else if needsLiveWebView, let userScripts {
                liveFormulaView(userScripts: userScripts, height: activeHeight)
            } else {
                Color.clear
                    .frame(maxWidth: .infinity)
                    .frame(height: activeHeight)
                    .background(AnymorphColor.bgSubtle)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .clipShape(RoundedRectangle(cornerRadius: AnymorphRadius.lg, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: AnymorphRadius.lg, style: .continuous)
                .strokeBorder(AnymorphColor.strokeLight, lineWidth: 1)
        )
        .onGeometryChange(for: CGFloat.self) { proxy in
            (proxy.size.width / 16).rounded() * 16
        } action: { quantizedWidth in
            if quantizedWidth > 0, abs(quantizedWidth - containerWidth) >= 16 {
                containerWidth = quantizedWidth
            }
        }
        .task(id: renderTaskID) {
            guard isClosed, !showSource else { return }
            if !fallbackToLiveWebView {
                if let cached = MorphMathSnapshotRenderer.shared.cachedSnapshot(
                    source: source,
                    width: containerWidth,
                    isDark: isDark,
                    fontSize: mathFontSize,
                    displayScale: displayScale
                ) {
                    snapshotEntry = cached
                    if abs(cached.height - rawHeight) > 1.5 {
                        rawHeight = cached.height
                    }
                    if cached.overflowX {
                        hasHorizontalOverflow = true
                        if loadedUserScripts == nil {
                            let scripts = await MorphMathSupport.loadUserScripts()
                            guard !Task.isCancelled else { return }
                            loadedUserScripts = scripts
                            resourceMissing = (scripts == nil)
                        }
                    }
                    return
                }
                let rendered = await MorphMathSnapshotRenderer.shared.render(
                    source: source,
                    width: containerWidth,
                    isDark: isDark,
                    fontSize: mathFontSize,
                    displayScale: displayScale
                )
                guard !Task.isCancelled else { return }
                if let rendered {
                    snapshotEntry = rendered
                    if abs(rendered.height - rawHeight) > 1.5 {
                        rawHeight = rendered.height
                    }
                    if rendered.overflowX {
                        hasHorizontalOverflow = true
                        let scripts = await MorphMathSupport.loadUserScripts()
                        guard !Task.isCancelled else { return }
                        loadedUserScripts = scripts
                        resourceMissing = (scripts == nil)
                    }
                    return
                }
                if MorphMathSupport.isResourceMissing {
                    resourceMissing = true
                    return
                }
                fallbackToLiveWebView = true
            }
            if loadedUserScripts == nil {
                let scripts = await MorphMathSupport.loadUserScripts()
                guard !Task.isCancelled else { return }
                loadedUserScripts = scripts
                resourceMissing = (scripts == nil)
            }
        }
        .onChange(of: source) { _, _ in
            renderError = nil
            hasHorizontalOverflow = false
            fallbackToLiveWebView = false
            snapshotEntry = nil
            isLoading = !showSource
        }
        .onChange(of: colorScheme) { _, _ in
            if effectiveError(snapshot: resolvedSnapshot()) == nil, !showSource, isClosed {
                isLoading = true
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel(L("Formula"))
    }

    private var streamingPlaceholderView: some View {
        Text(source.isEmpty ? "$$" : source)
            .anymorphText(.footnote, color: AnymorphColor.fgSecondary, monospaced: true)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 14)
            .padding(.vertical, 11)
            .background(AnymorphColor.bgSubtle)
    }

    private func snapshotFormulaView(image: MorphMathSnapshotRenderer.PlatformImage, height: CGFloat) -> some View {
        ZStack(alignment: .topTrailing) {
            ZStack {
                #if os(macOS)
                Image(nsImage: image)
                    .interpolation(.high)
                    .resizable()
                    .scaledToFit()
                #else
                Image(uiImage: image)
                    .interpolation(.high)
                    .resizable()
                    .scaledToFit()
                #endif
            }
            .frame(maxWidth: .infinity)
            .frame(height: height)
            .background(AnymorphColor.bgSubtle)

            overlayActionControls
        }
        #if os(macOS)
        .onHover { hovering in
            if !MorphMacLiveScrollCoordinator.isAnyConversationLiveScrolling {
                isHovered = hovering
            } else if !hovering {
                isHovered = false
            }
        }
        #endif
        .contextMenu {
            formulaContextMenu
        }
    }

    private func liveFormulaView(userScripts: [WKUserScript], height: CGFloat) -> some View {
        let documentKey = MorphRenderedHTMLDocumentKey(
            source: source,
            isDark: isDark,
            variant: fontSizeTenths,
            reloadNonce: 0
        )
        return ZStack(alignment: .topTrailing) {
            MorphRenderedHTMLRepresentable(
                documentKey: documentKey,
                buildDocument: {
                    MorphMathSupport.buildDocument(
                        source: source,
                        isDark: isDark,
                        fontSize: mathFontSize
                    )
                },
                isDark: isDark,
                scrollEnabled: hasHorizontalOverflow,
                horizontalScrollOnly: true,
                userScripts: userScripts,
                onHeightChange: { next in
                    if abs(next - rawHeight) > 1.5 {
                        rawHeight = next
                    }
                },
                onStatus: { status, message in
                    switch status {
                    case "ok":
                        renderError = nil
                        isLoading = false
                    case "error":
                        isLoading = false
                        let trimmed = (message ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                        renderError = trimmed.isEmpty ? L("Math formula failed to render") : trimmed
                    default:
                        break
                    }
                },
                onAction: { action, body in
                    if action == "overflow" {
                        let overflow = (body["overflowX"] as? Bool)
                            ?? ((body["overflowX"] as? NSNumber)?.boolValue ?? false)
                        if overflow != hasHorizontalOverflow {
                            hasHorizontalOverflow = overflow
                        }
                    }
                },
                onExternalLink: nil
            )
            .opacity(isLoading ? 0 : 1)
            .frame(maxWidth: .infinity)
            .frame(height: height)
            .background(AnymorphColor.bgSubtle)

            overlayActionControls
        }
        #if os(macOS)
        .onHover { hovering in
            if !MorphMacLiveScrollCoordinator.isAnyConversationLiveScrolling {
                isHovered = hovering
            } else if !hovering {
                isHovered = false
            }
        }
        #endif
        .contextMenu {
            formulaContextMenu
        }
    }

    @ViewBuilder
    private var overlayActionControls: some View {
        #if os(macOS)
        if isHovered || copied {
            floatingOverlayActions
                .padding(6)
                .transition(.opacity.animation(AnymorphMotion.fast))
        }
        #else
        floatingOverlayActions
            .padding(6)
        #endif
    }

    @ViewBuilder
    private var formulaContextMenu: some View {
        Button {
            copySource()
        } label: {
            Label(L("Copy LaTeX"), systemImage: "doc.on.doc")
        }
        Button {
            showSource = true
        } label: {
            Label(L("Show Source"), systemImage: "chevron.left.forwardslash.chevron.right")
        }
    }

    private var floatingOverlayActions: some View {
        HStack(spacing: 4) {
            Button {
                showSource = true
            } label: {
                Text("TeX")
                    .anymorphText(.caption, weight: .base, color: AnymorphColor.fgTertiary, monospaced: true)
                    .padding(.horizontal, 5)
                    .padding(.vertical, 2)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.morphPlain)
            .help(L("Show Source"))

            Button {
                copySource()
            } label: {
                HStack(spacing: 3) {
                    MorphLucideIcon(copied ? .check : .copy, size: 11)
                    #if os(macOS)
                    Text(copied ? L("Copied") : L("Copy"))
                        .anymorphText(.caption, weight: .base, color: copied ? AnymorphColor.fgPrimary : AnymorphColor.fgTertiary)
                    #endif
                }
                .foregroundStyle(copied ? AnymorphColor.fgPrimary : AnymorphColor.fgTertiary)
                .padding(.horizontal, 5)
                .padding(.vertical, 2)
                .contentShape(Rectangle())
            }
            .buttonStyle(.morphPlain)
            .help(L("Copy LaTeX"))
            .accessibilityLabel(L("Copy LaTeX"))
        }
        .padding(.horizontal, 4)
        .padding(.vertical, 2)
        .background(AnymorphColor.bgBase.opacity(0.92))
        .clipShape(RoundedRectangle(cornerRadius: AnymorphRadius.sm, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: AnymorphRadius.sm, style: .continuous)
                .strokeBorder(AnymorphColor.strokeLight, lineWidth: 1)
        )
    }

    private var sourceView: some View {
        VStack(alignment: .leading, spacing: 0) {
            sourceHeaderBar(canReturnToFormula: true)
            AnymorphDivider()
            MorphMarkdownCodeBody(
                language: "latex",
                text: source,
                wraps: true,
                cacheHighlight: cacheHighlight
            )
        }
    }

    private func errorFallbackView(error: String) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            sourceHeaderBar(canReturnToFormula: false)
            AnymorphDivider()
            HStack(alignment: .top, spacing: 8) {
                Image(systemName: "exclamationmark.triangle")
                    .font(.system(size: 11.5, weight: .medium))
                    .foregroundStyle(AnymorphColor.fgSecondary)
                    .padding(.top, 2)
                VStack(alignment: .leading, spacing: 2) {
                    Text(L("Math formula failed to render"))
                        .anymorphText(.caption, weight: .emphasis, color: AnymorphColor.fgPrimary)
                    if !error.isEmpty {
                        Text(error)
                            .anymorphText(.caption, color: AnymorphColor.fgSecondary, monospaced: true)
                            .fixedSize(horizontal: false, vertical: true)
                            .lineLimit(4)
                    }
                }
                .textSelection(.enabled)
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 9)
            .background(AnymorphColor.bgGrouped.opacity(0.6))

            AnymorphDivider()

            MorphMarkdownCodeBody(
                language: "latex",
                text: source,
                wraps: true,
                cacheHighlight: cacheHighlight
            )
        }
    }

    private func sourceHeaderBar(canReturnToFormula: Bool) -> some View {
        HStack(spacing: 12) {
            Text("latex")
                .anymorphText(.caption, weight: .emphasis, color: AnymorphColor.fgTertiary, monospaced: true)
            Spacer()
            if canReturnToFormula {
                Button {
                    showSource = false
                    isLoading = true
                } label: {
                    Text(L("Formula"))
                        .anymorphText(.caption, weight: .base, color: AnymorphColor.fgTertiary)
                        .padding(.horizontal, 4)
                        .padding(.vertical, 2)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.morphPlain)
                .help(L("Show Formula"))
            }
            Button {
                copySource()
            } label: {
                HStack(spacing: 4) {
                    MorphLucideIcon(copied ? .check : .copy, size: 12)
                    Text(copied ? L("Copied") : L("Copy"))
                        .anymorphText(.caption, weight: .base, color: copied ? AnymorphColor.fgPrimary : AnymorphColor.fgTertiary)
                }
                .foregroundStyle(copied ? AnymorphColor.fgPrimary : AnymorphColor.fgTertiary)
                .padding(.horizontal, 4)
                .padding(.vertical, 2)
                .contentShape(Rectangle())
            }
            .buttonStyle(.morphPlain)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 7)
        .background(AnymorphColor.bgGrouped)
    }

    private func copySource() {
        MorphClipboard.copy(source)
        copied = true
        Task {
            try? await Task.sleep(for: .seconds(1.4))
            copied = false
        }
    }
}
