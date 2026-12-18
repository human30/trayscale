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
