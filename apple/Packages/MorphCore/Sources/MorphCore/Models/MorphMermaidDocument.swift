import Foundation

/// Builds sandboxed offline HTML documents for Mermaid diagrams and defines the shared zoom/fit math
/// used by both inline cards and the full-window interactive vector viewer.
public enum MorphMermaidDocument {
    public static let minScale: Double = 0.25
    public static let maxScale: Double = 6.0
    public static let fitMaxScale: Double = 2.5
    public static let stepFactor: Double = 1.25
    public static let viewportPadding: Double = 36.0

    /// Mermaid v12 diagram configuration keys that accept `useMaxWidth`.
    public static let diagramTypesSupportingUseMaxWidth: [String] = [
        "flowchart",
        "sequence",
        "gantt",
        "journey",
        "timeline",
        "class",
        "state",
        "er",
        "pie",
        "quadrantChart",
        "xyChart",
        "requirement",
        "architecture",
        "mindmap",
        "kanban",
        "gitGraph",
        "c4",
        "sankey",
        "block",
        "packet",
        "radar",
        "treemap",
    ]

    public struct ViewerCommand: Equatable, Sendable {
        public enum Action: String, Equatable, Sendable {
            case zoomIn
            case zoomOut
            case fit
            case actualSize
        }

        public let id: UUID
        public let action: Action

        public init(id: UUID = UUID(), action: Action) {
            self.id = id
            self.action = action
        }

        public var javascriptInvocation: String {
            "window.__morphMermaid && window.__morphMermaid.command('\(action.rawValue)');"
        }
    }

    public struct ViewerState: Equatable, Sendable {
        public var scale: Double
        public var isFit: Bool
        public var canZoomIn: Bool
        public var canZoomOut: Bool

        public init(
            scale: Double = 1.0,
            isFit: Bool = true,
            canZoomIn: Bool = true,
            canZoomOut: Bool = true
        ) {
            self.scale = scale
            self.isFit = isFit
            self.canZoomIn = canZoomIn
            self.canZoomOut = canZoomOut
        }

        public var percentageText: String {
            "\(MorphMermaidDocument.zoomPercentage(for: scale))%"
        }
    }

    /// Clamps an arbitrary scale into `[minScale, maxScale]`.
    public static func clampScale(_ scale: Double) -> Double {
        guard scale.isFinite else { return 1.0 }
        return min(maxScale, max(minScale, scale))
    }

    /// Computes the scale that fits a diagram inside a viewport with symmetric padding,
    /// capped at `maxScale` (defaults to `fitMaxScale` so tiny diagrams stay readable without bloating).
    public static func computeFitScale(
        contentWidth: Double,
        contentHeight: Double,
        viewportWidth: Double,
        viewportHeight: Double,
        padding: Double = viewportPadding,
        maxScale cap: Double = fitMaxScale
    ) -> Double {
        guard contentWidth.isFinite, contentHeight.isFinite,
              viewportWidth.isFinite, viewportHeight.isFinite,
              contentWidth > 0, contentHeight > 0,
              viewportWidth > 0, viewportHeight > 0 else {
            return 1.0
        }
        let availW = max(1.0, viewportWidth - padding * 2.0)
        let availH = max(1.0, viewportHeight - padding * 2.0)
        let raw = min(availW / contentWidth, availH / contentHeight)
        let upperBound = min(maxScale, max(minScale, cap))
        return min(upperBound, max(minScale, raw))
    }

    public static func steppedZoomIn(from scale: Double) -> Double {
        clampScale(clampScale(scale) * stepFactor)
    }

    public static func steppedZoomOut(from scale: Double) -> Double {
        clampScale(clampScale(scale) / stepFactor)
    }

    public static func zoomPercentage(for scale: Double) -> Int {
        Int((clampScale(scale) * 100.0).rounded())
    }

    /// Builds the complete sandboxed HTML document for inline or expanded Mermaid rendering.
    public static func build(source: String, isDark: Bool, expanded: Bool) -> String {
        let encodedSourceArray = MorphMarkdownLayout.encodeJavaScriptStringLiteralArray(source)
        let background = isDark ? "#000000" : "#FFFFFF"
        let foreground = isDark ? "#FAFAFA" : "#161616"
        let themeVariablesJSON = isDark ? darkThemeVariablesJSON : lightThemeVariablesJSON
        let diagramConfigs = buildDiagramConfigsJS(useMaxWidth: !expanded)

        if expanded {
            return buildExpandedDocument(
                encodedSourceArray: encodedSourceArray,
                isDark: isDark,
                background: background,
                foreground: foreground,
                themeVariablesJSON: themeVariablesJSON,
                diagramConfigs: diagramConfigs
            )
        }
        return buildInlineDocument(
            encodedSourceArray: encodedSourceArray,
            isDark: isDark,
            background: background,
            foreground: foreground,
            themeVariablesJSON: themeVariablesJSON,
            diagramConfigs: diagramConfigs
        )
    }

    private static func buildDiagramConfigsJS(useMaxWidth: Bool) -> String {
        let flag = useMaxWidth ? "true" : "false"
        return diagramTypesSupportingUseMaxWidth.map { key in
            if key == "flowchart" {
                return """
                flowchart: {
                  useMaxWidth: \(flag),
                  htmlLabels: true,
                  curve: 'basis',
                  padding: 14
                }
                """
            }
            return "\(key): { useMaxWidth: \(flag) }"
        }.joined(separator: ",\n")
    }

    private static func buildInlineDocument(
        encodedSourceArray: String,
        isDark: Bool,
        background: String,
        foreground: String,
        themeVariablesJSON: String,
        diagramConfigs: String
    ) -> String {
        """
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
          background: \(background);
          color: \(foreground);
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
          cursor: zoom-in;
        }
        #stage a, #stage a * {
          cursor: pointer;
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
          var handlers = window.webkit && window.webkit.messageHandlers;
          var heightHandler = handlers && handlers.morphInlineHeight;
          var statusHandler = handlers && handlers.morphInlineStatus;
          var actionHandler = handlers && handlers.morphInlineAction;
          var stage = document.getElementById('stage');
          var container = document.getElementById('diagram');
          var source = \(encodedSourceArray)[0];
          var lastHeight = 0;
          var downPoint = null;

          function postStatus(status, message) {
            if (!statusHandler) { return; }
            try {
              statusHandler.postMessage(message ? { status: status, message: String(message) } : { status: status });
            } catch (e) {}
          }

          function postAction(payload) {
            if (!actionHandler) { return; }
            try {
              actionHandler.postMessage(payload);
            } catch (e) {}
          }

          function reportHeight() {
            if (!heightHandler || !stage) { return; }
            try {
              var rect = stage.getBoundingClientRect();
              var h = Math.ceil(Math.max(rect.height, stage.scrollHeight));
              if (h > 0 && Math.abs(h - lastHeight) > 1) {
                lastHeight = h;
                heightHandler.postMessage({ height: h });
              }
            } catch (e) {}
          }

          function cleanupTemp(renderId) {
            var stray = document.getElementById('d' + renderId);
            if (stray && stray.parentNode) {
              stray.parentNode.removeChild(stray);
            }
          }

          stage.addEventListener('pointerdown', function (e) {
            if (e.button !== 0 && e.pointerType === 'mouse') { downPoint = null; return; }
            downPoint = { x: e.clientX, y: e.clientY, pointerId: e.pointerId };
          });

          stage.addEventListener('pointercancel', function () {
            downPoint = null;
          });

          stage.addEventListener('pointerup', function (e) {
            if (!downPoint || downPoint.pointerId !== e.pointerId) { return; }
            var dx = e.clientX - downPoint.x;
            var dy = e.clientY - downPoint.y;
            downPoint = null;
            if (Math.hypot(dx, dy) >= 6) { return; }
            if (e.target && e.target.closest && e.target.closest('a')) { return; }
            var sel = window.getSelection ? String(window.getSelection()).trim() : '';
            if (sel.length > 0) { return; }
            if (!container.querySelector('svg')) { return; }
            postAction({ action: 'expand' });
          });

          async function renderDiagram() {
            if (!window.mermaid || typeof window.mermaid.render !== 'function') {
              postStatus('error', 'Mermaid runtime failed to initialize.');
              return;
            }
            var renderId = 'morph_mmd_' + Math.random().toString(36).slice(2, 10);
            try {
              window.mermaid.initialize({
                startOnLoad: false,
                securityLevel: 'strict',
                suppressErrorRendering: true,
                theme: 'base',
                darkMode: \(isDark ? "true" : "false"),
                fontFamily: "-apple-system, BlinkMacSystemFont, 'Apple SD Gothic Neo', sans-serif",
                themeVariables: \(themeVariablesJSON),
                \(diagramConfigs)
              });
              var result = await window.mermaid.render(renderId, source);
              cleanupTemp(renderId);
              if (!result || !result.svg || !result.svg.trim()) {
                postStatus('error', 'Mermaid returned empty SVG output.');
                return;
              }
              container.innerHTML = result.svg;
              reportHeight();
              postStatus('ok');
              requestAnimationFrame(reportHeight);
              setTimeout(reportHeight, 60);
              setTimeout(reportHeight, 220);
              if (window.ResizeObserver) {
                new ResizeObserver(reportHeight).observe(stage);
              }
            } catch (err) {
              cleanupTemp(renderId);
              container.innerHTML = '';
              var msg = (err && (err.message || err.str)) ? (err.message || err.str) : String(err || 'Mermaid rendering failed.');
              postStatus('error', msg.trim());
            }
          }

          if (document.readyState === 'loading') {
            document.addEventListener('DOMContentLoaded', renderDiagram);
          } else {
            renderDiagram();
          }
        })();
        </script>
        </body>
        </html>
        """
    }

    private static func buildExpandedDocument(
        encodedSourceArray: String,
        isDark: Bool,
        background: String,
        foreground: String,
        themeVariablesJSON: String,
        diagramConfigs: String
    ) -> String {
        """
        <!doctype html>
        <html data-theme="\(isDark ? "dark" : "light")">
        <head>
        <meta charset="utf-8">
        <meta name="viewport" content="width=device-width, initial-scale=1.0, maximum-scale=1.0, user-scalable=no">
        <meta http-equiv="Content-Security-Policy" content="default-src 'none'; script-src 'unsafe-inline'; style-src 'unsafe-inline'; img-src data:; font-src data:;">
        <style>
        html, body {
          width: 100%;
          height: 100%;
          margin: 0;
          padding: 0;
          overflow: hidden;
          background: \(background);
          color: \(foreground);
          font-family: -apple-system, BlinkMacSystemFont, 'Apple SD Gothic Neo', sans-serif;
          -webkit-font-smoothing: antialiased;
          touch-action: none;
          user-select: none;
          -webkit-user-select: none;
        }
        #viewport {
          position: fixed;
          inset: 0;
          overflow: hidden;
          cursor: grab;
          touch-action: none;
        }
        #viewport.dragging {
          cursor: grabbing;
        }
        #stage {
          position: absolute;
          left: 0;
          top: 0;
          transform-origin: 0 0;
          will-change: transform;
        }
        #diagram {
          display: inline-block;
        }
        #diagram svg {
          max-width: none !important;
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
        <div id="viewport"><div id="stage"><div id="diagram"></div></div></div>
        <script>
        (function () {
          var MIN_SCALE = \(minScale);
          var MAX_SCALE = \(maxScale);
          var FIT_MAX_SCALE = \(fitMaxScale);
          var STEP_FACTOR = \(stepFactor);
          var PADDING = \(viewportPadding);

          var handlers = window.webkit && window.webkit.messageHandlers;
          var statusHandler = handlers && handlers.morphInlineStatus;
          var actionHandler = handlers && handlers.morphInlineAction;
          var viewport = document.getElementById('viewport');
          var stage = document.getElementById('stage');
          var container = document.getElementById('diagram');
          var source = \(encodedSourceArray)[0];

          var svgEl = null;
          var naturalW = 0;
          var naturalH = 0;
          var scale = 1;
          var committedScale = 1;
          var tx = 0;
          var ty = 0;
          var isFit = true;
          var commitTimer = null;
          var lastReportedKey = '';

          var activePointers = new Map();
          var dragState = null;
          var pinchState = null;
          var lastTapTime = 0;
          var lastTapX = 0;
          var lastTapY = 0;

          function postStatus(status, message) {
            if (!statusHandler) { return; }
            try {
              statusHandler.postMessage(message ? { status: status, message: String(message) } : { status: status });
            } catch (e) {}
          }

          function postZoomState() {
            if (!actionHandler) { return; }
            var pct = Math.round(scale * 100);
            var canIn = scale < MAX_SCALE - 0.001;
            var canOut = scale > MIN_SCALE + 0.001;
            var key = pct + '|' + (isFit ? 1 : 0) + '|' + (canIn ? 1 : 0) + '|' + (canOut ? 1 : 0);
            if (key === lastReportedKey) { return; }
            lastReportedKey = key;
            try {
              actionHandler.postMessage({
                action: 'zoomState',
                scale: scale,
                isFit: isFit,
                canZoomIn: canIn,
                canZoomOut: canOut
              });
            } catch (e) {}
          }

          function clamp(v, lo, hi) {
            return Math.min(hi, Math.max(lo, v));
          }

          function viewportSize() {
            var rect = viewport.getBoundingClientRect();
            return {
              w: Math.max(1, window.innerWidth || rect.width || 1),
              h: Math.max(1, window.innerHeight || rect.height || 1)
            };
          }

          function computeFitScale() {
            if (naturalW <= 0 || naturalH <= 0) { return 1; }
            var vp = viewportSize();
            var availW = Math.max(1, vp.w - PADDING * 2);
            var availH = Math.max(1, vp.h - PADDING * 2);
            var raw = Math.min(availW / naturalW, availH / naturalH);
            return clamp(raw, MIN_SCALE, FIT_MAX_SCALE);
          }

          function clampPan() {
            if (naturalW <= 0 || naturalH <= 0) { return; }
            var vp = viewportSize();
            var sw = naturalW * scale;
            var sh = naturalH * scale;
            var marginX = Math.min(80, Math.max(24, sw * 0.45));
            var marginY = Math.min(80, Math.max(24, sh * 0.45));
            tx = clamp(tx, marginX - sw, vp.w - marginX);
            ty = clamp(ty, marginY - sh, vp.h - marginY);
          }

          function applyTransform() {
            if (!stage) { return; }
            var ratio = committedScale > 0 ? (scale / committedScale) : 1;
            if (Math.abs(ratio - 1) > 0.0005) {
              stage.style.transform = 'translate3d(' + tx + 'px,' + ty + 'px,0) scale(' + ratio + ')';
            } else {
              stage.style.transform = 'translate3d(' + tx + 'px,' + ty + 'px,0)';
            }
          }

          function commitVectorScale() {
            if (commitTimer) {
              clearTimeout(commitTimer);
              commitTimer = null;
            }
            if (!svgEl || naturalW <= 0 || naturalH <= 0) { return; }
            committedScale = scale;
            var w = naturalW * committedScale;
            var h = naturalH * committedScale;
            svgEl.setAttribute('width', String(w));
            svgEl.setAttribute('height', String(h));
            svgEl.style.width = w + 'px';
            svgEl.style.height = h + 'px';
            svgEl.style.maxWidth = 'none';
            applyTransform();
          }

          function scheduleCommit(immediate) {
            if (immediate) {
              commitVectorScale();
              return;
            }
            if (commitTimer) { clearTimeout(commitTimer); }
            commitTimer = setTimeout(commitVectorScale, 90);
          }

          function centerAtScale(nextScale, fitFlag, immediate) {
            var vp = viewportSize();
            scale = clamp(nextScale, MIN_SCALE, MAX_SCALE);
            isFit = !!fitFlag;
            tx = (vp.w - naturalW * scale) / 2;
            ty = (vp.h - naturalH * scale) / 2;
            applyTransform();
            scheduleCommit(immediate);
            postZoomState();
          }

          function fitToViewport(immediate) {
            if (!svgEl) { return; }
            centerAtScale(computeFitScale(), true, immediate !== false);
          }

          function zoomAt(nextScale, anchorX, anchorY, immediate) {
            if (!svgEl) { return; }
            var clamped = clamp(nextScale, MIN_SCALE, MAX_SCALE);
            if (Math.abs(clamped - scale) < 0.0005) {
              postZoomState();
              return;
            }
            var contentX = (anchorX - tx) / scale;
            var contentY = (anchorY - ty) / scale;
            scale = clamped;
            tx = anchorX - contentX * scale;
            ty = anchorY - contentY * scale;
            isFit = false;
            clampPan();
            applyTransform();
            scheduleCommit(immediate);
            postZoomState();
          }

          function toggleSmartZoom(anchorX, anchorY) {
            if (!svgEl) { return; }
            var fitS = computeFitScale();
            if (isFit || Math.abs(scale - fitS) <= 0.04) {
              var target = fitS < 0.95 ? 1.0 : Math.min(MAX_SCALE, fitS * 1.8);
              if (Math.abs(target - scale) < 0.05) {
                target = Math.min(MAX_SCALE, scale * 1.8);
              }
              zoomAt(target, anchorX, anchorY, true);
            } else {
              fitToViewport(true);
            }
          }

          function normalizeSVG(svg) {
            svg.style.removeProperty('max-width');
            svg.removeAttribute('max-width');
            var vb = svg.viewBox && svg.viewBox.baseVal;
            var w = 0;
            var h = 0;
            if (vb && vb.width > 0 && vb.height > 0) {
              w = vb.width;
              h = vb.height;
            } else {
              try {
                var bbox = svg.getBBox();
                if (bbox && bbox.width > 0 && bbox.height > 0) {
                  w = bbox.width;
                  h = bbox.height;
                  svg.setAttribute('viewBox', bbox.x + ' ' + bbox.y + ' ' + bbox.width + ' ' + bbox.height);
                }
              } catch (e) {}
            }
            if (w <= 0 || h <= 0) {
              var rect = svg.getBoundingClientRect();
              w = rect.width || 600;
              h = rect.height || 400;
              svg.setAttribute('viewBox', '0 0 ' + w + ' ' + h);
            }
            naturalW = w;
            naturalH = h;
            svgEl = svg;
          }

          window.__morphMermaid = {
            command: function (cmd) {
              if (!svgEl) { return; }
              var vp = viewportSize();
              var cx = vp.w / 2;
              var cy = vp.h / 2;
              if (cmd === 'zoomIn') {
                zoomAt(scale * STEP_FACTOR, cx, cy, true);
              } else if (cmd === 'zoomOut') {
                zoomAt(scale / STEP_FACTOR, cx, cy, true);
              } else if (cmd === 'fit') {
                fitToViewport(true);
              } else if (cmd === 'actualSize') {
                centerAtScale(1.0, false, true);
              }
            },
            magnify: function (delta, x, y) {
              if (!svgEl || !isFinite(delta)) { return; }
              var vp = viewportSize();
              var ax = isFinite(x) ? x : vp.w / 2;
              var ay = isFinite(y) ? y : vp.h / 2;
              zoomAt(scale * Math.exp(delta), ax, ay, false);
            },
            smartMagnify: function (x, y) {
              if (!svgEl) { return; }
              var vp = viewportSize();
              var ax = isFinite(x) ? x : vp.w / 2;
              var ay = isFinite(y) ? y : vp.h / 2;
              toggleSmartZoom(ax, ay);
            }
          };

          viewport.addEventListener('wheel', function (e) {
            if (!svgEl) { return; }
            e.preventDefault();
            if (e.ctrlKey || e.metaKey) {
              var factor = Math.exp(-e.deltaY * 0.01);
              zoomAt(scale * factor, e.clientX, e.clientY, false);
            } else {
              tx -= e.deltaX;
              ty -= e.deltaY;
              isFit = false;
              clampPan();
              applyTransform();
              postZoomState();
            }
          }, { passive: false });

          viewport.addEventListener('gesturestart', function (e) { e.preventDefault(); }, { passive: false });
          viewport.addEventListener('gesturechange', function (e) { e.preventDefault(); }, { passive: false });
          viewport.addEventListener('gestureend', function (e) { e.preventDefault(); }, { passive: false });

          viewport.addEventListener('pointerdown', function (e) {
            if (!svgEl) { return; }
            if (e.button !== 0 && e.pointerType === 'mouse') { return; }
            if (e.target && e.target.closest && e.target.closest('a')) { return; }
            try { viewport.setPointerCapture(e.pointerId); } catch (err) {}
            activePointers.set(e.pointerId, { x: e.clientX, y: e.clientY });
            if (activePointers.size === 1) {
              pinchState = null;
              dragState = { startX: e.clientX, startY: e.clientY, origTx: tx, origTy: ty, moved: false };
              viewport.classList.add('dragging');
            } else if (activePointers.size === 2) {
              dragState = null;
              viewport.classList.remove('dragging');
              var pts = Array.from(activePointers.values());
              var dist = Math.hypot(pts[1].x - pts[0].x, pts[1].y - pts[0].y);
              pinchState = {
                dist: Math.max(1, dist),
                midX: (pts[0].x + pts[1].x) / 2,
                midY: (pts[0].y + pts[1].y) / 2
              };
            }
          });

          viewport.addEventListener('pointermove', function (e) {
            if (!activePointers.has(e.pointerId)) { return; }
            activePointers.set(e.pointerId, { x: e.clientX, y: e.clientY });
            if (activePointers.size === 1 && dragState) {
              var dx = e.clientX - dragState.startX;
              var dy = e.clientY - dragState.startY;
              if (!dragState.moved && Math.hypot(dx, dy) >= 3) {
                dragState.moved = true;
              }
              if (dragState.moved) {
                tx = dragState.origTx + dx;
                ty = dragState.origTy + dy;
                isFit = false;
                clampPan();
                applyTransform();
                postZoomState();
              }
            } else if (activePointers.size === 2 && pinchState) {
              var pts = Array.from(activePointers.values());
              var dist = Math.max(1, Math.hypot(pts[1].x - pts[0].x, pts[1].y - pts[0].y));
              var midX = (pts[0].x + pts[1].x) / 2;
              var midY = (pts[0].y + pts[1].y) / 2;
              tx += midX - pinchState.midX;
              ty += midY - pinchState.midY;
              zoomAt(scale * (dist / pinchState.dist), midX, midY, false);
              pinchState = { dist: dist, midX: midX, midY: midY };
            }
          });

          function endPointer(e) {
            var wasSingleTap = dragState && !dragState.moved && activePointers.size === 1 && e.pointerType === 'touch';
            activePointers.delete(e.pointerId);
            if (activePointers.size < 2) {
              pinchState = null;
            }
            if (activePointers.size === 1) {
              var remaining = Array.from(activePointers.values())[0];
              dragState = { startX: remaining.x, startY: remaining.y, origTx: tx, origTy: ty, moved: false };
            } else {
              dragState = null;
              viewport.classList.remove('dragging');
            }
            if (wasSingleTap) {
              var now = Date.now();
              if (now - lastTapTime < 300 && Math.hypot(e.clientX - lastTapX, e.clientY - lastTapY) < 32) {
                lastTapTime = 0;
                toggleSmartZoom(e.clientX, e.clientY);
              } else {
                lastTapTime = now;
                lastTapX = e.clientX;
                lastTapY = e.clientY;
              }
            }
          }

          viewport.addEventListener('pointerup', endPointer);
          viewport.addEventListener('pointercancel', endPointer);

          viewport.addEventListener('dblclick', function (e) {
            if (!svgEl) { return; }
            e.preventDefault();
            toggleSmartZoom(e.clientX, e.clientY);
          });

          function cleanupTemp(renderId) {
            var stray = document.getElementById('d' + renderId);
            if (stray && stray.parentNode) {
              stray.parentNode.removeChild(stray);
            }
          }

          async function renderDiagram() {
            if (!window.mermaid || typeof window.mermaid.render !== 'function') {
              postStatus('error', 'Mermaid runtime failed to initialize.');
              return;
            }
            var renderId = 'morph_mmd_' + Math.random().toString(36).slice(2, 10);
            try {
              window.mermaid.initialize({
                startOnLoad: false,
                securityLevel: 'strict',
                suppressErrorRendering: true,
                theme: 'base',
                darkMode: \(isDark ? "true" : "false"),
                fontFamily: "-apple-system, BlinkMacSystemFont, 'Apple SD Gothic Neo', sans-serif",
                themeVariables: \(themeVariablesJSON),
                \(diagramConfigs)
              });
              var result = await window.mermaid.render(renderId, source);
              cleanupTemp(renderId);
              if (!result || !result.svg || !result.svg.trim()) {
                postStatus('error', 'Mermaid returned empty SVG output.');
                return;
              }
              container.innerHTML = result.svg;
              var svg = container.querySelector('svg');
              if (!svg) {
                postStatus('error', 'Mermaid returned invalid SVG output.');
                return;
              }
              normalizeSVG(svg);
              fitToViewport(true);
              postStatus('ok');
              requestAnimationFrame(function () { fitToViewport(true); });
              if (window.ResizeObserver) {
                new ResizeObserver(function () {
                  if (!svgEl) { return; }
                  if (isFit) {
                    fitToViewport(true);
                  } else {
                    clampPan();
                    applyTransform();
                  }
                }).observe(viewport);
              }
            } catch (err) {
              cleanupTemp(renderId);
              container.innerHTML = '';
              var msg = (err && (err.message || err.str)) ? (err.message || err.str) : String(err || 'Mermaid rendering failed.');
              postStatus('error', msg.trim());
            }
          }

          if (document.readyState === 'loading') {
            document.addEventListener('DOMContentLoaded', renderDiagram);
          } else {
            renderDiagram();
          }
        })();
        </script>
        </body>
        </html>
        """
    }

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
}
