import Cocoa

@main
@MainActor
struct MenuTests {
    static var failures = 0

    static func expect(_ value: Bool, _ description: String) {
        print("\(value ? "PASS" : "FAIL"): \(description)")
        if !value { failures += 1 }
    }

    static func main() throws {
        _ = NSApplication.shared
        let decoder = JSONDecoder()
        let status = try decoder.decode(TailscaleStatus.self, from: Data(#"""
        {"BackendState":"Running","Self":{"HostName":"local","UserID":1,"TailscaleIPs":["100.64.0.1"]},
         "Peer":{
           "a":{"HostName":"alpha","UserID":1,"Online":false,"TailscaleIPs":["100.64.0.2"]},
           "b":{"HostName":"beta","UserID":1,"Online":true,"TailscaleIPs":["fd7a:115c:a1e0::2"],"ExitNodeOption":true},
           "c":{"HostName":"other","UserID":2,"Online":true,"TailscaleIPs":["100.64.0.3"]},
           "d":{"HostName":"missing","UserID":1,"Online":true,"ExitNodeOption":true}
         }}
        """#.utf8))
        let prefs = try decoder.decode(DaemonPreferences.self, from: Data(#"{"WantRunning":true}"#.utf8))
        let ready = RouteHelperStatus(enabled: true, phase: "ready")
        let app = AppDelegate()
        let menu = app.fixtureMenu(status: status, preferences: prefs, routing: ready, refreshing: true)
        func submenu(_ prefix: String) -> NSMenu? {
            menu.items.first { $0.title.hasPrefix(prefix) }?.submenu
        }
        expect(menu.item(withTitle: "Disconnect Tailscale")?.isEnabled == true, "connected menu enables disconnect")
        expect(menu.item(withTitle: "Refresh Status")?.isEnabled == true, "opening the menu leaves manual refresh available")
        expect(menu.item(withTitle: "Refresh Status")?.keyEquivalent == "r" &&
               menu.item(withTitle: "Refresh Status")?.image != nil, "refresh has a keyboard shortcut and a native symbol")
        let send = submenu("Send Files via Taildrop")
        expect(send?.items.count == 3 && send?.items.first?.title.contains("beta") == true,
               "Taildrop lists own devices only and puts online peers first")
        expect(send?.items.first { $0.title.contains("missing") }?.isEnabled == false,
               "addressless peers are disabled in the send menu")
        let devices = submenu("Network Devices")
        let other = devices?.items.first { $0.title.contains("other") }?.submenu
        // NSMenu.update() only validates auto-enabled items. Opening a
        // dynamic menu asks its attached delegate to populate it.
        if let other { other.delegate?.menuNeedsUpdate?(other) }
        expect(other?.item(withTitle: "Ping other") != nil && other?.item(withTitle: "Send Files via Taildrop…") == nil,
               "other users' devices cannot receive via the device submenu")
        let beta = devices?.items.first { $0.title.contains("beta") }?.submenu
        if let beta {
            beta.delegate?.menuNeedsUpdate?(beta)
            beta.delegate?.menuNeedsUpdate?(beta)
        }
        expect(beta?.items.filter { $0.title == "Send Files via Taildrop…" }.count == 1,
               "on-demand device menu refresh preserves a single send action")
        let url = beta?.item(withTitle: "Open SSH in Terminal…")?.representedObject as? URL
        expect(url?.absoluteString == "ssh://[fd7a:115c:a1e0::2]", "SSH menu preserves IPv6 URL")
        let exits = submenu("Exit Node")
        expect(exits?.item(withTitle: "beta")?.isEnabled == true &&
               exits?.item(withTitle: "missing")?.isEnabled == false,
               "exit selection requires a valid peer address")
        expect(exits?.item(withTitle: "None")?.isEnabled == false && exits?.item(withTitle: "None")?.state == .on,
               "an empty exit selection cannot be cleared again")
        _ = app.fixtureMenu(status: status, preferences: prefs, routing: RouteHelperStatus())
        expect(submenu("Exit Node")?.item(withTitle: "beta")?.isEnabled == false,
               "a disabled helper cannot prepare an exit selection")
        let selected = try decoder.decode(DaemonPreferences.self, from: Data(#"{"ExitNodeID":"node-a"}"#.utf8))
        _ = app.fixtureMenu(status: status, preferences: selected, routing: RouteHelperStatus())
        let clear = submenu("Exit Node")?.item(withTitle: "None")
        expect(clear?.isEnabled == true && (clear?.representedObject as? ExitSelection) == ExitSelection(selected),
               "the clear action remembers the selection shown when opening the menu")
        let stale = RouteHelperStatus(enabled: true, phase: "ready", updatedAt: Date().timeIntervalSince1970 - 60)
        _ = app.fixtureMenu(status: status, preferences: selected, routing: stale)
        expect(submenu("Exit Node")?.item(withTitle: "beta")?.isEnabled == false &&
               submenu("Exit Node")?.item(withTitle: "None")?.isEnabled == true,
               "stale helper status prevents selection and keeps recovery available")
        let otherExit = try decoder.decode(DaemonPreferences.self, from: Data(#"{"ExitNodeID":"node-b"}"#.utf8))
        guard let saved = ExitSelection(selected) else { fatalError("Expected an Exit Node fixture") }
        let active = RouteHelperStatus(enabled: true, phase: "partial", ipv4Active: true)
        func plan(_ live: DaemonPreferences, _ helper: RouteHelperStatus? = nil,
                  after: DaemonPreferences? = nil) throws -> ExitClearPlan {
            var current = live
            return try ExitClearPlan.prepare(expected: saved,
                readPreferences: { current },
                prepareHelper: {
                    current = after ?? current
                    guard let helper else { throw RouteHelperClientError.timedOut }
                    return helper
                })
        }
        expect(try plan(prefs) == .alreadyClear, "no CLI clear is needed when another client cleared the exit")
        expect(try plan(selected, active) == .clear, "an active IPv4 route allows managed recovery")
        expect(try plan(selected, ready) == .needsRecovery, "a ready helper has not yet observed the chosen peer")
        expect(try plan(selected, RouteHelperStatus()) == .needsRecovery, "disabled routing blocks an unsafe clear")
        expect(try plan(selected) == .needsRecovery, "a helper timeout never silently clears the exit")
        expect(try plan(otherExit, active) == .selectionChanged, "a replacement exit cannot be cleared from a stale menu")
        expect(try plan(selected, active, after: otherExit) == .selectionChanged,
               "an exit changed during helper preflight is preserved")
        expect(try plan(selected, active, after: prefs) == .alreadyClear, "a clear during preflight is not repeated")
        for phase in ["conflict", "preparing", "waiting", "error", "restoring"] {
            let busy = RouteHelperStatus(enabled: true, phase: phase, ipv4Active: true)
            expect(try plan(selected, busy) == .needsRecovery, "helper phase \(phase) cannot authorize a clear")
        }
        let dual = RouteHelperStatus(enabled: true, phase: "active", ipv4Active: true, ipv6Active: true)
        expect(try plan(selected, dual) == .clear, "a prepared dual-stack session can be cleared")
        var expired = dual
        expired.updatedAt -= 10
        expect(try plan(selected, expired) == .needsRecovery, "recheck freshness after the final preferences query")
        let failure = EgressCheckResult(ipv4: "192.0.2.10", ipv6: nil, ipv4Error: nil, ipv6Error: "timed out")
        expect(failure.routingAdvice(dual)?.contains("public IPv6 check failed") == true,
               "separate a failed IPv6 probe from successful route installation")
        expect(failure.routingAdvice(active) == nil && failure.routingAdvice(nil) == nil,
               "an unmanaged IPv6 path does not trigger advice about an installed route")
        _ = app.fixtureMenu(status: status, preferences: selected, routing: dual)
        let switchingPath = app.fixtureEgressCheck()
        _ = app.fixtureMenu(status: status, preferences: selected, routing: active)
        expect(switchingPath.isCancelled, "a change in route coverage cancels the previous egress check")
        let check = app.fixtureEgressCheck()
        _ = app.fixtureMenu(status: status, preferences: selected, routing: active)
        expect(!check.isCancelled && submenu("Exit Node")?.item(withTitle: "Checking Egress IP…")?.isEnabled == false,
               "an unchanged Exit Node keeps its running check")
        _ = app.fixtureMenu(status: status, preferences: otherExit, routing: dual)
        expect(check.isCancelled && submenu("Exit Node")?.item(withTitle: "Verify Egress IP…")?.isEnabled == true,
               "a peer switch cancels stale public IP results")
        let advertising = try decoder.decode(DaemonPreferences.self, from: Data(#"{"AdvertiseRoutes":["0.0.0.0/0"]}"#.utf8))
        _ = app.fixtureMenu(status: status, preferences: advertising, routing: ready)
        expect(submenu("Exit Node")?.item(withTitle: "beta")?.isEnabled == false,
               "advertising and selecting an exit remain mutually exclusive")
        _ = app.fixtureMenu(status: nil, preferences: nil, routing: RouteHelperStatus())
        expect(submenu("Network Devices") == nil && submenu("Exit Node") == nil &&
               submenu("Managed Exit Routing") != nil, "daemon loss removes stale devices but preserves helper access")
        expect(menu.item(withTitle: "Connect Tailscale")?.isEnabled == false &&
               menu.item(withTitle: "Check Inbox Now")?.isEnabled == false,
               "daemon loss disables connection and inbox actions")
        expect(menu.items.filter { $0.title == "Quit Trayscale" }.count == 1, "rebuilding the menu never duplicates actions")
        if failures > 0 { exit(1) }
        print("All menu checks passed.")
    }
}
