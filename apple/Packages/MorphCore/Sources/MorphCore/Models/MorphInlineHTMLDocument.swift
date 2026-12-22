import Foundation

/// Builds the sandboxed document that inline HTML / SVG visual cards load into `WKWebView`.
///
/// - Fragments (charts, diagrams, snippets) are wrapped in a themed shell that follows the active
///   Light/Dark appearance and exposes Anymorph monochrome `:root` tokens (`--background`, `--foreground`, ...).
/// - Full documents (`<!doctype>` / `<html>`, e.g. quotes, invoices, PDF-style pages) keep their authored styling:
///   the tokens are injected at the very start of `<head>` so author CSS cascades after them, base colors use
///   zero-specificity `:where()` selectors, and the canvas stays light (paper) unless the document itself
///   declares dark support. Forcing dark `html, body { color: #FAFAFA }` after the author CSS made inherited text
///   white on authored white pages (MR-0001).
public enum MorphInlineHTMLDocument {
    public enum Palette: String, Equatable, Sendable {
        case light
        case dark
    }

    /// Returns the complete HTML string to load for `html`.
    public static func build(html: String, isDark: Bool, isSVG: Bool) -> String {
        if isSVG {
            return svgDocument(svg: html, palette: isDark ? .dark : .light)
        }

        let trimmed = html.trimmingCharacters(in: .whitespacesAndNewlines)
        let scriptTag = "<script id=\"anymorph-height-observer\">\n\(heightMeasurementScript)\n</script>"

        guard isFullDocument(trimmed) else {
            let palette: Palette = isDark ? .dark : .light
            let injection = "<style id=\"anymorph-theme-tokens\">\n\(fragmentCSS(palette: palette))\n</style>"
            return """
            <!doctype html>
            <html data-theme="\(palette.rawValue)">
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

        let palette = fullDocumentPalette(html: trimmed, isDark: isDark)
        let injection = "<style id=\"anymorph-theme-tokens\">\n\(fullDocumentCSS(palette: palette))\n</style>"
        var doc = trimmed
        if let headOpenEnd = openingTagEnd(named: "head", in: doc) {
            doc.insert(contentsOf: "\n\(injection)\n", at: headOpenEnd)
        } else if let bodyOpen = openingTagStart(named: "body", in: doc) {
            doc.insert(contentsOf: "<head>\(injection)</head>\n", at: bodyOpen)
        } else if let htmlOpenEnd = openingTagEnd(named: "html", in: doc) {
            doc.insert(contentsOf: "\n<head>\(injection)</head>\n", at: htmlOpenEnd)
        } else {
            doc = injection + "\n" + doc
        }
        if let bodyClose = doc.range(of: "</body>", options: [.caseInsensitive, .backwards]) {
            doc.insert(contentsOf: "\n\(scriptTag)\n", at: bodyClose.lowerBound)
        } else {
            doc += "\n\(scriptTag)"
        }
        return doc
    }

    private static let darkSupportRegexes: [NSRegularExpression] = [
        #"prefers-color-scheme\s*:\s*dark"#,
        #"color-scheme\s*:\s*[^;"'}<>]*\bdark\b"#,
        #"<meta[^>]*name\s*=\s*["']?color-scheme["']?[^>]*content\s*=\s*["'][^"']*\bdark\b"#,
        #"<meta[^>]*content\s*=\s*["'][^"']*\bdark\b[^"']*["'][^>]*name\s*=\s*["']?color-scheme\b"#,
    ].compactMap { try? NSRegularExpression(pattern: $0, options: [.caseInsensitive]) }

    /// Zero-allocation ASCII case-insensitive scan for `"dark"` so huge HTML documents without dark-mode opt-ins
    /// skip regex compilation/matching entirely.
    private static func containsDarkKeywordASCII(_ html: String) -> Bool {
        let scan: (UnsafeBufferPointer<UInt8>) -> Bool = { buf in
            let n = buf.count
            guard n >= 4 else { return false }
            let limit = n - 3
            var i = 0
            while i < limit {
                if (buf[i] | 0x20) == 0x64,     // 'd'/'D'
                   (buf[i + 1] | 0x20) == 0x61, // 'a'/'A'
                   (buf[i + 2] | 0x20) == 0x72, // 'r'/'R'
                   (buf[i + 3] | 0x20) == 0x6B  // 'k'/'K'
                {
                    return true
                }
                i += 1
            }
            return false
        }
        if let result = html.utf8.withContiguousStorageIfAvailable(scan) {
            return result
        }
        return html.range(of: "dark", options: .caseInsensitive) != nil
    }

    /// True when the payload is an authored full HTML document rather than a fragment.
    public static func isFullDocument(_ html: String) -> Bool {
        html.range(of: "<!doctype", options: .caseInsensitive) != nil
            || openingTagStart(named: "html", in: html) != nil
    }

    /// Authored documents render on a light canvas (browser default) unless they opt into dark themselves.
    public static func fullDocumentPalette(html: String, isDark: Bool) -> Palette {
        guard isDark else { return .light }
        return declaresDarkSupport(html) ? .dark : .light
    }

    /// Detects `@media (prefers-color-scheme: dark)`, `color-scheme: ... dark`, or `<meta name="color-scheme" content="... dark">`.
    public static func declaresDarkSupport(_ html: String) -> Bool {
        guard containsDarkKeywordASCII(html) else { return false }
        let range = NSRange(html.startIndex..<html.endIndex, in: html)
        for regex in darkSupportRegexes {
            if regex.firstMatch(in: html, options: [], range: range) != nil {
                return true
            }
        }
        return false
    }

    // MARK: - CSS

    /// Anymorph monochrome `:root` tokens for the given palette.
    public static func tokensCSS(palette: Palette) -> String {
        switch palette {
        case .dark:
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
            """
        case .light:
            return """
            :root {
              color-scheme: light;
              --background: #FFFFFF;
              --foreground: #161616;
              --muted: #F2F2F2;
              --muted-foreground: rgba(22, 22, 22, 0.62);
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
            """
        }
    }

    /// Themed shell for fragments: the card owns the canvas, so base colors follow the app appearance.
    static func fragmentCSS(palette: Palette) -> String {
        """
        \(tokensCSS(palette: palette))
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

    /// Low-priority defaults for authored documents: injected first and zero-specificity so author CSS always wins.
    static func fullDocumentCSS(palette: Palette) -> String {
        """
        \(tokensCSS(palette: palette))
        :where(html) {
          background: var(--background);
          color: var(--foreground);
          font-family: var(--font-sans);
          -webkit-font-smoothing: antialiased;
        }
        html, body { height: auto !important; }
        """
    }

    private static func svgDocument(svg: String, palette: Palette) -> String {
        """
        <!doctype html>
        <html data-theme="\(palette.rawValue)">
        <head>
        <meta charset="utf-8">
        <meta name="viewport" content="width=device-width, initial-scale=1.0">
        <style>
        \(tokensCSS(palette: palette))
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
        \(svg)
        <script>\(heightMeasurementScript)</script>
        </body>
        </html>
        """
    }

    // MARK: - Tag lookup

    /// Start index of the first `<name` opening tag (followed by `>`, `/`, or whitespace so `<header` never matches `<head`).
    static func openingTagStart(named name: String, in doc: String) -> String.Index? {
        var searchStart = doc.startIndex
        while let range = doc.range(of: "<\(name)", options: .caseInsensitive, range: searchStart..<doc.endIndex) {
            guard range.upperBound < doc.endIndex else { return nil }
            let next = doc[range.upperBound]
            if next == ">" || next == "/" || next.isWhitespace {
                return range.lowerBound
            }
            searchStart = range.upperBound
        }
        return nil
    }

    /// Index just after the `>` closing the first `<name ...>` opening tag.
    static func openingTagEnd(named name: String, in doc: String) -> String.Index? {
        guard let start = openingTagStart(named: name, in: doc),
              let close = doc[start...].firstIndex(of: ">") else { return nil }
        return doc.index(after: close)
    }

    // MARK: - Height measurement

    public static let heightMeasurementScript = #"""
    (function () {
      var handler = window.webkit && window.webkit.messageHandlers && window.webkit.messageHandlers.morphInlineHeight;
      if (!handler) { return; }
      var last = 0;
      function report() {
        try {
          var body = document.body;
          if (!body) { return; }
          var rectH = 0;
          if (body.getBoundingClientRect) {
            var rect = body.getBoundingClientRect();
            var marginBottom = parseFloat(window.getComputedStyle(body).marginBottom) || 0;
            rectH = rect.bottom + (window.scrollY || 0) + marginBottom;
          }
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
