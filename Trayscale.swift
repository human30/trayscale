import Cocoa
import Darwin
import IOKit.pwr_mgt
import NetFS
import OSLog
import UserNotifications

// This app intentionally targets the open-source tailscaled Unix socket.
// Tailscale preferences and file copies stay in the official Tailscale CLI.
// Optional OS route changes belong to the independent, privileged route helper.

private struct DropSelection {
    let paths: [String]
    let excluded: [String]
}

private struct DrawerSendRequest {
    let target: TransferTarget
    let ids: [UUID]
    // Files that leave the drawer once this transfer succeeds.
    let removing: Set<UUID>
}

private struct RecentNotice {
    let title: String
    let message: String
    let date: Date
}

private struct CopyPayload {
    let label: String
    let value: String
}

private struct PingTarget {
    let name: String
    let ip: String
}

// AppKit asks for the contents of a device's submenu when it opens. Keep
// the snapshot on the submenu so a background refresh cannot retarget it.
private final class DeviceMenu: NSMenu {
    var peer: PeerInfo?
    var isOwn = false
}

private final class DriveTarget: NSObject {
    let name: String
    let address: String
    let path: String?
    init(name: String, address: String, path: String?) { self.name = name; self.address = address; self.path = path }
}

// Marks the Taildrive submenu so results can be applied while it is open.
private final class DriveMenu: NSMenu {}

private enum MenuBarIconState: Hashable {
    case disconnected
    case connected
    case exitNodeActive
    case exitNodeWarning
    case dropHover
}

private struct MenuBarIconKey: Hashable {
    let state: MenuBarIconState
    let preventSleep: Bool
}

// Pure AppKit/CoreGraphics vector icons: a crisp 3x3 dot-matrix template icon
// for the menu bar (adapts automatically to Light/Dark mode, and switches to
// a high-contrast green tint when Prevent Sleep is active) and a rounded
// squircle application icon for alerts, notifications, and Finder.
@MainActor
private enum TrayscaleIcons {
    private static var menuBarCache: [MenuBarIconKey: NSImage] = [:]
    private static var symbolCache: [String: NSImage] = [:]
    // High-contrast emerald green readable on both Light and Dark macOS menu bars.
    private static let preventSleepColor = NSColor(srgbRed: 0.12, green: 0.78, blue: 0.35, alpha: 1.0)

    static func symbol(_ name: String) -> NSImage? {
        if let cached = symbolCache[name] { return cached }
        guard let img = NSImage(systemSymbolName: name, accessibilityDescription: nil) else { return nil }
        symbolCache[name] = img
        return img
    }

    static func menuBarIcon(state: MenuBarIconState, preventSleep: Bool = false) -> NSImage {
        let key = MenuBarIconKey(state: state, preventSleep: preventSleep)
        if let cached = menuBarCache[key] { return cached }
        let baseColor = preventSleep ? preventSleepColor : NSColor.black
        let size = NSSize(width: 18, height: 18)
        let image = NSImage(size: size, flipped: false) { _ in
            // 3x3 dot coordinates (row 0 = bottom, row 2 = top in non-flipped coords).
            let positions: [CGFloat] = [4.0, 9.0, 14.0]
            let radius: CGFloat = 1.6
            // Classic Tailscale-inspired T-pattern: middle row + bottom center active.
            func isActiveDot(col: Int, row: Int) -> Bool {
                row == 1 || (row == 0 && col == 1)
            }
            for row in 0..<3 {
                for col in 0..<3 {
                    let cx = positions[col]
                    let cy = positions[row]
                    // Reserve top-right corner for small badge in exit/warning states.
                    if (state == .exitNodeActive || state == .exitNodeWarning) && row == 2 && col == 2 {
                        continue
                    }
                    let alpha: CGFloat
                    switch state {
                    case .disconnected:
                        alpha = preventSleep ? 0.38 : 0.28
                    case .dropHover:
                        alpha = isActiveDot(col: col, row: row) ? 1.0 : 0.55
                    case .connected, .exitNodeActive, .exitNodeWarning:
                        alpha = isActiveDot(col: col, row: row) ? 1.0 : (preventSleep ? 0.38 : 0.32)
                    }
                    baseColor.withAlphaComponent(alpha).setFill()
                    let rect = NSRect(x: cx - radius, y: cy - radius, width: radius * 2, height: radius * 2)
                    NSBezierPath(ovalIn: rect).fill()
                }
            }
            switch state {
            case .disconnected:
                let slash = NSBezierPath()
                slash.move(to: NSPoint(x: 2.5, y: 2.5))
                slash.line(to: NSPoint(x: 15.5, y: 15.5))
                slash.lineWidth = 1.6
                slash.lineCapStyle = .round
                baseColor.withAlphaComponent(0.9).setStroke()
                slash.stroke()
            case .exitNodeActive:
                // Crisp upward-right egress arrow in the top-right slot.
                let arrow = NSBezierPath()
                arrow.move(to: NSPoint(x: 11.8, y: 11.8))
                arrow.line(to: NSPoint(x: 16.0, y: 16.0))
                arrow.move(to: NSPoint(x: 12.6, y: 16.0))
                arrow.line(to: NSPoint(x: 16.0, y: 16.0))
                arrow.line(to: NSPoint(x: 16.0, y: 12.6))
                arrow.lineWidth = 1.5
                arrow.lineCapStyle = .round
                arrow.lineJoinStyle = .round
                baseColor.setStroke()
                arrow.stroke()
            case .exitNodeWarning:
                // Crisp warning exclamation in the top-right slot.
                let stem = NSBezierPath()
                stem.move(to: NSPoint(x: 14.5, y: 16.4))
                stem.line(to: NSPoint(x: 14.5, y: 13.4))
                stem.lineWidth = 1.7
                stem.lineCapStyle = .round
                baseColor.setStroke()
                stem.stroke()
                baseColor.setFill()
                NSBezierPath(ovalIn: NSRect(x: 13.6, y: 10.9, width: 1.8, height: 1.8)).fill()
            case .dropHover:
                let ring = NSBezierPath(roundedRect: NSRect(x: 1.0, y: 1.0, width: 16.0, height: 16.0), xRadius: 3.5, yRadius: 3.5)
                ring.lineWidth = 1.3
                baseColor.setStroke()
                ring.stroke()
            case .connected:
                break
            }
            return true
        }
        image.isTemplate = !preventSleep
        menuBarCache[key] = image
        return image
    }

    static func appIconImage(dimension: CGFloat = 256) -> NSImage {
        let size = NSSize(width: dimension, height: dimension)
        let image = NSImage(size: size, flipped: false) { _ in
            let inset = dimension * 0.08
            let rect = NSRect(x: inset, y: inset, width: dimension - inset * 2, height: dimension - inset * 2)
            let corner = dimension * 0.20
            let bg = NSBezierPath(roundedRect: rect, xRadius: corner, yRadius: corner)
            let topColor = NSColor(calibratedRed: 0.16, green: 0.19, blue: 0.25, alpha: 1.0)
            let bottomColor = NSColor(calibratedRed: 0.09, green: 0.11, blue: 0.16, alpha: 1.0)
            if let gradient = NSGradient(starting: topColor, ending: bottomColor) {
                gradient.draw(in: bg, angle: -90)
            } else {
                topColor.setFill()
                bg.fill()
            }
            NSColor.white.withAlphaComponent(0.14).setStroke()
            bg.lineWidth = max(1, dimension * 0.012)
            bg.stroke()

            let coords: [CGFloat] = [0.29, 0.50, 0.71]
            let dotR = dimension * 0.068
            for row in 0..<3 {
                for col in 0..<3 {
                    let active = (row == 1) || (row == 0 && col == 1)
                    NSColor.white.withAlphaComponent(active ? 0.96 : 0.28).setFill()
                    let cx = dimension * coords[col]
                    let cy = dimension * coords[row]
                    NSBezierPath(ovalIn: NSRect(x: cx - dotR, y: cy - dotR, width: dotR * 2, height: dotR * 2)).fill()
                }
            }
            return true
        }
        image.isTemplate = false
        return image
    }
}

private struct ReceiveOutcome {
    let empty: Bool
    let result: CommandResult?
    let summary: ReceiveSummary?
}

private enum RoutingControlMode: Equatable {
    case ordinary, selectExitNode(ExitChoice), selectAutomaticExit(AutomaticExitChoice), clearExitNode, disableAfterClear
}

// Identify the saved selection, including auto-exit mode. The display name
// and the active peer can both change while a menu is open.
struct ExitSelection: Equatable {
    let id: String?
    let ip: String?
    let automatic: String?

    init?(_ preferences: DaemonPreferences?) {
        guard let preferences, preferences.hasExitNode else { return nil }
        id = preferences.exitNodeID
        ip = preferences.exitNodeIP
        automatic = preferences.autoExitNode
    }
}

// Capture the identity shown by the menu. Reusing a Tailscale IP after a
// profile change must never redirect the user's traffic to another device.
struct ExitChoice: Equatable {
    let target: TransferTarget
    let localID: String
    let previous: ExitSelection?

    init?(peer: PeerInfo, localID: String?, preferences: DaemonPreferences?) {
        guard let localID, !localID.isEmpty, let preferences, preferences.wantRunning == true,
              !preferences.advertisesExitNode, peer.online == true, peer.offersIPv4Default,
              let target = peer.transferTarget, target.peerID?.isEmpty == false else { return nil }
        self.target = target
        self.localID = localID
        self.previous = ExitSelection(preferences)
    }

    func matches(_ status: TailscaleStatus) -> Bool {
        guard status.backendState == "Running", status.selfNode?.id == localID,
              let canonicalTarget = TailscaleNetworkHelpers.canonicalIP(target.address),
              let peers = status.peer else { return false }
        if status.selfNode?.ips?.contains(where: { TailscaleNetworkHelpers.canonicalIP($0) == canonicalTarget }) == true {
            return false
        }
        let owners = peers.values.filter { peer in
            peer.ips?.contains { TailscaleNetworkHelpers.canonicalIP($0) == canonicalTarget } == true
        }
        guard owners.count == 1, let peer = owners.first else { return false }
        return target.matches(peer) && peer.online == true && peer.offersIPv4Default
    }

    func prepare(readStatus: () throws -> TailscaleStatus, readPreferences: () throws -> DaemonPreferences,
                 prepareHelper: () throws -> RouteHelperStatus, ping: () throws -> PingResult) throws {
        let changed = RouteHelperClientError.notPrepared("The Exit Node or connection changed. Reopen the menu and try again.")
        guard let canonicalTarget = TailscaleNetworkHelpers.canonicalIP(target.address) else { throw changed }
        // Fail fast on stale peer/preference state before probing or reconciling.
        guard matches(try readStatus()) else { throw changed }
        let beforePrefs = try readPreferences()
        guard beforePrefs.wantRunning == true, !beforePrefs.advertisesExitNode,
              ExitSelection(beforePrefs) == previous else { throw changed }
        // Online can stay true after the remote interface goes down.
        let noReply = RouteHelperClientError.notPrepared("The Exit Node did not respond. Check its connection and try again.")
        let reply: PingResult
        do { reply = try ping() }
        catch {
            if isTimeoutError(error) { throw noReply }
            throw error
        }
        guard reply.isLocalIP != true,
              let replyIP = reply.ip, TailscaleNetworkHelpers.canonicalIP(replyIP) == canonicalTarget,
              reply.err?.isEmpty != false,
              let latency = reply.latencySeconds, latency.isFinite, latency >= 0 else {
            throw noReply
        }
        // Reconcile the helper AFTER the live ping so route readiness is fresh
        // right before `tailscale set`, never stale or expired across a 3s ping.
        let helper = try prepareHelper()
        guard matches(try readStatus()) else { throw changed }
        let live = try readPreferences()
        guard live.wantRunning == true, !live.advertisesExitNode, ExitSelection(live) == previous else { throw changed }
        let ready = previous == nil ? helper.phase == "ready"
            : helper.ipv4Active && (helper.phase == "active" || helper.phase == "partial")
        guard helper.enabled, ready, (-1...5).contains(Date().timeIntervalSince1970 - helper.updatedAt) else {
            throw RouteHelperClientError.notPrepared("The IPv4 route check is no longer current. Check Managed Exit Routing and try again.")
        }
    }
}

// Automatic selection runs the same checks as a manual one, against the device
// the daemon currently recommends, before handing the choice to the daemon.
struct AutomaticExitChoice: Equatable {
    let localID: String
    let previous: ExitSelection?

    func resolve(suggestion: ExitNodeSuggestion, status: TailscaleStatus, preferences: DaemonPreferences) throws -> ExitChoice {
        guard ExitSelection(preferences) == previous, status.selfNode?.id == localID else {
            throw RouteHelperClientError.notPrepared("The Exit Node or connection changed. Reopen the menu and try again.")
        }
        guard let id = suggestion.id, !id.isEmpty,
              let peer = status.peer?.values.first(where: { $0.id == id }),
              let choice = ExitChoice(peer: peer, localID: localID, preferences: preferences) else {
            throw RouteHelperClientError.notPrepared("Tailscale has no usable Exit Node to recommend right now.")
        }
        return choice
    }
}

enum ExitClearPlan: Equatable {
    case alreadyClear, selectionChanged, needsRecovery, clear

    // A disabled helper skips route recovery. A clear issued directly to
    // headless tailscaled can leave macOS without its default route (#21395).
    static func prepare(expected: ExitSelection?,
                        readPreferences: () throws -> DaemonPreferences,
                        prepareHelper: () throws -> RouteHelperStatus) throws -> Self {
        guard let live = ExitSelection(try readPreferences()) else { return .alreadyClear }
        guard live == expected else { return .selectionChanged }
        let helper = try? prepareHelper()
        // Preparing a helper can take several seconds. A CLI, profile switch
        // or a second client may have changed the selection in the meantime.
        guard let current = ExitSelection(try readPreferences()) else { return .alreadyClear }
        guard current == live else { return .selectionChanged }
        guard let helper, helper.enabled, helper.ipv4Active,
              (-1...5).contains(Date().timeIntervalSince1970 - helper.updatedAt),
              helper.phase == "active" || helper.phase == "partial" else { return .needsRecovery }
        return .clear
    }
}

private enum ControlOutcome {
    case alreadyClear
    case needsRecovery
    case completed(CommandResult, RouteHelperResponse?, String?, endpointConfirmed: Bool?)
}

extension EgressCheckResult {
    func routingAdvice(_ helper: RouteHelperStatus?) -> String? {
        guard let helper, helper.enabled else { return nil }
        if helper.ipv4Active && ipv4 == nil && helper.ipv6Active && ipv6 == nil {
            return "Both routes are installed. Neither public IP check succeeded. Check the Exit Node’s internet connection."
        } else if helper.ipv6Active && ipv6 == nil {
            return "IPv6 routes are installed. The public IPv6 check failed. Check IPv6 connectivity on the Exit Node."
        } else if helper.ipv4Active && ipv4 == nil {
            return "IPv4 routes are installed. The public IPv4 check failed. Check IPv4 connectivity on the Exit Node."
        }
        return nil
    }
}

private enum ManagedRoutingOperations {
    // The helper owns opt-in state. A successful IPC reply alone is only an
    // acknowledgement; require a fresh prepared snapshot before changing peers.
    static func prepareSelection(cancellation: CancellationToken) throws -> RouteHelperStatus {
        let helper = RouteHelperClient()
        let deadline = ProcessInfo.processInfo.systemUptime + 6
        var previousUpdate: TimeInterval?
        var previousSequence: UInt64?
        let pollSchedule: [TimeInterval] = [0.03, 0.06, 0.1, 0.15, 0.2]
        var pollIndex = 0
        while ProcessInfo.processInfo.systemUptime < deadline {
            if cancellation.isCancelled { throw TailscaleClientError.cancelled }
            let remaining = deadline - ProcessInfo.processInfo.systemUptime
            guard remaining > 0 else { break }
            let response: RouteHelperResponse
            do {
                response = try helper.request(previousUpdate == nil ? .reconcile : .status,
                                              timeout: min(4, remaining), cancellation: cancellation)
            } catch RouteHelperClientError.cancelled {
                throw TailscaleClientError.cancelled
            }
            guard response.ok, let status = response.status else {
                throw RouteHelperClientError.notPrepared(response.error ?? "The routing helper could not prepare this connection.")
            }
            guard status.enabled else {
                throw RouteHelperClientError.notPrepared("Enable Managed Exit Routing before selecting an Exit Node.")
            }
            if let previousUpdate {
                if status.observedSinceReconcile(previousUpdate: previousUpdate,
                                                 previousSequence: previousSequence,
                                                 now: Date().timeIntervalSince1970) {
                    if ["error", "disabled", "blocked", "conflict"].contains(status.phase) {
                        throw RouteHelperClientError.notPrepared(status.message)
                    }
                    if ["ready", "active", "partial"].contains(status.phase) { return status }
                }
            } else {
                previousUpdate = status.updatedAt
                previousSequence = status.observationSequence
            }
            let delay = pollSchedule[min(pollIndex, pollSchedule.count - 1)]
            pollIndex += 1
            guard cancellation.wait(for: delay) else { throw TailscaleClientError.cancelled }
        }
        throw RouteHelperClientError.notPrepared("Managed routing is not ready yet. Check its status and try again after it identifies the physical connection and Tailscale interface.")
    }

    static func disableAfterClearing(cancellation: CancellationToken) throws -> RouteHelperResponse {
        let helper = RouteHelperClient()
        do { _ = try helper.request(.reconcile, cancellation: cancellation) }
        catch RouteHelperClientError.cancelled { throw TailscaleClientError.cancelled }
        let deadline = ProcessInfo.processInfo.systemUptime + 5
        var lastResponse: RouteHelperResponse?
        let pollSchedule: [TimeInterval] = [0.05, 0.1, 0.2, 0.3]
        var pollIndex = 0
        while ProcessInfo.processInfo.systemUptime < deadline {
            if cancellation.isCancelled { throw TailscaleClientError.cancelled }
            let remaining = deadline - ProcessInfo.processInfo.systemUptime
            guard remaining > 0 else { break }
            let response: RouteHelperResponse
            do {
                response = try helper.request(.disable, timeout: min(4, remaining), cancellation: cancellation)
            } catch RouteHelperClientError.cancelled {
                throw TailscaleClientError.cancelled
            }
            lastResponse = response
            if response.ok { return response }
            let delay = pollSchedule[min(pollIndex, pollSchedule.count - 1)]
            pollIndex += 1
            guard cancellation.wait(for: delay) else { throw TailscaleClientError.cancelled }
        }
        return lastResponse ?? RouteHelperResponse(ok: false, error: "The helper has not finished clearing the previous Exit Node. Try disabling managed routing again.")
    }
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
    var onRightClick: (() -> Void)?
    var onHover: ((Bool) -> Void)?
    // The flag is true when Option is held: collect the files without a menu.
    var onDrop: ((NSPasteboard, Bool) -> Void)?

    override init(frame: NSRect) {
        super.init(frame: frame)
        registerForDraggedTypes(DrawerIntake.types)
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
        } else if event.modifierFlags.contains(.control) {
            onRightClick?()
        } else {
            onClick?()
        }
    }

    override func rightMouseDown(with event: NSEvent) { onRightClick?() }

    override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation {
        guard sender.draggingSourceOperationMask.contains(.copy), DrawerIntake.accepts(sender.draggingPasteboard) else { return [] }
        onHover?(true)
        return .copy
    }

    override func draggingUpdated(_ sender: NSDraggingInfo) -> NSDragOperation {
        sender.draggingSourceOperationMask.contains(.copy) ? .copy : []
    }

    override func draggingExited(_ sender: NSDraggingInfo?) { onHover?(false) }
    override func draggingEnded(_ sender: NSDraggingInfo) { onHover?(false) }

    override func prepareForDragOperation(_ sender: NSDraggingInfo) -> Bool { DrawerIntake.accepts(sender.draggingPasteboard) }

    override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        onHover?(false)
        onDrop?(sender.draggingPasteboard, NSEvent.modifierFlags.contains(.option))
        return true
    }
}

final class ServeEntryBox: NSObject {
    let entry: ServeEntry
    init(_ entry: ServeEntry) { self.entry = entry }
}

@MainActor
final class ServeEditorController: NSObject {
    let container: NSView
    let modePopup: NSPopUpButton
    let protocolPopup: NSPopUpButton
    let portField: NSTextField
    let funnelPortPopup: NSPopUpButton
    let mountPathLabel: NSTextField
    let mountPathField: NSTextField
    let proxyProtocolLabel: NSTextField
    let proxyProtocolPopup: NSPopUpButton
    let targetField: NSTextField
    let browseButton: NSButton

    init(initialFunnel: Bool) {
        container = NSView(frame: NSRect(x: 0, y: 0, width: 420, height: 220))

        func makeLabel(_ text: String, y: CGFloat) -> NSTextField {
            let label = NSTextField(labelWithString: text)
            label.frame = NSRect(x: 0, y: y, width: 118, height: 22)
            label.alignment = .right
            label.font = .systemFont(ofSize: 12, weight: .medium)
            return label
        }

        modePopup = NSPopUpButton(frame: NSRect(x: 126, y: 192, width: 294, height: 24), pullsDown: false)
        modePopup.addItems(withTitles: ["Tailnet Serve (Private)", "Tailscale Funnel (Public Internet)"])
        modePopup.selectItem(at: initialFunnel ? 1 : 0)

        protocolPopup = NSPopUpButton(frame: NSRect(x: 126, y: 158, width: 294, height: 24), pullsDown: false)

        portField = NSTextField(frame: NSRect(x: 126, y: 124, width: 120, height: 22))
        portField.stringValue = "443"
        portField.placeholderString = "443"

        funnelPortPopup = NSPopUpButton(frame: NSRect(x: 126, y: 123, width: 120, height: 24), pullsDown: false)
        funnelPortPopup.addItems(withTitles: ServeCommandBuilder.funnelAllowedPorts.map { String($0) })
        funnelPortPopup.selectItem(at: 0)

        mountPathLabel = makeLabel("Mount Path:", y: 90)
        mountPathField = NSTextField(frame: NSRect(x: 126, y: 90, width: 294, height: 22))
        mountPathField.stringValue = "/"
        mountPathField.placeholderString = "/ or /api"

        proxyProtocolLabel = makeLabel("PROXY Protocol:", y: 90)
        proxyProtocolPopup = NSPopUpButton(frame: NSRect(x: 126, y: 89, width: 180, height: 24), pullsDown: false)
        proxyProtocolPopup.addItems(withTitles: ["Off", "Version 1", "Version 2"])

        targetField = NSTextField(frame: NSRect(x: 126, y: 54, width: 214, height: 22))
        targetField.placeholderString = "3000, http://127.0.0.1:3000, or /path"

        browseButton = NSButton(title: "Browse…", target: nil, action: nil)
        browseButton.bezelStyle = .rounded
        browseButton.frame = NSRect(x: 344, y: 51, width: 76, height: 28)

        let hint = NSTextField(wrappingLabelWithString: "Target can be a local port (3000), URL (http://127.0.0.1:3000 or https+insecure://localhost:8443), file/folder path, or text:<value>. Runs in background (--bg --yes).")
        hint.frame = NSRect(x: 10, y: 4, width: 410, height: 40)
        hint.font = .systemFont(ofSize: 11)
        hint.textColor = .secondaryLabelColor

        super.init()

        container.addSubview(makeLabel("Exposure:", y: 193))
        container.addSubview(modePopup)
        container.addSubview(makeLabel("Protocol:", y: 159))
        container.addSubview(protocolPopup)
        container.addSubview(makeLabel("External Port:", y: 125))
        container.addSubview(portField)
        container.addSubview(funnelPortPopup)
        container.addSubview(mountPathLabel)
        container.addSubview(mountPathField)
        container.addSubview(proxyProtocolLabel)
        container.addSubview(proxyProtocolPopup)
        container.addSubview(makeLabel("Local Target:", y: 55))
        container.addSubview(targetField)
        container.addSubview(browseButton)
        container.addSubview(hint)

        modePopup.target = self
        modePopup.action = #selector(modeChanged)
        protocolPopup.target = self
        protocolPopup.action = #selector(protocolChanged)
        browseButton.target = self
        browseButton.action = #selector(browseTarget)

        rebuildProtocolMenu(keeping: .https)
        syncFieldVisibility()
    }

    var isFunnel: Bool { modePopup.indexOfSelectedItem == 1 }

    var selectedProtocol: ServeProtocol {
        let title = protocolPopup.titleOfSelectedItem ?? "HTTPS"
        return ServeProtocol.allCases.first { $0.displayName == title } ?? .https
    }

    var selectedPort: UInt16? {
        if isFunnel {
            return UInt16(funnelPortPopup.titleOfSelectedItem ?? "")
        }
        return UInt16(portField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines))
    }

    var selectedProxyProtocol: Int? {
        let idx = proxyProtocolPopup.indexOfSelectedItem
        return idx > 0 ? idx : nil
    }

    private func rebuildProtocolMenu(keeping previous: ServeProtocol) {
        let allowed = ServeProtocol.allCases.filter { !isFunnel || $0.allowedInFunnel }
        protocolPopup.removeAllItems()
        protocolPopup.addItems(withTitles: allowed.map(\.displayName))
        if let match = allowed.first(where: { $0 == previous }) {
            protocolPopup.selectItem(withTitle: match.displayName)
        } else {
            protocolPopup.selectItem(at: 0)
        }
    }

    private func syncFieldVisibility() {
        let funnel = isFunnel
        let proto = selectedProtocol
        portField.isHidden = funnel
        funnelPortPopup.isHidden = !funnel
        let isWeb = proto.supportsMountPath
        mountPathLabel.isHidden = !isWeb
        mountPathField.isHidden = !isWeb
        proxyProtocolLabel.isHidden = isWeb
        proxyProtocolPopup.isHidden = isWeb
        browseButton.isEnabled = isWeb
        if !funnel && portField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            portField.stringValue = proto == .http ? "80" : "443"
        }
    }

    @objc private func modeChanged() {
        let previous = selectedProtocol
        rebuildProtocolMenu(keeping: previous)
        syncFieldVisibility()
    }

    @objc private func protocolChanged() {
        if !isFunnel {
            let current = portField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
            if selectedProtocol == .http && current == "443" { portField.stringValue = "80" }
            else if selectedProtocol == .https && current == "80" { portField.stringValue = "443" }
        }
        syncFieldVisibility()
    }

    @objc private func browseTarget() {
        let panel = NSOpenPanel()
        panel.title = "Choose File or Folder to Serve"
        panel.canChooseFiles = true
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false
        panel.canCreateDirectories = false
        if panel.runModal() == .OK, let url = panel.url {
            targetField.stringValue = url.path
        }
    }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
    private let logger = Logger(subsystem: "local.trayscale.app", category: "application")
    private let defaults = UserDefaults.standard
    private let legacyBundleIdentifier = "local.tailscaletray.app"
    private let legacyMigrationDoneKey = "MigratedFromLegacyTailscaleTrayV1"
    private let autoReceiveKey = "TaildropAutoReceiveEnabled"
    private let downloadDirectoryKey = "TaildropDownloadDirectory"
    private let routingEnabledCacheKey = "ManagedRoutingLastKnownEnabled"
    private let sleepLidKey = "PreventSleepWithLidClosed"
    private let sleepDisplayKey = "PreventSleepKeepsDisplayOn"
    private let sleepTimerEndKey = "PreventSleepTimerEnd"
    private var statusItem: NSStatusItem!
    private let mainMenu = NSMenu()
    private var openMenu: NSMenu?
    private var notifier: NativeNotifier?
    private var client: TailscaleClient!
    private var watcher: TailscaleBusWatcher?
    private var status: TailscaleStatus? {
        didSet {
            if egressToken != nil {
                if oldValue?.backendState != status?.backendState || oldValue?.selfNode?.id != status?.selfNode?.id {
                    cancelEgressCheck()
                } else {
                    let oldExit = peers.first { $0.exitNode == true }?.transferTarget
                    let newExit = status?.peer?.values.first { $0.exitNode == true }
                    if let oldExit, let newExit {
                        if !oldExit.matches(newExit) { cancelEgressCheck() }
                    } else if oldExit != nil || newExit != nil {
                        cancelEgressCheck()
                    }
                }
            }
            // Build the menu's device lists once per snapshot, not on each
            // hover, helper poll or submenu construction.
            peers = (status?.peer ?? [:]).values.sorted {
                $0.displayName.localizedStandardCompare($1.displayName) == .orderedAscending
            }
            let owner = status?.selfNode?.userID
            func isMine(_ peer: PeerInfo) -> Bool { owner != nil && owner != 0 && peer.userID == owner }
            let onlineFirst = peers.filter { $0.online == true } + peers.filter { $0.online != true }
            ownPeers = onlineFirst.filter(isMine)
            otherPeers = onlineFirst.filter { !isMine($0) }
        }
    }
    private var peers: [PeerInfo] = []
    private var ownPeers: [PeerInfo] = []
    private var otherPeers: [PeerInfo] = []
    private var preferences: DaemonPreferences? {
        didSet {
            if egressToken != nil, ExitSelection(oldValue) != ExitSelection(preferences) { cancelEgressCheck() }
        }
    }
    private var profiles: [TailscaleProfile] = []
    private var currentProfileID: String?
    private var profileRefresh = StatusRefreshQueue()
    private var lastProfileRefresh: TimeInterval?
    private var serveConfig: ServeConfig?
    private var serveError: String?
    private var serveRefresh = StatusRefreshQueue()
    private var lastServeRefresh: TimeInterval?
    private var pingCache: [String: (summary: String, date: Date)] = [:]
    private var pingInFlight: [String: CancellationToken] = [:]
    private var egressToken: CancellationToken?
    private var canCheckEgress: Bool {
        egressToken == nil && controlToken == nil && !routingCommandInFlight && !sleeping && !terminating
    }
    private var daemonReachable = false
    private var running = false
    private var hovering = false
    private var statusRefresh = StatusRefreshQueue()
    private var lastIcon: MenuBarIconKey?
    private var preventSleepEnabled = false
    // The system-wide pmset setting. It outlives this app; the assertions do not.
    private var lidSleepDisabled = false
    private var sleepAssertions: [IOPMAssertionID] = []
    private var sleepTimerEnd: Date?
    private var sleepTimerMinutes: Int?
    private var sleepTimer: Timer?
    private var driveShares: [DriveShare]?
    private var remoteDrives: RemoteDriveListing?
    private var remoteDriveError: String?
    private var driveMounts: [DriveMount] = []
    private var driveActionsInFlight: Set<String> = []
    private var remoteDriveRefresh = StatusRefreshQueue()
    private var lastRemoteDriveRefresh: TimeInterval?
    private var sleepRefreshInFlight = false
    private var sleepToggleInFlight = false
    private var sleepStateGeneration = 0
    private var menuOpenPending = false
    private var openMenuNeedsUpdate = false
    private var periodicRefreshWork: DispatchWorkItem?
    private var routingPollWork: DispatchWorkItem?
    private var routingStatus: RouteHelperStatus? {
        didSet {
            if egressToken != nil, oldValue?.physicalInterface != routingStatus?.physicalInterface ||
                oldValue?.tunnelInterface != routingStatus?.tunnelInterface ||
                oldValue?.ipv4Active != routingStatus?.ipv4Active || oldValue?.ipv6Active != routingStatus?.ipv6Active {
                cancelEgressCheck()
            }
        }
    }
    private var routingError: String?
    private var routingPollInFlight = false
    private var routingCommandInFlight = false
    private var routingGeneration = 0
    private var lastRoutingPollUptime: TimeInterval?
    private var refreshWork: DispatchWorkItem?
    private var watchError: String?
    private var statusError: String?
    private var preferenceError: String?
    private var authURL: URL?
    private var lastNotice: RecentNotice?
    private var terminating = false
    private var sleeping = false
    private var preflightToken: CancellationToken?
    private var controlToken: CancellationToken?
    private var controlStatusLabel: String?
    private var sends: [UUID: (String, CancellationToken)] = [:]
    private var validatingSelection = false
    private var drawer = FileDrawer(directory: FileDrawer.defaultDirectory)
    private var drawerWindow: DrawerWindow?

    // State is owned exclusively by the main thread. No blocking CLI call runs here.
    private var inboxGeneration = 0
    private var inboxToken: CancellationToken?
    private var inboxRetry: DispatchWorkItem?
    private var inboxRetrySeconds: TimeInterval = 2
    private var consecutiveInboxTimeouts = 0
    private var lastInboxError: String?
    private var receiveToken: CancellationToken?
    private var manualReceivePending = false

    private var autoReceiveEnabled: Bool {
        get { defaults.object(forKey: autoReceiveKey) == nil || defaults.bool(forKey: autoReceiveKey) }
        set { defaults.set(newValue, forKey: autoReceiveKey) }
    }

    private var managedRoutingEnabled: Bool {
        routingStatus?.enabled ?? defaults.bool(forKey: routingEnabledCacheKey)
    }

    private var routingSnapshotIsFresh: Bool {
        guard routingError == nil, let snapshot = routingStatus else { return false }
        let age = Date().timeIntervalSince1970 - snapshot.updatedAt
        // Idle observations are refreshed by the helper's 15-second fallback.
        // This display grace period does not relax the five-second preflight
        // required immediately before selecting another Exit Node.
        return age >= -1 && age <= 25
    }

    private var routingSummary: String {
        guard routingError == nil, let snapshot = routingStatus else { return "Helper unavailable" }
        if snapshot.phase == "conflict", routingSnapshotIsFresh { return "Route conflict — needs attention" }
        guard snapshot.enabled else { return "Disabled" }
        guard routingSnapshotIsFresh else { return "Awaiting current route check" }
        switch snapshot.phase {
        case "ready": return "Ready for Exit Node selection"
        case "active": return "IPv4 and IPv6 routes installed"
        case "partial":
            if snapshot.ipv6Conflict == true { return "IPv4 routes installed · IPv6 route conflict" }
            if snapshot.physicalIPv6Observed == false { return "IPv4 routes installed · No trusted IPv6 path observed" }
            if snapshot.physicalIPv6Observed == true { return "IPv4 routes installed · IPv6 uncovered" }
            return "IPv4 routes installed · IPv6 coverage unknown"
        case "preparing": return "Preparing routes…"
        case "restoring": return "Restoring routes…"
        case "waiting": return "Waiting for network or Tailscale"
        case "error", "blocked": return "Needs attention"
        default: return snapshot.phase.replacingOccurrences(of: "_", with: " ").capitalized
        }
    }

    private var downloadDirectory: URL {
        if let path = defaults.string(forKey: downloadDirectoryKey), path.hasPrefix("/") {
            return URL(fileURLWithPath: path, isDirectory: true)
        }
        return FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Downloads", isDirectory: true)
    }

    private func migrateLegacyPreferencesIfNeeded() {
        guard !defaults.bool(forKey: legacyMigrationDoneKey) else { return }
        if let legacy = defaults.persistentDomain(forName: legacyBundleIdentifier) {
            if defaults.object(forKey: autoReceiveKey) == nil,
               let value = legacy[autoReceiveKey] as? NSNumber,
               CFGetTypeID(value) == CFBooleanGetTypeID() {
                defaults.set(value.boolValue, forKey: autoReceiveKey)
            }
            if defaults.object(forKey: downloadDirectoryKey) == nil,
               let path = legacy[downloadDirectoryKey] as? String, path.hasPrefix("/") {
                defaults.set(path, forKey: downloadDirectoryKey)
            }
        }
        defaults.set(true, forKey: legacyMigrationDoneKey)
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.applicationIconImage = TrayscaleIcons.appIconImage()
        if geteuid() == 0 {
            let alert = NSAlert()
            alert.messageText = "Please run as a regular user"
            alert.informativeText = "Do not run Trayscale with sudo or as root. Manage daemon permissions via the tailscaled operator setting instead."
            alert.runModal()
            NSApp.terminate(nil)
            return
        }
        if let legacy = NSRunningApplication.runningApplications(withBundleIdentifier: legacyBundleIdentifier).first {
            let alert = NSAlert()
            alert.messageText = "Legacy TailscaleTray Is Running"
            alert.informativeText = "Quit TailscaleTray from its menu bar icon, then reopen Trayscale so the two apps do not access the same Taildrop inbox simultaneously."
            alert.runModal()
            legacy.activate(options: [])
            NSApp.terminate(nil)
            return
        }
        if let id = Bundle.main.bundleIdentifier,
           let existing = NSRunningApplication.runningApplications(withBundleIdentifier: id)
            .first(where: { $0.processIdentifier != ProcessInfo.processInfo.processIdentifier }) {
            if existing.bundleURL?.resolvingSymlinksInPath() != Bundle.main.bundleURL.resolvingSymlinksInPath() {
                let alert = NSAlert()
                alert.messageText = "Another Trayscale instance is already running"
                alert.informativeText = "Please quit the running app from its menu and relaunch this one. Only one instance may run at a time so two apps do not access the same inbox simultaneously."
                alert.runModal()
            }
            existing.activate(options: [])
            NSApp.terminate(nil)
            return
        }

        migrateLegacyPreferencesIfNeeded()
        do {
            client = TailscaleClient(configuration: try RuntimeConfiguration.load())
        } catch {
            let alert = NSAlert()
            alert.messageText = "Please check Trayscale configuration"
            alert.informativeText = error.localizedDescription
            alert.alertStyle = .critical
            alert.runModal()
            NSApp.terminate(nil)
            return
        }

        notifier = NativeNotifier()
        logger.info("Trayscale started")
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        mainMenu.delegate = self
        mainMenu.autoenablesItems = false
        if let button = statusItem.button {
            button.target = self
            button.action = #selector(statusItemClicked(_:))
            button.sendAction(on: [.leftMouseUp, .rightMouseUp])
            button.setAccessibilityLabel("Tailscale")
            let dropView = StatusBarDropView(frame: button.bounds)
            dropView.autoresizingMask = [.width, .height]
            dropView.onClick = { [weak self] in self?.openMainMenu() }
            dropView.onRightClick = { [weak self] in self?.toggleSleepPrevention() }
            dropView.onHover = { [weak self] value in self?.hovering = value; self?.updateIcon() }
            dropView.onDrop = { [weak self] pasteboard, quiet in self?.receiveDrop(pasteboard, quiet: quiet) }
            button.addSubview(dropView)
        }
        drawer.onChange = { [weak self] in self?.drawerChanged() }
        drawer.onError = { [weak self] in self?.notify("File Drawer Problem", $0) }
        drawer.load()
        updateIcon()
        notifier?.requestPermission()
        startBusWatcher()
        refreshStatus()
        refreshSleepPrevention()
        refreshRoutingHelper(force: true)
        schedulePeriodicRefresh()
        let workspace = NSWorkspace.shared.notificationCenter
        workspace.addObserver(self, selector: #selector(willSleep), name: NSWorkspace.willSleepNotification, object: nil)
        workspace.addObserver(self, selector: #selector(didWake), name: NSWorkspace.didWakeNotification, object: nil)
    }

    func applicationWillTerminate(_ notification: Notification) {
        terminating = true
        logger.info("Stopping Trayscale subprocesses")
        periodicRefreshWork?.cancel(); periodicRefreshWork = nil
        routingPollWork?.cancel(); routingPollWork = nil
        refreshWork?.cancel()
        cancelEgressCheck()
        preflightToken?.cancel()
        controlToken?.cancel()
        receiveToken?.cancel()
        sends.values.forEach { $0.1.cancel() }
        pingInFlight.values.forEach { $0.cancel() }
        stopInboxWait()
        watcher?.stop()
        ProcessExecutor.shared.cancelAllAndWait(timeout: 2.5)
        NSWorkspace.shared.notificationCenter.removeObserver(self)
    }

    @objc private func willSleep() {
        sleeping = true
        periodicRefreshWork?.cancel(); periodicRefreshWork = nil
        routingPollWork?.cancel(); routingPollWork = nil
        refreshWork?.cancel(); refreshWork = nil
        cancelEgressCheck()
        preflightToken?.cancel()
        statusRefresh.invalidate()
        profileRefresh.invalidate()
        lastProfileRefresh = nil
        stopInboxWait()
    }

    @objc private func didWake() {
        sleeping = false
        consecutiveInboxTimeouts = 0
        inboxRetrySeconds = 2
        watcher?.reconnect()
        refreshStatus()
        refreshSleepPrevention()
        sleepTimerFired()
        refreshRoutingHelper(force: true)
        schedulePeriodicRefresh()
    }

    private func schedulePeriodicRefresh() {
        periodicRefreshWork?.cancel()
        periodicRefreshWork = nil
        guard !terminating, !sleeping else { return }
        // With a healthy IPN event stream pushing state/prefs immediately and
        // instant ~1ms native refresh on menu open, idle background polls need
        // only run every 120s (20s when recovering from stream/daemon loss).
        let interval: TimeInterval = (watchError == nil && daemonReachable && running && openMenu == nil) ? 120 : 20
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.periodicRefreshWork = nil
            self.refreshStatus()
            self.refreshSleepPrevention()
            self.schedulePeriodicRefresh()
        }
        periodicRefreshWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + interval, execute: work)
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
            statusRefresh.invalidate()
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
        guard statusRefresh.begin(completion: completion) else { return }
        refreshWork?.cancel()
        refreshWork = nil
        let currentClient = client!
        DispatchQueue.global(qos: .utility).async { [weak self] in
            let stateResult = Result { try currentClient.status() }
            let prefsResult = Result { try currentClient.preferences() }
            DispatchQueue.main.async {
                guard let self, !self.terminating else { return }
                guard let completions = self.statusRefresh.finish() else {
                    if !self.sleeping { self.scheduleRefresh() }
                    return
                }
                switch stateResult {
                case .success(let state):
                    let changed = self.status?.selfNode?.id != state.selfNode?.id
                        || self.status?.selfNode?.userID != state.selfNode?.userID
                    self.status = state
                    self.statusError = nil
                    self.daemonReachable = true
                    self.running = state.backendState == "Running"
                    if self.running { self.authURL = nil }
                    else if let url = state.authURL, !url.isEmpty { self.updateAuthURL(url) }
                    if changed { self.resetProfileState() }
                    self.refreshProfiles()
                    self.refreshServeConfig()
                case .failure(let error):
                    self.status = nil
                    self.daemonReachable = false
                    self.running = false
                    self.authURL = nil
                    self.statusError = error.localizedDescription
                    self.resetProfileState()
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
                self.schedulePeriodicRefresh()
                self.updateOpenMainMenu()
                completions.forEach { $0() }
            }
        }
    }

    private func resetProfileState() {
        cancelEgressCheck()
        pingInFlight.values.forEach { $0.cancel() }
        pingInFlight.removeAll()
        profileRefresh.invalidate()
        lastProfileRefresh = nil
        profiles = []
        currentProfileID = nil
        serveRefresh.invalidate()
        lastServeRefresh = nil
        serveConfig = nil
        serveError = nil
        driveShares = nil
        remoteDriveRefresh.invalidate()
        lastRemoteDriveRefresh = nil
        remoteDrives = nil
        remoteDriveError = nil
        pingCache.removeAll()
        stopInboxWait()
    }

    // Optional account endpoints may be slow or unavailable. They must not
    // delay connection changes, Taildrop, or settings completions.
    private func refreshProfiles() {
        let now = ProcessInfo.processInfo.systemUptime
        if let last = lastProfileRefresh, now - last < 60 { return }
        guard daemonReachable, !sleeping, profileRefresh.begin() else { return }
        lastProfileRefresh = now
        let currentClient = client!
        DispatchQueue.global(qos: .utility).async { [weak self] in
            let listResult = Result { try currentClient.profiles() }
            let currentResult = Result { try currentClient.currentProfile() }
            DispatchQueue.main.async {
                guard let self, !self.terminating else { return }
                guard self.profileRefresh.finish() != nil else {
                    self.refreshProfiles()
                    return
                }
                if case .success(let list) = listResult {
                    self.profiles = list
                } else {
                    // Retry on the next refresh instead of hiding accounts for 60s.
                    self.lastProfileRefresh = nil
                }
                if case .success(let current) = currentResult {
                    self.currentProfileID = current?.id
                }
                self.updateOpenMainMenu()
            }
        }
    }

    private func refreshServeConfig(force: Bool = false) {
        // A forced read must not settle for a response that predates the change.
        if force { serveRefresh.invalidate() }
        let now = ProcessInfo.processInfo.systemUptime
        if !force, let last = lastServeRefresh, now - last < 30 { return }
        guard daemonReachable, running, !sleeping, serveRefresh.begin() else { return }
        lastServeRefresh = now
        let currentClient = client!
        DispatchQueue.global(qos: .utility).async { [weak self] in
            let result = Result { try currentClient.serveConfig() }
            let shares = try? currentClient.driveShares()
            DispatchQueue.main.async {
                guard let self, !self.terminating else { return }
                guard self.serveRefresh.finish() != nil else {
                    self.refreshServeConfig(force: true)
                    return
                }
                self.driveShares = shares
                switch result {
                case .success(let config):
                    self.serveConfig = config
                    self.serveError = nil
                case .failure(let error):
                    self.serveError = error.localizedDescription
                    self.lastServeRefresh = nil
                }
                self.updateOpenMainMenu()
            }
        }
    }

    // Each lookup contacts other devices, so run it only when the user opens the
    // menu or asks for a refresh, never from the background poll.
    private func refreshRemoteDrives(force: Bool = false) {
        let now = ProcessInfo.processInfo.systemUptime
        if !force, let last = lastRemoteDriveRefresh, now - last < 30 { return }
        guard daemonReachable, running, !sleeping, !terminating, remoteDriveRefresh.begin() else { return }
        lastRemoteDriveRefresh = now
        let currentClient = client!
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let result = Result { try currentClient.remoteDrives() }
            DispatchQueue.main.async {
                guard let self, !self.terminating else { return }
                // The account changed during the lookup; drop its result.
                guard self.remoteDriveRefresh.finish() != nil else {
                    if self.openMenu === self.mainMenu { self.refreshRemoteDrives(force: true) }
                    return
                }
                switch result {
                case .success(let listing):
                    self.remoteDrives = listing
                    self.remoteDriveError = nil
                case .failure(let error):
                    self.remoteDrives = nil
                    self.remoteDriveError = error.localizedDescription
                    self.lastRemoteDriveRefresh = nil
                }
                self.updateOpenDriveMenu()
                self.updateOpenMainMenu()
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
        let ipv4AndIPv6Covered = routingStatus?.phase == "active" && routingStatus?.ipv4Active == true && routingStatus?.ipv6Active == true
        let ipv4CoveredNoPhysicalIPv6 = routingStatus?.phase == "partial" && routingStatus?.ipv4Active == true
            && routingStatus?.physicalIPv6Observed == false && routingStatus?.ipv6Conflict != true
        let exitCovered = routingSnapshotIsFresh && routingStatus?.enabled == true
            && (ipv4AndIPv6Covered || ipv4CoveredNoPhysicalIPv6)
        let iconState: MenuBarIconState
        if hovering { iconState = .dropHover }
        else if !daemonReachable || !running { iconState = .disconnected }
        else if hasExit { iconState = exitCovered ? .exitNodeActive : .exitNodeWarning }
        else { iconState = .connected }
        let iconKey = MenuBarIconKey(state: iconState, preventSleep: preventSleepEnabled)
        if iconKey != lastIcon {
            let icon = TrayscaleIcons.menuBarIcon(state: iconState, preventSleep: preventSleepEnabled)
            icon.accessibilityDescription = "Tailscale"
            button.image = icon
            lastIcon = iconKey
        }
        let badge = drawer.items.isEmpty ? "" : " \(drawer.items.count)"
        if button.title != badge {
            button.imagePosition = badge.isEmpty ? .imageOnly : .imageLeft
            button.font = .monospacedDigitSystemFont(ofSize: 11, weight: .medium)
            button.title = badge
            statusItem.length = badge.isEmpty ? NSStatusItem.squareLength : NSStatusItem.variableLength
        }
        button.highlight(hovering || openMenu != nil)
        let state = daemonReachable ? (running ? "Connected" : "Disconnected") : "Checking daemon connection"
        let transfers = sends.count + (receiveToken == nil ? 0 : 1)
        let transferSuffix = transfers > 0 ? " · \(transfers) \(transfers == 1 ? "transfer" : "transfers")" : ""
        let routingSuffix = hasExit ? " · Exit routing: \(routingSummary)" : ""
        let sleepSuffix = sleepToggleInFlight ? " · Updating Prevent Sleep…" : (preventSleepEnabled ? " · Prevent Sleep" : "")
        let controlSuffix = controlStatusLabel.map { " · \($0)" } ?? ""
        let drawerSuffix = drawer.items.isEmpty ? "" : " · File Drawer: \(drawer.countLabel)"
        let detail = "Tailscale: \(state)\(routingSuffix)\(sleepSuffix)\(transferSuffix)\(controlSuffix)\(drawerSuffix)"
        if button.toolTip != detail {
            button.toolTip = detail
            button.setAccessibilityLabel(detail)
        }
    }

    private func notify(_ title: String, _ message: String, system: Bool = true) {
        guard !terminating else { return }
        // Titles may contain a device name. Keep it private in unified logs.
        logger.info("\(title, privacy: .private)")
        lastNotice = RecentNotice(title: title, message: String(message.prefix(4000)), date: Date())
        if system { notifier?.post(title: title, message: message) }
    }
}

@MainActor
private extension AppDelegate {
    private var routingPollInterval: TimeInterval {
        if openMenu != nil { return 2 }
        if routingStatus == nil { return 60 }
        guard managedRoutingEnabled, routingError == nil, let snapshot = routingStatus else { return 30 }
        switch snapshot.phase {
        case "preparing", "restoring", "waiting", "conflict", "error", "degraded", "blocked":
            return 2
        case "active", "partial":
            return 5
        case "ready":
            return preferences?.hasExitNode == true ? 2 : 10
        default:
            return 5
        }
    }

    private func scheduleNextRoutingPoll() {
        routingPollWork?.cancel()
        routingPollWork = nil
        guard !terminating, !sleeping else { return }
        let delay = routingPollInterval
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.routingPollWork = nil
            self.refreshRoutingHelper()
        }
        routingPollWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
    }

    func refreshRoutingHelper(force: Bool = false) {
        guard !terminating, !sleeping else { return }
        guard !routingPollInFlight, !routingCommandInFlight, controlToken == nil else {
            scheduleNextRoutingPoll()
            return
        }
        let now = ProcessInfo.processInfo.systemUptime
        if !force, let last = lastRoutingPollUptime, now - last < routingPollInterval {
            scheduleNextRoutingPoll()
            return
        }
        routingPollWork?.cancel()
        routingPollWork = nil
        lastRoutingPollUptime = now
        routingPollInFlight = true
        let generation = routingGeneration
        DispatchQueue.global(qos: .utility).async { [weak self] in
            let result = Result { try RouteHelperClient().request(.status) }
            DispatchQueue.main.async {
                guard let self, !self.terminating else { return }
                self.routingPollInFlight = false
                if self.routingGeneration == generation {
                    switch result {
                    case .success(let response): self.applyRoutingResponse(response)
                    case .failure(let error):
                        self.routingError = error.localizedDescription
                        // Keep only the last-known opt-in state, never treat stale
                        // route flags as current when the service is unavailable.
                        self.updateIcon()
                    }
                    self.updateOpenMainMenu()
                }
                self.scheduleNextRoutingPoll()
            }
        }
    }

    func applyRoutingResponse(_ response: RouteHelperResponse) {
        if let snapshot = response.status {
            routingStatus = snapshot
            if defaults.bool(forKey: routingEnabledCacheKey) != snapshot.enabled {
                defaults.set(snapshot.enabled, forKey: routingEnabledCacheKey)
            }
        }
        routingError = response.ok ? nil : (response.error ?? "The routing helper could not complete the request.")
        updateIcon()
    }

    private var routingHelperNeedsUpdate: Bool {
        guard routingSnapshotIsFresh, let helperVersion = routingStatus?.helperVersion else { return false }
        return helperVersion != RouteHelperLocation.helperVersion
    }

    private var routingShortStatus: String {
        guard routingError == nil, let snapshot = routingStatus else { return "Setup" }
        if snapshot.phase == "conflict", routingSnapshotIsFresh { return "Conflict" }
        if routingHelperNeedsUpdate { return "Update" }
        guard snapshot.enabled else { return "Disabled" }
        guard routingSnapshotIsFresh else { return "Checking" }
        switch snapshot.phase {
        case "ready": return "Ready"
        case "active": return "Active"
        case "partial":
            if snapshot.ipv6Conflict == true { return "IPv4 · IPv6 Conflict" }
            if snapshot.physicalIPv6Observed == false { return "Active (IPv4)" }
            return "IPv4 Only"
        case "preparing": return "Preparing"
        case "restoring": return "Restoring"
        case "waiting": return "Waiting"
        case "error", "blocked": return "Error"
        default: return snapshot.phase.capitalized
        }
    }

    func appendRoutingMenu(to menu: NSMenu) {
        let routingMenu = NSMenu()
        routingMenu.autoenablesItems = false
        routingMenu.addItem(item(routingSummary))
        if let snapshot = routingStatus, routingSnapshotIsFresh {
            if let helperVersion = snapshot.helperVersion,
               helperVersion != RouteHelperLocation.helperVersion {
                let updateItem = item("Helper Update Needed (v\(helperVersion) vs v\(RouteHelperLocation.helperVersion))…", #selector(showRoutingHelperSetup))
                updateItem.toolTip = "Rerun install_route_helper.sh to update the installed privileged helper."
                routingMenu.addItem(updateItem)
            }
            routingMenu.addItem(item("IPv4 routes: \(snapshot.ipv4Active ? "Installed" : "Not active")"))
            let ipv6Label: String
            if snapshot.ipv6Active { ipv6Label = "Installed" }
            else if snapshot.ipv6Conflict == true { ipv6Label = "Conflict (left unmanaged)" }
            else if snapshot.physicalIPv6Observed == false { ipv6Label = "No physical IPv6 observed" }
            else if snapshot.physicalIPv6Observed == true { ipv6Label = "Not covered (potential direct egress)" }
            else { ipv6Label = "Not active" }
            routingMenu.addItem(item("IPv6 routes: \(ipv6Label)"))
            if let dnsAdvisory = snapshot.dnsAdvisory {
                let dnsItem = item("DNS advisory: check Routing Details…", #selector(showRoutingDetails))
                dnsItem.toolTip = dnsAdvisory
                routingMenu.addItem(dnsItem)
            }
        }
        routingMenu.addItem(.separator())
        let title: String
        if routingCommandInFlight { title = "Updating Managed Routing…" }
        else if routingStatus == nil { title = "Set Up Managed Exit Routing…" }
        else { title = managedRoutingEnabled ? "Disable Managed Exit Routing" : "Enable Managed Exit Routing" }
        let toggle = item(title, #selector(toggleManagedRouting), enabled: !routingCommandInFlight && controlToken == nil)
        toggle.state = managedRoutingEnabled ? .on : .off
        routingMenu.addItem(toggle)
        routingMenu.addItem(item("Check Routes Now", #selector(reconcileManagedRouting),
                                 enabled: !routingCommandInFlight && controlToken == nil))
        routingMenu.addItem(item("Routing Details…", #selector(showRoutingDetails)))
        routingMenu.addItem(item("Routing Helper Setup…", #selector(showRoutingHelperSetup)))
        if managedRoutingEnabled {
            routingMenu.addItem(.separator())
            routingMenu.addItem(item("Existing LAN routes are preserved"))
            routingMenu.addItem(item("Helper continues after this app quits"))
        }
        routingMenu.addItem(.separator())
        let issue = item("Open GitHub Issue #1650…", #selector(openExitNodeIssue), enabled: true)
        issue.toolTip = "Using an Exit Node as a client is not officially supported on open-source macOS tailscaled (#1650). Clearing the Exit Node may drop the default route (#21395)."
        routingMenu.addItem(issue)
        appendRoot("Managed Exit Routing · \(routingShortStatus)", submenu: routingMenu, to: menu, symbol: "point.3.connected.trianglepath.dotted",
                   toolTip: "Managed Exit Routing helper for open-source macOS tailscaled (#1650 / #21395).")
    }

    @objc func toggleManagedRouting() {
        guard !routingCommandInFlight, controlToken == nil else { return }
        guard routingStatus != nil else { showRoutingHelperSetup(); return }
        if managedRoutingEnabled {
            if daemonReachable {
                // Recheck the live preferences before sending any clear.
                // The helper independently confirms before disabling.
                runControl(["set", "--exit-node="],
                           successTitle: "Managed Routing Disable Requested",
                           successMessage: "The Exit Node was cleared and helper disable was requested. Check its status for route cleanup.",
                           routing: .disableAfterClear)
            } else {
                performRoutingCommand(.disable)
            }
        } else {
            performRoutingCommand(.enable)
        }
    }

    @objc func reconcileManagedRouting() { performRoutingCommand(.reconcile) }

    func performRoutingCommand(_ action: RouteHelperAction) {
        guard !terminating, !routingCommandInFlight, controlToken == nil else { return }
        cancelEgressCheck()
        routingCommandInFlight = true
        routingGeneration += 1
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let result = Result { try RouteHelperClient().request(action) }
            DispatchQueue.main.async {
                guard let self, !self.terminating else { return }
                self.routingCommandInFlight = false
                switch result {
                case .success(let response):
                    self.applyRoutingResponse(response)
                    if response.ok {
                        self.notify("Routing Request Accepted", response.status?.message ?? "Check Managed Exit Routing for the current route state.", system: false)
                    } else {
                        self.notify("Routing Needs Attention", response.error ?? "The helper did not accept the request. Check Routing Details.")
                    }
                case .failure(let error):
                    self.routingError = error.localizedDescription
                    self.notify("Routing Helper Unavailable", error.localizedDescription)
                    if self.routingStatus == nil { self.showRoutingHelperSetup() }
                }
                self.updateIcon()
                self.refreshRoutingHelper(force: true)
            }
        }
    }

    @objc func showRoutingDetails() {
        var lines = ["Status: \(routingSummary)"]
        if let snapshot = routingStatus {
            lines.append("Helper message: \(snapshot.message)")
            lines.append("Managed routing enabled: \(snapshot.enabled ? "Yes" : "No")")
            lines.append("Helper version: \(snapshot.helperVersion ?? "Not reported")")
            if let helperVersion = snapshot.helperVersion,
               helperVersion != RouteHelperLocation.helperVersion {
                lines.append("Helper version mismatch (installed v\(helperVersion), expected v\(RouteHelperLocation.helperVersion)). Rerun install_route_helper.sh to update the helper.")
            }
            lines.append("Daemon version: \(snapshot.daemonVersion ?? "Not observed")")
            lines.append("Tailscale interface: \(snapshot.tunnelInterface ?? "Not identified")")
            lines.append("Physical interface: \(snapshot.physicalInterface ?? "Not identified")")
            lines.append("Last observed IPv4 routes: \(snapshot.ipv4Active ? "Installed" : "Not active")")
            lines.append("Last observed IPv6 routes: \(snapshot.ipv6Active ? "Installed" : "Not active")")
            if let phys6 = snapshot.physicalIPv6Observed {
                lines.append("Physical IPv6 path observed: \(phys6 ? "Yes" : "No")")
            }
            if let tsDNS = snapshot.tailscaleDefaultResolverObserved {
                lines.append("Tailscale global DNS resolver observed: \(tsDNS ? "Yes" : "No")")
            }
            if let dnsAdvisory = snapshot.dnsAdvisory {
                lines.append("DNS advisory: \(dnsAdvisory)")
            }
            let date = Date(timeIntervalSince1970: snapshot.updatedAt)
            lines.append("Route check: \(DateFormatter.localizedString(from: date, dateStyle: .medium, timeStyle: .medium))")
        }
        if let error = routingError { lines.append("Error: \(error)") }
        lines.append("The helper checks OS routes. This does not verify your external IP address or DNS path.")
        lines.append("Existing LAN and other more-specific routes are preserved. The helper keeps managing routes when this menu app quits.")
        showCopyableAlert("Managed Exit Routing", lines.joined(separator: "\n\n"), copyButtonTitle: "Copy Details")
    }

    @objc func showRoutingHelperSetup() {
        guard let resources = Bundle.main.resourceURL else {
            showAlert("Routing Helper Setup", "Reinstall Trayscale to obtain the bundled routing helper installer.")
            return
        }
        let installer = resources.appendingPathComponent("install_route_helper.sh")
        guard FileManager.default.fileExists(atPath: installer.path) else {
            showAlert("Routing Helper Setup", "This app bundle does not include the routing helper installer. Rebuild or reinstall the current version of Trayscale.")
            return
        }
        func quoted(_ value: String) -> String { "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'" }
        let command = "sudo /bin/bash \(quoted(installer.path)) --uid \(getuid()) --socket \(quoted(client.configuration.socketPath))"
        DispatchQueue.main.async {
            NSApp.activate(ignoringOtherApps: true)
            let alert = NSAlert()
            alert.messageText = "Install the Routing Helper Once"
            alert.informativeText = "Review the bundled script before running this command in Terminal with administrator permission. It installs a separate routing service for your user. Then choose Exit Node → Managed Exit Routing → Enable Managed Exit Routing. The Tailscale daemon stays unchanged."
            let commandField = NSTextField(wrappingLabelWithString: command)
            commandField.isSelectable = true
            commandField.font = .monospacedSystemFont(ofSize: 11, weight: .regular)
            commandField.cell?.lineBreakMode = .byCharWrapping
            commandField.frame = NSRect(x: 0, y: 0, width: 540, height: 110)
            alert.accessoryView = commandField
            alert.addButton(withTitle: "Copy Install Command")
            alert.addButton(withTitle: "Close")
            if alert.runModal() == .alertFirstButtonReturn {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(command, forType: .string)
            }
        }
    }
}

@MainActor
private extension AppDelegate {
    @objc func statusItemClicked(_ sender: Any?) {
        if let event = NSApp.currentEvent,
           event.type == .rightMouseUp || event.type == .rightMouseDown ||
           ((event.type == .leftMouseUp || event.type == .leftMouseDown) && event.modifierFlags.contains(.control)) {
            toggleSleepPrevention()
        } else {
            openMainMenu()
        }
    }

    @objc func openMainMenu() {
        guard openMenu == nil, !menuOpenPending else { return }
        menuOpenPending = true
        driveMounts = DriveMount.current()
        // A healthy daemon answers within milliseconds. Wait briefly so the menu
        // opens with current state, but never let a slow daemon hold it back.
        refreshStatus { [weak self] in
            self?.refreshRemoteDrives()
            self?.queueMainMenu()
        }
        refreshSleepPrevention()
        refreshRoutingHelper(force: true)
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) { [weak self] in self?.queueMainMenu() }
    }

    private func queueMainMenu() {
        guard menuOpenPending else { return }
        menuOpenPending = false
        // Menu tracking started inside a main-queue block would stall that queue,
        // and every refresh with it, until the menu closes. Start from the run loop.
        perform(#selector(showMainMenu), with: nil, afterDelay: 0, inModes: [.common])
    }

    @objc func showMainMenu() {
        guard !terminating else { return }
        presentMenu(mainMenu)
    }

    // Apply late results to a menu that is already open. While the pointer or
    // keyboard is on an item, wait: moving rows then could redirect a click.
    func updateOpenMainMenu(highlighted: Bool? = nil) {
        guard openMenu === mainMenu else { return }
        guard !(highlighted ?? (mainMenu.highlightedItem != nil)) else {
            openMenuNeedsUpdate = true
            return
        }
        openMenuNeedsUpdate = false
        let fresh = NSMenu()
        fresh.autoenablesItems = false
        populateMainMenu(fresh)
        guard Self.menuSignature(fresh) != Self.menuSignature(mainMenu) else { return }
        let items = fresh.items
        fresh.removeAllItems()
        mainMenu.removeAllItems()
        items.forEach { mainMenu.addItem($0) }
    }

    // The pointer may already be on the Taildrive row, which blocks updates to the
    // main menu. Its submenu can still be filled in while no row in it is selected.
    func updateOpenDriveMenu() {
        guard openMenu === mainMenu,
              let sub = mainMenu.items.lazy.compactMap({ $0.submenu as? DriveMenu }).first,
              sub.highlightedItem == nil else { return }
        populateDriveMenu(sub)
    }

    private func updateDriveMounts() {
        driveMounts = DriveMount.current()
        updateOpenDriveMenu()
        updateOpenMainMenu()
    }

    private static func menuSignature(_ menu: NSMenu) -> [String] {
        menu.items.flatMap { entry -> [String] in
            let line = "\(entry.title)|\(entry.state.rawValue)|\(entry.isEnabled)|\(entry.toolTip ?? "")"
            // Device submenus are filled on demand, so compare only their rows.
            guard let submenu = entry.submenu, !(submenu is DeviceMenu) else { return [line] }
            return [line, "{"] + menuSignature(submenu) + ["}"]
        }
    }

    func refreshSleepPrevention() {
        guard !terminating, !sleeping, !sleepRefreshInFlight, !sleepToggleInFlight else { return }
        sleepRefreshInFlight = true
        let generation = sleepStateGeneration
        DispatchQueue.global(qos: .utility).async { [weak self] in
            let result = ProcessExecutor.shared.run(executable: "/usr/bin/pmset", arguments: ["-g"], timeout: 5)
            let parsed = result.succeeded ? SleepPreventionParser.parseSleepDisabled(from: result.stdout) : nil
            DispatchQueue.main.async {
                guard let self else { return }
                self.sleepRefreshInFlight = false
                guard !self.terminating, !self.sleepToggleInFlight,
                      self.sleepStateGeneration == generation,
                      let parsed else { return }
                self.observeLidSetting(parsed)
            }
        }
    }

    private var sleepLidOption: Bool {
        defaults.object(forKey: sleepLidKey) == nil || defaults.bool(forKey: sleepLidKey)
    }

    // Follow changes made by another app, and pick up a setting that was left on
    // when Trayscale last quit, including the rest of its timer.
    func observeLidSetting(_ observed: Bool) {
        let previous = lidSleepDisabled
        lidSleepDisabled = observed
        if observed && !preventSleepEnabled {
            let saved = defaults.object(forKey: sleepTimerEndKey) as? Date
            beginSleepPrevention(until: saved, minutes: nil)
        } else if !observed && previous && preventSleepEnabled {
            endSleepPrevention()
        } else if !observed && !preventSleepEnabled {
            defaults.removeObject(forKey: sleepTimerEndKey)
        }
        if observed != previous { sleepStateChanged() }
    }

    private func sleepStateChanged() {
        updateIcon()
        updateOpenMainMenu()
    }

    private func updateSleepAssertions() {
        sleepAssertions.forEach { IOPMAssertionRelease($0) }
        sleepAssertions = []
        guard preventSleepEnabled else { return }
        var types = [kIOPMAssertionTypePreventUserIdleSystemSleep]
        if defaults.bool(forKey: sleepDisplayKey) { types.append(kIOPMAssertionTypePreventUserIdleDisplaySleep) }
        for type in types {
            var id = IOPMAssertionID(0)
            let result = IOPMAssertionCreateWithName(type as CFString, IOPMAssertionLevel(kIOPMAssertionLevelOn),
                                                     "Trayscale Prevent Sleep" as CFString, &id)
            if result == kIOReturnSuccess { sleepAssertions.append(id) }
            else { notify("Prevent Sleep Is Incomplete", "macOS did not accept the request to keep this Mac awake (\(result)).") }
        }
    }

    private func beginSleepPrevention(until end: Date?, minutes: Int?) {
        preventSleepEnabled = true
        sleepTimer?.invalidate()
        sleepTimer = nil
        sleepTimerEnd = end
        sleepTimerMinutes = end == nil ? nil : minutes
        if let end {
            defaults.set(end, forKey: sleepTimerEndKey)
            // Common modes keep the timer running while a menu or alert is open.
            let timer = Timer(fireAt: end, interval: 0, target: self, selector: #selector(sleepTimerFired), userInfo: nil, repeats: false)
            RunLoop.main.add(timer, forMode: .common)
            sleepTimer = timer
        } else {
            defaults.removeObject(forKey: sleepTimerEndKey)
        }
        updateSleepAssertions()
        sleepStateChanged()
    }

    private func endSleepPrevention() {
        preventSleepEnabled = false
        sleepTimer?.invalidate()
        sleepTimer = nil
        sleepTimerEnd = nil
        sleepTimerMinutes = nil
        defaults.removeObject(forKey: sleepTimerEndKey)
        updateSleepAssertions()
        sleepStateChanged()
    }

    @objc func toggleSleepPrevention() {
        if preventSleepEnabled { stopSleepPrevention() } else { startSleepPrevention(minutes: nil) }
    }

    func startSleepPrevention(minutes: Int?) {
        guard !terminating, !sleeping, !sleepToggleInFlight else { return }
        let begin = { [weak self] in
            guard let self else { return }
            let end = minutes.map { Date().addingTimeInterval(TimeInterval($0 * 60)) }
            self.beginSleepPrevention(until: end, minutes: minutes)
            let lid = self.lidSleepDisabled ? "This Mac stays awake with the lid closed" : "This Mac stays awake while the lid is open"
            let limit = end.map { " until \(DateFormatter.localizedString(from: $0, dateStyle: .none, timeStyle: .short))." } ?? " until you turn it off."
            self.notify("Prevent Sleep Is On", lid + limit)
            if end != nil && self.lidSleepDisabled { self.warnIfTimerNeedsAdministrator() }
        }
        // While on, keep the lid behavior already in effect. A new timer must not change it.
        guard preventSleepEnabled ? lidSleepDisabled : sleepLidOption else { begin(); return }
        setLidSleepDisabled(true) { if $0 { begin() } }
    }

    func stopSleepPrevention(completion: ((Bool) -> Void)? = nil) {
        guard lidSleepDisabled else {
            endSleepPrevention()
            completion?(true)
            return
        }
        setLidSleepDisabled(false) { [weak self] succeeded in
            if succeeded { self?.endSleepPrevention() }
            completion?(succeeded)
        }
    }

    private func warnIfTimerNeedsAdministrator() {
        DispatchQueue.global(qos: .utility).async { [weak self] in
            let check = ProcessExecutor.shared.run(executable: "/usr/bin/sudo",
                                                   arguments: ["-n", "-l", "/usr/bin/pmset", "-a", "disablesleep", "0"], timeout: 5)
            guard !check.succeeded, !check.cancelled else { return }
            DispatchQueue.main.async {
                self?.notify("The Timer Will Need Your Approval",
                             "macOS asks for an administrator when the timer ends. This Mac stays awake with the lid closed until you approve.")
            }
        }
    }

    @objc func sleepTimerFired() {
        guard !terminating, !sleeping, preventSleepEnabled, let end = sleepTimerEnd, end.timeIntervalSinceNow <= 1 else { return }
        guard !sleepToggleInFlight else {
            perform(#selector(sleepTimerFired), with: nil, afterDelay: 5, inModes: [.common])
            return
        }
        stopSleepPrevention { [weak self] succeeded in
            guard let self else { return }
            if succeeded {
                self.notify("Prevent Sleep Timer Ended", "This Mac can sleep normally again.")
            } else {
                self.beginSleepPrevention(until: nil, minutes: nil)
                self.notify("Prevent Sleep Is Still On", "The timer ended, but macOS did not turn the setting off. Turn off Prevent Sleep from the menu.")
            }
        }
    }

    @objc func startSleepTimer(_ sender: NSMenuItem) {
        startSleepPrevention(minutes: (sender.representedObject as? NSNumber)?.intValue)
    }

    @objc func promptSleepTimer() {
        guard let input = promptTextInput(
            title: "Prevent Sleep For",
            message: "Enter minutes, or hours and minutes such as 1:30. The maximum is 7 days.",
            placeholder: "90 or 1:30",
            initialValue: "",
            confirmTitle: "Start"
        ) else { return }
        guard let minutes = SleepTimerFormat.minutes(from: input) else {
            notify("Invalid Time", "Enter a time between 1 minute and 7 days, such as 90 or 1:30.")
            return
        }
        startSleepPrevention(minutes: minutes)
    }

    @objc func toggleSleepLidOption() {
        guard preventSleepEnabled else {
            defaults.set(!sleepLidOption, forKey: sleepLidKey)
            return
        }
        let next = !lidSleepDisabled
        setLidSleepDisabled(next) { [weak self] succeeded in
            guard let self, succeeded else { return }
            self.defaults.set(next, forKey: self.sleepLidKey)
            if next && self.sleepTimerEnd != nil { self.warnIfTimerNeedsAdministrator() }
        }
    }

    @objc func toggleSleepDisplayOption() {
        defaults.set(!defaults.bool(forKey: sleepDisplayKey), forKey: sleepDisplayKey)
        updateSleepAssertions()
    }

    func appendSleepMenu(to menu: NSMenu) {
        let sub = NSMenu()
        sub.autoenablesItems = false
        let ready = !sleepToggleInFlight
        sub.addItem(item(preventSleepEnabled ? "Turn Off" : "Turn On", #selector(toggleSleepPrevention), enabled: ready))
        sub.addItem(.separator())
        let lid = item("Stay Awake With Lid Closed", #selector(toggleSleepLidOption), enabled: ready)
        lid.state = (preventSleepEnabled ? lidSleepDisabled : sleepLidOption) ? .on : .off
        lid.toolTip = "Uses the system setting pmset disablesleep, which may need an administrator and stays on after Trayscale quits."
        sub.addItem(lid)
        let display = item("Keep Screen On (No Auto-Lock)", #selector(toggleSleepDisplayOption))
        display.state = defaults.bool(forKey: sleepDisplayKey) ? .on : .off
        display.toolTip = "Stops the screen from turning off or locking while idle. Closing the lid or locking it yourself still locks this Mac."
        sub.addItem(display)
        sub.addItem(.separator())
        sub.addItem(item("Turn Off Automatically"))
        let never = item("Never", #selector(startSleepTimer(_:)), enabled: ready)
        never.state = preventSleepEnabled && sleepTimerEnd == nil ? .on : .off
        sub.addItem(never)
        let presets = [(30, "After 30 Minutes"), (60, "After 1 Hour"), (120, "After 2 Hours"), (240, "After 4 Hours"), (480, "After 8 Hours")]
        for (minutes, title) in presets {
            let entry = item(title, #selector(startSleepTimer(_:)), enabled: ready)
            entry.representedObject = NSNumber(value: minutes)
            entry.state = sleepTimerEnd != nil && sleepTimerMinutes == minutes ? .on : .off
            entry.toolTip = "Turns Prevent Sleep on now and off when the time is up. Keep Trayscale running until then."
            sub.addItem(entry)
        }
        let custom = item("Custom Time…", #selector(promptSleepTimer), enabled: ready)
        custom.state = sleepTimerEnd != nil && !presets.contains { $0.0 == sleepTimerMinutes } ? .on : .off
        sub.addItem(custom)

        var title = sleepToggleInFlight ? "Updating Prevent Sleep…" : "Prevent Sleep"
        if ready, preventSleepEnabled, let end = sleepTimerEnd {
            title += " · \(SleepTimerFormat.remaining(end.timeIntervalSinceNow))"
        }
        // Clicking the row toggles it; pointing at it shows the options.
        appendRoot(title, submenu: sub, to: menu, symbol: preventSleepEnabled ? "cup.and.saucer.fill" : "cup.and.saucer",
                   action: ready ? #selector(toggleSleepPrevention) : nil,
                   toolTip: "Click to turn on or off. You can also right-click the menu bar icon.")
        menu.items.last?.state = preventSleepEnabled ? .on : .off
        menu.items.last?.isEnabled = ready
    }

    // Changes only the system-wide lid setting. The completion always runs unless
    // the app is quitting, and reports whether the requested value is in effect.
    private func setLidSleepDisabled(_ target: Bool, completion: @escaping (Bool) -> Void) {
        guard !terminating, !sleeping, !sleepToggleInFlight else { completion(false); return }
        let value = target ? "1" : "0"
        sleepToggleInFlight = true
        sleepStateGeneration += 1
        updateIcon()
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            func readState() -> Bool? {
                let result = ProcessExecutor.shared.run(executable: "/usr/bin/pmset", arguments: ["-g"], timeout: 5)
                return result.succeeded ? SleepPreventionParser.parseSleepDisabled(from: result.stdout) : nil
            }
            // Another app may have changed the setting since the last refresh.
            // Do not ask for administrator access when nothing needs to change.
            let alreadySet = readState() == target
            var cmdResult: CommandResult?
            var observed: Bool? = alreadySet ? target : nil
            if !alreadySet {
                var result = ProcessExecutor.shared.run(
                    executable: "/usr/bin/sudo",
                    arguments: ["-n", "/usr/bin/pmset", "-a", "disablesleep", value],
                    timeout: 5
                )
                if !result.succeeded && !result.cancelled {
                    let script = "do shell script \"/usr/bin/pmset -a disablesleep \(value)\" with administrator privileges"
                    result = ProcessExecutor.shared.run(
                        executable: "/usr/bin/osascript",
                        arguments: ["-e", script],
                        timeout: 120
                    )
                }
                if !result.cancelled { observed = readState() }
                cmdResult = result
            }
            let finalResult = cmdResult
            let finalState = observed
            DispatchQueue.main.async {
                guard let self, !self.terminating else { return }
                self.sleepToggleInFlight = false
                let succeeded = finalResult?.succeeded ?? true
                if let finalState { self.lidSleepDisabled = finalState }
                else if succeeded { self.lidSleepDisabled = target }
                if let result = finalResult, !result.succeeded {
                    let errText = result.stderr.trimmingCharacters(in: .whitespacesAndNewlines)
                    if !result.cancelled && !SleepPreventionParser.isUserCanceled(errText) {
                        let detail: String
                        if result.timedOut {
                            detail = "Timed out waiting for administrator authorization."
                        } else if !errText.isEmpty {
                            detail = errText
                        } else {
                            detail = "pmset exited with status \(result.exitCode)."
                        }
                        self.notify("Sleep Prevention Failed", detail)
                    }
                } else if let finalState, finalState != target {
                    self.notify("Sleep Prevention Unchanged",
                                "macOS still reports SleepDisabled=\(finalState ? 1 : 0) after running pmset.")
                }
                completion(succeeded && self.lidSleepDisabled == target)
                self.sleepStateChanged()
            }
        }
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

    func item(_ title: String, _ action: Selector? = nil, enabled: Bool = true, symbol: String? = nil) -> NSMenuItem {
        let result = NSMenuItem(title: title, action: action, keyEquivalent: "")
        if let symbol { result.image = TrayscaleIcons.symbol(symbol) }
        result.target = self
        result.isEnabled = enabled && action != nil
        return result
    }

    func appendRoot(_ title: String, submenu: NSMenu, to menu: NSMenu, symbol: String? = nil,
                    action: Selector? = nil, representedObject: Any? = nil, toolTip: String? = nil) {
        let root = item(title, action, symbol: symbol)
        root.representedObject = representedObject
        root.toolTip = toolTip
        root.submenu = submenu
        root.isEnabled = true
        menu.addItem(root)
    }

    func populateMainMenu(_ menu: NSMenu) {
        menu.removeAllItems()
        appendDrawerRow(to: menu)
        let ip = status?.selfNode?.primaryAddress
        let headline: String
        if !daemonReachable { headline = statusRefresh.inFlight ? "Checking Tailscale status…" : "Unable to connect to tailscaled" }
        else { headline = running ? "Connected" + (ip.map { " · \($0)" } ?? "") : "Disconnected · \(status?.backendState ?? "Unknown")" }
        let stateSymbol = daemonReachable && running ? "checkmark.circle.fill" :
            (!daemonReachable && statusRefresh.inFlight ? "ellipsis.circle" : "minus.circle")
        let headlineItem = item(headline, daemonReachable && running && ip != nil ? #selector(copyMenuValue(_:)) : nil, symbol: stateSymbol)
        headlineItem.representedObject = ip.map { CopyPayload(label: "Tailscale IP", value: $0) }
        headlineItem.toolTip = headlineItem.isEnabled ? "Click to copy this Mac's Tailscale IP" : nil
        menu.addItem(headlineItem)
        let toggle = item(controlToken == nil ? (running ? "Disconnect Tailscale" : "Connect Tailscale") : (controlStatusLabel ?? "Updating settings…"),
                          #selector(toggleConnection), enabled: daemonReachable && controlToken == nil && !routingCommandInFlight,
                          symbol: "power")
        menu.addItem(toggle)
        if let url = authURL {
            menu.addItem(item("Continue Sign In…", #selector(openLogin)))
            menu.items.last?.toolTip = "Sign in at \(url.host ?? "Tailscale")"
        }
        if let warnings = status?.health?.filter({ !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }), !warnings.isEmpty {
            let healthMenu = NSMenu()
            healthMenu.autoenablesItems = false
            for warning in warnings {
                let entry = item(cleanLabel(warning))
                entry.toolTip = warning
                healthMenu.addItem(entry)
            }
            appendRoot("Health Warnings (\(warnings.count))", submenu: healthMenu, to: menu, symbol: "exclamationmark.triangle")
        }
        if hasConnectionProblem {
            menu.addItem(item("Check Connection & Permissions…", #selector(showDiagnostics), symbol: "exclamationmark.triangle"))
        }
        if !sends.isEmpty || receiveToken != nil {
            let transfers = NSMenu()
            transfers.autoenablesItems = false
            for (id, value) in sends.sorted(by: { $0.value.0 < $1.value.0 }) {
                let cancel = item("Cancel Send to \(cleanLabel(value.0))", #selector(cancelSend(_:)))
                cancel.representedObject = id.uuidString
                transfers.addItem(cancel)
            }
            if receiveToken != nil { transfers.addItem(item("Cancel Current Receive", #selector(cancelReceive))) }
            appendRoot("Active Transfers", submenu: transfers, to: menu)
        }
        appendSleepMenu(to: menu)
        menu.addItem(.separator())

        if daemonReachable && running {
            appendDevicesMenu(to: menu)

            let exitMenu = NSMenu()
            exitMenu.autoenablesItems = false
            let exitNodes = peers.filter { $0.exitNodeOption == true }.sorted { lhs, rhs in
                let lActive = lhs.exitNode == true
                let rActive = rhs.exitNode == true
                if lActive != rActive { return lActive }
                let lOnline = lhs.online == true
                let rOnline = rhs.online == true
                if lOnline != rOnline { return lOnline }
                return lhs.displayName.localizedStandardCompare(rhs.displayName) == .orderedAscending
            }
            let active = peers.first { $0.exitNode == true }
            let advertising = preferences?.advertisesExitNode == true
            let prefsReady = preferences != nil
            let hasSelectedExit = preferences?.hasExitNode ?? (active != nil)
            let helperReady = routingSnapshotIsFresh && routingStatus?.enabled == true
                && ["ready", "active", "partial"].contains(routingStatus?.phase ?? "")
            let none = item("None", #selector(selectExitNode(_:)),
                            enabled: prefsReady && hasSelectedExit && controlToken == nil && !routingCommandInFlight)
            none.representedObject = ExitSelection(preferences)
            none.state = hasSelectedExit ? .off : .on
            if hasSelectedExit {
                none.toolTip = "Trayscale checks that the helper can recover the default route before clearing this selection."
            }
            exitMenu.addItem(none)
            exitMenu.addItem(.separator())
            if exitNodes.isEmpty {
                exitMenu.addItem(item("No Exit Nodes available on this tailnet"))
            }
            if !exitNodes.isEmpty {
                let automaticOn = preferences?.autoExitNode?.isEmpty == false
                let usable = exitNodes.contains { ExitChoice(peer: $0, localID: status?.selfNode?.id, preferences: preferences) != nil }
                let automatic = item("Automatic (Best Available)", #selector(selectAutomaticExit(_:)),
                                     enabled: usable && helperReady && !automaticOn && controlToken == nil && !routingCommandInFlight)
                automatic.representedObject = status?.selfNode?.id.map { AutomaticExitChoice(localID: $0, previous: ExitSelection(preferences)) }
                automatic.state = automaticOn ? .on : .off
                automatic.toolTip = helperReady ? "Tailscale picks the Exit Node and may switch it as conditions change."
                    : "Open Managed Exit Routing and wait for the helper to be ready."
                exitMenu.addItem(automatic)
            }
            for peer in exitNodes {
                let title = cleanLabel(peer.exitNodeLabel) + ((peer.online ?? false) ? "" : " · Offline")
                let choice = ExitChoice(peer: peer, localID: status?.selfNode?.id, preferences: preferences)
                let entry = item(title, #selector(selectExitNode(_:)),
                                 enabled: choice != nil && helperReady && controlToken == nil && !routingCommandInFlight)
                entry.representedObject = choice
                entry.state = peer.exitNode == true ? .on : .off
                if !prefsReady {
                    entry.toolTip = "Waiting for current daemon preferences."
                } else if advertising {
                    entry.toolTip = "Stop advertising this Mac as an Exit Node before selecting another Exit Node."
                } else if !peer.offersIPv4Default {
                    entry.toolTip = "This device has no confirmed IPv4 default route."
                } else if choice == nil {
                    entry.toolTip = "Waiting for an online device with a confirmed identity and address."
                } else if !helperReady {
                    entry.toolTip = "Open Managed Exit Routing and wait for the helper to be ready."
                } else if let busy = controlStatusLabel {
                    entry.toolTip = busy
                } else {
                    let capability = peer.offersIPv6Default
                        ? "Advertises IPv4 and IPv6 default routes."
                        : "IPv4 only (does not advertise ::/0)."
                    entry.toolTip = "\(capability) Check Managed Exit Routing for the observed routes after selection."
                }
                exitMenu.addItem(entry)
            }
            exitMenu.addItem(.separator())
            exitMenu.addItem(egressMenuItem())
            appendRoutingMenu(to: exitMenu)
            let lan = item(managedRoutingEnabled ? "Existing LAN Routes Preserved" : "Allow Local LAN Access", #selector(toggleLANAccess),
                           enabled: !managedRoutingEnabled && controlToken == nil && !routingCommandInFlight && preferences?.exitNodeAllowLANAccess != nil && preferences?.hasExitNode == true)
            lan.state = managedRoutingEnabled ? .off : (preferences?.exitNodeAllowLANAccess == true ? .on : .off)
            lan.toolTip = managedRoutingEnabled
                ? "Managed routing preserves existing LAN and other specific routes. This mode does not enforce LAN blocking."
                : (preferenceError ?? "Changes the daemon's LAN preference without modifying the selected Exit Node.")
            exitMenu.addItem(lan)
            let pending = advertising && status?.selfNode?.exitNodeOption == false
            let canToggleAdvertise = (advertising || !hasSelectedExit) && controlToken == nil && !routingCommandInFlight && preferences != nil
            let advertise = item(pending ? "Advertise as Exit Node · Pending Approval" : "Advertise as Exit Node",
                                 #selector(toggleAdvertiseExitNode), enabled: canToggleAdvertise)
            advertise.state = advertising ? .on : .off
            if !advertising && hasSelectedExit {
                advertise.toolTip = "Clear the selected Exit Node before advertising this Mac as an Exit Node."
            }
            exitMenu.addItem(advertise)
            let exitName = active.map { cleanLabel($0.displayName) } ??
                (preferences?.hasExitNode == true ? "Selected" : (prefsReady ? "None" : "Unknown"))
            var exitRootTitle = "Exit Node · \(exitName)"
            if routingSnapshotIsFresh && routingStatus?.phase == "conflict" {
                exitRootTitle += " · Route Conflict"
            } else if routingHelperNeedsUpdate {
                exitRootTitle += " · Helper Update"
            }
            appendRoot(exitRootTitle, submenu: exitMenu, to: menu, symbol: "arrow.up.right.circle")
            appendServeAndFunnelMenu(to: menu)
        } else {
            appendRoutingMenu(to: menu)
        }
        appendTaildropMenu(to: menu)
        if daemonReachable && running { appendDriveMenu(to: menu) }
        menu.addItem(.separator())
        appendAccountMenu(to: menu)
        appendSettingsMenu(to: menu)

        // Keep Command-R working from the top level; the visible row is under Settings.
        let shortcut = item("Refresh Status", #selector(refreshNow))
        shortcut.keyEquivalent = "r"
        shortcut.isHidden = true
        shortcut.allowsKeyEquivalentWhenHidden = true
        menu.addItem(shortcut)
        menu.addItem(.separator())
        let quit = item("Quit Trayscale", #selector(quitApp))
        quit.keyEquivalent = "q"
        quit.toolTip = "The independent routing helper keeps running after the menu app quits."
        menu.addItem(quit)
    }

    private var hasConnectionProblem: Bool {
        statusError != nil || watchError != nil || lastInboxError != nil || preferenceError != nil
            || (managedRoutingEnabled && routingError != nil)
    }

    func appendTaildropMenu(to menu: NSMenu) {
        let files = NSMenu()
        files.autoenablesItems = false
        if daemonReachable && running {
            files.addItem(item(ownPeers.isEmpty ? "No eligible devices on your account" : "Send with Taildrop"))
            for peer in ownPeers {
                let reason = peer.sendUnavailableReason
                let entry = item(peerMenuTitle(peer), #selector(selectFiles(_:)), enabled: reason == nil)
                entry.representedObject = peer.transferTarget
                entry.toolTip = reason ?? peer.primaryAddress
                files.addItem(entry)
            }
            files.addItem(.separator())
        }
        let auto = item("Auto-Receive Taildrop Files", #selector(toggleAutoReceive), symbol: "arrow.down.circle")
        auto.state = autoReceiveEnabled ? .on : .off
        files.addItem(auto)
        files.addItem(item(receiveToken == nil ? "Check Inbox Now" : "Receiving · Check Again When Done",
                           #selector(receiveNow), enabled: daemonReachable && running, symbol: "tray"))
        files.addItem(item("Open Download Folder", #selector(openDownloadDirectory), symbol: "folder"))
        files.items.last?.toolTip = downloadDirectory.path
        files.addItem(item("Choose Download Folder…", #selector(chooseDownloadDirectory), enabled: receiveToken == nil,
                           symbol: "folder.badge.gearshape"))
        appendRoot("Taildrop", submenu: files, to: menu, symbol: "folder",
                   toolTip: "Send files to your devices and receive files from them.")
    }

    func appendDriveMenu(to menu: NSMenu) {
        let sub = DriveMenu()
        sub.autoenablesItems = false
        populateDriveMenu(sub)
        let count = (driveShares?.count ?? 0) + (remoteDrives?.machines.reduce(0) { $0 + $1.shares.count } ?? 0)
        appendRoot(count == 0 ? "Taildrive" : "Taildrive · \(count) \(count == 1 ? "folder" : "folders")", submenu: sub, to: menu,
                   symbol: "externaldrive.connected.to.line.below", toolTip: "Folders shared across your tailnet.")
    }

    // Clicking a folder copies its address. Its submenu mounts, opens and ejects it.
    private func appendDriveRow(name: String, device: String, address: String, mount: DriveMount?, title: String, to sub: NSMenu) {
        let label = "\(name) on \(device)"
        let busy = driveActionsInFlight.contains(address)
        let target = DriveTarget(name: label, address: address, path: mount?.path)
        let actions = NSMenu()
        actions.autoenablesItems = false
        let open = item(busy ? "Working…" : "Open in Finder", #selector(openDrive(_:)), enabled: !busy)
        open.representedObject = target
        open.toolTip = mount == nil ? "Mounts the folder, then opens it." : nil
        actions.addItem(open)
        let toggle = item(mount == nil ? "Mount" : "Eject", mount == nil ? #selector(mountDrive(_:)) : #selector(ejectDrive(_:)), enabled: !busy)
        toggle.representedObject = target
        toggle.toolTip = mount.map { "Mounted at \($0.path)" }
        actions.addItem(toggle)
        actions.addItem(copyMenuItem(label: "Address", value: address))
        appendRoot(cleanLabel(title), submenu: actions, to: sub, symbol: "folder", action: #selector(copyMenuValue(_:)),
                   representedObject: CopyPayload(label: label, value: address), toolTip: "\(address)\nClick to copy the address.")
        sub.items.last?.state = mount == nil ? .off : .on
        sub.items.last?.indentationLevel = 1
    }

    func populateDriveMenu(_ sub: NSMenu) {
        sub.removeAllItems()
        let copyHint = "Click to copy the address. In Finder, choose Go > Connect to Server and paste it."
        let machines = remoteDrives?.machines ?? []
        let sharing = machines.filter { !$0.shares.isEmpty }
        sub.addItem(item("Shared by Other Devices"))
        for machine in sharing {
            sub.addItem(item(cleanLabel(machine.name), symbol: "desktopcomputer"))
            for share in machine.shares {
                appendDriveRow(name: share.name, device: machine.name, address: share.address,
                               mount: driveMounts.first { $0.matches(share.address) }, title: share.name, to: sub)
            }
        }
        if let remoteDriveError {
            let entry = item("Unable to check other devices")
            entry.toolTip = remoteDriveError
            sub.addItem(entry)
        } else if remoteDrives == nil {
            sub.addItem(item("Checking other devices…"))
        } else if machines.isEmpty {
            let entry = item("No devices available")
            entry.toolTip = "A device appears here when it is online and your tailnet policy lets this Mac open its shared folders."
            sub.addItem(entry)
        }
        let empty = machines.filter { $0.shares.isEmpty && !$0.failed }.map(\.name)
        if !empty.isEmpty {
            let entry = item(cleanLabel("No shared folders: \(empty.joined(separator: ", "))"))
            entry.toolTip = "These devices are available but share no folders with this Mac: \(empty.joined(separator: ", "))"
            sub.addItem(entry)
        }
        let failed = machines.filter(\.failed).map(\.name)
        if !failed.isEmpty {
            let entry = item(cleanLabel("No response: \(failed.joined(separator: ", "))"))
            entry.toolTip = "Choose Settings > Refresh Status to check again."
            sub.addItem(entry)
        }

        // Keep a way to eject folders whose device is now offline or no longer shares them.
        let listed = machines.flatMap { $0.shares.map(\.address) }
        let others = driveMounts.filter { mount in !listed.contains { mount.matches($0) } }
        if !others.isEmpty {
            sub.addItem(item("Other Mounted Folders"))
            for mount in others {
                appendDriveRow(name: mount.name, device: mount.device, address: mount.address, mount: mount,
                               title: "\(mount.name) · \(mount.device)", to: sub)
            }
        }

        sub.addItem(.separator())
        sub.addItem(item("Shared by This Mac"))
        let busy = controlToken != nil || routingCommandInFlight
        if driveShares == nil { sub.addItem(item("Unable to load shared folders")) }
        else if driveShares?.isEmpty == true { sub.addItem(item("No shared folders")) }
        let tailnet = remoteDrives?.tailnet ?? status?.currentTailnet?.name
        let host = status?.selfNode?.magicDNSName?.split(separator: ".").first.map(String.init)
        for share in driveShares ?? [] {
            let shareMenu = NSMenu()
            shareMenu.autoenablesItems = false
            var payload: CopyPayload?
            if let tailnet, let host, let address = TaildriveListing.address([tailnet, host, share.name]) {
                payload = CopyPayload(label: "\(share.name) on \(host)", value: address)
                shareMenu.addItem(copyMenuItem(label: "Address", value: address))
            }
            let rename = item("Rename…", #selector(renameDriveShare(_:)), enabled: !busy)
            rename.representedObject = share.name
            shareMenu.addItem(rename)
            let stop = item("Stop Sharing", #selector(removeDriveShare(_:)), enabled: !busy)
            stop.representedObject = share.name
            stop.toolTip = "Stops sharing the folder. The files stay on this Mac."
            shareMenu.addItem(stop)
            appendRoot(cleanLabel(share.name), submenu: shareMenu, to: sub, symbol: "folder",
                       action: payload == nil ? nil : #selector(copyMenuValue(_:)), representedObject: payload,
                       toolTip: [share.path, payload == nil ? nil : "Click to copy the address for your other devices."]
                           .compactMap { $0 }.joined(separator: "\n"))
        }
        let add = item("Share a Folder…", #selector(addDriveShare), enabled: !busy, symbol: "plus.circle")
        add.toolTip = "Your tailnet policy decides who can open it. The policy must allow this Mac to share folders."
        sub.addItem(add)
        sub.addItem(.separator())
        sub.addItem(copyMenuItem(label: "Taildrive Address", value: TaildriveListing.baseAddress))
        sub.items.last?.toolTip = "Opens every folder shared with this Mac. \(copyHint)"
    }

    // Shown first, and only while the drawer holds something.
    func appendDrawerRow(to menu: NSMenu) {
        guard !drawer.items.isEmpty else { return }
        let sub = NSMenu()
        sub.autoenablesItems = false
        sub.addItem(item("Open File Drawer", #selector(openDrawer), symbol: "tray.full"))
        let ids = drawer.items.map(\.id).filter { !drawer.missing.contains($0) }
        appendRoot("Send All", submenu: drawerSendMenu(ids: ids), to: sub, symbol: "paperplane")
        sub.items.last?.isEnabled = !ids.isEmpty
        sub.addItem(.separator())
        let clear = item("Clear File Drawer", #selector(clearDrawer), symbol: "trash")
        clear.toolTip = "Original files stay where they are, and copies move to the Trash."
        sub.addItem(clear)
        appendRoot("File Drawer · \(drawer.countLabel)", submenu: sub, to: menu, symbol: "tray.full",
                   action: #selector(openDrawer), toolTip: "Click to open the File Drawer.")
        menu.addItem(.separator())
    }

    private func appendRecipients(ids: [UUID], removing: Set<UUID>, to menu: NSMenu) {
        guard daemonReachable, running else { menu.addItem(item("Connect Tailscale to send files")); return }
        if ownPeers.isEmpty { menu.addItem(item("No eligible devices on your account")) }
        for peer in ownPeers {
            let entry = item(peerMenuTitle(peer), #selector(sendFromDrawer(_:)), enabled: peer.sendUnavailableReason == nil)
            entry.toolTip = peer.sendUnavailableReason ?? peer.primaryAddress
            entry.representedObject = peer.transferTarget.map { DrawerSendRequest(target: $0, ids: ids, removing: removing) }
            menu.addItem(entry)
        }
    }

    // Files chosen in the drawer stay there after sending, so they can go to more devices.
    func drawerSendMenu(ids: [UUID]) -> NSMenu {
        let menu = NSMenu()
        menu.autoenablesItems = false
        appendRecipients(ids: ids, removing: [], to: menu)
        return menu
    }

    func copyMenuItem(label: String, value: String) -> NSMenuItem {
        let entry = item("Copy \(label): \(cleanLabel(value))", #selector(copyMenuValue(_:)))
        entry.representedObject = CopyPayload(label: label, value: value)
        entry.toolTip = value
        return entry
    }

    func appendThisDeviceMenu(_ selfNode: PeerInfo, to menu: NSMenu) {
        let sub = NSMenu()
        sub.autoenablesItems = false
        if let tailnet = status?.currentTailnet?.name, !tailnet.isEmpty {
            sub.addItem(item("Tailnet: \(cleanLabel(tailnet))"))
        }
        if let relay = selfNode.relay, !relay.isEmpty {
            sub.addItem(item("Home DERP: \(relay)"))
        }
        sub.addItem(.separator())
        if let v4 = selfNode.ipv4Address {
            sub.addItem(copyMenuItem(label: "Tailscale IPv4", value: v4))
        }
        if let v6 = selfNode.ipv6Address {
            sub.addItem(copyMenuItem(label: "Tailscale IPv6", value: v6))
        }
        if let dns = selfNode.magicDNSName {
            sub.addItem(copyMenuItem(label: "MagicDNS", value: dns))
        }
        if let pub = selfNode.publicIP {
            sub.addItem(copyMenuItem(label: "Public IP (STUN)", value: pub))
        }
        sub.addItem(.separator())
        sub.addItem(egressMenuItem())
        let copyAction: Selector? = selfNode.primaryAddress != nil ? #selector(copyMenuValue(_:)) : nil
        let copyPayload = selfNode.primaryAddress.map { CopyPayload(label: "Tailscale IP", value: $0) }
        appendRoot("This Device · \(cleanLabel(selfNode.displayName))", submenu: sub, to: menu, symbol: "desktopcomputer",
                   action: copyAction, representedObject: copyPayload,
                   toolTip: selfNode.primaryAddress.map { "Click to copy \($0)" })
    }

    func appendDevicesMenu(to menu: NSMenu) {
        let devicesMenu = NSMenu()
        devicesMenu.autoenablesItems = false
        if let selfNode = status?.selfNode {
            appendThisDeviceMenu(selfNode, to: devicesMenu)
            devicesMenu.addItem(.separator())
        }
        let allPeers = peers
        let onlineCount = allPeers.filter { $0.online == true }.count
        if allPeers.isEmpty {
            devicesMenu.addItem(item("No other devices on this tailnet"))
        } else {
            if !ownPeers.isEmpty {
                devicesMenu.addItem(item("My Devices (\(ownPeers.count))"))
                for peer in ownPeers { appendDeviceSubmenu(peer, isOwn: true, to: devicesMenu) }
            }
            if !otherPeers.isEmpty {
                if !ownPeers.isEmpty { devicesMenu.addItem(.separator()) }
                let header = ownPeers.isEmpty ? "Devices (\(otherPeers.count))" : "Other Devices (\(otherPeers.count))"
                devicesMenu.addItem(item(header))
                for peer in otherPeers { appendDeviceSubmenu(peer, isOwn: false, to: devicesMenu) }
            }
        }
        appendRoot("Devices · \(onlineCount)/\(allPeers.count) online", submenu: devicesMenu, to: menu, symbol: "network")
    }

    func appendDeviceSubmenu(_ peer: PeerInfo, isOwn: Bool, to menu: NSMenu) {
        let sub = DeviceMenu()
        sub.peer = peer
        sub.isOwn = isOwn
        sub.autoenablesItems = false
        sub.delegate = self
        let bullet = peer.online == true ? "●" : "○"
        let v4 = peer.ipv4Address
        let addrSuffix = v4.map { " · \($0)" } ?? ""
        let exitBadge = peer.exitNode == true ? " [Exit]" : ""
        let quickCopyIP = v4 ?? peer.ipv6Address
        let copyAction: Selector? = quickCopyIP != nil ? #selector(copyMenuValue(_:)) : nil
        let copyPayload = quickCopyIP.map {
            CopyPayload(label: "\(peer.displayName) \(v4 != nil ? "IPv4" : "IPv6")", value: $0)
        }
        appendRoot("\(bullet) \(cleanLabel(peer.displayName))\(addrSuffix)\(exitBadge)", submenu: sub, to: menu,
                   action: copyAction, representedObject: copyPayload,
                   toolTip: quickCopyIP.map { "Click to copy \($0)" })
    }

    func populateDeviceMenu(_ sub: DeviceMenu) {
        guard let peer = sub.peer else { return }
        sub.removeAllItems()
        sub.addItem(item(cleanLabel(peer.connectionSummary)))
        if let traffic = peer.trafficSummary {
            sub.addItem(item("Traffic: \(traffic)"))
        }
        if let pingKey = peer.primaryAddress, let cached = pingCache[pingKey] {
            let age = Int(max(0, Date().timeIntervalSince(cached.date)))
            let ageLabel = age < 60 ? "\(age)s ago" : "\(age / 60)m ago"
            sub.addItem(item("Last Ping (\(ageLabel)): \(cleanLabel(cached.summary))"))
        }
        sub.addItem(.separator())
        if let v4 = peer.ipv4Address {
            sub.addItem(copyMenuItem(label: "Tailscale IPv4", value: v4))
        }
        if let v6 = peer.ipv6Address {
            sub.addItem(copyMenuItem(label: "Tailscale IPv6", value: v6))
        }
        if let dns = peer.magicDNSName {
            sub.addItem(copyMenuItem(label: "MagicDNS", value: dns))
        }
        if let pub = peer.publicIP {
            sub.addItem(copyMenuItem(label: "Public IP", value: pub))
        }
        sub.addItem(.separator())
        if let pingIP = peer.ipv4Address ?? peer.ipv6Address {
            let busy = pingInFlight[pingIP] != nil
            let pingItem = item(busy ? "Pinging \(cleanLabel(peer.displayName))…" : "Ping \(cleanLabel(peer.displayName))",
                                #selector(pingPeer(_:)), enabled: !busy)
            pingItem.representedObject = PingTarget(name: peer.displayName, ip: pingIP)
            sub.addItem(pingItem)
        }
        if let url = peer.sshURL {
            let sshItem = item("Open SSH in Terminal…", #selector(openSSH(_:)))
            sshItem.representedObject = url
            sshItem.toolTip = url.absoluteString
            sub.addItem(sshItem)
        }
        if sub.isOwn {
            let reason = peer.sendUnavailableReason
            let sendItem = item("Send Files via Taildrop…", #selector(selectFiles(_:)), enabled: reason == nil)
            sendItem.representedObject = peer.transferTarget
            sendItem.toolTip = reason ?? "Send files to \(peer.displayName)"
            sub.addItem(sendItem)
        }
    }

    func appendServeAndFunnelMenu(to menu: NSMenu) {
        let serveMenu = NSMenu()
        serveMenu.autoenablesItems = false
        let busy = controlToken != nil || routingCommandInFlight
        let defaultHost = status?.selfNode?.magicDNSName
        let entries = serveConfig?.entries(defaultHost: defaultHost) ?? []
        let funnelEntries = entries.filter { $0.isFunnel }
        let tailnetEntries = entries.filter { !$0.isFunnel }

        if let serveError {
            let errItem = item("Unable to load Serve status")
            errItem.toolTip = serveError
            serveMenu.addItem(errItem)
        } else if entries.isEmpty {
            serveMenu.addItem(item("No active Serve or Funnel endpoints"))
        } else {
            func addEntrySubmenu(_ entry: ServeEntry) {
                let sub = NSMenu()
                sub.autoenablesItems = false
                let scopeDesc = entry.isFunnel ? "Public Internet (Funnel)" : "Tailnet Only (Serve)"
                let sessionDesc = entry.isForeground ? " · Foreground CLI" : " · Background"
                sub.addItem(item("\(scopeDesc)\(sessionDesc)"))
                if let svc = entry.serviceName, !svc.isEmpty {
                    sub.addItem(item("Service: \(cleanLabel(svc))"))
                }
                if let pp = entry.proxyProtocol, pp > 0 {
                    sub.addItem(item("PROXY Protocol: v\(pp)"))
                }
                sub.addItem(.separator())
                if let url = entry.browsableURL {
                    let openItem = item("Open in Browser…", #selector(openExternalURL(_:)), symbol: "safari")
                    openItem.representedObject = url
                    openItem.toolTip = url.absoluteString
                    sub.addItem(openItem)
                }
                sub.addItem(copyMenuItem(label: "URL", value: entry.urlString))
                sub.addItem(copyMenuItem(label: "Target", value: entry.target))
                sub.addItem(.separator())
                let stopItem = item("Turn Off", #selector(stopServeEntry(_:)),
                                    enabled: !busy && !entry.isForeground, symbol: "stop.circle")
                stopItem.representedObject = ServeEntryBox(entry)
                if entry.isForeground {
                    stopItem.toolTip = "This endpoint is owned by a foreground CLI session and stops when that CLI command exits."
                } else {
                    stopItem.toolTip = "Stop and remove this \(entry.isFunnel ? "Funnel" : "Serve") endpoint."
                }
                sub.addItem(stopItem)
                appendRoot(cleanLabel(entry.menuTitle), submenu: sub, to: serveMenu,
                           symbol: entry.isFunnel ? "globe" : "lock.shield")
            }

            if !funnelEntries.isEmpty {
                serveMenu.addItem(item("Public Funnel (\(funnelEntries.count))"))
                for entry in funnelEntries { addEntrySubmenu(entry) }
            }
            if !tailnetEntries.isEmpty {
                if !funnelEntries.isEmpty { serveMenu.addItem(.separator()) }
                serveMenu.addItem(item("Tailnet Serve (\(tailnetEntries.count))"))
                for entry in tailnetEntries { addEntrySubmenu(entry) }
            }
        }

        serveMenu.addItem(.separator())
        let newServe = item("New Serve…", #selector(promptNewServe), enabled: !busy, symbol: "plus.circle")
        newServe.toolTip = "Share a local port, URL, or file/folder privately within your tailnet."
        serveMenu.addItem(newServe)

        let newFunnel = item("New Funnel…", #selector(promptNewFunnel), enabled: !busy, symbol: "globe.badge.chevron.backward")
        newFunnel.toolTip = "Expose a local service publicly to the internet via Tailscale Funnel (ports 443, 8443, 10000)."
        serveMenu.addItem(newFunnel)

        serveMenu.addItem(.separator())
        let hasBg = serveConfig?.hasBackgroundEntries == true
        let resetItem = item("Reset All Serve & Funnel…", #selector(resetAllServe),
                             enabled: !busy && hasBg, symbol: "trash")
        resetItem.toolTip = hasBg ? "Remove all background Serve and Funnel configurations." : "No background Serve or Funnel configurations to reset."
        serveMenu.addItem(resetItem)

        let refreshServe = item("Refresh Serve Status", #selector(refreshServeNow), symbol: "arrow.clockwise")
        serveMenu.addItem(refreshServe)

        let rootTitle: String
        if !entries.isEmpty {
            if !funnelEntries.isEmpty && !tailnetEntries.isEmpty {
                rootTitle = "Serve & Funnel · \(tailnetEntries.count) Serve, \(funnelEntries.count) Funnel"
            } else if !funnelEntries.isEmpty {
                rootTitle = "Serve & Funnel · \(funnelEntries.count) Funnel"
            } else {
                rootTitle = "Serve & Funnel · \(tailnetEntries.count) Serve"
            }
        } else {
            rootTitle = "Serve & Funnel"
        }
        appendRoot(rootTitle, submenu: serveMenu, to: menu, symbol: "globe")
    }

    func appendAccountMenu(to menu: NSMenu) {
        let accountMenu = NSMenu()
        accountMenu.autoenablesItems = false
        let busy = controlToken != nil || routingCommandInFlight
        if daemonReachable {
            for profile in profiles {
                let isCurrent = profile.id == currentProfileID
                let entry = item(cleanLabel(profile.displayLabel), #selector(switchProfile(_:)),
                                 enabled: !busy && !isCurrent && TailscaleNetworkHelpers.isValidProfileID(profile.id))
                entry.state = isCurrent ? .on : .off
                entry.representedObject = profile.id
                entry.toolTip = "Profile ID: \(profile.id)"
                accountMenu.addItem(entry)
            }
            if !profiles.isEmpty { accountMenu.addItem(.separator()) }
            accountMenu.addItem(item("Add Another Account…", #selector(addNewAccount), enabled: !busy, symbol: "person.badge.plus"))
            accountMenu.items.last?.toolTip = "Sign in to an additional Tailscale account profile."
            let nickname = preferences?.profileName?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let nicknameTitle = nickname.isEmpty
                ? "Account Nickname…"
                : "Account Nickname · \(cleanLabel(nickname))…"
            let nicknameItem = item(nicknameTitle, #selector(promptNickname), enabled: !busy && preferences != nil)
            nicknameItem.toolTip = "Set a friendly nickname for the current Tailscale account profile."
            accountMenu.addItem(nicknameItem)
            let reauthItem = item("Force Re-authenticate…", #selector(forceReauth), enabled: !busy, symbol: "key")
            reauthItem.toolTip = "Run tailscale up --force-reauth to refresh your node authentication in the browser."
            accountMenu.addItem(reauthItem)

            let others = profiles.filter { $0.id != currentProfileID && TailscaleNetworkHelpers.isValidProfileID($0.id) }
            if currentProfileID != nil, !others.isEmpty {
                let removeMenu = NSMenu()
                removeMenu.autoenablesItems = false
                for profile in others {
                    let entry = item(cleanLabel(profile.displayLabel) + "…", #selector(removeProfile(_:)), enabled: !busy)
                    entry.representedObject = profile.id
                    removeMenu.addItem(entry)
                }
                appendRoot("Remove Account From This Mac", submenu: removeMenu, to: accountMenu, symbol: "person.badge.minus")
            }
            let logoutItem = item("Log Out…", #selector(logoutTailscale), enabled: !busy, symbol: "rectangle.portrait.and.arrow.right")
            logoutItem.toolTip = "Disconnect and log out of the current Tailscale account on this device."
            accountMenu.addItem(logoutItem)
            accountMenu.addItem(.separator())
        }
        accountMenu.addItem(item("Open Admin Console…", #selector(openAdminConsole), symbol: "safari"))
        let current = profiles.first(where: { $0.id == currentProfileID })?.displayLabel
        appendRoot(current.map { "Account · \(cleanLabel($0))" } ?? "Account", submenu: accountMenu, to: menu, symbol: "person.crop.circle")
    }

    func appendSettingsMenu(to menu: NSMenu) {
        let settingsMenu = NSMenu()
        settingsMenu.autoenablesItems = false
        if daemonReachable {
            appendDaemonSettings(to: settingsMenu)
            settingsMenu.addItem(.separator())
        }
        let refresh = item("Refresh Status", #selector(refreshNow), symbol: "arrow.clockwise")
        refresh.keyEquivalent = "r"
        settingsMenu.addItem(refresh)
        settingsMenu.addItem(item("Reconnect Event Stream", #selector(reconnectWatcher), symbol: "waveform.path.ecg"))
        settingsMenu.addItem(item("Installation Info…", #selector(showDiagnostics), symbol: "info.circle"))
        if let notice = lastNotice {
            settingsMenu.addItem(item("Last Notice · \(cleanLabel(notice.title))", #selector(showLastNotice), symbol: "bell"))
        }
        appendRoot("Settings", submenu: settingsMenu, to: menu, symbol: "gearshape")
    }

    // Everyday switches stay at the first level. Options that are usually set
    // once are grouped below them.
    private func appendDaemonSettings(to settingsMenu: NSMenu) {
        let busy = controlToken != nil || routingCommandInFlight
        let prefsAvailable = preferences != nil

        let routesItem = item("Accept Subnet Routes", #selector(toggleAcceptRoutes),
                              enabled: !busy && preferences?.routeAll != nil)
        routesItem.state = preferences?.routeAll == true ? .on : .off
        routesItem.toolTip = preferenceError ?? "Accept subnet routes advertised by other devices on your tailnet."
        settingsMenu.addItem(routesItem)

        let dnsItem = item("Use Tailscale DNS", #selector(toggleAcceptDNS),
                           enabled: !busy && preferences?.corpDNS != nil)
        dnsItem.state = preferences?.corpDNS == true ? .on : .off
        dnsItem.toolTip = preferenceError ?? "Use MagicDNS and tailnet DNS settings."
        settingsMenu.addItem(dnsItem)

        let shieldsItem = item("Shields Up (Block Incoming)", #selector(toggleShieldsUp),
                               enabled: !busy && preferences?.shieldsUp != nil)
        shieldsItem.state = preferences?.shieldsUp == true ? .on : .off
        shieldsItem.toolTip = preferenceError ?? "Block all incoming connections from other devices on your tailnet."
        settingsMenu.addItem(shieldsItem)

        let sshItem = item("Tailscale SSH Server", #selector(toggleRunSSH),
                           enabled: !busy && preferences?.runSSH != nil)
        sshItem.state = preferences?.runSSH == true ? .on : .off
        sshItem.toolTip = preferenceError ?? "Run a Tailscale SSH server on this Mac according to tailnet ACLs."
        settingsMenu.addItem(sshItem)
        settingsMenu.addItem(.separator())

        let sharingMenu = NSMenu()
        sharingMenu.autoenablesItems = false
        let advertisedSubnets = preferences?.advertisedSubnetRoutes ?? []
        let subnetTitle = advertisedSubnets.isEmpty
            ? "Advertise Subnet Routes…"
            : "Advertise Subnet Routes (\(advertisedSubnets.count))…"
        let advertiseSubnetsItem = item(subnetTitle, #selector(promptAdvertiseSubnetRoutes),
                                        enabled: !busy && prefsAvailable)
        advertiseSubnetsItem.state = advertisedSubnets.isEmpty ? .off : .on
        advertiseSubnetsItem.toolTip = advertisedSubnets.isEmpty
            ? "Expose local CIDR subnet routes to your tailnet (e.g. 192.168.1.0/24)."
            : "Advertising: \(advertisedSubnets.joined(separator: ", "))"
        sharingMenu.addItem(advertiseSubnetsItem)

        let appConnectorItem = item("Advertise as App Connector", #selector(toggleAppConnector),
                                    enabled: !busy && prefsAvailable)
        appConnectorItem.state = preferences?.advertisesAppConnector == true ? .on : .off
        appConnectorItem.toolTip = preferenceError ?? "Offer this Mac as an App Connector for domain-specific tailnet traffic."
        sharingMenu.addItem(appConnectorItem)

        let relayPort = preferences?.relayServerPort
        let relayTitle = relayPort.map { "Relay Server Port · \($0)…" } ?? "Relay Server Port…"
        let relayItem = item(relayTitle, #selector(promptRelayServerPort), enabled: !busy && prefsAvailable)
        relayItem.state = relayPort != nil ? .on : .off
        relayItem.toolTip = relayPort.map { "Peer Relay UDP port: \($0). Clear to disable." }
            ?? "Bind a UDP port for Peer Relay connections (0 picks a random port; leave blank to disable)."
        sharingMenu.addItem(relayItem)

        let endpoints = preferences?.relayServerStaticEndpoints ?? []
        let endpointsItem = item(endpoints.isEmpty ? "Relay Static Endpoints…" : "Relay Static Endpoints (\(endpoints.count))…",
                                 #selector(promptRelayStaticEndpoints), enabled: !busy && prefsAvailable)
        endpointsItem.state = endpoints.isEmpty ? .off : .on
        endpointsItem.toolTip = endpoints.isEmpty ? "Fixed addresses where other devices can reach this Mac's Peer Relay." : endpoints.joined(separator: ", ")
        sharingMenu.addItem(endpointsItem)
        appendRoot("Routes & Relay", submenu: sharingMenu, to: settingsMenu, symbol: "point.3.connected.trianglepath.dotted")

        let deviceMenu = NSMenu()
        deviceMenu.autoenablesItems = false
        let hostnameOverride = preferences?.hostname?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let hostnameTitle = hostnameOverride.isEmpty
            ? "Device Hostname…"
            : "Device Hostname · \(cleanLabel(hostnameOverride))…"
        let hostnameItem = item(hostnameTitle, #selector(promptHostname), enabled: !busy && prefsAvailable)
        hostnameItem.toolTip = hostnameOverride.isEmpty
            ? "Using macOS system hostname. Set a custom MagicDNS hostname or leave blank for OS default."
            : "Custom hostname override: \(hostnameOverride)"
        deviceMenu.addItem(hostnameItem)

        let operatorUser = preferences?.operatorUser ?? ""
        let operatorItem = item(operatorUser.isEmpty ? "Operator User…" : "Operator User · \(cleanLabel(operatorUser))…",
                                #selector(promptOperator), enabled: !busy && prefsAvailable)
        operatorItem.toolTip = "The macOS user who can control Tailscale without administrator access."
        deviceMenu.addItem(operatorItem)

        let postureItem = item("Report Device Posture", #selector(toggleReportPosture),
                               enabled: !busy && preferences?.postureChecking != nil)
        postureItem.state = preferences?.postureChecking == true ? .on : .off
        postureItem.toolTip = preferenceError ?? "Allow the tailnet management plane to gather device posture information."
        deviceMenu.addItem(postureItem)

        let webClientItem = item("Web Client (Port 5252)", #selector(toggleRunWebClient),
                                 enabled: !busy && preferences?.runWebClient != nil)
        webClientItem.state = preferences?.runWebClient == true ? .on : .off
        webClientItem.toolTip = preferenceError ?? "Expose the Tailscale web management interface on this device over Tailscale port 5252."
        deviceMenu.addItem(webClientItem)

        if preferences?.runWebClient == true, let ip = status?.selfNode?.primaryAddress {
            let host = ip.contains(":") ? "[\(ip)]" : ip
            if let webURL = URL(string: "http://\(host):5252") {
                let openWeb = item("Open Web Client…", #selector(openExternalURL(_:)), symbol: "safari")
                openWeb.representedObject = webURL
                openWeb.toolTip = webURL.absoluteString
                deviceMenu.addItem(openWeb)
            }
        }
        deviceMenu.addItem(.separator())

        let updateCheckItem = item("Check for Tailscale Updates", #selector(toggleUpdateCheck),
                                   enabled: !busy && preferences?.autoUpdateCheck != nil)
        updateCheckItem.state = preferences?.autoUpdateCheck == true ? .on : .off
        updateCheckItem.toolTip = preferenceError ?? "Notify when a newer Tailscale version is available."
        deviceMenu.addItem(updateCheckItem)

        let autoUpdateItem = item("Auto-Update Tailscale", #selector(toggleAutoUpdate),
                                  enabled: !busy && prefsAvailable)
        autoUpdateItem.state = preferences?.autoUpdateApply == true ? .on : .off
        autoUpdateItem.toolTip = preferenceError ?? "Automatically apply Tailscale client updates when supported."
        deviceMenu.addItem(autoUpdateItem)
        appendRoot("Device & Updates", submenu: deviceMenu, to: settingsMenu, symbol: "desktopcomputer")
    }

    func cleanLabel(_ value: String) -> String {
        let line = value.components(separatedBy: .newlines).joined(separator: " ")
        return line.count > 72 ? String(line.prefix(69)) + "…" : line
    }

    func peerMenuTitle(_ peer: PeerInfo) -> String {
        let suffix = peer.sendUnavailableReason.map { " · \($0)" } ?? ""
        return "\(peer.online == true ? "●" : "○") \(cleanLabel(peer.displayName))\(suffix)"
    }

    @objc func refreshNow() {
        lastProfileRefresh = nil
        lastServeRefresh = nil
        statusRefresh.invalidate()
        refreshStatus()
        refreshServeConfig(force: true)
        refreshRemoteDrives(force: true)
        refreshSleepPrevention()
        refreshRoutingHelper(force: true)
    }
    @objc func reconnectWatcher() { watcher?.reconnect(); refreshStatus() }
    @objc func quitApp() {
        guard lidSleepDisabled, !sleepToggleInFlight, !sleeping else {
            NSApp.terminate(nil)
            return
        }
        NSApp.activate(ignoringOtherApps: true)
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = "Prevent Sleep is still on"
        alert.informativeText = "This Mac will not sleep, even with the lid closed, until the setting is turned off. Quitting Trayscale does not turn it off\(sleepTimerEnd == nil ? "" : ", and its timer cannot run while Trayscale is closed")."
        alert.addButton(withTitle: "Turn Off and Quit")
        alert.addButton(withTitle: "Leave On and Quit")
        alert.addButton(withTitle: "Cancel")
        switch alert.runModal() {
        case .alertFirstButtonReturn:
            // Stay open if the change fails or is declined, so it can be retried.
            stopSleepPrevention { if $0 { NSApp.terminate(nil) } }
        case .alertSecondButtonReturn: NSApp.terminate(nil)
        default: break
        }
    }

    @objc func showLastNotice() {
        guard let notice = lastNotice else { return }
        showAlert(notice.title, notice.message)
    }

    @objc func showDiagnostics() {
        var lines = [
            "Version: \(Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "3.2.0")",
            "CLI: \(client.configuration.tailscalePath)",
            "Socket: \(client.configuration.socketPath)",
            "Download Folder: \(downloadDirectory.path)",
            "Backend: \(status?.backendState ?? "Pending")",
            "Event Stream: \(watchError == nil ? "Connected or connecting" : "Reconnecting")"
        ]
        if let error = statusError { lines.append("Status Error: \(error)") }
        if let error = watchError { lines.append("Event Stream Error: \(error)") }
        if let error = preferenceError { lines.append("Preferences Error: \(error)") }
        if let error = lastInboxError { lines.append("Receive Error: \(error)") }
        lines.append("Prevent Sleep: \(preventSleepEnabled ? "Enabled" : "Disabled") · Lid Closed: \(lidSleepDisabled ? "Enabled" : "Disabled")")
        lines.append("Managed Routing: \(routingSummary)")
        if let error = routingError { lines.append("Routing Helper Error: \(error)") }
        lines.append("Receiving files and changing settings require tailscaled operator permissions for your user.")
        showCopyableAlert("Trayscale Installation & Connection Info", lines.joined(separator: "\n\n"), copyButtonTitle: "Copy Diagnostics")
    }

    func showAlert(_ title: String, _ message: String) {
        DispatchQueue.main.async {
            NSApp.activate(ignoringOtherApps: true)
            let alert = NSAlert()
            alert.messageText = title
            alert.informativeText = String(message.prefix(5000))
            alert.addButton(withTitle: "OK")
            alert.runModal()
        }
    }

    func showCopyableAlert(_ title: String, _ message: String, copyButtonTitle: String) {
        DispatchQueue.main.async {
            NSApp.activate(ignoringOtherApps: true)
            let alert = NSAlert()
            alert.messageText = title
            let clipped = String(message.prefix(5000))
            alert.informativeText = clipped
            alert.addButton(withTitle: "OK")
            alert.addButton(withTitle: copyButtonTitle)
            if alert.runModal() == .alertSecondButtonReturn {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(clipped, forType: .string)
            }
        }
    }

    @objc func openLogin() {
        guard let url = authURL else { return }
        NSWorkspace.shared.open(url)
    }

    @objc func toggleConnection() {
        driveMounts = DriveMount.current()
        if running && !driveMounts.isEmpty {
            guard confirmAction(
                title: "Eject Taildrive folders first?",
                message: "Finder can stop responding if Tailscale disconnects while these folders are mounted: \(driveMounts.map(\.name).joined(separator: ", ")).",
                confirmTitle: "Eject and Disconnect"
            ) else { return }
            ejectDrives(driveMounts) { [weak self] succeeded in if succeeded { self?.changeConnection() } }
            return
        }
        changeConnection()
    }

    private func changeConnection() {
        runControl(running ? ["down"] : ["up"],
                   successTitle: running ? "Tailscale Disconnected" : "Tailscale Connection Requested",
                   successMessage: running ? "Disconnected from Tailscale." : "Updating connection status.")
    }

    @objc func openExitNodeIssue() {
        if let url = URL(string: "https://github.com/tailscale/tailscale/issues/1650") {
            NSWorkspace.shared.open(url)
        }
    }

    @objc func openAdminConsole() {
        if let url = URL(string: "https://login.tailscale.com/admin/machines") {
            NSWorkspace.shared.open(url)
        }
    }

    @objc func copyMenuValue(_ sender: NSMenuItem) {
        guard let payload = sender.representedObject as? CopyPayload else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(payload.value, forType: .string)
        notify("Copied \(payload.label)", payload.value)
    }

    @objc func openSSH(_ sender: NSMenuItem) {
        guard let url = sender.representedObject as? URL, url.scheme == "ssh" else { return }
        if !NSWorkspace.shared.open(url) {
            showAlert("Unable to Open SSH", "No SSH handler could open \(url.absoluteString).")
        }
    }

    @objc func pingPeer(_ sender: NSMenuItem) {
        guard let target = sender.representedObject as? PingTarget,
              pingInFlight[target.ip] == nil, !terminating else { return }
        let token = CancellationToken()
        pingInFlight[target.ip] = token
        let currentClient = client!
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let result = Result { try currentClient.ping(ip: target.ip, cancellation: token) }
            DispatchQueue.main.async {
                guard let self, !self.terminating, self.pingInFlight[target.ip] === token else { return }
                self.pingInFlight.removeValue(forKey: target.ip)
                if self.pingCache.count >= 64,
                   let oldest = self.pingCache.min(by: { $0.value.date < $1.value.date })?.key {
                    self.pingCache.removeValue(forKey: oldest)
                }
                switch result {
                case .success(let reply):
                    let summary = reply.formattedSummary
                    self.pingCache[target.ip] = (summary, Date())
                    self.notify("Ping \(target.name)", summary)
                case .failure(let error):
                    if isCancellationError(error) { return }
                    let message = error.localizedDescription
                    self.pingCache[target.ip] = ("Error", Date())
                    self.notify("Ping \(target.name) Failed", message)
                }
            }
        }
    }

    func egressMenuItem() -> NSMenuItem {
        item(egressToken == nil ? "Verify Egress IP…" : "Checking Egress IP…",
             #selector(verifyEgressIP), enabled: canCheckEgress)
    }

    func cancelEgressCheck() {
        egressToken?.cancel()
        egressToken = nil
    }

    @objc func verifyEgressIP() {
        guard canCheckEgress else { return }
        let token = CancellationToken()
        egressToken = token
        let currentClient = client!
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let check = currentClient.checkEgressIP(cancellation: token)
            DispatchQueue.main.async {
                guard let self, !self.terminating, self.egressToken === token else { return }
                self.egressToken = nil
                var lines: [String] = []
                lines.append("External IPv4: \(check.ipv4 ?? "Unavailable (\(check.ipv4Error ?? "unknown"))")")
                lines.append("External IPv6: \(check.ipv6 ?? "Unavailable (\(check.ipv6Error ?? "unknown"))")")
                if let active = self.peers.first(where: { $0.exitNode == true }) {
                    lines.append("Selected Exit Node: \(active.displayName)")
                } else if self.preferences?.hasExitNode == true {
                    lines.append("Selected Exit Node: Selected (device unavailable)")
                } else {
                    lines.append(self.preferences == nil ? "Selected Exit Node: Unknown" : "Selected Exit Node: None")
                }
                lines.append("Managed Routing: \(self.routingSummary)")
                if self.routingSnapshotIsFresh, self.preferences?.hasExitNode == true,
                   let advice = check.routingAdvice(self.routingStatus) { lines.append(advice) }
                NSApp.activate(ignoringOtherApps: true)
                let alert = NSAlert()
                alert.messageText = "Observed Egress IP"
                alert.informativeText = lines.joined(separator: "\n\n")
                if check.ipv4 != nil { alert.addButton(withTitle: "Copy IPv4") }
                if check.ipv6 != nil && check.ipv6 != check.ipv4 { alert.addButton(withTitle: "Copy IPv6") }
                alert.addButton(withTitle: "Close")
                let choice = alert.runModal()
                if check.ipv4 != nil, choice == .alertFirstButtonReturn, let v4 = check.ipv4 {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(v4, forType: .string)
                } else if check.ipv6 != nil && check.ipv6 != check.ipv4 {
                    let expected: NSApplication.ModalResponse = check.ipv4 != nil ? .alertSecondButtonReturn : .alertFirstButtonReturn
                    if choice == expected, let v6 = check.ipv6 {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(v6, forType: .string)
                    }
                }
            }
        }
    }

    @objc func toggleAcceptRoutes() {
        guard let current = preferences?.routeAll else { return }
        let next = !current
        runControl(["set", "--accept-routes=\(next)"],
                   successTitle: "Subnet Routes Updated",
                   successMessage: next ? "Enabled accepting tailnet subnet routes." : "Disabled accepting tailnet subnet routes.")
    }

    @objc func toggleAcceptDNS() {
        guard let current = preferences?.corpDNS else { return }
        let next = !current
        runControl(["set", "--accept-dns=\(next)"],
                   successTitle: "Tailscale DNS Updated",
                   successMessage: next ? "Enabled Tailscale DNS (--accept-dns)." : "Disabled Tailscale DNS (--accept-dns).")
    }

    @objc func openExternalURL(_ sender: NSMenuItem) {
        guard let url = sender.representedObject as? URL,
              let scheme = url.scheme?.lowercased(),
              scheme == "https" || scheme == "http" else { return }
        NSWorkspace.shared.open(url)
    }

    @objc func refreshServeNow() {
        lastServeRefresh = nil
        refreshServeConfig(force: true)
    }

    @objc func promptNewServe() { presentServeEditor(initialFunnel: false) }
    @objc func promptNewFunnel() { presentServeEditor(initialFunnel: true) }

    private func presentServeEditor(initialFunnel: Bool) {
        guard controlToken == nil, !routingCommandInFlight, !sleeping, !terminating else { return }
        NSApp.activate(ignoringOtherApps: true)
        let editor = ServeEditorController(initialFunnel: initialFunnel)
        let alert = NSAlert()
        alert.alertStyle = .informational
        alert.messageText = initialFunnel ? "New Tailscale Funnel" : "New Tailscale Serve"
        alert.informativeText = "Configure a background endpoint without using the terminal."
        alert.accessoryView = editor.container
        alert.addButton(withTitle: "Start")
        alert.addButton(withTitle: "Cancel")
        alert.window.initialFirstResponder = editor.targetField
        guard alert.runModal() == .alertFirstButtonReturn, !sleeping, !terminating else { return }

        guard let port = editor.selectedPort else {
            notify("Invalid Port", "Enter a valid port number between 1 and 65535.")
            return
        }
        let funnel = editor.isFunnel
        let proto = editor.selectedProtocol
        let mount = editor.mountPathField.stringValue
        let target = editor.targetField.stringValue
        do {
            let args = try ServeCommandBuilder.buildStartArguments(
                funnel: funnel,
                protocolKind: proto,
                port: port,
                mountPath: mount,
                target: target,
                proxyProtocol: editor.selectedProxyProtocol
            )
            let modeLabel = funnel ? "Funnel" : "Serve"
            if funnel {
                guard confirmAction(
                    title: "Make this public on the internet?",
                    message: "Anyone with the address will be able to reach \(target.trimmingCharacters(in: .whitespacesAndNewlines)) through port \(port), without signing in to your tailnet. It stays public until you turn it off.",
                    confirmTitle: "Make Public"
                ) else { return }
            }
            runControl(args,
                       successTitle: "\(modeLabel) Started",
                       successMessage: "Configured \(modeLabel) (\(proto.displayName) :\(port) -> \(target.trimmingCharacters(in: .whitespacesAndNewlines))).",
                       confirmEndpoint: { $0.hasBackgroundEndpoint(funnel: funnel, protocolKind: proto, port: port) })
        } catch {
            notify("Invalid Serve Configuration", error.localizedDescription)
        }
    }

    @objc func showServeApproval(_ url: NSURL) {
        if confirmAction(title: "Approval needed",
                         message: "Your tailnet has not enabled this feature, so the endpoint was not started. Approve it in the browser, then start the endpoint again.",
                         confirmTitle: "Open Approval Page", style: .informational) {
            NSWorkspace.shared.open(url as URL)
        }
    }

    @objc func stopServeEntry(_ sender: NSMenuItem) {
        guard let box = sender.representedObject as? ServeEntryBox else { return }
        let entry = box.entry
        guard !entry.isForeground else { return }
        let modeLabel = entry.isFunnel ? "Funnel" : "Serve"
        runControl(entry.turnOffArguments,
                   successTitle: "\(modeLabel) Stopped",
                   successMessage: "Turned off \(entry.protocolKind.displayName) :\(entry.port) (\(entry.target)).")
    }

    @objc func resetAllServe() {
        guard !sleeping, !terminating else { return }
        NSApp.activate(ignoringOtherApps: true)
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = "Reset All Serve & Funnel?"
        alert.informativeText = "This removes all background Tailscale Serve and Funnel configurations on this Mac."
        alert.addButton(withTitle: "Reset All")
        alert.addButton(withTitle: "Cancel")
        guard alert.runModal() == .alertFirstButtonReturn, !sleeping, !terminating else { return }
        runControl(["serve", "reset"],
                   successTitle: "Serve & Funnel Reset",
                   successMessage: "Cleared all background Serve and Funnel configurations.")
    }

    private func promptTextInput(title: String, message: String, placeholder: String,
                                 initialValue: String, confirmTitle: String = "Save") -> String? {
        guard !sleeping, !terminating else { return nil }
        NSApp.activate(ignoringOtherApps: true)
        let alert = NSAlert()
        alert.alertStyle = .informational
        alert.messageText = title
        alert.informativeText = message
        let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 320, height: 24))
        field.placeholderString = placeholder
        field.stringValue = initialValue
        alert.accessoryView = field
        alert.addButton(withTitle: confirmTitle)
        alert.addButton(withTitle: "Cancel")
        alert.window.initialFirstResponder = field
        guard alert.runModal() == .alertFirstButtonReturn, !sleeping, !terminating else { return nil }
        return field.stringValue
    }

    private func confirmAction(title: String, message: String, confirmTitle: String,
                               style: NSAlert.Style = .warning) -> Bool {
        guard !sleeping, !terminating else { return false }
        NSApp.activate(ignoringOtherApps: true)
        let alert = NSAlert()
        alert.alertStyle = style
        alert.messageText = title
        alert.informativeText = message
        alert.addButton(withTitle: confirmTitle)
        alert.addButton(withTitle: "Cancel")
        return alert.runModal() == .alertFirstButtonReturn && !sleeping && !terminating
    }

    @objc func toggleShieldsUp() {
        guard let current = preferences?.shieldsUp else { return }
        let next = !current
        runControl(["set", "--shields-up=\(next)"],
                   successTitle: "Shields Up Updated",
                   successMessage: next ? "Enabled Shields Up (incoming tailnet connections blocked)."
                                        : "Disabled Shields Up (incoming tailnet connections allowed).")
    }

    @objc func toggleRunSSH() {
        guard let current = preferences?.runSSH else { return }
        let next = !current
        if !next {
            guard confirmAction(
                title: "Disable Tailscale SSH Server?",
                message: "Existing or future Tailscale SSH connections to this Mac will be closed or rejected.",
                confirmTitle: "Disable SSH"
            ) else { return }
            runControl(["set", "--ssh=false", "--accept-risk=lose-ssh"],
                       successTitle: "Tailscale SSH Updated",
                       successMessage: "Disabled Tailscale SSH server.")
        } else {
            runControl(["set", "--ssh=true"],
                       successTitle: "Tailscale SSH Updated",
                       successMessage: "Enabled Tailscale SSH server.")
        }
    }

    @objc func toggleRunWebClient() {
        guard let current = preferences?.runWebClient else { return }
        let next = !current
        runControl(["set", "--webclient=\(next)"],
                   successTitle: "Web Client Updated",
                   successMessage: next ? "Enabled Tailscale Web Client on port 5252."
                                        : "Disabled Tailscale Web Client.")
    }

    @objc func toggleReportPosture() {
        guard let current = preferences?.postureChecking else { return }
        let next = !current
        runControl(["set", "--report-posture=\(next)"],
                   successTitle: "Device Posture Updated",
                   successMessage: next ? "Enabled device posture reporting."
                                        : "Disabled device posture reporting.")
    }

    @objc func toggleAppConnector() {
        guard let preferences else { return }
        let next = !preferences.advertisesAppConnector
        if next {
            guard confirmAction(
                title: "Advertise as App Connector on macOS?",
                message: "Tailscale marks macOS App Connector mode as experimental. Continue and accept risk?",
                confirmTitle: "Enable App Connector"
            ) else { return }
            runControl(["set", "--advertise-connector=true", "--accept-risk=mac-app-connector"],
                       successTitle: "App Connector Updated",
                       successMessage: "Advertising this Mac as an App Connector.")
        } else {
            runControl(["set", "--advertise-connector=false"],
                       successTitle: "App Connector Updated",
                       successMessage: "Stopped advertising this Mac as an App Connector.")
        }
    }

    @objc func toggleUpdateCheck() {
        guard let current = preferences?.autoUpdateCheck else { return }
        let next = !current
        runControl(["set", "--update-check=\(next)"],
                   successTitle: "Update Check Updated",
                   successMessage: next ? "Enabled Tailscale update notifications."
                                        : "Disabled Tailscale update notifications.")
    }

    @objc func toggleAutoUpdate() {
        let next = !(preferences?.autoUpdateApply == true)
        runControl(["set", "--auto-update=\(next)"],
                   successTitle: "Auto-Update Updated",
                   successMessage: next ? "Enabled Tailscale auto-updates."
                                        : "Disabled Tailscale auto-updates.")
    }

    @objc func promptAdvertiseSubnetRoutes() {
        let current = (preferences?.advertisedSubnetRoutes ?? []).joined(separator: ", ")
        guard let input = promptTextInput(
            title: "Advertise Subnet Routes",
            message: "Enter comma-separated CIDR routes to advertise (for example: 192.168.1.0/24, 10.0.0.0/8). Leave blank to stop advertising subnet routes. Exit Node advertising is preserved.",
            placeholder: "192.168.1.0/24, 10.0.0.0/8",
            initialValue: current
        ) else { return }
        guard let routes = ServeCommandBuilder.validateSubnetRoutes(input) else {
            notify("Invalid Subnet Routes", "Enter valid comma-separated IPv4 or IPv6 CIDR prefixes (e.g. 192.168.1.0/24).")
            return
        }
        let value = routes.joined(separator: ",")
        runControl(["set", "--advertise-routes=\(value)"],
                   successTitle: "Advertised Subnet Routes Updated",
                   successMessage: routes.isEmpty ? "Cleared advertised subnet routes."
                                                  : "Advertising subnet routes: \(routes.joined(separator: ", ")).")
    }

    @objc func promptHostname() {
        let current = preferences?.hostname ?? ""
        guard let input = promptTextInput(
            title: "Device Hostname",
            message: "Set a custom Tailscale MagicDNS hostname for this Mac, or leave blank to use the macOS system hostname.",
            placeholder: "my-macbook",
            initialValue: current
        ) else { return }
        guard let validated = ServeCommandBuilder.validateHostname(input) else {
            notify("Invalid Hostname", "Hostname may contain only letters, digits, and internal hyphens (max 63 characters).")
            return
        }
        runControl(["set", "--hostname=\(validated)"],
                   successTitle: "Device Hostname Updated",
                   successMessage: validated.isEmpty ? "Reset hostname to macOS default."
                                                     : "Updated Tailscale hostname to \(validated).")
    }

    @objc func promptNickname() {
        let current = preferences?.profileName ?? ""
        guard let input = promptTextInput(
            title: "Account Nickname",
            message: "Set a local nickname for the current Tailscale account profile, or leave blank to clear it.",
            placeholder: "Work or Personal",
            initialValue: current
        ) else { return }
        guard let validated = ServeCommandBuilder.validateNickname(input) else {
            notify("Invalid Nickname", "Nickname must not start with '-' or contain control characters (max 64 characters).")
            return
        }
        runControl(["set", "--nickname=\(validated)"],
                   successTitle: "Account Nickname Updated",
                   successMessage: validated.isEmpty ? "Cleared account nickname."
                                                     : "Updated account nickname to \(validated).")
    }

    @objc func promptRelayServerPort() {
        let current = preferences?.relayServerPort.map(String.init) ?? ""
        guard let input = promptTextInput(
            title: "Peer Relay Server Port",
            message: "Enter a UDP port number (0 chooses a random unused port), or leave blank to disable Peer Relay.",
            placeholder: "40000",
            initialValue: current
        ) else { return }
        guard let validated = ServeCommandBuilder.validateRelayPort(input) else {
            notify("Invalid Relay Port", "Enter a port number between 0 and 65535, or leave blank to disable.")
            return
        }
        runControl(["set", "--relay-server-port=\(validated)"],
                   successTitle: "Relay Server Port Updated",
                   successMessage: validated.isEmpty ? "Disabled Peer Relay server."
                                                     : "Updated Peer Relay UDP port to \(validated).")
    }

    @objc func promptRelayStaticEndpoints() {
        guard let input = promptTextInput(
            title: "Relay Static Endpoints",
            message: "Enter comma-separated IP:port addresses where other devices can reach this Mac's Peer Relay. Put IPv6 addresses in brackets. Leave blank to clear.",
            placeholder: "192.0.2.1:40000, [2001:db8::1]:40000",
            initialValue: (preferences?.relayServerStaticEndpoints ?? []).joined(separator: ", ")
        ) else { return }
        guard let endpoints = ServeCommandBuilder.validateEndpoints(input) else {
            notify("Invalid Relay Endpoints", "Enter addresses such as 192.0.2.1:40000 or [2001:db8::1]:40000.")
            return
        }
        runControl(["set", "--relay-server-static-endpoints=\(endpoints.joined(separator: ","))"],
                   successTitle: "Relay Endpoints Updated",
                   successMessage: endpoints.isEmpty ? "Cleared the static relay endpoints." : "Advertising \(endpoints.joined(separator: ", ")).")
    }

    @objc func promptOperator() {
        guard let input = promptTextInput(
            title: "Operator User",
            message: "Enter the macOS user name that can control Tailscale without administrator access. Leave blank to remove it. If you are not an administrator, removing yourself stops Trayscale from changing settings.",
            placeholder: NSUserName(),
            initialValue: preferences?.operatorUser ?? ""
        ) else { return }
        guard let user = ServeCommandBuilder.validateUserName(input) else {
            notify("Invalid User Name", "Enter a macOS account name, such as \(NSUserName()).")
            return
        }
        runControl(["set", "--operator=\(user)"],
                   successTitle: "Operator User Updated",
                   successMessage: user.isEmpty ? "Removed the operator user." : "\(user) can now control Tailscale.")
    }

    private func promptShareName(initial: String, message: String, confirm: String) -> String? {
        guard let input = promptTextInput(title: "Shared Folder Name", message: message, placeholder: "documents",
                                          initialValue: initial, confirmTitle: confirm) else { return nil }
        guard let name = ServeCommandBuilder.validateShareName(input) else {
            notify("Invalid Folder Name", "Use letters, digits, spaces, underscores or parentheses, and do not leave the name empty.")
            return nil
        }
        return name
    }

    @objc func mountDrive(_ sender: NSMenuItem) {
        guard let target = sender.representedObject as? DriveTarget else { return }
        mountDrive(target, thenOpen: false)
    }

    @objc func openDrive(_ sender: NSMenuItem) {
        guard let target = sender.representedObject as? DriveTarget else { return }
        if let path = target.path { showInFinder(path) } else { mountDrive(target, thenOpen: true) }
    }

    @objc func ejectDrive(_ sender: NSMenuItem) {
        guard let target = sender.representedObject as? DriveTarget, let path = target.path else { return }
        ejectDrives([DriveMount(address: target.address, path: path)]) { [weak self] succeeded in
            if succeeded { self?.notify("Folder Ejected", "Ejected \(target.name).") }
        }
    }

    // Finder reads the folder. Trayscale never looks inside a mounted volume, so
    // macOS has no reason to ask for network volume access after each update.
    private func showInFinder(_ path: String) {
        NSWorkspace.shared.open(URL(fileURLWithPath: path, isDirectory: true))
    }

    private func mountDrive(_ target: DriveTarget, thenOpen: Bool) {
        guard !terminating, !sleeping, let url = URL(string: target.address),
              driveActionsInFlight.insert(target.address).inserted else { return }
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            // Taildrive identifies this Mac by its tailnet connection. Connecting as
            // a guest without system dialogs keeps passwords and the keychain out of it.
            let openOptions = NSMutableDictionary()
            openOptions[kNAUIOptionKey] = kNAUIOptionNoUI
            openOptions[kNetFSUseGuestKey] = true
            var mountPoints: Unmanaged<CFArray>?
            let code = NetFSMountURLSync(url as CFURL, nil, nil, nil, openOptions, nil, &mountPoints)
            let created = (mountPoints?.takeRetainedValue() as? [String])?.first
            let path = created ?? (code == EEXIST ? DriveMount.current().first { $0.matches(target.address) }?.path : nil)
            DispatchQueue.main.async {
                guard let self, !self.terminating else { return }
                self.driveActionsInFlight.remove(target.address)
                self.updateDriveMounts()
                guard let path else {
                    self.notify("Folder Not Mounted", "macOS could not mount \(target.name) (error \(code)). Check that the device is online and still shares the folder.")
                    return
                }
                if thenOpen { self.showInFinder(path) }
                else { self.notify("Folder Mounted", "\(target.name) is at \(path).") }
            }
        }
    }

    private func ejectDrives(_ mounts: [DriveMount], completion: @escaping (Bool) -> Void) {
        guard let mount = mounts.first else { completion(true); return }
        guard driveActionsInFlight.insert(mount.address).inserted else { completion(false); return }
        FileManager.default.unmountVolume(at: URL(fileURLWithPath: mount.path, isDirectory: true), options: [.withoutUI]) { [weak self] error in
            DispatchQueue.main.async {
                guard let self, !self.terminating else { return }
                self.driveActionsInFlight.remove(mount.address)
                self.updateDriveMounts()
                if let error {
                    self.notify("Folder Not Ejected", "\(mount.name) may still be in use. Close its files and try again. \(error.localizedDescription)")
                    completion(false)
                } else {
                    self.ejectDrives(Array(mounts.dropFirst()), completion: completion)
                }
            }
        }
    }

    @objc func addDriveShare() {
        guard !sleeping, !terminating else { return }
        NSApp.activate(ignoringOtherApps: true)
        let panel = NSOpenPanel()
        panel.title = "Choose a Folder to Share With Your Tailnet"
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false
        guard panel.runModal() == .OK, let folder = panel.url else { return }
        guard let name = promptShareName(initial: ServeCommandBuilder.validateShareName(folder.lastPathComponent) ?? "",
                                         message: "Devices allowed by your tailnet policy will see \(folder.path) under this name.",
                                         confirm: "Share") else { return }
        guard driveShares?.contains(where: { $0.name == name }) != true else {
            notify("Folder Not Shared", "Another folder is already shared as \(name). Choose a different name.")
            return
        }
        runControl(["drive", "share", name, folder.path],
                   successTitle: "Folder Shared", successMessage: "Sharing \(folder.path) as \(name).")
    }

    @objc func renameDriveShare(_ sender: NSMenuItem) {
        guard let old = sender.representedObject as? String,
              let name = promptShareName(initial: old, message: "Enter a new name for this shared folder.", confirm: "Rename"),
              name != old else { return }
        runControl(["drive", "rename", old, name],
                   successTitle: "Shared Folder Renamed", successMessage: "\(old) is now shared as \(name).")
    }

    @objc func removeDriveShare(_ sender: NSMenuItem) {
        guard let name = sender.representedObject as? String else { return }
        runControl(["drive", "unshare", name],
                   successTitle: "Folder No Longer Shared", successMessage: "Stopped sharing \(name). The files are still on this Mac.")
    }

    @objc func removeProfile(_ sender: NSMenuItem) {
        guard let id = sender.representedObject as? String, id != currentProfileID,
              TailscaleNetworkHelpers.isValidProfileID(id) else { return }
        let label = profiles.first(where: { $0.id == id })?.displayLabel ?? id
        guard confirmAction(
            title: "Remove \(label) from this Mac?",
            message: "You will need to sign in again to use this account here. The account itself is not deleted.",
            confirmTitle: "Remove"
        ) else { return }
        runControl(["switch", "remove", id],
                   successTitle: "Account Removed", successMessage: "Removed \(label) from this Mac.")
    }

    @objc func forceReauth() {
        guard confirmAction(
            title: "Force Re-authenticate?",
            message: "Tailscale will start a fresh authentication flow. Choose 'Continue Sign In…' from the menu if a browser tab does not open automatically.",
            confirmTitle: "Re-authenticate"
        ) else { return }
        runControl(["up", "--force-reauth"],
                   successTitle: "Re-authentication Requested",
                   successMessage: "Completed re-authentication.")
    }

    @objc func addNewAccount() {
        guard confirmAction(
            title: "Add another account?",
            message: "This Mac disconnects from the current tailnet while you sign in. To go back, choose the previous account from the Account menu. If this Mac user is not an administrator, the new account may need operator access granted from Terminal.",
            confirmTitle: "Continue"
        ) else { return }
        runControl(["login"],
                   successTitle: "Account Sign-In Ready",
                   successMessage: "Started sign-in for a new Tailscale account.")
    }

    @objc func logoutTailscale() {
        guard confirmAction(
            title: "Log Out of Tailscale?",
            message: "This disconnects this Mac from your tailnet and expires the current node session until you sign in again.",
            confirmTitle: "Log Out"
        ) else { return }
        runControl(["logout"],
                   successTitle: "Logged Out",
                   successMessage: "Logged out of the current Tailscale account.")
    }

    @objc func switchProfile(_ sender: NSMenuItem) {
        guard let id = sender.representedObject as? String,
              TailscaleNetworkHelpers.isValidProfileID(id) else { return }
        let label = profiles.first(where: { $0.id == id })?.displayLabel ?? id
        runControl(["switch", id],
                   successTitle: "Account Switched",
                   successMessage: "Switched Tailscale profile to \(label).")
    }

    @objc func toggleAdvertiseExitNode() {
        guard let preferences else { return }
        let next = !preferences.advertisesExitNode
        if next && preferences.hasExitNode {
            notify("Exit Node Advertising Blocked", "Clear the selected Exit Node before advertising this Mac as an Exit Node.")
            return
        }
        runControl(["set", "--advertise-exit-node=\(next)"],
                   successTitle: "Exit Node Advertising Updated",
                   successMessage: next ? "Advertising this Mac as an Exit Node. Approve it in the Tailscale admin console."
                                        : "Stopped advertising this Mac as an Exit Node.")
    }

    @objc func selectExitNode(_ sender: NSMenuItem) {
        if let previous = sender.representedObject as? ExitSelection {
            guard previous == ExitSelection(preferences) else {
                notify("Exit Node Not Changed", "The selection changed. Reopen the menu and try again.")
                refreshStatus()
                return
            }
            runControl(["set", "--exit-node="],
                       successTitle: "Exit Node Clear Requested",
                       successMessage: "The daemon accepted the request to clear its Exit Node. Check Managed Exit Routing for route recovery.",
                       routing: .clearExitNode)
            return
        }
        guard let preferences else {
            notify("Exit Node Not Changed", "Daemon preferences are unavailable. Refresh status and try again.")
            refreshStatus()
            return
        }
        guard let choice = sender.representedObject as? ExitChoice, let status,
              choice.previous == ExitSelection(preferences), choice.matches(status) else {
            notify("Exit Node Not Changed", "The device list changed. Select the Exit Node again.")
            refreshStatus()
            return
        }
        guard !preferences.advertisesExitNode else {
            notify("Exit Node Not Changed", "Stop advertising this Mac as an Exit Node before selecting another Exit Node.")
            return
        }
        // Avoid redundant ping + CLI roundtrip if this exact peer is already pinned.
        let sameID = choice.target.peerID != nil && preferences.exitNodeID == choice.target.peerID
        let sameIP = (preferences.exitNodeID?.isEmpty != false)
            && TailscaleNetworkHelpers.canonicalIP(preferences.exitNodeIP ?? "") == TailscaleNetworkHelpers.canonicalIP(choice.target.address)
        if (sameID || sameIP) && preferences.autoExitNode?.isEmpty != false {
            refreshStatus()
            refreshRoutingHelper(force: true)
            return
        }
        // Deliberately omit --exit-node-allow-lan-access: preserve the current preference.
        runControl(["set", "--exit-node=\(choice.target.address)"],
                   successTitle: "Exit Node Selection Saved",
                   successMessage: "Selected \(choice.target.name). Check Managed Exit Routing for the observed IPv4 and IPv6 route state.",
                   routing: .selectExitNode(choice))
    }

    @objc func selectAutomaticExit(_ sender: NSMenuItem) {
        guard let choice = sender.representedObject as? AutomaticExitChoice, choice.previous == ExitSelection(preferences) else {
            notify("Exit Node Not Changed", "The selection changed. Reopen the menu and try again.")
            refreshStatus()
            return
        }
        runControl(["set", "--exit-node=auto:any"],
                   successTitle: "Automatic Exit Node Selected",
                   successMessage: "Tailscale now picks the Exit Node. Check Managed Exit Routing for the observed route state.",
                   routing: .selectAutomaticExit(choice))
    }

    @objc func toggleLANAccess() {
        guard !managedRoutingEnabled, let previous = preferences?.exitNodeAllowLANAccess else { return }
        runControl(["set", "--exit-node-allow-lan-access=\(!previous)"],
                   successTitle: "Local LAN Access Updated",
                   successMessage: previous ? "Disabled local LAN access." : "Enabled local LAN access.")
    }

    func explainExitRecovery() {
        guard !sleeping, !terminating else { return }
        NSApp.activate(ignoringOtherApps: true)
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = "Exit Node left in place"
        let needsSetup = routingStatus == nil || routingError != nil
        let canEnable = !needsSetup && routingStatus?.enabled == false
        alert.informativeText = "Clearing the Exit Node now could disconnect this Mac. Check Managed Exit Routing and choose None again once the helper has installed the IPv4 routes."
        alert.addButton(withTitle: "Cancel")
        alert.addButton(withTitle: needsSetup ? "Routing Helper Setup…" : (canEnable ? "Enable Managed Routing" : "Routing Details…"))
        guard alert.runModal() == .alertSecondButtonReturn, !sleeping, !terminating else { return }
        if needsSetup { showRoutingHelperSetup() }
        else if canEnable { performRoutingCommand(.enable) }
        else { showRoutingDetails() }
    }

    func runControl(_ args: [String], successTitle: String, successMessage: String,
                    routing: RoutingControlMode = .ordinary,
                    confirmEndpoint: ((ServeConfig) -> Bool)? = nil) {
        guard controlToken == nil, !routingCommandInFlight, !terminating, !sleeping else { return }
        let expectedExit = ExitSelection(preferences)
        cancelEgressCheck()
        let token = CancellationToken()
        let preToken = CancellationToken()
        controlToken = token
        preflightToken = preToken
        switch routing {
        case .selectExitNode, .selectAutomaticExit: controlStatusLabel = "Checking Exit Node…"
        case .clearExitNode, .disableAfterClear: controlStatusLabel = "Clearing Exit Node…"
        case .ordinary: controlStatusLabel = "Updating settings…"
        }
        routingGeneration += 1
        updateIcon()
        let currentClient = client!
        let shouldReconcile = managedRoutingEnabled || routing != .ordinary
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let outcome = Result { () -> ControlOutcome in
                if routing == .clearExitNode || routing == .disableAfterClear {
                    let plan = try ExitClearPlan.prepare(expected: expectedExit,
                                                         readPreferences: { try currentClient.preferences(cancellation: preToken) },
                                                         prepareHelper: { try ManagedRoutingOperations.prepareSelection(cancellation: preToken) })
                    if token.isCancelled || preToken.isCancelled { throw TailscaleClientError.cancelled }
                    switch plan {
                    case .alreadyClear: return .alreadyClear
                    case .selectionChanged:
                        throw RouteHelperClientError.notPrepared("The Exit Node changed. Refresh status and try again.")
                    case .needsRecovery: return .needsRecovery
                    case .clear: break
                    }
                }
                var selectedChoice: ExitChoice?
                if case .selectExitNode(let choice) = routing { selectedChoice = choice }
                else if case .selectAutomaticExit(let automatic) = routing {
                    selectedChoice = try automatic.resolve(suggestion: currentClient.suggestExitNode(cancellation: preToken),
                                                           status: currentClient.status(cancellation: preToken),
                                                           preferences: currentClient.preferences(cancellation: preToken))
                }
                if let choice = selectedChoice {
                    try choice.prepare(
                        readStatus: { try currentClient.status(cancellation: preToken) },
                        readPreferences: { try currentClient.preferences(cancellation: preToken) },
                        prepareHelper: { try ManagedRoutingOperations.prepareSelection(cancellation: preToken) },
                        ping: { try currentClient.ping(ip: choice.target.address, timeout: 3, cancellation: preToken) })
                    if token.isCancelled || preToken.isCancelled { throw TailscaleClientError.cancelled }
                }
                // Bare `up` preserves existing non-default preferences. The timeout belongs to this runner.
                let result = currentClient.runCLI(args, timeout: 30, cancellation: token)
                var helperResponse: RouteHelperResponse?
                var helperError: String?
                if shouldReconcile && !token.isCancelled {
                    do {
                        if result.succeeded && routing == .disableAfterClear {
                            helperResponse = try ManagedRoutingOperations.disableAfterClearing(cancellation: token)
                        } else {
                            helperResponse = try RouteHelperClient().request(.reconcile, cancellation: token)
                        }
                        if let response = helperResponse, !response.ok {
                            helperError = response.error ?? "Managed route reconciliation was not accepted."
                        }
                    } catch { helperError = error.localizedDescription }
                }
                // The CLI can exit successfully after only printing an approval link.
                var endpointConfirmed: Bool?
                if let confirmEndpoint, result.succeeded {
                    endpointConfirmed = (try? currentClient.serveConfig(cancellation: token)).map(confirmEndpoint)
                }
                return .completed(result, helperResponse, helperError, endpointConfirmed: endpointConfirmed)
            }
            DispatchQueue.main.async {
                guard let self, !self.terminating else { return }
                self.controlToken = nil
                self.preflightToken = nil
                self.controlStatusLabel = nil
                self.updateIcon()
                switch outcome {
                case .failure(let error):
                    let cancelled: Bool
                    if isCancellationError(error) { cancelled = true }
                    else if case RouteHelperClientError.cancelled = error { cancelled = true }
                    else { cancelled = false }
                    if cancelled {
                        self.notify("Settings Request Cancelled", "Refreshed the current connection status.", system: false)
                    } else {
                        let title = routing == .disableAfterClear ? "Managed Routing Not Disabled" : "Exit Node Not Changed"
                        self.notify(title, error.localizedDescription)
                        if self.routingStatus == nil { self.showRoutingHelperSetup() }
                    }
                    self.refreshRoutingHelper(force: true)
                    self.refreshStatus()
                    return
                case .success(.alreadyClear):
                    if routing == .disableAfterClear { self.performRoutingCommand(.disable) }
                    else { self.refreshRoutingHelper(force: true) }
                    self.refreshStatus()
                case .success(.needsRecovery):
                    self.refreshStatus()
                    self.refreshRoutingHelper(force: true)
                    self.explainExitRecovery()
                case .success(.completed(let result, let helperResponse, let helperError, let endpointConfirmed)):
                    if (args.first == "switch" || args.first == "logout" || args.first == "login") && result.succeeded { self.resetProfileState() }
                    if ["serve", "funnel", "drive"].contains(args.first) { self.lastServeRefresh = nil; self.refreshServeConfig(force: true) }
                    if let response = helperResponse { self.applyRoutingResponse(response) }
                    else if let error = helperError { self.routingError = error }
                    self.refreshRoutingHelper(force: true)
                    self.refreshStatus { [weak self] in
                        guard let self else { return }
                        if confirmEndpoint != nil, endpointConfirmed != true, !result.cancelled,
                           let url = ServeCommandBuilder.approvalURL(in: result.stdout + "\n" + result.stderr) {
                            self.notify("Tailnet Approval Needed", "The endpoint was not started. Approve the feature for your tailnet, then start it again.")
                            // Outside this main-queue block, so refreshes continue behind the alert.
                            self.perform(#selector(self.showServeApproval(_:)), with: url as NSURL, afterDelay: 0)
                        } else if result.succeeded, endpointConfirmed == false {
                            self.notify("Endpoint Not Started", "The command finished, but tailscaled does not list this endpoint. Check that Serve or Funnel is allowed in your tailnet.")
                        } else if result.succeeded {
                            if let error = helperError {
                                let detail = routing == .clearExitNode || routing == .disableAfterClear
                                    ? "The daemon accepted the clear request, but helper recovery is unavailable or not confirmed.\n\(error)"
                                    : "The daemon accepted the setting, but managed routing is not confirmed.\n\(error)"
                                self.notify("Routing Needs Attention", detail)
                            } else { self.notify(successTitle, successMessage) }
                        }
                        else if result.cancelled { self.notify("Settings Request Cancelled", "Refreshed the current connection status.") }
                        else if self.authURL != nil {
                            self.notify("Tailscale Sign-In Required", "Choose 'Continue Sign In…' from the menu.")
                        } else if result.timedOut {
                            self.notify("Settings Request Timed Out", "Stopped waiting for a response. The daemon may still continue connecting; check the current status.")
                        } else { self.notify("Tailscale Settings Failed", result.failureMessage) }
                    }
                }
            }
        }
    }

    @objc func chooseDownloadDirectory() {
        guard receiveToken == nil else { return }
        let panel = NSOpenPanel()
        panel.title = "Choose Download Folder for Taildrop Files"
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
        notify("Download Folder Updated", url.path)
    }

    @objc func openDownloadDirectory() {
        if !NSWorkspace.shared.open(downloadDirectory) {
            showAlert("Unable to Open Folder", "Please verify the path and folder permissions via Choose Download Folder….")
        }
    }
}

@MainActor
private extension AppDelegate {
    @objc func selectFiles(_ sender: NSMenuItem) {
        guard let target = sender.representedObject as? TransferTarget else { return }
        let panel = NSOpenPanel()
        panel.title = "Choose Files to Send to \(target.name)"
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = true
        NSApp.activate(ignoringOtherApps: true)
        guard panel.runModal() == .OK, !panel.urls.isEmpty else { return }
        validateSelection(panel.urls, target: target)
    }

    func validateSelection(_ urls: [URL], target: TransferTarget) {
        guard !terminating else { return }
        guard !validatingSelection else {
            notify("Checking Files", "Already validating previously selected files. Please try again shortly.")
            return
        }
        validatingSelection = true
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let selected = FileSelectionValidator.validate(urls)
            DispatchQueue.main.async {
                guard let self, !self.terminating else { return }
                self.validatingSelection = false
                guard !selected.paths.isEmpty else {
                    self.notify("No Sendable Files", selected.excluded.prefix(8).joined(separator: "\n"))
                    return
                }
                if !selected.excluded.isEmpty {
                    self.notify("Some Items Excluded", selected.excluded.prefix(8).joined(separator: "\n"), system: false)
                }
                self.send(selected, to: target)
            }
        }
    }

    // Everything dropped on the icon is in the drawer before a menu appears, so
    // closing the menu, losing the connection or a failed transfer never loses it.
    func receiveDrop(_ pasteboard: NSPasteboard, quiet: Bool) {
        guard !terminating else { return }
        drawer.add(DrawerIntake(pasteboard)) { [weak self] batch in
            guard let self, !self.terminating else { return }
            guard !batch.ids.isEmpty else {
                self.notify("Nothing Added to the File Drawer", batch.problems.prefix(8).joined(separator: "\n"))
                return
            }
            if !batch.problems.isEmpty {
                self.notify("Some Items Were Not Added", batch.problems.prefix(8).joined(separator: "\n"))
            }
            if quiet || batch.late || self.openMenu != nil {
                self.notify("Added to the File Drawer", "The drawer now has \(self.drawer.countLabel).")
            } else if self.daemonReachable && self.running {
                self.queueDropMenu(batch)
            } else {
                self.refreshStatus { [weak self] in
                    guard let self else { return }
                    if self.daemonReachable && self.running { self.queueDropMenu(batch) }
                    else { self.notify("Kept in the File Drawer", "Tailscale is not connected. Open the File Drawer to send the files later.") }
                }
            }
        }
    }

    // Start from the run loop: a menu opened inside a main-queue block stalls refreshes.
    private func queueDropMenu(_ batch: DrawerBatch) {
        perform(#selector(showDropMenu(_:)), with: batch, afterDelay: 0, inModes: [.common])
    }

    @objc func showDropMenu(_ batch: DrawerBatch) {
        guard !terminating, openMenu == nil else { return }
        presentMenu(dropMenu(for: batch))
    }

    func dropMenu(for batch: DrawerBatch) -> NSMenu {
        let menu = NSMenu()
        menu.autoenablesItems = false
        let names = batch.ids.compactMap { drawer.item($0)?.name }
        menu.addItem(item("Send to: \(names.count == 1 ? cleanLabel(names[0]) : "\(names.count) items")"))
        menu.addItem(.separator())
        appendRecipients(ids: batch.ids, removing: batch.newIDs, to: menu)
        menu.addItem(.separator())
        let all = drawer.items.map(\.id).filter { !drawer.missing.contains($0) }
        if all.count > batch.ids.count {
            appendRoot("Send Entire Drawer (\(all.count))", submenu: drawerSendMenu(ids: all), to: menu, symbol: "tray.full")
        }
        let keep = item("Keep in File Drawer", #selector(dismissMenu), symbol: "tray.and.arrow.down")
        keep.toolTip = "Closing this menu also keeps the files."
        menu.addItem(keep)
        if !batch.newIDs.isEmpty {
            let discard = item("Don't Keep", #selector(discardDrop(_:)), symbol: "xmark")
            discard.representedObject = batch
            menu.addItem(discard)
        }
        return menu
    }

    @objc func dismissMenu() { openMenu?.cancelTracking() }

    @objc func discardDrop(_ sender: NSMenuItem) {
        guard let batch = sender.representedObject as? DrawerBatch else { return }
        drawer.remove(batch.newIDs, copies: .trash)
    }

    @objc func sendFromDrawer(_ sender: NSMenuItem) {
        guard let request = sender.representedObject as? DrawerSendRequest else { return }
        let items = request.ids.compactMap { drawer.item($0) }.filter { !drawer.missing.contains($0.id) }
        guard !items.isEmpty else {
            notify("Nothing to Send", "The files could not be found.")
            return
        }
        send(DropSelection(paths: items.map(\.path), excluded: []), to: request.target, drawerItems: items, removing: request.removing)
    }

    private func drawerChanged() {
        drawerWindow?.reload()
        updateIcon()
        updateOpenMainMenu()
    }

    @objc func openDrawer() {
        if drawerWindow == nil {
            let window = DrawerWindow(drawer: drawer)
            window.makeSendMenu = { [weak self] in self?.drawerSendMenu(ids: $0) ?? NSMenu() }
            window.onDrop = { [weak self] in self?.receiveWindowDrop($0) }
            window.onBlocked = { [weak self] in self?.explainDrawerInUse() }
            drawerWindow = window
        }
        drawerWindow?.show(near: statusItem?.button)
    }

    // Dropping into the open window only collects files.
    private func receiveWindowDrop(_ pasteboard: NSPasteboard) {
        drawer.add(DrawerIntake(pasteboard)) { [weak self] batch in
            if !batch.problems.isEmpty {
                self?.notify("Some Items Were Not Added", batch.problems.prefix(8).joined(separator: "\n"))
            }
        }
    }

    @objc func clearDrawer() {
        if !drawer.remove(Set(drawer.items.map(\.id)), copies: .trash) { explainDrawerInUse() }
    }

    private func explainDrawerInUse() {
        notify("Some Files Are Being Sent", "They stay in the File Drawer until the transfer ends.")
    }

    func send(_ selection: DropSelection, to target: TransferTarget, drawerItems: [DrawerItem] = [], removing: Set<UUID> = []) {
        guard !terminating, !sleeping, running, daemonReachable else {
            notify("Taildrop Unavailable", "Tailscale is not connected.")
            return
        }
        guard status?.containsRecipient(target) == true else {
            notify("Taildrop Unavailable", "The recipient changed or is no longer available. Select the device again.")
            return
        }
        guard sends.count < 3 else {
            notify("Transfer Queue Full", "3 transfers are already in progress. Please try again after one completes.")
            return
        }
        let id = UUID()
        let token = CancellationToken()
        sends[id] = (target.name, token)
        drawer.beginUse(drawerItems.map(\.id))
        updateIcon()
        let count = selection.paths.count
        let fileLabel = "\(count) \(count == 1 ? "file" : "files")"
        let excludedCount = selection.excluded.count
        let excludedNote = excludedCount == 0
            ? ""
            : " Excluded \(excludedCount) \(excludedCount == 1 ? "item" : "items")."
        notify("Taildrop Send Started", "Sending \(fileLabel) to \(target.name)." + excludedNote)
        let currentClient = client!
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            // A file picker can stay open across a profile or peer change.
            // Check the current account, node identity and address before sending.
            let workspace = FileManager.default.temporaryDirectory.appendingPathComponent("trayscale-send-\(id.uuidString)", isDirectory: true)
            defer { try? FileManager.default.removeItem(at: workspace) }
            var paths = selection.paths
            do {
                if !drawerItems.isEmpty {
                    paths = try FileDrawer.pathsForSending(drawerItems, workspace: workspace) {
                        ProcessExecutor.shared.run(executable: $0, arguments: $1, timeout: nil, cancellation: token)
                    }
                }
                // Compressing a folder can take a while, so check the recipient last.
                let live = try currentClient.status(cancellation: token)
                guard live.containsRecipient(target) else {
                    throw TailscaleClientError.invalidResponse("Recipient changed. Select the device again.")
                }
            } catch {
                DispatchQueue.main.async {
                    guard let self, !self.terminating else { return }
                    self.sends.removeValue(forKey: id)
                    self.drawer.endUse(drawerItems.map(\.id))
                    self.updateIcon()
                    self.notify(token.isCancelled ? "Taildrop Send Cancelled" : "Taildrop Send Failed", error.localizedDescription)
                }
                return
            }
            let args = ["file", "cp", "--"] + paths + [target.cliDestination]
            let result = currentClient.runCLI(args, timeout: nil, cancellation: token)
            DispatchQueue.main.async {
                guard let self, !self.terminating else { return }
                self.sends.removeValue(forKey: id)
                self.drawer.endUse(drawerItems.map(\.id))
                if result.succeeded { self.drawer.remove(removing, copies: .delete) }
                self.updateIcon()
                if result.succeeded {
                    self.notify("Taildrop Send Complete", "Sent \(fileLabel) to \(target.name).")
                } else if result.cancelled {
                    self.notify("Taildrop Send Cancelled", "Cancelled transfer to \(target.name). Files already delivered may remain on the destination device.")
                } else {
                    self.notify("Taildrop Send Failed", result.failureMessage + "\nSome files in a multi-file transfer may have already been sent.")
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
            notify("Taildrop Auto-Receive Enabled", "Download folder: \(downloadDirectory.path)")
        } else {
            stopInboxWait()
            notify("Taildrop Auto-Receive Disabled",
                   receiveToken == nil
                    ? "New automatic receives are disabled."
                    : "New automatic receives are disabled. The current receive will finish.")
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
            let started = ProcessInfo.processInfo.systemUptime
            let result = Result { try currentClient.waitingFiles(waitSeconds: 25, cancellation: token) }
            let elapsed = ProcessInfo.processInfo.systemUptime - started
            DispatchQueue.main.async {
                guard let self, !self.terminating,
                      self.inboxGeneration == generation, self.inboxToken === token else { return }
                self.inboxToken = nil
                switch result {
                case .success(let files):
                    self.consecutiveInboxTimeouts = 0
                    if files.isEmpty {
                        self.lastInboxError = nil
                        // An older daemon may ignore waitsec and immediately
                        // return an empty list. Never spin up curl in a tight loop.
                        if elapsed < 1 {
                            self.retryInboxLater()
                            return
                        }
                        self.inboxRetrySeconds = 2
                        self.ensureInboxWait()
                    } else {
                        // A readable inbox does not mean its files can be written locally.
                        // Keep receive errors/backoff until a receive actually succeeds.
                        self.startReceive(manual: false)
                    }
                case .failure(let error):
                    if isCancellationError(error) { return }
                    if isTimeoutError(error) {
                        self.consecutiveInboxTimeouts += 1
                        if self.consecutiveInboxTimeouts < 3 {
                            // Transient long-poll timeout during sleep/wake or daemon rebind:
                            // retry quietly without raising a false-alarm notification.
                            self.retryInboxLater()
                            return
                        }
                        // Normalize timeout phrasing so repeated timeouts
                        // deduplicate cleanly and never spam system banners.
                        let friendly = "Timed out waiting for Taildrop inbox updates. Trayscale will keep retrying automatically."
                        if self.lastInboxError != friendly {
                            self.notify("Taildrop Inbox Check Delayed", friendly, system: false)
                        }
                        self.lastInboxError = friendly
                        self.retryInboxLater()
                        return
                    }
                    self.consecutiveInboxTimeouts = 0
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
            ? "Taildrop receive access denied. Check that your user is an operator for this tailscaled daemon.\n\(message)"
            : message
        if manual || lastInboxError != text { notify("Taildrop Inbox Check Failed", text) }
        lastInboxError = text
    }

    @objc func receiveNow() {
        guard daemonReachable, running else { return }
        if receiveToken != nil {
            manualReceivePending = true
            notify("Inbox Check Queued", "Will check the inbox once the current receive finishes.", system: false)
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
                if manual {
                    let waiting = try currentClient.waitingFiles(waitSeconds: 0, cancellation: token)
                    if waiting.isEmpty { return ReceiveOutcome(empty: true, result: nil, summary: nil) }
                }
                try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: true)
                guard FileManager.default.isWritableFile(atPath: destination.path) else {
                    throw NSError(domain: "Trayscale", code: 1,
                                  userInfo: [NSLocalizedDescriptionKey: "Cannot write to download folder: \(destination.path). Check folder permissions."])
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
                        self.notify("Taildrop Receive Cancelled", "Stopped waiting for incoming files.")
                    } else {
                        self.reportInboxError(error.localizedDescription, manual: manual)
                        retryAfterError = true
                    }
                case .success(let receipt):
                    if receipt.empty {
                        self.lastInboxError = nil
                        if manual { self.notify("Taildrop Inbox", "No waiting files.") }
                    } else if let result = receipt.result {
                        if result.cancelled {
                            self.notify("Taildrop Receive Cancelled", "Receive was cancelled. Check the download folder for any partial files.")
                            retryAfterError = true
                        } else if !result.succeeded {
                            let detail = ReceiveSummary.parse(result.stderr).map {
                                "Saved \($0.moved) of \($0.total) files. Check the download folder and remaining inbox files."
                            } ?? result.failureMessage + "\nSome files may have already been saved. Please check the download folder."
                            self.reportInboxError(detail, manual: manual)
                            retryAfterError = true
                        } else if let summary = receipt.summary {
                            self.lastInboxError = nil
                            self.inboxRetrySeconds = 2
                            if summary.moved > 0 {
                                let receivedLabel = "\(summary.moved) \(summary.moved == 1 ? "file" : "files")"
                                self.notify("Taildrop Files Received", "Received \(receivedLabel).\n\(destination.path)")
                            } else if manual { self.notify("Taildrop Inbox", "No new files received.") }
                        } else {
                            // Do not infer a file count from arbitrary CLI output or from exit status alone.
                            self.notify("Taildrop Receive Finished", "The receive command succeeded, but the file count could not be verified. Please check the download folder.")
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
        notify("Auto-Receive Stopped", "Cancelling the current receive. Re-enable auto-receive or check the inbox manually to receive again.", system: false)
    }
}

private enum FileSelectionValidator {
    static func validate(_ urls: [URL]) -> DropSelection {
        var paths: [String] = []
        var excluded: [String] = []
        var seen = Set<String>()
        for original in urls {
            guard original.isFileURL else {
                excluded.append("Not a local file")
                continue
            }
            let url = original.standardizedFileURL
            let name = url.lastPathComponent.components(separatedBy: .newlines).joined(separator: " ")
            do {
                let values = try url.resourceValues(forKeys: [.isRegularFileKey, .isDirectoryKey, .isSymbolicLinkKey])
                if values.isDirectory == true { excluded.append("\(name): Compress folders to a ZIP archive before sending."); continue }
                if values.isSymbolicLink == true { excluded.append("\(name): Select the actual file instead of a symbolic link."); continue }
                guard values.isRegularFile == true, FileManager.default.isReadableFile(atPath: url.path) else {
                    excluded.append("\(name): Not a readable regular file.")
                    continue
                }
                if seen.insert(url.path).inserted { paths.append(url.path) }
            } catch { excluded.append("\(name): Unable to access file metadata.") }
        }
        return DropSelection(paths: paths, excluded: excluded)
    }
}

extension AppDelegate {
    func menuNeedsUpdate(_ menu: NSMenu) {
        if menu === mainMenu { populateMainMenu(menu) }
        else if let device = menu as? DeviceMenu { populateDeviceMenu(device) }
    }

    func menu(_ menu: NSMenu, willHighlight item: NSMenuItem?) {
        guard menu === mainMenu, item == nil, openMenuNeedsUpdate else { return }
        DispatchQueue.main.async { [weak self] in self?.updateOpenMainMenu() }
    }

    func menuDidClose(_ menu: NSMenu) {
        if openMenu === menu { openMenu = nil }
        if menu === mainMenu { openMenuNeedsUpdate = false }
        updateIcon()
    }
}

#if TRAYSCALE_MENU_TESTS
extension AppDelegate {
    // Exercise the real menu without registering a status item, launching
    // background services or requesting notification permission.
    func fixtureMenu(status: TailscaleStatus?, preferences: DaemonPreferences?,
                     routing: RouteHelperStatus, refreshing: Bool = false,
                     preventSleep: Bool = false, sleepToggleInFlight: Bool = false,
                     serveConfig: ServeConfig? = nil, serveError: String? = nil,
                     driveShares: [DriveShare]? = nil, remoteDrives: RemoteDriveListing? = nil,
                     remoteDriveError: String? = nil, driveMounts: [DriveMount] = [], sleepTimerEnd: Date? = nil) -> NSMenu {
        self.status = status
        self.preferences = preferences
        self.routingStatus = routing
        self.preventSleepEnabled = preventSleep
        self.sleepToggleInFlight = sleepToggleInFlight
        self.serveConfig = serveConfig
        self.serveError = serveError
        self.driveShares = driveShares
        self.remoteDrives = remoteDrives
        self.remoteDriveError = remoteDriveError
        self.driveMounts = driveMounts
        self.sleepTimerEnd = sleepTimerEnd
        daemonReachable = status != nil
        running = status?.backendState == "Running"
        if refreshing { _ = statusRefresh.begin() }
        mainMenu.autoenablesItems = false
        menuNeedsUpdate(mainMenu)
        return mainMenu
    }

    func fixtureUseDrawer(_ replacement: FileDrawer) { drawer = replacement }
    func fixtureDropMenu(_ batch: DrawerBatch) -> NSMenu { dropMenu(for: batch) }
    static func fixtureDrawerSend(_ item: NSMenuItem?) -> (ids: [UUID], removing: Set<UUID>)? {
        (item?.representedObject as? DrawerSendRequest).map { ($0.ids, $0.removing) }
    }

    static func fixtureCopyValue(_ item: NSMenuItem?) -> String? {
        guard item?.action == #selector(copyMenuValue(_:)) else { return nil }
        return (item?.representedObject as? CopyPayload)?.value
    }

    // Deliver new state to a menu that is already on screen.
    func fixtureLateUpdate(status: TailscaleStatus?, highlighted: Bool) {
        openMenu = mainMenu
        defer { openMenu = nil }
        self.status = status
        daemonReachable = status != nil
        running = status?.backendState == "Running"
        updateOpenMainMenu(highlighted: highlighted)
    }

    func fixtureLateDrives(_ listing: RemoteDriveListing) {
        openMenu = mainMenu
        defer { openMenu = nil }
        remoteDrives = listing
        updateOpenDriveMenu()
    }

    static func fixtureMenuBarIcon(preventSleep: Bool) -> NSImage {
        TrayscaleIcons.menuBarIcon(state: .connected, preventSleep: preventSleep)
    }

    func fixtureEgressCheck() -> CancellationToken {
        let token = CancellationToken()
        egressToken = token
        return token
    }
}
#else
@main
@MainActor
struct TrayscaleMain {
    static func main() {
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)
        let delegate = AppDelegate()
        app.delegate = delegate
        withExtendedLifetime(delegate) { app.run() }
    }
}
#endif
