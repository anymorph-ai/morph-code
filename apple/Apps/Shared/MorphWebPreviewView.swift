import SwiftUI
import WebKit
import MorphCore
#if os(macOS)
import AppKit
#else
import UIKit
#endif

/// The page width the preview lays out at.
enum MorphPreviewViewport: String, CaseIterable, Identifiable, Hashable {
    #if os(iOS)
    case fit
    #endif
    case desktop
    case tablet
    case mobile

    var id: String { rawValue }

    var title: String {
        switch self {
        #if os(iOS)
        case .fit: return L("Fit")
        #endif
        case .desktop: return L("Desktop")
        case .tablet: return L("Tablet")
        case .mobile: return L("Mobile")
        }
    }

    /// The fixed page width in points, or nil to fill the pane.
    var width: CGFloat? {
        switch self {
        #if os(iOS)
        case .fit: return nil
        case .desktop: return 1280
        #else
        case .desktop: return nil
        #endif
        case .tablet: return 768
        case .mobile: return 390
        }
    }
}

/// Appearance override for the preview web view (system, light, or dark).
enum MorphPreviewAppearance: String, CaseIterable, Identifiable, Hashable {
    case system
    case light
    case dark

    var id: String { rawValue }

    var next: Self {
        switch self {
        case .system: return .light
        case .light: return .dark
        case .dark: return .system
        }
    }

    var title: String {
        switch self {
        case .system: return L("System")
        case .light: return L("Light")
        case .dark: return L("Dark")
        }
    }

    var icon: String {
        switch self {
        case .system: return "circle.lefthalf.filled"
        case .light: return "sun.max"
        case .dark: return "moon"
        }
    }
}

// MARK: - Model

/// Navigation state of the preview's web view and the commands the toolbar sends to it.
@MainActor
@Observable
final class MorphWebPreviewModel {
    private(set) var canGoBack = false
    private(set) var canGoForward = false
    private(set) var isLoading = false
    private(set) var currentURL = ""
    private(set) var pageTitle = ""
    private(set) var loadError: String?
    var isPickerActive = false
    /// Bumped by ⌘L so the address bar takes the focus.
    var addressFocusRequest = 0
    /// Whether the address bar has the focus, so the browser's keys (⌘R, ⌘L, ⇧⌘C) apply while typing an address.
    @ObservationIgnored var isAddressFocused = false
    /// Whether a field on the page has the focus, where ⌘← and ⌘→ move the caret instead of going back and forward.
    @ObservationIgnored var isEditingText = false

    /// The address last asked for, so a saved address that comes back unchanged does not load the page twice.
    @ObservationIgnored private(set) var requestedURL = ""
    @ObservationIgnored private weak var webView: WKWebView?
    @ObservationIgnored private var pendingURL: URL?
    @ObservationIgnored private var observations: [NSKeyValueObservation] = []

    private func request(_ url: URL) -> URLRequest {
        URLRequest(url: url)
    }

    static let mobileUserAgent =
        "Mozilla/5.0 (iPhone; CPU iPhone OS 18_0 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/18.0 Mobile/15E148 Safari/604.1"

    func attach(_ webView: WKWebView) {
        self.webView = webView
        observations = [
            webView.observe(\.canGoBack, options: [.initial, .new]) { [weak self] view, _ in
                MainActor.assumeIsolated { self?.syncNavigation(from: view) }
            },
            webView.observe(\.canGoForward, options: [.new]) { [weak self] view, _ in
                MainActor.assumeIsolated { self?.syncNavigation(from: view) }
            },
            webView.observe(\.isLoading, options: [.new]) { [weak self] view, _ in
                MainActor.assumeIsolated { self?.syncNavigation(from: view) }
            },
            webView.observe(\.url, options: [.new]) { [weak self] view, _ in
                MainActor.assumeIsolated { self?.syncNavigation(from: view) }
            },
            webView.observe(\.title, options: [.new]) { [weak self] view, _ in
                MainActor.assumeIsolated { self?.syncNavigation(from: view) }
            },
        ]
        if let pendingURL {
            self.pendingURL = nil
            webView.load(request(pendingURL))
        } else if webView.url == nil,
                  let url = URL(string: currentURL.isEmpty ? requestedURL : currentURL), url.scheme != nil {
            // The tab mounts again after it was let go to save memory: it opens the page it showed.
            webView.load(request(url))
        }
        if currentAppearance != .system {
            setAppearance(currentAppearance)
        }
    }

    func detach(_ webView: WKWebView) {
        // A tab that mounts again attaches its new web view before the old one goes; leave the new one alone.
        guard self.webView === webView else { return }
        observations.forEach { $0.invalidate() }
        observations = []
        webView.stopLoading()
        self.webView = nil
    }

    private func syncNavigation(from view: WKWebView) {
        canGoBack = view.canGoBack
        canGoForward = view.canGoForward
        isLoading = view.isLoading
        let displayURL = view.url
        if let url = displayURL?.absoluteString, !url.isEmpty, url != "about:blank" {
            currentURL = url
        }
        let title = view.title ?? ""
        if title != pageTitle {
            pageTitle = title
        }
    }

    #if os(macOS)
    /// Whether a view is this page or inside it, for the browser's keys while the page has the focus.
    func hosts(_ view: NSView) -> Bool {
        if isAddressFocused, view is NSText { return true }
        guard let webView else { return false }
        return view === webView || view.isDescendant(of: webView)
    }
    #endif

    func reloadIgnoringCache() {
        loadError = nil
        webView?.reloadFromOrigin()
    }

    func load(_ url: URL) {
        requestedURL = url.absoluteString
        loadError = nil
        guard let webView else {
            pendingURL = url
            return
        }
        webView.load(request(url))
    }

    func goBack() { webView?.goBack() }
    func goForward() { webView?.goForward() }

    func reload() {
        loadError = nil
        guard let webView else { return }
        if webView.url == nil, let url = URL(string: requestedURL) {
            webView.load(request(url))
        } else {
            webView.reload()
        }
    }

    func setUserAgent(mobile: Bool) {
        let agent = mobile ? Self.mobileUserAgent : nil
        guard let webView, webView.customUserAgent != agent else { return }
        webView.customUserAgent = agent
        if webView.url != nil { webView.reload() }
    }

    @ObservationIgnored private var currentAppearance: MorphPreviewAppearance = .system

    func setAppearance(_ appearance: MorphPreviewAppearance) {
        currentAppearance = appearance
        guard let webView else { return }
        #if os(macOS)
        switch appearance {
        case .system: webView.appearance = nil
        case .light: webView.appearance = NSAppearance(named: .aqua)
        case .dark: webView.appearance = NSAppearance(named: .darkAqua)
        }
        #else
        switch appearance {
        case .system: webView.overrideUserInterfaceStyle = .unspecified
        case .light: webView.overrideUserInterfaceStyle = .light
        case .dark: webView.overrideUserInterfaceStyle = .dark
        }
        #endif
        let schemeValue: String = switch appearance {
        case .system: ""
        case .light: "light"
        case .dark: "dark"
        }
        let js = """
        (function(){
          var root = document.documentElement;
          if (!root) return;
          root.style.colorScheme = '\(schemeValue)';
          if ('\(schemeValue)' === 'dark') { root.classList.add('dark'); root.dataset.theme = 'dark'; }
          else if ('\(schemeValue)' === 'light') { root.classList.remove('dark'); root.dataset.theme = 'light'; }
        })();
        """
        webView.evaluateJavaScript(js, completionHandler: nil)
    }

    func setPicker(_ active: Bool) {
        isPickerActive = active
        applyPicker()
    }

    /// Turns the element picker in the page on or off; a new page starts with it off.
    func applyPicker() {
        let flag = isPickerActive ? "true" : "false"
        webView?.evaluateJavaScript("window.__morphSetPickerActive && window.__morphSetPickerActive(\(flag));", completionHandler: nil)
    }

    func didFail(_ error: Error) {
        let nsError = error as NSError
        // A new navigation that cancels the current one is not a failure.
        guard nsError.code != NSURLErrorCancelled else { return }
        loadError = nsError.localizedDescription
    }

    func didFinish() {
        loadError = nil
        if isPickerActive { applyPicker() }
        if currentAppearance != .system { setAppearance(currentAppearance) }
    }

    /// A PNG of what the web view shows.
    func snapshotPNG() async -> Data? {
        guard let webView else { return nil }
        return await withCheckedContinuation { continuation in
            webView.takeSnapshot(with: nil) { image, _ in
                continuation.resume(returning: image.flatMap(Self.pngData))
            }
        }
    }

    #if os(macOS)
    nonisolated static func pngData(_ image: NSImage) -> Data? {
        guard let tiff = image.tiffRepresentation, let rep = NSBitmapImageRep(data: tiff) else { return nil }
        return rep.representation(using: .png, properties: [:])
    }
    #else
    nonisolated static func pngData(_ image: UIImage) -> Data? {
        image.pngData()
    }
    #endif
}

// MARK: - Page Script

/// What the page reports through the morphPreview message handler.
enum MorphPreviewScript {
    static let handlerName = "morphPreview"

    /// Runs before the page's own scripts: forwards console errors and warnings, uncaught errors, rejected promises
    /// and failed requests, and adds the element picker that `window.__morphSetPickerActive(bool)` turns on and off.
    static let source = #"""
    (function () {
      if (window.__morphPreviewInstalled) { return; }
      window.__morphPreviewInstalled = true;
      var handler = window.webkit && window.webkit.messageHandlers && window.webkit.messageHandlers.morphPreview;
      function post(payload) {
        try { if (handler) { handler.postMessage(payload); } } catch (e) {}
      }
      function stringify(value) {
        if (value instanceof Error) { return value.stack || (value.name + ': ' + value.message); }
        if (typeof value === 'string') { return value; }
        try { return JSON.stringify(value); } catch (e) { return String(value); }
      }
      function joinArgs(args) {
        return Array.prototype.map.call(args, stringify).join(' ').slice(0, 2000);
      }

      ['error', 'warn'].forEach(function (level) {
        var original = console[level];
        console[level] = function () {
          post({ type: 'console', level: level === 'warn' ? 'warning' : 'error', message: joinArgs(arguments) });
          return original.apply(console, arguments);
        };
      });

      window.addEventListener('error', function (event) {
        var target = event.target;
        if (target && target !== window && (target.src || target.href)) {
          post({ type: 'network', level: 'network', message: 'Failed to load ' + (target.src || target.href), detail: target.tagName ? target.tagName.toLowerCase() : '' });
          return;
        }
        var where = (event.filename || '') + ':' + (event.lineno || 0) + ':' + (event.colno || 0);
        var stack = event.error && event.error.stack ? '\n' + event.error.stack : '';
        post({ type: 'error', level: 'error', message: event.message || 'Script error', detail: (where + stack).slice(0, 2000) });
      }, true);

      window.addEventListener('unhandledrejection', function (event) {
        post({ type: 'error', level: 'error', message: 'Unhandled promise rejection: ' + stringify(event.reason).slice(0, 2000) });
      });

      if (window.fetch) {
        var originalFetch = window.fetch;
        window.fetch = function (input, init) {
          var method = String((init && init.method) || (input && input.method) || 'GET').toUpperCase();
          var url = typeof input === 'string' ? input : ((input && input.url) || String(input));
          return originalFetch.apply(this, arguments).then(function (response) {
            if (response.status >= 400) {
              post({ type: 'network', level: 'network', message: method + ' ' + url + ' → ' + response.status, detail: response.statusText || '' });
            }
            return response;
          }, function (error) {
            post({ type: 'network', level: 'network', message: method + ' ' + url + ' → failed', detail: stringify(error).slice(0, 1000) });
            throw error;
          });
        };
      }

      if (window.XMLHttpRequest) {
        var proto = window.XMLHttpRequest.prototype;
        var originalOpen = proto.open;
        var originalSend = proto.send;
        proto.open = function (method, url) {
          this.__morphMethod = String(method || 'GET').toUpperCase();
          this.__morphURL = String(url);
          return originalOpen.apply(this, arguments);
        };
        proto.send = function () {
          var xhr = this;
          xhr.addEventListener('loadend', function () {
            if (xhr.status >= 400 || xhr.status === 0) {
              var result = xhr.status === 0 ? 'failed' : String(xhr.status);
              post({ type: 'network', level: 'network', message: (xhr.__morphMethod || 'GET') + ' ' + (xhr.__morphURL || '') + ' → ' + result, detail: xhr.statusText || '' });
            }
          });
          return originalSend.apply(this, arguments);
        };
      }

      var pickerActive = false;
      var box = null;
      var tag = null;
      var current = null;

      function ensureOverlay() {
        if (box) { return; }
        box = document.createElement('div');
        box.style.cssText = 'position:fixed;pointer-events:none;z-index:2147483646;border:1.5px dashed rgba(22,22,22,0.8);background:rgba(164,164,164,0.12);border-radius:3px;box-shadow:0 0 0 1px rgba(250,250,250,0.65);display:none;';
        tag = document.createElement('div');
        tag.style.cssText = 'position:fixed;pointer-events:none;z-index:2147483647;font:500 11px/1.5 -apple-system,Inter,sans-serif;color:#FAFAFA;background:#161616;padding:1px 6px;border-radius:4px;white-space:nowrap;display:none;';
        document.documentElement.appendChild(box);
        document.documentElement.appendChild(tag);
      }

      function cssPath(el) {
        var parts = [];
        while (el && el.nodeType === 1 && parts.length < 6) {
          var part = el.nodeName.toLowerCase();
          if (el.id) {
            parts.unshift(part + '#' + CSS.escape(el.id));
            break;
          }
          var classes = Array.prototype.slice.call(el.classList || [], 0, 2);
          if (classes.length) { part += '.' + classes.map(function (c) { return CSS.escape(c); }).join('.'); }
          var parent = el.parentElement;
          if (parent) {
            var same = Array.prototype.filter.call(parent.children, function (s) { return s.nodeName === el.nodeName; });
            if (same.length > 1) { part += ':nth-of-type(' + (same.indexOf(el) + 1) + ')'; }
          }
          parts.unshift(part);
          el = parent;
        }
        return parts.join(' > ');
      }

      function describe(el) {
        var rect = el.getBoundingClientRect();
        var className = typeof el.className === 'string' ? el.className : (el.getAttribute('class') || '');
        return {
          type: 'element',
          url: location.href,
          selector: cssPath(el),
          tagName: el.tagName.toLowerCase(),
          id: el.id || '',
          className: className,
          text: (el.innerText || el.textContent || '').replace(/\s+/g, ' ').trim().slice(0, 120),
          html: (el.outerHTML || '').slice(0, 400),
          x: Math.round(rect.left),
          y: Math.round(rect.top),
          width: Math.round(rect.width),
          height: Math.round(rect.height)
        };
      }

      function highlight(el) {
        ensureOverlay();
        var rect = el.getBoundingClientRect();
        box.style.left = rect.left + 'px';
        box.style.top = rect.top + 'px';
        box.style.width = rect.width + 'px';
        box.style.height = rect.height + 'px';
        box.style.display = 'block';
        tag.textContent = el.tagName.toLowerCase() + (el.id ? '#' + el.id : '') + '  ' + Math.round(rect.width) + '×' + Math.round(rect.height);
        tag.style.left = Math.max(0, rect.left) + 'px';
        tag.style.top = (rect.top > 22 ? rect.top - 20 : rect.bottom + 4) + 'px';
        tag.style.display = 'block';
      }

      function setActive(active) {
        pickerActive = !!active;
        if (!pickerActive && box) {
          box.style.display = 'none';
          tag.style.display = 'none';
        }
        if (!pickerActive) { current = null; }
        if (document.documentElement) { document.documentElement.style.cursor = pickerActive ? 'crosshair' : ''; }
      }

      document.addEventListener('mouseover', function (event) {
        if (!pickerActive || event.target === box || event.target === tag || event.target.nodeType !== 1) { return; }
        current = event.target;
        highlight(current);
      }, true);

      function block(event) {
        if (!pickerActive) { return; }
        event.preventDefault();
        event.stopPropagation();
      }
      document.addEventListener('mousedown', block, true);
      document.addEventListener('mouseup', block, true);
      document.addEventListener('click', function (event) {
        if (!pickerActive) { return; }
        event.preventDefault();
        event.stopPropagation();
        if (event.stopImmediatePropagation) { event.stopImmediatePropagation(); }
        var el = current || event.target;
        setActive(false);
        if (el && el.nodeType === 1) { post(describe(el)); }
      }, true);
      document.addEventListener('keydown', function (event) {
        if (pickerActive && event.key === 'Escape') {
          setActive(false);
          post({ type: 'picker', active: false });
        }
      }, true);

      window.__morphSetPickerActive = setActive;

      // Whether a field on the page takes typing, so ⌘← and ⌘→ move its caret instead of going back and forward.
      function isEditable(el) {
        if (!el || el.nodeType !== 1) { return false; }
        if (el.isContentEditable) { return true; }
        var name = el.nodeName.toLowerCase();
        if (name === 'textarea' || name === 'select') { return true; }
        if (name !== 'input') { return false; }
        var type = String(el.type || 'text').toLowerCase();
        return ['button', 'checkbox', 'radio', 'submit', 'reset', 'image', 'file', 'color', 'range'].indexOf(type) < 0;
      }
      document.addEventListener('focusin', function (event) {
        post({ type: 'editing', active: isEditable(event.target) });
      }, true);
      document.addEventListener('focusout', function () {
        post({ type: 'editing', active: false });
      }, true);
    })();
    """#
}

// MARK: - Web View

#if os(macOS)
typealias MorphWebViewRepresentableBase = NSViewRepresentable
#else
typealias MorphWebViewRepresentableBase = UIViewRepresentable
#endif

#if os(macOS)
private final class MorphOcclusionAwareWKWebView: WKWebView {
    override func cursorUpdate(with event: NSEvent) {
        guard morphIsTopmostHitTarget(atWindowPoint: event.locationInWindow) else { return }
        super.cursorUpdate(with: event)
    }

    override func mouseMoved(with event: NSEvent) {
        guard morphIsTopmostHitTarget(atWindowPoint: event.locationInWindow) else { return }
        super.mouseMoved(with: event)
    }
}
#endif

/// A WKWebView with the preview script, reporting navigation to the model and page messages to the callbacks.
struct MorphPreviewWebView: MorphWebViewRepresentableBase {
    let model: MorphWebPreviewModel
    let onMessage: @MainActor ([String: Any]) -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(model: model)
    }

    private func makeWebView(coordinator: Coordinator) -> WKWebView {
        coordinator.onMessage = onMessage
        let contentController = WKUserContentController()
        contentController.addUserScript(
            WKUserScript(source: MorphPreviewScript.source, injectionTime: .atDocumentStart, forMainFrameOnly: true)
        )
        // The content controller keeps its handlers alive, so it holds the coordinator weakly.
        contentController.add(MorphWeakScriptHandler(target: coordinator), name: MorphPreviewScript.handlerName)
        let configuration = WKWebViewConfiguration()
        configuration.userContentController = contentController
        #if os(macOS)
        let webView: WKWebView = MorphOcclusionAwareWKWebView(frame: .zero, configuration: configuration)
        #else
        configuration.ignoresViewportScaleLimits = true
        configuration.defaultWebpagePreferences.preferredContentMode = .mobile
        let webView = WKWebView(frame: .zero, configuration: configuration)
        #endif
        webView.navigationDelegate = coordinator
        webView.isInspectable = true
        #if os(macOS)
        webView.allowsMagnification = true
        #endif
        model.attach(webView)
        return webView
    }

    private static func dismantle(_ webView: WKWebView, coordinator: Coordinator) {
        webView.configuration.userContentController.removeScriptMessageHandler(forName: MorphPreviewScript.handlerName)
        webView.navigationDelegate = nil
        coordinator.model.detach(webView)
    }

    #if os(macOS)
    func makeNSView(context: Context) -> WKWebView {
        makeWebView(coordinator: context.coordinator)
    }

    func updateNSView(_ nsView: WKWebView, context: Context) {
        context.coordinator.onMessage = onMessage
        let isEnabled = context.environment.isEnabled
        if nsView.isHidden != !isEnabled {
            nsView.isHidden = !isEnabled
        }
        if !isEnabled,
           let window = nsView.window,
           let responder = window.firstResponder as? NSView,
           responder.isDescendant(of: nsView) {
            window.makeFirstResponder(nil)
        }
    }

    static func dismantleNSView(_ nsView: WKWebView, coordinator: Coordinator) {
        dismantle(nsView, coordinator: coordinator)
    }
    #else
    func makeUIView(context: Context) -> WKWebView {
        makeWebView(coordinator: context.coordinator)
    }

    func updateUIView(_ uiView: WKWebView, context: Context) {
        context.coordinator.onMessage = onMessage
        let isEnabled = context.environment.isEnabled
        if uiView.isHidden != !isEnabled {
            uiView.isHidden = !isEnabled
        }
        if uiView.isUserInteractionEnabled != isEnabled {
            uiView.isUserInteractionEnabled = isEnabled
        }
    }

    static func dismantleUIView(_ uiView: WKWebView, coordinator: Coordinator) {
        dismantle(uiView, coordinator: coordinator)
    }
    #endif

    @MainActor
    final class Coordinator: NSObject, WKNavigationDelegate, WKScriptMessageHandler {
        let model: MorphWebPreviewModel
        var onMessage: (@MainActor ([String: Any]) -> Void)?

        init(model: MorphWebPreviewModel) {
            self.model = model
        }

        func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
            guard let body = message.body as? [String: Any] else { return }
            onMessage?(body)
        }

        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
            model.didFinish()
        }

        func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
            model.didFail(error)
        }

        func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
            model.didFail(error)
        }
    }
}

/// Forwards page messages to a handler without the content controller keeping it alive.
@MainActor
final class MorphWeakScriptHandler: NSObject, WKScriptMessageHandler {
    weak var target: WKScriptMessageHandler?

    init(target: WKScriptMessageHandler) {
        self.target = target
    }

    func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
        target?.userContentController(userContentController, didReceive: message)
    }
}

// MARK: - Preview Pane

/// A browser tab of the inspector: the project's dev server (or any page) in a web view, with navigation, viewport
/// sizes, the dev script, an element picker and screenshots that go to the composer, and a console and network drawer.
/// Each browser tab keeps its own page (`state.codeBrowserModel(forTabId:)`).
struct MorphWebPreviewView: View {
    @Bindable var state: MorphAppState
    let project: CodeProject?
    let thread: CodeThread?
    let tab: CodeInspectorTab
    var isDetachedWindow: Bool = false
    var onReattach: (() -> Void)? = nil

    @Environment(\.openURL) private var openURL
    #if os(macOS)
    @Environment(\.openWindow) private var openWindow
    #endif
    @State private var urlDraft = ""
    #if os(iOS)
    @State private var viewport: MorphPreviewViewport = .fit
    @State private var toolsHidden = false
    #else
    @State private var viewport: MorphPreviewViewport = .desktop
    private let toolsHidden = false
    #endif
    @State private var appearance: MorphPreviewAppearance = .system
    @State private var isConsoleOpen = false
    @State private var isServerLogsOpen = false
    @State private var serverLogsText = ""
    @State private var isCapturing = false
    @State private var capturedRecently = false
    @State private var didAutoStartForScope = ""
    @FocusState private var isAddressFocused: Bool
    @Namespace private var viewportNamespace

    static let defaultURL = "http://localhost:3000"
    #if os(iOS)
    private var addressPlaceholder: String { L("Enter a web address") }
    #else
    private var addressPlaceholder: String { Self.defaultURL }
    #endif

    init(
        state: MorphAppState,
        project: CodeProject?,
        thread: CodeThread?,
        tab: CodeInspectorTab,
        isDetachedWindow: Bool = false,
        onReattach: (() -> Void)? = nil
    ) {
        self.state = state
        self.project = project
        self.thread = thread
        self.tab = tab
        self.isDetachedWindow = isDetachedWindow
        self.onReattach = onReattach
    }

    private var model: MorphWebPreviewModel {
        state.codeBrowserModel(forTabId: tab.id)
    }

    private var isDetachedPlaceholder: Bool {
        !isDetachedWindow && state.detachedCodePreviewTabIds.contains(tab.id)
    }

    var body: some View {
        if let project {
            if isDetachedPlaceholder {
                detachedPlaceholderView(projectId: project.id)
            } else {
                content(projectId: project.id)
            }
        } else {
            Text(L("Select a project to open Preview."))
                .anymorphText(.footnote, weight: .base, color: AnymorphColor.fgTertiary)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                .padding(14)
        }
    }

    private func detachedPlaceholderView(projectId: String) -> some View {
        VStack(spacing: 12) {
            Image(systemName: "macwindow.on.rectangle")
                .font(.system(size: 24, weight: .light))
                .foregroundStyle(AnymorphColor.fgTertiary)
            Text(L("Preview is open in a separate window"))
                .anymorphText(.callout, weight: .emphasis, color: AnymorphColor.fgPrimary)
            Text(L("Element selection and screenshots still send directly to this thread's composer."))
                .anymorphText(.caption, weight: .base, color: AnymorphColor.fgTertiary)
                .multilineTextAlignment(.center)
                .frame(maxWidth: 300)
            HStack(spacing: 8) {
                Button(L("Bring Back to Panel")) {
                    state.setCodePreviewTabDetached(tab.id, detached: false)
                }
                .anymorphButton(size: .md, appearance: .solid)
                Button(L("Open in External Browser")) {
                    openCurrentInExternalBrowser()
                }
                .anymorphButton(size: .md, appearance: .light)
            }
        }
        .padding(24)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(AnymorphColor.bgBase)
    }

    private func content(projectId: String) -> some View {
        let managedSession = state.codePreviewSession(forProjectId: projectId, threadId: thread?.id)
        return VStack(spacing: 0) {
            if !toolsHidden {
                navigationBar(projectId: projectId)
                toolsBar(projectId: projectId)
            }
            pageArea(projectId: projectId, managedSession: managedSession)
                #if os(iOS)
                .overlay(alignment: .bottomTrailing) {
                    if toolsHidden { toolsToggle.padding(10) }
                }
                #endif
            if !toolsHidden {
                if isServerLogsOpen {
                    serverLogsDrawer(projectId: projectId, managedSession: managedSession)
                }
                consoleDrawer(projectId: projectId)
            }
        }
        .task(id: "\(projectId)|\(thread?.id ?? "")|\(tab.id)") {
            await state.refreshCodePreviewStatus(projectId: projectId, threadId: thread?.id)
            let session = state.codePreviewSession(forProjectId: projectId, threadId: thread?.id)
            let presets = state.codePreviewPresets(projectId: projectId, threadId: thread?.id)
            if let session, session.state == .ready, let readyURL = session.url,
               let parsed = Self.normalizedURL(readyURL) {
                let currentBase = session.baseUrl ?? ""
                if model.currentURL.isEmpty || (!currentBase.isEmpty && !model.currentURL.hasPrefix(currentBase)) {
                    urlDraft = parsed.absoluteString
                    model.load(parsed)
                } else {
                    urlDraft = model.currentURL
                }
                return
            }
            if let session, session.state == .sleeping {
                // If the tab mounted fresh without a rendered page, auto-wake on the stable proxy URL.
                // If the page is already displayed (e.g., user explicitly put Vite to sleep), keep it frozen at 0 MB until reload or Wake.
                if model.currentURL.isEmpty && model.requestedURL.isEmpty {
                    if let woke = await state.startManagedCodePreview(projectId: projectId, threadId: thread?.id),
                       woke.state == .ready,
                       let readyURL = woke.url,
                       let parsed = Self.normalizedURL(readyURL) {
                        urlDraft = parsed.absoluteString
                        model.load(parsed)
                    }
                } else if urlDraft.isEmpty, let savedURL = session.url {
                    urlDraft = savedURL
                }
                return
            }
            if let session, session.state.isTransitioning || session.state == .error {
                urlDraft = session.url ?? ""
                return
            }
            let scopeKey = "\(projectId)|\(thread?.id ?? "")"
            // Auto-start when morph.json explicitly declares a lightweight preview preset and no custom URL is loaded.
            if tab.url == nil,
               model.requestedURL.isEmpty,
               session == nil,
               didAutoStartForScope != scopeKey,
               let resolvedPreset = state.codePreviewResolvedPreset(projectId: projectId, threadId: thread?.id),
               resolvedPreset.source == "morph.json" {
                didAutoStartForScope = scopeKey
                if let started = await state.startManagedCodePreview(projectId: projectId, threadId: thread?.id),
                   started.state == .ready,
                   let readyURL = started.url,
                   let parsed = Self.normalizedURL(readyURL) {
                    urlDraft = parsed.absoluteString
                    model.load(parsed)
                }
                return
            }
            // For managed-preview repos, never bleed another thread's ephemeral loopback port via project-global URLs.
            let isManagedLocal = state.isLocalCodeProject(projectId) && !presets.isEmpty
            let savedURL: String? = isManagedLocal
                ? tab.url
                : (tab.url ?? state.codePreviewURLByProject[projectId] ?? state.codeDetectedPreviewURLByProject[projectId])
            if let saved = savedURL {
                urlDraft = model.currentURL.isEmpty ? saved : model.currentURL
                if model.requestedURL.isEmpty, let url = Self.normalizedURL(saved) {
                    model.load(url)
                }
            } else if presets.isEmpty {
                #if os(iOS)
                // localhost here is the phone, not the project's Mac. Wait for a URL rather
                // than starting every empty mobile tab with a failed localhost request.
                urlDraft = model.currentURL
                #else
                let initial = Self.defaultURL
                urlDraft = model.currentURL.isEmpty ? initial : model.currentURL
                if model.requestedURL.isEmpty, let url = Self.normalizedURL(initial) {
                    model.load(url)
                }
                #endif
            } else {
                urlDraft = ""
            }
        }
        .onChange(of: model.isLoading) { wasLoading, isLoading in
            // When reloading or navigating wakes a sleeping preview via the stable proxy, sync the pool badge back to Ready.
            if wasLoading && !isLoading && model.loadError == nil && managedSession?.state == .sleeping {
                Task {
                    await state.refreshCodePreviewStatus(projectId: projectId, threadId: thread?.id)
                }
            }
        }
        .onChange(of: managedSession?.state) { _, newState in
            guard newState == .ready, let urlStr = managedSession?.url,
                  let parsed = Self.normalizedURL(urlStr) else { return }
            let base = managedSession?.baseUrl ?? ""
            if model.currentURL.isEmpty || (!base.isEmpty && !model.currentURL.hasPrefix(base)) {
                urlDraft = parsed.absoluteString
                model.load(parsed)
            }
        }
        .onChange(of: managedSession?.url) { _, newURL in
            guard managedSession?.state == .ready, let newURL,
                  let parsed = Self.normalizedURL(newURL) else { return }
            let base = managedSession?.baseUrl ?? ""
            if model.currentURL.isEmpty || (!base.isEmpty && !model.currentURL.hasPrefix(base)) {
                urlDraft = parsed.absoluteString
                model.load(parsed)
            }
        }
        .onChange(of: tab.url) { _, saved in
            // Another part of the app (a script's preview, a link) asked this tab for a page.
            guard let saved, saved != model.requestedURL, saved != model.currentURL,
                  let url = Self.normalizedURL(saved) else { return }
            urlDraft = url.absoluteString
            model.load(url)
        }
        .onChange(of: state.codeDetectedPreviewURLByProject[projectId]) { _, detected in
            // A dev server that just printed its address replaces the default until an address is saved.
            let isManagedLocal = state.isLocalCodeProject(projectId)
                && !state.codePreviewPresets(projectId: projectId, threadId: thread?.id).isEmpty
            guard !isManagedLocal,
                  let detected, tab.url == nil, state.codePreviewURLByProject[projectId] == nil,
                  let url = Self.normalizedURL(detected) else { return }
            urlDraft = url.absoluteString
            model.load(url)
        }
        .onChange(of: model.currentURL) { _, current in
            guard !current.isEmpty else { return }
            if !isAddressFocused { urlDraft = current }
            if tab.url != current {
                state.updateCodeInspectorTab(tab.id) { $0.url = current }
            }
        }
        .onChange(of: model.pageTitle) { _, title in
            let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
            let next: String? = trimmed.isEmpty ? nil : trimmed
            if tab.title != next {
                state.updateCodeInspectorTab(tab.id) { $0.title = next }
            }
        }
        .onChange(of: model.addressFocusRequest) { _, _ in
            isAddressFocused = true
        }
        .onChange(of: isAddressFocused) { _, focused in
            model.isAddressFocused = focused
        }
        .onDisappear {
            model.isAddressFocused = false
        }
        #if os(macOS)
        .onChange(of: viewport) { _, next in
            model.setUserAgent(mobile: next == .mobile)
        }
        #endif
        .onChange(of: appearance) { _, next in
            model.setAppearance(next)
        }
    }

    // MARK: Bars

    #if os(iOS)
    private var toolsToggle: some View {
        Button {
            isAddressFocused = false
            toolsHidden.toggle()
        } label: {
            Image(systemName: toolsHidden ? "arrow.down.right.and.arrow.up.left" : "arrow.up.left.and.arrow.down.right")
        }
        .anymorphButton(size: .lg, appearance: toolsHidden ? .light : .ghost, iconOnly: true)
        .accessibilityLabel(toolsHidden ? L("Show Preview Tools") : L("Hide Preview Tools"))
        .accessibilityIdentifier("code.preview.tools")
    }
    #endif

    private func navigationBar(projectId: String) -> some View {
        HStack(spacing: 4) {
            iconButton("chevron.left", help: L("Back") + " (⌘←)") { model.goBack() }
                .disabled(!model.canGoBack)
            iconButton("chevron.right", help: L("Forward") + " (⌘→)") { model.goForward() }
                .disabled(!model.canGoForward)
            iconButton(model.isLoading ? "xmark" : "arrow.clockwise", help: L("Refresh") + " (⌘R)") { model.reload() }

            AnymorphTextField(addressPlaceholder, text: $urlDraft, appearance: .outlined) {
                submitURL(projectId: projectId)
            }
            .focused($isAddressFocused)
            #if os(iOS)
            .keyboardType(.URL)
            .textInputAutocapitalization(.never)
            .autocorrectionDisabled()
            .submitLabel(.go)
            .accessibilityIdentifier("code.preview.address")
            #endif

            #if os(iOS)
            Menu {
                if !state.isLocalCodeProject(projectId) || state.codePreviewPresets(projectId: projectId, threadId: thread?.id).isEmpty {
                    devServerButton(projectId: projectId)
                }
                Divider()
                Button(L("Copy Preview URL"), systemImage: "link") { copyCurrentURL() }
                    .disabled(activeDisplayURL.isEmpty)
                Button(L("Open in External Browser"), systemImage: "arrow.up.right.square") { openCurrentInExternalBrowser() }
                    .disabled(activeDisplayURL.isEmpty)
            } label: {
                Image(systemName: "ellipsis.circle").frame(width: 32, height: 40)
            }
            .tint(AnymorphColor.fgSecondary)
            .accessibilityLabel(L("Show More"))
            toolsToggle.disabled(activeDisplayURL.isEmpty)
            #else
            iconButton("link", help: L("Copy Preview URL")) {
                copyCurrentURL()
            }
            .disabled(activeDisplayURL.isEmpty)

            if isDetachedWindow {
                iconButton("rectangle.righthalf.inset.filled", help: L("Return to Panel")) {
                    onReattach?()
                }
            } else {
                iconButton("macwindow.badge.plus", help: L("Open in Separate Window")) {
                    let target = CodePreviewWindowTarget(tabId: tab.id, projectId: projectId, threadId: thread?.id)
                    openWindow(id: "code-preview", value: target)
                }
            }

            iconButton("arrow.up.right.square", help: L("Open in External Browser")) {
                openCurrentInExternalBrowser()
            }
            .disabled(activeDisplayURL.isEmpty)
            #endif
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .overlay(alignment: .bottom) { AnymorphDivider() }
    }

    private var activeDisplayURL: String {
        if !model.currentURL.isEmpty { return model.currentURL }
        if !urlDraft.isEmpty { return urlDraft }
        if let project, let url = state.codePreviewSession(forProjectId: project.id, threadId: thread?.id)?.url {
            return url
        }
        return ""
    }

    private func openCurrentInExternalBrowser() {
        guard let url = Self.normalizedURL(activeDisplayURL) else { return }
        openURL(url)
    }

    private func copyCurrentURL() {
        guard !activeDisplayURL.isEmpty else { return }
        #if os(macOS)
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(activeDisplayURL, forType: .string)
        #else
        UIPasteboard.general.string = activeDisplayURL
        #endif
        state.showInfo(L("Copied link."))
    }

    private func viewportIcon(_ preset: MorphPreviewViewport) -> String {
        switch preset {
        #if os(iOS)
        case .fit: return "arrow.left.and.right"
        #endif
        case .desktop: return "desktopcomputer"
        case .tablet: return "ipad"
        case .mobile: return "iphone"
        }
    }

    private func devServerButton(projectId: String) -> some View {
        let running = isDevServerRunning(projectId: projectId)
        return Button {
            if running { stopDevServer(projectId: projectId) }
            else { startDevServer(projectId: projectId) }
        } label: {
            HStack(spacing: 4) {
                Image(systemName: running ? "stop.fill" : "play.fill")
                    .font(.system(size: 8, weight: .semibold))
                Text(running ? L("Stop Dev Server") : L("Dev Server__v2"))
            }
        }
    }

    #if os(iOS)
    private let toolSize: AnymorphButtonSize = .lg
    private let toolIconSize: CGFloat = 15
    #else
    private let toolSize: AnymorphButtonSize = .inline
    private let toolIconSize: CGFloat = 11
    #endif

    private func viewportLabel(_ preset: MorphPreviewViewport, active: Bool) -> some View {
        let color = active ? AnymorphColor.fgPrimary : AnymorphColor.fgTertiary
        return VStack(spacing: 2) {
            Image(systemName: viewportIcon(preset))
                .font(.system(size: toolIconSize, weight: .medium))
                .foregroundStyle(color)
            #if os(iOS)
            Text(preset.width.map { String(Int($0)) } ?? preset.title)
                .anymorphText(.caption, weight: .emphasis, color: color)
            #endif
        }
    }
    private func toolsBar(projectId: String) -> some View {
        let presets = state.codePreviewPresets(projectId: projectId, threadId: thread?.id)
        let managedSession = state.codePreviewSession(forProjectId: projectId, threadId: thread?.id)
        let selectedPreset = state.codePreviewResolvedPreset(projectId: projectId, threadId: thread?.id)
        let selectedMode = state.codePreviewResolvedMode(projectId: projectId, preset: selectedPreset)
        return ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 6) {
                // Managed multi-session preview controls when local presets exist; legacy terminal dev button otherwise.
                if state.isLocalCodeProject(projectId), !presets.isEmpty {
                    managedPreviewControls(
                        projectId: projectId,
                        presets: presets,
                        selectedPreset: selectedPreset,
                        selectedMode: selectedMode,
                        session: managedSession
                    )
                } else {
                    #if os(macOS)
                    devServerButton(projectId: projectId)
                        .anymorphButton(size: .inline, appearance: .light)
                        .fixedSize()
                        .help(devScript(projectId: projectId).map { "\($0.name): \($0.command)" } ?? L("Opens Terminal if no dev script is configured"))
                    #endif
                }

                // The segment control's frame and sliding plate, with an icon for each width.
                HStack(spacing: 2) {
                    ForEach(MorphPreviewViewport.allCases) { preset in
                        let active = viewport == preset
                        Button {
                            guard viewport != preset else { return }
                            viewport = preset
                        } label: {
                            viewportLabel(preset, active: active)
                                .frame(width: max(28, toolSize.height), height: toolSize.height)
                                .background {
                                    if active {
                                        RoundedRectangle(cornerRadius: AnymorphRadius.sm, style: .continuous)
                                            .fill(AnymorphColor.bgSurface)
                                            .matchedGeometryEffect(id: "viewport-plate", in: viewportNamespace)
                                    }
                                }
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.morphPlain)
                        .help(preset.title)
                        .accessibilityIdentifier("code.preview.\(preset.rawValue)")
                        .accessibilityLabel(preset.title)
                        .accessibilityAddTraits(active ? .isSelected : [])
                    }
                }
                .animation(AnymorphMotion.fast, value: viewport)
                .padding(3)
                .background(RoundedRectangle(cornerRadius: AnymorphRadius.lg, style: .continuous).fill(AnymorphColor.bgBase))
                .overlay(RoundedRectangle(cornerRadius: AnymorphRadius.lg, style: .continuous).strokeBorder(AnymorphColor.strokeBase, lineWidth: 1))
                .fixedSize()

                Button {
                    appearance = appearance.next
                } label: {
                    Image(systemName: appearance.icon)
                        .font(.system(size: toolIconSize, weight: .medium))
                        .foregroundStyle(appearance == .system ? AnymorphColor.fgSecondary : AnymorphColor.fgPrimary)
                }
                .anymorphButton(size: toolSize, appearance: appearance == .system ? .ghost : .light, iconOnly: true)
                .help(L("Appearance: %@ (click to switch)__v2", appearance.title))
                .accessibilityLabel(L("Appearance %@__v2", appearance.title))

                Button {
                    model.setPicker(!model.isPickerActive)
                } label: {
                    #if os(iOS)
                    Image(systemName: "hand.tap").font(.system(size: toolIconSize, weight: .medium))
                    #else
                    HStack(spacing: 4) {
                        Image(systemName: "cursorarrow.rays")
                            .font(.system(size: 10.5, weight: .medium))
                        Text(L("Select Element"))
                    }
                    #endif
                }
                .anymorphButton(size: toolSize, appearance: model.isPickerActive ? .solid : .light, iconOnly: toolSize == .lg)
                .accessibilityLabel(L("Select Element"))
                .fixedSize()
                .help(L("Pick an element on the page to insert into the composer (Esc to cancel)"))
                .accessibilityAddTraits(model.isPickerActive ? .isSelected : [])

                Button {
                    captureScreenshot()
                } label: {
                    if isCapturing {
                        MorphAntigravityDots(dotSize: 2.0, spacing: 2.0)
                    } else {
                        Image(systemName: capturedRecently ? "checkmark" : "camera")
                            .font(.system(size: toolIconSize, weight: .medium))
                            .foregroundStyle(capturedRecently ? AnymorphColor.fgPrimary : AnymorphColor.fgSecondary)
                    }
                }
                .anymorphButton(size: toolSize, appearance: .ghost, iconOnly: true)
                .accessibilityLabel(L("Copy screenshot to clipboard and attach to the composer"))
                .disabled(isCapturing)
                .help(L("Copy screenshot to clipboard and attach to the composer"))
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
        }
        .overlay(alignment: .bottom) { AnymorphDivider() }
    }

    @ViewBuilder
    private func managedPreviewControls(
        projectId: String,
        presets: [CodePreviewPreset],
        selectedPreset: CodePreviewPreset?,
        selectedMode: CodePreviewMode,
        session: CodePreviewSession?
    ) -> some View {
        let isRunning = session?.state.isActive == true
        let isSleeping = session?.state == .sleeping
        let isScopeStarting = state.isStartingCodePreview(projectId: projectId, threadId: thread?.id)
        let isBusy = isScopeStarting || session?.state.isTransitioning == true
        let maxSlots = max(1, state.codePreviewMaxLiveSlots)

        Button {
            Task {
                if isRunning {
                    await state.stopManagedCodePreview(projectId: projectId, threadId: thread?.id, sessionId: session?.id)
                } else {
                    await state.startManagedCodePreview(projectId: projectId, threadId: thread?.id)
                }
            }
        } label: {
            HStack(spacing: 4) {
                if isBusy {
                    MorphAntigravityDots(dotSize: 2.0, spacing: 2.0)
                    Text(session?.state == .building ? L("Building…") : L("Starting…"))
                } else if isRunning {
                    Image(systemName: "stop.fill")
                        .font(.system(size: 8, weight: .semibold))
                    Text(L("Stop Preview"))
                } else if isSleeping {
                    Image(systemName: "play.fill")
                        .font(.system(size: 8, weight: .semibold))
                    Text(L("Wake Preview"))
                } else {
                    Image(systemName: "play.fill")
                        .font(.system(size: 8, weight: .semibold))
                    Text(L("Start Preview"))
                }
            }
        }
        .anymorphButton(size: .inline, appearance: isRunning ? .light : .solid)
        .fixedSize()
        .disabled(isScopeStarting)
        .help(L("Up to %@ live previews run in parallel. Idle sessions auto-sleep to 0 MB and wake on visit.", "\(maxSlots)"))

        Menu {
            Section(L("Preset")) {
                ForEach(presets) { preset in
                    let isSelected = preset.id == (session?.presetId ?? selectedPreset?.id)
                    Button {
                        state.codePreviewSelectedPresetByProject[projectId] = preset.id
                        Task {
                            await state.startManagedCodePreview(
                                projectId: projectId,
                                threadId: thread?.id,
                                presetId: preset.id,
                                forceRestart: true
                            )
                        }
                    } label: {
                        if isSelected {
                            Label(preset.name, systemImage: "checkmark")
                        } else {
                            Text(preset.name)
                        }
                    }
                }
            }

            if let preset = selectedPreset, preset.supportsDevMode || preset.supportsStaticMode {
                Section(L("Mode")) {
                    if preset.supportsDevMode {
                        Button {
                            state.codePreviewSelectedModeByProject[projectId] = .dev
                            Task {
                                await state.startManagedCodePreview(
                                    projectId: projectId,
                                    threadId: thread?.id,
                                    presetId: preset.id,
                                    mode: .dev,
                                    forceRestart: isRunning || isSleeping
                                )
                            }
                        } label: {
                            if (session?.mode ?? selectedMode) == .dev {
                                Label(CodePreviewMode.dev.label, systemImage: "checkmark")
                            } else {
                                Text(CodePreviewMode.dev.label)
                            }
                        }
                    }
                    if preset.supportsStaticMode {
                        Button {
                            state.codePreviewSelectedModeByProject[projectId] = .static
                            Task {
                                await state.startManagedCodePreview(
                                    projectId: projectId,
                                    threadId: thread?.id,
                                    presetId: preset.id,
                                    mode: .static,
                                    forceRestart: isRunning || isSleeping
                                )
                            }
                        } label: {
                            if (session?.mode ?? selectedMode) == .static {
                                Label(CodePreviewMode.static.label, systemImage: "checkmark")
                            } else {
                                Text(CodePreviewMode.static.label)
                            }
                        }
                    }
                }
            }

            if !state.codePreviewSessions.isEmpty {
                Section(state.codePreviewPoolSummaryLabel()) {
                    ForEach(state.codePreviewSessions) { item in
                        let isCurrent = item.id == session?.id
                        let detail: String = {
                            if item.state == .sleeping { return L("Sleeping (0 MB)") }
                            if item.state.isTransitioning { return L("Starting…") }
                            if let mem = item.formattedMemory { return mem }
                            return item.presetName
                        }()
                        let title = "\(state.codePreviewSessionDisplayLabel(item)) · \(detail)"
                        Button {
                            if isCurrent {
                                if item.state == .sleeping {
                                    Task {
                                        await state.startManagedCodePreview(projectId: projectId, threadId: thread?.id)
                                    }
                                }
                            } else if let tid = item.threadId, let targetThread = state.codeThread(id: tid) {
                                Task {
                                    await state.selectCodeThread(targetThread)
                                }
                            }
                        } label: {
                            if isCurrent {
                                Label(title, systemImage: "checkmark")
                            } else {
                                Text(title)
                            }
                        }
                    }
                }
            }

            Divider()

            if isRunning, session?.mode == .dev, let sessionId = session?.id {
                Button(L("Sleep (0 MB)")) {
                    Task {
                        await state.sleepManagedCodePreview(projectId: projectId, threadId: thread?.id, sessionId: sessionId)
                    }
                }
            }

            if isRunning || isSleeping {
                Button(session?.mode == .static ? L("Rebuild Static Preview") : L("Restart Preview")) {
                    Task {
                        await state.startManagedCodePreview(
                            projectId: projectId,
                            threadId: thread?.id,
                            forceRestart: true
                        )
                    }
                }
            }

            Button(L("Server Logs")) {
                toggleServerLogs(projectId: projectId, sessionId: session?.id)
            }

            if state.codePreviewSessions.count > 1 {
                Divider()
                Button(L("Stop All Previews"), role: .destructive) {
                    Task {
                        await state.stopAllManagedCodePreviews(projectId: projectId, threadId: thread?.id)
                    }
                }
            }
        } label: {
            HStack(spacing: 4) {
                Text(session?.presetName.isEmpty == false ? (session?.presetName ?? "") : (selectedPreset?.name ?? L("Preview__v2")))
                    .lineLimit(1)
                if isSleeping {
                    Text("·")
                        .foregroundStyle(AnymorphColor.fgQuaternary)
                    Text(L("Sleep · 0 MB"))
                        .foregroundStyle(AnymorphColor.fgTertiary)
                } else if let mem = session?.formattedMemory {
                    Text("·")
                        .foregroundStyle(AnymorphColor.fgQuaternary)
                    Text(mem)
                        .foregroundStyle(AnymorphColor.fgTertiary)
                }
                if state.codePreviewSessions.count > 1 {
                    Text("·")
                        .foregroundStyle(AnymorphColor.fgQuaternary)
                    Text("\(state.codePreviewLiveDevCount)/\(maxSlots)")
                        .foregroundStyle(AnymorphColor.fgQuaternary)
                }
                Image(systemName: "chevron.down")
                    .font(.system(size: 8, weight: .semibold))
                    .foregroundStyle(AnymorphColor.fgQuaternary)
            }
        }
        .menuStyle(.borderlessButton)
        .anymorphButton(size: .inline, appearance: .light)
        .fixedSize()

        if isRunning, session?.mode == .static {
            iconButton("arrow.triangle.2.circlepath", help: L("Rebuild Static Preview")) {
                Task {
                    await state.startManagedCodePreview(
                        projectId: projectId,
                        threadId: thread?.id,
                        mode: .static,
                        forceRestart: true
                    )
                }
            }
        }
    }

    private func toggleServerLogs(projectId: String, sessionId: String?) {
        withAnimation(AnymorphMotion.fast) {
            isServerLogsOpen.toggle()
        }
        if isServerLogsOpen {
            Task {
                if let res = await state.fetchManagedCodePreviewLogs(projectId: projectId, sessionId: sessionId) {
                    serverLogsText = res.logs
                } else if let logs = state.codePreviewSession(forProjectId: projectId, threadId: thread?.id)?.logs {
                    serverLogsText = logs
                }
            }
        }
    }

    private func iconButton(_ systemName: String, help: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: systemName)
                .font(.system(size: toolIconSize, weight: .medium))
                .foregroundStyle(AnymorphColor.fgSecondary)
        }
        .anymorphButton(size: toolSize, appearance: .ghost, iconOnly: true)
        .accessibilityLabel(help)
        .help(help)
    }

    // MARK: Page

    private func pageArea(projectId: String, managedSession: CodePreviewSession?) -> some View {
        let presets = state.codePreviewPresets(projectId: projectId, threadId: thread?.id)
        let isManagedTransitioning = state.isStartingCodePreview(projectId: projectId, threadId: thread?.id)
            || managedSession?.state.isTransitioning == true
        let isManagedIdleEmpty = state.isLocalCodeProject(projectId)
            && !presets.isEmpty
            && managedSession == nil
            && model.currentURL.isEmpty
            && model.requestedURL.isEmpty
            && !isManagedTransitioning

        return ZStack(alignment: .top) {
            #if os(iOS)
            // Keep one live web view across preset changes: preserve forms, scroll and JS state.
            GeometryReader { proxy in
                let available = max(1, proxy.size.width)
                let width = viewport.width ?? available
                let scale = min(1, available / width)
                MorphPreviewWebView(model: model, onMessage: handleMessage)
                    .frame(width: width, height: proxy.size.height / scale)
                    .scaleEffect(scale)
                    .frame(width: available, height: proxy.size.height)
            }
            .clipped()
            .background(AnymorphColor.bgGrouped)
            #else
            if let width = viewport.width {
                AnymorphColor.bgGrouped
                MorphPreviewWebView(model: model, onMessage: handleMessage)
                    .frame(maxWidth: width)
                    .clipShape(RoundedRectangle(cornerRadius: AnymorphRadius.md, style: .continuous))
                    .overlay(RoundedRectangle(cornerRadius: AnymorphRadius.md, style: .continuous).strokeBorder(AnymorphColor.strokeBase, lineWidth: 1))
                    .padding(10)
            } else {
                MorphPreviewWebView(model: model, onMessage: handleMessage)
            }
            #endif

            #if os(iOS)
            if !isManagedTransitioning, managedSession == nil, !isManagedIdleEmpty,
               model.currentURL.isEmpty, model.requestedURL.isEmpty, model.loadError == nil {
                Button(L("Enter a web address")) { isAddressFocused = true }
                    .anymorphButton(size: .md, appearance: .light)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            #endif
            if isManagedTransitioning {
                VStack(spacing: 10) {
                    MorphAntigravityDots(dotSize: 3.0, spacing: 3.0)
                    Text(
                        managedSession?.state == .building
                            ? L("Building static preview…")
                            : (managedSession?.state == .sleeping ? L("Waking lightweight preview…") : L("Starting lightweight preview…"))
                    )
                        .anymorphText(.footnote, weight: .emphasis, color: AnymorphColor.fgPrimary)
                    if let name = managedSession?.presetName, !name.isEmpty {
                        Text(name)
                            .anymorphText(.caption, weight: .base, color: AnymorphColor.fgTertiary)
                    }
                    Button(L("Server Logs")) {
                        toggleServerLogs(projectId: projectId, sessionId: managedSession?.id)
                    }
                    .anymorphButton(size: .inline, appearance: .light)
                }
                .padding(20)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(AnymorphColor.bgBase)
            } else if let session = managedSession, session.state == .error {
                VStack(spacing: 10) {
                    Text(L("Preview Server Error"))
                        .anymorphText(.footnote, weight: .strong, color: AnymorphColor.fgPrimary)
                    if let err = session.error, !err.isEmpty {
                        Text(err)
                            .anymorphText(.caption, weight: .base, color: AnymorphColor.fgTertiary)
                            .multilineTextAlignment(.center)
                    }
                    HStack(spacing: 8) {
                        Button(L("Retry")) {
                            Task {
                                await state.refreshCodePreviewStatus(projectId: projectId, threadId: thread?.id)
                                await state.startManagedCodePreview(
                                    projectId: projectId,
                                    threadId: thread?.id,
                                    forceRestart: true
                                )
                            }
                        }
                        .anymorphButton(size: .md, appearance: .solid)
                        Button(L("Server Logs")) {
                            if let logs = session.logs, !logs.isEmpty {
                                serverLogsText = logs
                            }
                            toggleServerLogs(projectId: projectId, sessionId: session.id)
                        }
                        .anymorphButton(size: .md, appearance: .light)
                    }
                }
                .padding(20)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(AnymorphColor.bgBase)
            } else if isManagedIdleEmpty {
                VStack(spacing: 10) {
                    Image(systemName: "play.rectangle")
                        .font(.system(size: 24, weight: .light))
                        .foregroundStyle(AnymorphColor.fgTertiary)
                    if let preset = state.codePreviewResolvedPreset(projectId: projectId, threadId: thread?.id) {
                        Text(preset.name)
                            .anymorphText(.callout, weight: .emphasis, color: AnymorphColor.fgPrimary)
                    }
                    Text(L("Up to %@ live previews run in parallel. Idle sessions auto-sleep to 0 MB and wake on visit.", "\(max(1, state.codePreviewMaxLiveSlots))"))
                        .anymorphText(.caption, weight: .base, color: AnymorphColor.fgTertiary)
                        .multilineTextAlignment(.center)
                        .frame(maxWidth: 320)
                    Button(L("Start Preview")) {
                        Task {
                            await state.startManagedCodePreview(projectId: projectId, threadId: thread?.id)
                        }
                    }
                    .anymorphButton(size: .md, appearance: .solid)
                }
                .padding(20)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(AnymorphColor.bgBase)
            } else if let error = model.loadError {
                VStack(spacing: 8) {
                    Text(L("Failed to load page"))
                        .anymorphText(.footnote, weight: .strong, color: AnymorphColor.fgPrimary)
                    Text(error)
                        .anymorphText(.caption, weight: .base, color: AnymorphColor.fgTertiary)
                        .multilineTextAlignment(.center)
                    Text(L("Make sure the dev server is running."))
                        .anymorphText(.caption, weight: .base, color: AnymorphColor.fgTertiary)
                    HStack(spacing: 8) {
                        Button(L("Retry")) { model.reload() }
                            .anymorphButton(size: .md, appearance: .light)
                        if state.isLocalCodeProject(projectId), !presets.isEmpty {
                            Button(L("Start Preview")) {
                                Task {
                                    await state.startManagedCodePreview(projectId: projectId, threadId: thread?.id, forceRestart: true)
                                }
                            }
                            .anymorphButton(size: .md, appearance: .solid)
                        }
                    }
                }
                .padding(16)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(AnymorphColor.bgBase)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func serverLogsDrawer(projectId: String, managedSession: CodePreviewSession?) -> some View {
        let text = serverLogsText.isEmpty ? (managedSession?.logs ?? "") : serverLogsText
        return VStack(spacing: 0) {
            AnymorphDivider()
            HStack(spacing: 6) {
                Text(L("Server Logs"))
                    .anymorphText(.caption, weight: .emphasis, color: AnymorphColor.fgSecondary)
                Spacer(minLength: 4)
                iconButton("arrow.clockwise", help: L("Refresh")) {
                    Task {
                        if let res = await state.fetchManagedCodePreviewLogs(projectId: projectId, sessionId: managedSession?.id) {
                            serverLogsText = res.logs
                        }
                    }
                }
                iconButton("xmark", help: L("Close")) {
                    withAnimation(AnymorphMotion.fast) { isServerLogsOpen = false }
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 6)
            ScrollView {
                Text(text.isEmpty ? L("No output yet.") : text)
                    .anymorphText(.caption, weight: .base, color: AnymorphColor.fgSecondary, monospaced: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .textSelection(.enabled)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 8)
            }
            .frame(maxHeight: 160)
            .background(AnymorphColor.bgSubtle)
        }
        .background(AnymorphColor.bgBase)
    }

    // MARK: Console drawer

    private func consoleDrawer(projectId: String) -> some View {
        let entries = state.codePreviewConsoleEntries(projectId: projectId, threadId: thread?.id)
        let errors = entries.filter { $0.level == .error }.count
        let warnings = entries.filter { $0.level == .warning }.count
        let network = entries.filter { $0.level == .network }.count
        return VStack(spacing: 0) {
            AnymorphDivider()
            HStack(spacing: 6) {
                Button {
                    withAnimation(AnymorphMotion.fast) { isConsoleOpen.toggle() }
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: isConsoleOpen ? "chevron.down" : "chevron.up")
                            .font(.system(size: 9, weight: .semibold))
                            .foregroundStyle(AnymorphColor.fgQuaternary)
                        Text(L("Console · Network"))
                            .anymorphText(.caption, weight: .emphasis, color: AnymorphColor.fgSecondary)
                            .lineLimit(1)
                            .truncationMode(.tail)
                        if errors > 0 { AnymorphBadge(L("Errors %@", errors)) }
                        if warnings > 0 { AnymorphBadge(L("Warnings %@", warnings)) }
                        if network > 0 { AnymorphBadge(L("Network %@", network)) }
                        Spacer(minLength: 4)
                    }
                    .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.morphPlain)

                if isConsoleOpen {
                    Button(L("Clear")) { state.clearPreviewConsoleEntries(projectId: projectId, threadId: thread?.id) }
                        .anymorphButton(size: .inline, appearance: .ghost)
                        .fixedSize()
                        .disabled(entries.isEmpty)
                }
                ViewThatFits(in: .horizontal) {
                    Button(L("Send Errors to Agent")) { sendErrorsToAgent(entries: entries) }
                        .anymorphButton(size: .inline, appearance: .light)
                        .fixedSize()
                    Button {
                        sendErrorsToAgent(entries: entries)
                    } label: {
                        Image(systemName: "arrow.up.forward.circle")
                            .font(.system(size: 12, weight: .medium))
                    }
                    .anymorphButton(size: .inline, appearance: .light, iconOnly: true)
                    .help(L("Send Errors to Agent"))
                }
                .disabled(errors + network + warnings == 0)
                .layoutPriority(1)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 6)

            if isConsoleOpen {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 0) {
                        if entries.isEmpty {
                            Text(L("No console errors or failed requests recorded.__v2"))
                                .anymorphText(.caption, weight: .base, color: AnymorphColor.fgTertiary)
                                .padding(.vertical, 8)
                        }
                        ForEach(entries.reversed()) { entry in
                            consoleRow(entry)
                            AnymorphDivider()
                        }
                    }
                    .padding(.horizontal, 12)
                }
                .frame(maxHeight: 200)
            }
        }
        .background(AnymorphColor.bgBase)
    }

    private func consoleRow(_ entry: CodePreviewConsoleEntry) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Text(Self.levelLabel(entry.level))
                .anymorphText(.caption, weight: entry.level == .error ? .strong : .emphasis, color: entry.level == .error ? AnymorphColor.fgPrimary : AnymorphColor.fgTertiary, monospaced: true)
                .frame(width: 38, alignment: .leading)
            VStack(alignment: .leading, spacing: 2) {
                Text(entry.message)
                    .anymorphText(.caption, weight: .base, color: AnymorphColor.fgPrimary, monospaced: true)
                    .lineLimit(4)
                if let detail = entry.detail, !detail.isEmpty {
                    Text(detail)
                        .anymorphText(.caption, weight: .base, color: AnymorphColor.fgTertiary, monospaced: true)
                        .lineLimit(3)
                }
            }
            .textSelection(.enabled)
            Spacer(minLength: 0)
            Text(entry.timestamp, format: .dateTime.hour().minute().second())
                .anymorphText(.caption, weight: .base, color: AnymorphColor.fgQuaternary, tabular: true)
        }
        .padding(.vertical, 6)
    }

    static func levelLabel(_ level: CodePreviewConsoleEntry.Level) -> String {
        switch level {
        case .error: return "ERR"
        case .warning: return "WARN"
        case .network: return "NET"
        case .log: return "LOG"
        }
    }

    // MARK: Actions

    private func submitURL(projectId: String) {
        guard let url = Self.normalizedURL(urlDraft) else { return }
        isAddressFocused = false
        urlDraft = url.absoluteString
        model.load(url)
        state.updateCodeInspectorTab(tab.id) { $0.url = url.absoluteString; $0.title = nil }
        // The project's first browser remembers its address for non-managed repos.
        let isManagedLocal = state.isLocalCodeProject(projectId)
            && !state.codePreviewPresets(projectId: projectId, threadId: thread?.id).isEmpty
        if !isManagedLocal, state.codeInspectorTabs.tabs(of: .browser).first?.id == tab.id {
            state.codePreviewURLByProject[projectId] = url.absoluteString
        }
    }

    /// The address as typed, with a scheme added: http for local hosts and https otherwise.
    static func normalizedURL(_ raw: String) -> URL? {
        var text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return nil }
        if text.hasPrefix(":") { text = "localhost" + text }
        if !text.contains("://") {
            let isLocal = text.hasPrefix("localhost") || text.hasPrefix("127.") || text.hasPrefix("0.0.0.0") || text.hasPrefix("[::1]")
            text = (isLocal ? "http://" : "https://") + text
        }
        text = text.replacingOccurrences(of: "://0.0.0.0", with: "://localhost")
        text = text.replacingOccurrences(of: "://[::1]", with: "://localhost")
        return URL(string: text)
    }

    private func devScript(projectId: String) -> CodeProjectScript? {
        (state.codeProjectScriptsByProject[projectId] ?? []).first { $0.kind == "dev" }
    }

    private func devSessionKey(projectId: String) -> String? {
        state.codeDevServerTab.map {
            state.codeTerminalSessionKey(forTabId: $0.id, projectId: projectId, threadId: thread?.id)
        }
    }

    private func isDevServerRunning(projectId: String) -> Bool {
        guard let key = devSessionKey(projectId: projectId) else { return false }
        return state.codeTerminalSessions[key]?.running == true
    }

    /// Runs the project's dev script in its own terminal tab, or opens a terminal when the project has none.
    private func startDevServer(projectId: String) {
        let threadId = thread?.id
        guard let script = devScript(projectId: projectId) else {
            state.openNewCodeInspectorTab(.terminal)
            state.showInfo(L("No dev script found, so Terminal was opened. Start the server manually."))
            return
        }
        let tabId = state.openCodeDevServerTab()
        let sessionKey = state.codeTerminalSessionKey(forTabId: tabId, projectId: projectId, threadId: threadId)
        Task {
            await state.ensureCodeTerminalSession(sessionKey: sessionKey, projectId: projectId, threadId: threadId, cols: 120, rows: 30)
            await state.sendCodeTerminalInput(sessionKey: sessionKey, projectId: projectId, data: script.command + "\r")
        }
    }

    private func stopDevServer(projectId: String) {
        guard let tab = state.codeDevServerTab else { return }
        state.closeCodeInspectorTab(tab.id)
    }

    private func captureScreenshot() {
        guard !isCapturing else { return }
        isCapturing = true
        let url = model.currentURL.isEmpty ? urlDraft : model.currentURL
        let threadId = thread?.id
        Task {
            defer { isCapturing = false }
            guard let data = await model.snapshotPNG() else {
                state.showError(L("Failed to capture Preview screenshot."))
                return
            }
            Self.copyImageToClipboard(data)
            state.sendPreviewContextToComposer(text: L("[Preview Screenshot] %@", url), imageData: data, imageName: "preview.png", threadId: threadId)
            state.showInfo(L("Screenshot copied to clipboard and attached to the composer."))
            capturedRecently = true
            Task {
                try? await Task.sleep(for: .seconds(1.5))
                capturedRecently = false
            }
        }
    }

    private static func copyImageToClipboard(_ pngData: Data) {
        #if os(macOS)
        let pb = NSPasteboard.general
        pb.clearContents()
        pb.setData(pngData, forType: .png)
        #else
        if let image = UIImage(data: pngData) {
            UIPasteboard.general.image = image
        }
        #endif
    }

    private func sendErrorsToAgent(entries: [CodePreviewConsoleEntry]) {
        let relevant = entries.filter { $0.level != .log }.suffix(20)
        guard !relevant.isEmpty else { return }
        let url = model.currentURL.isEmpty ? urlDraft : model.currentURL
        let lines = relevant.map { entry -> String in
            var line = "[\(Self.levelLabel(entry.level))] \(entry.message)"
            if let detail = entry.detail, !detail.isEmpty {
                line += "\n    " + detail.replacingOccurrences(of: "\n", with: "\n    ")
            }
            return line
        }
        let text = L("[Preview Console] %1$@\nThe following browser errors and failed requests occurred in the preview. Please investigate and fix them.\n\n```text\n%2$@\n```", url, lines.joined(separator: "\n"))
        state.sendPreviewContextToComposer(text: text, threadId: thread?.id)
    }

    // MARK: Page messages

    private func handleMessage(_ body: [String: Any]) {
        guard let project, let type = body["type"] as? String else { return }
        switch type {
        case "element":
            model.isPickerActive = false
            state.sendPreviewContextToComposer(text: Self.elementContext(body), threadId: thread?.id)
        case "picker":
            model.isPickerActive = (body["active"] as? Bool) ?? false
        case "editing":
            model.isEditingText = (body["active"] as? Bool) ?? false
        default:
            let message = (body["message"] as? String) ?? ""
            guard !message.isEmpty else { return }
            let level: CodePreviewConsoleEntry.Level
            switch body["level"] as? String {
            case "error": level = .error
            case "warning": level = .warning
            case "network": level = .network
            default: level = .log
            }
            let detail = (body["detail"] as? String).flatMap { $0.isEmpty ? nil : $0 }
            state.recordPreviewConsoleEntry(
                projectId: project.id,
                threadId: thread?.id,
                entry: CodePreviewConsoleEntry(level: level, message: message, detail: detail)
            )
        }
    }

    /// The picked element as Markdown for the composer.
    static func elementContext(_ body: [String: Any]) -> String {
        func string(_ key: String) -> String { (body[key] as? String) ?? "" }
        func number(_ key: String) -> Int { (body[key] as? NSNumber)?.intValue ?? 0 }
        var lines = [L("[Preview Element] %@", string("url"))]
        lines.append(L("- Selector: `%@`", string("selector")))
        var identity = L("- Tag: `%@`", string("tagName"))
        if !string("id").isEmpty { identity += ", id: `\(string("id"))`" }
        if !string("className").isEmpty { identity += ", class: `\(string("className"))`" }
        lines.append(identity)
        lines.append(L("- Position & Size: (%1$@, %2$@), %3$@×%4$@", number("x"), number("y"), number("width"), number("height")))
        if !string("text").isEmpty { lines.append(L("- Text: \"%@\"", string("text"))) }
        if !string("html").isEmpty {
            lines.append("")
            lines.append("```html\n\(string("html"))\n```")
        }
        return lines.joined(separator: "\n")
    }
}
