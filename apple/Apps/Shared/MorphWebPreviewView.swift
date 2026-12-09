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
    case desktop
    case tablet
    case mobile

    var id: String { rawValue }

    var title: String {
        switch self {
        case .desktop: return L("Desktop")
        case .tablet: return L("Tablet")
        case .mobile: return L("Mobile")
        }
    }

    /// The fixed page width in points, or nil to fill the pane.
    var width: CGFloat? {
        switch self {
        case .desktop: return nil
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
    private(set) var loadError: String?
    var isPickerActive = false

    /// The address last asked for, so a saved address that comes back unchanged does not load the page twice.
    @ObservationIgnored private(set) var requestedURL = ""
    @ObservationIgnored private weak var webView: WKWebView?
    @ObservationIgnored private var pendingURL: URL?
    @ObservationIgnored private var observations: [NSKeyValueObservation] = []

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
        ]
        if let pendingURL {
            self.pendingURL = nil
            webView.load(URLRequest(url: pendingURL))
        }
    }

    func detach() {
        observations.forEach { $0.invalidate() }
        observations = []
        webView?.stopLoading()
        webView = nil
    }

    private func syncNavigation(from view: WKWebView) {
        canGoBack = view.canGoBack
        canGoForward = view.canGoForward
        isLoading = view.isLoading
        if let url = view.url?.absoluteString, !url.isEmpty, url != "about:blank" {
            currentURL = url
        }
    }

    func load(_ url: URL) {
        requestedURL = url.absoluteString
        loadError = nil
        guard let webView else {
            pendingURL = url
            return
        }
        webView.load(URLRequest(url: url))
    }

    func goBack() { webView?.goBack() }
    func goForward() { webView?.goForward() }

    func reload() {
        loadError = nil
        guard let webView else { return }
        if webView.url == nil, let url = URL(string: requestedURL) {
            webView.load(URLRequest(url: url))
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
    })();
    """#
}

// MARK: - Web View

#if os(macOS)
typealias MorphWebViewRepresentableBase = NSViewRepresentable
#else
typealias MorphWebViewRepresentableBase = UIViewRepresentable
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
        let webView = WKWebView(frame: .zero, configuration: configuration)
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
        coordinator.model.detach()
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

/// The inspector's 프리뷰 tab: the project's dev server in a web view, with navigation, viewport sizes, the dev
/// script, an element picker and screenshots that go to the composer, and a console and network drawer.
struct MorphWebPreviewView: View {
    @Bindable var state: MorphAppState
    let project: CodeProject?
    let thread: CodeThread?

    @Environment(\.openURL) private var openURL
    @State private var model = MorphWebPreviewModel()
    @State private var urlDraft = ""
    @State private var viewport: MorphPreviewViewport = .desktop
    @State private var appearance: MorphPreviewAppearance = .system
    @State private var isConsoleOpen = false
    @State private var isCapturing = false
    @State private var capturedRecently = false
    @Namespace private var viewportNamespace

    static let defaultURL = "http://localhost:3000"
    private static let devServerTabId = "preview-dev-server"

    init(state: MorphAppState, project: CodeProject?, thread: CodeThread?) {
        self.state = state
        self.project = project
        self.thread = thread
    }

    var body: some View {
        if let project {
            content(projectId: project.id)
        } else {
            Text(L("Select a project to open Preview."))
                .anymorphText(.footnote, weight: .base, color: AnymorphColor.fgTertiary)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                .padding(14)
        }
    }

    private func content(projectId: String) -> some View {
        VStack(spacing: 0) {
            navigationBar(projectId: projectId)
            toolsBar(projectId: projectId)
            pageArea
            consoleDrawer(projectId: projectId)
        }
        .task(id: projectId) {
            let initial = resolvedURL(projectId: projectId)
            urlDraft = initial
            if let url = Self.normalizedURL(initial) {
                model.load(url)
            }
        }
        .onChange(of: state.codePreviewURLByProject[projectId]) { _, saved in
            guard let saved, saved != model.requestedURL, let url = Self.normalizedURL(saved) else { return }
            urlDraft = url.absoluteString
            model.load(url)
        }
        .onChange(of: state.codeDetectedPreviewURLByProject[projectId]) { _, detected in
            // A dev server that just printed its address replaces the default until an address is saved.
            guard let detected, state.codePreviewURLByProject[projectId] == nil, let url = Self.normalizedURL(detected) else { return }
            urlDraft = url.absoluteString
            model.load(url)
        }
        .onChange(of: model.currentURL) { _, current in
            if !current.isEmpty { urlDraft = current }
        }
        .onChange(of: viewport) { _, next in
            model.setUserAgent(mobile: next == .mobile)
        }
        .onChange(of: appearance) { _, next in
            model.setAppearance(next)
        }
    }

    // MARK: Bars

    private func navigationBar(projectId: String) -> some View {
        HStack(spacing: 4) {
            iconButton("chevron.left", help: L("Back")) { model.goBack() }
                .disabled(!model.canGoBack)
            iconButton("chevron.right", help: L("Forward")) { model.goForward() }
                .disabled(!model.canGoForward)
            iconButton(model.isLoading ? "xmark" : "arrow.clockwise", help: L("Refresh")) { model.reload() }

            AnymorphTextField(Self.defaultURL, text: $urlDraft, appearance: .outlined) {
                submitURL(projectId: projectId)
            }

            iconButton("arrow.up.right.square", help: L("Open in External Browser")) {
                guard let url = Self.normalizedURL(model.currentURL.isEmpty ? urlDraft : model.currentURL) else { return }
                openURL(url)
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .overlay(alignment: .bottom) { AnymorphDivider() }
    }

    private func viewportIcon(_ preset: MorphPreviewViewport) -> String {
        switch preset {
        case .desktop: return "desktopcomputer"
        case .tablet: return "ipad"
        case .mobile: return "iphone"
        }
    }

    private func toolsBar(projectId: String) -> some View {
        let devRunning = isDevServerRunning(projectId: projectId)
        return ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 5) {
                // The segment control's frame and sliding plate, with an icon for each width.
                HStack(spacing: 2) {
                    ForEach(MorphPreviewViewport.allCases) { preset in
                        let active = viewport == preset
                        Button {
                            guard viewport != preset else { return }
                            viewport = preset
                        } label: {
                            Image(systemName: viewportIcon(preset))
                                .font(.system(size: 11, weight: .medium))
                                .foregroundStyle(active ? AnymorphColor.fgPrimary : AnymorphColor.fgQuaternary)
                                .frame(width: 25, height: 24)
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
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(appearance == .system ? AnymorphColor.fgSecondary : AnymorphColor.fgPrimary)
                }
                .anymorphButton(size: .inline, appearance: appearance == .system ? .ghost : .light, iconOnly: true)
                .help(L("Appearance: %@ (click to switch)", appearance.title))
                .accessibilityLabel(L("Appearance %@", appearance.title))

                Button {
                    if devRunning {
                        stopDevServer(projectId: projectId)
                    } else {
                        startDevServer(projectId: projectId)
                    }
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: devRunning ? "stop.fill" : "play.fill")
                            .font(.system(size: 8, weight: .semibold))
                        Text(devRunning ? L("Stop Dev") : L("Dev"))
                    }
                }
                .anymorphButton(size: .inline, appearance: .light)
                .fixedSize()
                .help(devScript(projectId: projectId).map { "\($0.name): \($0.command)" } ?? L("Open terminal if no dev script is configured"))

                Button {
                    model.setPicker(!model.isPickerActive)
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: "cursorarrow.rays")
                            .font(.system(size: 10.5, weight: .medium))
                        Text(L("Inspect"))
                    }
                }
                .anymorphButton(size: .inline, appearance: model.isPickerActive ? .solid : .light)
                .fixedSize()
                .help(L("Pick a page element to reference in the composer (Esc to cancel)"))
                .accessibilityAddTraits(model.isPickerActive ? .isSelected : [])

                Button {
                    captureScreenshot()
                } label: {
                    if isCapturing {
                        MorphRunningDots(dotSize: 2.0, spacing: 2.0)
                    } else {
                        Image(systemName: capturedRecently ? "checkmark" : "camera")
                            .font(.system(size: 11.5, weight: .medium))
                            .foregroundStyle(capturedRecently ? AnymorphColor.fgPrimary : AnymorphColor.fgSecondary)
                    }
                }
                .anymorphButton(size: .inline, appearance: .ghost, iconOnly: true)
                .disabled(isCapturing)
                .help(L("Copy screenshot to clipboard and attach to composer"))
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
        }
        .overlay(alignment: .bottom) { AnymorphDivider() }
    }

    private func iconButton(_ systemName: String, help: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: systemName)
                .font(.system(size: 11.5, weight: .medium))
                .foregroundStyle(AnymorphColor.fgSecondary)
        }
        .anymorphButton(size: .inline, appearance: .ghost, iconOnly: true)
        .help(help)
    }

    // MARK: Page

    private var pageArea: some View {
        ZStack(alignment: .top) {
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

            if let error = model.loadError {
                VStack(spacing: 8) {
                    Text(L("Unable to load page"))
                        .anymorphText(.footnote, weight: .strong, color: AnymorphColor.fgPrimary)
                    Text(error)
                        .anymorphText(.caption, weight: .base, color: AnymorphColor.fgTertiary)
                        .multilineTextAlignment(.center)
                    Text(L("Make sure your dev server is running."))
                        .anymorphText(.caption, weight: .base, color: AnymorphColor.fgTertiary)
                    Button(L("Retry")) { model.reload() }
                        .anymorphButton(size: .md, appearance: .light)
                }
                .padding(16)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(AnymorphColor.bgBase)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    // MARK: Console drawer

    private func consoleDrawer(projectId: String) -> some View {
        let entries = state.codePreviewConsoleByProject[projectId] ?? []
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
                        Text(L("Console & Network"))
                            .anymorphText(.caption, weight: .emphasis, color: AnymorphColor.fgSecondary)
                            .lineLimit(1)
                            .fixedSize()
                        if errors > 0 { AnymorphBadge(L("Errors %@", errors)) }
                        if warnings > 0 { AnymorphBadge(L("Warnings %@", warnings)) }
                        if network > 0 { AnymorphBadge(L("Network %@", network)) }
                        Spacer(minLength: 4)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.morphPlain)

                if isConsoleOpen {
                    Button(L("Clear")) { state.clearPreviewConsoleEntries(projectId: projectId) }
                        .anymorphButton(size: .inline, appearance: .ghost)
                        .disabled(entries.isEmpty)
                }
                Button(L("Send errors to agent")) { sendErrorsToAgent(entries: entries) }
                    .anymorphButton(size: .inline, appearance: .light)
                    .fixedSize()
                    .disabled(errors + network + warnings == 0)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 6)

            if isConsoleOpen {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 0) {
                        if entries.isEmpty {
                            Text(L("No console errors or failed requests recorded."))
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

    private func resolvedURL(projectId: String) -> String {
        state.codePreviewURLByProject[projectId] ?? state.codeDetectedPreviewURLByProject[projectId] ?? Self.defaultURL
    }

    private func submitURL(projectId: String) {
        guard let url = Self.normalizedURL(urlDraft) else { return }
        urlDraft = url.absoluteString
        model.load(url)
        state.codePreviewURLByProject[projectId] = url.absoluteString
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

    private func devSessionKey(projectId: String) -> String {
        state.codeTerminalKey(projectId: projectId, threadId: thread?.id) + "#" + Self.devServerTabId
    }

    private func isDevServerRunning(projectId: String) -> Bool {
        let hasTab = state.terminalTabs(projectId: projectId, threadId: thread?.id).contains { $0.id == Self.devServerTabId }
        return hasTab && state.codeTerminalSessions[devSessionKey(projectId: projectId)]?.running == true
    }

    /// Runs the project's dev script in its own terminal tab, or opens the terminal when the project has none.
    private func startDevServer(projectId: String) {
        let threadId = thread?.id
        guard let script = devScript(projectId: projectId) else {
            state.codeInspectorSection = .terminal
            state.showInfo(L("No dev script found, so Terminal was opened. Start the server manually."))
            return
        }
        let scope = state.codeTerminalKey(projectId: projectId, threadId: threadId)
        let sessionKey = devSessionKey(projectId: projectId)
        var tabs = state.terminalTabs(projectId: projectId, threadId: threadId)
        if !tabs.contains(where: { $0.id == Self.devServerTabId }) {
            tabs.append(CodeTerminalTab(id: Self.devServerTabId, title: L("Dev Server"), sessionKey: sessionKey))
            state.codeTerminalTabsByScope[scope] = tabs
        }
        Task {
            await state.ensureCodeTerminalSession(sessionKey: sessionKey, projectId: projectId, threadId: threadId, cols: 120, rows: 30)
            await state.sendCodeTerminalInput(sessionKey: sessionKey, projectId: projectId, data: script.command + "\r")
        }
    }

    private func stopDevServer(projectId: String) {
        let threadId = thread?.id
        Task { await state.closeTerminalTab(Self.devServerTabId, projectId: projectId, threadId: threadId) }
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
            state.recordPreviewConsoleEntry(projectId: project.id, entry: CodePreviewConsoleEntry(level: level, message: message, detail: detail))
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
