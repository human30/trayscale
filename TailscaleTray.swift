import Cocoa
import Darwin
import OSLog
import UserNotifications

// This app intentionally targets the open-source tailscaled Unix socket.
// All state mutations and file copies stay in the official Tailscale CLI.

private struct TransferTarget {
    let name: String
    let address: String

    var cliDestination: String {
        address.contains(":") ? "[\(address)]:" : "\(address):"
    }
}

private struct DropSelection {
    let paths: [String]
    let excluded: [String]
}

private struct SendRequest {
    let target: TransferTarget
    let selection: DropSelection
}

private struct RecentNotice {
    let title: String
    let message: String
    let date: Date
}

private struct ReceiveOutcome {
    let empty: Bool
    let result: CommandResult?
    let summary: ReceiveSummary?
}

private final class NativeNotifier: NSObject, UNUserNotificationCenterDelegate {
    private let center = UNUserNotificationCenter.current()

    override init() {
        super.init()
        center.delegate = self
    }

    func requestPermission() {
        center.getNotificationSettings { [weak self] settings in
            guard settings.authorizationStatus == .notDetermined else { return }
            self?.center.requestAuthorization(options: [.alert]) { _, _ in }
        }
    }

    func post(title: String, message: String) {
        let content = UNMutableNotificationContent()
        content.title = title
        content.body = String(message.prefix(1000))
        let request = UNNotificationRequest(identifier: UUID().uuidString, content: content, trigger: nil)
        center.add(request) { _ in }
    }

    func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        willPresent notification: UNNotification,
        withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void
    ) {
        completionHandler([.banner])
    }
}

private final class StatusBarDropView: NSView {
    var onClick: (() -> Void)?
    var onHover: ((Bool) -> Void)?
    var onDrop: (([URL]) -> Void)?

    override init(frame: NSRect) {
        super.init(frame: frame)
        registerForDraggedTypes([.fileURL])
        setAccessibilityElement(false)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is unavailable") }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func hitTest(_ point: NSPoint) -> NSView? {
        // Let the actual status button own Command-drag from mouse-down onward.
        if let event = NSApp.currentEvent,
           event.modifierFlags.contains(.command),
           event.type == .leftMouseDown || event.type == .leftMouseDragged {
            return nil
        }
        return super.hitTest(point)
    }

    override func mouseDown(with event: NSEvent) {
        if event.modifierFlags.contains(.command) {
            super.mouseDown(with: event)
        } else {
            onClick?()
        }
    }

    override func rightMouseDown(with event: NSEvent) { onClick?() }

    private func urls(_ sender: NSDraggingInfo) -> [URL] {
        let options: [NSPasteboard.ReadingOptionKey: Any] = [.urlReadingFileURLsOnly: true]
        return sender.draggingPasteboard.readObjects(forClasses: [NSURL.self], options: options) as? [URL] ?? []
    }

    override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation {
        guard sender.draggingSourceOperationMask.contains(.copy), !urls(sender).isEmpty else { return [] }
        onHover?(true)
        return .copy
    }

    override func draggingUpdated(_ sender: NSDraggingInfo) -> NSDragOperation {
        sender.draggingSourceOperationMask.contains(.copy) ? .copy : []
    }

    override func draggingExited(_ sender: NSDraggingInfo?) { onHover?(false) }
    override func draggingEnded(_ sender: NSDraggingInfo) { onHover?(false) }

    override func prepareForDragOperation(_ sender: NSDraggingInfo) -> Bool { !urls(sender).isEmpty }

    override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        onHover?(false)
        let dropped = urls(sender)
        guard !dropped.isEmpty else { return false }
        onDrop?(dropped)
        return true
    }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
    private let logger = Logger(subsystem: "local.tailscaletray.app", category: "application")
    private let defaults = UserDefaults.standard
    private let autoReceiveKey = "TaildropAutoReceiveEnabled"
    private let downloadDirectoryKey = "TaildropDownloadDirectory"
    private var statusItem: NSStatusItem!
    private let mainMenu = NSMenu()
    private var openMenu: NSMenu?
    private var notifier: NativeNotifier?
    private var client: TailscaleClient!
    private var watcher: TailscaleBusWatcher?
    private var status: TailscaleStatus?
    private var preferences: DaemonPreferences?
    private var daemonReachable = false
    private var running = false
    private var hovering = false
    private var refreshing = false
    private var refreshAgain = false
    private var refreshTimer: Timer?
    private var refreshWork: DispatchWorkItem?
    private var watchError: String?
    private var preferenceError: String?
    private var authURL: URL?
    private var lastNotice: RecentNotice?
    private var terminating = false
    private var sleeping = false
    private var controlToken: CancellationToken?
    private var sends: [UUID: (String, CancellationToken)] = [:]
    private var validatingSelection = false
    private var dropGeneration = 0

    // State is owned exclusively by the main thread. No blocking CLI call runs here.
    private var inboxGeneration = 0
    private var inboxToken: CancellationToken?
    private var inboxRetry: DispatchWorkItem?
    private var inboxRetrySeconds: TimeInterval = 2
    private var lastInboxError: String?
    private var receiveToken: CancellationToken?
    private var manualReceivePending = false

    private var autoReceiveEnabled: Bool {
        get { defaults.object(forKey: autoReceiveKey) == nil || defaults.bool(forKey: autoReceiveKey) }
        set { defaults.set(newValue, forKey: autoReceiveKey) }
    }

    private var downloadDirectory: URL {
        if let path = defaults.string(forKey: downloadDirectoryKey), path.hasPrefix("/") {
            return URL(fileURLWithPath: path, isDirectory: true)
        }
        return FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Downloads", isDirectory: true)
    }

    private var peers: [PeerInfo] {
        Array((status?.peer ?? [:]).values).sorted {
            $0.displayName.localizedStandardCompare($1.displayName) == .orderedAscending
        }
    }

    private var ownPeers: [PeerInfo] {
        guard let userID = status?.selfNode?.userID, userID != 0 else { return [] }
        return peers.filter { $0.userID == userID }.sorted {
            if ($0.online ?? false) != ($1.online ?? false) { return $0.online ?? false }
            return $0.displayName.localizedStandardCompare($1.displayName) == .orderedAscending
        }
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        if geteuid() == 0 {
            let alert = NSAlert()
            alert.messageText = "일반 사용자로 실행해 주세요"
            alert.informativeText = "TailscaleTray는 sudo/root로 실행하지 않습니다. 필요한 데몬 권한은 tailscaled의 operator 설정으로 관리해 주세요."
            alert.runModal()
            NSApp.terminate(nil)
            return
        }
        if let id = Bundle.main.bundleIdentifier,
           let existing = NSRunningApplication.runningApplications(withBundleIdentifier: id)
            .first(where: { $0.processIdentifier != ProcessInfo.processInfo.processIdentifier }) {
            if existing.bundleURL?.resolvingSymlinksInPath() != Bundle.main.bundleURL.resolvingSymlinksInPath() {
                let alert = NSAlert()
                alert.messageText = "다른 위치의 TailscaleTray가 실행 중입니다"
                alert.informativeText = "기존 앱을 메뉴에서 종료한 뒤 이 앱을 다시 실행해 주세요. 두 앱이 같은 수신함을 동시에 처리하지 않도록 한 번에 하나만 실행합니다."
                alert.runModal()
            }
            existing.activate(options: [.activateIgnoringOtherApps])
            NSApp.terminate(nil)
            return
        }

        do {
            client = TailscaleClient(configuration: try RuntimeConfiguration.load())
        } catch {
            let alert = NSAlert()
            alert.messageText = "TailscaleTray 설정을 확인해 주세요"
            alert.informativeText = error.localizedDescription
            alert.alertStyle = .critical
            alert.runModal()
            NSApp.terminate(nil)
            return
        }

        notifier = NativeNotifier()
        logger.info("TailscaleTray started")
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        mainMenu.delegate = self
        mainMenu.autoenablesItems = false
        if let button = statusItem.button {
            button.target = self
            button.action = #selector(openMainMenu)
            button.sendAction(on: [.leftMouseUp, .rightMouseUp])
            button.setAccessibilityLabel("Tailscale")
            let dropView = StatusBarDropView(frame: button.bounds)
            dropView.autoresizingMask = [.width, .height]
            dropView.onClick = { [weak self] in self?.openMainMenu() }
            dropView.onHover = { [weak self] value in self?.hovering = value; self?.updateIcon() }
            dropView.onDrop = { [weak self] urls in self?.validateSelection(urls, target: nil) }
            button.addSubview(dropView)
        }
        updateIcon()
        notifier?.requestPermission()
        startBusWatcher()
        refreshStatus()
        refreshTimer = Timer.scheduledTimer(withTimeInterval: 30, repeats: true) { [weak self] _ in
            DispatchQueue.main.async { self?.refreshStatus() }
        }
        if let timer = refreshTimer { RunLoop.main.add(timer, forMode: .common) }
        let workspace = NSWorkspace.shared.notificationCenter
        workspace.addObserver(self, selector: #selector(willSleep), name: NSWorkspace.willSleepNotification, object: nil)
        workspace.addObserver(self, selector: #selector(didWake), name: NSWorkspace.didWakeNotification, object: nil)
    }

    func applicationWillTerminate(_ notification: Notification) {
        terminating = true
        logger.info("Stopping TailscaleTray subprocesses")
        refreshTimer?.invalidate()
        refreshWork?.cancel()
        stopInboxWait()
        watcher?.stop()
        ProcessExecutor.shared.cancelAllAndWait(timeout: 2.5)
        NSWorkspace.shared.notificationCenter.removeObserver(self)
    }

    @objc private func willSleep() {
        sleeping = true
        stopInboxWait()
    }

    @objc private func didWake() {
        sleeping = false
        watcher?.reconnect()
        refreshStatus()
        ensureInboxWait()
    }

    private func startBusWatcher() {
        let bus = TailscaleBusWatcher(client: client)
        bus.onEvent = { [weak self] event in
            DispatchQueue.main.async { self?.handleEvent(event) }
        }
        bus.onError = { [weak self] message in
            DispatchQueue.main.async {
                guard let self, !self.terminating else { return }
                self.watchError = message
                self.updateIcon()
            }
        }
        watcher = bus
        bus.start()
    }

    private func handleEvent(_ event: IpnNotify) {
        guard !terminating else { return }
        watchError = event.errMessage
        if let state = event.state {
            running = state == 6
            if !running { stopInboxWait() }
        }
        if let prefs = event.prefs { preferences = prefs; preferenceError = nil }
        if let url = event.browseToURL { updateAuthURL(url) }
        // FilesWaiting is intentionally unused. A cancellable /files/ long poll owns receiving.
        if event.state != nil || event.prefs != nil || event.browseToURL != nil {
            scheduleRefresh()
        }
        updateIcon()
    }

    private func scheduleRefresh() {
        guard refreshWork == nil, !terminating else { return }
        let work = DispatchWorkItem { [weak self] in
            self?.refreshWork = nil
            self?.refreshStatus()
        }
        refreshWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3, execute: work)
    }

    private func refreshStatus(completion: (() -> Void)? = nil) {
        guard !terminating, !sleeping else { completion?(); return }
        if refreshing {
            refreshAgain = true
            // A caller requiring a fresh completion can retry after the current bounded request.
            if let completion {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) { [weak self] in
                    self?.refreshStatus(completion: completion)
                }
            }
            return
        }
        refreshing = true
        let currentClient = client!
        DispatchQueue.global(qos: .utility).async { [weak self] in
            let stateResult = Result { try currentClient.status() }
            let prefsResult = Result { try currentClient.preferences() }
            DispatchQueue.main.async {
                guard let self, !self.terminating else { return }
                self.refreshing = false
                switch stateResult {
                case .success(let state):
                    self.status = state
                    self.daemonReachable = true
                    self.running = state.backendState == "Running"
                    if self.running { self.authURL = nil }
                    else if let url = state.authURL { self.updateAuthURL(url) }
                case .failure(let error):
                    self.daemonReachable = false
                    self.running = false
                    self.watchError = error.localizedDescription
                }
                switch prefsResult {
                case .success(let prefs): self.preferences = prefs; self.preferenceError = nil
                case .failure(let error): self.preferences = nil; self.preferenceError = error.localizedDescription
                }
                if self.running && self.daemonReachable {
                    if self.manualReceivePending && self.receiveToken == nil && !self.sleeping {
                        self.manualReceivePending = false
                        self.startReceive(manual: true)
                    } else { self.ensureInboxWait() }
                }
                else { self.stopInboxWait() }
                self.updateIcon()
                completion?()
                if self.refreshAgain {
                    self.refreshAgain = false
                    self.scheduleRefresh()
                }
            }
        }
    }

    private func updateAuthURL(_ raw: String) {
        guard let url = URL(string: raw), url.scheme?.lowercased() == "https", url.host != nil else { return }
        authURL = url
    }

    private func updateIcon() {
        guard let button = statusItem?.button else { return }
        let hasExit = preferences?.hasExitNode ?? peers.contains { $0.exitNode == true }
        let symbol = hovering ? "arrow.up.doc.fill" :
            (!daemonReachable || !running ? "network.slash" : (hasExit ? "globe" : "network"))
        let icon = NSImage(systemSymbolName: symbol, accessibilityDescription: "Tailscale")
            ?? NSImage(systemSymbolName: "network", accessibilityDescription: "Tailscale")
        icon?.isTemplate = true
        button.image = icon
        button.title = icon == nil ? "TS" : ""
        button.highlight(hovering || openMenu != nil)
        let state = daemonReachable ? (running ? "연결됨" : "연결 끊김") : "데몬 연결 확인 중"
        let transfers = sends.count + (receiveToken == nil ? 0 : 1)
        button.toolTip = "Tailscale: \(state)" + (transfers > 0 ? " · 전송 \(transfers)건" : "")
        button.setAccessibilityLabel(button.toolTip ?? "Tailscale")
    }

    private func notify(_ title: String, _ message: String, system: Bool = true) {
        guard !terminating else { return }
        // Diagnostic logs contain the operation title only, never file paths, URLs or CLI output.
        logger.info("\(title, privacy: .public)")
        lastNotice = RecentNotice(title: title, message: String(message.prefix(4000)), date: Date())
        if system { notifier?.post(title: title, message: message) }
    }
}

@MainActor
private extension AppDelegate {
    @objc func openMainMenu() {
        refreshStatus()
        presentMenu(mainMenu)
    }

    func presentMenu(_ menu: NSMenu) {
        guard let button = statusItem.button, openMenu == nil else { return }
        openMenu = menu
        menu.delegate = self
        menu.autoenablesItems = false
        updateIcon()
        menu.popUp(positioning: nil, at: NSPoint(x: 0, y: button.bounds.minY - 4), in: button)
        if openMenu === menu { openMenu = nil }
        updateIcon()
    }

    func item(_ title: String, _ action: Selector? = nil, enabled: Bool = true) -> NSMenuItem {
        let result = NSMenuItem(title: title, action: action, keyEquivalent: "")
        result.target = self
        result.isEnabled = enabled && action != nil
        return result
    }

    func appendRoot(_ title: String, submenu: NSMenu, to menu: NSMenu) {
        let root = NSMenuItem(title: title, action: nil, keyEquivalent: "")
        root.submenu = submenu
        root.isEnabled = true
        menu.addItem(root)
    }

    func populateMainMenu(_ menu: NSMenu) {
        menu.removeAllItems()
        let ip = status?.selfNode?.tailscaleIPs?.first ?? "-"
        let headline: String
        if !daemonReachable { headline = refreshing ? "Tailscale 상태 확인 중…" : "tailscaled에 연결할 수 없음" }
        else { headline = running ? "연결됨 · \(ip)" : "연결 끊김 · \(status?.backendState ?? "Unknown")" }
        menu.addItem(item(headline))
        let toggle = item(controlToken == nil ? (running ? "Tailscale 연결 해제" : "Tailscale 연결") : "설정 변경 중…",
                          #selector(toggleConnection), enabled: daemonReachable && controlToken == nil)
        menu.addItem(toggle)
        if let url = authURL {
            menu.addItem(item("로그인 계속하기…", #selector(openLogin)))
            menu.items.last?.toolTip = "\(url.host ?? "Tailscale")에서 로그인"
        }
        menu.addItem(.separator())

        if daemonReachable && running {
            let exitMenu = NSMenu()
            exitMenu.autoenablesItems = false
            let exitNodes = peers.filter { $0.exitNodeOption == true }
            let active = peers.first { $0.exitNode == true }
            let none = item("사용 안 함", #selector(selectExitNode(_:)), enabled: controlToken == nil)
            none.representedObject = TransferTarget(name: "사용 안 함", address: "")
            none.state = (preferences?.hasExitNode ?? (active != nil)) ? .off : .on
            exitMenu.addItem(none)
            if !exitNodes.isEmpty { exitMenu.addItem(.separator()) }
            for peer in exitNodes {
                let title = cleanLabel(peer.exitNodeLabel) + ((peer.online ?? false) ? "" : " · 오프라인")
                let entry = item(title, #selector(selectExitNode(_:)),
                                 enabled: controlToken == nil && (peer.online == true || peer.exitNode == true))
                entry.representedObject = TransferTarget(name: peer.displayName, address: peer.primaryAddress)
                entry.state = peer.exitNode == true ? .on : .off
                exitMenu.addItem(entry)
            }
            exitMenu.addItem(.separator())
            let lan = item("Exit Node 사용 중 로컬 LAN 접근", #selector(toggleLANAccess),
                           enabled: controlToken == nil && preferences?.exitNodeAllowLANAccess != nil && preferences?.hasExitNode == true)
            lan.state = preferences?.exitNodeAllowLANAccess == true ? .on : .off
            lan.toolTip = preferenceError ?? "Exit Node 선택과 별개로 이 설정만 변경합니다."
            exitMenu.addItem(lan)
            appendRoot(active.map { "Exit Node: \(cleanLabel($0.displayName))" } ??
                       (preferences?.hasExitNode == true ? "Exit Node: 설정됨" : "Exit Node: 사용 안 함"), submenu: exitMenu, to: menu)

            let sendMenu = NSMenu()
            sendMenu.autoenablesItems = false
            if ownPeers.isEmpty { sendMenu.addItem(item("내 계정의 전송 대상 기기 없음")) }
            for peer in ownPeers {
                let reason = peer.taildropUnavailableReason
                let entry = item(peerMenuTitle(peer), #selector(selectFiles(_:)), enabled: reason == nil)
                entry.representedObject = TransferTarget(name: peer.displayName, address: peer.primaryAddress)
                entry.toolTip = reason ?? peer.primaryAddress
                sendMenu.addItem(entry)
            }
            appendRoot("Taildrop 파일 보내기", submenu: sendMenu, to: menu)
            menu.addItem(.separator())
        }

        let auto = item("Taildrop 자동 수신", #selector(toggleAutoReceive))
        auto.state = autoReceiveEnabled ? .on : .off
        menu.addItem(auto)
        menu.addItem(item(receiveToken == nil ? "수신함 지금 확인" : "수신 중 · 완료 후 다시 확인",
                          #selector(receiveNow), enabled: daemonReachable && running))
        menu.addItem(item("받을 폴더 선택…", #selector(chooseDownloadDirectory), enabled: receiveToken == nil))
        menu.addItem(item("받는 폴더 열기", #selector(openDownloadDirectory)))
        menu.items.last?.toolTip = downloadDirectory.path
        if !sends.isEmpty || receiveToken != nil {
            let transfers = NSMenu()
            transfers.autoenablesItems = false
            for (id, value) in sends.sorted(by: { $0.value.0 < $1.value.0 }) {
                let cancel = item("\(cleanLabel(value.0)) 전송 취소", #selector(cancelSend(_:)))
                cancel.representedObject = id.uuidString
                transfers.addItem(cancel)
            }
            if receiveToken != nil { transfers.addItem(item("현재 수신 취소", #selector(cancelReceive))) }
            appendRoot("진행 중인 전송", submenu: transfers, to: menu)
        }
        menu.addItem(.separator())
        menu.addItem(item("상태 새로고침", #selector(refreshNow), enabled: !refreshing))
        menu.addItem(item("이벤트 연결 다시 시작", #selector(reconnectWatcher)))
        if watchError != nil || lastInboxError != nil || preferenceError != nil {
            menu.addItem(item("연결·권한 상태 확인…", #selector(showDiagnostics)))
        } else {
            menu.addItem(item("설치 정보…", #selector(showDiagnostics)))
        }
        if let notice = lastNotice {
            menu.addItem(item("최근 결과: \(cleanLabel(notice.title))", #selector(showLastNotice)))
        }
        menu.addItem(.separator())
        let quit = item("TailscaleTray 종료", #selector(quitApp))
        quit.keyEquivalent = "q"
        menu.addItem(quit)
    }

    func cleanLabel(_ value: String) -> String {
        let line = value.components(separatedBy: .newlines).joined(separator: " ")
        return line.count > 72 ? String(line.prefix(69)) + "…" : line
    }

    func peerMenuTitle(_ peer: PeerInfo) -> String {
        let suffix = peer.taildropUnavailableReason.map { " · \($0)" } ?? ""
        return "\(peer.online == true ? "●" : "○") \(cleanLabel(peer.displayName))\(suffix)"
    }

    @objc func refreshNow() { refreshStatus() }
    @objc func reconnectWatcher() { watcher?.reconnect(); refreshStatus() }
    @objc func quitApp() { NSApp.terminate(nil) }

    @objc func showLastNotice() {
        guard let notice = lastNotice else { return }
        showAlert(notice.title, notice.message)
    }

    @objc func showDiagnostics() {
        var lines = [
            "버전: \(Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "2.0.0")",
            "CLI: \(client.configuration.tailscalePath)",
            "소켓: \(client.configuration.socketPath)",
            "받는 폴더: \(downloadDirectory.path)",
            "백엔드: \(status?.backendState ?? "조회 전")",
            "이벤트 감시: \(watchError == nil ? "정상 또는 연결 중" : "재연결 중")"
        ]
        if let error = watchError { lines.append("이벤트/상태 오류: \(error)") }
        if let error = preferenceError { lines.append("설정 조회 오류: \(error)") }
        if let error = lastInboxError { lines.append("수신 오류: \(error)") }
        lines.append("파일 수신과 설정 변경에는 해당 데몬의 operator 권한이 필요합니다.")
        showAlert("TailscaleTray 설치·연결 정보", lines.joined(separator: "\n\n"))
    }

    func showAlert(_ title: String, _ message: String) {
        DispatchQueue.main.async {
            NSApp.activate(ignoringOtherApps: true)
            let alert = NSAlert()
            alert.messageText = title
            alert.informativeText = String(message.prefix(5000))
            alert.addButton(withTitle: "확인")
            alert.runModal()
        }
    }

    @objc func openLogin() {
        guard let url = authURL else { return }
        NSWorkspace.shared.open(url)
    }

    @objc func toggleConnection() {
        runControl(running ? ["down"] : ["up"],
                   successTitle: running ? "Tailscale 연결 해제" : "Tailscale 연결 요청",
                   successMessage: running ? "연결을 해제했습니다." : "연결 상태를 갱신합니다.")
    }

    @objc func selectExitNode(_ sender: NSMenuItem) {
        guard let target = sender.representedObject as? TransferTarget else { return }
        // Deliberately omit --exit-node-allow-lan-access: preserve the current preference.
        runControl(["set", "--exit-node=\(target.address)"],
                   successTitle: "Exit Node 변경",
                   successMessage: target.address.isEmpty ? "Exit Node를 해제했습니다." : "\(target.name)을 선택했습니다.")
    }

    @objc func toggleLANAccess() {
        guard let previous = preferences?.exitNodeAllowLANAccess else { return }
        runControl(["set", "--exit-node-allow-lan-access=\(!previous)"],
                   successTitle: "로컬 LAN 접근 설정",
                   successMessage: previous ? "로컬 LAN 접근을 껐습니다." : "로컬 LAN 접근을 켰습니다.")
    }

    func runControl(_ args: [String], successTitle: String, successMessage: String) {
        guard controlToken == nil, !terminating else { return }
        let token = CancellationToken()
        controlToken = token
        let currentClient = client!
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            // Bare `up` preserves existing non-default preferences. The timeout belongs to this runner.
            let result = currentClient.runCLI(args, timeout: 30, cancellation: token)
            DispatchQueue.main.async {
                guard let self, !self.terminating else { return }
                self.controlToken = nil
                self.refreshStatus { [weak self] in
                    guard let self else { return }
                    if result.succeeded { self.notify(successTitle, successMessage) }
                    else if result.cancelled { self.notify("설정 요청 중단", "현재 연결 상태를 다시 확인했습니다.") }
                    else if self.authURL != nil {
                        self.notify("Tailscale 로그인 필요", "메뉴에서 ‘로그인 계속하기’를 선택해 주세요.")
                    } else if result.timedOut {
                        self.notify("설정 응답 대기 종료", "명령 응답이 늦어 대기를 종료했습니다. 데몬의 연결 시도는 계속될 수 있으니 현재 상태를 확인해 주세요.")
                    } else { self.notify("Tailscale 설정 실패", result.failureMessage) }
                }
            }
        }
    }

    @objc func chooseDownloadDirectory() {
        guard receiveToken == nil else { return }
        let panel = NSOpenPanel()
        panel.title = "Taildrop 파일을 받을 폴더 선택"
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.canCreateDirectories = true
        panel.allowsMultipleSelection = false
        panel.directoryURL = downloadDirectory
        NSApp.activate(ignoringOtherApps: true)
        guard panel.runModal() == .OK, let url = panel.url else { return }
        defaults.set(url.standardizedFileURL.path, forKey: downloadDirectoryKey)
        stopInboxWait()
        ensureInboxWait()
        notify("받는 폴더 변경", url.path)
    }

    @objc func openDownloadDirectory() {
        if !NSWorkspace.shared.open(downloadDirectory) {
            showAlert("폴더를 열 수 없습니다", "받을 폴더 선택 메뉴에서 경로와 접근 권한을 확인해 주세요.")
        }
    }
}

@MainActor
private extension AppDelegate {
    @objc func selectFiles(_ sender: NSMenuItem) {
        guard let target = sender.representedObject as? TransferTarget else { return }
        let panel = NSOpenPanel()
        panel.title = "\(target.name)에게 보낼 파일 선택"
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = true
        NSApp.activate(ignoringOtherApps: true)
        guard panel.runModal() == .OK, !panel.urls.isEmpty else { return }
        validateSelection(panel.urls, target: target)
    }

    func validateSelection(_ urls: [URL], target: TransferTarget?) {
        guard !terminating else { return }
        guard !validatingSelection else {
            notify("파일 확인 중", "앞서 선택한 파일을 확인하고 있습니다. 잠시 후 다시 시도해 주세요.")
            return
        }
        validatingSelection = true
        dropGeneration += 1
        let generation = dropGeneration
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let selected = FileSelectionValidator.validate(urls)
            DispatchQueue.main.async {
                guard let self, !self.terminating else { return }
                self.validatingSelection = false
                guard generation == self.dropGeneration else { return }
                guard !selected.paths.isEmpty else {
                    self.notify("보낼 수 있는 파일이 없습니다", selected.excluded.prefix(8).joined(separator: "\n"))
                    return
                }
                if !selected.excluded.isEmpty {
                    self.notify("일부 항목 제외", selected.excluded.prefix(8).joined(separator: "\n"), system: false)
                }
                if let target { self.send(selected, to: target) }
                else if self.daemonReachable && self.running { self.showTargetMenu(selected) }
                else {
                    self.refreshStatus { [weak self] in
                        guard let self, self.dropGeneration == generation else { return }
                        if self.daemonReachable && self.running { self.showTargetMenu(selected) }
                        else { self.notify("Taildrop 전송 불가", "Tailscale 연결 상태를 확인해 주세요.") }
                    }
                }
            }
        }
    }

    func showTargetMenu(_ selection: DropSelection) {
        guard openMenu == nil else {
            notify("메뉴를 닫고 다시 시도해 주세요", "현재 메뉴를 닫은 뒤 파일을 다시 놓아 주세요.")
            return
        }
        let menu = NSMenu()
        let summary = selection.paths.count == 1
            ? cleanLabel(URL(fileURLWithPath: selection.paths[0]).lastPathComponent)
            : "파일 \(selection.paths.count)개"
        menu.addItem(item("보낼 기기: \(summary)"))
        if !selection.excluded.isEmpty {
            menu.addItem(item("폴더·읽을 수 없는 항목 등 \(selection.excluded.count)개 제외"))
        }
        menu.addItem(.separator())
        if ownPeers.isEmpty { menu.addItem(item("내 계정의 전송 대상 기기 없음")) }
        for peer in ownPeers {
            let entry = item(peerMenuTitle(peer), #selector(sendDropped(_:)), enabled: peer.taildropUnavailableReason == nil)
            entry.toolTip = peer.taildropUnavailableReason ?? peer.primaryAddress
            entry.representedObject = SendRequest(target: TransferTarget(name: peer.displayName, address: peer.primaryAddress),
                                                  selection: selection)
            menu.addItem(entry)
        }
        menu.addItem(.separator())
        menu.addItem(item("취소", #selector(dismissMenu)))
        presentMenu(menu)
    }

    @objc func dismissMenu() { openMenu?.cancelTracking() }

    @objc func sendDropped(_ sender: NSMenuItem) {
        guard let request = sender.representedObject as? SendRequest else { return }
        send(request.selection, to: request.target)
    }

    func send(_ selection: DropSelection, to target: TransferTarget) {
        guard !terminating, running, daemonReachable else {
            notify("Taildrop 전송 불가", "Tailscale이 연결되어 있지 않습니다.")
            return
        }
        guard sends.count < 3 else {
            notify("전송 대기", "현재 3건을 전송 중입니다. 전송 완료 후 다시 시도해 주세요.")
            return
        }
        let id = UUID()
        let token = CancellationToken()
        sends[id] = (target.name, token)
        updateIcon()
        notify("Taildrop 전송 시작", "\(target.name)에게 파일 \(selection.paths.count)개를 보냅니다." +
               (selection.excluded.isEmpty ? "" : " 제외된 항목 \(selection.excluded.count)개는 전송하지 않습니다."))
        let currentClient = client!
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let args = ["file", "cp", "--"] + selection.paths + [target.cliDestination]
            let result = currentClient.runCLI(args, timeout: nil, cancellation: token)
            DispatchQueue.main.async {
                guard let self, !self.terminating else { return }
                self.sends.removeValue(forKey: id)
                self.updateIcon()
                if result.succeeded {
                    self.notify("Taildrop 전송 완료", "\(target.name)에게 파일 \(selection.paths.count)개를 보냈습니다.")
                } else if result.cancelled {
                    self.notify("Taildrop 전송 중단", "\(target.name) 전송을 중단했습니다. 중단 전에 완료된 파일은 상대 기기에 남을 수 있습니다.")
                } else {
                    self.notify("Taildrop 전송 실패", result.failureMessage + "\n여러 파일 중 일부는 이미 전송되었을 수 있습니다.")
                }
            }
        }
    }

    @objc func cancelSend(_ sender: NSMenuItem) {
        guard let raw = sender.representedObject as? String, let id = UUID(uuidString: raw) else { return }
        sends[id]?.1.cancel()
    }

    @objc func toggleAutoReceive() {
        autoReceiveEnabled.toggle()
        if autoReceiveEnabled {
            inboxRetrySeconds = 2
            lastInboxError = nil
            ensureInboxWait()
            notify("Taildrop 자동 수신 켜짐", "받는 폴더: \(downloadDirectory.path)")
        } else {
            stopInboxWait()
            notify("Taildrop 자동 수신 꺼짐", receiveToken == nil ? "새 자동 수신을 시작하지 않습니다." : "새 자동 수신을 중지했습니다. 진행 중인 수신은 마저 완료합니다.")
        }
    }

    func stopInboxWait() {
        inboxGeneration += 1
        inboxRetry?.cancel()
        inboxRetry = nil
        inboxToken?.cancel()
        inboxToken = nil
    }

    func ensureInboxWait() {
        guard autoReceiveEnabled, daemonReachable, running, !terminating, !sleeping,
              inboxToken == nil, inboxRetry == nil, receiveToken == nil else { return }
        let token = CancellationToken()
        let generation = inboxGeneration
        inboxToken = token
        let currentClient = client!
        DispatchQueue.global(qos: .utility).async { [weak self] in
            // AwaitWaitingFiles returns immediately for an already populated inbox.
            let result = Result { try currentClient.waitingFiles(waitSeconds: 25, cancellation: token) }
            DispatchQueue.main.async {
                guard let self, !self.terminating,
                      self.inboxGeneration == generation, self.inboxToken === token else { return }
                self.inboxToken = nil
                switch result {
                case .success(let files):
                    if files.isEmpty {
                        self.lastInboxError = nil
                        self.inboxRetrySeconds = 2
                        self.ensureInboxWait()
                    } else {
                        // A readable inbox does not mean its files can be written locally.
                        // Keep receive errors/backoff until a receive actually succeeds.
                        self.startReceive(manual: false)
                    }
                case .failure(let error):
                    if case TailscaleClientError.cancelled = error { return }
                    self.reportInboxError(error.localizedDescription, manual: false)
                    self.retryInboxLater()
                }
            }
        }
    }

    func retryInboxLater() {
        guard autoReceiveEnabled, daemonReachable, running, !terminating, !sleeping else { return }
        inboxRetry?.cancel()
        let generation = inboxGeneration
        let delay = inboxRetrySeconds
        inboxRetrySeconds = min(60, inboxRetrySeconds * 2)
        let work = DispatchWorkItem { [weak self] in
            guard let self, self.inboxGeneration == generation else { return }
            self.inboxRetry = nil
            self.ensureInboxWait()
        }
        inboxRetry = work
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
    }

    func reportInboxError(_ message: String, manual: Bool) {
        let text = message.contains("403") || message.localizedCaseInsensitiveContains("access denied")
            ? "Taildrop 수신 권한이 없습니다. 현재 사용자가 이 tailscaled의 operator인지 확인해 주세요.\n\(message)"
            : message
        if manual || lastInboxError != text { notify("Taildrop 수신 확인 실패", text) }
        lastInboxError = text
    }

    @objc func receiveNow() {
        guard daemonReachable, running else { return }
        if receiveToken != nil {
            manualReceivePending = true
            notify("수신 확인 예약", "현재 수신이 끝나면 한 번 더 확인합니다.", system: false)
            return
        }
        startReceive(manual: true)
    }

    func startReceive(manual: Bool) {
        guard !terminating, !sleeping, receiveToken == nil else {
            if manual { manualReceivePending = true }
            return
        }
        if !manual && !autoReceiveEnabled { return }
        stopInboxWait()
        let token = CancellationToken()
        receiveToken = token
        let destination = downloadDirectory
        let currentClient = client!
        updateIcon()
        DispatchQueue.global(qos: .utility).async { [weak self] in
            let outcome: Result<ReceiveOutcome, Error> = Result {
                let waiting = try currentClient.waitingFiles(waitSeconds: 0, cancellation: token)
                if waiting.isEmpty { return ReceiveOutcome(empty: true, result: nil, summary: nil) }
                try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: true)
                guard FileManager.default.isWritableFile(atPath: destination.path) else {
                    throw NSError(domain: "TailscaleTray", code: 1,
                                  userInfo: [NSLocalizedDescriptionKey: "받는 폴더에 쓸 수 없습니다: \(destination.path). 폴더 접근 권한을 확인해 주세요."])
                }
                let result = currentClient.runCLI(["file", "get", "--conflict=rename", "--verbose", "--", destination.path],
                                                  timeout: nil, cancellation: token)
                return ReceiveOutcome(empty: false, result: result, summary: ReceiveSummary.parse(result.stdout))
            }
            DispatchQueue.main.async {
                guard let self, !self.terminating, self.receiveToken === token else { return }
                self.receiveToken = nil
                self.updateIcon()
                var retryAfterError = false
                switch outcome {
                case .failure(let error):
                    if case TailscaleClientError.cancelled = error {
                        self.notify("Taildrop 수신 중단", "수신 대기를 중단했습니다.")
                    } else {
                        self.reportInboxError(error.localizedDescription, manual: manual)
                        retryAfterError = true
                    }
                case .success(let receipt):
                    if receipt.empty {
                        self.lastInboxError = nil
                        if manual { self.notify("Taildrop 수신함", "대기 중인 파일이 없습니다.") }
                    } else if let result = receipt.result {
                        if result.cancelled {
                            self.notify("Taildrop 수신 중단", "수신을 중단했습니다. 받는 폴더에 미완성 파일이 남아 있는지 확인해 주세요.")
                            retryAfterError = true
                        } else if !result.succeeded {
                            self.reportInboxError(result.failureMessage + "\n일부 파일은 이미 저장되었을 수 있습니다. 받는 폴더를 확인해 주세요.", manual: manual)
                            retryAfterError = true
                        } else if let summary = receipt.summary {
                            self.lastInboxError = nil
                            self.inboxRetrySeconds = 2
                            if summary.moved > 0 {
                                self.notify("Taildrop 파일 수신 완료", "파일 \(summary.moved)개를 받았습니다.\n\(destination.path)")
                            } else if manual { self.notify("Taildrop 수신함", "새로 받은 파일이 없습니다.") }
                        } else {
                            // Do not infer a file count from arbitrary CLI output or from exit status alone.
                            self.notify("Taildrop 수신 명령 완료", "수신 명령은 성공했지만 건수를 확인할 수 없습니다. 받는 폴더를 확인해 주세요.")
                        }
                    }
                }
                if self.manualReceivePending {
                    self.manualReceivePending = false
                    if self.running && self.daemonReachable { self.startReceive(manual: true) }
                } else if retryAfterError { self.retryInboxLater() }
                else { self.ensureInboxWait() }
            }
        }
    }

    @objc func cancelReceive() {
        manualReceivePending = false
        // Explicit cancellation also turns off automatic retry so the same file is not immediately restarted.
        autoReceiveEnabled = false
        stopInboxWait()
        receiveToken?.cancel()
        notify("자동 수신 중지", "현재 수신을 취소합니다. 다시 받으려면 자동 수신을 켜거나 수신함을 수동으로 확인해 주세요.", system: false)
    }
}

private enum FileSelectionValidator {
    static func validate(_ urls: [URL]) -> DropSelection {
        var paths: [String] = []
        var excluded: [String] = []
        var seen = Set<String>()
        for original in urls {
            guard original.isFileURL else {
                excluded.append("로컬 파일이 아닌 항목")
                continue
            }
            let url = original.standardizedFileURL
            let name = url.lastPathComponent.components(separatedBy: .newlines).joined(separator: " ")
            do {
                let values = try url.resourceValues(forKeys: [.isRegularFileKey, .isDirectoryKey, .isSymbolicLinkKey])
                if values.isDirectory == true { excluded.append("\(name): 폴더는 ZIP으로 압축해 주세요."); continue }
                if values.isSymbolicLink == true { excluded.append("\(name): 링크 대신 실제 파일을 선택해 주세요."); continue }
                guard values.isRegularFile == true, FileManager.default.isReadableFile(atPath: url.path) else {
                    excluded.append("\(name): 읽을 수 있는 일반 파일이 아닙니다.")
                    continue
                }
                if seen.insert(url.path).inserted { paths.append(url.path) }
            } catch { excluded.append("\(name): 파일 정보에 접근할 수 없습니다.") }
        }
        return DropSelection(paths: paths, excluded: excluded)
    }
}

extension AppDelegate {
    func menuNeedsUpdate(_ menu: NSMenu) {
        if menu === mainMenu { populateMainMenu(menu) }
    }

    func menuDidClose(_ menu: NSMenu) {
        if openMenu === menu { openMenu = nil }
        updateIcon()
    }
}

@main
@MainActor
struct TailscaleTrayMain {
    static func main() {
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)
        let delegate = AppDelegate()
        app.delegate = delegate
        withExtendedLifetime(delegate) { app.run() }
    }
}
