import MorphCore
import SwiftUI
import WebKit
#if os(macOS)
import AppKit
#else
import UIKit
#endif

// MARK: - Inline Mermaid Diagram Card

/// Asynchronously loads the vendored `mermaid@12.4.1` bundle (MIT license) off `@MainActor`
/// and caches a single reusable `WKUserScript` per process.
enum MorphMermaidSupport {
    @MainActor private static var cachedScript: WKUserScript?
    @MainActor private static var missingResource = false
    @MainActor private static var inFlightLoad: Task<WKUserScript?, Never>?

    @MainActor
    static var cachedUserScript: WKUserScript? {
        cachedScript
    }

    @MainActor
    static var isResourceMissing: Bool {
        missingResource
    }

    private nonisolated static func readBundledSource() -> String? {
        guard let url = Bundle.main.url(forResource: "mermaid.min", withExtension: "js") else {
            return nil
        }
        return try? String(contentsOf: url, encoding: .utf8)
    }

    @MainActor
    static func loadUserScript() async -> WKUserScript? {
        if let cachedScript {
            return cachedScript
        }
        if missingResource {
            return nil
        }
        if let inFlightLoad {
            return await inFlightLoad.value
        }
        let task = Task<WKUserScript?, Never> {
            let source = await Task.detached(priority: .userInitiated) {
                Self.readBundledSource()
            }.value
            guard let source else {
                missingResource = true
                inFlightLoad = nil
                return nil
            }
            let script = WKUserScript(source: source, injectionTime: .atDocumentStart, forMainFrameOnly: true)
            cachedScript = script
            inFlightLoad = nil
            return script
        }
        inFlightLoad = task
        return await task.value
    }

    static func buildDocument(source: String, isDark: Bool, expanded: Bool) -> String {
        MorphMermaidDocument.build(source: source, isDark: isDark, expanded: expanded)
    }
}

// MARK: - Shared Pre-Warmed Offscreen Mermaid Snapshot Renderer

@MainActor
final class MorphMermaidSnapshotRenderer: NSObject, WKNavigationDelegate {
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
        let requiresLiveWebView: Bool
        let error: String?
        let renderedWidth: CGFloat
        let widthBucket: Int
        let isDark: Bool
        let scaleTenths: Int

        init(
            source: String,
            image: PlatformImage?,
            height: CGFloat,
            overflowX: Bool,
            requiresLiveWebView: Bool,
            error: String?,
            renderedWidth: CGFloat,
            widthBucket: Int,
            isDark: Bool,
            scaleTenths: Int
        ) {
            self.source = source
            self.image = image
            self.height = height
            self.overflowX = overflowX
            self.requiresLiveWebView = requiresLiveWebView
            self.error = error
            self.renderedWidth = renderedWidth
            self.widthBucket = widthBucket
            self.isDark = isDark
            self.scaleTenths = scaleTenths
        }

        func matches(
            source: String,
            widthBucket: Int,
            isDark: Bool,
            scaleTenths: Int
        ) -> Bool {
            self.widthBucket == widthBucket
                && self.isDark == isDark
                && self.scaleTenths == scaleTenths
                && self.source.isByteEqual(to: source)
        }
    }

    private struct RenderJob {
        let cacheKey: String
        let source: String
        let widthBucket: Int
        let isDark: Bool
        let displayScale: CGFloat
        let scaleTenths: Int
    }

    static let shared = MorphMermaidSnapshotRenderer()

    private let cache: NSCache<NSString, SnapshotEntry> = {
        let c = NSCache<NSString, SnapshotEntry>()
        c.countLimit = 96
        c.totalCostLimit = 48 * 1024 * 1024
        return c
    }()

    private var webView: WKWebView?
    private var isShellReady = false
    private var shellLoadContinuations: [CheckedContinuation<Bool, Never>] = []
    private var pendingJobs: [RenderJob] = []
    private var inFlightContinuations: [String: [CheckedContinuation<SnapshotEntry?, Never>]] = [:]
    private var isProcessingQueue = false
    private var needsExplicitPixelWidth = false

    private static let minHeight: CGFloat = 96
    private static let maxHeight: CGFloat = 1200

    static func widthBucket(for width: CGFloat) -> Int {
        guard width.isFinite, width > 0 else { return 704 }
        return max(240, min(1400, Int((width / 16).rounded()) * 16))
    }

    static func scaleTenths(for displayScale: CGFloat) -> Int {
        Int((max(1, displayScale) * 10).rounded())
    }

    private static func cacheKeyString(
        sourceKey: ByteExactKey,
        widthBucket: Int,
        isDark: Bool,
        scaleTenths: Int
    ) -> String {
        "\(sourceKey.utf8Hash):\(sourceKey.utf8Count):\(widthBucket):\(isDark ? 1 : 0):\(scaleTenths)"
    }

    func cachedSnapshot(
        source: String,
        width: CGFloat,
        isDark: Bool,
        displayScale: CGFloat
    ) -> SnapshotEntry? {
        let bucket = Self.widthBucket(for: width)
        let sTenths = Self.scaleTenths(for: displayScale)
        let key = Self.cacheKeyString(
            sourceKey: ByteExactKey(source),
            widthBucket: bucket,
            isDark: isDark,
            scaleTenths: sTenths
        ) as NSString
        guard let hit = cache.object(forKey: key),
              hit.matches(source: source, widthBucket: bucket, isDark: isDark, scaleTenths: sTenths) else {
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
        displayScale: CGFloat
    ) async -> SnapshotEntry? {
        if let hit = cachedSnapshot(
            source: source,
            width: width,
            isDark: isDark,
            displayScale: displayScale
        ) {
            return hit
        }
        let bucket = Self.widthBucket(for: width)
        let sTenths = Self.scaleTenths(for: displayScale)
        let key = Self.cacheKeyString(
            sourceKey: ByteExactKey(source),
            widthBucket: bucket,
            isDark: isDark,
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
        guard let script = await MorphMermaidSupport.loadUserScript() else {
            return nil
        }
        if webView == nil {
            let controller = WKUserContentController()
            controller.addUserScript(script)
            let config = WKWebViewConfiguration()
            config.websiteDataStore = .nonPersistent()
            config.userContentController = controller
            let wv = WKWebView(frame: CGRect(x: 0, y: 0, width: 704, height: 320), configuration: config)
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
        if abs(wv.frame.width - renderWidth) > 0.5 || wv.frame.height < 400 {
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
                "return await window.__morphRenderMermaidSnapshot(src, dark);",
                arguments: [
                    "src": job.source,
                    "dark": job.isDark,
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
                height: 180,
                overflowX: false,
                requiresLiveWebView: false,
                error: trimmed.isEmpty ? L("Mermaid diagram failed to render") : trimmed,
                renderedWidth: renderWidth,
                widthBucket: job.widthBucket,
                isDark: job.isDark,
                scaleTenths: job.scaleTenths
            )
            cache.setObject(entry, forKey: job.cacheKey as NSString, cost: 256)
            return entry
        }

        guard status == "ok" else { return nil }
        let rawHeight = (dict["height"] as? NSNumber)?.doubleValue ?? 180
        let overflowsVertically = rawHeight > Double(Self.maxHeight)
        let clampedHeight = min(Self.maxHeight, max(Self.minHeight, CGFloat(ceil(rawHeight))))
        let overflowX = (dict["overflowX"] as? Bool)
            ?? ((dict["overflowX"] as? NSNumber)?.boolValue ?? false)
        let hasLinks = (dict["hasLinks"] as? Bool)
            ?? ((dict["hasLinks"] as? NSNumber)?.boolValue ?? false)

        if overflowX || overflowsVertically || hasLinks {
            let entry = SnapshotEntry(
                source: job.source,
                image: nil,
                height: CGFloat(ceil(rawHeight)),
                overflowX: overflowX,
                requiresLiveWebView: true,
                error: nil,
                renderedWidth: renderWidth,
                widthBucket: job.widthBucket,
                isDark: job.isDark,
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
            requiresLiveWebView: false,
            error: nil,
            renderedWidth: renderWidth,
            widthBucket: job.widthBucket,
            isDark: job.isDark,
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

    private static let diagramConfigsJS: String = {
        MorphMermaidDocument.diagramTypesSupportingUseMaxWidth.map { key in
            if key == "flowchart" {
                return """
                flowchart: {
                  useMaxWidth: true,
                  htmlLabels: true,
                  curve: 'basis',
                  padding: 14
                }
                """
            }
            return "\(key): { useMaxWidth: true }"
        }.joined(separator: ",\n")
    }()

    private static let darkThemeVariablesJSON = #"""
    {
      "background": "#000000",
      "fontSize": "13px",
      "primaryColor": "#161616",
      "primaryTextColor": "#FAFAFA",
      "primaryBorderColor": "#3F3F3F",
      "secondaryColor": "#1F1F1F",
      "secondaryTextColor": "#FAFAFA",
      "secondaryBorderColor": "#3A3A3A",
      "tertiaryColor": "#0E0E0E",
      "tertiaryTextColor": "#E5E5E5",
      "tertiaryBorderColor": "#2E2E2E",
      "lineColor": "#8E8E8E",
      "textColor": "#FAFAFA",
      "mainBkg": "#161616",
      "nodeBorder": "#3F3F3F",
      "nodeTextColor": "#FAFAFA",
      "clusterBkg": "#0D0D0D",
      "clusterBorder": "#2E2E2E",
      "edgeLabelBackground": "#000000",
      "titleColor": "#FAFAFA",
      "actorBkg": "#161616",
      "actorBorder": "#3F3F3F",
      "actorTextColor": "#FAFAFA",
      "actorLineColor": "#525252",
      "signalColor": "#D4D4D4",
      "signalTextColor": "#FAFAFA",
      "labelBoxBkgColor": "#161616",
      "labelBoxBorderColor": "#3F3F3F",
      "labelTextColor": "#FAFAFA",
      "noteBkgColor": "#1C1C1C",
      "noteBorderColor": "#3F3F3F",
      "noteTextColor": "#E5E5E5",
      "pie1": "#FAFAFA",
      "pie2": "#BDBDBD",
      "pie3": "#8E8E8E",
      "pie4": "#666666",
      "pie5": "#474747",
      "pie6": "#D9D9D9",
      "pieStrokeColor": "#000000",
      "pieSectionTextColor": "#0A0A0A",
      "pieLegendTextColor": "#FAFAFA"
    }
    """#

    private static let lightThemeVariablesJSON = #"""
    {
      "background": "#FFFFFF",
      "fontSize": "13px",
      "primaryColor": "#F5F5F5",
      "primaryTextColor": "#161616",
      "primaryBorderColor": "#C7C7C7",
      "secondaryColor": "#ECECEC",
      "secondaryTextColor": "#161616",
      "secondaryBorderColor": "#BDBDBD",
      "tertiaryColor": "#FAFAFA",
      "tertiaryTextColor": "#262626",
      "tertiaryBorderColor": "#DCDCDC",
      "lineColor": "#5E5E5E",
      "textColor": "#161616",
      "mainBkg": "#F5F5F5",
      "nodeBorder": "#C7C7C7",
      "nodeTextColor": "#161616",
      "clusterBkg": "#FAFAFA",
      "clusterBorder": "#DCDCDC",
      "edgeLabelBackground": "#FFFFFF",
      "titleColor": "#161616",
      "actorBkg": "#F5F5F5",
      "actorBorder": "#C7C7C7",
      "actorTextColor": "#161616",
      "actorLineColor": "#A3A3A3",
      "signalColor": "#2E2E2E",
      "signalTextColor": "#161616",
      "labelBoxBkgColor": "#F5F5F5",
      "labelBoxBorderColor": "#C7C7C7",
      "labelTextColor": "#161616",
      "noteBkgColor": "#F0F0F0",
      "noteBorderColor": "#C7C7C7",
      "noteTextColor": "#262626",
      "pie1": "#161616",
      "pie2": "#4A4A4A",
      "pie3": "#737373",
      "pie4": "#9E9E9E",
      "pie5": "#C7C7C7",
      "pie6": "#333333",
      "pieStrokeColor": "#FFFFFF",
      "pieSectionTextColor": "#FFFFFF",
      "pieLegendTextColor": "#161616"
    }
    """#

    private static let shellHTML: String = """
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
      background: #FFFFFF;
      color: #161616;
      font-family: -apple-system, BlinkMacSystemFont, 'Apple SD Gothic Neo', sans-serif;
      -webkit-font-smoothing: antialiased;
    }
    #stage {
      box-sizing: border-box;
      width: 100%;
      min-height: 0;
      padding: 16px;
      display: flex;
      justify-content: center;
      align-items: flex-start;
    }
    #diagram {
      width: 100%;
      display: flex;
      justify-content: center;
    }
    #diagram svg {
      max-width: 100%;
      height: auto !important;
      display: block;
      font-family: -apple-system, BlinkMacSystemFont, 'Apple SD Gothic Neo', sans-serif;
    }
    .nodeLabel,
    .edgeLabel,
    .cluster-label {
      word-break: keep-all;
      overflow-wrap: break-word;
    }
    </style>
    </head>
    <body>
    <div id="stage"><div id="diagram"></div></div>
    <script>
    (function () {
      var stage = document.getElementById('stage');
      var container = document.getElementById('diagram');
      var darkVars = \(darkThemeVariablesJSON);
      var lightVars = \(lightThemeVariablesJSON);

      function cleanupTemp(renderId) {
        var stray = document.getElementById('d' + renderId);
        if (stray && stray.parentNode) {
          stray.parentNode.removeChild(stray);
        }
      }

      window.__morphRenderMermaidSnapshot = async function (source, isDark) {
        if (!window.mermaid || typeof window.mermaid.render !== 'function') {
          return { status: 'error', message: 'Mermaid runtime failed to initialize.' };
        }
        document.documentElement.setAttribute('data-theme', isDark ? 'dark' : 'light');
        var bg = isDark ? '#000000' : '#FFFFFF';
        var fg = isDark ? '#FAFAFA' : '#161616';
        document.documentElement.style.background = bg;
        document.body.style.background = bg;
        document.body.style.color = fg;
        container.innerHTML = '';

        var renderId = 'morph_mmd_' + Math.random().toString(36).slice(2, 10);
        try {
          window.mermaid.initialize({
            startOnLoad: false,
            securityLevel: 'strict',
            suppressErrorRendering: true,
            theme: 'base',
            darkMode: !!isDark,
            fontFamily: "-apple-system, BlinkMacSystemFont, 'Apple SD Gothic Neo', sans-serif",
            themeVariables: isDark ? darkVars : lightVars,
            \(diagramConfigsJS)
          });
          var result = await window.mermaid.render(renderId, source);
          cleanupTemp(renderId);
          if (!result || !result.svg || !result.svg.trim()) {
            return { status: 'error', message: 'Mermaid returned empty SVG output.' };
          }
          container.innerHTML = result.svg;
          var rect = stage.getBoundingClientRect();
          var h = Math.ceil(Math.max(rect.height, stage.scrollHeight));
          var overflowX = stage.scrollWidth > stage.clientWidth + 1;
          var hasLinks = !!container.querySelector('a[href], a[xlink\\\\:href]');
          return { status: 'ok', height: h, overflowX: overflowX, hasLinks: hasLinks };
        } catch (err) {
          cleanupTemp(renderId);
          container.innerHTML = '';
          var msg = (err && (err.message || err.str)) ? (err.message || err.str) : String(err || 'Mermaid rendering failed.');
          return { status: 'error', message: msg.trim() };
        }
      };
    })();
    </script>
    </body>
    </html>
    """
}

/// Renders a closed fenced `mermaid` Markdown block inline as a sandboxed monochrome SVG diagram,
/// with code/diagram toggle, copy, single-click / button full-window zoomable inspection, and error fallback.
struct MorphInlineMermaidCardView: View, Equatable {
    let source: String
    var cacheHighlight: Bool = true

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.displayScale) private var displayScale
    @Environment(\.openURL) private var openURL
    @State private var containerWidth: CGFloat = {
        #if os(macOS)
        return 704
        #else
        return 360
        #endif
    }()
    @State private var rawHeight: CGFloat = 180
    @State private var isLoading = true
    @State private var renderError: String?
    @State private var showCode = false
    @State private var wraps = false
    @State private var copied = false
    @State private var expandedItem: MorphMermaidLightboxItem?
    @State private var snapshotEntry: MorphMermaidSnapshotRenderer.SnapshotEntry?
    @State private var fallbackToLiveWebView = false
    @State private var loadedUserScript: WKUserScript?
    @State private var resourceMissing = false

    private static let minHeight: CGFloat = 96
    private static let maxHeight: CGFloat = 1200

    nonisolated static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.source.isByteEqual(to: rhs.source) && lhs.cacheHighlight == rhs.cacheHighlight
    }

    private var isDark: Bool { colorScheme == .dark }
    private var widthBucket: Int { MorphMermaidSnapshotRenderer.widthBucket(for: containerWidth) }
    private var scaleTenths: Int { MorphMermaidSnapshotRenderer.scaleTenths(for: displayScale) }

    private struct RenderTaskID: Equatable {
        let sourceKey: ByteExactKey
        let widthBucket: Int
        let isDark: Bool
        let scaleTenths: Int
        let showCode: Bool
        let fallbackToLiveWebView: Bool
    }

    private var renderTaskID: RenderTaskID {
        RenderTaskID(
            sourceKey: ByteExactKey(source),
            widthBucket: widthBucket,
            isDark: isDark,
            scaleTenths: scaleTenths,
            showCode: showCode,
            fallbackToLiveWebView: fallbackToLiveWebView
        )
    }

    private func resolvedSnapshot() -> MorphMermaidSnapshotRenderer.SnapshotEntry? {
        if let snapshotEntry,
           snapshotEntry.matches(
            source: source,
            widthBucket: widthBucket,
            isDark: isDark,
            scaleTenths: scaleTenths
           ) {
            return snapshotEntry
        }
        return MorphMermaidSnapshotRenderer.shared.cachedSnapshot(
            source: source,
            width: containerWidth,
            isDark: isDark,
            displayScale: displayScale
        )
    }

    private func effectiveError(snapshot: MorphMermaidSnapshotRenderer.SnapshotEntry?) -> String? {
        if resourceMissing || MorphMermaidSupport.isResourceMissing {
            return L("Mermaid renderer resource is missing from the app bundle.")
        }
        return renderError ?? snapshot?.error
    }

    private func openExpanded(error: String?) {
        guard error == nil else { return }
        expandedItem = MorphMermaidLightboxItem(source: source)
    }

    var body: some View {
        let snapshot = resolvedSnapshot()
        let error = effectiveError(snapshot: snapshot)
        let showingSource = showCode || error != nil
        let activeRawHeight = snapshot?.height ?? rawHeight
        let activeHeight = min(Self.maxHeight, max(Self.minHeight, activeRawHeight))

        VStack(alignment: .leading, spacing: 0) {
            headerBar(error: error, showingSource: showingSource)
            AnymorphDivider()
            contentBody(snapshot: snapshot, error: error, activeRawHeight: activeRawHeight, activeHeight: activeHeight)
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
            guard !showCode else { return }
            if !fallbackToLiveWebView {
                if let cached = MorphMermaidSnapshotRenderer.shared.cachedSnapshot(
                    source: source,
                    width: containerWidth,
                    isDark: isDark,
                    displayScale: displayScale
                ) {
                    snapshotEntry = cached
                    if abs(cached.height - rawHeight) > 2 {
                        rawHeight = cached.height
                    }
                    if cached.requiresLiveWebView {
                        if loadedUserScript == nil {
                            let script = await MorphMermaidSupport.loadUserScript()
                            guard !Task.isCancelled else { return }
                            loadedUserScript = script
                            resourceMissing = (script == nil)
                        }
                    }
                    return
                }
                let rendered = await MorphMermaidSnapshotRenderer.shared.render(
                    source: source,
                    width: containerWidth,
                    isDark: isDark,
                    displayScale: displayScale
                )
                guard !Task.isCancelled else { return }
                if let rendered {
                    snapshotEntry = rendered
                    if abs(rendered.height - rawHeight) > 2 {
                        rawHeight = rendered.height
                    }
                    if rendered.requiresLiveWebView {
                        let script = await MorphMermaidSupport.loadUserScript()
                        guard !Task.isCancelled else { return }
                        loadedUserScript = script
                        resourceMissing = (script == nil)
                    }
                    return
                }
                if MorphMermaidSupport.isResourceMissing {
                    resourceMissing = true
                    return
                }
                fallbackToLiveWebView = true
            }
            if loadedUserScript == nil {
                let script = await MorphMermaidSupport.loadUserScript()
                guard !Task.isCancelled else { return }
                loadedUserScript = script
                resourceMissing = (script == nil)
            }
        }
        .onChange(of: source) { _, _ in
            renderError = nil
            fallbackToLiveWebView = false
            snapshotEntry = nil
            isLoading = !showCode
        }
        .onChange(of: colorScheme) { _, _ in
            if effectiveError(snapshot: resolvedSnapshot()) == nil, !showCode {
                isLoading = true
            }
        }
        .morphMermaidPreview($expandedItem)
    }

    private func headerBar(error: String?, showingSource: Bool) -> some View {
        HStack(spacing: 12) {
            HStack(spacing: 6) {
                Image(systemName: "point.3.connected.trianglepath.dotted")
                    .font(.system(size: 10.5, weight: .medium))
                    .foregroundStyle(AnymorphColor.fgTertiary)
                Text("mermaid")
                    .anymorphText(.caption, weight: .emphasis, color: AnymorphColor.fgTertiary, monospaced: true)
            }
            Spacer()
            if error == nil {
                Button {
                    let next = !showCode
                    showCode = next
                    if !next {
                        isLoading = true
                    }
                } label: {
                    Text(showCode ? L("Diagram") : L("Code"))
                        .anymorphText(.caption, weight: .base, color: AnymorphColor.fgTertiary)
                        .padding(.horizontal, 4)
                        .padding(.vertical, 2)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.morphPlain)
            }
            if showingSource {
                Button {
                    wraps.toggle()
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: "text.word.spacing")
                            .font(.system(size: 10, weight: .medium))
                        Text(L("Wrap"))
                            .anymorphText(.caption, weight: wraps ? .emphasis : .base, holdingWidthAt: .emphasis, color: wraps ? AnymorphColor.fgPrimary : AnymorphColor.fgTertiary)
                    }
                    .foregroundStyle(wraps ? AnymorphColor.fgPrimary : AnymorphColor.fgTertiary)
                    .padding(.horizontal, 4)
                    .padding(.vertical, 2)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.morphPlain)
                .accessibilityAddTraits(wraps ? .isSelected : [])
                .help(wraps ? L("Disable Line Wrap") : L("Wrap Long Lines"))
            }
            Button {
                MorphClipboard.copy(source)
                copied = true
                Task {
                    try? await Task.sleep(for: .seconds(1.4))
                    copied = false
                }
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
            if error == nil {
                Button {
                    openExpanded(error: error)
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: "arrow.up.left.and.arrow.down.right")
                            .font(.system(size: 10, weight: .medium))
                        Text(L("Expand__v2"))
                            .anymorphText(.caption, weight: .base, color: AnymorphColor.fgTertiary)
                    }
                    .foregroundStyle(AnymorphColor.fgTertiary)
                    .padding(.horizontal, 4)
                    .padding(.vertical, 2)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.morphPlain)
                .help(L("View Full Screen"))
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 7)
        .background(AnymorphColor.bgGrouped)
    }

    @ViewBuilder
    private func contentBody(
        snapshot: MorphMermaidSnapshotRenderer.SnapshotEntry?,
        error: String?,
        activeRawHeight: CGFloat,
        activeHeight: CGFloat
    ) -> some View {
        let needsLiveWebView = fallbackToLiveWebView || (snapshot?.requiresLiveWebView == true)
        let userScript = loadedUserScript ?? MorphMermaidSupport.cachedUserScript

        if let error {
            VStack(alignment: .leading, spacing: 0) {
                HStack(alignment: .top, spacing: 8) {
                    Image(systemName: "exclamationmark.triangle")
                        .font(.system(size: 11.5, weight: .medium))
                        .foregroundStyle(AnymorphColor.fgSecondary)
                        .padding(.top, 2)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(L("Mermaid diagram failed to render"))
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
                    language: "mermaid",
                    text: source,
                    wraps: wraps,
                    cacheHighlight: cacheHighlight
                )
            }
        } else if showCode {
            MorphMarkdownCodeBody(
                language: "mermaid",
                text: source,
                wraps: wraps,
                cacheHighlight: cacheHighlight
            )
        } else if !needsLiveWebView, let snapshot, let image = snapshot.image {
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
            .frame(height: activeHeight)
            .background(AnymorphColor.bgBase)
            .contentShape(Rectangle())
            .morphPointerCursor(true)
            .onTapGesture {
                openExpanded(error: nil)
            }
        } else if needsLiveWebView, let userScript {
            let documentKey = MorphRenderedHTMLDocumentKey(
                source: source,
                isDark: isDark,
                variant: 0,
                reloadNonce: 0
            )
            ZStack {
                MorphRenderedHTMLRepresentable(
                    documentKey: documentKey,
                    buildDocument: {
                        MorphMermaidSupport.buildDocument(source: source, isDark: isDark, expanded: false)
                    },
                    isDark: isDark,
                    scrollEnabled: activeRawHeight > Self.maxHeight,
                    userScripts: [userScript],
                    onHeightChange: { next in
                        if abs(next - rawHeight) > 2 {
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
                            renderError = trimmed.isEmpty ? L("Mermaid diagram failed to render") : trimmed
                        default:
                            break
                        }
                    },
                    onAction: { action, _ in
                        if action == "expand", !showCode {
                            openExpanded(error: nil)
                        }
                    },
                    onExternalLink: { url in
                        openURL(url)
                    }
                )
                .opacity(isLoading ? 0 : 1)

                if isLoading {
                    HStack(spacing: 8) {
                        ProgressView()
                            .controlSize(.small)
                        Text(L("Rendering diagram.."))
                            .anymorphText(.caption, color: AnymorphColor.fgTertiary)
                    }
                }
            }
            .frame(maxWidth: .infinity)
            .frame(height: activeHeight)
            .background(AnymorphColor.bgBase)
        } else {
            ZStack {
                HStack(spacing: 8) {
                    ProgressView()
                        .controlSize(.small)
                    Text(L("Rendering diagram.."))
                        .anymorphText(.caption, color: AnymorphColor.fgTertiary)
                }
            }
            .frame(maxWidth: .infinity)
            .frame(height: activeHeight)
            .background(AnymorphColor.bgBase)
        }
    }
}

// MARK: - Full-Window Interactive Vector Viewer

#if os(macOS)
/// Full-window Mermaid viewer presented inside `morphDialogHost()` so diagrams scale across the entire
/// window and resize live with it, with Esc and zoom keyboard shortcuts.
struct MorphMermaidLightboxScreen: View {
    let item: MorphMermaidLightboxItem
    let close: () -> Void

    @Environment(\.colorScheme) private var colorScheme
    @State private var showCode = false
    @State private var viewerCommand: MorphMermaidDocument.ViewerCommand?
    @State private var viewerState = MorphMermaidDocument.ViewerState()
    @State private var appeared = false

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: AnymorphRadius.xxxl, style: .continuous)
        ZStack {
            AnymorphColor.scrim
                .ignoresSafeArea()
                .contentShape(Rectangle())
                .onTapGesture { close() }

            MorphMermaidExpandedContent(
                source: item.source,
                showCode: $showCode,
                viewerCommand: $viewerCommand,
                viewerState: $viewerState,
                close: close
            )
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(AnymorphColor.bgBase)
            .clipShape(shape)
            .overlay(shape.strokeBorder(AnymorphColor.strokeBase, lineWidth: 1))
            .shadow(color: colorScheme == .dark ? .clear : Color.black.opacity(0.16), radius: 32, x: 0, y: 12)
            .padding(.top, 38)
            .padding(.horizontal, 20)
            .padding(.bottom, 20)
            .scaleEffect(appeared ? 1 : 0.985)
            .opacity(appeared ? 1 : 0)
            .onTapGesture {}
        }
        .modifier(MorphOverlayKeys(
            onEscape: close,
            onReturn: nil,
            passesTyping: false,
            onKeyDown: handleKeyDown
        ))
        .onAppear {
            withAnimation(AnymorphMotion.base) { appeared = true }
        }
    }

    private func handleKeyDown(_ event: NSEvent) -> Bool {
        guard !showCode else { return false }
        let mods = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        guard mods.isSubset(of: [.command, .shift, .numericPad]) else { return false }
        let hasShift = mods.contains(.shift)
        switch event.keyCode {
        case 24, 69: // = / +
            viewerCommand = MorphMermaidDocument.ViewerCommand(action: .zoomIn)
            return true
        case 27, 78: // -
            guard !hasShift else { return false }
            viewerCommand = MorphMermaidDocument.ViewerCommand(action: .zoomOut)
            return true
        case 29, 82: // 0
            guard !hasShift else { return false }
            viewerCommand = MorphMermaidDocument.ViewerCommand(action: .fit)
            return true
        case 18, 83: // 1
            guard !hasShift else { return false }
            viewerCommand = MorphMermaidDocument.ViewerCommand(action: .actualSize)
            return true
        default:
            return false
        }
    }
}

/// Fallback sheet used only if a Mermaid card is opened outside a `morphDialogHost()` hierarchy.
struct MorphMermaidExpandedFallbackSheet: View {
    let item: MorphMermaidLightboxItem

    @Environment(\.dismiss) private var dismiss
    @State private var showCode = false
    @State private var viewerCommand: MorphMermaidDocument.ViewerCommand?
    @State private var viewerState = MorphMermaidDocument.ViewerState()

    var body: some View {
        MorphMermaidExpandedContent(
            source: item.source,
            showCode: $showCode,
            viewerCommand: $viewerCommand,
            viewerState: $viewerState,
            close: { dismiss() }
        )
        .frame(minWidth: 900, idealWidth: 1180, minHeight: 640, idealHeight: 820)
        .background(AnymorphColor.bgBase)
    }
}
#else
/// Full-screen interactive Mermaid viewer for iPhone and iPad.
struct MorphMermaidFullScreenSheet: View {
    let item: MorphMermaidLightboxItem

    @Environment(\.dismiss) private var dismiss
    @State private var showCode = false
    @State private var viewerCommand: MorphMermaidDocument.ViewerCommand?
    @State private var viewerState = MorphMermaidDocument.ViewerState()

    var body: some View {
        MorphMermaidExpandedContent(
            source: item.source,
            showCode: $showCode,
            viewerCommand: $viewerCommand,
            viewerState: $viewerState,
            close: { dismiss() }
        )
        .background(AnymorphColor.bgBase)
    }
}
#endif

private struct MorphMermaidExpandedContent: View {
    let source: String
    @Binding var showCode: Bool
    @Binding var viewerCommand: MorphMermaidDocument.ViewerCommand?
    @Binding var viewerState: MorphMermaidDocument.ViewerState
    let close: () -> Void

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.openURL) private var openURL
    @State private var isLoading = true
    @State private var renderError: String?
    @State private var wraps = false
    @State private var copied = false
    @State private var loadedUserScript: WKUserScript?
    @State private var resourceMissing = false

    private var isDark: Bool { colorScheme == .dark }

    private var effectiveError: String? {
        if resourceMissing || MorphMermaidSupport.isResourceMissing {
            return L("Mermaid renderer resource is missing from the app bundle.")
        }
        return renderError
    }

    var body: some View {
        VStack(spacing: 0) {
            headerBar
            AnymorphDivider()
            viewerBody
        }
        .background(AnymorphColor.bgBase)
        .task {
            if loadedUserScript == nil {
                let script = await MorphMermaidSupport.loadUserScript()
                guard !Task.isCancelled else { return }
                loadedUserScript = script
                resourceMissing = (script == nil)
            }
        }
        .onChange(of: colorScheme) { _, _ in
            if effectiveError == nil, !showCode {
                isLoading = true
            }
        }
    }

    private var headerBar: some View {
        HStack(spacing: 8) {
            HStack(spacing: 7) {
                Image(systemName: "point.3.connected.trianglepath.dotted")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(AnymorphColor.fgTertiary)
                Text("mermaid")
                    .anymorphText(.subhead, weight: .strong, color: AnymorphColor.fgPrimary, monospaced: true)
                    .lineLimit(1)
            }

            Spacer(minLength: 8)

            #if os(macOS)
            if !showCode, effectiveError == nil {
                zoomControls
                Rectangle()
                    .fill(AnymorphColor.strokeLight)
                    .frame(width: 1, height: 16)
                    .padding(.horizontal, 2)
            }
            #endif

            if effectiveError == nil {
                Button {
                    let next = !showCode
                    showCode = next
                    if !next {
                        isLoading = true
                        viewerState = MorphMermaidDocument.ViewerState()
                    }
                } label: {
                    Text(showCode ? L("Diagram") : L("Code"))
                }
                .anymorphButton(size: .md, appearance: .ghost)
            }

            if showCode || effectiveError != nil {
                Button {
                    wraps.toggle()
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: "text.word.spacing")
                            .font(.system(size: 11, weight: .medium))
                        Text(L("Wrap"))
                    }
                }
                .anymorphButton(size: .md, appearance: .ghost)
                .help(wraps ? L("Disable Line Wrap") : L("Wrap Long Lines"))
            }

            Button {
                MorphClipboard.copy(source)
                copied = true
                Task {
                    try? await Task.sleep(for: .seconds(1.4))
                    copied = false
                }
            } label: {
                HStack(spacing: 4) {
                    MorphLucideIcon(copied ? .check : .copy, size: 12)
                    Text(copied ? L("Copied") : L("Copy"))
                }
            }
            .anymorphButton(size: .md, appearance: .ghost)

            #if os(macOS)
            Button(L("Close")) { close() }
                .morphPill(.primary)
            #else
            Button(L("Done")) { close() }
                .morphPill(.primary)
            #endif
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
        .background(AnymorphColor.bgBase)
    }

    private var zoomControls: some View {
        HStack(spacing: 2) {
            Button {
                viewerCommand = MorphMermaidDocument.ViewerCommand(action: .zoomOut)
            } label: {
                Image(systemName: "minus.magnifyingglass")
            }
            .anymorphButton(size: .md, appearance: .ghost, iconOnly: true)
            .disabled(!viewerState.canZoomOut)
            .help(L("Zoom Out"))
            .accessibilityLabel(L("Zoom Out"))

            Button {
                viewerCommand = MorphMermaidDocument.ViewerCommand(action: .actualSize)
            } label: {
                Text(viewerState.percentageText)
                    .anymorphText(.footnote, weight: .emphasis, color: AnymorphColor.fgSecondary, tabular: true)
                    .frame(minWidth: 42)
            }
            .anymorphButton(size: .md, appearance: .ghost)
            .help(L("Actual Size"))
            .accessibilityLabel(L("Actual Size"))

            Button {
                viewerCommand = MorphMermaidDocument.ViewerCommand(action: .zoomIn)
            } label: {
                Image(systemName: "plus.magnifyingglass")
            }
            .anymorphButton(size: .md, appearance: .ghost, iconOnly: true)
            .disabled(!viewerState.canZoomIn)
            .help(L("Zoom In"))
            .accessibilityLabel(L("Zoom In"))

            Button {
                viewerCommand = MorphMermaidDocument.ViewerCommand(action: .fit)
            } label: {
                Text(L("Fit"))
                    .anymorphText(
                        .footnote,
                        weight: viewerState.isFit ? .emphasis : .base,
                        holdingWidthAt: .emphasis,
                        color: viewerState.isFit ? AnymorphColor.fgPrimary : AnymorphColor.fgSecondary
                    )
            }
            .anymorphButton(size: .md, appearance: .ghost)
            .help(L("Fit to Window"))
            .accessibilityLabel(L("Fit to Window"))
        }
        .fixedSize()
    }

    @ViewBuilder
    private var viewerBody: some View {
        if let error = effectiveError {
            ScrollView(.vertical) {
                VStack(alignment: .leading, spacing: 0) {
                    HStack(alignment: .top, spacing: 8) {
                        Image(systemName: "exclamationmark.triangle")
                            .font(.system(size: 12, weight: .medium))
                            .foregroundStyle(AnymorphColor.fgSecondary)
                            .padding(.top, 2)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(L("Mermaid diagram failed to render"))
                                .anymorphText(.callout, weight: .emphasis, color: AnymorphColor.fgPrimary)
                            if !error.isEmpty {
                                Text(error)
                                    .anymorphText(.caption, color: AnymorphColor.fgSecondary, monospaced: true)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                        }
                        .textSelection(.enabled)
                        Spacer(minLength: 0)
                    }
                    .padding(16)
                    .background(AnymorphColor.bgGrouped.opacity(0.6))

                    AnymorphDivider()

                    MorphMarkdownCodeBody(
                        language: "mermaid",
                        text: source,
                        wraps: wraps,
                        cacheHighlight: true
                    )
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(AnymorphColor.bgBase)
        } else if showCode {
            ScrollView(.vertical) {
                MorphMarkdownCodeBody(
                    language: "mermaid",
                    text: source,
                    wraps: wraps,
                    cacheHighlight: true
                )
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(AnymorphColor.bgBase)
        } else if let userScript = loadedUserScript ?? MorphMermaidSupport.cachedUserScript {
            let documentKey = MorphRenderedHTMLDocumentKey(
                source: source,
                isDark: isDark,
                variant: 1,
                reloadNonce: 0
            )
            ZStack(alignment: .bottom) {
                #if os(macOS)
                let webScrollEnabled = true
                #else
                let webScrollEnabled = false
                #endif

                MorphRenderedHTMLRepresentable(
                    documentKey: documentKey,
                    buildDocument: {
                        MorphMermaidSupport.buildDocument(source: source, isDark: isDark, expanded: true)
                    },
                    isDark: isDark,
                    scrollEnabled: webScrollEnabled,
                    userScripts: [userScript],
                    scriptCommand: viewerCommand.map { MorphWebViewScriptCommand(id: $0.id, script: $0.javascriptInvocation) },
                    interceptsMagnify: true,
                    onHeightChange: nil,
                    onStatus: { status, message in
                        switch status {
                        case "ok":
                            renderError = nil
                            isLoading = false
                        case "error":
                            isLoading = false
                            let trimmed = (message ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                            renderError = trimmed.isEmpty ? L("Mermaid diagram failed to render") : trimmed
                        default:
                            break
                        }
                    },
                    onAction: { action, body in
                        guard action == "zoomState" else { return }
                        if let scale = (body["scale"] as? NSNumber)?.doubleValue {
                            let isFit = (body["isFit"] as? Bool) ?? ((body["isFit"] as? NSNumber)?.boolValue ?? false)
                            let canZoomIn = (body["canZoomIn"] as? Bool) ?? ((body["canZoomIn"] as? NSNumber)?.boolValue ?? true)
                            let canZoomOut = (body["canZoomOut"] as? Bool) ?? ((body["canZoomOut"] as? NSNumber)?.boolValue ?? true)
                            viewerState = MorphMermaidDocument.ViewerState(
                                scale: scale,
                                isFit: isFit,
                                canZoomIn: canZoomIn,
                                canZoomOut: canZoomOut
                            )
                        }
                    },
                    onExternalLink: { url in
                        openURL(url)
                    }
                )
                .opacity(isLoading ? 0 : 1)
                .frame(maxWidth: .infinity, maxHeight: .infinity)

                if isLoading {
                    VStack {
                        Spacer()
                        HStack(spacing: 8) {
                            ProgressView()
                                .controlSize(.small)
                            Text(L("Rendering diagram.."))
                                .anymorphText(.caption, color: AnymorphColor.fgTertiary)
                        }
                        Spacer()
                    }
                }

                #if os(iOS)
                if !isLoading {
                    zoomControls
                        .padding(.horizontal, 10)
                        .padding(.vertical, 6)
                        .morphFloatingGlass(.capsule, in: Capsule())
                        .padding(.bottom, 16)
                }
                #endif
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(AnymorphColor.bgBase)
        } else {
            VStack {
                Spacer()
                HStack(spacing: 8) {
                    ProgressView()
                        .controlSize(.small)
                    Text(L("Rendering diagram.."))
                        .anymorphText(.caption, color: AnymorphColor.fgTertiary)
                }
                Spacer()
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(AnymorphColor.bgBase)
        }
    }
}
