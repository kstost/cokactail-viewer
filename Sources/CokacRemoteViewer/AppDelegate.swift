import AppKit
import ApplicationServices

final class AppDelegate: NSObject, NSApplicationDelegate {
    private let library = Library()
    private var viewers: [ViewerController] = []
    private var viewer: ViewerController? { ViewerController.focused }
    private let savedMenu = NSMenu(title: "저장한 호스트")

    private func newViewer() -> ViewerController {
        let next = ViewerController()
        next.onClose = { [weak self] closed in
            self?.viewers.removeAll { $0 === closed }
        }
        if let previous = viewers.last {
            let frame = previous.window.frame
            next.window.cascadeTopLeft(from: NSPoint(x: frame.minX, y: frame.maxY))
        }
        viewers.append(next)
        next.showWindow()
        return next
    }

    private func openHost(_ url: URL) {
        guard KeyCapture.shared.tapInstalled else { showPermissionGate(); return }
        if let existing = viewers.first(where: { $0.currentURL == url }) {
            existing.showWindow()
            return
        }
        let target = viewers.first { $0.currentURL == nil } ?? newViewer()
        target.showWindow()
        target.load(url)
    }

    private func updateSavedMenu() {
        savedMenu.removeAllItems()
        for computer in library.computers {
            let item = savedMenu.addItem(withTitle: computer.name, action: #selector(openSaved(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = computer.address
            item.toolTip = computer.address
        }
    }

    @objc private func openSaved(_ sender: NSMenuItem) {
        if let address = sender.representedObject as? String, let url = URL(string: address) {
            openHost(url)
        }
    }

    @objc private func saveCurrent(_ sender: Any?) {
        guard let url = viewer?.currentURL, let origin = RecentHosts.origin(url) else { return }
        let existing = library.computers.first { $0.address == origin }
        let alert = NSAlert()
        alert.messageText = "호스트 저장"
        alert.informativeText = origin
        let field = NSTextField(string: existing?.name ?? url.host ?? "")
        field.frame.size = NSSize(width: 420, height: 24)
        alert.accessoryView = field
        alert.window.initialFirstResponder = field
        alert.addButton(withTitle: "저장")
        alert.addButton(withTitle: "취소")
        if existing != nil { alert.addButton(withTitle: "목록에서 삭제") }
        let capture = KeyCapture.shared
        capture.beginSuspend("save host")
        defer { capture.endSuspend("save host") }
        switch alert.runModal() {
        case .alertFirstButtonReturn:
            if let item = Computer(url, name: field.stringValue) { library.save(item) }
        case .alertThirdButtonReturn:
            if let existing { library.remove(existing) }
        default: return
        }
        updateSavedMenu()
    }

    private var accessibilityItem: NSMenuItem?
    private var healthTimer: Timer?
    private var lastHealthTick = ProcessInfo.processInfo.systemUptime
    private var signalSources: [DispatchSourceSignal] = []
    /// The sheet that stands in the way until Accessibility is granted.
    private var permissionAlert: NSAlert?
    /// The first connection (or the connect prompt) has been started.
    private var startedConnecting = false

    func applicationDidFinishLaunching(_ notification: Notification) {
        Log.start()
        let info = Bundle.main.infoDictionary
        Log.write("launch \(info?["CFBundleShortVersionString"] ?? "?") (\(info?["CFBundleVersion"] ?? "?")) macOS \(ProcessInfo.processInfo.operatingSystemVersionString) path=\(Bundle.main.bundlePath) accessibility=\(AXIsProcessTrusted())")
        let capture = KeyCapture.shared
        capture.restoreLeftovers()
        CrashGuard.install()
        installTerminationSignalHandlers()
        buildMenu()

        capture.onForward = { script in ViewerController.focused?.evaluate(script) }
        capture.onNativePaste = { ViewerController.focused?.pasteFromLocalClipboard() }
        capture.onRelease = { NSApp.hide(nil) }
        capture.onStateChange = { [weak self] in self?.refreshCaptureUI() }

        let center = NotificationCenter.default
        center.addObserver(self, selector: #selector(appDidBecomeActive(_:)),
                           name: NSApplication.didBecomeActiveNotification, object: nil)
        center.addObserver(self, selector: #selector(appDidResignActive(_:)),
                           name: NSApplication.didResignActiveNotification, object: nil)

        _ = capture.installTapIfPossible(prompt: true)
        capture.installLocalMonitor()
        healthTimer = Timer.scheduledTimer(timeInterval: 1.0, target: self, selector: #selector(healthTick(_:)),
                                           userInfo: nil, repeats: true)

        _ = newViewer()
        NSApp.activate(ignoringOtherApps: true)
        capture.setAppActive(NSApp.isActive)
        refreshCaptureUI()

        beginWhenPermitted()
    }

    // MARK: - Permission gate

    /// Connects only once the keyboard can be captured. Without Accessibility every key
    /// would be handled by this Mac, which is what the app exists to prevent, so it does
    /// not connect at all until then.
    private func beginWhenPermitted() {
        guard !startedConnecting else { return }
        guard KeyCapture.shared.tapInstalled else {
            showPermissionGate()
            return
        }
        startedConnecting = true
        Log.write("keyboard capture available, connecting")
        if let url = launchURL() {
            openHost(url)
        } else {
            connect(nil)
        }
    }

    private func showPermissionGate() {
        guard permissionAlert == nil, !KeyCapture.shared.tapInstalled else { return }
        guard let window = viewers.first?.window else { return }
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = "손쉬운 사용 권한이 필요합니다"
        alert.informativeText = "이 앱은 모든 키를 원격 컴퓨터로 보내기 위해 손쉬운 사용 권한을 사용합니다. "
            + "권한이 없으면 호스트에 연결하지 않습니다.\n\n"
            + "시스템 설정 → 개인정보 보호 및 보안 → 손쉬운 사용에서 “CokacRemote Viewer”를 켜면 자동으로 계속됩니다."
        alert.addButton(withTitle: "시스템 설정 열기")
        alert.addButton(withTitle: "종료")
        permissionAlert = alert
        Log.write("permission gate shown: not connecting without Accessibility")
        alert.beginSheetModal(for: window) { [weak self] response in
            guard let self else { return }
            self.permissionAlert = nil
            if KeyCapture.shared.tapInstalled {
                // Granted meanwhile: the health timer closed the sheet.
                self.beginWhenPermitted()
            } else if response == .alertFirstButtonReturn {
                self.openAccessibilitySettings(nil)
                // Stay in the way while the user is in System Settings.
                DispatchQueue.main.async { self.beginWhenPermitted() }
            } else {
                NSApp.terminate(nil)
            }
        }
    }

    private func dismissPermissionGate() {
        guard let sheet = permissionAlert?.window, let parent = sheet.sheetParent else { return }
        parent.endSheet(sheet)
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        true
    }

    func applicationWillTerminate(_ notification: Notification) {
        KeyCapture.shared.shutdown()
        Log.flush()
    }

    // MARK: - Activation & health

    @objc private func appDidBecomeActive(_ notification: Notification) {
        KeyCapture.shared.setAppActive(true)
    }

    @objc private func appDidResignActive(_ notification: Notification) {
        KeyCapture.shared.setAppActive(false)
    }

    @objc private func healthTick(_ timer: Timer) {
        let capture = KeyCapture.shared
        let now = ProcessInfo.processInfo.systemUptime
        if now - lastHealthTick > 2.5 {
            Log.write("main timer gapMs=\(Int((now - lastHealthTick) * 1000)) active=\(NSApp.isActive)")
        }
        lastHealthTick = now
        if !capture.tapInstalled {
            _ = capture.installTapIfPossible(prompt: false)
        }
        capture.checkHealth()
        if !startedConnecting && capture.tapInstalled {
            if permissionAlert != nil {
                dismissPermissionGate() // its completion handler connects
            } else {
                beginWhenPermitted()
            }
        }
    }

    @objc private func openAccessibilitySettings(_ sender: Any?) {
        _ = KeyCapture.shared.installTapIfPossible(prompt: true)
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility") {
            _ = NSWorkspace.shared.open(url)
        }
    }

    private func refreshCaptureUI() {
        let capture = KeyCapture.shared
        accessibilityItem?.isHidden = capture.tapInstalled
        viewers.forEach { $0.showCaptureState(capture.status) }
    }

    // MARK: - Menu actions (keyboard shortcuts only work while capture is not armed)

    @objc private func connect(_ sender: Any?) {
        guard KeyCapture.shared.tapInstalled else { showPermissionGate(); return }
        if let url = ViewerController.promptConnect() { openHost(url) }
    }

    @objc private func reload(_ sender: Any?) {
        guard KeyCapture.shared.tapInstalled else { showPermissionGate(); return }
        viewer?.reload()
    }

    @objc private func refreshVideo(_ sender: Any?) {
        Log.write("manual video refresh requested")
        viewer?.evaluate("window.dispatchEvent(new Event('trv-refresh-video'))")
    }

    // MARK: - Setup

    private func launchURL() -> URL? {
        var args = Array(CommandLine.arguments.dropFirst())
        while let arg = args.first {
            args.removeFirst()
            if arg.hasPrefix("-") {
                if let next = args.first, !next.hasPrefix("-") { args.removeFirst() }
                continue
            }
            if let url = ViewerController.normalize(arg) { return url }
        }
        return RecentHosts.list.first.flatMap(URL.init(string:))
    }

    private func installTerminationSignalHandlers() {
        for sig in [SIGTERM, SIGINT, SIGHUP] {
            signal(sig, SIG_IGN)
            let source = DispatchSource.makeSignalSource(signal: sig, queue: .main)
            source.setEventHandler {
                KeyCapture.shared.shutdown()
                Log.flush()
                exit(0)
            }
            source.resume()
            signalSources.append(source)
        }
    }

    private func buildMenu() {
        let mainMenu = NSMenu()

        let appMenu = NSMenu(title: "CokacRemote Viewer")
        appMenu.addItem(withTitle: "CokacRemote Viewer 정보",
                        action: #selector(NSApplication.orderFrontStandardAboutPanel(_:)), keyEquivalent: "")
        appMenu.addItem(.separator())
        let chordInfo = NSMenuItem(title: "Mac으로 돌아가기: \(KeyCapture.releaseChordLabel)", action: nil, keyEquivalent: "")
        chordInfo.isEnabled = false
        appMenu.addItem(chordInfo)
        let accessibility = NSMenuItem(title: "손쉬운 사용 권한 허용…",
                                       action: #selector(openAccessibilitySettings(_:)), keyEquivalent: "")
        accessibility.target = self
        appMenu.addItem(accessibility)
        accessibilityItem = accessibility
        appMenu.addItem(.separator())
        appMenu.addItem(withTitle: "CokacRemote Viewer 가리기", action: #selector(NSApplication.hide(_:)), keyEquivalent: "h")
        appMenu.addItem(.separator())
        appMenu.addItem(withTitle: "CokacRemote Viewer 종료", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        addSubmenu(appMenu, to: mainMenu)

        let connectionMenu = NSMenu(title: "연결")
        let connectItem = NSMenuItem(title: "호스트에 연결…", action: #selector(connect(_:)), keyEquivalent: "o")
        connectItem.keyEquivalentModifierMask = [.command, .shift]
        connectItem.target = self
        connectionMenu.addItem(connectItem)
        connectionMenu.addItem(withTitle: "현재 호스트 저장…", action: #selector(saveCurrent(_:)), keyEquivalent: "").target = self
        let saved = connectionMenu.addItem(withTitle: savedMenu.title, action: nil, keyEquivalent: "")
        saved.submenu = savedMenu
        updateSavedMenu()
        let reloadItem = NSMenuItem(title: "새로고침", action: #selector(reload(_:)), keyEquivalent: "r")
        reloadItem.keyEquivalentModifierMask = [.command, .shift]
        reloadItem.target = self
        connectionMenu.addItem(reloadItem)
        addSubmenu(connectionMenu, to: mainMenu)

        // Needed for typing in local dialogs (connect sheet) and the page's own forms.
        let editMenu = NSMenu(title: "편집")
        editMenu.addItem(withTitle: "실행 취소", action: Selector(("undo:")), keyEquivalent: "z")
        editMenu.addItem(withTitle: "실행 복귀", action: Selector(("redo:")), keyEquivalent: "Z")
        editMenu.addItem(.separator())
        editMenu.addItem(withTitle: "오려두기", action: #selector(NSText.cut(_:)), keyEquivalent: "x")
        editMenu.addItem(withTitle: "복사하기", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        editMenu.addItem(withTitle: "붙여넣기", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        editMenu.addItem(withTitle: "모두 선택", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
        addSubmenu(editMenu, to: mainMenu)

        let viewMenu = NSMenu(title: "보기")
        viewMenu.addItem(withTitle: "영상 다시 표시", action: #selector(refreshVideo(_:)), keyEquivalent: "").target = self
        let fullScreen = NSMenuItem(title: "전체 화면", action: #selector(NSWindow.toggleFullScreen(_:)), keyEquivalent: "f")
        fullScreen.keyEquivalentModifierMask = [.command, .control]
        viewMenu.addItem(fullScreen)
        addSubmenu(viewMenu, to: mainMenu)

        let windowMenu = NSMenu(title: "윈도우")
        windowMenu.addItem(withTitle: "최소화", action: #selector(NSWindow.performMiniaturize(_:)), keyEquivalent: "m")
        addSubmenu(windowMenu, to: mainMenu)
        NSApp.windowsMenu = windowMenu

        NSApp.mainMenu = mainMenu
    }

    private func addSubmenu(_ submenu: NSMenu, to menu: NSMenu) {
        let item = NSMenuItem(title: submenu.title, action: nil, keyEquivalent: "")
        item.submenu = submenu
        menu.addItem(item)
    }
}

enum RecentHosts {
    private static let key = "recentHosts"

    static var list: [String] {
        UserDefaults.standard.stringArray(forKey: key) ?? []
    }

    /// Stores only the origin, so a Direct Network `?token=` secret is never written to disk.
    static func origin(_ url: URL) -> String? {
        guard var components = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return nil }
        components.path = "/"
        components.query = nil
        components.fragment = nil
        components.user = nil
        components.password = nil
        return components.url?.absoluteString
    }

    static func add(_ url: URL) {
        guard let origin = origin(url) else { return }
        var hosts = list.filter { $0 != origin }
        hosts.insert(origin, at: 0)
        UserDefaults.standard.set(Array(hosts.prefix(8)), forKey: key)
    }
}
