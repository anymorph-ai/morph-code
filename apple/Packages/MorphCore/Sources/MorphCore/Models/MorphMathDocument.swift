import Foundation

/// Builds sandboxed offline HTML documents for block LaTeX equations rendered with bundled KaTeX.
public enum MorphMathDocument {
    /// Builds the complete sandboxed HTML document for a display-mode LaTeX equation.
    /// Expects `katex.min.js` and `window.__morphKatexCSS` to be injected via `WKUserScript`.
    public static func build(source: String, isDark: Bool, fontSize: Double) -> String {
        let encodedSourceArray = MorphMarkdownLayout.encodeJavaScriptStringLiteralArray(source)
        let foreground = isDark ? "#FAFAFA" : "#161616"
        let scrollbarThumb = isDark ? "rgba(250, 250, 250, 0.24)" : "rgba(22, 22, 22, 0.20)"
        let clampedFontSize = fontSize.isFinite ? min(24.0, max(11.0, fontSize)) : 14.0
        let formattedFontSize = String(format: "%.2f", clampedFontSize)

        return """
        <!doctype html>
        <html data-theme="\(isDark ? "dark" : "light")">
        <head>
        <meta charset="utf-8">
        <meta name="viewport" content="width=device-width, initial-scale=1.0">
        <meta http-equiv="Content-Security-Policy" content="default-src 'none'; script-src 'unsafe-inline'; style-src 'unsafe-inline'; img-src data:; font-src data:;">
        <style>
        html, body {
          margin: 0;
          padding: 0;
          background: transparent;
          color: \(foreground);
          font-size: \(formattedFontSize)px;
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
          -webkit-overflow-scrolling: touch;
          display: flex;
          align-items: center;
        }
        #stage::-webkit-scrollbar {
          height: 5px;
        }
        #stage::-webkit-scrollbar-track {
          background: transparent;
        }
        #stage::-webkit-scrollbar-thumb {
          background: \(scrollbarThumb);
          border-radius: 3px;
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
          var handlers = window.webkit && window.webkit.messageHandlers;
          var heightHandler = handlers && handlers.morphInlineHeight;
          var statusHandler = handlers && handlers.morphInlineStatus;
          var actionHandler = handlers && handlers.morphInlineAction;
          var stage = document.getElementById('stage');
          var container = document.getElementById('math');
          var source = \(encodedSourceArray)[0];
          var lastHeight = 0;
          var lastOverflow = null;

          function injectStylesheet() {
            if (document.getElementById('morph-katex-css')) { return; }
            if (typeof window.__morphKatexCSS !== 'string' || !window.__morphKatexCSS.length) { return; }
            var style = document.createElement('style');
            style.id = 'morph-katex-css';
            style.textContent = window.__morphKatexCSS;
            document.head.appendChild(style);
          }

          function postStatus(status, message) {
            if (!statusHandler) { return; }
            try {
              statusHandler.postMessage(message ? { status: status, message: String(message) } : { status: status });
            } catch (e) {}
          }

          function reportMetrics() {
            if (!stage) { return; }
            try {
              var rect = stage.getBoundingClientRect();
              var h = Math.ceil(Math.max(rect.height, stage.scrollHeight));
              if (heightHandler && h > 0 && Math.abs(h - lastHeight) > 1) {
                lastHeight = h;
                heightHandler.postMessage({ height: h });
              }
              var overflowX = stage.scrollWidth > stage.clientWidth + 1;
              if (actionHandler && overflowX !== lastOverflow) {
                lastOverflow = overflowX;
                actionHandler.postMessage({ action: 'overflow', overflowX: overflowX });
              }
            } catch (e) {}
          }

          function renderMath() {
            injectStylesheet();
            if (!window.katex || typeof window.katex.render !== 'function') {
              postStatus('error', 'KaTeX runtime failed to initialize.');
              return;
            }
            try {
              window.katex.render(source, container, {
                displayMode: true,
                throwOnError: true,
                strict: 'ignore',
                trust: false,
                output: 'htmlAndMathml'
              });
              reportMetrics();
              postStatus('ok');
              requestAnimationFrame(reportMetrics);
              setTimeout(reportMetrics, 60);
              if (document.fonts && document.fonts.ready) {
                document.fonts.ready.then(function () {
                  reportMetrics();
                  requestAnimationFrame(reportMetrics);
                });
              }
              if (window.ResizeObserver) {
                new ResizeObserver(reportMetrics).observe(stage);
              }
            } catch (err) {
              container.innerHTML = '';
              var msg = (err && err.message) ? err.message : String(err || 'Math rendering failed.');
              postStatus('error', msg.trim());
            }
          }

          if (document.readyState === 'loading') {
            document.addEventListener('DOMContentLoaded', renderMath);
          } else {
            renderMath();
          }
        })();
        </script>
        </body>
        </html>
        """
    }
}
