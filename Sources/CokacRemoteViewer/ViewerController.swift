import AppKit
import WebKit

final class ViewerController: NSObject, WKNavigationDelegate, WKUIDelegate, WKDownloadDelegate, NSWindowDelegate {
    let window: NSWindow
    let webView: WKWebView
    private(set) var currentURL: URL?
    static private(set) weak var focused: ViewerController?
    var onClose: ((ViewerController) -> Void)?
    private let sessionID = UUID().uuidString.prefix(8)
    private var remoteShowing = false
    private var closed = false

    private func setRemoteShowing(_ value: Bool) {
        if #available(macOS 14, *), remoteShowing != value {
            // Keep WebRTC timers running when another remote window covers this one.
            webView.configuration.preferences.inactiveSchedulingPolicy = value ? .none : .throttle
        }
        remoteShowing = value
        if Self.focused === self { KeyCapture.shared.setRemoteShowing(value) }
    }

    func windowWillClose(_ notification: Notification) {
        closed = true
        updateViewerFocus()
        webView.stopLoading()
        onClose?(self)
    }
    private var showingError = false
    /// The host's sign-in form is on screen (reported by the page bridge).
    private var loginShowing = false
    private var fullscreenObservation: NSKeyValueObservation?
    private var lastContentProcessExit: TimeInterval?

    override init() {
        let config = WKWebViewConfiguration()
        config.mediaTypesRequiringUserActionForPlayback = []
        config.preferences.isElementFullscreenEnabled = true
        config.preferences.javaScriptCanOpenWindowsAutomatically = false
        config.websiteDataStore = .default()

        let frame = NSRect(x: 0, y: 0, width: 1440, height: 900)
        webView = WKWebView(frame: frame, configuration: config)
        window = NSWindow(contentRect: frame,
                          styleMask: [.titled, .closable, .miniaturizable, .resizable],
                          backing: .buffered, defer: false)
        super.init()

        let bridge = PageBridge(owner: self)
        let content = config.userContentController
        content.add(bridge, name: PageBridge.stateHandler)
        content.add(bridge, name: PageBridge.clipboardHandler)
        content.add(bridge, name: PageBridge.statsHandler)
        content.addScriptMessageHandler(bridge, contentWorld: .page, name: PageBridge.clipboardReadHandler)
        content.addUserScript(WKUserScript(source: StreamMonitor.script,
                                           injectionTime: .atDocumentStart, forMainFrameOnly: true))
        content.addUserScript(WKUserScript(source: PageBridge.clipboardScript,
                                           injectionTime: .atDocumentStart, forMainFrameOnly: true))
        content.addUserScript(WKUserScript(source: PageBridge.stateScript,
                                           injectionTime: .atDocumentEnd, forMainFrameOnly: true))

        webView.navigationDelegate = self
        webView.uiDelegate = self
        webView.allowsBackForwardNavigationGestures = false
        webView.allowsMagnification = false
        // Safari's Web Inspector can attach only when asked for:
        //   defaults write com.cokacdir.cokacremote.viewer WebInspector -bool YES
        if #available(macOS 13.3, *) {
            webView.isInspectable = UserDefaults.standard.bool(forKey: "WebInspector")
        }

        window.title = "CokacRemote Viewer"
        window.contentView = webView
        window.delegate = self
        window.isReleasedWhenClosed = false
        window.collectionBehavior.insert(.fullScreenPrimary)
        window.center()
        _ = window.setFrameAutosaveName("CokacRemoteViewerWindow")

        fullscreenObservation = webView.observe(\.fullscreenState, options: [.new]) { [weak self] webView, _ in
            Log.write("element full screen state=\(webView.fullscreenState.rawValue) (0 none, 1 entering, 2 in, 3 exiting), window=\(webView.window?.className ?? "nil") key=\(webView.window?.isKeyWindow ?? false)")
            DispatchQueue.main.async { self?.updateViewerFocus() }
        }

        // Any window of the app: in element full screen the web view sits in WebKit's window.
        let center = NotificationCenter.default
        for name in [NSWindow.didBecomeKeyNotification, NSWindow.didResignKeyNotification,
                     NSWindow.didMiniaturizeNotification, NSWindow.didDeminiaturizeNotification] {
            center.addObserver(self, selector: #selector(windowFocusChanged(_:)), name: name, object: nil)
        }
    }

    @objc private func windowFocusChanged(_ notification: Notification) {
        updateViewerFocus()
        // Once more after AppKit has settled which window is key.
        DispatchQueue.main.async { [weak self] in self?.updateViewerFocus() }
    }

    /// Keys are captured only while the window showing the page is the key window.
    private func updateViewerFocus() {
        let key = window.isKeyWindow || webView.window?.isKeyWindow == true
        let capture = KeyCapture.shared
        if key && !window.isMiniaturized && !closed {
            guard Self.focused !== self else { return }
            // Release held keys through the previous page before rerouting input.
            capture.setViewerFocused(false)
            Self.focused = self
            capture.setRemoteShowing(remoteShowing)
            capture.setViewerFocused(true)
        } else if Self.focused === self {
            capture.setViewerFocused(false)
            Self.focused = nil
            capture.setRemoteShowing(false)
        }
    }

    /// The window the page is in: WebKit's own window during element full screen.
    private var pageWindow: NSWindow { webView.window ?? window }

    /// Opens a link that leaves the host in the default browser. Web links only: the page
    /// must not be able to start other apps or open local files through their URL schemes.
    private func openExternally(_ url: URL) {
        guard let scheme = url.scheme?.lowercased(), scheme == "https" || scheme == "http" else {
            Log.write("external link not opened: scheme=\(url.scheme ?? "none")")
            return
        }
        _ = NSWorkspace.shared.open(url)
    }

    func windowWillEnterFullScreen(_ notification: Notification) { Log.write("window will enter full screen") }
    func windowDidEnterFullScreen(_ notification: Notification) { Log.write("window did enter full screen") }
    func windowDidFailToEnterFullScreen(_ window: NSWindow) { Log.write("window failed to enter full screen") }
    func windowWillExitFullScreen(_ notification: Notification) { Log.write("window will exit full screen") }
    func windowDidExitFullScreen(_ notification: Notification) { Log.write("window did exit full screen") }
    func windowDidBecomeKey(_ notification: Notification) {
        Log.write("viewer window became key")
        // Coming back from another app, put the caret back in the sign-in field.
        if loginShowing { focusLoginField() }
    }
    func windowDidResignKey(_ notification: Notification) { Log.write("viewer window resigned key") }

    func windowDidChangeOcclusionState(_ notification: Notification) {
        Log.write("viewer visible=\(window.occlusionState.contains(.visible)) minimized=\(window.isMiniaturized)")
    }

    // MARK: - Public

    func showWindow() {
        if window.isMiniaturized { window.deminiaturize(nil) }
        pageWindow.makeKeyAndOrderFront(nil)
        pageWindow.makeFirstResponder(webView)
        updateViewerFocus()
    }

    func load(_ url: URL) {
        currentURL = url
        RecentHosts.add(url)
        setRemoteShowing(false)
        window.title = "CokacRemote Viewer — " + (url.host ?? url.absoluteString)
        webView.load(URLRequest(url: url))
        window.makeFirstResponder(webView)
    }

    func reload() {
        if let currentURL {
            load(currentURL)
        } else {
            if let url = Self.promptConnect() { load(url) }
        }
    }

    func evaluate(_ script: String) {
        webView.evaluateJavaScript(script, completionHandler: nil)
    }

    /// Performs a real paste in the page so the viewer receives a native `paste` event
    /// with this Mac's clipboard (its Cmd+V clipboard sync waits for that event).
    func pasteFromLocalClipboard() {
        // In WebKit element full screen the web view lives in another window, so use its own.
        guard Self.focused === self, pageWindow.isKeyWindow, remoteShowing else { return }
        if let host = webView.window {
            let responder = host.firstResponder as? NSView
            if responder == nil || !(responder === webView || responder!.isDescendant(of: webView)) {
                host.makeFirstResponder(webView)
            }
        }
        NSApp.sendAction(#selector(NSText.paste(_:)), to: nil, from: nil)
    }

    /// Shows a line under the window title only when the app cannot keep its promise that
    /// every key goes to the host: no permission, or another app holding Secure Event Input
    /// (this app switches its own off; under another app's, a global shortcut registered by
    /// a third app can still act on this Mac). The other states are not announced.
    func showCaptureState(_ status: KeyCapture.Status) {
        switch status {
        case .needsPermission:
            window.subtitle = "⚠︎ 손쉬운 사용 권한 필요 — 권한을 켜면 연결됩니다"
        case .secureInputBlocked:
            let holder = KeyCapture.shared.secureInputHolder ?? "다른 앱"
            window.subtitle = "⚠︎ \(holder)이(가) 보안 입력을 켜 둠 — 이 Mac의 전역 단축키가 먼저 동작할 수 있음"
        case .armed, .localScreen, .released, .inactive:
            window.subtitle = ""
        }
    }

    /// Accepts "my-mac.tailnet.ts.net", "my-mac.tailnet.ts.net:7443" or a full URL.
    static func normalize(_ raw: String) -> URL? {
        var text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return nil }
        if !text.contains("://") { text = "https://" + text }
        guard var components = URLComponents(string: text),
              let scheme = components.scheme?.lowercased(),
              scheme == "https" || scheme == "http",
              let host = components.host, !host.isEmpty else { return nil }
        if components.port == nil && scheme == "https" { components.port = 7443 }
        if components.path.isEmpty { components.path = "/" }
        return components.url
    }

    static func promptConnect() -> URL? {
        let alert = NSAlert()
        alert.messageText = "CokacRemote 호스트에 연결"
        alert.informativeText = "호스트 주소를 입력하세요.\n예: my-mac.your-tailnet.ts.net (포트를 생략하면 :7443)"
        let field = NSComboBox(frame: NSRect(x: 0, y: 0, width: 420, height: 26))
        field.addItems(withObjectValues: RecentHosts.list)
        field.stringValue = RecentHosts.list.first ?? ""
        field.completes = true
        alert.accessoryView = field
        alert.addButton(withTitle: "연결")
        alert.addButton(withTitle: "취소")
        alert.window.initialFirstResponder = field

        KeyCapture.shared.beginSuspend("connect prompt")
        let response = alert.runModal()
        KeyCapture.shared.endSuspend("connect prompt")
        guard response == .alertFirstButtonReturn else { return nil }

        guard let url = Self.normalize(field.stringValue) else {
            let error = NSAlert()
            error.messageText = "주소를 이해하지 못했습니다"
            error.informativeText = field.stringValue
            KeyCapture.shared.beginSuspend("bad address alert")
            error.runModal()
            KeyCapture.shared.endSuspend("bad address alert")
            return promptConnect()
        }
        return url
    }

    // MARK: - Page bridge

    func handleBridgeMessage(_ message: WKScriptMessage) {
        guard message.frameInfo.isMainFrame, isCurrentOrigin(message.frameInfo.securityOrigin),
              let body = message.body as? [String: Any] else { return }
        switch message.name {
        case PageBridge.stateHandler:
            if let remote = body["remote"] as? Bool {
                setRemoteShowing(remote)
            }
            let login = body["login"] as? Bool == true
            let wasLogin = loginShowing
            loginShowing = login
            if login { focusLoginField() } else if wasLogin { leaveLoginField() }
        case PageBridge.clipboardHandler:
            guard Self.focused === self, KeyCapture.shared.remoteInFront else { return }
            if let text = body["text"] as? String, text.utf8.count <= 16 * 1024 * 1024 {
                let pasteboard = NSPasteboard.general
                pasteboard.clearContents()
                pasteboard.setString(text, forType: .string)
            }
        case PageBridge.statsHandler:
            if let line = body["line"] as? String { Log.write("stream [\(sessionID)] " + String(line.prefix(1200))) }
        default:
            break
        }
    }

    /// The password form is the one place the page needs real keyboard focus (on the
    /// remote screen keys are injected as events). Hand the keyboard to the web view
    /// again so WebKit treats the page as focused, then focus the field.
    private func focusLoginField() {
        let host = webView.window ?? window
        let responder = host.firstResponder.map { String(describing: type(of: $0)) } ?? "nil"
        let before = "key=\(host.isKeyWindow) main=\(host.isMainWindow) appActive=\(NSApp.isActive) responder=\(responder)"
        guard host.isKeyWindow else { return }
        host.makeFirstResponder(nil)
        let accepted = host.makeFirstResponder(webView)
        webView.evaluateJavaScript(PageBridge.focusLoginScript) { result, error in
            let page = (result as? String) ?? error.map { "error: \($0.localizedDescription)" } ?? "no result"
            Log.write("login form shown: \(before) webViewFirstResponder=\(accepted) page[\(page)]")
        }
    }

    /// The sign-in form is gone: take focus off the password field. WebKit can still leave
    /// Secure Event Input on after that (it did until the app was switched away from and
    /// back), so KeyCapture switches this process's own off once the remote screen is up.
    private func leaveLoginField() {
        webView.evaluateJavaScript(PageBridge.blurLoginScript, completionHandler: nil)
    }

    /// True for a message from the main frame of the host page this window is connected to.
    func isConnectedHostPage(_ message: WKScriptMessage) -> Bool {
        message.frameInfo.isMainFrame && isCurrentOrigin(message.frameInfo.securityOrigin)
    }

    /// This Mac's clipboard as plain text, for the host page's clipboard sync. Only the
    /// length is logged, never the text. Nil while the remote screen is not in front: what
    /// is copied in other apps while the viewer is in the background stays on this Mac.
    func localClipboardText() -> String? {
        guard Self.focused === self, KeyCapture.shared.remoteInFront else {
            Log.write("clipboard read by page: refused, remote screen not in front")
            return nil
        }
        let text = NSPasteboard.general.string(forType: .string) ?? ""
        guard text.utf8.count <= 16 * 1024 * 1024 else {
            Log.write("clipboard read by page: text too large, returned empty")
            return ""
        }
        Log.write("clipboard read by page: \(text.utf8.count) bytes")
        return text
    }

    private func isCurrentOrigin(_ origin: WKSecurityOrigin) -> Bool {
        guard let currentURL, let scheme = currentURL.scheme?.lowercased(),
              let host = currentURL.host?.lowercased() else { return false }
        let defaultPort = scheme == "https" ? 443 : 80
        let originPort = origin.port == 0 ? defaultPort : origin.port
        return origin.`protocol`.lowercased() == scheme
            && origin.host.lowercased() == host
            && originPort == (currentURL.port ?? defaultPort)
    }

    // MARK: - Navigation policy

    private func isSameOrigin(_ url: URL) -> Bool {
        guard let currentURL else { return true }
        func port(_ u: URL) -> Int { u.port ?? (u.scheme?.lowercased() == "https" ? 443 : 80) }
        return url.scheme?.lowercased() == currentURL.scheme?.lowercased()
            && url.host?.lowercased() == currentURL.host?.lowercased()
            && port(url) == port(currentURL)
    }

    func webView(_ webView: WKWebView, decidePolicyFor navigationAction: WKNavigationAction,
                 decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
        if navigationAction.shouldPerformDownload {
            decisionHandler(.download)
            return
        }
        guard let url = navigationAction.request.url else {
            decisionHandler(.allow)
            return
        }
        let scheme = url.scheme?.lowercased() ?? ""
        if scheme == "about" || scheme == "blob" || scheme == "data" || isSameOrigin(url) {
            decisionHandler(.allow)
            return
        }
        // Anything leaving the host opens in the default browser instead of replacing the session.
        if navigationAction.targetFrame?.isMainFrame ?? true {
            openExternally(url)
            decisionHandler(.cancel)
            return
        }
        decisionHandler(.allow)
    }

    func webView(_ webView: WKWebView, decidePolicyFor navigationResponse: WKNavigationResponse,
                 decisionHandler: @escaping (WKNavigationResponsePolicy) -> Void) {
        if let http = navigationResponse.response as? HTTPURLResponse,
           let disposition = http.value(forHTTPHeaderField: "Content-Disposition"),
           disposition.lowercased().hasPrefix("attachment") {
            decisionHandler(.download)
            return
        }
        decisionHandler(navigationResponse.canShowMIMEType ? .allow : .download)
    }

    func webView(_ webView: WKWebView, navigationAction: WKNavigationAction, didBecome download: WKDownload) {
        download.delegate = self
    }

    func webView(_ webView: WKWebView, navigationResponse: WKNavigationResponse, didBecome download: WKDownload) {
        download.delegate = self
    }

    func webView(_ webView: WKWebView, didStartProvisionalNavigation navigation: WKNavigation!) {
        Log.write("navigation started: \(webView.url?.host ?? "?")")
        loginShowing = false
        setRemoteShowing(false)
    }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        showLoadError(error)
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        showLoadError(error)
    }

    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        setRemoteShowing(false)
        let now = ProcessInfo.processInfo.systemUptime
        let again = lastContentProcessExit.map { now - $0 < 15 } ?? false
        lastContentProcessExit = now
        guard !again else {
            // Twice in a row: ask instead of reloading in a loop.
            Log.write("web content process terminated again, not reloading")
            showLoadError(NSError(domain: "CokacRemoteViewer", code: 1, userInfo: [
                NSLocalizedDescriptionKey: "페이지를 표시하는 프로세스가 연달아 종료되었습니다.",
            ]))
            return
        }
        Log.write("web content process terminated, reloading")
        reload()
    }

    private func showLoadError(_ error: Error) {
        let nsError = error as NSError
        // Cancelled loads and navigations turned into downloads are not failures.
        if nsError.domain == NSURLErrorDomain && nsError.code == NSURLErrorCancelled { return }
        if nsError.domain == "WebKitErrorDomain" && nsError.code == 102 { return }
        Log.write("load error: \(nsError.domain) \(nsError.code) \(nsError.localizedDescription)")
        guard !showingError else { return }
        showingError = true
        defer { showingError = false }
        setRemoteShowing(false)

        let alert = NSAlert()
        alert.messageText = "호스트에 연결하지 못했습니다"
        alert.informativeText = (currentURL?.absoluteString ?? "") + "\n\n" + error.localizedDescription
        alert.addButton(withTitle: "다시 시도")
        alert.addButton(withTitle: "다른 주소…")
        alert.addButton(withTitle: "닫기")
        KeyCapture.shared.beginSuspend("load error alert")
        let response = alert.runModal()
        KeyCapture.shared.endSuspend("load error alert")
        switch response {
        case .alertFirstButtonReturn: reload()
        case .alertSecondButtonReturn: if let url = Self.promptConnect() { load(url) }
        default: break
        }
    }

    // MARK: - Downloads (host → this Mac file transfer)

    func download(_ download: WKDownload, decideDestinationUsing response: URLResponse,
                  suggestedFilename: String, completionHandler: @escaping (URL?) -> Void) {
        let directory = FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask)[0]
        var name = (suggestedFilename as NSString).lastPathComponent
        if name.isEmpty || name == "." || name == ".." { name = "download" }
        let base = (name as NSString).deletingPathExtension
        let ext = (name as NSString).pathExtension
        var destination = directory.appendingPathComponent(name)
        var counter = 1
        while FileManager.default.fileExists(atPath: destination.path) {
            counter += 1
            let candidate = ext.isEmpty ? "\(base) \(counter)" : "\(base) \(counter).\(ext)"
            destination = directory.appendingPathComponent(candidate)
        }
        completionHandler(destination)
    }

    func downloadDidFinish(_ download: WKDownload) {
        _ = NSApp.requestUserAttention(.informationalRequest)
    }

    func download(_ download: WKDownload, didFailWithError error: Error, resumeData: Data?) {
        NSSound.beep()
    }

    // MARK: - UI delegate

    func webView(_ webView: WKWebView, createWebViewWith configuration: WKWebViewConfiguration,
                 for navigationAction: WKNavigationAction, windowFeatures: WKWindowFeatures) -> WKWebView? {
        if let url = navigationAction.request.url {
            openExternally(url)
        }
        return nil
    }

    func webView(_ webView: WKWebView, runJavaScriptAlertPanelWithMessage message: String,
                 initiatedByFrame frame: WKFrameInfo, completionHandler: @escaping () -> Void) {
        let alert = NSAlert()
        alert.messageText = message
        KeyCapture.shared.beginSuspend("page alert")
        alert.beginSheetModal(for: pageWindow) { _ in
            KeyCapture.shared.endSuspend("page alert")
            completionHandler()
        }
    }

    func webView(_ webView: WKWebView, runJavaScriptConfirmPanelWithMessage message: String,
                 initiatedByFrame frame: WKFrameInfo, completionHandler: @escaping (Bool) -> Void) {
        let alert = NSAlert()
        alert.messageText = message
        alert.addButton(withTitle: "확인")
        alert.addButton(withTitle: "취소")
        KeyCapture.shared.beginSuspend("page confirm")
        alert.beginSheetModal(for: pageWindow) { response in
            KeyCapture.shared.endSuspend("page confirm")
            completionHandler(response == .alertFirstButtonReturn)
        }
    }

    func webView(_ webView: WKWebView, runOpenPanelWith parameters: WKOpenPanelParameters,
                 initiatedByFrame frame: WKFrameInfo, completionHandler: @escaping ([URL]?) -> Void) {
        let panel = NSOpenPanel()
        panel.allowsMultipleSelection = parameters.allowsMultipleSelection
        panel.canChooseDirectories = parameters.allowsDirectories
        panel.canChooseFiles = true
        KeyCapture.shared.beginSuspend("file open panel")
        panel.begin { response in
            KeyCapture.shared.endSuspend("file open panel")
            completionHandler(response == .OK ? panel.urls : nil)
        }
    }
}

/// Messages from the viewer page. Held strongly by WKUserContentController, so it only
/// keeps a weak reference back to the controller.
final class PageBridge: NSObject, WKScriptMessageHandler, WKScriptMessageHandlerWithReply {
    static let stateHandler = "trvState"
    static let clipboardHandler = "trvClipboard"
    static let clipboardReadHandler = "trvClipboardRead"
    static let statsHandler = "trvStats"

    weak var owner: ViewerController?

    init(owner: ViewerController) {
        self.owner = owner
    }

    func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
        owner?.handleBridgeMessage(message)
    }

    /// The page asking for this Mac's clipboard text (see `clipboardScript`).
    func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage,
                               replyHandler: @escaping (Any?, String?) -> Void) {
        guard message.name == Self.clipboardReadHandler, let owner, owner.isConnectedHostPage(message) else {
            replyHandler(nil, "NotAllowedError")
            return
        }
        guard let text = owner.localClipboardText() else {
            replyHandler(nil, "NotAllowedError")
            return
        }
        replyHandler(text, nil)
    }

    /// Reports whether the remote screen is in front: the viewer is shown and the
    /// access-token form (Direct Network passcode, the page's only text field) is not up.
    /// Only then is the keyboard captured; the settings panel stays captured too.
    static let stateScript = """
    (function () {
      var last = null;
      function shown(el) { return !!el && !el.hidden; }
      function report() {
        var viewer = document.getElementById('viewer');
        var connection = document.getElementById('connection');
        var auth = document.getElementById('authForm');
        var login = shown(connection) && shown(auth);
        var remote = shown(viewer) && !login;
        var state = remote + ':' + login;
        if (state === last) return;
        last = state;
        try { window.webkit.messageHandlers.trvState.postMessage({ remote: remote, login: login }); } catch (e) {}
      }
      // Focus diagnostics for the password field. Never the typed text.
      function note(line) {
        try { window.webkit.messageHandlers.trvStats.postMessage({ line: 'login ' + line }); } catch (e) {}
      }
      function where() {
        var a = document.activeElement;
        return 'active=' + (a ? (a.id || a.tagName) : 'none') + ' hasFocus=' + document.hasFocus();
      }
      ['mousedown', 'click'].forEach(function (name) {
        window.addEventListener(name, function (e) {
          if (!e.target || e.target.id !== 'authToken') return;
          note(name + ' prevented=' + e.defaultPrevented + ' ' + where());
          if (name === 'mousedown') setTimeout(function () { note('after mousedown ' + where()); }, 100);
        });
      });
      ['focus', 'blur'].forEach(function (name) {
        document.addEventListener(name, function (e) {
          if (e.target && e.target.id === 'authToken') note(name + ' ' + where());
        }, true);
      });
      // The host page keeps a hidden text field for touch keyboards and resets its caret
      // whenever input is released, for example when this window loses focus. In WebKit,
      // setSelectionRange() on a field that is not focused moves focus to it, so after one
      // switch away the hidden field held the focus and took it back on every click: the
      // sign-in field could no longer be typed into. Leave the caret alone unless the
      // field really is the focused one.
      (function () {
        var field = document.getElementById('softKeyboard');
        if (!field || typeof field.setSelectionRange !== 'function') return;
        var original = field.setSelectionRange;
        field.setSelectionRange = function () {
          if (document.activeElement !== field) return;
          return original.apply(field, arguments);
        };
      })();
      report();
      new MutationObserver(report).observe(document.documentElement, {
        subtree: true, attributes: true, attributeFilter: ['hidden']
      });
    })();
    """

    /// Focuses the password field and reports what the page thinks about focus.
    static let focusLoginScript = """
    (function () {
      var f = document.getElementById('authToken');
      if (!f) return 'no field';
      f.focus();
      var a = document.activeElement, style = getComputedStyle(f);
      return 'active=' + (a ? (a.id || a.tagName) : 'none') + ' hasFocus=' + document.hasFocus() +
        ' disabled=' + f.disabled + ' readOnly=' + f.readOnly + ' inert=' + !!f.closest('[inert]') +
        ' userSelect=' + style.webkitUserSelect + ' pointerEvents=' + style.pointerEvents;
    })()
    """

    /// Takes focus off the password field once the sign-in form is gone.
    static let blurLoginScript = """
    (function () {
      var f = document.getElementById('authToken');
      if (f && document.activeElement === f) f.blur();
    })()
    """

    /// Routes the page's clipboard access through the app instead of WebKit.
    ///
    /// Writing: keys reach the page as synthetic events, which WebKit does not count as a
    /// user gesture, so `writeText` would be refused.
    ///
    /// Reading: when the host's clipboard changes, the page reads this Mac's clipboard to
    /// compare. WebKit answers a scripted read by showing a small "Paste" button and
    /// blocking the whole page until it is clicked: the picture and the page's timers
    /// stop while decoding carries on, and with every key going to the host the button
    /// cannot be dismissed from the keyboard. So `readText` asks the app, and `read` is
    /// removed so the page falls back to `readText`. Pasting with Cmd+V is unaffected; it
    /// is a real paste event that carries images and files.
    static let clipboardScript = """
    (function () {
      var handlers = window.webkit && window.webkit.messageHandlers;
      if (!handlers || !handlers.trvClipboard) return;
      var writeText = function (text) {
        handlers.trvClipboard.postMessage({ text: String(text) });
        return Promise.resolve();
      };
      var readText = function () {
        if (!handlers.trvClipboardRead) return Promise.reject(new DOMException('Clipboard read is not available', 'NotAllowedError'));
        return handlers.trvClipboardRead.postMessage({}).then(function (text) {
          return typeof text === 'string' ? text : '';
        });
      };
      try {
        if (navigator.clipboard) {
          Object.defineProperty(navigator.clipboard, 'writeText', { value: writeText, configurable: true });
          Object.defineProperty(navigator.clipboard, 'readText', { value: readText, configurable: true });
          Object.defineProperty(navigator.clipboard, 'read', { value: undefined, configurable: true });
        } else {
          Object.defineProperty(navigator, 'clipboard', { value: { writeText: writeText, readText: readText }, configurable: true });
        }
      } catch (e) {}
    })();
    """
}
