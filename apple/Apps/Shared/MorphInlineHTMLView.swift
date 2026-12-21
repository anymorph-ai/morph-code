import SwiftUI
import MorphCore
import WebKit
#if os(macOS)
import AppKit
#else
import UIKit
#endif

// MARK: - Inline HTML / Chart / Diagram Card

/// Bounded cache of measured inline HTML card heights keyed by `(ByteExactKey(source), widthBucket, isDark)`
/// so reopening a thread or toggling appearance starts at the exact height without scroll jumps.
@MainActor
final class MorphInlineHTMLHeightCache {
    static let shared = MorphInlineHTMLHeightCache()

    private struct Key: Hashable {
        let sourceKey: ByteExactKey
        let widthBucket: Int
        let isDark: Bool
    }

    private var cache = MorphBoundedCache<Key, CGFloat>(maxEntries: 256)

    private static func bucket(for width: CGFloat) -> Int {
        guard width.isFinite, width > 0 else { return 704 }
        return max(200, min(1600, Int((width / 16).rounded()) * 16))
    }

    func height(for html: String, width: CGFloat, isDark: Bool) -> CGFloat? {
        let key = Key(sourceKey: ByteExactKey(html), widthBucket: Self.bucket(for: width), isDark: isDark)
        return cache.value(forKey: key)
    }

    func store(_ height: CGFloat, for html: String, width: CGFloat, isDark: Bool) {
        let key = Key(sourceKey: ByteExactKey(html), widthBucket: Self.bucket(for: width), isDark: isDark)
        cache.insert(height, forKey: key)
    }

    func trim(aggressive: Bool) {
        if aggressive {
            cache.removeAll()
        } else {
            cache.trim()
        }
    }
}

/// Lightweight cache/reload key for `MorphRenderedHTMLRepresentable` so HTML documents are assembled lazily
/// inside `MorphInlineHTMLCoordinator.loadIfNeeded` only when source, theme, variant, or reloadNonce changes.
struct MorphRenderedHTMLDocumentKey: Equatable, Hashable, Sendable {
    let sourceKey: ByteExactKey
    let isDark: Bool
    let variant: Int
    let reloadNonce: Int

    init(source: String, isDark: Bool, variant: Int = 0, reloadNonce: Int = 0) {
        self.sourceKey = ByteExactKey(source)
        self.isDark = isDark
        self.variant = variant
        self.reloadNonce = reloadNonce
    }

    init(sourceKey: ByteExactKey, isDark: Bool, variant: Int = 0, reloadNonce: Int = 0) {
        self.sourceKey = sourceKey
        self.isDark = isDark
        self.variant = variant
        self.reloadNonce = reloadNonce
    }
}

/// Sandboxed inline HTML renderer for charts, diagrams, mockups, and `html_preview` turn blocks.
/// Injects Anymorph monochrome `:root` CSS variables matching the active Light/Dark appearance,
/// disables navigation hijacking, measures content height cleanly (80–1200 pt), and offers a fullscreen/sheet toggle.
public struct MorphInlineHTMLCardView: View, Equatable {
    public let html: String
    public let title: String?
    public let requestedHeight: CGFloat?

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.openURL) private var openURL
    @State private var measuredHeight: CGFloat?
    @State private var containerWidth: CGFloat
    @State private var isExpanded = false
    @State private var reloadNonce = 0

    private static let minHeight: CGFloat = 80
    private static let maxHeight: CGFloat = 1200

    public nonisolated static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.html.isByteEqual(to: rhs.html)
            && lhs.title == rhs.title
            && lhs.requestedHeight == rhs.requestedHeight
    }

    public init(html: String, title: String? = nil, requestedHeight: CGFloat? = nil) {
        self.html = html
        self.title = title
        self.requestedHeight = requestedHeight
        _measuredHeight = State(initialValue: nil)
        #if os(macOS)
        _containerWidth = State(initialValue: 704)
        #else
        _containerWidth = State(initialValue: 360)
        #endif
    }

    private static func clampHeight(_ value: CGFloat) -> CGFloat {
        min(maxHeight, max(minHeight, value))
    }

    private var displayTitle: String {
        let trimmed = (title ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? L("Visual Preview") : trimmed
    }

    private var isDark: Bool { colorScheme == .dark }

    private var effectiveHeight: CGFloat {
        if let measuredHeight {
            return measuredHeight
        }
        if let cached = MorphInlineHTMLHeightCache.shared.height(for: html, width: containerWidth, isDark: isDark) {
            return cached
        }
        return requestedHeight.map { Self.clampHeight($0) } ?? 280
    }

    public var body: some View {
        let currentHeight = effectiveHeight
        VStack(alignment: .leading, spacing: 0) {
            headerBar
            AnymorphDivider()
            MorphRenderedHTMLWebView(
                html: html,
                isDark: isDark,
                scrollEnabled: false,
                reloadNonce: reloadNonce,
                onHeightChange: { next in
                    let clamped = Self.clampHeight(next)
                    MorphInlineHTMLHeightCache.shared.store(clamped, for: html, width: containerWidth, isDark: isDark)
                    if abs(clamped - currentHeight) > 2 {
                        measuredHeight = clamped
                    }
                },
                onExternalLink: { url in
                    openURL(url)
                }
            )
            .frame(maxWidth: .infinity)
            .frame(height: currentHeight)
            .background(AnymorphColor.bgBase)
        }
        .clipShape(RoundedRectangle(cornerRadius: AnymorphRadius.xxxl, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: AnymorphRadius.xxxl, style: .continuous)
                .strokeBorder(AnymorphColor.strokeBase, lineWidth: 1)
        )
        .onGeometryChange(for: CGFloat.self) { proxy in
            (proxy.size.width / 16).rounded() * 16
        } action: { quantizedWidth in
            if quantizedWidth > 0, abs(quantizedWidth - containerWidth) >= 16 {
                containerWidth = quantizedWidth
            }
        }
        .onChange(of: html) { _, _ in
            measuredHeight = nil
        }
        .onChange(of: colorScheme) { _, _ in
            measuredHeight = nil
        }
        .sheet(isPresented: $isExpanded) {
            MorphInlineHTMLExpandedSheet(
                html: html,
                title: displayTitle,
                isDark: isDark
            )
        }
    }

    private var headerBar: some View {
        HStack(spacing: 8) {
            Image(systemName: "rectangle.3.group")
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(AnymorphColor.fgTertiary)
            Text(displayTitle)
                .anymorphText(.caption, weight: .emphasis, color: AnymorphColor.fgSecondary)
                .lineLimit(1)
            Spacer(minLength: 4)
            Button {
                reloadNonce &+= 1
            } label: {
                Image(systemName: "arrow.clockwise")
                    .font(.system(size: 10.5, weight: .medium))
                    .foregroundStyle(AnymorphColor.fgTertiary)
            }
            .anymorphButton(size: .inline, appearance: .ghost, iconOnly: true)
            .help(L("Reload"))

            Button {
                isExpanded = true
            } label: {
                HStack(spacing: 4) {
                    Image(systemName: "arrow.up.left.and.arrow.down.right")
                        .font(.system(size: 10, weight: .medium))
                    Text(L("Expand__v2"))
                        .anymorphText(.caption, weight: .base, color: AnymorphColor.fgSecondary)
                }
                .foregroundStyle(AnymorphColor.fgSecondary)
            }
            .anymorphButton(size: .inline, appearance: .ghost)
            .help(L("View Full Screen"))
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 7)
        .background(AnymorphColor.bgGrouped)
    }
}

/// Expanded modal sheet for inspecting an inline HTML visualization at full size with scrolling enabled.
private struct MorphInlineHTMLExpandedSheet: View {
    let html: String
    let title: String
    let isDark: Bool
    @Environment(\.dismiss) private var dismiss
    @Environment(\.openURL) private var openURL
    @State private var reloadNonce = 0

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                Text(title)
                    .anymorphText(.subhead, weight: .strong, color: AnymorphColor.fgPrimary)
                    .lineLimit(1)
                Spacer(minLength: 8)
                Button {
                    reloadNonce &+= 1
                } label: {
                    Image(systemName: "arrow.clockwise")
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(AnymorphColor.fgSecondary)
                }
                .anymorphButton(size: .md, appearance: .ghost, iconOnly: true)
                .help(L("Reload"))

                Button(L("Close")) { dismiss() }
                    .morphPill(.primary)
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 12)
            .background(AnymorphColor.bgBase)

            AnymorphDivider()

            MorphRenderedHTMLWebView(
                html: html,
                isDark: isDark,
                scrollEnabled: true,
                reloadNonce: reloadNonce,
                onExternalLink: { url in
                    openURL(url)
                }
            )
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(AnymorphColor.bgBase)
        }
        #if os(macOS)
        .frame(minWidth: 720, idealWidth: 920, minHeight: 540, idealHeight: 700)
        #endif
        .background(AnymorphColor.bgBase)
    }
}

// MARK: - Sandboxed WKWebView Wrapper (macOS + iOS)

/// Reusable sandboxed `WKWebView` that renders HTML or SVG with Anymorph monochrome `:root` CSS variables,
/// disables navigation hijacking, and reports measured document height cleanly.
struct MorphRenderedHTMLWebView: View {
    let html: String
    let isDark: Bool
    var isSVG: Bool = false
    var scrollEnabled: Bool = true
    var reloadNonce: Int = 0
    var onHeightChange: ((CGFloat) -> Void)? = nil
    var onExternalLink: ((URL) -> Void)? = nil

    private var previewScripts: [WKUserScript] { [] }
    var body: some View {
        let documentKey = MorphRenderedHTMLDocumentKey(
            source: html,
            isDark: isDark,
            variant: isSVG ? 1 : 0,
            reloadNonce: reloadNonce
        )
        MorphRenderedHTMLRepresentable(
            documentKey: documentKey,
            buildDocument: { Self.buildDocument(html: html, isDark: isDark, isSVG: isSVG) },
            isDark: isDark,
            scrollEnabled: scrollEnabled,
            userScripts: previewScripts,
            onHeightChange: onHeightChange,
            onExternalLink: onExternalLink
        )
    }

    /// Injects Anymorph monochrome `:root` tokens and height measurement script into raw HTML or SVG.
    /// Authored full documents keep their own colors (light paper canvas) so inherited text never turns white
    /// on author-provided white pages in Dark appearance (MR-0001).
    static func buildDocument(html: String, isDark: Bool, isSVG: Bool) -> String {
        MorphInlineHTMLDocument.build(html: html, isDark: isDark, isSVG: isSVG)
    }
}

struct MorphWebViewScriptCommand: Equatable {
    let id: UUID
    let script: String
}

#if os(macOS)
final class MorphInlineWKWebView: WKWebView {
    var forwardsScrollWheel = false
    var horizontalScrollOnly = false
    var onMagnify: ((CGFloat, CGPoint) -> Void)?
    var onSmartMagnify: ((CGPoint) -> Void)?

    convenience init(frame: CGRect = .zero, configuration: WKWebViewConfiguration, forwardsScrollWheel: Bool) {
        self.init(frame: frame, configuration: configuration)
        self.forwardsScrollWheel = forwardsScrollWheel
    }

    override func scrollWheel(with event: NSEvent) {
        if forwardsScrollWheel {
            nextResponder?.scrollWheel(with: event)
            return
        }
        if horizontalScrollOnly {
            let dx = abs(event.scrollingDeltaX)
            let dy = abs(event.scrollingDeltaY)
            if dy >= dx || dx < 0.5 {
                nextResponder?.scrollWheel(with: event)
                return
            }
        }
        super.scrollWheel(with: event)
    }

    override func magnify(with event: NSEvent) {
        if let onMagnify {
            let pt = convert(event.locationInWindow, from: nil)
            let jsPoint = CGPoint(x: pt.x, y: isFlipped ? pt.y : bounds.height - pt.y)
            onMagnify(event.magnification, jsPoint)
            return
        }
        super.magnify(with: event)
    }

    override func smartMagnify(with event: NSEvent) {
        if let onSmartMagnify {
            let pt = convert(event.locationInWindow, from: nil)
            let jsPoint = CGPoint(x: pt.x, y: isFlipped ? pt.y : bounds.height - pt.y)
            onSmartMagnify(jsPoint)
            return
        }
        super.smartMagnify(with: event)
    }

    override func cursorUpdate(with event: NSEvent) {
        if MorphMacLiveScrollCoordinator.isAnyConversationLiveScrolling { return }
        guard morphIsTopmostHitTarget(for: event) else { return }
        super.cursorUpdate(with: event)
    }

    override func mouseMoved(with event: NSEvent) {
        if MorphMacLiveScrollCoordinator.isAnyConversationLiveScrolling { return }
        guard morphIsTopmostHitTarget(for: event) else { return }
        super.mouseMoved(with: event)
    }
}

struct MorphRenderedHTMLRepresentable: NSViewRepresentable {
    let documentKey: MorphRenderedHTMLDocumentKey
    let buildDocument: () -> String
    let isDark: Bool
    let scrollEnabled: Bool
    var horizontalScrollOnly: Bool = false
    var userScripts: [WKUserScript] = []
    var scriptCommand: MorphWebViewScriptCommand? = nil
    var interceptsMagnify: Bool = false
    let onHeightChange: ((CGFloat) -> Void)?
    var onStatus: ((String, String?) -> Void)? = nil
    var onAction: ((String, [String: Any]) -> Void)? = nil
    let onExternalLink: ((URL) -> Void)?

    func makeCoordinator() -> MorphInlineHTMLCoordinator {
        MorphInlineHTMLCoordinator(
            onHeightChange: onHeightChange,
            onStatus: onStatus,
            onAction: onAction,
            onExternalLink: onExternalLink
        )
    }

    func makeNSView(context: Context) -> WKWebView {
        let controller = WKUserContentController()
        for script in userScripts {
            controller.addUserScript(script)
        }
        let weakHandler = MorphInlineHTMLWeakHandler(target: context.coordinator)
        controller.add(weakHandler, name: "morphInlineHeight")
        controller.add(weakHandler, name: "morphInlineStatus")
        controller.add(weakHandler, name: "morphInlineAction")
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .nonPersistent()
        config.userContentController = controller
        let webView = MorphInlineWKWebView(frame: .zero, configuration: config, forwardsScrollWheel: !scrollEnabled)
        webView.horizontalScrollOnly = horizontalScrollOnly
        applyMagnifyHandlers(to: webView)
        webView.navigationDelegate = context.coordinator
        webView.setValue(false, forKey: "drawsBackground")
        context.coordinator.loadIfNeeded(webView: webView, key: documentKey, buildDocument: buildDocument)
        context.coordinator.runCommandIfNeeded(webView: webView, command: scriptCommand)
        return webView
    }

    func updateNSView(_ nsView: WKWebView, context: Context) {
        context.coordinator.onHeightChange = onHeightChange
        context.coordinator.onStatus = onStatus
        context.coordinator.onAction = onAction
        context.coordinator.onExternalLink = onExternalLink
        if let inlineWebView = nsView as? MorphInlineWKWebView {
            inlineWebView.forwardsScrollWheel = !scrollEnabled
            inlineWebView.horizontalScrollOnly = horizontalScrollOnly
            applyMagnifyHandlers(to: inlineWebView)
        }
        context.coordinator.loadIfNeeded(webView: nsView, key: documentKey, buildDocument: buildDocument)
        context.coordinator.runCommandIfNeeded(webView: nsView, command: scriptCommand)
    }

    private func applyMagnifyHandlers(to webView: MorphInlineWKWebView) {
        if interceptsMagnify {
            webView.onMagnify = { [weak webView] delta, point in
                webView?.evaluateJavaScript(
                    "window.__morphMermaid && window.__morphMermaid.magnify(\(delta), \(point.x), \(point.y));",
                    completionHandler: nil
                )
            }
            webView.onSmartMagnify = { [weak webView] point in
                webView?.evaluateJavaScript(
                    "window.__morphMermaid && window.__morphMermaid.smartMagnify(\(point.x), \(point.y));",
                    completionHandler: nil
                )
            }
        } else {
            webView.onMagnify = nil
            webView.onSmartMagnify = nil
        }
    }

    static func dismantleNSView(_ nsView: WKWebView, coordinator: MorphInlineHTMLCoordinator) {
        let controller = nsView.configuration.userContentController
        controller.removeScriptMessageHandler(forName: "morphInlineHeight")
        controller.removeScriptMessageHandler(forName: "morphInlineStatus")
        controller.removeScriptMessageHandler(forName: "morphInlineAction")
        nsView.navigationDelegate = nil
    }
}
#else
struct MorphRenderedHTMLRepresentable: UIViewRepresentable {
    let documentKey: MorphRenderedHTMLDocumentKey
    let buildDocument: () -> String
    let isDark: Bool
    let scrollEnabled: Bool
    var horizontalScrollOnly: Bool = false
    var userScripts: [WKUserScript] = []
    var scriptCommand: MorphWebViewScriptCommand? = nil
    var interceptsMagnify: Bool = false
    let onHeightChange: ((CGFloat) -> Void)?
    var onStatus: ((String, String?) -> Void)? = nil
    var onAction: ((String, [String: Any]) -> Void)? = nil
    let onExternalLink: ((URL) -> Void)?

    func makeCoordinator() -> MorphInlineHTMLCoordinator {
        MorphInlineHTMLCoordinator(
            onHeightChange: onHeightChange,
            onStatus: onStatus,
            onAction: onAction,
            onExternalLink: onExternalLink
        )
    }

    func makeUIView(context: Context) -> WKWebView {
        let controller = WKUserContentController()
        for script in userScripts {
            controller.addUserScript(script)
        }
        let weakHandler = MorphInlineHTMLWeakHandler(target: context.coordinator)
        controller.add(weakHandler, name: "morphInlineHeight")
        controller.add(weakHandler, name: "morphInlineStatus")
        controller.add(weakHandler, name: "morphInlineAction")
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .nonPersistent()
        config.userContentController = controller
        let webView = WKWebView(frame: .zero, configuration: config)
        webView.navigationDelegate = context.coordinator
        webView.isOpaque = false
        webView.backgroundColor = .clear
        webView.scrollView.backgroundColor = .clear
        webView.scrollView.isScrollEnabled = scrollEnabled
        webView.scrollView.bounces = scrollEnabled
        webView.scrollView.bouncesZoom = false
        if horizontalScrollOnly {
            webView.scrollView.alwaysBounceVertical = false
            webView.scrollView.showsVerticalScrollIndicator = false
        }
        context.coordinator.loadIfNeeded(webView: webView, key: documentKey, buildDocument: buildDocument)
        context.coordinator.runCommandIfNeeded(webView: webView, command: scriptCommand)
        return webView
    }

    func updateUIView(_ uiView: WKWebView, context: Context) {
        context.coordinator.onHeightChange = onHeightChange
        context.coordinator.onStatus = onStatus
        context.coordinator.onAction = onAction
        context.coordinator.onExternalLink = onExternalLink
        if uiView.scrollView.isScrollEnabled != scrollEnabled {
            uiView.scrollView.isScrollEnabled = scrollEnabled
        }
        if uiView.scrollView.bounces != scrollEnabled {
            uiView.scrollView.bounces = scrollEnabled
        }
        if horizontalScrollOnly {
            if uiView.scrollView.alwaysBounceVertical {
                uiView.scrollView.alwaysBounceVertical = false
            }
            if uiView.scrollView.showsVerticalScrollIndicator {
                uiView.scrollView.showsVerticalScrollIndicator = false
            }
        }
        context.coordinator.loadIfNeeded(webView: uiView, key: documentKey, buildDocument: buildDocument)
        context.coordinator.runCommandIfNeeded(webView: uiView, command: scriptCommand)
    }

    static func dismantleUIView(_ uiView: WKWebView, coordinator: MorphInlineHTMLCoordinator) {
        let controller = uiView.configuration.userContentController
        controller.removeScriptMessageHandler(forName: "morphInlineHeight")
        controller.removeScriptMessageHandler(forName: "morphInlineStatus")
        controller.removeScriptMessageHandler(forName: "morphInlineAction")
        uiView.navigationDelegate = nil
    }
}
#endif

@MainActor
final class MorphInlineHTMLCoordinator: NSObject, WKNavigationDelegate, WKScriptMessageHandler {
    var onHeightChange: ((CGFloat) -> Void)?
    var onStatus: ((String, String?) -> Void)?
    var onAction: ((String, [String: Any]) -> Void)?
    var onExternalLink: ((URL) -> Void)?
    private var lastDocumentKey: MorphRenderedHTMLDocumentKey?
    private var lastCommandId: UUID?

    init(
        onHeightChange: ((CGFloat) -> Void)?,
        onStatus: ((String, String?) -> Void)? = nil,
        onAction: ((String, [String: Any]) -> Void)? = nil,
        onExternalLink: ((URL) -> Void)?
    ) {
        self.onHeightChange = onHeightChange
        self.onStatus = onStatus
        self.onAction = onAction
        self.onExternalLink = onExternalLink
    }

    func loadIfNeeded(webView: WKWebView, key: MorphRenderedHTMLDocumentKey, buildDocument: () -> String) {
        guard lastDocumentKey != key else { return }
        lastDocumentKey = key
        webView.loadHTMLString(buildDocument(), baseURL: nil)
    }

    func runCommandIfNeeded(webView: WKWebView, command: MorphWebViewScriptCommand?) {
        guard let command, command.id != lastCommandId else { return }
        lastCommandId = command.id
        webView.evaluateJavaScript(command.script, completionHandler: nil)
    }

    func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
        guard let body = message.body as? [String: Any] else { return }
        switch message.name {
        case "morphInlineHeight":
            if let num = body["height"] as? NSNumber {
                onHeightChange?(CGFloat(num.doubleValue))
            }
        case "morphInlineStatus":
            if let status = body["status"] as? String {
                onStatus?(status, body["message"] as? String)
            }
        case "morphInlineAction":
            if let action = body["action"] as? String {
                onAction?(action, body)
            }
        default:
            break
        }
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: any Error) {
        reportNavigationError(error)
    }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: any Error) {
        reportNavigationError(error)
    }

    private func reportNavigationError(_ error: any Error) {
        let nsError = error as NSError
        guard !(nsError.domain == NSURLErrorDomain && nsError.code == NSURLErrorCancelled) else { return }
        onStatus?("error", nsError.localizedDescription)
    }

    func webView(
        _ webView: WKWebView,
        decidePolicyFor navigationAction: WKNavigationAction,
        decisionHandler: @escaping @MainActor @Sendable (WKNavigationActionPolicy) -> Void
    ) {
        if navigationAction.navigationType == .other,
           navigationAction.request.url?.absoluteString == "about:blank" {
            decisionHandler(.allow)
            return
        }
        if navigationAction.navigationType == .linkActivated,
           let url = navigationAction.request.url,
           let scheme = url.scheme?.lowercased(),
           scheme == "http" || scheme == "https" {
            onExternalLink?(url)
        }
        decisionHandler(.cancel)
    }
}

@MainActor
private final class MorphInlineHTMLWeakHandler: NSObject, WKScriptMessageHandler {
    weak var target: WKScriptMessageHandler?

    init(target: WKScriptMessageHandler) {
        self.target = target
    }

    func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
        target?.userContentController(userContentController, didReceive: message)
    }
}
