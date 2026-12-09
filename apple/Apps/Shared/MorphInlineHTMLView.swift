import SwiftUI
import MorphCore
import WebKit
#if os(macOS)
import AppKit
#else
import UIKit
#endif

// MARK: - Inline HTML / Chart / Diagram Card

/// Sandboxed inline HTML renderer for charts, diagrams, mockups, and `html_preview` turn blocks.
/// Injects Anymorph monochrome `:root` CSS variables matching the active Light/Dark appearance,
/// disables navigation hijacking, measures content height cleanly (80–1200 pt), and offers a fullscreen/sheet toggle.
public struct MorphInlineHTMLCardView: View {
    public let html: String
    public let title: String?
    public let requestedHeight: CGFloat?

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.openURL) private var openURL
    @State private var measuredHeight: CGFloat
    @State private var isExpanded = false
    @State private var reloadNonce = 0

    private static let minHeight: CGFloat = 80
    private static let maxHeight: CGFloat = 1200

    public init(html: String, title: String? = nil, requestedHeight: CGFloat? = nil) {
        self.html = html
        self.title = title
        self.requestedHeight = requestedHeight
        let initial = requestedHeight.map { Self.clampHeight($0) } ?? 280
        _measuredHeight = State(initialValue: initial)
    }

    private static func clampHeight(_ value: CGFloat) -> CGFloat {
        min(maxHeight, max(minHeight, value))
    }

    private var displayTitle: String {
        let trimmed = (title ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? L("Visual Preview") : trimmed
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            headerBar
            AnymorphDivider()
            MorphRenderedHTMLWebView(
                html: html,
                isDark: colorScheme == .dark,
                scrollEnabled: false,
                reloadNonce: reloadNonce,
                onHeightChange: { next in
                    let clamped = Self.clampHeight(next)
                    if abs(clamped - measuredHeight) > 2 {
                        measuredHeight = clamped
                    }
                },
                onExternalLink: { url in
                    openURL(url)
                }
            )
            .frame(maxWidth: .infinity)
            .frame(height: measuredHeight)
            .background(AnymorphColor.bgBase)
        }
        .clipShape(RoundedRectangle(cornerRadius: AnymorphRadius.xxxl, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: AnymorphRadius.xxxl, style: .continuous)
                .strokeBorder(AnymorphColor.strokeBase, lineWidth: 1)
        )
        .sheet(isPresented: $isExpanded) {
            MorphInlineHTMLExpandedSheet(
                html: html,
                title: displayTitle,
                isDark: colorScheme == .dark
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

    var body: some View {
        MorphRenderedHTMLRepresentable(
            document: Self.buildDocument(html: html, isDark: isDark, isSVG: isSVG),
            isDark: isDark,
            scrollEnabled: scrollEnabled,
            reloadNonce: reloadNonce,
            onHeightChange: onHeightChange,
            onExternalLink: onExternalLink
        )
    }

    /// Injects Anymorph monochrome `:root` tokens and height measurement script into raw HTML or SVG.
    static func buildDocument(html: String, isDark: Bool, isSVG: Bool) -> String {
        let tokensCSS = anmorphThemeCSS(isDark: isDark)
        let heightScript = heightMeasurementScript

        if isSVG {
            return """
            <!doctype html>
            <html data-theme="\(isDark ? "dark" : "light")">
            <head>
            <meta charset="utf-8">
            <meta name="viewport" content="width=device-width, initial-scale=1.0">
            <style>
            \(tokensCSS)
            html, body {
              margin: 0;
              padding: 16px;
              min-height: 100%;
              box-sizing: border-box;
              background: var(--background);
              color: var(--foreground);
              display: flex;
              align-items: center;
              justify-content: center;
            }
            svg {
              max-width: 100%;
              height: auto;
              display: block;
            }
            </style>
            </head>
            <body>
            \(html)
            <script>\(heightScript)</script>
            </body>
            </html>
            """
        }

        let trimmed = html.trimmingCharacters(in: .whitespacesAndNewlines)
        let lower = trimmed.lowercased()
        let injection = "<style id=\"anymorph-theme-tokens\">\n\(tokensCSS)\n</style>"
        let scriptTag = "<script id=\"anymorph-height-observer\">\n\(heightScript)\n</script>"

        if lower.contains("<html") || lower.contains("<!doctype") {
            var doc = trimmed
            if let headClose = doc.range(of: "</head>", options: .caseInsensitive) {
                doc.insert(contentsOf: "\n\(injection)\n", at: headClose.lowerBound)
            } else if let headOpen = doc.range(of: "<head>", options: .caseInsensitive) {
                doc.insert(contentsOf: "\n\(injection)\n", at: headOpen.upperBound)
            } else if let bodyOpen = doc.range(of: "<body", options: .caseInsensitive) {
                doc.insert(contentsOf: "<head>\(injection)</head>\n", at: bodyOpen.lowerBound)
            } else {
                doc = injection + "\n" + doc
            }
            if let bodyClose = doc.range(of: "</body>", options: .caseInsensitive) {
                doc.insert(contentsOf: "\n\(scriptTag)\n", at: bodyClose.lowerBound)
            } else {
                doc += "\n\(scriptTag)"
            }
            return doc
        }

        return """
        <!doctype html>
        <html data-theme="\(isDark ? "dark" : "light")">
        <head>
        <meta charset="utf-8">
        <meta name="viewport" content="width=device-width, initial-scale=1.0">
        \(injection)
        </head>
        <body>
        \(trimmed)
        \(scriptTag)
        </body>
        </html>
        """
    }

    private static func anmorphThemeCSS(isDark: Bool) -> String {
        if isDark {
            return """
            :root {
              color-scheme: dark;
              --background: #000000;
              --foreground: #FAFAFA;
              --muted: #161616;
              --muted-foreground: rgba(250, 250, 250, 0.56);
              --card: #0F0F0F;
              --card-foreground: #FAFAFA;
              --popover: #161616;
              --popover-foreground: #FAFAFA;
              --secondary: #262626;
              --secondary-foreground: #FAFAFA;
              --border: rgba(164, 164, 164, 0.15);
              --ring: rgba(250, 250, 250, 0.72);
              --primary: #FAFAFA;
              --primary-foreground: #161616;
              --accent: #1C1C1C;
              --accent-foreground: #FAFAFA;
              --chart-1: #FAFAFA;
              --chart-2: #BDBDBD;
              --chart-3: #8E8E8E;
              --chart-4: #666666;
              --chart-5: #474747;
              --chart-6: #D9D9D9;
              --radius: 10px;
              --font-sans: -apple-system, BlinkMacSystemFont, 'Apple SD Gothic Neo', sans-serif;
              --font-mono: ui-monospace, 'SF Mono', Menlo, monospace;
            }
            html, body {
              margin: 0;
              padding: 12px;
              height: auto !important;
              background: var(--background);
              color: var(--foreground);
              font-family: var(--font-sans);
              font-size: 14px;
              line-height: 1.5;
              -webkit-font-smoothing: antialiased;
              box-sizing: border-box;
            }
            *, *::before, *::after { box-sizing: inherit; }
            """
        } else {
            return """
            :root {
              color-scheme: light;
              --background: #FFFFFF;
              --foreground: #161616;
              --muted: #F2F2F2;
              --muted-foreground: rgba(22, 22, 22, 0.56);
              --card: #FFFFFF;
              --card-foreground: #161616;
              --popover: #FFFFFF;
              --popover-foreground: #161616;
              --secondary: #E7E7E7;
              --secondary-foreground: #161616;
              --border: rgba(164, 164, 164, 0.20);
              --ring: rgba(22, 22, 22, 0.72);
              --primary: #161616;
              --primary-foreground: #FAFAFA;
              --accent: #EDEDED;
              --accent-foreground: #161616;
              --chart-1: #161616;
              --chart-2: #4A4A4A;
              --chart-3: #737373;
              --chart-4: #9E9E9E;
              --chart-5: #C7C7C7;
              --chart-6: #333333;
              --radius: 10px;
              --font-sans: -apple-system, BlinkMacSystemFont, 'Apple SD Gothic Neo', sans-serif;
              --font-mono: ui-monospace, 'SF Mono', Menlo, monospace;
            }
            html, body {
              margin: 0;
              padding: 12px;
              height: auto !important;
              background: var(--background);
              color: var(--foreground);
              font-family: var(--font-sans);
              font-size: 14px;
              line-height: 1.5;
              -webkit-font-smoothing: antialiased;
              box-sizing: border-box;
            }
            *, *::before, *::after { box-sizing: inherit; }
            """
        }
    }

    private static let heightMeasurementScript = #"""
    (function () {
      var handler = window.webkit && window.webkit.messageHandlers && window.webkit.messageHandlers.morphInlineHeight;
      if (!handler) { return; }
      var last = 0;
      function report() {
        try {
          var body = document.body;
          if (!body) { return; }
          var rectH = body.getBoundingClientRect ? body.getBoundingClientRect().height : 0;
          var h = Math.ceil(Math.max(rectH, body.scrollHeight, body.offsetHeight));
          if (h > 0 && Math.abs(h - last) > 1) {
            last = h;
            handler.postMessage({ height: h });
          }
        } catch (e) {}
      }
      window.addEventListener('load', report);
      setTimeout(report, 60);
      setTimeout(report, 260);
      if (window.ResizeObserver && document.body) {
        new ResizeObserver(report).observe(document.body);
      }
    })();
    """#
}

#if os(macOS)
private struct MorphRenderedHTMLRepresentable: NSViewRepresentable {
    let document: String
    let isDark: Bool
    let scrollEnabled: Bool
    let reloadNonce: Int
    let onHeightChange: ((CGFloat) -> Void)?
    let onExternalLink: ((URL) -> Void)?

    func makeCoordinator() -> MorphInlineHTMLCoordinator {
        MorphInlineHTMLCoordinator(onHeightChange: onHeightChange, onExternalLink: onExternalLink)
    }

    func makeNSView(context: Context) -> WKWebView {
        let controller = WKUserContentController()
        controller.add(MorphInlineHTMLWeakHandler(target: context.coordinator), name: "morphInlineHeight")
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .nonPersistent()
        config.userContentController = controller
        let webView = WKWebView(frame: .zero, configuration: config)
        webView.navigationDelegate = context.coordinator
        webView.setValue(false, forKey: "drawsBackground")
        context.coordinator.loadIfNeeded(webView: webView, document: document, reloadNonce: reloadNonce)
        return webView
    }

    func updateNSView(_ nsView: WKWebView, context: Context) {
        context.coordinator.onHeightChange = onHeightChange
        context.coordinator.onExternalLink = onExternalLink
        context.coordinator.loadIfNeeded(webView: nsView, document: document, reloadNonce: reloadNonce)
    }

    static func dismantleNSView(_ nsView: WKWebView, coordinator: MorphInlineHTMLCoordinator) {
        nsView.configuration.userContentController.removeScriptMessageHandler(forName: "morphInlineHeight")
        nsView.navigationDelegate = nil
    }
}
#else
private struct MorphRenderedHTMLRepresentable: UIViewRepresentable {
    let document: String
    let isDark: Bool
    let scrollEnabled: Bool
    let reloadNonce: Int
    let onHeightChange: ((CGFloat) -> Void)?
    let onExternalLink: ((URL) -> Void)?

    func makeCoordinator() -> MorphInlineHTMLCoordinator {
        MorphInlineHTMLCoordinator(onHeightChange: onHeightChange, onExternalLink: onExternalLink)
    }

    func makeUIView(context: Context) -> WKWebView {
        let controller = WKUserContentController()
        controller.add(MorphInlineHTMLWeakHandler(target: context.coordinator), name: "morphInlineHeight")
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .nonPersistent()
        config.userContentController = controller
        let webView = WKWebView(frame: .zero, configuration: config)
        webView.navigationDelegate = context.coordinator
        webView.isOpaque = false
        webView.backgroundColor = .clear
        webView.scrollView.backgroundColor = .clear
        webView.scrollView.isScrollEnabled = scrollEnabled
        context.coordinator.loadIfNeeded(webView: webView, document: document, reloadNonce: reloadNonce)
        return webView
    }

    func updateUIView(_ uiView: WKWebView, context: Context) {
        context.coordinator.onHeightChange = onHeightChange
        context.coordinator.onExternalLink = onExternalLink
        uiView.scrollView.isScrollEnabled = scrollEnabled
        context.coordinator.loadIfNeeded(webView: uiView, document: document, reloadNonce: reloadNonce)
    }

    static func dismantleUIView(_ uiView: WKWebView, coordinator: MorphInlineHTMLCoordinator) {
        uiView.configuration.userContentController.removeScriptMessageHandler(forName: "morphInlineHeight")
        uiView.navigationDelegate = nil
    }
}
#endif

@MainActor
private final class MorphInlineHTMLCoordinator: NSObject, WKNavigationDelegate, WKScriptMessageHandler {
    var onHeightChange: ((CGFloat) -> Void)?
    var onExternalLink: ((URL) -> Void)?
    private var lastKey: String?

    init(onHeightChange: ((CGFloat) -> Void)?, onExternalLink: ((URL) -> Void)?) {
        self.onHeightChange = onHeightChange
        self.onExternalLink = onExternalLink
    }

    func loadIfNeeded(webView: WKWebView, document: String, reloadNonce: Int) {
        let key = "\(reloadNonce):\(document.hashValue):\(document.utf8.count)"
        guard lastKey != key else { return }
        lastKey = key
        webView.loadHTMLString(document, baseURL: nil)
    }

    func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
        guard let body = message.body as? [String: Any],
              let num = body["height"] as? NSNumber else { return }
        onHeightChange?(CGFloat(num.doubleValue))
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
