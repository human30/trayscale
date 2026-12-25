import Cocoa

@main
@MainActor
struct MenuTests {
    static var failures = 0

    static func expect(_ value: Bool, _ description: String) {
        print("\(value ? "PASS" : "FAIL"): \(description)")
        if !value { failures += 1 }
    }

    static func testExitChoice() throws {
        let decoder = JSONDecoder()
        func fixture(id: String = "target", local: String = "self", ip: String = "100.64.0.2",
                     state: String = "Running", online: Bool = true, offers: Bool = true,
                     routes: [String] = ["0.0.0.0/0"], duplicate: Bool = false) throws -> TailscaleStatus {
            let target: [String: Any] = ["ID": id, "Online": online, "TailscaleIPs": [ip],
                                         "ExitNodeOption": offers, "AllowedIPs": routes, "HostName": "exit"]
            var peers = ["a": target]
            if duplicate { peers["b"] = ["ID": "different", "TailscaleIPs": [ip]] }
            let data = try JSONSerialization.data(withJSONObject: ["BackendState": state, "Self": ["ID": local], "Peer": peers])
            return try decoder.decode(TailscaleStatus.self, from: data)
        }
        let initial = try fixture()
        let empty = try decoder.decode(DaemonPreferences.self, from: Data(#"{"WantRunning":true}"#.utf8))
        let selected = try decoder.decode(DaemonPreferences.self, from: Data(#"{"WantRunning":true,"ExitNodeID":"old"}"#.utf8))
        let advertising = try decoder.decode(DaemonPreferences.self, from: Data(#"{"WantRunning":true,"AdvertiseRoutes":["0.0.0.0/0"]}"#.utf8))
        let ready = RouteHelperStatus(enabled: true, phase: "ready")
        let partial = RouteHelperStatus(enabled: true, phase: "partial", ipv4Active: true)
        let pong = try decoder.decode(PingResult.self, from: Data(#"{"IP":"100.64.0.2","LatencySeconds":0.04}"#.utf8))
        func allowed(_ before: TailscaleStatus, after: TailscaleStatus? = nil, prefs: DaemonPreferences? = nil,
                     switching: Bool = false, helper: RouteHelperStatus? = nil, reply: PingResult? = nil) -> Bool {
            guard let peer = initial.peer?["a"],
                  let choice = ExitChoice(peer: peer, localID: "self", preferences: switching ? selected : empty) else { return false }
            var status = before
            do {
                try choice.prepare(readStatus: { status }, readPreferences: { prefs ?? empty },
                                   prepareHelper: { helper ?? ready }, ping: { status = after ?? before; return reply ?? pong })
                return true
            } catch { return false }
        }
        expect(allowed(initial), "a responsive IPv4 exit can be selected")
        expect(allowed(initial, prefs: selected, switching: true, helper: partial),
               "a managed IPv4 connection can switch exits")
        let changes = try [("offline", fixture(online: false)), ("missing ID", fixture(id: "")),
                           ("new owner", fixture(id: "new")), ("account", fixture(local: "other")),
                           ("IP", fixture(ip: "100.64.0.3")), ("stopped", fixture(state: "Stopped")),
                           ("withdrawn", fixture(offers: false)), ("IPv6 only", fixture(routes: ["::/0"])),
                           ("duplicate IP", fixture(duplicate: true))]
        for (label, stale) in changes {
            expect(!allowed(stale) && !allowed(initial, after: stale),
                   "reject \(label) before and after the Exit Node ping")
        }
        expect(!allowed(initial, prefs: advertising) && !allowed(initial, prefs: selected)
               && !allowed(initial, switching: true, helper: partial), "late preference changes preserve the current selection")
        let stale = RouteHelperStatus(enabled: true, phase: "ready", updatedAt: Date().timeIntervalSince1970 - 10)
        expect(!allowed(initial, helper: stale) && !allowed(initial, helper: partial)
               && !allowed(initial, prefs: selected, switching: true), "helper evidence must still match the selection")
        for json in [#"{"Err":"timeout"}"#, #"{"IP":"100.64.0.2","Err":"offline","LatencySeconds":0}"#,
                     #"{"IP":"100.64.0.3","LatencySeconds":0.1}"#, #"{"IP":"100.64.0.2"}"#,
                     #"{"IP":"100.64.0.2","LatencySeconds":0.01,"IsLocalIP":true}"#,
                     #"{"IP":"100.64.0.2","LatencySeconds":-0.01}"#] {
            let reply = try decoder.decode(PingResult.self, from: Data(json.utf8))
            expect(!allowed(initial, reply: reply), "no selection without a successful matching non-local ping")
        }

        // Verify fail-fast order: status -> prefs -> ping -> helper -> status -> prefs.
        // Helper reconciliation must run AFTER ping so a 3s ping cannot expire or stale route readiness.
        var trace: [String] = []
        guard let peer = initial.peer?["a"],
              let choice = ExitChoice(peer: peer, localID: "self", preferences: empty) else {
            fatalError("Expected initial exit choice fixture")
        }
        try choice.prepare(
            readStatus: { trace.append("status"); return initial },
            readPreferences: { trace.append("prefs"); return empty },
            prepareHelper: { trace.append("helper"); return ready },
            ping: { trace.append("ping"); return pong }
        )
        expect(trace == ["status", "prefs", "ping", "helper", "status", "prefs"],
               "ExitChoice.prepare checks identity and pings before requesting fresh helper confirmation")

        // Fail fast before ping/helper when peer is already offline, and skip helper on native ping timeout.
        var skippedCalls = [String]()
        let offlineStatus = try fixture(online: false)
        do {
            try choice.prepare(
                readStatus: { offlineStatus },
                readPreferences: { skippedCalls.append("prefs"); return empty },
                prepareHelper: { skippedCalls.append("helper"); return ready },
                ping: { skippedCalls.append("ping"); return pong }
            )
            expect(false, "offline peer must fail fast")
        } catch {
            expect(skippedCalls.isEmpty, "offline peer fails fast without pinging or reconciling helper")
        }

        var helperCalledAfterTimeout = false
        do {
            try choice.prepare(
                readStatus: { initial },
                readPreferences: { empty },
                prepareHelper: { helperCalledAfterTimeout = true; return ready },
                ping: { throw TailscaleClientError.timedOut }
            )
            expect(false, "native ping timeout must abort selection")
        } catch RouteHelperClientError.notPrepared(let message) {
            expect(!helperCalledAfterTimeout && message.contains("did not respond"),
                   "native ping timeout reports unresponsive peer without calling helper")
        }

        // Canonical IPv6 ping reply matching and self-IP rejection.
        let v6Status = try fixture(ip: "fd7a:115c:a1e0::2")
        let v6Pong = try decoder.decode(PingResult.self, from: Data(#"{"IP":"fd7a:115c:a1e0:0000::0002","LatencySeconds":0.02}"#.utf8))
        guard let v6Peer = v6Status.peer?["a"],
              let v6Choice = ExitChoice(peer: v6Peer, localID: "self", preferences: empty) else {
            fatalError("Expected IPv6 exit choice fixture")
        }
        try v6Choice.prepare(readStatus: { v6Status }, readPreferences: { empty },
                             prepareHelper: { ready }, ping: { v6Pong })
        expect(true, "canonical IPv6 ping reply matches compressed peer address")

        let selfCollisionJSON = #"{"BackendState":"Running","Self":{"ID":"self","TailscaleIPs":["100.64.0.2"]},"Peer":{"a":{"ID":"target","Online":true,"TailscaleIPs":["100.64.0.2"],"ExitNodeOption":true,"AllowedIPs":["0.0.0.0/0"],"HostName":"exit"}}}"#
        let selfCollision = try decoder.decode(TailscaleStatus.self, from: Data(selfCollisionJSON.utf8))
        expect(!choice.matches(selfCollision), "reject peer whose IP collides with Self TailscaleIPs")
    }

    final class PromiseSource: NSObject, NSFilePromiseProviderDelegate {
        func filePromiseProvider(_ provider: NSFilePromiseProvider, fileNameForType type: String) -> String { "promised.txt" }
        func filePromiseProvider(_ provider: NSFilePromiseProvider, writePromiseTo url: URL, completionHandler: @escaping (Error?) -> Void) {
            do { try Data("promised".utf8).write(to: url); completionHandler(nil) } catch { completionHandler(error) }
        }
    }

    static func testDrawer(app: AppDelegate, status: TailscaleStatus, preferences: DaemonPreferences, routing: RouteHelperStatus) throws {
        let files = FileManager.default
        // Temporary locations are copied, so originals must live elsewhere.
        let root = URL(fileURLWithPath: files.currentDirectoryPath).appendingPathComponent(".drawer-test-\(UUID().uuidString)")
        try files.createDirectory(at: root.appendingPathComponent("folder"), withIntermediateDirectories: true)
        defer { try? files.removeItem(at: root) }
        let original = root.appendingPathComponent("original.txt")
        try Data("original".utf8).write(to: original)
        try Data("inside".utf8).write(to: root.appendingPathComponent("folder/inside.txt"))
        let store = root.appendingPathComponent("store")
        let drawer = FileDrawer(directory: store)
        func wait(_ seconds: TimeInterval = 5, until done: () -> Bool) {
            let deadline = Date().addingTimeInterval(seconds)
            while !done(), Date() < deadline { RunLoop.main.run(until: Date().addingTimeInterval(0.01)) }
        }
        func drop(_ fill: (NSPasteboard) -> Void) -> DrawerBatch? {
            let pasteboard = NSPasteboard(name: NSPasteboard.Name("trayscale-test-\(UUID().uuidString)"))
            defer { pasteboard.releaseGlobally() }
            pasteboard.clearContents()
            fill(pasteboard)
            var result: DrawerBatch?
            drawer.add(DrawerIntake(pasteboard)) { result = $0 }
            wait { result != nil }
            return result
        }
        func leaves(_ url: URL) -> Bool { files.fileExists(atPath: url.path) }

        let first = drop { $0.writeObjects([original as NSURL, root.appendingPathComponent("folder") as NSURL]) }
        expect(first?.newIDs.count == 2 && drawer.items.map(\.isCopy) == [false, false] && drawer.items.map(\.isDirectory) == [false, true] &&
               drawer.countLabel == "2 items", "saved files and folders are remembered without copying")
        let again = drop { $0.writeObjects([original as NSURL]) }
        expect(again?.ids.count == 1 && again?.newIDs.isEmpty == true && drawer.items.count == 2, "dropping the same file again does not duplicate it")

        let temporary = files.temporaryDirectory.appendingPathComponent("trayscale-drawer-\(UUID().uuidString).txt")
        try Data("temporary".utf8).write(to: temporary)
        let copied = drop { $0.writeObjects([temporary as NSURL]) }
        try files.removeItem(at: temporary)
        let copy = copied?.ids.first.flatMap(drawer.item)
        expect(copy?.isCopy == true && (try? String(contentsOf: copy!.url, encoding: .utf8)) == "temporary", "a file in a temporary folder is kept as a copy")
        let image = NSImage(size: NSSize(width: 4, height: 4), flipped: false) { NSColor.red.setFill(); $0.fill(); return true }
        let picture = drop { $0.writeObjects([image]) }.flatMap { $0.ids.first }.flatMap(drawer.item)
        expect(picture?.isCopy == true && picture?.name.hasSuffix(".png") == true && NSImage(contentsOf: picture!.url) != nil, "image data is saved as a PNG")
        let link = drop { $0.writeObjects([URL(string: "https://example.com/a.png")! as NSURL]) }
        expect(link?.ids.isEmpty == true && link?.problems.isEmpty == false, "a web address is refused with a reason and is not downloaded")

        // macOS delivers promised files only during a real drag, so check recognition here.
        let source = PromiseSource()
        let promiseBoard = NSPasteboard(name: NSPasteboard.Name("trayscale-test-\(UUID().uuidString)"))
        promiseBoard.clearContents()
        promiseBoard.writeObjects([NSFilePromiseProvider(fileType: "public.plain-text", delegate: source)])
        let promise = DrawerIntake(promiseBoard)
        promiseBoard.releaseGlobally()
        expect(promise.promises.count == 1 && promise.files.isEmpty && promise.problems.isEmpty, "a promised file is recognized")

        // Restart
        let count = drawer.items.count
        let reopened = FileDrawer(directory: store)
        reopened.load()
        expect(reopened.items == drawer.items && count == 4, "the drawer survives a restart")
        let moved = root.appendingPathComponent("renamed.txt")
        try files.moveItem(at: original, to: moved)
        reopened.refresh()
        wait { reopened.items.contains { $0.name == "renamed.txt" } }
        expect(reopened.items.contains { $0.name == "renamed.txt" } && reopened.missing.isEmpty, "a renamed original is still found")
        try files.moveItem(at: moved, to: original)
        try files.removeItem(at: store.appendingPathComponent("drawer.json"))
        let recovered = FileDrawer(directory: store)
        recovered.load()
        expect(recovered.items.count == drawer.items.filter(\.isCopy).count, "copies are recovered if the list is lost")
        try Data("not json".utf8).write(to: store.appendingPathComponent("drawer.json"))
        let damaged = FileDrawer(directory: store)
        damaged.load()
        let stored = try files.contentsOfDirectory(atPath: store.path)
        expect(damaged.items.count == drawer.items.filter(\.isCopy).count &&
               stored.contains { $0.hasPrefix("drawer.unreadable") }, "a damaged list is set aside, not overwritten")

        // Simulate a restored drawer whose index still points to the previous location.
        let restoredStore = root.appendingPathComponent("restored")
        let copies = restoredStore.appendingPathComponent("Copies")
        let id = UUID()
        let slot = copies.appendingPathComponent(id.uuidString)
        let restoredFile = slot.appendingPathComponent("copy.txt")
        try files.createDirectory(at: slot, withIntermediateDirectories: true)
        try Data("restored".utf8).write(to: restoredFile)
        let stray = copies.appendingPathComponent(UUID().uuidString)
        try Data("unrelated".utf8).write(to: stray)
        let previous = root.appendingPathComponent("previous").appendingPathComponent(id.uuidString)
        try files.createDirectory(at: previous, withIntermediateDirectories: true)
        let previousFile = previous.appendingPathComponent("copy.txt")
        try Data("previous".utf8).write(to: previousFile)
        let linkedSlot = copies.appendingPathComponent(UUID().uuidString)
        try files.createSymbolicLink(at: linkedSlot, withDestinationURL: previous)
        let stale = DrawerItem(id: id, path: previousFile.path, bookmark: nil, isCopy: true, isDirectory: false)
        try JSONEncoder().encode([stale]).write(to: restoredStore.appendingPathComponent("drawer.json"))
        let restored = FileDrawer(directory: restoredStore)
        restored.load()
        expect(restored.items.map(\.path) == [restoredFile.path], "recovery uses the local copy once and ignores stale copy paths")
        expect(leaves(stray), "recovery leaves unrelated UUID-named files untouched")
        expect(!restored.items.contains { $0.path.hasPrefix(linkedSlot.path + "/") }, "recovery skips linked copy folders")

        let sibling = slot.appendingPathComponent("another.txt")
        try Data("keep".utf8).write(to: sibling)
        restored.remove([id], copies: .delete)
        wait { !leaves(restoredFile) }
        expect(!leaves(restoredFile) && leaves(sibling) && leaves(previousFile), "removing a copy deletes only the selected file")
        let remaining = FileDrawer(directory: restoredStore)
        remaining.load()
        expect(remaining.items.map(\.path) == [sibling.path], "a remaining file can still be recovered after removal")

        // Sending
        let workspace = root.appendingPathComponent("work")
        let run: (String, [String]) -> CommandResult = { ProcessExecutor.shared.run(executable: $0, arguments: $1, timeout: 20) }
        let paths = try FileDrawer.pathsForSending(Array(drawer.items.prefix(2)), workspace: workspace, run: run)
        let listing = run("/usr/bin/unzip", ["-l", paths[1]]).stdout
        expect(paths[0] == original.path && paths[1].hasSuffix("/folder.zip") && listing.contains("folder/inside.txt"), "a folder is sent as a ZIP and files are sent as they are")

        // Menus
        app.fixtureUseDrawer(drawer)
        let menu = app.fixtureMenu(status: status, preferences: preferences, routing: routing)
        expect(menu.items.first?.title == "File Drawer · \(drawer.countLabel)" && menu.items.first?.action != nil &&
               menu.items.first?.submenu?.item(withTitle: "Clear File Drawer") != nil, "the drawer is the first row while it holds files")
        let whole = menu.items.first?.submenu?.item(withTitle: "Send All")?.submenu?.items.first { $0.title.contains("beta") }
        expect(AppDelegate.fixtureDrawerSend(whole)?.ids.count == drawer.items.count && AppDelegate.fixtureDrawerSend(whole)?.removing.isEmpty == true,
               "sending from the drawer keeps its files")
        let dropMenu = app.fixtureDropMenu(first!)
        let direct = AppDelegate.fixtureDrawerSend(dropMenu.items.first { $0.title.contains("beta") })
        expect(direct?.ids == first?.ids && direct?.removing == first?.newIDs, "a direct send removes only the files from that drop")
        expect(dropMenu.items.contains { $0.title == "Send Entire Drawer (\(drawer.items.count))" } && dropMenu.item(withTitle: "Keep in File Drawer") != nil &&
               dropMenu.item(withTitle: "Don't Keep") != nil, "a drop can be sent, kept, discarded or sent with the whole drawer")
        let repeatMenu = app.fixtureDropMenu(again!)
        expect(repeatMenu.item(withTitle: "Don't Keep") == nil && AppDelegate.fixtureDrawerSend(repeatMenu.items.first { $0.title.contains("beta") })?.removing.isEmpty == true,
               "files already in the drawer stay after another drop of the same file")

        // Removing
        guard let copy, let kept = picture else { return }
        drawer.beginUse([copy.id])
        expect(!drawer.remove([copy.id], copies: .delete) && leaves(copy.url), "a file being sent cannot be removed")
        drawer.endUse([copy.id])
        expect(drawer.remove([copy.id], copies: .delete), "it can be removed after the transfer")
        wait { !leaves(copy.url) }
        expect(!leaves(copy.url) && leaves(kept.url), "removing one copy leaves the others")
        drawer.remove(Set(drawer.items.map(\.id)), copies: .delete)
        wait { !leaves(kept.url) }
        expect(!leaves(kept.url) && leaves(original) && leaves(root.appendingPathComponent("folder/inside.txt")), "clearing the drawer never touches originals")
        expect(app.fixtureMenu(status: status, preferences: preferences, routing: routing).items.first?.title.hasPrefix("Connected") == true,
               "an empty drawer has no menu row")
        app.fixtureUseDrawer(FileDrawer(directory: store))
    }

    static func main() throws {
        _ = NSApplication.shared
        let decoder = JSONDecoder()
        let status = try decoder.decode(TailscaleStatus.self, from: Data(#"""
        {"BackendState":"Running","Self":{"ID":"self","HostName":"local","UserID":1,"TailscaleIPs":["100.64.0.1"]},
         "Peer":{
           "a":{"HostName":"alpha","UserID":1,"Online":false,"TailscaleIPs":["100.64.0.2"]},
           "b":{"ID":"node-b","HostName":"beta","UserID":1,"Online":true,"TailscaleIPs":["fd7a:115c:a1e0::2"],"ExitNodeOption":true,"AllowedIPs":["0.0.0.0/0","::/0"]},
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
        expect(submenu("Settings")?.item(withTitle: "Refresh Status")?.isEnabled == true, "opening the menu leaves manual refresh available")
        expect(submenu("Settings")?.item(withTitle: "Refresh Status")?.keyEquivalent == "r" &&
               submenu("Settings")?.item(withTitle: "Refresh Status")?.image != nil, "refresh has a keyboard shortcut and a native symbol")
        let shortcut = menu.item(withTitle: "Refresh Status")
        expect(shortcut?.isHidden == true && shortcut?.allowsKeyEquivalentWhenHidden == true && shortcut?.keyEquivalent == "r",
               "Command-R works from the top level without a visible row")
        let send = submenu("Taildrop")
        let recipients = (send?.items ?? []).filter { $0.representedObject is TransferTarget || $0.title.contains("missing") }
        expect(recipients.count == 3 && recipients.first?.title.contains("beta") == true,
               "Taildrop lists own devices only and puts online peers first")
        expect(send?.items.first { $0.title.contains("missing") }?.isEnabled == false,
               "addressless peers are disabled in the send menu")
        let devices = submenu("Devices")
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
        expect(exits?.item(withTitle: "beta")?.toolTip?.contains("IPv4 and IPv6") == true,
               "dual-stack exit node tooltip advertises IPv4 and IPv6 capability")
        expect(exits?.item(withTitle: "None")?.isEnabled == false && exits?.item(withTitle: "None")?.state == .on,
               "an empty exit selection cannot be cleared again")
        let noExitStatus = try decoder.decode(TailscaleStatus.self, from: Data(#"{"BackendState":"Running","Self":{"ID":"self","HostName":"local","UserID":1,"TailscaleIPs":["100.64.0.1"]},"Peer":{}}"#.utf8))
        _ = app.fixtureMenu(status: noExitStatus, preferences: prefs, routing: ready)
        expect(submenu("Exit Node")?.item(withTitle: "No Exit Nodes available on this tailnet") != nil,
               "empty exit node list shows clear informational message")
        let sortedExitStatus = try decoder.decode(TailscaleStatus.self, from: Data(#"""
        {"BackendState":"Running","Self":{"ID":"self","HostName":"local","UserID":1,"TailscaleIPs":["100.64.0.1"]},
         "Peer":{
           "a":{"ID":"n1","HostName":"aaa-off","UserID":1,"Online":false,"TailscaleIPs":["100.64.0.10"],"ExitNodeOption":true,"AllowedIPs":["0.0.0.0/0"]},
           "b":{"ID":"n2","HostName":"mmm-on","UserID":1,"Online":true,"TailscaleIPs":["100.64.0.11"],"ExitNodeOption":true,"AllowedIPs":["0.0.0.0/0"]},
           "c":{"ID":"n3","HostName":"zzz-active","UserID":1,"Online":true,"ExitNode":true,"TailscaleIPs":["100.64.0.12"],"ExitNodeOption":true,"AllowedIPs":["0.0.0.0/0"]}
         }}
        """#.utf8))
        _ = app.fixtureMenu(status: sortedExitStatus, preferences: prefs, routing: ready)
        let exitTitles = (submenu("Exit Node")?.items ?? []).map(\.title).filter { $0.contains("aaa-off") || $0.contains("mmm-on") || $0.contains("zzz-active") }
        expect(exitTitles == ["zzz-active", "mmm-on", "aaa-off · Offline"],
               "exit nodes sort active first, then online, then offline")
        expect(submenu("Exit Node")?.item(withTitle: "mmm-on")?.toolTip?.contains("IPv4 only") == true,
               "IPv4-only exit node tooltip notes lack of ::/0 advertisement")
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
        try testExitChoice()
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
        let disconnectCheck = app.fixtureEgressCheck()
        let stoppedStatus = try decoder.decode(TailscaleStatus.self, from: Data(#"{"BackendState":"Stopped","Self":{"ID":"self","HostName":"local","UserID":1}}"#.utf8))
        _ = app.fixtureMenu(status: stoppedStatus, preferences: prefs, routing: ready)
        expect(disconnectCheck.isCancelled, "disconnecting Tailscale cancels an in-flight egress check")
        let advertising = try decoder.decode(DaemonPreferences.self, from: Data(#"{"AdvertiseRoutes":["0.0.0.0/0"]}"#.utf8))
        _ = app.fixtureMenu(status: status, preferences: advertising, routing: ready)
        expect(submenu("Exit Node")?.item(withTitle: "beta")?.isEnabled == false,
               "advertising and selecting an exit remain mutually exclusive")
        _ = app.fixtureMenu(status: nil, preferences: nil, routing: RouteHelperStatus())
        expect(submenu("Devices") == nil && submenu("Exit Node") == nil && submenu("Taildrop") != nil && submenu("Settings") != nil &&
               submenu("Managed Exit Routing") != nil, "daemon loss removes stale devices but preserves helper access")
        expect(menu.item(withTitle: "Connect Tailscale")?.isEnabled == false &&
               submenu("Taildrop")?.item(withTitle: "Check Inbox Now")?.isEnabled == false,
               "daemon loss disables connection and inbox actions")
        expect(menu.items.filter { $0.title == "Quit Trayscale" }.count == 1, "rebuilding the menu never duplicates actions")
        let visibleRows = app.fixtureMenu(status: status, preferences: prefs, routing: ready).items.filter { !$0.isHidden && !$0.isSeparatorItem }
        expect(visibleRows.count == 11, "the connected menu keeps its top level to eleven rows")
        _ = app.fixtureMenu(status: nil, preferences: nil, routing: RouteHelperStatus())
        let sleepOff = menu.item(withTitle: "Prevent Sleep")
        expect(sleepOff != nil && sleepOff?.isEnabled == true && sleepOff?.state == .off,
               "Prevent Sleep stays enabled even when daemon is unavailable")
        let sleepOnMenu = app.fixtureMenu(status: status, preferences: prefs, routing: ready, preventSleep: true)
        let sleepOn = sleepOnMenu.item(withTitle: "Prevent Sleep")
        expect(sleepOn?.state == .on && sleepOnMenu.items.filter { $0.title == "Prevent Sleep" }.count == 1,
               "Prevent Sleep renders as a single checked menu row when active")
        let sleepOptions = sleepOn?.submenu
        expect(sleepOn?.action != nil && sleepOptions?.item(withTitle: "Turn Off")?.isEnabled == true &&
               sleepOptions?.item(withTitle: "Stay Awake With Lid Closed") != nil &&
               sleepOptions?.item(withTitle: "Keep Screen On (No Auto-Lock)") != nil &&
               sleepOptions?.item(withTitle: "Never")?.state == .on &&
               sleepOptions?.items.filter { $0.title.hasPrefix("After ") }.count == 5 &&
               sleepOptions?.item(withTitle: "Custom Time…")?.isEnabled == true,
               "Prevent Sleep toggles from its row and offers lid, screen and timer options")
        let timedMenu = app.fixtureMenu(status: status, preferences: prefs, routing: ready, preventSleep: true,
                                        sleepTimerEnd: Date().addingTimeInterval(65 * 60 - 1))
        let timed = timedMenu.items.first { $0.title.hasPrefix("Prevent Sleep") }
        expect(timed?.title == "Prevent Sleep · 1h 5m left" && timed?.submenu?.item(withTitle: "Never")?.state == .off,
               "a running timer shows the time left")
        let sleepBusyMenu = app.fixtureMenu(status: status, preferences: prefs, routing: ready, preventSleep: false, sleepToggleInFlight: true)
        let sleepBusy = sleepBusyMenu.item(withTitle: "Updating Prevent Sleep…")
        expect(sleepBusy != nil && sleepBusy?.isEnabled == false,
               "Prevent Sleep disables itself with an updating title while a toggle is in flight")
        expect(AppDelegate.fixtureMenuBarIcon(preventSleep: false).isTemplate == true &&
               AppDelegate.fixtureMenuBarIcon(preventSleep: true).isTemplate == false,
               "menu bar icon switches from template monochrome to colored green when Prevent Sleep is active")
        let openMenu = app.fixtureMenu(status: status, preferences: prefs, routing: ready)
        let connectedRow = openMenu.items.first
        app.fixtureLateUpdate(status: status, highlighted: false)
        expect(openMenu.items.first === connectedRow, "an unchanged refresh leaves open menu rows in place")
        app.fixtureLateUpdate(status: stoppedStatus, highlighted: true)
        expect(openMenu.items.first === connectedRow, "an open menu does not move rows under a highlighted item")
        app.fixtureLateUpdate(status: stoppedStatus, highlighted: false)
        expect(openMenu.items.first?.title == "Disconnected · Stopped" &&
               openMenu.items.filter { $0.title == "Quit Trayscale" }.count == 1,
               "a late refresh updates the open menu")
        var matchingHelper = ready
        matchingHelper.helperVersion = RouteHelperLocation.helperVersion
        let matchedMenu = app.fixtureMenu(status: status, preferences: prefs, routing: matchingHelper)
        expect(matchedMenu.items.allSatisfy { !$0.title.contains("Helper Update") },
               "matching RouteHelperLocation.helperVersion does not show Helper Update")
        var outdatedHelper = ready
        outdatedHelper.helperVersion = "2.5.4"
        let outdatedMenu = app.fixtureMenu(status: status, preferences: prefs, routing: outdatedHelper)
        let outdatedExit = outdatedMenu.items.first { $0.title.hasPrefix("Exit Node") }
        let outdatedRouting = outdatedExit?.submenu?.items.first { $0.title.hasPrefix("Managed Exit Routing") }
        expect(outdatedExit?.title.contains("Helper Update") == true &&
               outdatedRouting?.title.contains("Update") == true &&
               outdatedRouting?.submenu?.items.contains { $0.title.hasPrefix("Helper Update Needed (v2.5.4 vs v\(RouteHelperLocation.helperVersion))") } == true,
               "outdated helper version surfaces Helper Update Needed against RouteHelperLocation.helperVersion")
        // Serve & Funnel submenu and expanded Tailscale Settings tests
        let richPrefs = try decoder.decode(DaemonPreferences.self, from: Data(#"""
        {
          "WantRunning": true,
          "CorpDNS": true,
          "RouteAll": false,
          "ShieldsUp": true,
          "RunSSH": true,
          "RunWebClient": true,
          "Hostname": "studio-mac",
          "ProfileName": "Home",
          "PostureChecking": false,
          "AppConnector": {"Advertise": true},
          "AutoUpdate": {"Check": true, "Apply": true},
          "AdvertiseRoutes": ["192.168.10.0/24"],
          "RelayServerPort": 40000
        }
        """#.utf8))
        let serveFixture = try decoder.decode(ServeConfig.self, from: Data(#"""
        {
          "TCP": {"443": {"HTTPS": true}, "5432": {"TCPForward": "127.0.0.1:5432"}},
          "Web": {"local.example.ts.net:443": {"Handlers": {"/": {"Proxy": "http://127.0.0.1:3000"}}}},
          "AllowFunnel": {"local.example.ts.net:443": true},
          "Foreground": {
            "fg-1": {
              "TCP": {"8443": {"HTTPS": true}},
              "Web": {"local.example.ts.net:8443": {"Handlers": {"/": {"Proxy": "http://127.0.0.1:8000"}}}}
            }
          }
        }
        """#.utf8))
        let richMenu = app.fixtureMenu(status: status, preferences: richPrefs, routing: ready, serveConfig: serveFixture)
        let serveRoot = richMenu.items.first { $0.title.hasPrefix("Serve & Funnel") }
        let serveSub = serveRoot?.submenu
        expect(serveRoot?.title == "Serve & Funnel · 2 Serve, 1 Funnel",
               "Serve & Funnel root title summarizes active Serve and Funnel counts")
        expect(serveSub?.item(withTitle: "New Serve…")?.isEnabled == true &&
               serveSub?.item(withTitle: "New Funnel…")?.isEnabled == true &&
               serveSub?.item(withTitle: "Reset All Serve & Funnel…")?.isEnabled == true,
               "Serve & Funnel submenu exposes creation and reset actions")
        let funnelItem = serveSub?.items.first { $0.title.contains("[Funnel]") }
        expect(funnelItem?.submenu?.item(withTitle: "Open in Browser…") != nil &&
               funnelItem?.submenu?.item(withTitle: "Turn Off")?.isEnabled == true,
               "background Funnel HTTPS entry provides Open in Browser and enabled Turn Off")
        let fgItem = serveSub?.items.first { $0.title.contains("CLI") }
        expect(fgItem?.submenu?.item(withTitle: "Turn Off")?.isEnabled == false,
               "foreground CLI serve entry disables Turn Off in the menu")

        let emptyServeMenu = app.fixtureMenu(status: status, preferences: richPrefs, routing: ready,
                                             serveConfig: ServeConfig(tcp: nil, web: nil, allowFunnel: nil, services: nil, foreground: nil))
        let emptyServeSub = emptyServeMenu.items.first { $0.title == "Serve & Funnel" }?.submenu
        expect(emptyServeSub?.item(withTitle: "No active Serve or Funnel endpoints") != nil &&
               emptyServeSub?.item(withTitle: "Reset All Serve & Funnel…")?.isEnabled == false,
               "empty Serve config shows empty notice and disables Reset All")

        let settingsSub = richMenu.items.first { $0.title == "Settings" }?.submenu
        let routesSub = settingsSub?.item(withTitle: "Routes & Relay")?.submenu
        let deviceSub = settingsSub?.item(withTitle: "Device & Updates")?.submenu
        let accountSub = richMenu.items.first { $0.title.hasPrefix("Account") }?.submenu
        expect(settingsSub?.item(withTitle: "Shields Up (Block Incoming)")?.state == .on &&
               settingsSub?.item(withTitle: "Tailscale SSH Server")?.state == .on &&
               deviceSub?.item(withTitle: "Web Client (Port 5252)")?.state == .on &&
               deviceSub?.item(withTitle: "Open Web Client…") != nil,
               "expanded Tailscale Settings reflects security toggles and shows Open Web Client when enabled")
        expect(routesSub?.item(withTitle: "Advertise Subnet Routes (1)…")?.state == .on &&
               routesSub?.item(withTitle: "Advertise as App Connector")?.state == .on &&
               deviceSub?.item(withTitle: "Device Hostname · studio-mac…") != nil &&
               accountSub?.item(withTitle: "Account Nickname · Home…") != nil &&
               routesSub?.item(withTitle: "Relay Server Port · 40000…")?.state == .on &&
               deviceSub?.item(withTitle: "Check for Tailscale Updates")?.state == .on &&
               deviceSub?.item(withTitle: "Auto-Update Tailscale")?.state == .on &&
               accountSub?.item(withTitle: "Force Re-authenticate…")?.isEnabled == true &&
               accountSub?.item(withTitle: "Add Another Account…")?.isEnabled == true &&
               accountSub?.item(withTitle: "Log Out…")?.isEnabled == true,
               "expanded Tailscale Settings exposes full terminal-free configuration controls")
        expect(routesSub?.item(withTitle: "Relay Static Endpoints…")?.isEnabled == true &&
               deviceSub?.item(withTitle: "Operator User…")?.isEnabled == true &&
               accountSub?.item(withTitle: "Open Admin Console…")?.isEnabled == true,
               "relay endpoints, operator and admin console are reachable")
        let shareMenu = app.fixtureMenu(status: status, preferences: richPrefs, routing: ready,
                                        driveShares: [DriveShare(name: "docs", path: "/Users/Shared/docs")])
        let shares = shareMenu.items.first { $0.title.hasPrefix("Taildrive") }?.submenu
        expect(shares?.item(withTitle: "docs")?.submenu?.item(withTitle: "Stop Sharing")?.isEnabled == true &&
               shares?.item(withTitle: "docs")?.submenu?.item(withTitle: "Rename…")?.isEnabled == true &&
               shares?.item(withTitle: "Share a Folder…")?.isEnabled == true, "Taildrive folders can be shared, renamed and removed")
        expect(shares?.item(withTitle: "Checking other devices…") != nil, "other devices show as pending before the first answer")
        let taildrop = shareMenu.items.first { $0.title == "Taildrop" }?.submenu
        expect(taildrop?.items.contains { $0.title.contains("Shared") || $0.title.contains("Taildrive") } == false,
               "Taildrop contains no Taildrive actions")
        let drives = RemoteDriveListing(tailnet: "example.com", machines: [
            RemoteDriveMachine(name: "nas", shares: [RemoteDriveShare(name: "my docs", address: "http://100.100.100.100:8080/example.com/nas/my%20docs")], failed: false),
            RemoteDriveMachine(name: "idle", shares: [], failed: false), RemoteDriveMachine(name: "slow", shares: [], failed: true)])
        app.fixtureLateDrives(drives)
        let remoteRow = shares?.item(withTitle: "my docs")
        expect(shares?.item(withTitle: "nas") != nil && remoteRow?.isEnabled == true && remoteRow?.indentationLevel == 1 &&
               shares?.item(withTitle: "Checking other devices…") == nil, "an open Taildrive menu fills in when devices answer")
        expect(AppDelegate.fixtureCopyValue(remoteRow) == "http://100.100.100.100:8080/example.com/nas/my%20docs",
               "clicking another device's folder copies its address")
        expect(shares?.item(withTitle: "No shared folders: idle") != nil && shares?.item(withTitle: "No response: slow") != nil,
               "devices without folders and devices that did not answer are listed separately")
        expect(remoteRow?.submenu?.item(withTitle: "Open in Finder")?.isEnabled == true && remoteRow?.submenu?.item(withTitle: "Mount") != nil &&
               remoteRow?.state == .off, "an unmounted folder can be opened or mounted")
        let mountedMenu = app.fixtureMenu(status: status, preferences: richPrefs, routing: ready, remoteDrives: drives, driveMounts: [
            DriveMount(address: "http://100.100.100.100:8080/example.com/nas/my%20docs/", path: "/Volumes/my docs"),
            DriveMount(address: "http://100.100.100.100:8080/example.com/gone/old/", path: "/Volumes/old")])
            .items.first { $0.title.hasPrefix("Taildrive") }?.submenu
        expect(mountedMenu?.item(withTitle: "my docs")?.state == .on && mountedMenu?.item(withTitle: "my docs")?.submenu?.item(withTitle: "Eject") != nil,
               "a mounted folder is checked and can be ejected")
        expect(mountedMenu?.item(withTitle: "old · gone")?.submenu?.item(withTitle: "Eject")?.isEnabled == true,
               "a mounted folder can be ejected after its device disappears")
        let bothMenu = app.fixtureMenu(status: status, preferences: richPrefs, routing: ready,
                                       driveShares: [DriveShare(name: "docs", path: "/Users/Shared/docs")], remoteDrives: drives)
        expect(bothMenu.items.contains { $0.title == "Taildrive · 2 folders" }, "the Taildrive row counts local and remote folders")
        let failedDrives = app.fixtureMenu(status: status, preferences: richPrefs, routing: ready, remoteDriveError: "no access")
        expect(failedDrives.items.first { $0.title == "Taildrive" }?.submenu?.item(withTitle: "Unable to check other devices")?.toolTip == "no access",
               "a failed lookup is not shown as an empty list")

        // Automatic Exit Node
        let automaticRow = app.fixtureMenu(status: status, preferences: prefs, routing: ready).items
            .first { $0.title.hasPrefix("Exit Node") }?.submenu?.item(withTitle: "Automatic (Best Available)")
        expect(automaticRow?.isEnabled == true, "automatic Exit Node selection is available when the helper is ready")
        let blockedRow = app.fixtureMenu(status: status, preferences: prefs, routing: RouteHelperStatus()).items
            .first { $0.title.hasPrefix("Exit Node") }?.submenu?.item(withTitle: "Automatic (Best Available)")
        expect(blockedRow?.isEnabled == false, "automatic selection needs the routing helper")
        let autoPrefs = try decoder.decode(DaemonPreferences.self, from: Data(#"{"WantRunning":true,"AutoExitNode":"any"}"#.utf8))
        let autoRow = app.fixtureMenu(status: status, preferences: autoPrefs, routing: active).items
            .first { $0.title.hasPrefix("Exit Node") }?.submenu?.item(withTitle: "Automatic (Best Available)")
        expect(autoRow?.state == .on && autoRow?.isEnabled == false, "an automatic selection is shown as the current choice")
        let automatic = AutomaticExitChoice(localID: "self", previous: nil)
        func suggestion(_ json: String) throws -> ExitNodeSuggestion { try decoder.decode(ExitNodeSuggestion.self, from: Data(json.utf8)) }
        let resolved = try automatic.resolve(suggestion: suggestion(#"{"ID":"node-b"}"#), status: status, preferences: prefs)
        expect(resolved.target.peerID == "node-b", "the recommended device goes through the normal Exit Node checks")
        for (json, live) in [(#"{"ID":"unknown"}"#, prefs), (#"{}"#, prefs), (#"{"ID":"node-b"}"#, selected)] {
            let refused = (try? automatic.resolve(suggestion: suggestion(json), status: status, preferences: live)) == nil
            expect(refused, "an unusable recommendation or changed selection is refused")
        }
        try testDrawer(app: app, status: status, preferences: prefs, routing: ready)
        if failures > 0 { exit(1) }
        print("All menu checks passed.")
    }
}
